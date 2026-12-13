// TangDeck Phase 3A Continuous USB Streaming Benchmark Top-Level
// Target: Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7) @ 72.000 MHz
// Safety: MAX98357A pins (51, 54, 55, 56) remain completely unassigned and undriven.
// Active-low LEDs:
//   led_n[0]: 1 Hz heartbeat
//   led_n[1]: Continuous stream active
//   led_n[2]: Concurrent SET_CTRL RX pulse (40 ms stretch)
//   led_n[3]: Sticky error latch (CRC / framing / RX or TX FIFO overflow)
//   led_n[4]: UART TX activity pulse (40 ms stretch)
//   led_n[5]: rPLL lock
`timescale 1ns/1ps

module tangdeck_phase3a_bench_top #(
    parameter int unsigned SIM_FAST_POR        = 0,
    parameter int unsigned SIM_BAUD_REVERT     = 0,
    parameter int unsigned SIM_RX_TIMEOUT      = 0
) (
    input  logic       clk_27m,
    input  logic       uart_rx,
    output logic       uart_tx,
    input  logic       btn_s1,
    input  logic       btn_s2,
    output logic [5:0] led_n
);
    localparam logic [15:0] DEFAULT_BIT_TICKS  = 16'd24; // 3,000,000 baud @ 72 MHz
    localparam int unsigned BAUD_REVERT_EFF    = (SIM_BAUD_REVERT > 0) ? SIM_BAUD_REVERT : 144_000_000;
    localparam int unsigned RX_TIMEOUT_EFF     = (SIM_RX_TIMEOUT > 0)  ? SIM_RX_TIMEOUT  : 720_000;
    localparam logic [25:0] HB_HALF_M1         = 26'd35_999_999;
    localparam logic [21:0] STRETCH_CYCLES     = 22'd2_880_000;
    localparam logic [15:0] POR_TERM_COUNT     = (SIM_FAST_POR != 0) ? 16'd15 : 16'hFFFF;
    localparam logic [19:0] S2_HOLD_TERM       = (SIM_FAST_POR != 0) ? 20'd16 : 20'd540_000;

    logic clk_sys;
    logic pll_lock;

`ifdef SIM_BYPASS_PLL
    assign clk_sys  = clk_27m;
    assign pll_lock = 1'b1;
