// Simulation-only behavioral model of Gowin rPLL for full-top testbench checks
`timescale 1ns/1ps

module rPLL #(
    parameter string FCLKIN          = "27",
    parameter string DYN_IDIV_SEL    = "false",
    parameter int    IDIV_SEL        = 0,
    parameter string DYN_FBDIV_SEL   = "false",
    parameter int    FBDIV_SEL       = 0,
    parameter string DYN_ODIV_SEL    = "false",
    parameter int    ODIV_SEL        = 2,
    parameter string PSDA_SEL        = "0000",
    parameter string DYN_DA_EN       = "false",
    parameter string DUTYDA_SEL      = "1000",
    parameter logic  CLKOUT_FT_DIR   = 1'b1,
    parameter logic  CLKOUTP_FT_DIR  = 1'b1,
    parameter int    CLKOUT_DLY_STEP = 0,
    parameter int    CLKOUTP_DLY_STEP= 0,
    parameter string CLKFB_SEL       = "internal",
    parameter string CLKOUT_BYPASS   = "false",
    parameter string CLKOUTP_BYPASS  = "false",
    parameter string CLKOUTD_BYPASS  = "false",
    parameter int    DYN_SDIV_SEL    = 2,
    parameter string CLKOUTD_SRC     = "CLKOUT",
    parameter string CLKOUTD3_SRC    = "CLKOUT",
    parameter string DEVICE          = "GW2A-18C"
) (
    output logic       CLKOUT,
    output logic       LOCK,
    output logic       CLKOUTP,
    output logic       CLKOUTD,
    output logic       CLKOUTD3,
    input  logic       RESET,
    input  logic       RESET_P,
    input  logic       CLKIN,
    input  logic       CLKFB,
    input  logic [5:0] FBDSEL,
    input  logic [5:0] IDSEL,
    input  logic [5:0] ODSEL,
    input  logic [3:0] PSDA,
    input  logic [3:0] DUTYDA,
    input  logic [3:0] FDLY
);
    // 27 MHz * (FBDIV_SEL + 1) / (IDIV_SEL + 1)
    localparam real OUT_FREQ_MHZ = 27.0 * (FBDIV_SEL + 1) / (IDIV_SEL + 1);
    localparam real HALF_PERIOD_NS = 500.0 / OUT_FREQ_MHZ;

    logic clk_gen = 1'b0;
    int   lock_cnt = 0;

    always #(HALF_PERIOD_NS) clk_gen = ~clk_gen;

    always_ff @(posedge clk_gen or posedge RESET or posedge RESET_P) begin
        if (RESET || RESET_P) begin
            lock_cnt <= 0;
            LOCK     <= 1'b0;
        end else if (lock_cnt < 16) begin
            lock_cnt <= lock_cnt + 1;
            LOCK     <= 1'b0;
        end else begin
            LOCK <= 1'b1;
        end
    end

    assign CLKOUT   = (CLKOUT_BYPASS == "true") ? CLKIN : clk_gen;
    assign CLKOUTP  = CLKOUT;
    assign CLKOUTD  = CLKOUT;
    assign CLKOUTD3 = CLKOUT;
endmodule
