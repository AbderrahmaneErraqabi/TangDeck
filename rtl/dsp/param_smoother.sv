// Exact-converging minimum-1-LSB exponential parameter smoother (0-LSB steady-state error)
`timescale 1ns/1ps

module param_smoother #(
    parameter int                  WIDTH    = 16,
    parameter int                  SHIFT_K  = 6,
    parameter logic [WIDTH-1:0]    INIT_VAL = WIDTH'(16'h8000)
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               tick_en,
    input  logic               snap_en,
    input  logic [WIDTH-1:0]   target_val,
    output logic [WIDTH-1:0]   cur_val,
    output logic [WIDTH-1:0]   next_val
);
    logic [WIDTH-1:0] diff_up, diff_dn;
    logic [WIDTH-1:0] mag_up, mag_dn;
    logic [WIDTH-1:0] step_up, step_dn;
    logic [WIDTH-1:0] val_up, val_dn;
    logic [WIDTH-1:0] stepped_val;
    logic             is_lt, is_eq;

    always_comb begin
        is_eq   = (target_val == cur_val);
        is_lt   = (target_val < cur_val);
        diff_up = target_val - cur_val;
        diff_dn = cur_val - target_val;
        mag_up  = diff_up >> SHIFT_K;
        mag_dn  = diff_dn >> SHIFT_K;
        step_up = (mag_up == WIDTH'(0)) ? WIDTH'(1) : mag_up;
        step_dn = (mag_dn == WIDTH'(0)) ? WIDTH'(1) : mag_dn;
        val_up  = cur_val + step_up;
        val_dn  = cur_val - step_dn;

        stepped_val = is_eq ? cur_val : (is_lt ? val_dn : val_up);
        next_val    = snap_en ? target_val : stepped_val;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cur_val <= INIT_VAL;
        end else if (snap_en || tick_en) begin
            cur_val <= next_val;
        end
    end
endmodule
