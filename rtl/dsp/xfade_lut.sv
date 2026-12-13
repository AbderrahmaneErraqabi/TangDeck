// Equal-power crossfader LUT (257 entries, UQ1.15) and linear curve with 2-stage pipeline
`timescale 1ns/1ps

module xfade_lut (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        pipe_en,
    input  logic        valid_in,
    input  logic        linear_curve,
    input  logic [15:0] pos_uq0_16,
    output logic        valid_out,
    output logic [15:0] gain_a_uq1_15,
    output logic [15:0] gain_b_uq1_15
);
    import fixed_point_pkg::*;
    `include "xfade_lut_data.svh"

    // Stage 1: ROM lookup + control decode
    logic [8:0]         idx0, idx1;
    logic               s1_valid;
    logic               s1_linear;
    logic               s1_is_max;
    logic [15:0]        s1_pos;
    logic [7:0]         s1_frac;
    logic signed [16:0] s1_a0, s1_a1, s1_b0, s1_b1;

    always_comb begin
        idx0 = {1'b0, pos_uq0_16[15:8]};
        idx1 = idx0 + 9'd1;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1_valid  <= 1'b0;
            s1_linear <= 1'b0;
            s1_is_max <= 1'b0;
            s1_pos    <= 16'h8000;
            s1_frac   <= 8'd0;
            s1_a0     <= 17'sd23170;
            s1_a1     <= 17'sd23170;
            s1_b0     <= 17'sd23170;
            s1_b1     <= 17'sd23170;
        end else if (pipe_en) begin
            s1_valid <= valid_in;
            if (valid_in) begin
                s1_linear <= linear_curve;
                s1_is_max <= (pos_uq0_16 == 16'hFFFF);
                s1_pos    <= pos_uq0_16;
                s1_frac   <= pos_uq0_16[7:0];
                s1_a0     <= $signed({1'b0, xfade_lut_a_lookup(idx0)});
                s1_a1     <= $signed({1'b0, xfade_lut_a_lookup(idx1)});
                s1_b0     <= $signed({1'b0, xfade_lut_b_lookup(idx0)});
                s1_b1     <= $signed({1'b0, xfade_lut_b_lookup(idx1)});
            end
        end
    end

    // Stage 2: RNE linear interpolation / linear curve select
    logic signed [31:0] prod_a, prod_b;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [23:0] da, db;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [15:0]        lin_gb;
    logic [15:0]        next_a, next_b;

    always_comb begin
        prod_a = $signed(s1_a1 - s1_a0) * $signed({1'b0, s1_frac});
        prod_b = $signed(s1_b1 - s1_b0) * $signed({1'b0, s1_frac});

        da = rne_shift_s32_8(prod_a);
        db = rne_shift_s32_8(prod_b);

        lin_gb = {1'b0, s1_pos[15:1]} + ((s1_pos[0] && s1_pos[1]) ? 16'd1 : 16'd0);

        if (s1_is_max) begin
            next_a = 16'd0;
            next_b = 16'd32768;
        end else if (s1_linear) begin
            next_b = lin_gb;
            next_a = 16'd32768 - lin_gb;
        end else begin
            next_a = s1_a0[15:0] + da[15:0];
            next_b = s1_b0[15:0] + db[15:0];
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_out     <= 1'b0;
            gain_a_uq1_15 <= 16'd23170;
            gain_b_uq1_15 <= 16'd23170;
        end else if (pipe_en) begin
            valid_out <= s1_valid;
            if (s1_valid) begin
                gain_a_uq1_15 <= next_a;
                gain_b_uq1_15 <= next_b;
            end
        end
    end
endmodule