`else
    logic clkoutp_unused, clkoutd_unused, clkoutd3_unused;
    rPLL #(
        .FCLKIN         ("27"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (2),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (7),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (8),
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

    // Power-on reset + optional S2 soft reset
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

    logic [15:0] cfg_bit_ticks;
    logic [15:0] cfg_inter_byte_ticks;

    // RX UART -> 256-byte RX BSRAM FIFO
    logic [7:0] uart_rx_data;
    logic       uart_rx_valid;
    logic       uart_framing_err;
    logic       uart_rx_busy_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    uart_rx u_uart_rx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (cfg_bit_ticks),
        .rx_pin        (uart_rx),
        .rx_data       (uart_rx_data),
        .rx_valid      (uart_rx_valid),
        .framing_err   (uart_framing_err),
        .rx_busy       (uart_rx_busy_unused)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic       rx_fifo_full_unused;
    logic       rx_fifo_empty;
    logic       rx_fifo_rd_en;
    logic [7:0] rx_fifo_rd_data;
    logic [8:0] rx_fifo_count_unused;
    logic       rx_fifo_overflow;

    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(8)) u_rx_fifo (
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

    // 4096-byte deep TX BSRAM FIFO -> paced UART TX
    logic        tx_fifo_wr_en;
    logic [7:0]  tx_fifo_wr_data;
    logic        tx_fifo_full;
    logic        tx_fifo_rd_en;
    logic [7:0]  tx_fifo_rd_data;
    logic        tx_fifo_empty;
    logic [12:0] tx_fifo_count;
    logic        tx_fifo_overflow;

    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(12)) u_tx_fifo (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .wr_en          (tx_fifo_wr_en),
        .wr_data        (tx_fifo_wr_data),
        .full           (tx_fifo_full),
        .rd_en          (tx_fifo_rd_en),
        .rd_data        (tx_fifo_rd_data),
        .empty          (tx_fifo_empty),
        .count          (tx_fifo_count),
        .overflow_pulse (tx_fifo_overflow)
    );

    logic        uart_tx_valid;
    logic        uart_tx_ready;
    logic        uart_tx_busy;
    logic        uart_tx_busy_d1;
    logic        tx_rd_pending;
    logic [15:0] ib_wait_cnt;

    assign tx_fifo_rd_en = !tx_fifo_empty && !tx_rd_pending;
    assign uart_tx_valid = tx_rd_pending && (ib_wait_cnt == 16'd0);

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            tx_rd_pending   <= 1'b0;
            uart_tx_busy_d1 <= 1'b0;
            ib_wait_cnt     <= 16'd0;
        end else begin
            uart_tx_busy_d1 <= uart_tx_busy;

            if (uart_tx_valid && uart_tx_ready) begin
                tx_rd_pending <= 1'b0;
            end else if (tx_fifo_rd_en) begin
                tx_rd_pending <= 1'b1;
            end

            // Load inter-byte TX pacing countdown upon stop-bit completion
            if (uart_tx_busy_d1 && !uart_tx_busy) begin
                ib_wait_cnt <= cfg_inter_byte_ticks;
            end else if (ib_wait_cnt != 16'd0) begin
                ib_wait_cnt <= ib_wait_cnt - 16'd1;
            end
        end
    end

    uart_tx u_uart_tx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (cfg_bit_ticks),
        .tx_data       (tx_fifo_rd_data),
        .tx_valid      (uart_tx_valid),
        .tx_ready      (uart_tx_ready),
        .tx_busy       (uart_tx_busy),
        .tx_pin        (uart_tx)
    );

    logic stream_active;
    logic ctrl_rx_pulse;
    logic err_latched;
    logic tx_uart_active;
    assign tx_uart_active = uart_tx_busy || tx_rd_pending || (ib_wait_cnt != 16'd0);

    stream_bench_engine #(
        .CLK_MHZ_ID         (8'd72),
        .DEFAULT_BIT_TICKS  (DEFAULT_BIT_TICKS),
        .BAUD_REVERT_CYCLES (BAUD_REVERT_EFF),
        .RX_TIMEOUT_CYCLES  (RX_TIMEOUT_EFF)
    ) u_bench (
        .clk                  (clk_sys),
        .rst_n                (rst_sync_n),
        .rx_fifo_empty        (rx_fifo_empty),
        .rx_fifo_rd_en        (rx_fifo_rd_en),
        .rx_fifo_rd_data      (rx_fifo_rd_data),
        .tx_fifo_full         (tx_fifo_full),
        .tx_fifo_empty        (tx_fifo_empty),
        .tx_fifo_count        (tx_fifo_count),
        .tx_fifo_wr_en        (tx_fifo_wr_en),
        .tx_fifo_wr_data      (tx_fifo_wr_data),
        .tx_uart_busy         (tx_uart_active),
        .cfg_bit_ticks        (cfg_bit_ticks),
        .cfg_inter_byte_ticks (cfg_inter_byte_ticks),
        .uart_framing_err     (uart_framing_err),
        .rx_fifo_overflow     (rx_fifo_overflow),
        .tx_fifo_overflow     (tx_fifo_overflow),
        .stream_active        (stream_active),
        .ctrl_rx_pulse        (ctrl_rx_pulse),
        .err_latched          (err_latched)
    );

    // Status LED stretchers
    logic [25:0] hb_cnt;
    logic        hb_led;
    logic [21:0] ctrl_act_cnt;
    logic [21:0] tx_act_cnt;
    logic        btn_s1_unused;
    assign btn_s1_unused = btn_s1;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            hb_cnt       <= 26'd0;
            hb_led       <= 1'b0;
            ctrl_act_cnt <= 22'd0;
            tx_act_cnt   <= 22'd0;
        end else begin
            if (hb_cnt >= HB_HALF_M1) begin
                hb_cnt <= 26'd0;
                hb_led <= ~hb_led;
            end else begin
                hb_cnt <= hb_cnt + 26'd1;
            end

            if (ctrl_rx_pulse) begin
                ctrl_act_cnt <= STRETCH_CYCLES;
            end else if (ctrl_act_cnt != 22'd0) begin
                ctrl_act_cnt <= ctrl_act_cnt - 22'd1;
            end

            if (uart_tx_valid && uart_tx_ready) begin
                tx_act_cnt <= STRETCH_CYCLES;
            end else if (tx_act_cnt != 22'd0) begin
                tx_act_cnt <= tx_act_cnt - 22'd1;
            end
        end
    end

    logic [5:0] led_on;
    assign led_on[0] = hb_led;
    assign led_on[1] = stream_active;
    assign led_on[2] = (ctrl_act_cnt != 22'd0);
    assign led_on[3] = err_latched;
    assign led_on[4] = (tx_act_cnt != 22'd0) && !btn_s1_unused;
    assign led_on[5] = pll_lock;

    assign led_n = ~led_on;
endmodule
