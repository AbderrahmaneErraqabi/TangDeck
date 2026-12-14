// Simulation wrapper instantiating tangdeck_phase5_6_top + JEDEC SDRAM model
`timescale 1ns/1ps

module phase5_6_sim_wrap (
    input  logic        clk,
    input  logic        clk_i2s,
    /* verilator lint_off SYNCASYNCNET */
    input  logic        rst_n,
    /* verilator lint_on SYNCASYNCNET */
    input  logic        uart_rx,
    output logic        uart_tx,
    output logic [5:0]  led_n,

    output logic        i2s_bck,
    output logic        i2s_lrck,
    output logic        i2s_data,

    output logic        init_verified,
    output logic [31:0] violation_cnt,
    output logic [31:0] viol_mask,
    output logic [31:0] ref_seen_cnt
);

    logic        O_sdram_clk, O_sdram_cke, O_sdram_cs_n, O_sdram_cas_n, O_sdram_ras_n, O_sdram_wen_n;
    logic [3:0]  O_sdram_dqm;
    logic [10:0] O_sdram_addr;
    logic [1:0]  O_sdram_ba;

    logic [31:0] dq_to_ctrl, dq_from_ctrl;
    logic        dq_oe_from_ctrl;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        model_dq_driving_u;
    /* verilator lint_on UNUSEDSIGNAL */

    tangdeck_phase5_6_top #(
        .SIM_FAST_POR      (1),
        .SDRAM_INIT_CYCLES (16)
    ) u_dut (
        .clk_27m          (clk),
        .sim_clk_i2s      (clk_i2s),
        .uart_rx          (uart_rx),
        .uart_tx          (uart_tx),
        .btn_s1           (1'b0),
        .btn_s2           (~rst_n),
        .led_n            (led_n),
        .i2s_bck          (i2s_bck),
        .i2s_lrck         (i2s_lrck),
        .i2s_data         (i2s_data),
        .O_sdram_clk      (O_sdram_clk),
        .O_sdram_cke      (O_sdram_cke),
        .O_sdram_cs_n     (O_sdram_cs_n),
        .O_sdram_cas_n    (O_sdram_cas_n),
        .O_sdram_ras_n    (O_sdram_ras_n),
        .O_sdram_wen_n    (O_sdram_wen_n),
        .O_sdram_dqm      (O_sdram_dqm),
        .O_sdram_addr     (O_sdram_addr),
        .O_sdram_ba       (O_sdram_ba),
        .sim_sdram_dq_in  (dq_to_ctrl),
        .sim_sdram_dq_out (dq_from_ctrl),
        .sim_sdram_dq_oe  (dq_oe_from_ctrl)
    );

    sdram_model_gw2ar18 #(
        .MIN_INIT_CYCLES (16)
    ) u_model (
        .sdram_clk             (O_sdram_clk),
        .rst_n                 (rst_n),
        .sdram_cke             (O_sdram_cke),
        .sdram_cs_n            (O_sdram_cs_n),
        .sdram_ras_n           (O_sdram_ras_n),
        .sdram_cas_n           (O_sdram_cas_n),
        .sdram_wen_n           (O_sdram_wen_n),
        .sdram_ba              (O_sdram_ba),
        .sdram_addr            (O_sdram_addr),
        .sdram_dqm             (O_sdram_dqm),
        .sdram_dq_from_ctrl    (dq_from_ctrl),
        .sdram_dq_oe_from_ctrl (dq_oe_from_ctrl),
        .sdram_dq_to_ctrl      (dq_to_ctrl),
        .sdram_dq_driving      (model_dq_driving_u),
        .init_verified         (init_verified),
        .violation_cnt         (violation_cnt),
        .viol_mask             (viol_mask),
        .ref_seen_cnt          (ref_seen_cnt)
    );

endmodule
