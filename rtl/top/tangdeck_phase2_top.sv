// TangDeck Phase 2 Top-Level: Physical FPGA Dual-Deck Stereo Audio Mixer over 3 Mbaud UART
// Target: Sipeed Tang Nano 20K (Gowin GW2AR-LV18QN88C8/I7)
// Active-low LED mapping:
//   led_n[0]: 1 Hz clock heartbeat
//   led_n[1]: UART RX/TX activity pulse stretcher (~40 ms)
//   led_n[2]: Audio clip latch (cleared by btn_s1 or SET_CTRL clear_clips)
//   led_n[3]: CRC / UART framing / FIFO overflow error latch (cleared by btn_s1 or SET_CTRL clear_err_cnts)
//   led_n[4]: Audio mixer frame activity pulse stretcher (~40 ms)
//   led_n[5]: rPLL lock indicator (lit while pll_lock == 1)
`timescale 1ns/1ps

module tangdeck_phase2_top #(
    parameter int unsigned SIM_FAST_POR   = 0,
    parameter int unsigned SIM_RX_TIMEOUT = 0
) (
    input  logic       clk_27m,
    input  logic       uart_rx,
    output logic       uart_tx,
    input  logic       btn_s1,
    input  logic       btn_s2,
    output logic [5:0] led_n
);
    localparam int unsigned CLK_FREQ_HZ       = 72_000_000;
    localparam logic [15:0] UART_BIT_TICKS    = 16'd24; // 72,000,000 / 24 = 3,000,000 baud (0.00% err)
    localparam logic [7:0]  CLK_MHZ_ID        = 8'd72;
    localparam int unsigned RX_TIMEOUT_EFF    = (SIM_RX_TIMEOUT > 0) ? SIM_RX_TIMEOUT : 720_000;
    localparam int unsigned HB_HALF_CYCLES    = CLK_FREQ_HZ / 2;
    localparam logic [25:0] HB_HALF_M1        = 26'(HB_HALF_CYCLES - 1);
    localparam int unsigned STRETCH_CYCLES    = CLK_FREQ_HZ / 25; // 40 ms pulse stretch
    localparam logic [15:0] POR_TERM_COUNT    = (SIM_FAST_POR != 0) ? 16'd15 : 16'hFFFF;
    localparam logic [19:0] S2_HOLD_TERM      = (SIM_FAST_POR != 0) ? 20'd16 : 20'd540_000;

    logic clk_sys;
    logic pll_lock;

`ifdef SIM_BYPASS_PLL
    assign clk_sys  = clk_27m;
    assign pll_lock = 1'b1;
