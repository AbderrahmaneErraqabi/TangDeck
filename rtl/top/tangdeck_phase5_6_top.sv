// TangDeck Milestone 3 Top-Level (Phase 5A + Phase 6):
// Dual-Deck Varispeed DJ Engine + 3-Band EQ/Filter + Equal-Power Mixer +
// Stereo-Linked Master Soft-Limiter + 4-Ch HW VU Meter Bank +
// 256-Point Streaming Radix-2 FFT (32 Log Bands) +
// Gray-Coded Async CDC FIFO + 24-Bit Stereo Philips I2S Output (rPLL #2 -> PCM5102A) +
// 8 MiB Embedded SDRAM Recorder + 128-bit HW Event Logger.
// Target: Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7)
// MAX98357A pins (51,54,55,56) and MS5351 pins (10,11,13) remain unassigned & undriven.
`timescale 1ns/1ps

module tangdeck_phase5_6_top #(
    parameter int unsigned SIM_FAST_POR      = 0,
    parameter int unsigned SDRAM_INIT_CYCLES = 14400
) (
    input  logic        clk_27m,
`ifdef SIM_BYPASS_PLL
    input  logic        sim_clk_i2s,
`endif
    input  logic        uart_rx,
    output logic        uart_tx,
    input  logic        btn_s1,
    input  logic        btn_s2,
    output logic [5:0]  led_n,

    // External 24-bit Stereo I2S Output (PCM5102A / PCM5102MK 2.0 on Header J5 pins 12/13/14 = FPGA 29/30/31)
    output logic        i2s_bck,
    output logic        i2s_lrck,
    output logic        i2s_data,

    // Embedded GW2AR-18 8 MiB (2M x 32) SDR SDRAM magic ports
    output logic        O_sdram_clk,
    output logic        O_sdram_cke,
    output logic        O_sdram_cs_n,
    output logic        O_sdram_cas_n,
    output logic        O_sdram_ras_n,
    output logic        O_sdram_wen_n,
    output logic [3:0]  O_sdram_dqm,
    output logic [10:0] O_sdram_addr,
    output logic [1:0]  O_sdram_ba,
`ifdef SIM_SPLIT_SDRAM_DQ
    input  logic [31:0] sim_sdram_dq_in,
    output logic [31:0] sim_sdram_dq_out,
    output logic        sim_sdram_dq_oe
`else
    inout  wire  [31:0] IO_sdram_dq
`endif
);

    localparam logic [15:0] UART_BIT_TICKS  = 16'd24; // 3,000,000 baud @ 72.000 MHz
    localparam logic [15:0] POR_TERM_COUNT  = (SIM_FAST_POR != 0) ? 16'd15 : 16'hFFFF;
    localparam logic [10:0] FRAME_CYCLES_M1 = 11'd1499; // 72,000,000 / 48,000 = 1,500 cycles

    // -------------------------------------------------------------------------
    // Clock Generation:
    //   rPLL #1: 27.000 MHz -> 72.000 MHz clk_sys (CLKOUT) & 135.0 deg O_sdram_clk (CLKOUTP)
    //   rPLL #2: 27.000 MHz -> 12.294643 MHz clk_i2s (CLKOUTD = 172.125 MHz / 14)
    //            BCK = clk_i2s / 4 = 3.073661 MHz, LRCK = BCK / 64 = 48.026 kHz (+0.054%)
    // -------------------------------------------------------------------------
    logic clk_sys, clk_sdram_out, pll_lock;
    logic clk_i2s, pll2_lock;

