// TangDeck Phase 4A Top-Level: GW2AR-18 8 MiB Embedded SDRAM Controller + 4-Port Arbiter + Hardware BIST
// Target: Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7) @ 72.000 MHz
// Clocking: rPLL #1 CLKOUT=72.000 MHz (clk_sys), CLKOUTP=O_sdram_clk (phase-shifted). rPLL #2 remains FREE.
// Pins: Embedded SDRAM ports bind via Gowin SiP magic port names (NO .cst entries).
//       MAX98357A pins (51, 54, 55, 56) & MS5351 pins (10, 11, 13) remain unassigned.
`timescale 1ns/1ps

module tangdeck_phase4a_sdram_top #(
    parameter int unsigned SIM_FAST_POR   = 0,
    parameter int unsigned SIM_FAST_INIT  = 0,
    parameter int unsigned SIM_RX_TIMEOUT = 0
) (
    input  logic        clk_27m,
    input  logic        uart_rx,
    output logic        uart_tx,
    input  logic        btn_s1,
    input  logic        btn_s2,
    output logic [5:0]  led_n,

    // GW2AR-18 Embedded 64 Mbit SDR SDRAM Magic Ports (NO .cst entries)
    output logic        O_sdram_clk,
    output logic        O_sdram_cke,
    output logic        O_sdram_cs_n,
    output logic        O_sdram_cas_n,
    output logic        O_sdram_ras_n,
    output logic        O_sdram_wen_n,
    output logic [3:0]  O_sdram_dqm,
    output logic [10:0] O_sdram_addr,
    output logic [1:0]  O_sdram_ba,
    inout  wire  [31:0] IO_sdram_dq
);
`ifdef SDRAM_CL2
    localparam int unsigned CFG_CAS_LATENCY = 2;
`else
    localparam int unsigned CFG_CAS_LATENCY = 3;
`endif

`ifdef SDRAM_RD_EXTRA1
    localparam int unsigned CFG_RD_EXTRA = 1;
`else
    localparam int unsigned CFG_RD_EXTRA = 0;
`endif

/* verilator lint_off UNUSEDPARAM */
`ifdef SDRAM_PSDA_090
    localparam [3:0] CFG_PSDA_NUM = 4'd4;  // "0100" = 90.0 deg
    localparam       CFG_PSDA_STR = "0100";
`elsif SDRAM_PSDA_112
    localparam [3:0] CFG_PSDA_NUM = 4'd5;  // "0101" = 112.5 deg
    localparam       CFG_PSDA_STR = "0101";
`elsif SDRAM_PSDA_157
    localparam [3:0] CFG_PSDA_NUM = 4'd7;  // "0111" = 157.5 deg
    localparam       CFG_PSDA_STR = "0111";
`elsif SDRAM_PSDA_180
    localparam [3:0] CFG_PSDA_NUM = 4'd8;  // "1000" = 180.0 deg
    localparam       CFG_PSDA_STR = "1000";
`elsif SDRAM_PSDA_225
    localparam [3:0] CFG_PSDA_NUM = 4'd10; // "1010" = 225.0 deg
    localparam       CFG_PSDA_STR = "1010";
`elsif SDRAM_PSDA_270
    localparam [3:0] CFG_PSDA_NUM = 4'd12; // "1100" = 270.0 deg
    localparam       CFG_PSDA_STR = "1100";
`else
    localparam [3:0] CFG_PSDA_NUM = 4'd6;  // "0110" = 135.0 deg (calibrated default)
    localparam       CFG_PSDA_STR = "0110";
`endif
/* verilator lint_on UNUSEDPARAM */

    localparam logic [15:0] UART_BIT_TICKS = 16'd24; // 3,000,000 baud @ 72.000 MHz
    localparam int unsigned RX_TIMEOUT_EFF = (SIM_RX_TIMEOUT > 0) ? SIM_RX_TIMEOUT : 720_000;
    localparam int unsigned SDRAM_INIT_CYC = (SIM_FAST_INIT != 0) ? 32 : 15000;
    localparam logic [25:0] HB_HALF_M1     = 26'd35_999_999;
    localparam logic [21:0] STRETCH_CYCLES = 22'd2_880_000;
    localparam logic [15:0] POR_TERM_COUNT = (SIM_FAST_POR != 0) ? 16'd15 : 16'hFFFF;
    localparam logic [19:0] S2_HOLD_TERM   = (SIM_FAST_POR != 0) ? 20'd16 : 20'd540_000;

    localparam logic [31:0] HW_ID_CONST    = 32'h54443441; // "TD4A"
    localparam logic [7:0]  PROTO_VER      = 8'h04;

    logic clk_sys;
    logic clk_sdram_out;
    logic pll_lock;

`ifdef SIM_BYPASS_PLL
    assign clk_sys       = clk_27m;
    assign clk_sdram_out = ~clk_27m;
    assign pll_lock      = 1'b1;
`else
    logic clkoutd_unused, clkoutd3_unused;
    rPLL #(
        .FCLKIN         ("27"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (2),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (7),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (8),
        .PSDA_SEL       (CFG_PSDA_STR),
        .DYN_DA_EN      ("false"),
        .DUTYDA_SEL     ("1000"),
        .CLKOUT_FT_DIR  (1'b1),
        .CLKOUTP_FT_DIR (1'b1),
        .CLKOUT_DLY_STEP(0),
        .CLKOUTP_DLY_STEP(0),
        .CLKFB_SEL      ("internal"),
        .CLKOUT_BYPASS  ("false"),
        .CLKOUTP_BYPASS ("false"),
        .CLKOUTD_BYPASS ("false"),
        .DYN_SDIV_SEL   (2),
        .CLKOUTD_SRC    ("CLKOUT"),
        .CLKOUTD3_SRC   ("CLKOUT"),
        .DEVICE         ("GW2A-18C")
    ) u_rpll (
        .CLKOUT   (clk_sys),
        .LOCK     (pll_lock),
        .CLKOUTP  (clk_sdram_out),
        .CLKOUTD  (clkoutd_unused),
        .CLKOUTD3 (clkoutd3_unused),
        .RESET    (1'b0),
        .RESET_P  (1'b0),
        .CLKIN    (clk_27m),
        .CLKFB    (1'b0),
        .FBDSEL   (6'b000000),
        .IDSEL    (6'b000000),
        .ODSEL    (6'b000000),
        .PSDA     (4'b0000),
        .DUTYDA   (4'b0000),
        .FDLY     (4'b0000)
    );
`endif

    assign O_sdram_clk = clk_sdram_out;

    /* verilator lint_off PROCASSINIT */
    logic [15:0] por_cnt = 16'd0;
    logic        por_done = 1'b0;
    logic        s2_sync1 = 1'b0;
    logic        s2_sync2 = 1'b0;
    logic [19:0] s2_hold_cnt = 20'd0;
    logic        soft_rst_req = 1'b0;
    /* verilator lint_on PROCASSINIT */

    always_ff @(posedge clk_27m) begin
        if (por_cnt < POR_TERM_COUNT) begin
            por_cnt  <= por_cnt + 16'd1;
            por_done <= 1'b0;
        end else begin
            por_done <= 1'b1;
        end

        s2_sync1 <= btn_s2;
        s2_sync2 <= s2_sync1;
        if (s2_sync2) begin
            if (s2_hold_cnt < S2_HOLD_TERM) begin
                s2_hold_cnt  <= s2_hold_cnt + 20'd1;
                soft_rst_req <= 1'b0;
            end else begin
                soft_rst_req <= 1'b1;
            end
        end else begin
            s2_hold_cnt  <= 20'd0;
            soft_rst_req <= 1'b0;
        end
    end

    logic rst_sync_n;
    reset_sync #(.STAGES(3)) u_rst_sync (
        .clk        (clk_sys),
        .async_rst_n(por_done && pll_lock && !soft_rst_req),
        .rst_sync_n (rst_sync_n)
    );

    // UART + FIFOs
    logic [7:0] uart_rx_data, uart_tx_data;
    logic       uart_rx_valid, uart_framing_err, uart_rx_busy_unused;
    logic       uart_tx_valid, uart_tx_ready, uart_tx_busy_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    uart_rx u_uart_rx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (UART_BIT_TICKS),
        .rx_pin        (uart_rx),
        .rx_data       (uart_rx_data),
        .rx_valid      (uart_rx_valid),
        .framing_err   (uart_framing_err),
        .rx_busy       (uart_rx_busy_unused)
    );

    uart_tx u_uart_tx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (UART_BIT_TICKS),
        .tx_data       (uart_tx_data),
        .tx_valid      (uart_tx_valid),
        .tx_ready      (uart_tx_ready),
        .tx_busy       (uart_tx_busy_unused),
        .tx_pin        (uart_tx)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic       rx_fifo_full_unused, rx_fifo_empty, rx_fifo_rd_en, rx_fifo_overflow;
    logic [7:0] rx_fifo_rd_data;
    logic [7:0] rx_fifo_count_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(7)) u_rx_fifo (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .wr_en          (uart_rx_valid),
        .wr_data        (uart_rx_data),
        .full           (rx_fifo_full_unused),
        .rd_en          (rx_fifo_rd_en),
        .rd_data        (rx_fifo_rd_data),
        .empty          (rx_fifo_empty),
        .count          (rx_fifo_count_unused),
        .overflow_pulse (rx_fifo_overflow)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic       tx_fifo_wr_en, tx_fifo_full, tx_fifo_rd_en, tx_fifo_empty, tx_fifo_overflow;
    logic [7:0] tx_fifo_wr_data, tx_fifo_rd_data;
    logic [7:0] tx_fifo_count_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(7)) u_tx_fifo (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .wr_en          (tx_fifo_wr_en),
        .wr_data        (tx_fifo_wr_data),
        .full           (tx_fifo_full),
        .rd_en          (tx_fifo_rd_en),
        .rd_data        (tx_fifo_rd_data),
        .empty          (tx_fifo_empty),
        .count          (tx_fifo_count_unused),
        .overflow_pulse (tx_fifo_overflow)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic tx_rd_pending;
    assign tx_fifo_rd_en = !tx_fifo_empty && !tx_rd_pending;
    assign uart_tx_valid = tx_rd_pending;
    assign uart_tx_data  = tx_fifo_rd_data;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) tx_rd_pending <= 1'b0;
        else if (tx_rd_pending && uart_tx_ready) tx_rd_pending <= 1'b0;
        else if (tx_fifo_rd_en) tx_rd_pending <= 1'b1;
    end

    // GW2AR-18 Embedded SDRAM Controller + 4-Port Arbiter
    logic        sdram_init_done;
    logic [31:0] sdram_refresh_cnt;
    logic        sdram_req_valid, sdram_req_ready, sdram_req_we;
    logic [20:0] sdram_req_addr;
    logic [6:0]  sdram_req_len;
    logic        sdram_wdata_ack, sdram_rdata_valid, sdram_burst_done;
    logic [31:0] sdram_wdata, sdram_rdata;
    logic [3:0]  sdram_wdqm;

    logic [31:0] sdram_dq_out, sdram_dq_in;
    logic        sdram_dq_oe;

