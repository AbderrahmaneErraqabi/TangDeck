// Cycle-Accurate JEDEC Behavioral Model for Gowin GW2AR-18 Embedded 64 Mbit (8 MiB) SDR SDRAM
// Geometry: 4 banks x 2,048 rows x 256 cols x 32 bits
// Strictly checks JEDEC state machine legality and timing intervals:
//   init >= 14,400 cycles (200 us @ 72 MHz), >= 2x AUTO REFRESH, LMR before active ops,
//   tRP, tRCD, tRAS, tRC, tRFC, tWR, tMRD, tREFI (<= 1,125 cycles max), CAS latency & DQM masks.
`timescale 1ns/1ps

module sdram_model_gw2ar18 #(
    parameter int unsigned MIN_INIT_CYCLES = 14400,
    parameter int unsigned T_RP            = 2,
    parameter int unsigned T_RCD           = 2,
    parameter int unsigned T_RAS           = 4,
    parameter int unsigned T_RC            = 5,
    parameter int unsigned T_RFC           = 6,
    parameter int unsigned T_WR            = 2,
    parameter int unsigned T_MRD           = 2,
    parameter int unsigned MAX_TREFI       = 1125
) (
    input  logic        sdram_clk,
    input  logic        rst_n,
    input  logic        sdram_cke,
    input  logic        sdram_cs_n,
    input  logic        sdram_ras_n,
    input  logic        sdram_cas_n,
    input  logic        sdram_wen_n,
    input  logic [1:0]  sdram_ba,
    input  logic [10:0] sdram_addr,
    input  logic [3:0]  sdram_dqm,
    input  logic [31:0] sdram_dq_from_ctrl,
    input  logic        sdram_dq_oe_from_ctrl,
    output logic [31:0] sdram_dq_to_ctrl,
    output logic        sdram_dq_driving,
    output logic        init_verified,
    output logic [31:0] violation_cnt,
    output logic [31:0] viol_mask,
    output logic [31:0] ref_seen_cnt
);
    // 8 MiB array: 2,097,152 x 32-bit words
    logic [31:0] mem [0:2097151];

    logic [63:0] cyc;
    logic        prea_seen;
    logic [3:0]  init_ref_cnt;
    logic        lmr_seen;
    logic [2:0]  cfg_cas_lat;
    logic [2:0]  cfg_bl_code;

    logic [3:0]  bank_active;
    logic [10:0] active_row [0:3];
    logic [63:0] last_act_cyc [0:3];
    logic [63:0] last_pre_cyc [0:3];
    logic [63:0] last_wr_cyc  [0:3];
    logic [63:0] last_ref_cyc;
    logic [63:0] ref_wdog_cyc;
    logic [63:0] last_lmr_cyc;

    // Read pipeline supporting CL=2 or CL=3
    logic        rd_v_pipe [0:4];
    logic [31:0] rd_d_pipe [0:4];

    logic [3:0] cmd;
    assign cmd = (!sdram_cke || sdram_cs_n) ? 4'b0111 : {sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n};

    // Outputs driven after CL-1 edges -> valid before edge T+CL
    assign sdram_dq_to_ctrl = rd_d_pipe[cfg_cas_lat];
    assign sdram_dq_driving = rd_v_pipe[cfg_cas_lat];

    always_ff @(posedge sdram_clk or negedge rst_n) begin
        if (!rst_n) begin
            cyc           <= 64'd0;
            prea_seen     <= 1'b0;
            init_ref_cnt  <= 4'd0;
            lmr_seen      <= 1'b0;
            cfg_cas_lat   <= 3'd3;
            cfg_bl_code   <= 3'd0;
            bank_active   <= 4'b0000;
            last_ref_cyc  <= 64'd0;
            ref_wdog_cyc  <= 64'd0;
            last_lmr_cyc  <= 64'd0;
            init_verified <= 1'b0;
            violation_cnt <= 32'd0;
            viol_mask     <= 32'd0;
            ref_seen_cnt  <= 32'd0;
            for (int b = 0; b < 4; b++) begin
                active_row[b]   <= 11'd0;
                last_act_cyc[b] <= 64'd0;
                last_pre_cyc[b] <= 64'd0;
                last_wr_cyc[b]  <= 64'd0;
            end
            for (int k = 0; k < 5; k++) begin
                rd_v_pipe[k] <= 1'b0;
                rd_d_pipe[k] <= 32'd0;
            end
        end else begin
            cyc <= cyc + 64'd1;

        if (!sdram_cke) begin
            violation_cnt <= violation_cnt + 32'd1;
            viol_mask[0]  <= 1'b1;
        end else begin
            // Shift read pipeline (index 0 = captured this cycle -> index CL drives DQ)
            for (int k = 4; k >= 1; k--) begin
                rd_v_pipe[k] <= rd_v_pipe[k-1];
                rd_d_pipe[k] <= rd_d_pipe[k-1];
            end
            rd_v_pipe[0] <= 1'b0;
            rd_d_pipe[0] <= 32'd0;

            if (init_verified) begin
                if ((cyc - ref_wdog_cyc) > 64'(MAX_TREFI)) begin
                    violation_cnt <= violation_cnt + 32'd1;
                    viol_mask[1]  <= 1'b1;
                end
            end

            case (cmd)
                4'b0111: begin // NOP
                end

                4'b0010: begin // PRECHARGE
                    if (sdram_addr[10]) begin
                        for (int b = 0; b < 4; b++) begin
                            if (bank_active[b]) begin
                                if ((cyc - last_act_cyc[b]) < 64'(T_RAS)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[2] <= 1'b1; end
                                if ((cyc - last_wr_cyc[b])  < 64'(T_WR))  begin violation_cnt <= violation_cnt + 32'd1; viol_mask[3] <= 1'b1; end
                            end
                            bank_active[b]  <= 1'b0;
                            last_pre_cyc[b] <= cyc;
                        end
                        if (cyc >= 64'(MIN_INIT_CYCLES)) begin
                            prea_seen <= 1'b1;
                        end
                    end else begin
                        if (bank_active[sdram_ba]) begin
                            if ((cyc - last_act_cyc[sdram_ba]) < 64'(T_RAS)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[2] <= 1'b1; end
                            if ((cyc - last_wr_cyc[sdram_ba])  < 64'(T_WR))  begin violation_cnt <= violation_cnt + 32'd1; viol_mask[3] <= 1'b1; end
                        end
                        bank_active[sdram_ba]  <= 1'b0;
                        last_pre_cyc[sdram_ba] <= cyc;
                    end
                end

                4'b0001: begin // AUTO REFRESH
                    if (bank_active != 4'b0000) begin
                        violation_cnt <= violation_cnt + 32'd1;
                        viol_mask[4]  <= 1'b1;
                    end
                    for (int b = 0; b < 4; b++) begin
                        if ((cyc - last_pre_cyc[b]) < 64'(T_RP)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[5] <= 1'b1; end
                    end
                    if ((cyc - last_ref_cyc) < 64'(T_RFC)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[6] <= 1'b1; end
                    if ((cyc - last_lmr_cyc) < 64'(T_MRD)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[7] <= 1'b1; end
                    last_ref_cyc <= cyc;
                    ref_wdog_cyc <= cyc;
                    ref_seen_cnt <= ref_seen_cnt + 32'd1;
                    if (prea_seen && !lmr_seen) begin
                        init_ref_cnt <= init_ref_cnt + 4'd1;
                    end
                end

                4'b0000: begin // LOAD MODE REGISTER
                    if (bank_active != 4'b0000) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[8] <= 1'b1; end
                    for (int b = 0; b < 4; b++) begin
                        if ((cyc - last_pre_cyc[b]) < 64'(T_RP)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[9] <= 1'b1; end
                    end
                    if ((cyc - last_ref_cyc) < 64'(T_RFC)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[10] <= 1'b1; end
                    cfg_bl_code  <= sdram_addr[2:0];
                    cfg_cas_lat  <= sdram_addr[6:4];
                    lmr_seen     <= 1'b1;
                    last_lmr_cyc <= cyc;
                    if (prea_seen && (init_ref_cnt >= 4'd2) && ((sdram_addr[6:4] == 3'd2) || (sdram_addr[6:4] == 3'd3))) begin
                        init_verified <= 1'b1;
                        ref_wdog_cyc  <= cyc; // Reset refresh watchdog cleanly after LMR
                    end else begin
                        violation_cnt <= violation_cnt + 32'd1;
                        viol_mask[11] <= 1'b1;
                    end
                end

                4'b0011: begin // ACTIVATE
                    if (!init_verified)                      begin violation_cnt <= violation_cnt + 32'd1; viol_mask[12] <= 1'b1; end
                    if (bank_active[sdram_ba])               begin violation_cnt <= violation_cnt + 32'd1; viol_mask[13] <= 1'b1; end
                    if ((cyc - last_pre_cyc[sdram_ba]) < 64'(T_RP))  begin violation_cnt <= violation_cnt + 32'd1; viol_mask[14] <= 1'b1; end
                    if ((cyc - last_act_cyc[sdram_ba]) < 64'(T_RC))  begin violation_cnt <= violation_cnt + 32'd1; viol_mask[15] <= 1'b1; end
                    if ((cyc - last_ref_cyc) < 64'(T_RFC))           begin violation_cnt <= violation_cnt + 32'd1; viol_mask[16] <= 1'b1; end
                    if ((cyc - last_lmr_cyc) < 64'(T_MRD))           begin violation_cnt <= violation_cnt + 32'd1; viol_mask[17] <= 1'b1; end
                    bank_active[sdram_ba]  <= 1'b1;
                    active_row[sdram_ba]   <= sdram_addr;
                    last_act_cyc[sdram_ba] <= cyc;
                end

                4'b0101: begin // READ
                    if (!init_verified)         begin violation_cnt <= violation_cnt + 32'd1; viol_mask[18] <= 1'b1; end
                    if (!bank_active[sdram_ba]) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[19] <= 1'b1; end
                    if ((cyc - last_act_cyc[sdram_ba]) < 64'(T_RCD)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[20] <= 1'b1; end
                    if (sdram_dq_oe_from_ctrl)  begin violation_cnt <= violation_cnt + 32'd1; viol_mask[21] <= 1'b1; end
                    rd_v_pipe[1] <= 1'b1;
                    rd_d_pipe[1] <= mem[{sdram_ba, active_row[sdram_ba], sdram_addr[7:0]}];
                end

                4'b0100: begin // WRITE
                    if (!init_verified)         begin violation_cnt <= violation_cnt + 32'd1; viol_mask[22] <= 1'b1; end
                    if (!bank_active[sdram_ba]) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[23] <= 1'b1; end
                    if ((cyc - last_act_cyc[sdram_ba]) < 64'(T_RCD)) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[24] <= 1'b1; end
                    if (!sdram_dq_oe_from_ctrl) begin violation_cnt <= violation_cnt + 32'd1; viol_mask[25] <= 1'b1; end
                    begin
                        logic [20:0] waddr;
                        logic [31:0] cur;
                        logic [31:0] nxt;
                        waddr = {sdram_ba, active_row[sdram_ba], sdram_addr[7:0]};
                        cur = mem[waddr];
                        nxt[7:0]   = sdram_dqm[0] ? cur[7:0]   : sdram_dq_from_ctrl[7:0];
                        nxt[15:8]  = sdram_dqm[1] ? cur[15:8]  : sdram_dq_from_ctrl[15:8];
                        nxt[23:16] = sdram_dqm[2] ? cur[23:16] : sdram_dq_from_ctrl[23:16];
                        nxt[31:24] = sdram_dqm[3] ? cur[31:24] : sdram_dq_from_ctrl[31:24];
                        mem[waddr] <= nxt;
                    end
                    last_wr_cyc[sdram_ba] <= cyc;
                end

                default: begin
                    violation_cnt <= violation_cnt + 32'd1;
                    viol_mask[26] <= 1'b1;
                end
            endcase
            end
        end
    end

    /* verilator lint_off UNUSEDSIGNAL */
    logic [2:0] cfg_bl_unused;
    assign cfg_bl_unused = cfg_bl_code;
    /* verilator lint_on UNUSEDSIGNAL */
endmodule