`ifdef SIM_BYPASS_PLL
    assign clk_sys       = clk_27m;
    assign clk_sdram_out = ~clk_27m;
    assign pll_lock      = 1'b1;
    assign clk_i2s       = sim_clk_i2s;
    assign pll2_lock     = 1'b1;
`else
    logic clkoutd_unused, clkoutd3_unused;
    rPLL #(
        .FCLKIN           ("27"),
        .DYN_IDIV_SEL     ("false"),
        .IDIV_SEL         (2),
        .DYN_FBDIV_SEL    ("false"),
        .FBDIV_SEL        (7),
        .DYN_ODIV_SEL     ("false"),
        .ODIV_SEL         (8),
        .PSDA_SEL         ("0110"), // 135.0 degrees (Milestone 1 calibrated SDRAM phase)
        .DYN_DA_EN        ("false"),
        .DUTYDA_SEL       ("1000"),
        .CLKOUT_FT_DIR    (1'b1),
        .CLKOUTP_FT_DIR   (1'b1),
        .CLKOUT_DLY_STEP  (0),
        .CLKOUTP_DLY_STEP (0),
        .CLKFB_SEL        ("internal"),
        .CLKOUT_BYPASS    ("false"),
        .CLKOUTP_BYPASS   ("false"),
        .CLKOUTD_BYPASS   ("false"),
        .DYN_SDIV_SEL     (2),
        .CLKOUTD_SRC      ("CLKOUT"),
        .CLKOUTD3_SRC     ("CLKOUT"),
        .DEVICE           ("GW2A-18C")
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

    logic pll2_clkout_unused, pll2_clkoutp_unused, pll2_clkoutd3_unused;
    rPLL #(
        .FCLKIN           ("27"),
        .DYN_IDIV_SEL     ("false"),
        .IDIV_SEL         (7),       // IDIV = 8 -> PFD = 3.375 MHz
        .DYN_FBDIV_SEL    ("false"),
        .FBDIV_SEL        (50),      // FBDIV = 51 -> CLKOUT = 172.125 MHz
        .DYN_ODIV_SEL     ("false"),
        .ODIV_SEL         (4),       // VCO = 688.500 MHz
        .PSDA_SEL         ("0000"),
        .DYN_DA_EN        ("false"),
        .DUTYDA_SEL       ("1000"),
        .CLKOUT_FT_DIR    (1'b1),
        .CLKOUTP_FT_DIR   (1'b1),
        .CLKOUT_DLY_STEP  (0),
        .CLKOUTP_DLY_STEP (0),
        .CLKFB_SEL        ("internal"),
        .CLKOUT_BYPASS    ("false"),
        .CLKOUTP_BYPASS   ("false"),
        .CLKOUTD_BYPASS   ("false"),
        .DYN_SDIV_SEL     (14),      // CLKOUTD = 172.125 / 14 = 12.294643 MHz
        .CLKOUTD_SRC      ("CLKOUT"),
        .CLKOUTD3_SRC     ("CLKOUT"),
        .DEVICE           ("GW2A-18C")
    ) u_rpll_i2s (
        .CLKOUT   (pll2_clkout_unused),
        .LOCK     (pll2_lock),
        .CLKOUTP  (pll2_clkoutp_unused),
        .CLKOUTD  (clk_i2s),
        .CLKOUTD3 (pll2_clkoutd3_unused),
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

    // Power-on reset + S2 button reset
    /* verilator lint_off PROCASSINIT */
    logic [15:0] por_cnt  = 16'd0;
    logic        por_done = 1'b0;
    /* verilator lint_on PROCASSINIT */
    always_ff @(posedge clk_27m) begin
        if (por_cnt < POR_TERM_COUNT) begin
            por_cnt  <= por_cnt + 16'd1;
            por_done <= 1'b0;
        end else begin
            por_done <= 1'b1;
        end
    end

    logic btn_s2_sync1, btn_s2_sync2;
    logic soft_rst_n;
    always_ff @(posedge clk_sys or negedge por_done) begin
        if (!por_done) begin
            btn_s2_sync1 <= 1'b0;
            btn_s2_sync2 <= 1'b0;
        end else begin
            btn_s2_sync1 <= btn_s2;
            btn_s2_sync2 <= btn_s2_sync1;
        end
    end
    assign soft_rst_n = por_done && pll_lock && !btn_s2_sync2;

    logic rst_sync_n;
    reset_sync #(.STAGES(3)) u_rst_sync (
        .clk         (clk_sys),
        .async_rst_n (soft_rst_n),
        .rst_sync_n  (rst_sync_n)
    );

    // Independent reset synchronizer for clk_i2s domain
    logic btn_s2_i2s1, btn_s2_i2s2;
    always_ff @(posedge clk_i2s or negedge por_done) begin
        if (!por_done) begin
            btn_s2_i2s1 <= 1'b0;
            btn_s2_i2s2 <= 1'b0;
        end else begin
            btn_s2_i2s1 <= btn_s2;
            btn_s2_i2s2 <= btn_s2_i2s1;
        end
    end
    wire soft_rst_i2s_n = por_done && pll2_lock && !btn_s2_i2s2;
    logic rst_i2s_n;
    reset_sync #(.STAGES(3)) u_rst_sync_i2s (
        .clk         (clk_i2s),
        .async_rst_n (soft_rst_i2s_n),
        .rst_sync_n  (rst_i2s_n)
    );

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_s1 = btn_s1;
    /* verilator lint_on UNUSEDSIGNAL */

    // -------------------------------------------------------------------------
    // UART RX / TX & TX FIFO
    // -------------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    logic       uart_rx_valid, uart_rx_ferr, uart_rx_busy;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [7:0] uart_rx_data;

    /* verilator lint_off PINCONNECTEMPTY */
    uart_rx u_uart_rx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (UART_BIT_TICKS),
        .rx_pin        (uart_rx),
        .rx_data       (uart_rx_data),
        .rx_valid      (uart_rx_valid),
        .framing_err   (uart_rx_ferr),
        .rx_busy       (uart_rx_busy)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic       tx_fifo_wr_en, tx_fifo_full, tx_fifo_rd_en, tx_fifo_empty;
    /* verilator lint_off UNUSEDSIGNAL */
    logic       tx_fifo_overflow;
    logic [7:0] tx_fifo_wr_data, tx_fifo_rd_data;
    logic [8:0] tx_fifo_cnt_u;
    /* verilator lint_on UNUSEDSIGNAL */

    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(8)) u_tx_fifo (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .wr_en          (tx_fifo_wr_en),
        .wr_data        (tx_fifo_wr_data),
        .full           (tx_fifo_full),
        .rd_en          (tx_fifo_rd_en),
        .rd_data        (tx_fifo_rd_data),
        .empty          (tx_fifo_empty),
        .count          (tx_fifo_cnt_u),
        .overflow_pulse (tx_fifo_overflow)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic       uart_tx_valid, uart_tx_ready, uart_tx_busy;
    logic [7:0] uart_tx_data;
    logic       tx_rd_pending;

    assign tx_fifo_rd_en = !tx_fifo_empty && !tx_rd_pending;
    assign uart_tx_valid = tx_rd_pending;
    assign uart_tx_data  = tx_fifo_rd_data;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            tx_rd_pending <= 1'b0;
        end else begin
            if (tx_rd_pending && uart_tx_ready) tx_rd_pending <= 1'b0;
            else if (tx_fifo_rd_en) tx_rd_pending <= 1'b1;
        end
    end

    uart_tx u_uart_tx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (UART_BIT_TICKS),
        .tx_data       (uart_tx_data),
        .tx_valid      (uart_tx_valid),
        .tx_ready      (uart_tx_ready),
        .tx_busy       (uart_tx_busy),
        .tx_pin        (uart_tx)
    );

    wire tx_idle_all = tx_fifo_empty && !tx_rd_pending && !uart_tx_busy;

    // -------------------------------------------------------------------------
    // Dual Pacing Generator:
    //   audio_pace_mode = 0 -> 72 MHz / 1500 deterministic 48.000 kHz tick
    //   audio_pace_mode = 1 -> Live I2S DAC frame-consumed CDC handshake (0 drift)
    // -------------------------------------------------------------------------
    logic       cfg_i2s_enable, cfg_i2s_mute, cfg_i2s_swap_bck_data, cfg_i2s_test_tone;
    logic       cfg_audio_pace_mode, cfg_limiter_enable, cfg_clear_i2s_err_pulse;
    logic       cfg_clear_err_tog;

    logic [10:0] tick_div;
    logic        tick_48k_div1500;
    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            tick_div         <= 11'd0;
            tick_48k_div1500 <= 1'b0;
        end else begin
            if (tick_div >= FRAME_CYCLES_M1) begin
                tick_div         <= 11'd0;
                tick_48k_div1500 <= 1'b1;
            end else begin
                tick_div         <= tick_div + 11'd1;
                tick_48k_div1500 <= 1'b0;
            end
        end
    end

    logic i2s_frame_consumed_tog;
    (* syn_preserve = 1 *) logic pace_s1, pace_s2, pace_s3;
    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            pace_s1           <= 1'b0;
            pace_s2           <= 1'b0;
            pace_s3           <= 1'b0;
            cfg_clear_err_tog <= 1'b0;
        end else begin
            pace_s1 <= i2s_frame_consumed_tog;
            pace_s2 <= pace_s1;
            pace_s3 <= pace_s2;
            if (cfg_clear_i2s_err_pulse) begin
                cfg_clear_err_tog <= ~cfg_clear_err_tog;
            end
        end
    end

    wire i2s_frame_tick  = (pace_s2 != pace_s3);
    wire active_tick_48k = cfg_audio_pace_mode ? i2s_frame_tick : tick_48k_div1500;

    // -------------------------------------------------------------------------
    // Embedded SDRAM Controller & 4-Port Arbiter (Milestone 1 timings intact)
    // -------------------------------------------------------------------------
    logic        sdram_init_done;
    logic        sdram_req_valid, sdram_req_ready, sdram_req_we;
    logic [20:0] sdram_req_addr;
    logic [6:0]  sdram_req_len;
    logic        sdram_wdata_ack, sdram_rdata_valid, sdram_burst_done;
    logic [31:0] sdram_wdata, sdram_rdata;
    logic [3:0]  sdram_wdqm;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] sdram_dq_out, sdram_dq_in, sdram_refresh_cnt_u;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        sdram_dq_oe;

