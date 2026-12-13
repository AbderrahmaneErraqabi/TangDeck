// Exact-converging minimum-1-LSB exponential parameter smoother (0-LSB steady-state error)
`timescale 1ns/1ps

module param_smoother #(
    parameter int          SHIFT_K  = 6,
    parameter logic [15:0] INIT_VAL = 16'h8000
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        tick_en,
    input  logic        snap_en,
    input  logic [15:0] target_val,
    output logic [15:0] cur_val,
    output logic [15:0] next_val
);
    logic signed [16:0] diff;
    logic [15:0]        abs_diff;
    logic [15:0]        mag;
    logic [15:0]        step_mag;
    logic [15:0]        stepped_val;

    always_comb begin
        diff     = $signed({1'b0, target_val}) - $signed({1'b0, cur_val});
        abs_diff = (diff < 17'sd0) ? (cur_val - target_val) : (target_val - cur_val);
        mag      = abs_diff >> SHIFT_K;
        step_mag = (abs_diff == 16'd0) ? 16'd0 : ((mag == 16'd0) ? 16'd1 : mag);

        if (diff > 17'sd0) begin
            stepped_val = cur_val + step_mag;
        end else if (diff < 17'sd0) begin
            stepped_val = cur_val - step_mag;
        end else begin
            stepped_val = cur_val;
        end

        next_val = snap_en ? target_val : stepped_val;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cur_val <= INIT_VAL;
        end else if (snap_en || tick_en) begin
            cur_val <= next_val;
        end
    end
endmodule
