// Fixed-point RNE rounding and symmetric saturation primitives for TangDeck Phase 1
// Bit-exact match with ref_model/include/tangdeck_ref/fixed_point.hpp
`timescale 1ns/1ps

package fixed_point_pkg;
    localparam logic signed [23:0] Q23_MIN = -24'sd8388608;
    localparam logic signed [23:0] Q23_MAX =  24'sd8388607;
    localparam logic signed [15:0] Q15_MIN = -16'sd32768;
    localparam logic signed [15:0] Q15_MAX =  16'sd32767;

    // Signed 48-bit -> 33-bit RNE arithmetic right shift by 15
    function automatic logic signed [32:0] rne_shift_s48_15(input logic signed [47:0] x);
        logic        guard;
        logic        sticky;
        logic        lsb;
        logic        round_up;
        logic signed [32:0] shifted;
        begin
            guard    = x[14];
            sticky   = |x[13:0];
            lsb      = x[15];
            round_up = guard & (sticky | lsb);
            shifted  = $signed(x[47:15]);
            rne_shift_s48_15 = shifted + (round_up ? 33'sd1 : 33'sd0);
        end
    endfunction

    // Signed 32-bit -> 24-bit RNE arithmetic right shift by 8
    function automatic logic signed [23:0] rne_shift_s32_8(input logic signed [31:0] x);
        logic        guard;
        logic        sticky;
        logic        lsb;
        logic        round_up;
        logic signed [23:0] shifted;
        begin
            guard    = x[7];
            sticky   = |x[6:0];
            lsb      = x[8];
            round_up = guard & (sticky | lsb);
            shifted  = $signed(x[31:8]);
            rne_shift_s32_8 = shifted + (round_up ? 24'sd1 : 24'sd0);
        end
    endfunction

    // Unsigned 32-bit -> 17-bit RNE logical right shift by 15
    function automatic logic [16:0] rne_shift_u32_15(input logic [31:0] x);
        logic        guard;
        logic        sticky;
        logic        lsb;
        logic        round_up;
        logic [16:0] shifted;
        begin
            guard    = x[14];
            sticky   = |x[13:0];
            lsb      = x[15];
            round_up = guard & (sticky | lsb);
            shifted  = x[31:15];
            rne_shift_u32_15 = shifted + (round_up ? 17'd1 : 17'd0);
        end
    endfunction

    // Symmetric Q1.23 saturation from 33-bit signed value
    function automatic logic signed [23:0] sat_q23_val(input logic signed [32:0] v);
        begin
            if (v > 33'sd8388607)       sat_q23_val = Q23_MAX;
            else if (v < -33'sd8388608) sat_q23_val = Q23_MIN;
            else                        sat_q23_val = v[23:0];
        end
    endfunction

    function automatic logic sat_q23_clip(input logic signed [32:0] v);
        begin
            sat_q23_clip = (v > 33'sd8388607) || (v < -33'sd8388608);
        end
    endfunction

    // Symmetric Q1.15 saturation from 24-bit signed value
    function automatic logic signed [15:0] sat_q15_val(input logic signed [23:0] v);
        begin
            if (v > 24'sd32767)       sat_q15_val = Q15_MAX;
            else if (v < -24'sd32768) sat_q15_val = Q15_MIN;
            else                      sat_q15_val = v[15:0];
        end
    endfunction

    function automatic logic sat_q15_clip(input logic signed [23:0] v);
        begin
            sat_q15_clip = (v > 24'sd32767) || (v < -24'sd32768);
        end
    endfunction
endpackage