`else
    logic clkoutp_unused;
    logic clkoutd_unused;
    logic clkoutd3_unused;

    rPLL #(
        .FCLKIN         ("27"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (2),       // IDIV = 3  -> PFD = 9.000 MHz
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (7),       // FBDIV = 8 -> CLKOUT = 72.000 MHz
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (8),       // VCO = 576.0 MHz
        .PSDA_SEL       ("0000"),
        .DYN_DA_EN      ("true"),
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
        .CLKOUTP  (clkoutp_unused),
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

    // Power-on reset + optional S2 soft reset (FPGA GSR initializes registers to 0)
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

    logic async_rst_n;
    logic rst_sync_n;
    assign async_rst_n = por_done && pll_lock && !soft_rst_req;

    reset_sync #(.STAGES(3)) u_rst_sync (
        .clk        (clk_sys),
        .async_rst_n(async_rst_n),
        .rst_sync_n (rst_sync_n)
    );

    // Physical UART RX & TX @ 3,000,000 baud
    logic [7:0] uart_rx_data;
    logic       uart_rx_valid;
    logic       uart_framing_err;
    logic       uart_rx_busy_unused;

    logic [7:0] uart_tx_data;
    logic       uart_tx_valid;
    logic       uart_tx_ready;
    logic       uart_tx_busy_unused;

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

    // RX FIFO (512 bytes, BSRAM)
    logic       rx_fifo_full_unused;
    logic       rx_fifo_empty;
    logic       rx_fifo_rd_en;
    logic [7:0] rx_fifo_rd_data;
    logic [9:0] rx_fifo_count_unused;
    logic       rx_fifo_overflow;

    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(9)) u_rx_fifo (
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

    // TX FIFO (256 bytes, BSRAM) + 1-cycle read-latency bridge to uart_tx
    logic       tx_fifo_wr_en;
    logic [7:0] tx_fifo_wr_data;
    logic       tx_fifo_full;
    logic       tx_fifo_rd_en;
    logic [7:0] tx_fifo_rd_data;
    logic       tx_fifo_empty;
    logic [8:0] tx_fifo_count_unused;
    logic       tx_fifo_overflow;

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
        .count          (tx_fifo_count_unused),
        .overflow_pulse (tx_fifo_overflow)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic tx_rd_pending;
    assign tx_fifo_rd_en = !tx_fifo_empty && !tx_rd_pending;
    assign uart_tx_valid = tx_rd_pending;
    assign uart_tx_data  = tx_fifo_rd_data;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            tx_rd_pending <= 1'b0;
        end else begin
            if (tx_rd_pending && uart_tx_ready) begin
                tx_rd_pending <= 1'b0;
            end else if (tx_fifo_rd_en) begin
                tx_rd_pending <= 1'b1;
            end
        end
    end

    // Protocol v1 + Stereo Mixer Core
    logic mix_activity_pulse;
    logic clip_latched;
    logic err_latched;

    uart_proto_v1 #(
        .CLK_FREQ_HZ       (CLK_FREQ_HZ),
        .CLK_MHZ_ID        (CLK_MHZ_ID),
        .MAX_CHUNK_FRAMES  (12),
        .SMOOTHER_SHIFT_K  (6),
        .RX_TIMEOUT_CYCLES (RX_TIMEOUT_EFF)
    ) u_proto_v1 (
        .clk                (clk_sys),
        .rst_n              (rst_sync_n),
        .rx_fifo_empty      (rx_fifo_empty),
        .rx_fifo_rd_en      (rx_fifo_rd_en),
        .rx_fifo_rd_data    (rx_fifo_rd_data),
        .tx_fifo_full       (tx_fifo_full),
        .tx_fifo_wr_en      (tx_fifo_wr_en),
        .tx_fifo_wr_data    (tx_fifo_wr_data),
        .uart_framing_err   (uart_framing_err),
        .rx_fifo_overflow   (rx_fifo_overflow),
        .tx_fifo_overflow   (tx_fifo_overflow),
        .btn_clear_latches  (btn_s1),
        .mix_activity_pulse (mix_activity_pulse),
        .clip_latched       (clip_latched),
        .err_latched        (err_latched)
    );

    // Active-high internal LED signals -> active-low board outputs
    logic [25:0] hb_cnt;
    logic        hb_led;
    logic [21:0] uart_act_cnt;
    logic [21:0] mix_act_cnt;
    logic        uart_act_evt;

    assign uart_act_evt = uart_rx_valid || (uart_tx_valid && uart_tx_ready);

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            hb_cnt       <= 26'd0;
            hb_led       <= 1'b0;
            uart_act_cnt <= 22'd0;
            mix_act_cnt  <= 22'd0;
        end else begin
            if (hb_cnt >= HB_HALF_M1) begin
                hb_cnt <= 26'd0;
                hb_led <= ~hb_led;
            end else begin
                hb_cnt <= hb_cnt + 26'd1;
            end

            if (uart_act_evt) begin
                uart_act_cnt <= STRETCH_CYCLES[21:0];
            end else if (uart_act_cnt != 22'd0) begin
                uart_act_cnt <= uart_act_cnt - 22'd1;
            end

            if (mix_activity_pulse) begin
                mix_act_cnt <= STRETCH_CYCLES[21:0];
            end else if (mix_act_cnt != 22'd0) begin
                mix_act_cnt <= mix_act_cnt - 22'd1;
            end
        end
    end

    logic [5:0] led_on;
    assign led_on[0] = hb_led;
    assign led_on[1] = (uart_act_cnt != 22'd0);
    assign led_on[2] = clip_latched;
    assign led_on[3] = err_latched;
    assign led_on[4] = (mix_act_cnt != 22'd0);
    assign led_on[5] = pll_lock;

    assign led_n = ~led_on;
endmodule