`ifdef SIM_BYPASS_PLL
    // In Verilator simulation, IO_sdram_dq driven externally via top or tristate
`endif
    assign IO_sdram_dq = sdram_dq_oe ? sdram_dq_out : 32'hZZZZ_ZZZZ;
    assign sdram_dq_in = IO_sdram_dq;

    gw2ar_sdram_ctrl #(
        .INIT_CYCLES   (SDRAM_INIT_CYC),
        .REF_INTERVAL  (1040),
        .CAS_LATENCY   (CFG_CAS_LATENCY),
        .RD_PIPE_EXTRA (CFG_RD_EXTRA)
    ) u_sdram_ctrl (
        .clk          (clk_sys),
        .rst_n        (rst_sync_n),
        .init_done    (sdram_init_done),
        .refresh_cnt  (sdram_refresh_cnt),
        .req_valid    (sdram_req_valid),
        .req_ready    (sdram_req_ready),
        .req_we       (sdram_req_we),
        .req_addr     (sdram_req_addr),
        .req_len      (sdram_req_len),
        .wdata_ack    (sdram_wdata_ack),
        .wdata        (sdram_wdata),
        .wdqm         (sdram_wdqm),
        .rdata_valid  (sdram_rdata_valid),
        .rdata        (sdram_rdata),
        .burst_done   (sdram_burst_done),
        .sdram_cke    (O_sdram_cke),
        .sdram_cs_n   (O_sdram_cs_n),
        .sdram_ras_n  (O_sdram_ras_n),
        .sdram_cas_n  (O_sdram_cas_n),
        .sdram_wen_n  (O_sdram_wen_n),
        .sdram_ba     (O_sdram_ba),
        .sdram_addr   (O_sdram_addr),
        .sdram_dqm    (O_sdram_dqm),
        .sdram_dq_out (sdram_dq_out),
        .sdram_dq_oe  (sdram_dq_oe),
        .sdram_dq_in  (sdram_dq_in)
    );

    // 4-port Arbiter wires
    logic        p0_req_valid, p0_req_ready, p0_req_we;
    logic [20:0] p0_req_addr;
    logic [6:0]  p0_req_len;
    logic        p0_wdata_ack, p0_rdata_valid, p0_burst_done;
    logic [31:0] p0_wdata, p0_rdata;
    logic [3:0]  p0_wdqm;

    logic        p1_enable, p1_clear, p1_audio_rd_en, p1_audio_empty;
    logic [31:0] p1_audio_rd_data, p1_words_fetched_unused;
    logic [8:0]  p1_fifo_level;
    logic [15:0] p1_fifo_err_cnt;

    logic        p2_enable, p2_clear, p2_audio_rd_en, p2_audio_empty;
    logic [31:0] p2_audio_rd_data, p2_words_fetched_unused;
    logic [8:0]  p2_fifo_level;
    logic [15:0] p2_fifo_err_cnt;

    logic        p3_enable, p3_clear, p3_audio_wr_en, p3_audio_full;
    logic [31:0] p3_audio_wr_data, p3_words_written;
    logic [8:0]  p3_fifo_level;
    logic [15:0] p3_fifo_err_cnt;

    localparam logic [20:0] P1_BASE_ADDR  = 21'h040000;
    localparam logic [20:0] P2_BASE_ADDR  = 21'h0C0000;
    localparam logic [20:0] P3_BASE_ADDR  = 21'h140000;
    localparam logic [21:0] AUDIO_RING_SZ = 22'd4096;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] fifo_err_total;
    assign fifo_err_total = {16'd0, p1_fifo_err_cnt} + {16'd0, p2_fifo_err_cnt} + {16'd0, p3_fifo_err_cnt};
    /* verilator lint_on UNUSEDSIGNAL */

    sdram_arbiter #(.AUDIO_BURST_LEN(32)) u_arb (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .p0_req_valid      (p0_req_valid),
        .p0_req_ready      (p0_req_ready),
        .p0_req_we         (p0_req_we),
        .p0_req_addr       (p0_req_addr),
        .p0_req_len        (p0_req_len),
        .p0_wdata_ack      (p0_wdata_ack),
        .p0_wdata          (p0_wdata),
        .p0_wdqm           (p0_wdqm),
        .p0_rdata_valid    (p0_rdata_valid),
        .p0_rdata          (p0_rdata),
        .p0_burst_done     (p0_burst_done),
        .p1_enable         (p1_enable),
        .p1_clear          (p1_clear),
        .p1_base_addr      (P1_BASE_ADDR),
        .p1_ring_words     (AUDIO_RING_SZ),
        .p1_audio_rd_en    (p1_audio_rd_en),
        .p1_audio_rd_data  (p1_audio_rd_data),
        .p1_audio_empty    (p1_audio_empty),
        .p1_fifo_level     (p1_fifo_level),
        .p1_words_fetched  (p1_words_fetched_unused),
        .p1_fifo_err_cnt   (p1_fifo_err_cnt),
        .p2_enable         (p2_enable),
        .p2_clear          (p2_clear),
        .p2_base_addr      (P2_BASE_ADDR),
        .p2_ring_words     (AUDIO_RING_SZ),
        .p2_audio_rd_en    (p2_audio_rd_en),
        .p2_audio_rd_data  (p2_audio_rd_data),
        .p2_audio_empty    (p2_audio_empty),
        .p2_fifo_level     (p2_fifo_level),
        .p2_words_fetched  (p2_words_fetched_unused),
        .p2_fifo_err_cnt   (p2_fifo_err_cnt),
        .p3_enable         (p3_enable),
        .p3_clear          (p3_clear),
        .p3_base_addr      (P3_BASE_ADDR),
        .p3_ring_words     (AUDIO_RING_SZ),
        .p3_audio_wr_en    (p3_audio_wr_en),
        .p3_audio_wr_data  (p3_audio_wr_data),
        .p3_audio_full     (p3_audio_full),
        .p3_fifo_level     (p3_fifo_level),
        .p3_words_written  (p3_words_written),
        .p3_fifo_err_cnt   (p3_fifo_err_cnt),
        .sdram_init_done   (sdram_init_done),
        .sdram_req_valid   (sdram_req_valid),
        .sdram_req_ready   (sdram_req_ready),
        .sdram_req_we      (sdram_req_we),
        .sdram_req_addr    (sdram_req_addr),
        .sdram_req_len     (sdram_req_len),
        .sdram_wdata_ack   (sdram_wdata_ack),
        .sdram_wdata       (sdram_wdata),
        .sdram_wdqm        (sdram_wdqm),
        .sdram_rdata_valid (sdram_rdata_valid),
        .sdram_rdata       (sdram_rdata),
        .sdram_burst_done  (sdram_burst_done)
    );

    // =========================================================================
    // On-Chip 72.000 MHz SDRAM BIST & Bandwidth Engine (Tests 1..6)
    // =========================================================================
    function automatic logic [31:0] xs32(input logic [31:0] x);
        logic [31:0] x1, x2;
        x1 = x ^ (x << 13);
        x2 = x1 ^ (x1 >> 17);
        return x2 ^ (x2 << 5);
    endfunction

    // Deterministic address-tag function (reversible, zero collision even under random overwrites)
    function automatic logic [31:0] addr_tag(input logic [20:0] a);
        return {a, 11'h5A5} ^ 32'h9E37_79B9;
    endfunction

    typedef enum logic [4:0] {
        B_IDLE        = 5'd0,
        B_BURST_ISSUE = 5'd1,
        B_BURST_WAIT  = 5'd2,
        B_STEP_NEXT   = 5'd3,
        B_WAIT_TIMER  = 5'd4,
        B_P5_WARMUP   = 5'd5,
        B_P5_RUN      = 5'd6,
        B_P5_DRAIN    = 5'd7,
        B_DONE        = 5'd8
    } bist_state_t;

    bist_state_t bstate;
    logic        bist_start_pulse;
    logic [7:0]  bist_cmd_test_id, bist_cmd_arg0;
    logic [7:0]  cur_test_id, cur_arg0;
    logic [3:0]  sub_phase;
    logic        bist_running, bist_done;

    logic [31:0] b_err_cnt, b_words_done, b_cycles_a, b_cycles_b;
    logic [31:0] b_first_addr, b_first_exp, b_first_got;
    logic [31:0] b_fifo_err_lat;

    logic [21:0] op_idx, op_rem;
    logic        op_is_last;
    logic [20:0] cur_burst_addr;
    logic [6:0]  cur_burst_len, burst_word_i;
    logic        cur_burst_we;
    logic [31:0] lfsr_data, lfsr_addr;
    logic [31:0] timer_cnt;
    logic [10:0] audio_div;
    logic [31:0] audio_tick_idx, p3_target_words;
    logic [31:0] p0_rng_st;
    logic        p0_busy;
    logic        p1_warm_ok, p2_warm_ok, p3_drain_low_q;
    logic        p1_empty_q, p2_empty_q, p3_full_q;
    logic [31:0] p5_p1_got, p5_p2_got, p5_exp_a, p5_exp_b;
    logic [20:0] p5_chk_addr_a, p5_chk_addr_b;
    logic        p5_sample_taken, p5_err_a_q, p5_err_b_q;
    logic        ret_done_q, soak5_done_q, drain_wait_q, drain_to_q;
    logic [31:0] timer_cnt_d1;
    logic        latch_cycles_a_q, latch_cycles_b_q, latch_cycles_b_tick_q;

    localparam logic [31:0] RETENTION_CYC = (SIM_FAST_INIT != 0) ? 32'd2000 : 32'd144_000_000;
    localparam logic [31:0] SOAK5_CYC     = (SIM_FAST_INIT != 0) ? 32'd36000 : 32'd360_000_000;

    function automatic logic [31:0] calc_wdata(
        input logic        is_lfsr,
        input logic        is_pat,
        input logic        is_p5,
        input logic [3:0]  sph,
        input logic [20:0] addr,
        input logic [31:0] lfsr,
        input logic [31:0] wmask,
        input logic        is_oi_zero,
        input logic [20:0] oi_low
    );
        if (is_lfsr) begin
            return lfsr;
        end else if (is_pat) begin
            case (sph)
                4'd0:    return (addr[0] ^ addr[19]) ? 32'hAA55AA55 : 32'h55AA55AA;
                4'd2:    return addr[5] ? ~wmask : wmask;
                4'd4:    return is_oi_zero ? 32'h5A00_FF00 : (32'hA500_0000 | {11'd0, oi_low});
                4'd6:    return 32'h11223344;
                4'd7:    return 32'hAABBCCDD;
                default: return 32'h55667788;
            endcase
        end else if (is_p5) begin
            if (sph == 4'd0)      return 32'hDADA_0000 ^ {20'd0, addr[11:0]};
            else if (sph == 4'd1) return 32'hDBDB_0000 ^ {20'd0, addr[11:0]};
            else                  return addr_tag(addr);
        end else begin
            return addr_tag(addr);
        end
    endfunction

    logic [20:0] word_addr_reg;
    logic [31:0] walk_mask;
    logic [11:0] p3_wrap_rem;
    logic [19:0] p3_pass_hi, p3_pass_lo;
    logic        chk_valid;
    logic [31:0] chk_got, chk_exp;
    logic [20:0] chk_addr;
    logic        b_err_seen;
    logic        chk2_err;
    logic [31:0] chk2_got, chk2_exp;
    logic [20:0] chk2_addr;
    logic        tid_lfsr, tid_pat, tid_p5, op_idx_zero;

    // Registered write data/dqm (breaks cross-chip path to IOB sdram_dq_out FF) + separate read expected generator
    logic [31:0] p0_wdata_reg;
    logic [3:0]  p0_wdqm_reg;
    logic [31:0] exp_rdata_word;

    always_comb begin
        logic [11:0] p3_s;
        logic [31:0] p3_idx_exp;
        p3_s       = word_addr_reg[11:0];
        p3_idx_exp = ((p3_s < p3_wrap_rem) || (p3_pass_hi == 20'd0))
                     ? {p3_pass_hi, p3_s}
                     : {p3_pass_lo, p3_s};
        exp_rdata_word = lfsr_data;
        if (tid_lfsr) begin
            exp_rdata_word = lfsr_data;
        end else if (tid_pat) begin
            case (sub_phase)
                4'd1:    exp_rdata_word = (word_addr_reg[0] ^ word_addr_reg[19]) ? 32'hAA55AA55 : 32'h55AA55AA;
                4'd3:    exp_rdata_word = word_addr_reg[5] ? ~walk_mask : walk_mask;
                4'd5:    exp_rdata_word = op_idx_zero ? 32'h5A00_FF00 : (32'hA500_0000 | {11'd0, op_idx[20:0]});
                4'd8:    exp_rdata_word = 32'h11BB33DD;
                default: exp_rdata_word = 32'h55BB77DD;
            endcase
        end else if (tid_p5) begin
            if (sub_phase == 4'd4) begin
                exp_rdata_word = 32'hECEC_0000 ^ p3_idx_exp;
            end else begin
                exp_rdata_word = addr_tag(word_addr_reg);
            end
        end else begin
            exp_rdata_word = addr_tag(word_addr_reg);
        end
    end

    assign p0_wdata = p0_wdata_reg;
    assign p0_wdqm  = p0_wdqm_reg;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            bstate           <= B_IDLE;
            cur_test_id      <= 8'd0;
            cur_arg0         <= 8'd0;
            sub_phase        <= 4'd0;
            bist_running     <= 1'b0;
            bist_done        <= 1'b0;
            b_err_cnt        <= 32'd0;
            b_words_done     <= 32'd0;
            b_first_addr     <= 32'd0;
            b_first_exp      <= 32'd0;
            b_first_got      <= 32'd0;
            b_fifo_err_lat   <= 32'd0;
            p0_req_valid     <= 1'b0;
            p0_req_we        <= 1'b0;
            p0_req_addr      <= 21'd0;
            p0_req_len       <= 7'd1;
            p1_enable        <= 1'b0;
            p1_clear         <= 1'b0;
            p1_audio_rd_en   <= 1'b0;
            p2_enable        <= 1'b0;
            p2_clear         <= 1'b0;
            p2_audio_rd_en   <= 1'b0;
            p3_enable        <= 1'b0;
            p3_clear         <= 1'b0;
            p3_audio_wr_en   <= 1'b0;
            p3_audio_wr_data <= 32'd0;
            op_idx           <= 22'd0;
            op_rem           <= 22'd0;
            op_is_last       <= 1'b1;
            cur_burst_addr   <= 21'd0;
            cur_burst_len    <= 7'd1;
            burst_word_i     <= 7'd0;
            cur_burst_we     <= 1'b0;
            lfsr_data        <= 32'h13579BDF;
            lfsr_addr        <= 32'h2468ACE1;
            timer_cnt        <= 32'd0;
            audio_div        <= 11'd0;
            audio_tick_idx   <= 32'd0;
            p3_target_words  <= 32'd0;
            p0_rng_st        <= 32'hCAFEBABE;
            p0_busy          <= 1'b0;
            p1_warm_ok       <= 1'b0;
            p2_warm_ok       <= 1'b0;
            p3_drain_low_q   <= 1'b1;
            p1_empty_q       <= 1'b1;
            p2_empty_q       <= 1'b1;
            p3_full_q        <= 1'b0;
            p5_p1_got        <= 32'd0;
            p5_p2_got        <= 32'd0;
            p5_exp_a         <= 32'd0;
            p5_exp_b         <= 32'd0;
            p5_chk_addr_a    <= 21'd0;
            p5_chk_addr_b    <= 21'd0;
            p5_sample_taken  <= 1'b0;
            p5_err_a_q       <= 1'b0;
            p5_err_b_q       <= 1'b0;
            ret_done_q       <= 1'b0;
            soak5_done_q     <= 1'b0;
            drain_wait_q     <= 1'b0;
            drain_to_q       <= 1'b0;
            latch_cycles_a_q <= 1'b0;
            latch_cycles_b_q <= 1'b0;
            latch_cycles_b_tick_q <= 1'b0;
            word_addr_reg    <= 21'd0;
            walk_mask        <= 32'd1;
            p3_wrap_rem      <= 12'd0;
            p3_pass_hi       <= 20'd0;
            p3_pass_lo       <= 20'd0;
            chk_valid        <= 1'b0;
            chk_got          <= 32'd0;
            chk_exp          <= 32'd0;
            chk_addr         <= 21'd0;
            b_err_seen       <= 1'b0;
            chk2_err         <= 1'b0;
            chk2_got         <= 32'd0;
            chk2_exp         <= 32'd0;
            chk2_addr        <= 21'd0;
            tid_lfsr         <= 1'b0;
            tid_pat          <= 1'b0;
            tid_p5           <= 1'b0;
            op_idx_zero      <= 1'b1;
            p0_wdata_reg     <= 32'd0;
            p0_wdqm_reg      <= 4'b0000;
        end else begin
            chk_valid      <= 1'b0;
            p1_clear       <= 1'b0;
            p2_clear       <= 1'b0;
            p3_clear       <= 1'b0;
            p1_audio_rd_en <= 1'b0;
            p2_audio_rd_en <= 1'b0;
            p3_audio_wr_en <= 1'b0;
            p5_err_a_q     <= 1'b0;
            p5_err_b_q     <= 1'b0;
            latch_cycles_a_q      <= 1'b0;
            latch_cycles_b_q      <= 1'b0;
            latch_cycles_b_tick_q <= 1'b0;

            p1_warm_ok     <= (p1_fifo_level >= 9'd128);
            p2_warm_ok     <= (p2_fifo_level >= 9'd128);
            p3_drain_low_q <= (p3_fifo_level < 9'd32);
            p1_empty_q     <= p1_audio_empty;
            p2_empty_q     <= p2_audio_empty;
            p3_full_q      <= p3_audio_full;

            chk2_err  <= chk_valid && (chk_got != chk_exp);
            chk2_got  <= chk_got;
            chk2_exp  <= chk_exp;
            chk2_addr <= chk_addr;

            if (chk2_err || p5_err_a_q || p5_err_b_q) begin
                if (!b_err_seen) begin
                    b_err_seen   <= 1'b1;
                    b_first_addr <= chk2_err ? {11'd0, chk2_addr} : (p5_err_a_q ? {11'd0, p5_chk_addr_a} : {11'd0, p5_chk_addr_b});
                    b_first_exp  <= chk2_err ? chk2_exp : (p5_err_a_q ? p5_exp_a : p5_exp_b);
                    b_first_got  <= chk2_err ? chk2_got : (p5_err_a_q ? p5_p1_got : p5_p2_got);
                end
                b_err_cnt <= b_err_cnt + {30'd0, chk2_err} + {30'd0, p5_err_a_q} + {30'd0, p5_err_b_q};
            end

            if (p0_req_valid && p0_req_ready) begin
                p0_req_valid <= 1'b0;
            end

            if (bist_start_pulse && sdram_init_done) begin
                cur_test_id    <= bist_cmd_test_id;
                cur_arg0       <= bist_cmd_arg0;
                tid_lfsr       <= (bist_cmd_test_id == 8'd1) || (bist_cmd_test_id == 8'd4);
                tid_pat        <= (bist_cmd_test_id == 8'd2);
                tid_p5         <= (bist_cmd_test_id == 8'd5);
                sub_phase      <= 4'd0;
                bist_running   <= 1'b1;
                bist_done      <= 1'b0;
                b_err_cnt      <= 32'd0;
                b_err_seen     <= 1'b0;
                chk2_err       <= 1'b0;
                p5_sample_taken<= 1'b0;
                p5_err_a_q     <= 1'b0;
                p5_err_b_q     <= 1'b0;
                ret_done_q     <= 1'b0;
                soak5_done_q   <= 1'b0;
                drain_wait_q   <= 1'b0;
                drain_to_q     <= 1'b0;
                latch_cycles_a_q      <= 1'b0;
                latch_cycles_b_q      <= 1'b0;
                latch_cycles_b_tick_q <= 1'b0;
                b_words_done   <= 32'd0;
                b_first_addr   <= 32'd0;
                b_first_exp    <= 32'd0;
                b_first_got    <= 32'd0;
                b_fifo_err_lat <= 32'd0;
                op_idx         <= 22'd0;
                op_idx_zero    <= 1'b1;
                burst_word_i   <= 7'd0;
                timer_cnt      <= 32'd0;
                lfsr_data      <= 32'h13579BDF;
                lfsr_addr      <= 32'h2468ACE1;
                p1_enable      <= 1'b0;
                p2_enable      <= 1'b0;
                p3_enable      <= 1'b0;
                p1_clear       <= 1'b1;
                p2_clear       <= 1'b1;
                p3_clear       <= 1'b1;
                p0_busy        <= 1'b0;
                walk_mask      <= 32'd1;
                chk_valid      <= 1'b0;

                case (bist_cmd_test_id)
                    8'd1, 8'd4: begin // Full 8 MiB (2,097,152 words in 32,768 bursts of 64 words)
                        op_rem         <= 22'd32767;
                        op_is_last     <= 1'b0;
                        cur_burst_addr <= 21'd0;
                        cur_burst_len  <= 7'd64;
                        cur_burst_we   <= 1'b1;
                        bstate         <= B_BURST_ISSUE;
                    end
                    8'd2: begin // Integrity patterns
                        op_rem         <= 22'd255;
                        op_is_last     <= 1'b0;
                        cur_burst_addr <= 21'd0;
                        cur_burst_len  <= 7'd64;
                        cur_burst_we   <= 1'b1;
                        bstate         <= B_BURST_ISSUE;
                    end
                    8'd3: begin // 32,768 random page/bank-crossing bursts (~278k words >= 250k)
                        op_rem         <= 22'd32767;
                        op_is_last     <= 1'b0;
                        cur_burst_addr <= {lfsr_addr[20:8], 4'b1111, lfsr_addr[3:0]}; // biases cols 240..255!
                        cur_burst_len  <= 7'd1 + {3'd0, lfsr_addr[3:0]};
                        cur_burst_we   <= 1'b1;
                        bstate         <= B_BURST_ISSUE;
                    end
                    8'd5: begin // Seed Deck A (4096 words in 64x64 bursts) first
                        op_rem         <= 22'd63;
                        op_is_last     <= 1'b0;
                        cur_burst_addr <= P1_BASE_ADDR;
                        cur_burst_len  <= 7'd64;
                        cur_burst_we   <= 1'b1;
                        bstate         <= B_BURST_ISSUE;
                    end
                    default: begin // Test 6 bandwidth (arg0 = 0..3)
                        if (bist_cmd_arg0 == 8'd0 || bist_cmd_arg0 == 8'd1) begin
                            op_rem         <= 22'd32767;
                            op_is_last     <= 1'b0;
                            cur_burst_addr <= 21'd0;
                            cur_burst_len  <= 7'd64;
                            cur_burst_we   <= (bist_cmd_arg0 == 8'd0);
                        end else if (bist_cmd_arg0 == 8'd2) begin
                            op_rem         <= 22'd32767;
                            op_is_last     <= 1'b0;
                            cur_burst_addr <= 21'd0;
                            cur_burst_len  <= 7'd32;
                            cur_burst_we   <= 1'b1;
                        end else begin
                            op_rem         <= 22'd262143;
                            op_is_last     <= 1'b0;
                            cur_burst_addr <= lfsr_addr[20:0];
                            cur_burst_len  <= 7'd1;
                            cur_burst_we   <= lfsr_addr[21];
                        end
                        bstate <= B_BURST_ISSUE;
                    end
                endcase
            end else if (bist_running) begin
                timer_cnt    <= timer_cnt + 32'd1;
                ret_done_q   <= (timer_cnt >= (RETENTION_CYC - 32'd1));
                soak5_done_q <= (timer_cnt >= (SOAK5_CYC - 32'd1));
                drain_wait_q <= (timer_cnt >= 32'd299);
                drain_to_q   <= (timer_cnt >= 32'd1999);

                case (bstate)
                    B_BURST_ISSUE: begin
                        p0_req_valid  <= 1'b1;
                        p0_req_we     <= cur_burst_we;
                        p0_req_addr   <= cur_burst_addr;
                        p0_req_len    <= cur_burst_len;
                        word_addr_reg <= cur_burst_addr;
                        p0_wdata_reg  <= calc_wdata(tid_lfsr, tid_pat, tid_p5, sub_phase, cur_burst_addr, lfsr_data, walk_mask, op_idx_zero, op_idx[20:0]);
                        p0_wdqm_reg   <= (tid_pat && sub_phase == 4'd7) ? 4'b1010 :
                                         ((tid_pat && sub_phase == 4'd9) ? 4'b0101 : 4'b0000);
                        burst_word_i  <= 7'd0;
                        bstate        <= B_BURST_WAIT;
                    end

                    B_BURST_WAIT: begin
                        if (p0_wdata_ack) begin
                            logic [20:0] na;
                            logic [31:0] nl, nw;
                            na = word_addr_reg + 21'd1;
                            nl = xs32(lfsr_data);
                            nw = {walk_mask[30:0], walk_mask[31]};
                            burst_word_i  <= burst_word_i + 7'd1;
                            word_addr_reg <= na;
                            walk_mask     <= nw;
                            b_words_done  <= b_words_done + 32'd1;
                            lfsr_data     <= nl;
                            p0_wdata_reg  <= calc_wdata(tid_lfsr, tid_pat, tid_p5, sub_phase, na, nl, nw, op_idx_zero, op_idx[20:0]);
                        end
                        if (p0_rdata_valid) begin
                            if (cur_test_id != 8'd6) begin
                                chk_valid <= 1'b1;
                                chk_got   <= p0_rdata;
                                chk_exp   <= exp_rdata_word;
                                chk_addr  <= word_addr_reg;
                            end
                            burst_word_i  <= burst_word_i + 7'd1;
                            word_addr_reg <= word_addr_reg + 21'd1;
                            walk_mask     <= {walk_mask[30:0], walk_mask[31]};
                            b_words_done  <= b_words_done + 32'd1;
                            lfsr_data     <= xs32(lfsr_data);
                        end
                        if (p0_burst_done) begin
                            bstate <= B_STEP_NEXT;
                        end
                    end

                    B_STEP_NEXT: begin
                        logic [21:0] nxt_op;
                        nxt_op = op_idx + 22'd1;
                        if (!op_is_last) begin
                            op_idx      <= nxt_op;
                            op_idx_zero <= 1'b0;
                            op_rem      <= op_rem - 22'd1;
                            op_is_last  <= (op_rem == 22'd1);
                            if (cur_test_id == 8'd1 || cur_test_id == 8'd4 || cur_test_id == 8'd6) begin
                                if (cur_test_id == 8'd6 && cur_arg0 == 8'd3) begin
                                    logic [31:0] na;
                                    na = xs32(lfsr_addr);
                                    lfsr_addr      <= na;
                                    cur_burst_addr <= na[20:0];
                                    cur_burst_we   <= na[21];
                                end else if (cur_test_id == 8'd6 && cur_arg0 == 8'd2) begin
                                    cur_burst_we   <= ~cur_burst_we;
                                    if (!cur_burst_we) cur_burst_addr <= cur_burst_addr + 21'd32;
                                end else begin
                                    cur_burst_addr <= cur_burst_addr + {14'd0, cur_burst_len};
                                end
                            end else if (cur_test_id == 8'd2) begin
                                if (sub_phase == 4'd0 || sub_phase == 4'd1) begin
                                    // Cover 4 banks: 64 bursts per bank -> bits [7:6] select bank, [5:0] offset
                                    cur_burst_addr <= {nxt_op[7:6], 7'd0, nxt_op[5:0], 6'd0};
                                end else if (sub_phase == 4'd4 || sub_phase == 4'd5) begin
                                    cur_burst_addr <= 21'd1 << (nxt_op[4:0] - 5'd1);
                                end
                            end else if (cur_test_id == 8'd3) begin
                                logic [31:0] na;
                                na = xs32(lfsr_addr);
                                lfsr_addr      <= na;
                                cur_burst_addr <= {na[20:8], 4'b1111, na[3:0]};
                                cur_burst_len  <= 7'd1 + {3'd0, na[3:0]};
                            end else if (cur_test_id == 8'd5) begin
                                cur_burst_addr <= cur_burst_addr + {14'd0, cur_burst_len};
                            end
                            bstate <= B_BURST_ISSUE;
                        end else begin
                            // Sub-phase complete! Advance test state machine
                            case (cur_test_id)
                                8'd1: begin
                                    if (sub_phase == 4'd0) begin
                                        latch_cycles_a_q <= 1'b1;
                                        timer_cnt      <= 32'd0;
                                        ret_done_q     <= 1'b0;
                                        soak5_done_q   <= 1'b0;
                                        drain_wait_q   <= 1'b0;
                                        drain_to_q     <= 1'b0;
                                        sub_phase      <= 4'd1;
                                        op_idx         <= 22'd0;
                                        op_idx_zero    <= 1'b1;
                                        op_rem         <= 22'd32767;
                                        op_is_last     <= 1'b0;
                                        lfsr_data      <= 32'h13579BDF;
                                        cur_burst_addr <= 21'd0;
                                        cur_burst_we   <= 1'b0;
                                        bstate         <= B_BURST_ISSUE;
                                    end else begin
                                        latch_cycles_b_q <= 1'b1;
                                        bist_running <= 1'b0;
                                        bist_done    <= 1'b1;
                                        bstate       <= B_DONE;
                                    end
                                end
                                8'd4: begin
                                    if (sub_phase == 4'd0) begin
                                        latch_cycles_a_q <= 1'b1;
                                        timer_cnt    <= 32'd0;
                                        ret_done_q   <= 1'b0;
                                        soak5_done_q <= 1'b0;
                                        drain_wait_q <= 1'b0;
                                        drain_to_q   <= 1'b0;
                                        sub_phase    <= 4'd1;
                                        bstate       <= B_WAIT_TIMER;
                                    end else begin
                                        latch_cycles_b_q <= 1'b1;
                                        bist_running <= 1'b0;
                                        bist_done    <= 1'b1;
                                        bstate       <= B_DONE;
                                    end
                                end
                                8'd2: begin
                                    sub_phase   <= sub_phase + 4'd1;
                                    op_idx      <= 22'd0;
                                    op_idx_zero <= 1'b1;
                                    case (sub_phase)
                                        4'd0: begin op_rem <= 22'd255; op_is_last <= 1'b0; cur_burst_addr <= 21'd0; cur_burst_len <= 7'd64; cur_burst_we <= 1'b0; bstate <= B_BURST_ISSUE; end
                                        4'd1: begin op_rem <= 22'd0;   op_is_last <= 1'b1; cur_burst_addr <= 21'd0; cur_burst_len <= 7'd64; cur_burst_we <= 1'b1; bstate <= B_BURST_ISSUE; end
                                        4'd2: begin op_rem <= 22'd0;   op_is_last <= 1'b1; cur_burst_addr <= 21'd0; cur_burst_len <= 7'd64; cur_burst_we <= 1'b0; bstate <= B_BURST_ISSUE; end
                                        4'd3: begin op_rem <= 22'd21;  op_is_last <= 1'b0; cur_burst_addr <= 21'd0; cur_burst_len <= 7'd1;  cur_burst_we <= 1'b1; bstate <= B_BURST_ISSUE; end
                                        4'd4: begin op_rem <= 22'd21;  op_is_last <= 1'b0; cur_burst_addr <= 21'd0; cur_burst_len <= 7'd1;  cur_burst_we <= 1'b0; bstate <= B_BURST_ISSUE; end
                                        4'd5: begin op_rem <= 22'd0; op_is_last <= 1'b1; cur_burst_addr <= 21'h100; cur_burst_len <= 7'd1; cur_burst_we <= 1'b1; bstate <= B_BURST_ISSUE; end
                                        4'd6: begin op_rem <= 22'd0; op_is_last <= 1'b1; cur_burst_addr <= 21'h100; cur_burst_len <= 7'd1; cur_burst_we <= 1'b1; bstate <= B_BURST_ISSUE; end
                                        4'd7: begin op_rem <= 22'd0; op_is_last <= 1'b1; cur_burst_addr <= 21'h100; cur_burst_len <= 7'd1; cur_burst_we <= 1'b0; bstate <= B_BURST_ISSUE; end
                                        4'd8: begin op_rem <= 22'd0; op_is_last <= 1'b1; cur_burst_addr <= 21'h100; cur_burst_len <= 7'd1; cur_burst_we <= 1'b1; bstate <= B_BURST_ISSUE; end
                                        4'd9: begin op_rem <= 22'd0; op_is_last <= 1'b1; cur_burst_addr <= 21'h100; cur_burst_len <= 7'd1; cur_burst_we <= 1'b0; bstate <= B_BURST_ISSUE; end
                                        default: begin
                                            latch_cycles_a_q <= 1'b1;
                                            bist_running <= 1'b0;
                                            bist_done    <= 1'b1;
                                            bstate       <= B_DONE;
                                        end
                                    endcase
                                end
                                8'd3: begin
                                    if (sub_phase == 4'd0) begin
                                        latch_cycles_a_q <= 1'b1;
                                        timer_cnt      <= 32'd0;
                                        ret_done_q     <= 1'b0;
                                        soak5_done_q   <= 1'b0;
                                        drain_wait_q   <= 1'b0;
                                        drain_to_q     <= 1'b0;
                                        sub_phase      <= 4'd1;
                                        op_idx         <= 22'd0;
                                        op_idx_zero    <= 1'b1;
                                        op_rem         <= 22'd32767;
                                        op_is_last     <= 1'b0;
                                        lfsr_addr      <= 32'h2468ACE1;
                                        cur_burst_addr <= {lfsr_addr_seed[20:8], 4'b1111, lfsr_addr_seed[3:0]};
                                        cur_burst_len  <= 7'd1 + {3'd0, lfsr_addr_seed[3:0]};
                                        cur_burst_we   <= 1'b0;
                                        bstate         <= B_BURST_ISSUE;
                                    end else begin
                                        latch_cycles_b_q <= 1'b1;
                                        bist_running <= 1'b0;
                                        bist_done    <= 1'b1;
                                        bstate       <= B_DONE;
                                    end
                                end
                                8'd5: begin
                                    if (sub_phase == 4'd0) begin
                                        sub_phase      <= 4'd1;
                                        op_idx         <= 22'd0;
                                        op_idx_zero    <= 1'b1;
                                        op_rem         <= 22'd63;
                                        op_is_last     <= 1'b0;
                                        cur_burst_addr <= P2_BASE_ADDR;
                                        cur_burst_len  <= 7'd64;
                                        cur_burst_we   <= 1'b1;
                                        bstate         <= B_BURST_ISSUE;
                                    end else if (sub_phase == 4'd1) begin
                                        sub_phase      <= 4'd2;
                                        op_idx         <= 22'd0;
                                        op_idx_zero    <= 1'b1;
                                        op_rem         <= 22'd63; // 64 * 64 = 4096 Bank 3 seed words
                                        op_is_last     <= 1'b0;
                                        cur_burst_addr <= 21'h180000;
                                        cur_burst_len  <= 7'd64;
                                        cur_burst_we   <= 1'b1;
                                        bstate         <= B_BURST_ISSUE;
                                    end else if (sub_phase == 4'd2) begin
                                        sub_phase      <= 4'd3;
                                        p1_enable      <= 1'b1;
                                        p2_enable      <= 1'b1;
                                        p3_enable      <= 1'b1;
                                        timer_cnt      <= 32'd0;
                                        ret_done_q     <= 1'b0;
                                        soak5_done_q   <= 1'b0;
                                        drain_wait_q   <= 1'b0;
                                        drain_to_q     <= 1'b0;
                                        audio_div      <= 11'd0;
                                        audio_tick_idx <= 32'd0;
                                        p0_rng_st      <= 32'hCAFEBABE;
                                        p0_busy        <= 1'b0;
                                        bstate         <= B_P5_WARMUP;
                                    end else begin
                                        // Finished P3 SDRAM record verification!
                                        latch_cycles_b_tick_q <= 1'b1;
                                        b_fifo_err_lat <= fifo_err_total;
                                        bist_running   <= 1'b0;
                                        bist_done      <= 1'b1;
                                        bstate         <= B_DONE;
                                    end
                                end
                                default: begin // Test 6 complete
                                    latch_cycles_a_q <= 1'b1;
                                    bist_running <= 1'b0;
                                    bist_done    <= 1'b1;
                                    bstate       <= B_DONE;
                                end
                            endcase
                        end
                    end

                    B_WAIT_TIMER: begin
                        // Test 4: 2.000 s @ 72 MHz = 144,000,000 cycles (2000 in fast sim)
                        if (ret_done_q) begin
                            timer_cnt      <= 32'd0;
                            ret_done_q     <= 1'b0;
                            soak5_done_q   <= 1'b0;
                            drain_wait_q   <= 1'b0;
                            drain_to_q     <= 1'b0;
                            op_idx         <= 22'd0;
                            op_idx_zero    <= 1'b1;
                            op_rem         <= 22'd32767;
                            op_is_last     <= 1'b0;
                            lfsr_data      <= 32'h13579BDF;
                            cur_burst_addr <= 21'd0;
                            cur_burst_len  <= 7'd64;
                            cur_burst_we   <= 1'b0;
                            bstate         <= B_BURST_ISSUE;
                        end
                    end

                    B_P5_WARMUP: begin
                        if (p1_warm_ok && p2_warm_ok) begin
                            timer_cnt    <= 32'd0;
                            ret_done_q   <= 1'b0;
                            soak5_done_q <= 1'b0;
                            drain_wait_q <= 1'b0;
                            drain_to_q   <= 1'b0;
                            audio_div    <= 11'd0;
                            bstate       <= B_P5_RUN;
                        end
                    end

                    B_P5_RUN: begin
                        // 5.000 s @ 72 MHz = 360,000,000 cycles (36000 in fast sim)
                        if (audio_div == 11'd1499) audio_div <= 11'd0;
                        else audio_div <= audio_div + 11'd1;

                        if (audio_div == 11'd0) begin
                            if (p1_empty_q || p2_empty_q || p3_full_q) begin
                                b_err_cnt <= b_err_cnt + 32'd1;
                            end else begin
                                p1_audio_rd_en   <= 1'b1;
                                p2_audio_rd_en   <= 1'b1;
                                p3_audio_wr_en   <= 1'b1;
                                p3_audio_wr_data <= 32'hECEC_0000 ^ audio_tick_idx;
                                p5_p1_got        <= p1_audio_rd_data;
                                p5_p2_got        <= p2_audio_rd_data;
                                p5_exp_a         <= 32'hDADA_0000 ^ {20'd0, audio_tick_idx[11:0]};
                                p5_exp_b         <= 32'hDBDB_0000 ^ {20'd0, audio_tick_idx[11:0]};
                                p5_chk_addr_a    <= P1_BASE_ADDR + {9'd0, audio_tick_idx[11:0]};
                                p5_chk_addr_b    <= P2_BASE_ADDR + {9'd0, audio_tick_idx[11:0]};
                                p5_sample_taken  <= 1'b1;
                                audio_tick_idx   <= audio_tick_idx + 32'd1;
                                b_words_done     <= b_words_done + 32'd1;
                            end
                        end else if (audio_div == 11'd1) begin
                            if (p5_sample_taken) begin
                                p5_err_a_q <= (p5_p1_got != p5_exp_a);
                            end
                        end else if (audio_div == 11'd2) begin
                            if (p5_sample_taken) begin
                                p5_err_b_q      <= (p5_p2_got != p5_exp_b);
                                p5_sample_taken <= 1'b0;
                            end
                        end

                        // Concurrent Port 0 random R/W in Bank 3 [0x180000 .. 0x180FFF]
                        if (!p0_busy) begin
                            logic [31:0] nr;
                            logic [20:0] pa;
                            nr            = xs32(p0_rng_st);
                            pa            = 21'h180000 + {10'd0, nr[10:0]};
                            p0_rng_st     <= nr;
                            p0_busy       <= 1'b1;
                            word_addr_reg <= pa;
                            p0_wdata_reg  <= addr_tag(pa);
                            p0_wdqm_reg   <= 4'b0000;
                            p0_req_valid  <= 1'b1;
                            p0_req_we     <= nr[15];
                            p0_req_addr   <= pa;
                            p0_req_len    <= 7'd1 + {4'd0, nr[14:12]};
                        end else begin
                            if (p0_wdata_ack) begin
                                logic [20:0] na;
                                na = word_addr_reg + 21'd1;
                                word_addr_reg <= na;
                                p0_wdata_reg  <= addr_tag(na);
                                b_words_done  <= b_words_done + 32'd1;
                            end
                            if (p0_rdata_valid) begin
                                chk_valid     <= 1'b1;
                                chk_got       <= p0_rdata;
                                chk_exp       <= exp_rdata_word;
                                chk_addr      <= word_addr_reg;
                                word_addr_reg <= word_addr_reg + 21'd1;
                                b_words_done  <= b_words_done + 32'd1;
                            end
                            if (p0_burst_done) p0_busy <= 1'b0;
                        end

                        if (soak5_done_q) begin
                            latch_cycles_a_q <= 1'b1;
                            b_fifo_err_lat <= fifo_err_total;
                            p1_enable  <= 1'b0;
                            p2_enable  <= 1'b0;
                            bstate     <= B_P5_DRAIN;
                            timer_cnt  <= 32'd0;
                            ret_done_q   <= 1'b0;
                            soak5_done_q <= 1'b0;
                            drain_wait_q <= 1'b0;
                            drain_to_q   <= 1'b0;
                        end
                    end

                    B_P5_DRAIN: begin
                        // Finish in-flight P0 burst & let P3 flush remaining 32-word chunks
                        if (p0_busy) begin
                            if (p0_wdata_ack) begin
                                word_addr_reg <= word_addr_reg + 21'd1;
                            end
                            if (p0_rdata_valid) begin
                                word_addr_reg <= word_addr_reg + 21'd1;
                            end
                            if (p0_burst_done) p0_busy <= 1'b0;
                        end else if (p3_drain_low_q || drain_to_q) begin
                            p3_enable <= 1'b0;
                            // Wait briefly for arbiter idle then read back P3 ring buffer from SDRAM
                            if (!p3_enable && drain_wait_q) begin
                                logic [21:0] p5_lim;
                                p5_lim          = (p3_words_written >= 32'd4096) ? 22'd128 : {15'd0, p3_words_written[11:5]};
                                p3_target_words <= p3_words_written;
                                p3_wrap_rem     <= p3_words_written[11:0];
                                p3_pass_hi      <= p3_words_written[31:12];
                                p3_pass_lo      <= p3_words_written[31:12] - 20'd1;
                                sub_phase       <= 4'd4;
                                op_idx          <= 22'd0;
                                op_idx_zero     <= 1'b1;
                                op_rem          <= (p5_lim > 22'd0) ? (p5_lim - 22'd1) : 22'd0;
                                op_is_last      <= (p5_lim <= 22'd1);
                                cur_burst_addr  <= P3_BASE_ADDR;
                                cur_burst_len   <= 7'd32;
                                cur_burst_we    <= 1'b0;
                                bstate          <= (p3_words_written >= 32'd32) ? B_BURST_ISSUE : B_DONE;
                            end
                        end
                    end

                    B_DONE: begin
                        // Hold results until next command
                    end

                    default: bstate <= B_IDLE;
                endcase
            end
        end
    end

    // Dedicated decoupled cycle-counter latch block (keeps timer_cnt/bstate off 32-bit b_cycles_* muxes)
    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            timer_cnt_d1 <= 32'd0;
            b_cycles_a   <= 32'd0;
            b_cycles_b   <= 32'd0;
        end else begin
            timer_cnt_d1 <= timer_cnt;
            if (bist_start_pulse && sdram_init_done) begin
                b_cycles_a <= 32'd0;
                b_cycles_b <= 32'd0;
            end else begin
                if (latch_cycles_a_q)           b_cycles_a <= timer_cnt_d1;
                if (latch_cycles_b_q)           b_cycles_b <= timer_cnt_d1;
                else if (latch_cycles_b_tick_q) b_cycles_b <= audio_tick_idx;
            end
        end
    end

    localparam logic [31:0] lfsr_addr_seed = 32'h2468ACE1;
    logic [31:0] p3_target_unused;
    assign p3_target_unused = p3_target_words;

    // =========================================================================
    // UART Protocol v4 Parser & <= 64 B Frame Responder
    // =========================================================================
    typedef enum logic [3:0] {
        ST_SYNC0   = 4'd0,
        ST_SYNC1   = 4'd1,
        ST_VER     = 4'd2,
        ST_CMD     = 4'd3,
        ST_SEQ     = 4'd4,
        ST_LEN     = 4'd5,
        ST_PAYLOAD = 4'd6,
        ST_CRC_HI  = 4'd7,
        ST_CRC_LO  = 4'd8,
        ST_CHECK   = 4'd9,
        ST_EXEC    = 4'd10,
        ST_TX_PREP = 4'd11,
        ST_TX      = 4'd12
    } proto_state_t;

    proto_state_t pstate;
    logic         rx_fetch_pending;
    logic         in_rx_state, rx_byte_valid;
    assign in_rx_state   = (pstate <= ST_CRC_LO);
    assign rx_fifo_rd_en = in_rx_state && !rx_fifo_empty && !rx_fetch_pending;
    assign rx_byte_valid = rx_fetch_pending;

    logic [7:0] rx_buf [0:15];
    logic [7:0] tx_buf [0:47];
    logic [7:0] rx_ver, rx_cmd, rx_seq, rx_len;
    logic [3:0] rx_pay_idx;
    logic [7:0] rx_crc_hi, rx_crc_lo;
    logic [7:0] tx_cmd, tx_len, tx_idx;
    logic [7:0] tx_byte_reg;
    logic       tx_crc_clr_q, tx_crc_en_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0] tx_pay_off;
    /* verilator lint_on UNUSEDSIGNAL */
    assign tx_pay_off = tx_idx - 8'd6;
    logic [7:0]  uart_err_cnt;
    logic [31:0] rx_timeout_cnt;

    logic        crc_clr, crc_en;
    logic [7:0]  crc_data_in;
    logic [15:0] crc_out, crc_next_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    crc16_ccitt u_crc16 (
        .clk     (clk_sys),
        .rst_n   (rst_sync_n),
        .clr     (crc_clr),
        .en      (crc_en),
        .data_in (crc_data_in),
        .crc_out (crc_out),
        .crc_next(crc_next_unused)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    always_comb begin
        tx_fifo_wr_en   = (pstate == ST_TX) && !tx_fifo_full;
        tx_fifo_wr_data = tx_byte_reg;

        crc_clr     = 1'b0;
        crc_en      = 1'b0;
        crc_data_in = 8'h00;

        if (rx_byte_valid) begin
            if (pstate == ST_VER) begin
                crc_clr     = 1'b1;
                crc_en      = 1'b1;
                crc_data_in = rx_fifo_rd_data;
            end else if ((pstate == ST_CMD) || (pstate == ST_SEQ) || (pstate == ST_LEN) || (pstate == ST_PAYLOAD)) begin
                crc_en      = 1'b1;
                crc_data_in = rx_fifo_rd_data;
            end
        end else if (tx_fifo_wr_en) begin
            crc_clr     = tx_crc_clr_q;
            crc_en      = tx_crc_en_q;
            crc_data_in = tx_byte_reg;
        end
    end

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            pstate           <= ST_SYNC0;
            rx_fetch_pending <= 1'b0;
            rx_ver           <= 8'd0;
            rx_cmd           <= 8'd0;
            rx_seq           <= 8'd0;
            rx_len           <= 8'd0;
            rx_pay_idx       <= 4'd0;
            rx_crc_hi        <= 8'd0;
            rx_crc_lo        <= 8'd0;
            tx_cmd           <= 8'd0;
            tx_len           <= 8'd0;
            tx_idx           <= 8'd0;
            tx_byte_reg      <= 8'd0;
            tx_crc_clr_q     <= 1'b0;
            tx_crc_en_q      <= 1'b0;
            uart_err_cnt     <= 8'd0;
            rx_timeout_cnt   <= 32'd0;
            bist_start_pulse <= 1'b0;
            bist_cmd_test_id <= 8'd0;
            bist_cmd_arg0    <= 8'd0;
        end else begin
            rx_fetch_pending <= rx_fifo_rd_en;
            bist_start_pulse <= 1'b0;

            if ((uart_framing_err || rx_fifo_overflow || tx_fifo_overflow) && (uart_err_cnt != 8'hFF)) begin
                uart_err_cnt <= uart_err_cnt + 8'd1;
            end

            if (in_rx_state && (pstate != ST_SYNC0)) begin
                if (rx_byte_valid) rx_timeout_cnt <= 32'd0;
                else if (rx_timeout_cnt >= RX_TIMEOUT_EFF) begin
                    rx_timeout_cnt <= 32'd0;
                    pstate         <= ST_SYNC0;
                    if (uart_err_cnt != 8'hFF) uart_err_cnt <= uart_err_cnt + 8'd1;
                end else begin
                    rx_timeout_cnt <= rx_timeout_cnt + 32'd1;
                end
            end else begin
                rx_timeout_cnt <= 32'd0;
            end

            case (pstate)
                ST_SYNC0: if (rx_byte_valid && (rx_fifo_rd_data == 8'hAA)) pstate <= ST_SYNC1;
                ST_SYNC1: if (rx_byte_valid) begin
                    if (rx_fifo_rd_data == 8'h55) pstate <= ST_VER;
                    else if (rx_fifo_rd_data != 8'hAA) pstate <= ST_SYNC0;
                end
                ST_VER: if (rx_byte_valid) begin rx_ver <= rx_fifo_rd_data; pstate <= ST_CMD; end
                ST_CMD: if (rx_byte_valid) begin rx_cmd <= rx_fifo_rd_data; pstate <= ST_SEQ; end
                ST_SEQ: if (rx_byte_valid) begin rx_seq <= rx_fifo_rd_data; pstate <= ST_LEN; end
                ST_LEN: if (rx_byte_valid) begin
                    rx_len <= rx_fifo_rd_data;
                    rx_pay_idx <= 4'd0;
                    if (rx_fifo_rd_data > 8'd16) begin
                        if (uart_err_cnt != 8'hFF) uart_err_cnt <= uart_err_cnt + 8'd1;
                        pstate <= ST_SYNC0;
                    end else if (rx_fifo_rd_data == 8'd0) pstate <= ST_CRC_HI;
                    else pstate <= ST_PAYLOAD;
                end
                ST_PAYLOAD: if (rx_byte_valid) begin
                    rx_buf[rx_pay_idx] <= rx_fifo_rd_data;
                    if ({4'd0, rx_pay_idx} + 8'd1 >= rx_len) pstate <= ST_CRC_HI;
                    else rx_pay_idx <= rx_pay_idx + 4'd1;
                end
                ST_CRC_HI: if (rx_byte_valid) begin rx_crc_hi <= rx_fifo_rd_data; pstate <= ST_CRC_LO; end
                ST_CRC_LO: if (rx_byte_valid) begin rx_crc_lo <= rx_fifo_rd_data; pstate <= ST_CHECK; end
                ST_CHECK: begin
                    if (crc_out != {rx_crc_hi, rx_crc_lo}) begin
                        if (uart_err_cnt != 8'hFF) uart_err_cnt <= uart_err_cnt + 8'd1;
                        tx_cmd <= 8'hFF; tx_len <= 8'd2; tx_buf[0] <= 8'h01; tx_buf[1] <= rx_cmd;
                        tx_idx <= 8'd0; pstate <= ST_TX_PREP;
                    end else if (rx_ver != PROTO_VER) begin
                        tx_cmd <= 8'hFF; tx_len <= 8'd2; tx_buf[0] <= 8'h02; tx_buf[1] <= rx_ver;
                        tx_idx <= 8'd0; pstate <= ST_TX_PREP;
                    end else begin
                        pstate <= ST_EXEC;
                    end
                end
                ST_EXEC: begin
                    tx_idx <= 8'd0;
                    case (rx_cmd)
                        8'h01: begin // PING -> 8 B payload (16 B wire)
                            tx_cmd    <= 8'h81;
                            tx_len    <= 8'd8;
                            tx_buf[0] <= HW_ID_CONST[31:24];
                            tx_buf[1] <= HW_ID_CONST[23:16];
                            tx_buf[2] <= HW_ID_CONST[15:8];
                            tx_buf[3] <= HW_ID_CONST[7:0];
                            tx_buf[4] <= PROTO_VER;
                            tx_buf[5] <= 8'd72;
                            tx_buf[6] <= CFG_CAS_LATENCY[7:0];
                            tx_buf[7] <= {CFG_RD_EXTRA[3:0], CFG_PSDA_NUM};
                            pstate    <= ST_TX_PREP;
                        end
                        8'h02: begin // RUN_TEST(test_id, arg0)
                            if (rx_len == 8'd2) begin
                                bist_cmd_test_id <= rx_buf[0];
                                bist_cmd_arg0    <= rx_buf[1];
                                bist_start_pulse <= 1'b1;
                                tx_cmd           <= 8'h82;
                                tx_len           <= 8'd2;
                                tx_buf[0]        <= rx_buf[0];
                                tx_buf[1]        <= rx_buf[1];
                                pstate           <= ST_TX_PREP;
                            end else begin
                                tx_cmd <= 8'hFF; tx_len <= 8'd2; tx_buf[0] <= 8'h04; tx_buf[1] <= rx_cmd;
                                pstate <= ST_TX_PREP;
                            end
                        end
                        8'h03: begin // POLL_TEST -> 40 B payload (48 B wire <= 64 B)
                            tx_cmd     <= 8'h83;
                            tx_len     <= 8'd40;
                            tx_buf[0]  <= {CFG_RD_EXTRA[1:0], CFG_CAS_LATENCY[1:0], pll_lock, sdram_init_done, bist_done, bist_running};
                            tx_buf[1]  <= cur_test_id;
                            tx_buf[2]  <= uart_err_cnt;
                            tx_buf[3]  <= {4'd0, CFG_PSDA_NUM};
                            tx_buf[4]  <= b_err_cnt[7:0];
                            tx_buf[5]  <= b_err_cnt[15:8];
                            tx_buf[6]  <= b_err_cnt[23:16];
                            tx_buf[7]  <= b_err_cnt[31:24];
                            tx_buf[8]  <= b_words_done[7:0];
                            tx_buf[9]  <= b_words_done[15:8];
                            tx_buf[10] <= b_words_done[23:16];
                            tx_buf[11] <= b_words_done[31:24];
                            tx_buf[12] <= b_cycles_a[7:0];
                            tx_buf[13] <= b_cycles_a[15:8];
                            tx_buf[14] <= b_cycles_a[23:16];
                            tx_buf[15] <= b_cycles_a[31:24];
                            tx_buf[16] <= b_cycles_b[7:0];
                            tx_buf[17] <= b_cycles_b[15:8];
                            tx_buf[18] <= b_cycles_b[23:16];
                            tx_buf[19] <= b_cycles_b[31:24];
                            tx_buf[20] <= b_first_addr[7:0];
                            tx_buf[21] <= b_first_addr[15:8];
                            tx_buf[22] <= b_first_addr[23:16];
                            tx_buf[23] <= b_first_addr[31:24];
                            tx_buf[24] <= b_first_exp[7:0];
                            tx_buf[25] <= b_first_exp[15:8];
                            tx_buf[26] <= b_first_exp[23:16];
                            tx_buf[27] <= b_first_exp[31:24];
                            tx_buf[28] <= b_first_got[7:0];
                            tx_buf[29] <= b_first_got[15:8];
                            tx_buf[30] <= b_first_got[23:16];
                            tx_buf[31] <= b_first_got[31:24];
                            tx_buf[32] <= b_fifo_err_lat[7:0];
                            tx_buf[33] <= b_fifo_err_lat[15:8];
                            tx_buf[34] <= b_fifo_err_lat[23:16];
                            tx_buf[35] <= b_fifo_err_lat[31:24];
                            tx_buf[36] <= sdram_refresh_cnt[7:0];
                            tx_buf[37] <= sdram_refresh_cnt[15:8];
                            tx_buf[38] <= sdram_refresh_cnt[23:16];
                            tx_buf[39] <= sdram_refresh_cnt[31:24];
                            pstate     <= ST_TX_PREP;
                        end
                        default: begin
                            tx_cmd <= 8'hFF; tx_len <= 8'd2; tx_buf[0] <= 8'h03; tx_buf[1] <= rx_cmd;
                            pstate <= ST_TX_PREP;
                        end
                    endcase
                end
                ST_TX_PREP: begin
                    if (tx_idx == 8'd0) begin
                        tx_byte_reg <= 8'hAA; tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b0;
                    end else if (tx_idx == 8'd1) begin
                        tx_byte_reg <= 8'h55; tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b0;
                    end else if (tx_idx == 8'd2) begin
                        tx_byte_reg <= PROTO_VER; tx_crc_clr_q <= 1'b1; tx_crc_en_q <= 1'b1;
                    end else if (tx_idx == 8'd3) begin
                        tx_byte_reg <= tx_cmd; tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b1;
                    end else if (tx_idx == 8'd4) begin
                        tx_byte_reg <= rx_seq; tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b1;
                    end else if (tx_idx == 8'd5) begin
                        tx_byte_reg <= tx_len; tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b1;
                    end else if (tx_idx < (8'd6 + tx_len)) begin
                        tx_byte_reg <= (tx_pay_off <= 8'd47) ? tx_buf[tx_pay_off[5:0]] : 8'h00;
                        tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b1;
                    end else if (tx_idx == (8'd6 + tx_len)) begin
                        tx_byte_reg <= crc_out[15:8]; tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b0;
                    end else begin
                        tx_byte_reg <= crc_out[7:0]; tx_crc_clr_q <= 1'b0; tx_crc_en_q <= 1'b0;
                    end
                    pstate <= ST_TX;
                end
                ST_TX: begin
                    if (!tx_fifo_full) begin
                        if (tx_idx >= (8'd7 + tx_len)) pstate <= ST_SYNC0;
                        else begin
                            tx_idx <= tx_idx + 8'd1;
                            pstate <= ST_TX_PREP;
                        end
                    end
                end
                default: pstate <= ST_SYNC0;
            endcase
        end
    end

    // LEDs (active-low): 0=1Hz hb, 1=UART act, 2=SDRAM init_done, 3=BIST err/UART err, 4=BIST running/done, 5=pll_lock
    logic [25:0] hb_cnt;
    logic        hb_led;
    logic [21:0] uart_act_cnt;
    logic        uart_act_evt;
    assign uart_act_evt = uart_rx_valid || (uart_tx_valid && uart_tx_ready);

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            hb_cnt       <= 26'd0;
            hb_led       <= 1'b0;
            uart_act_cnt <= 22'd0;
        end else begin
            if (hb_cnt >= HB_HALF_M1) begin
                hb_cnt <= 26'd0;
                hb_led <= ~hb_led;
            end else begin
                hb_cnt <= hb_cnt + 26'd1;
            end
            if (uart_act_evt) uart_act_cnt <= STRETCH_CYCLES;
            else if (uart_act_cnt != 22'd0) uart_act_cnt <= uart_act_cnt - 22'd1;
        end
    end

    logic btn_s1_unused;
    assign btn_s1_unused = btn_s1;

    logic [5:0] led_on;
    assign led_on[0] = hb_led;
    assign led_on[1] = (uart_act_cnt != 22'd0);
    assign led_on[2] = sdram_init_done;
    assign led_on[3] = (b_err_cnt != 32'd0) || (uart_err_cnt != 8'd0);
    assign led_on[4] = bist_done && (b_err_cnt == 32'd0);
    assign led_on[5] = pll_lock;
    assign led_n     = ~led_on;
endmodule
