// Equal-power crossfader LUT (257 entries, UQ1.15) with RNE linear interpolation
`timescale 1ns/1ps

module xfade_lut (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        valid_in,
    input  logic [15:0] pos_uq0_16,
    output logic        valid_out,
    output logic [15:0] gain_a_uq1_15,
    output logic [15:0] gain_b_uq1_15
);
    import fixed_point_pkg::*;
    `include "xfade_lut_data.svh"

    logic [8:0]         idx0;
    logic [8:0]         idx1;
    logic [7:0]         frac;
    logic signed [16:0] a0, a1, b0, b1;
    logic signed [31:0] prod_a, prod_b;
    logic signed [23:0] da, db;
    logic [15:0]        next_a, next_b;

    always_comb begin
        idx0 = {1'b0, pos_uq0_16[15:8]};
        idx1 = idx0 + 9'd1;
        frac = pos_uq0_16[7:0];

        a0 = $signed({1'b0, xfade_lut_a_lookup(idx0)});
        a1 = $signed({1'b0, xfade_lut_a_lookup(idx1)});
        b0 = $signed({1'b0, xfade_lut_b_lookup(idx0)});
        b1 = $signed({1'b0, xfade_lut_b_lookup(idx1)});

        prod_a = $signed(a1 - a0) * $signed({1'b0, frac});
        prod_b = $signed(b1 - b0) * $signed({1'b0, frac});

        da = rne_shift_s32_8(prod_a);
        db = rne_shift_s32_8(prod_b);

        if (pos_uq0_16 == 16'hFFFF) begin
            next_a = xfade_lut_a_lookup(9'd256);
            next_b = xfade_lut_b_lookup(9'd256);
        end else begin
            next_a = a0[15:0] + da[15:0];
            next_b = b0[15:0] + db[15:0];
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_out     <= 1'b0;
            gain_a_uq1_15 <= 16'd23170;
            gain_b_uq1_15 <= 16'd23170;
        end else begin
            valid_out <= valid_in;
            if (valid_in) begin
                gain_a_uq1_15 <= next_a;
                gain_b_uq1_15 <= next_b;
            end
        end
    end
endmodule
