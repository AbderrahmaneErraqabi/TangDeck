// TangDeck Phase 0 Top-Level for Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7)
// Select clock configuration via compile-time define:
//   CFG_27M : Bare-metal 27.000 MHz oscillator @ 115,200 baud (BIT_TICKS=234)
//   CFG_72M : GW2AR-18 rPLL @ 72.000 MHz (IDIV=3, FBDIV=8, ODIV=8, VCO=576 MHz) [default]
//   CFG_96M : GW2AR-18 rPLL @ 96.000 MHz (IDIV=9, FBDIV=32, ODIV=8, VCO=768 MHz) STA feasibility
`timescale 1ns/1ps

module tangdeck_phase0_top #(
    parameter int unsigned SIM_IDLE_GAP_CYCLES = 0
) (
    input  logic       clk_27m,
    input  logic       uart_rx,
    output logic       uart_tx,
    input  logic       btn_s1,
    input  logic       btn_s2,
    output logic [5:0] led_n
);
`ifdef CFG_27M
    localparam int unsigned CLK_FREQ_HZ       = 27_000_000;
    localparam logic [15:0] DEFAULT_BIT_TICKS = 16'd234;
    localparam logic [7:0]  CLK_MHZ_ID        = 8'd27;
`elsif CFG_96M
    localparam int unsigned CLK_FREQ_HZ       = 96_000_000;
    localparam logic [15:0] DEFAULT_BIT_TICKS = 16'd833;
    localparam logic [7:0]  CLK_MHZ_ID        = 8'd96;
`else
    localparam int unsigned CLK_FREQ_HZ       = 72_000_000;
    localparam logic [15:0] DEFAULT_BIT_TICKS = 16'd625;
    localparam logic [7:0]  CLK_MHZ_ID        = 8'd72;
`endif

    localparam int unsigned IDLE_GAP = (SIM_IDLE_GAP_CYCLES > 0) ? SIM_IDLE_GAP_CYCLES : (CLK_FREQ_HZ / 250);

    logic clk_sys;
    logic pll_lock;

`ifdef CFG_27M
    assign clk_sys  = clk_27m;
    assign pll_lock = 1'b1;
`else
`ifdef CFG_96M
    localparam int PLL_IDIV_SEL  = 8;   // IDIV = 9  -> PFD = 3.000 MHz
    localparam int PLL_FBDIV_SEL = 31;  // FBDIV = 32 -> CLKOUT = 96.000 MHz
    localparam int PLL_ODIV_SEL  = 8;   // VCO = 768.0 MHz
`else
    localparam int PLL_IDIV_SEL  = 2;   // IDIV = 3  -> PFD = 9.000 MHz
    localparam int PLL_FBDIV_SEL = 7;   // FBDIV = 8 -> CLKOUT = 72.000 MHz
    localparam int PLL_ODIV_SEL  = 8;   // VCO = 576.0 MHz
`endif

    logic clkoutp_unused;
    logic clkoutd_unused;
    logic clkoutd3_unused;

    rPLL #(
        .FCLKIN         ("27"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (PLL_IDIV_SEL),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (PLL_FBDIV_SEL),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (PLL_ODIV_SEL),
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

    // Power-on reset + optional S2 soft reset (20 ms hold @ 27 MHz)
    logic [15:0] por_cnt = 16'd0;
    logic        por_done = 1'b0;
    logic        s2_sync1 = 1'b0;
    logic        s2_sync2 = 1'b0;
    logic [19:0] s2_hold_cnt = 20'd0;
    logic        soft_rst_req = 1'b0;

    always_ff @(posedge clk_27m) begin
        if (por_cnt != 16'hFFFF) begin
            por_cnt  <= por_cnt + 16'd1;
            por_done <= 1'b0;
        end else begin
            por_done <= 1'b1;
        end

        s2_sync1 <= btn_s2;
        s2_sync2 <= s2_sync1;
        if (s2_sync2) begin
            if (s2_hold_cnt < 20'd540_000) begin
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

    logic [5:0] led_on;
    phase0_diag_engine #(
        .CLK_FREQ_HZ       (CLK_FREQ_HZ),
        .DEFAULT_BIT_TICKS (DEFAULT_BIT_TICKS),
        .CLK_MHZ_ID        (CLK_MHZ_ID),
        .IDLE_GAP_CYCLES   (IDLE_GAP)
    ) u_diag_engine (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .uart_rx_pin   (uart_rx),
        .uart_tx_pin   (uart_tx),
        .btn_clear_err (btn_s1),
        .led_on        (led_on)
    );

    // Onboard LEDs are active-low
    assign led_n = ~led_on;
endmodule