`ifdef SIM_SPLIT_SDRAM_DQ
    assign sim_sdram_dq_out = sdram_dq_out;
    assign sim_sdram_dq_oe  = sdram_dq_oe;
    assign sdram_dq_in      = sim_sdram_dq_in;
`else
    assign IO_sdram_dq = sdram_dq_oe ? sdram_dq_out : 32'hZZZZ_ZZZZ;
    assign sdram_dq_in = IO_sdram_dq;
`endif

    /* verilator lint_off PINCONNECTEMPTY */
    gw2ar_sdram_ctrl #(
        .INIT_CYCLES   (SDRAM_INIT_CYCLES),
        .REF_INTERVAL  (562),
        .CAS_LATENCY   (3),
        .RD_PIPE_EXTRA (0)
    ) u_sdram_ctrl (
        .clk          (clk_sys),
        .rst_n        (rst_sync_n),
        .init_done    (sdram_init_done),
        .refresh_cnt  (sdram_refresh_cnt_u),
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
        .sdram_dqm    (O_sdram_dqm),
        .sdram_addr   (O_sdram_addr),
        .sdram_ba     (O_sdram_ba),
        .sdram_dq_out (sdram_dq_out),
        .sdram_dq_oe  (sdram_dq_oe),
        .sdram_dq_in  (sdram_dq_in)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Arbiter Port 0..3 signals
    logic        p0_req_valid, p0_req_ready, p0_req_we;
    logic [20:0] p0_req_addr;
    logic [6:0]  p0_req_len;
    logic        p0_wdata_ack, p0_rdata_valid, p0_burst_done;
    logic [31:0] p0_wdata, p0_rdata;
    logic [3:0]  p0_wdqm;

    logic        p1_enable, p1_clear, p1_loop_en, p1_audio_rd_en, p1_audio_empty;
    logic [21:0] p1_clear_off, p1_ring_words, p1_loop_start, p1_loop_end;
    logic [20:0] p1_base_addr;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] p1_audio_rd_data, p1_words_fetched_u;
    logic [8:0]  p1_fifo_lvl_u;
    logic [15:0] p1_fifo_err_cnt;

    logic        p2_enable, p2_clear, p2_loop_en, p2_audio_rd_en, p2_audio_empty;
    logic [21:0] p2_clear_off, p2_ring_words, p2_loop_start, p2_loop_end;
    logic [20:0] p2_base_addr;
    logic [31:0] p2_audio_rd_data, p2_words_fetched_u;
    logic [8:0]  p2_fifo_lvl_u;
    logic [15:0] p2_fifo_err_cnt;

    logic        p3_enable, p3_clear, p3_audio_wr_en, p3_audio_full;
    logic [20:0] p3_base_addr;
    logic [21:0] p3_ring_words;
    logic [31:0] p3_audio_wr_data, p3_words_written;
    logic [8:0]  p3_fifo_lvl_u;
    logic [15:0] p3_fifo_err_cnt;
    /* verilator lint_on UNUSEDSIGNAL */

    /* verilator lint_off PINCONNECTEMPTY */
    sdram_arbiter #(.AUDIO_BURST_LEN(32)) u_arbiter (
        .clk              (clk_sys),
        .rst_n            (rst_sync_n),
        .sdram_init_done  (sdram_init_done),
        .sdram_req_valid  (sdram_req_valid),
        .sdram_req_ready  (sdram_req_ready),
        .sdram_req_we     (sdram_req_we),
        .sdram_req_addr   (sdram_req_addr),
        .sdram_req_len    (sdram_req_len),
        .sdram_wdata_ack  (sdram_wdata_ack),
        .sdram_wdata      (sdram_wdata),
        .sdram_wdqm       (sdram_wdqm),
        .sdram_rdata_valid(sdram_rdata_valid),
        .sdram_rdata      (sdram_rdata),
        .sdram_burst_done (sdram_burst_done),

        .p0_req_valid     (p0_req_valid),
        .p0_req_ready     (p0_req_ready),
        .p0_req_we        (p0_req_we),
        .p0_req_addr      (p0_req_addr),
        .p0_req_len       (p0_req_len),
        .p0_wdata_ack     (p0_wdata_ack),
        .p0_wdata         (p0_wdata),
        .p0_wdqm          (p0_wdqm),
        .p0_rdata_valid   (p0_rdata_valid),
        .p0_rdata         (p0_rdata),
        .p0_burst_done    (p0_burst_done),

        .p1_enable        (p1_enable),
        .p1_clear         (p1_clear),
        .p1_clear_off     (p1_clear_off),
        .p1_base_addr     (p1_base_addr),
        .p1_ring_words    (p1_ring_words),
        .p1_loop_en       (p1_loop_en),
        .p1_loop_start    (p1_loop_start),
        .p1_loop_end      (p1_loop_end),
        .p1_audio_rd_en   (p1_audio_rd_en),
        .p1_audio_rd_data (p1_audio_rd_data),
        .p1_audio_empty   (p1_audio_empty),
        .p1_fifo_level    (p1_fifo_lvl_u),
        .p1_words_fetched (p1_words_fetched_u),
        .p1_fifo_err_cnt  (p1_fifo_err_cnt),

        .p2_enable        (p2_enable),
        .p2_clear         (p2_clear),
        .p2_clear_off     (p2_clear_off),
        .p2_base_addr     (p2_base_addr),
        .p2_ring_words    (p2_ring_words),
        .p2_loop_en       (p2_loop_en),
        .p2_loop_start    (p2_loop_start),
        .p2_loop_end      (p2_loop_end),
        .p2_audio_rd_en   (p2_audio_rd_en),
        .p2_audio_rd_data (p2_audio_rd_data),
        .p2_audio_empty   (p2_audio_empty),
        .p2_fifo_level    (p2_fifo_lvl_u),
        .p2_words_fetched (p2_words_fetched_u),
        .p2_fifo_err_cnt  (p2_fifo_err_cnt),

        .p3_enable        (p3_enable),
        .p3_clear         (p3_clear),
        .p3_base_addr     (p3_base_addr),
        .p3_ring_words    (p3_ring_words),
        .p3_audio_wr_en   (p3_audio_wr_en),
        .p3_audio_wr_data (p3_audio_wr_data),
        .p3_audio_full    (p3_audio_full),
        .p3_fifo_level    (p3_fifo_lvl_u),
        .p3_words_written (p3_words_written),
        .p3_fifo_err_cnt  (p3_fifo_err_cnt)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // -------------------------------------------------------------------------
    // Dual-Deck Varispeed -> EQ/Filter -> Mixer -> Master Soft-Limiter
    // -------------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    logic        frame_start, snap_all_now, clear_dsp_pends;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        deck_cmd_valid, deck_cmd_id;
    logic [7:0]  deck_cmd_op, deck_cmd_arg0;
    logic [31:0] deck_cmd_w2, deck_cmd_w3;

    logic [15:0] ctrl_gain_a, ctrl_gain_b, ctrl_master_gain, ctrl_xfade_pos;
    logic        ctrl_xfade_linear, mixer_snap_pend;

    logic [15:0] a_eq_low, a_eq_mid, a_eq_high;
    logic [5:0]  a_filter_pos;
    logic [1:0]  a_filter_res;
    logic        a_bass_kill, a_eq_bypass, a_dsp_snap_pend, a_dsp_clear_pend;

    logic [15:0] b_eq_low, b_eq_mid, b_eq_high;
    logic [5:0]  b_filter_pos;
    logic [1:0]  b_filter_res;
    logic        b_bass_kill, b_eq_bypass, b_dsp_snap_pend, b_dsp_clear_pend;

    logic        deck_out_valid, eq_in_ready, eq_out_valid, mix_in_ready, mix_out_valid;
    logic        lim_out_valid;
    logic        deck_busy;
    logic signed [15:0] da_l, da_r, db_l, db_r;
    logic signed [15:0] eq_a_l, eq_a_r, eq_b_l, eq_b_r;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [15:0] mix_l_q15_u, mix_r_q15_u;
    /* verilator lint_on UNUSEDSIGNAL */
    logic signed [23:0] mix_l_q23, mix_r_q23;
    logic signed [23:0] lim_l_q23, lim_r_q23;
    logic signed [15:0] lim_l_q15, lim_r_q15;
    logic [15:0]        limiter_gr_q15;
    logic               eq_clip_l, eq_clip_r, mix_clip_l, mix_clip_r, lim_clip_l, lim_clip_r;

    logic        a_playing, a_loop_en, b_playing, b_loop_en;
    logic [21:0] a_pos, a_cue_pos, a_loop_start, a_loop_end, a_slot_len;
    logic [21:0] b_pos, b_cue_pos, b_loop_start, b_loop_end, b_slot_len;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [23:0] a_frac_u, b_frac_u;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [20:0] a_slot_base, b_slot_base;
    logic [31:0] a_speed_target, a_speed_cur, b_speed_target, b_speed_cur;
    logic [15:0] underrun_cnt_a, underrun_cnt_b;

    /* verilator lint_off PINCONNECTEMPTY */
    deck_engine_dual u_decks (
        .clk              (clk_sys),
        .rst_n            (rst_sync_n),
        .frame_start      (frame_start),
        .snap_speeds_now  (snap_all_now),
        .cmd_valid        (deck_cmd_valid),
        .cmd_deck_id      (deck_cmd_id),
        .cmd_op           (deck_cmd_op),
        .cmd_arg0         (deck_cmd_arg0),
        .cmd_w2           (deck_cmd_w2),
        .cmd_w3           (deck_cmd_w3),

        .p1_enable        (p1_enable),
        .p1_clear         (p1_clear),
        .p1_clear_off     (p1_clear_off),
        .p1_base_addr     (p1_base_addr),
        .p1_ring_words    (p1_ring_words),
        .p1_loop_en       (p1_loop_en),
        .p1_loop_start    (p1_loop_start),
        .p1_loop_end      (p1_loop_end),
        .p1_audio_rd_en   (p1_audio_rd_en),
        .p1_audio_rd_data (p1_audio_rd_data),
        .p1_audio_empty   (p1_audio_empty),

        .p2_enable        (p2_enable),
        .p2_clear         (p2_clear),
        .p2_clear_off     (p2_clear_off),
        .p2_base_addr     (p2_base_addr),
        .p2_ring_words    (p2_ring_words),
        .p2_loop_en       (p2_loop_en),
        .p2_loop_start    (p2_loop_start),
        .p2_loop_end      (p2_loop_end),
        .p2_audio_rd_en   (p2_audio_rd_en),
        .p2_audio_rd_data (p2_audio_rd_data),
        .p2_audio_empty   (p2_audio_empty),

        .out_valid        (deck_out_valid),
        .out_ready        (eq_in_ready),
        .deck_a_l_q15     (da_l),
        .deck_a_r_q15     (da_r),
        .deck_b_l_q15     (db_l),
        .deck_b_r_q15     (db_r),

        .busy             (deck_busy),
        .a_playing        (a_playing),
        .a_loop_en        (a_loop_en),
        .a_pos            (a_pos),
        .a_frac_q24       (a_frac_u),
        .a_speed_target   (a_speed_target),
        .a_speed_cur      (a_speed_cur),
        .a_cue_pos        (a_cue_pos),
        .a_loop_start     (a_loop_start),
        .a_loop_end       (a_loop_end),
        .a_slot_base      (a_slot_base),
        .a_slot_len       (a_slot_len),

        .b_playing        (b_playing),
        .b_loop_en        (b_loop_en),
        .b_pos            (b_pos),
        .b_frac_q24       (b_frac_u),
        .b_speed_target   (b_speed_target),
        .b_speed_cur      (b_speed_cur),
        .b_cue_pos        (b_cue_pos),
        .b_loop_start     (b_loop_start),
        .b_loop_end       (b_loop_end),
        .b_slot_base      (b_slot_base),
        .b_slot_len       (b_slot_len),

        .underrun_cnt_a   (underrun_cnt_a),
        .underrun_cnt_b   (underrun_cnt_b)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    (* syn_preserve = 1 *) logic [15:0] eq_a_low_r, eq_a_mid_r, eq_a_high_r;
    (* syn_preserve = 1 *) logic [15:0] eq_b_low_r, eq_b_mid_r, eq_b_high_r;
    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            eq_a_low_r  <= 16'h8000; eq_a_mid_r  <= 16'h8000; eq_a_high_r <= 16'h8000;
            eq_b_low_r  <= 16'h8000; eq_b_mid_r  <= 16'h8000; eq_b_high_r <= 16'h8000;
        end else begin
            eq_a_low_r  <= a_eq_low; eq_a_mid_r  <= a_eq_mid; eq_a_high_r <= a_eq_high;
            eq_b_low_r  <= b_eq_low; eq_b_mid_r  <= b_eq_mid; eq_b_high_r <= b_eq_high;
        end
    end

    dj_eq_filter_core #(.SMOOTHER_SHIFT_K(6)) u_eq_filter (
        .clk              (clk_sys),
        .rst_n            (rst_sync_n),
        .in_valid         (deck_out_valid),
        .in_ready         (eq_in_ready),
        .snap_smoothers   (a_dsp_snap_pend || b_dsp_snap_pend),
        .ctrl_snap_now    (1'b0),
        .clear_states     (a_dsp_clear_pend || b_dsp_clear_pend),
        .deck_a_l_in_q15  (da_l),
        .deck_a_r_in_q15  (da_r),
        .deck_b_l_in_q15  (db_l),
        .deck_b_r_in_q15  (db_r),
        .a_eq_low_uq15    (eq_a_low_r),
        .a_eq_mid_uq15    (eq_a_mid_r),
        .a_eq_high_uq15   (eq_a_high_r),
        .a_filter_pos     (a_filter_pos),
        .a_filter_res     (a_filter_res),
        .a_bass_kill      (a_bass_kill),
        .a_eq_bypass      (a_eq_bypass),
        .b_eq_low_uq15    (eq_b_low_r),
        .b_eq_mid_uq15    (eq_b_mid_r),
        .b_eq_high_uq15   (eq_b_high_r),
        .b_filter_pos     (b_filter_pos),
        .b_filter_res     (b_filter_res),
        .b_bass_kill      (b_bass_kill),
        .b_eq_bypass      (b_eq_bypass),
        .out_valid        (eq_out_valid),
        .out_ready        (mix_in_ready),
        .deck_a_l_out_q15 (eq_a_l),
        .deck_a_r_out_q15 (eq_a_r),
        .deck_b_l_out_q15 (eq_b_l),
        .deck_b_r_out_q15 (eq_b_r),
        .clip_l           (eq_clip_l),
        .clip_r           (eq_clip_r)
    );

    /* verilator lint_off PINCONNECTEMPTY */
    mixer_core #(.SMOOTHER_SHIFT_K(6)) u_mix (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .in_valid          (eq_out_valid),
        .in_ready          (mix_in_ready),
        .snap_smoothers    (mixer_snap_pend),
        .ctrl_snap_now     (1'b0),
        .deck_a_l_q15      (eq_a_l),
        .deck_a_r_q15      (eq_a_r),
        .deck_b_l_q15      (eq_b_l),
        .deck_b_r_q15      (eq_b_r),
        .ctrl_gain_a_uq15  (ctrl_gain_a),
        .ctrl_gain_b_uq15  (ctrl_gain_b),
        .ctrl_master_uq15  (ctrl_master_gain),
        .ctrl_xfade_uq0_16 (ctrl_xfade_pos),
        .ctrl_xfade_linear (ctrl_xfade_linear),
        .out_valid         (mix_out_valid),
        .out_ready         (1'b1),
        .master_l_q15      (mix_l_q15_u),
        .master_r_q15      (mix_r_q15_u),
        .master_l_q23      (mix_l_q23),
        .master_r_q23      (mix_r_q23),
        .clip_l            (mix_clip_l),
        .clip_r            (mix_clip_r)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic rec_arm_pulse, rec_start_pulse, rec_stop_pulse;

    master_soft_limiter u_limiter (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .in_valid       (mix_out_valid),
        .in_l_q23       (mix_l_q23),
        .in_r_q23       (mix_r_q23),
        .in_clip_l      (mix_clip_l),
        .in_clip_r      (mix_clip_r),
        .limiter_enable (cfg_limiter_enable),
        .clear_env      (rec_start_pulse),
        .out_valid      (lim_out_valid),
        .out_l_q23      (lim_l_q23),
        .out_r_q23      (lim_r_q23),
        .out_l_q15      (lim_l_q15),
        .out_r_q15      (lim_r_q15),
        .out_clip_l     (lim_clip_l),
        .out_clip_r     (lim_clip_r),
        .limiter_gr_q15 (limiter_gr_q15)
    );

    // -------------------------------------------------------------------------
    // Phase 5A: Gray-Coded Async CDC FIFO + 24-Bit Stereo I2S TX (rPLL #2)
    // -------------------------------------------------------------------------
    logic        i2s_fifo_wr_ovf, i2s_fifo_rd_en, i2s_fifo_rd_empty;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        i2s_fifo_wr_full_u, i2s_fifo_rd_und_u;
    logic [4:0]  i2s_fifo_wr_lvl_u;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [47:0] i2s_fifo_rd_data;
    logic [15:0] i2s_overflow_cnt, i2s_underrun_cnt_raw, i2s_underrun_cnt_sync;

    wire i2s_fifo_wr_en = lim_out_valid && cfg_i2s_enable;

    async_fifo_gray #(.DATA_WIDTH(48), .ADDR_BITS(4)) u_i2s_fifo (
        .wr_clk            (clk_sys),
        .wr_rst_n          (rst_sync_n),
        .wr_en             (i2s_fifo_wr_en),
        .wr_data           ({lim_r_q23, lim_l_q23}),
        .wr_full           (i2s_fifo_wr_full_u),
        .wr_level          (i2s_fifo_wr_lvl_u),
        .wr_overflow_pulse (i2s_fifo_wr_ovf),

        .rd_clk            (clk_i2s),
        .rd_rst_n          (rst_i2s_n),
        .rd_en             (i2s_fifo_rd_en),
        .rd_data           (i2s_fifo_rd_data),
        .rd_empty          (i2s_fifo_rd_empty),
        .rd_underrun_pulse (i2s_fifo_rd_und_u)
    );

    i2s_tx_24bit #(.BCK_HALF_DIV(2)) u_i2s_tx (
        .clk_i2s               (clk_i2s),
        .rst_i2s_n             (rst_i2s_n),
        .cfg_i2s_enable        (cfg_i2s_enable),
        .cfg_i2s_mute          (cfg_i2s_mute),
        .cfg_i2s_swap_bck_data (cfg_i2s_swap_bck_data),
        .cfg_i2s_test_tone     (cfg_i2s_test_tone),
        .cfg_clear_err_tog     (cfg_clear_err_tog),
        .fifo_empty            (i2s_fifo_rd_empty),
        .fifo_rd_data          (i2s_fifo_rd_data),
        .fifo_rd_en            (i2s_fifo_rd_en),
        .frame_consumed_tog    (i2s_frame_consumed_tog),
        .underrun_cnt          (i2s_underrun_cnt_raw),
        .i2s_bck               (i2s_bck),
        .i2s_lrck              (i2s_lrck),
        .i2s_data              (i2s_data)
    );

    // CDC stability-filtered counter & overflow tracker in clk_sys
    (* syn_preserve = 1 *) logic [15:0] und_s1, und_s2, und_s3;
    (* syn_preserve = 1 *) logic        pll2_lock_s1, pll2_lock_s2;
    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            i2s_overflow_cnt      <= 16'd0;
            und_s1                <= 16'd0;
            und_s2                <= 16'd0;
            und_s3                <= 16'd0;
            i2s_underrun_cnt_sync <= 16'd0;
            pll2_lock_s1          <= 1'b0;
            pll2_lock_s2          <= 1'b0;
        end else begin
            und_s1       <= i2s_underrun_cnt_raw;
            und_s2       <= und_s1;
            und_s3       <= und_s2;
            pll2_lock_s1 <= pll2_lock;
            pll2_lock_s2 <= pll2_lock_s1;
            if (und_s2 == und_s3) begin
                i2s_underrun_cnt_sync <= und_s2;
            end
            if (cfg_clear_i2s_err_pulse) begin
                i2s_overflow_cnt <= 16'd0;
            end else if (i2s_fifo_wr_ovf && (i2s_overflow_cnt != 16'hFFFF)) begin
                i2s_overflow_cnt <= i2s_overflow_cnt + 16'd1;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Phase 6A/6B: Real-Time VU Meter Bank + 256-Point Streaming FFT Spectrum
    // -------------------------------------------------------------------------
    logic        vu_read_clear_pulse;
    logic [15:0] vu_peak_a_q15, vu_peak_b_q15, vu_peak_ml_q15, vu_peak_mr_q15;
    logic [15:0] vu_rms_a_q15, vu_rms_b_q15, vu_rms_ml_q15, vu_rms_mr_q15;
    logic [3:0]  vu_clip_flags;
    logic [15:0] vu_gr_min_q15;

    vu_meter_bank u_vu_bank (
        .clk                (clk_sys),
        .rst_n              (rst_sync_n),
        .eq_out_valid       (eq_out_valid),
        .deck_a_l_q15       (eq_a_l),
        .deck_a_r_q15       (eq_a_r),
        .deck_b_l_q15       (eq_b_l),
        .deck_b_r_q15       (eq_b_r),
        .eq_clip_a          (eq_clip_l),
        .eq_clip_b          (eq_clip_r),
        .sample_valid       (lim_out_valid),
        .master_l_q15       (lim_l_q15),
        .master_r_q15       (lim_r_q15),
        .master_clip_l      (lim_clip_l),
        .master_clip_r      (lim_clip_r),
        .limiter_gr_q15     (limiter_gr_q15),
        .read_clear_pulse   (vu_read_clear_pulse),
        .peak_a_q15         (vu_peak_a_q15),
        .peak_b_q15         (vu_peak_b_q15),
        .peak_ml_q15        (vu_peak_ml_q15),
        .peak_mr_q15        (vu_peak_mr_q15),
        .rms_a_q15          (vu_rms_a_q15),
        .rms_b_q15          (vu_rms_b_q15),
        .rms_ml_q15         (vu_rms_ml_q15),
        .rms_mr_q15         (vu_rms_mr_q15),
        .clip_flags         (vu_clip_flags),
        .limiter_gr_min_q15 (vu_gr_min_q15)
    );

    logic [4:0]  spec_rd_idx;
    logic [7:0]  spec_rd_val;
    logic [15:0] fft_frame_cnt;
    logic        fft_busy, fft_valid_seen;

    fft256_spectrum u_fft256 (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .sample_valid   (lim_out_valid),
        .in_l_q15       (lim_l_q15),
        .in_r_q15       (lim_r_q15),
        .spec_rd_idx    (spec_rd_idx),
        .spec_rd_val    (spec_rd_val),
        .fft_frame_cnt  (fft_frame_cnt),
        .fft_busy       (fft_busy),
        .fft_valid_seen (fft_valid_seen)
    );

    // Audio pipeline in-flight tracking, clip counter, and max cycles per frame
    logic        pipe_in_flight, lat_eq_clip_l, lat_eq_clip_r, lat_mix_clip_l, lat_mix_clip_r, frame_cyc_done_q;
    logic [15:0] frame_cyc_cnt, frame_cyc_last_q, max_cyc_16;
    logic [31:0] clip_cnt_total;
    wire  [31:0] max_cyc_in_frame = {16'd0, max_cyc_16};
    wire         audio_busy = deck_busy || pipe_in_flight;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            pipe_in_flight   <= 1'b0;
            lat_eq_clip_l    <= 1'b0;
            lat_eq_clip_r    <= 1'b0;
            lat_mix_clip_l   <= 1'b0;
            lat_mix_clip_r   <= 1'b0;
            frame_cyc_done_q <= 1'b0;
            frame_cyc_cnt    <= 16'd0;
            frame_cyc_last_q <= 16'd0;
            max_cyc_16       <= 16'd0;
            clip_cnt_total   <= 32'd0;
        end else begin
            frame_cyc_done_q <= 1'b0;
            if (frame_cyc_done_q && (frame_cyc_last_q > max_cyc_16)) begin
                max_cyc_16 <= frame_cyc_last_q;
            end
            if (frame_start) begin
                pipe_in_flight <= 1'b1;
                frame_cyc_cnt  <= 16'd1;
            end else if (pipe_in_flight) begin
                if (frame_cyc_cnt != 16'hFFFF) begin
                    frame_cyc_cnt <= frame_cyc_cnt + 16'd1;
                end
                if (eq_out_valid && mix_in_ready) begin
                    lat_eq_clip_l <= eq_clip_l;
                    lat_eq_clip_r <= eq_clip_r;
                end
                if (mix_out_valid) begin
                    lat_mix_clip_l <= mix_clip_l;
                    lat_mix_clip_r <= mix_clip_r;
                end
                if (lim_out_valid) begin
                    pipe_in_flight   <= 1'b0;
                    frame_cyc_last_q <= frame_cyc_cnt;
                    frame_cyc_done_q <= 1'b1;
                    if (lim_clip_l || lim_clip_r || lat_mix_clip_l || lat_mix_clip_r || lat_eq_clip_l || lat_eq_clip_r) begin
                        clip_cnt_total <= clip_cnt_total + 32'd1;
                    end
                end
            end
        end
    end

    // Mix Recorder (Port 3) + Hardware Event Logger
    logic [20:0] rec_cfg_base_addr;
    logic [21:0] rec_cfg_max_frames;
    logic        rec_armed, rec_active, rec_flushing, rec_done;
    logic [31:0] rec_frames, rec_crc32;
    logic [15:0] rec_ovf_cnt;

    mix_recorder #(
        .DEFAULT_BASE_ADDR  (21'd960000),
        .DEFAULT_MAX_FRAMES (22'd960000)
    ) u_recorder (
        .clk              (clk_sys),
        .rst_n            (rst_sync_n),
        .cfg_base_addr    (rec_cfg_base_addr),
        .cfg_max_frames   (rec_cfg_max_frames),
        .arm_pulse        (rec_arm_pulse),
        .start_pulse      (rec_start_pulse),
        .stop_pulse       (rec_stop_pulse),
        .frame_valid      (lim_out_valid),
        .master_l_q15     (lim_l_q15),
        .master_r_q15     (lim_r_q15),
        .p3_enable        (p3_enable),
        .p3_clear         (p3_clear),
        .p3_base_addr     (p3_base_addr),
        .p3_ring_words    (p3_ring_words),
        .p3_audio_wr_en   (p3_audio_wr_en),
        .p3_audio_wr_data (p3_audio_wr_data),
        .p3_audio_full    (p3_audio_full),
        .p3_words_written (p3_words_written),
        .p3_fifo_err_cnt  (p3_fifo_err_cnt),
        .rec_armed        (rec_armed),
        .rec_active       (rec_active),
        .rec_flushing     (rec_flushing),
        .rec_done         (rec_done),
        .rec_frames       (rec_frames),
        .rec_crc32        (rec_crc32),
        .rec_ovf_cnt      (rec_ovf_cnt)
    );

    logic         ev_clear, ev_wr_en;
    logic [127:0] ev_wr_data, ev_rd_data;
    logic [9:0]   ev_rd_addr;
    logic [10:0]  ev_count;
    logic [15:0]  ev_overflow_cnt;

    hw_event_logger #(.DEPTH(1024), .ADDR_BITS(10)) u_ev_log (
        .clk          (clk_sys),
        .rst_n        (rst_sync_n),
        .clear        (ev_clear),
        .wr_en        (ev_wr_en),
        .wr_data      (ev_wr_data),
        .rd_addr      (ev_rd_addr),
        .rd_data      (ev_rd_data),
        .event_count  (ev_count),
        .overflow_cnt (ev_overflow_cnt)
    );

    // Phase 3C hardware performance counters
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] perf_frame_cnt_u, perf_missed_dl, perf_clip_l_u, perf_clip_r_u, perf_crc32_u;
    logic [15:0] perf_cur_lat_u, perf_min_lat_u, perf_max_lat_u, perf_min_ii_u, perf_max_ii_u;
    logic [63:0] perf_busy_u, perf_idle_u;
    logic        perf_crc_busy_u;
    /* verilator lint_on UNUSEDSIGNAL */

    /* verilator lint_off PINCONNECTEMPTY */
    dsp_perf_counters u_perf (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .run_clear         (rec_arm_pulse),
        .run_active        (rec_active),
        .tick_48k          (frame_start),
        .in_accept         (deck_out_valid && eq_in_ready),
        .in_ready_now      (eq_in_ready),
        .out_fire          (lim_out_valid),
        .out_l_q15         (lim_l_q15),
        .out_r_q15         (lim_r_q15),
        .clip_l_evt        (lim_clip_l || lat_mix_clip_l || lat_eq_clip_l),
        .clip_r_evt        (lim_clip_r || lat_mix_clip_r || lat_eq_clip_r),
        .crc_busy          (perf_crc_busy_u),
        .frame_count       (perf_frame_cnt_u),
        .missed_deadlines  (perf_missed_dl),
        .cur_lat_cycles    (perf_cur_lat_u),
        .min_lat_cycles    (perf_min_lat_u),
        .max_lat_cycles    (perf_max_lat_u),
        .min_ii_cycles     (perf_min_ii_u),
        .max_ii_cycles     (perf_max_ii_u),
        .total_busy_cycles (perf_busy_u),
        .total_idle_cycles (perf_idle_u),
        .clip_count_l      (perf_clip_l_u),
        .clip_count_r      (perf_clip_r_u),
        .out_crc32         (perf_crc32_u)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // -------------------------------------------------------------------------
    // UART Protocol v3 (Phase 5A + 6 Extensions)
    // -------------------------------------------------------------------------
    uart_proto_v3 #(
        .PING_PHASE_BYTE (8'h56),
        .PING_CAP_BYTE   (8'h0F)
    ) u_proto (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .rx_valid          (uart_rx_valid),
        .rx_data           (uart_rx_data),
        .tx_fifo_wr_en     (tx_fifo_wr_en),
        .tx_fifo_wr_data   (tx_fifo_wr_data),
        .tx_fifo_full      (tx_fifo_full),
        .tx_idle           (tx_idle_all),

        .tick_48k          (active_tick_48k),
        .audio_busy        (audio_busy),
        .frame_start       (frame_start),
        .snap_all_now      (snap_all_now),

        .ctrl_gain_a       (ctrl_gain_a),
        .ctrl_gain_b       (ctrl_gain_b),
        .ctrl_master_gain  (ctrl_master_gain),
        .ctrl_xfade_pos    (ctrl_xfade_pos),
        .ctrl_xfade_linear (ctrl_xfade_linear),
        .mixer_snap_pend   (mixer_snap_pend),

        .a_eq_low          (a_eq_low),
        .a_eq_mid          (a_eq_mid),
        .a_eq_high         (a_eq_high),
        .a_filter_pos      (a_filter_pos),
        .a_filter_res      (a_filter_res),
        .a_bass_kill       (a_bass_kill),
        .a_eq_bypass       (a_eq_bypass),
        .a_dsp_snap_pend   (a_dsp_snap_pend),
        .a_dsp_clear_pend  (a_dsp_clear_pend),

        .b_eq_low          (b_eq_low),
        .b_eq_mid          (b_eq_mid),
        .b_eq_high         (b_eq_high),
        .b_filter_pos      (b_filter_pos),
        .b_filter_res      (b_filter_res),
        .b_bass_kill       (b_bass_kill),
        .b_eq_bypass       (b_eq_bypass),
        .b_dsp_snap_pend   (b_dsp_snap_pend),
        .b_dsp_clear_pend  (b_dsp_clear_pend),
        .clear_dsp_pends   (clear_dsp_pends),

        .deck_cmd_valid    (deck_cmd_valid),
        .deck_cmd_id       (deck_cmd_id),
        .deck_cmd_op       (deck_cmd_op),
        .deck_cmd_arg0     (deck_cmd_arg0),
        .deck_cmd_w2       (deck_cmd_w2),
        .deck_cmd_w3       (deck_cmd_w3),

        .a_playing         (a_playing),
        .a_loop_en         (a_loop_en),
        .a_pos             (a_pos),
        .a_speed_target    (a_speed_target),
        .a_speed_cur       (a_speed_cur),
        .a_cue_pos         (a_cue_pos),
        .a_loop_start      (a_loop_start),
        .a_loop_end        (a_loop_end),
        .a_slot_base       (a_slot_base),
        .a_slot_len        (a_slot_len),

        .b_playing         (b_playing),
        .b_loop_en         (b_loop_en),
        .b_pos             (b_pos),
        .b_speed_target    (b_speed_target),
        .b_speed_cur       (b_speed_cur),
        .b_cue_pos         (b_cue_pos),
        .b_loop_start      (b_loop_start),
        .b_loop_end        (b_loop_end),
        .b_slot_base       (b_slot_base),
        .b_slot_len        (b_slot_len),

        .rec_cfg_base_addr  (rec_cfg_base_addr),
        .rec_cfg_max_frames (rec_cfg_max_frames),
        .rec_arm_pulse      (rec_arm_pulse),
        .rec_start_pulse    (rec_start_pulse),
        .rec_stop_pulse     (rec_stop_pulse),

        .rec_armed         (rec_armed),
        .rec_active        (rec_active),
        .rec_flushing      (rec_flushing),
        .rec_done          (rec_done),
        .rec_frames        (rec_frames),
        .rec_crc32         (rec_crc32),
        .rec_ovf_cnt       (rec_ovf_cnt),

        .ev_clear          (ev_clear),
        .ev_wr_en          (ev_wr_en),
        .ev_wr_data        (ev_wr_data),
        .ev_rd_addr        (ev_rd_addr),
        .ev_rd_data        (ev_rd_data),
        .ev_count          (ev_count),
        .ev_overflow_cnt   (ev_overflow_cnt),

        .sdram_init_done   (sdram_init_done),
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

        .p1_fifo_err_cnt   (p1_fifo_err_cnt),
        .p2_fifo_err_cnt   (p2_fifo_err_cnt),
        .p3_fifo_err_cnt   (p3_fifo_err_cnt),
        .underrun_cnt_a    (underrun_cnt_a),
        .underrun_cnt_b    (underrun_cnt_b),
        .clip_cnt_total    (clip_cnt_total),
        .max_cyc_in_frame  (max_cyc_in_frame),

        .cfg_i2s_enable          (cfg_i2s_enable),
        .cfg_i2s_mute            (cfg_i2s_mute),
        .cfg_i2s_swap_bck_data   (cfg_i2s_swap_bck_data),
        .cfg_i2s_test_tone       (cfg_i2s_test_tone),
        .cfg_audio_pace_mode     (cfg_audio_pace_mode),
        .cfg_limiter_enable      (cfg_limiter_enable),
        .cfg_clear_i2s_err_pulse (cfg_clear_i2s_err_pulse),

        .pll2_lock               (pll2_lock_s2),
        .i2s_underrun_cnt        (i2s_underrun_cnt_sync),
        .i2s_overflow_cnt        (i2s_overflow_cnt),
        .limiter_gr_cur_q15      (limiter_gr_q15),

        .vu_read_clear_pulse     (vu_read_clear_pulse),
        .vu_peak_a_q15           (vu_peak_a_q15),
        .vu_peak_b_q15           (vu_peak_b_q15),
        .vu_peak_ml_q15          (vu_peak_ml_q15),
        .vu_peak_mr_q15          (vu_peak_mr_q15),
        .vu_rms_a_q15            (vu_rms_a_q15),
        .vu_rms_b_q15            (vu_rms_b_q15),
        .vu_rms_ml_q15           (vu_rms_ml_q15),
        .vu_rms_mr_q15           (vu_rms_mr_q15),
        .vu_clip_flags           (vu_clip_flags),
        .vu_gr_min_q15           (vu_gr_min_q15),

        .spec_rd_idx             (spec_rd_idx),
        .spec_rd_val             (spec_rd_val),
        .fft_frame_cnt           (fft_frame_cnt),
        .fft_busy                (fft_busy),
        .fft_valid_seen          (fft_valid_seen)
    );

    // Status LEDs (active-low on Tang Nano 20K):
    // [0]=1Hz heartbeat, [1]=sdram_init_done, [2]=a_playing, [3]=b_playing, [4]=rec_active, [5]=error
    logic [25:0] hb_cnt;
    logic        hb_led;
    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            hb_cnt <= 26'd0;
            hb_led <= 1'b0;
        end else begin
            if (hb_cnt >= 26'd35_999_999) begin
                hb_cnt <= 26'd0;
                hb_led <= ~hb_led;
            end else begin
                hb_cnt <= hb_cnt + 26'd1;
            end
        end
    end

    wire any_err = (p1_fifo_err_cnt != 16'd0) || (p2_fifo_err_cnt != 16'd0) ||
                   (p3_fifo_err_cnt != 16'd0) || (rec_ovf_cnt != 16'd0) ||
                   (ev_overflow_cnt != 16'd0) || (perf_missed_dl != 32'd0) ||
                   (i2s_overflow_cnt != 16'd0);

    assign led_n = ~{any_err, rec_active, b_playing, a_playing, sdram_init_done, hb_led};

endmodule
