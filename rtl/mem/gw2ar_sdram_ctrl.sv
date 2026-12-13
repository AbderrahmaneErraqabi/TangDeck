// GW2AR-18 (64 Mbit / 8 MiB) Embedded 32-bit SDR SDRAM Controller
// Geometry: 4 banks x 2,048 rows x 256 cols x 32 bits = 2,097,152 32-bit words (8,388,608 bytes)
// Address map: addr[20:0] = {bank[1:0], row[10:0], col[7:0]}
// Features:
//   - JEDEC power-up initialization (>= 200 us wait, PRECHARGE ALL, 2x AUTO REFRESH, LMR BL=1)
//   - Starvation-free periodic AUTO REFRESH (REF_INTERVAL <= 14.44 us @ 72 MHz)
//   - Closed-page BL=1 pipelined burst streaming (1..64 words/req) with transparent 256-word page splitting
//   - All SDRAM command/address/DQ/OE outputs & DQ inputs registered at boundary
`timescale 1ns/1ps

module gw2ar_sdram_ctrl #(
    parameter int unsigned INIT_CYCLES   = 15000, // ~208.3 us @ 72.000 MHz
    parameter int unsigned REF_INTERVAL  = 1040,  // 14.44 us @ 72.000 MHz (< 15.625 us JEDEC max)
    parameter int unsigned T_RP          = 2,     // Precharge -> ACT/REF (>= 15 ns -> 2 cyc @ 72 MHz)
    parameter int unsigned T_RCD         = 2,     // ACT -> READ/WRITE (>= 15 ns -> 2 cyc @ 72 MHz)
    parameter int unsigned T_RAS         = 4,     // ACT -> PRE (>= 45 ns -> 4 cyc @ 72 MHz)
    parameter int unsigned T_RFC         = 6,     // REF -> ACT/REF (>= 66 ns -> 6 cyc @ 72 MHz)
    parameter int unsigned T_WR          = 2,     // Last WRITE -> PRE (>= 15 ns -> 2 cyc @ 72 MHz)
    parameter int unsigned T_MRD         = 2,     // LMR -> ACT/REF (>= 2 tCK)
    parameter int unsigned CAS_LATENCY   = 3,     // 2 or 3
    parameter int unsigned RD_PIPE_EXTRA = 0      // 0: capture C+CL (default JEDEC T2..T3 eye), 1: capture C+CL+1
) (
    input  logic        clk,
    input  logic        rst_n,
    output logic        init_done,
    output logic [31:0] refresh_cnt,

    // User Burst Request Interface (addr[20:0] = {bank[1:0], row[10:0], col[7:0]}, len in 1..64)
    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic [20:0] req_addr,
    input  logic [6:0]  req_len,
    output logic        wdata_ack,
    input  logic [31:0] wdata,
    input  logic [3:0]  wdqm,
    output logic        rdata_valid,
    output logic [31:0] rdata,
    output logic        burst_done,

    // Embedded GW2AR-18 SDR SDRAM Pins (split DQ for clean top-level tristate)
    output logic        sdram_cke,
    output logic        sdram_cs_n,
    output logic        sdram_ras_n,
    output logic        sdram_cas_n,
    output logic        sdram_wen_n,
    output logic [1:0]  sdram_ba,
    output logic [10:0] sdram_addr,
    output logic [3:0]  sdram_dqm,
    output logic [31:0] sdram_dq_out,
    output logic        sdram_dq_oe,
    input  logic [31:0] sdram_dq_in
);
    // JEDEC commands {cs_n, ras_n, cas_n, wen_n}
    localparam logic [3:0] CMD_NOP  = 4'b0111;
    localparam logic [3:0] CMD_ACT  = 4'b0011;
    localparam logic [3:0] CMD_READ = 4'b0101;
    localparam logic [3:0] CMD_WR   = 4'b0100;
    localparam logic [3:0] CMD_PRE  = 4'b0010;
    localparam logic [3:0] CMD_REF  = 4'b0001;
    localparam logic [3:0] CMD_LMR  = 4'b0000;

    // Mode Register: Reserved=0, Write Burst=Programmed(0), Op=Standard(00), CAS_LATENCY, Sequential(0), BL=1(000)
    localparam logic [2:0]  MR_CL   = CAS_LATENCY[2:0];
    localparam logic [10:0] LMR_VAL = {1'b0, 1'b0, 2'b00, MR_CL, 1'b0, 3'b000};

    // Total capture delay from FSM registering CMD_READ to valid rdata_valid output
    localparam int unsigned RD_TAP = CAS_LATENCY + RD_PIPE_EXTRA;

    typedef enum logic [3:0] {
        ST_INIT_WAIT  = 4'd0,
        ST_INIT_PREA  = 4'd1,
        ST_INIT_REF1  = 4'd2,
        ST_INIT_REF2  = 4'd3,
        ST_INIT_LMR   = 4'd4,
        ST_WAIT_TIMER = 4'd5,
        ST_IDLE       = 4'd6,
        ST_REFRESH    = 4'd7,
        ST_ACT        = 4'd8,
        ST_READ       = 4'd9,
        ST_WRITE      = 4'd10,
        ST_PRE_WAIT   = 4'd11,
        ST_PRE        = 4'd12,
        ST_RD_DRAIN   = 4'd13
    } state_t;

    state_t state;
    state_t after_wait_state;

    logic [14:0] wait_cnt;
    logic [3:0]  ras_cnt;
    logic [3:0]  wr_rec_cnt;

    logic [10:0] ref_timer;
    logic [2:0]  ref_req_cnt;
    logic        do_ref_dec;

    logic        cur_we;
    logic [1:0]  cur_bank;
    logic [10:0] cur_row;
    logic [7:0]  cur_col;
    logic [6:0]  rem_words;
    logic        need_split;
    logic        in_burst;

    // Read capture pipeline
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0]  rd_pipe;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        rd_issue_now;
    logic        rd_drain_done;
    logic [31:0] dq_in_q;

    assign rd_issue_now  = (state == ST_READ);
    assign rd_drain_done = (rd_pipe[RD_TAP:0] == {(RD_TAP + 1){1'b0}});
    assign req_ready     = (state == ST_IDLE) && (ref_req_cnt == 3'd0);
    assign wdata_ack     = (state == ST_WRITE);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_pipe <= 8'd0;
            dq_in_q <= 32'd0;
        end else begin
            rd_pipe <= {rd_pipe[6:0], rd_issue_now};
            dq_in_q <= sdram_dq_in;
        end
    end

    assign rdata_valid = rd_pipe[RD_TAP];
    assign rdata       = dq_in_q;

    // Auto-refresh interval scheduler (runs continuously once init completes)
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ref_timer   <= 11'd0;
            ref_req_cnt <= 3'd0;
        end else if (!init_done) begin
            ref_timer   <= 11'd0;
            ref_req_cnt <= 3'd0;
        end else begin
            logic tick_inc;
            tick_inc = (ref_timer >= (REF_INTERVAL[10:0] - 11'd1));
            if (tick_inc) begin
                ref_timer <= 11'd0;
            end else begin
                ref_timer <= ref_timer + 11'd1;
            end

            case ({tick_inc, do_ref_dec})
                2'b10: if (ref_req_cnt != 3'd7) ref_req_cnt <= ref_req_cnt + 3'd1;
                2'b01: if (ref_req_cnt != 3'd0) ref_req_cnt <= ref_req_cnt - 3'd1;
                default: ref_req_cnt <= ref_req_cnt;
            endcase
        end
    end

    logic [12:0] next_row_bank;
    assign next_row_bank = {cur_bank, cur_row} + 13'd1;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= ST_INIT_WAIT;
            after_wait_state <= ST_INIT_PREA;
            init_done        <= 1'b0;
            refresh_cnt      <= 32'd0;
            wait_cnt         <= INIT_CYCLES[14:0];
            ras_cnt          <= 4'd0;
            wr_rec_cnt       <= 4'd0;
            do_ref_dec       <= 1'b0;
            cur_we           <= 1'b0;
            cur_bank         <= 2'd0;
            cur_row          <= 11'd0;
            cur_col          <= 8'd0;
            rem_words        <= 7'd0;
            need_split       <= 1'b0;
            in_burst         <= 1'b0;
            burst_done       <= 1'b0;

            sdram_cke        <= 1'b1;
            {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_NOP;
            sdram_ba         <= 2'd0;
            sdram_addr       <= 11'd0;
            sdram_dqm        <= 4'b1111;
            sdram_dq_out     <= 32'd0;
            sdram_dq_oe      <= 1'b0;
        end else begin
            // Default NOP on command bus unless overwritten below
            {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_NOP;
            sdram_dq_oe <= 1'b0;
            sdram_dqm   <= 4'b0000;
            do_ref_dec  <= 1'b0;
            burst_done  <= 1'b0;

            if (ras_cnt != 4'hF) begin
                ras_cnt <= ras_cnt + 4'd1;
            end
            if (wr_rec_cnt != 4'd0) begin
                wr_rec_cnt <= wr_rec_cnt - 4'd1;
            end

            case (state)
                ST_INIT_WAIT: begin
                    sdram_cke <= 1'b1;
                    sdram_dqm <= 4'b1111;
                    if (wait_cnt <= 15'd1) begin
                        state <= ST_INIT_PREA;
                    end else begin
                        wait_cnt <= wait_cnt - 15'd1;
                    end
                end

                ST_INIT_PREA: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_PRE;
                    sdram_addr       <= 11'b100_0000_0000; // A10=1 -> All banks
                    sdram_dqm        <= 4'b1111;
                    wait_cnt         <= (T_RP > 1) ? 15'(T_RP - 1) : 15'd0;
                    after_wait_state <= ST_INIT_REF1;
                    state            <= (T_RP > 1) ? ST_WAIT_TIMER : ST_INIT_REF1;
                end

                ST_INIT_REF1: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_REF;
                    sdram_dqm        <= 4'b1111;
                    wait_cnt         <= (T_RFC > 1) ? 15'(T_RFC - 1) : 15'd0;
                    after_wait_state <= ST_INIT_REF2;
                    state            <= (T_RFC > 1) ? ST_WAIT_TIMER : ST_INIT_REF2;
                end

                ST_INIT_REF2: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_REF;
                    sdram_dqm        <= 4'b1111;
                    wait_cnt         <= (T_RFC > 1) ? 15'(T_RFC - 1) : 15'd0;
                    after_wait_state <= ST_INIT_LMR;
                    state            <= (T_RFC > 1) ? ST_WAIT_TIMER : ST_INIT_LMR;
                end

                ST_INIT_LMR: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_LMR;
                    sdram_ba         <= 2'b00;
                    sdram_addr       <= LMR_VAL;
                    sdram_dqm        <= 4'b1111;
                    wait_cnt         <= (T_MRD > 1) ? 15'(T_MRD - 1) : 15'd0;
                    after_wait_state <= ST_IDLE;
                    state            <= (T_MRD > 1) ? ST_WAIT_TIMER : ST_IDLE;
                end

                ST_WAIT_TIMER: begin
                    if (after_wait_state == ST_IDLE) begin
                        init_done <= 1'b1;
                    end
                    if (wait_cnt <= 15'd1) begin
                        state <= after_wait_state;
                    end else begin
                        wait_cnt <= wait_cnt - 15'd1;
                    end
                end

                ST_IDLE: begin
                    init_done <= 1'b1;
                    if (ref_req_cnt != 3'd0) begin
                        do_ref_dec <= 1'b1;
                        state      <= ST_REFRESH;
                    end else if (req_valid && (req_len != 7'd0)) begin
                        cur_we     <= req_we;
                        cur_bank   <= req_addr[20:19];
                        cur_row    <= req_addr[18:8];
                        cur_col    <= req_addr[7:0];
                        rem_words  <= req_len;
                        need_split <= 1'b0;
                        in_burst   <= 1'b1;
                        state      <= ST_ACT;
                    end
                end

                ST_REFRESH: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_REF;
                    refresh_cnt      <= refresh_cnt + 32'd1;
                    wait_cnt         <= (T_RFC > 1) ? 15'(T_RFC - 1) : 15'd0;
                    after_wait_state <= ST_IDLE;
                    state            <= (T_RFC > 1) ? ST_WAIT_TIMER : ST_IDLE;
                end

                ST_ACT: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_ACT;
                    sdram_ba         <= cur_bank;
                    sdram_addr       <= cur_row;
                    ras_cnt          <= 4'd1;
                    need_split       <= 1'b0;
                    wait_cnt         <= (T_RCD > 1) ? 15'(T_RCD - 1) : 15'd0;
                    after_wait_state <= cur_we ? ST_WRITE : ST_READ;
                    state            <= (T_RCD > 1) ? ST_WAIT_TIMER : (cur_we ? ST_WRITE : ST_READ);
                end

                ST_READ: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_READ;
                    sdram_ba   <= cur_bank;
                    sdram_addr <= {3'b000, cur_col}; // A10=0 (manual precharge at end/split)
                    sdram_dqm  <= 4'b0000;
                    rem_words  <= rem_words - 7'd1;
                    if (rem_words == 7'd1) begin
                        need_split <= 1'b0;
                        state      <= ST_PRE_WAIT;
                    end else if (cur_col == 8'hFF) begin
                        // Page boundary reached mid-burst: precharge & activate next row cleanly
                        cur_col    <= 8'd0;
                        cur_bank   <= next_row_bank[12:11];
                        cur_row    <= next_row_bank[10:0];
                        need_split <= 1'b1;
                        state      <= ST_PRE_WAIT;
                    end else begin
                        cur_col <= cur_col + 8'd1;
                    end
                end

                ST_WRITE: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_WR;
                    sdram_ba     <= cur_bank;
                    sdram_addr   <= {3'b000, cur_col};
                    sdram_dqm    <= wdqm;
                    sdram_dq_out <= wdata;
                    sdram_dq_oe  <= 1'b1;
                    wr_rec_cnt   <= T_WR[3:0];
                    rem_words    <= rem_words - 7'd1;
                    if (rem_words == 7'd1) begin
                        need_split <= 1'b0;
                        state      <= ST_PRE_WAIT;
                    end else if (cur_col == 8'hFF) begin
                        cur_col    <= 8'd0;
                        cur_bank   <= next_row_bank[12:11];
                        cur_row    <= next_row_bank[10:0];
                        need_split <= 1'b1;
                        state      <= ST_PRE_WAIT;
                    end else begin
                        cur_col <= cur_col + 8'd1;
                    end
                end

                ST_PRE_WAIT: begin
                    // Satisfy both tRAS (from ACT) and tWR (from last WRITE) before PRECHARGE
                    if ((ras_cnt >= T_RAS[3:0]) && (wr_rec_cnt <= 4'd1)) begin
                        state <= ST_PRE;
                    end
                end

                ST_PRE: begin
                    {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n} <= CMD_PRE;
                    sdram_ba         <= cur_bank;
                    sdram_addr       <= 11'b100_0000_0000; // All/active bank
                    wait_cnt         <= (T_RP > 1) ? 15'(T_RP - 1) : 15'd0;
                    after_wait_state <= need_split ? ST_ACT : ((cur_we || rd_drain_done) ? ST_IDLE : ST_RD_DRAIN);
                    state            <= (T_RP > 1) ? ST_WAIT_TIMER :
                                        (need_split ? ST_ACT : ((cur_we || rd_drain_done) ? ST_IDLE : ST_RD_DRAIN));
                    if ((T_RP <= 1) && !need_split && (cur_we || rd_drain_done)) begin
                        burst_done <= 1'b1;
                        in_burst   <= 1'b0;
                    end
                end

                ST_RD_DRAIN: begin
                    if (rd_drain_done) begin
                        burst_done <= 1'b1;
                        in_burst   <= 1'b0;
                        state      <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase

            // Assert burst_done cleanly when leaving ST_WAIT_TIMER directly into ST_IDLE from ST_PRE
            if ((state == ST_WAIT_TIMER) && (wait_cnt <= 15'd1) && (after_wait_state == ST_IDLE) && in_burst) begin
                if (cur_we && !need_split && (rem_words == 7'd0)) begin
                    burst_done <= 1'b1;
                    in_burst   <= 1'b0;
                end else if (!cur_we && !need_split && (rem_words == 7'd0) && rd_drain_done) begin
                    burst_done <= 1'b1;
                    in_burst   <= 1'b0;
                end
            end
        end
    end
endmodule
