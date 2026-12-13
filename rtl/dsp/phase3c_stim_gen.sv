// Deterministic Phase 3C Dual-Deck Audio & DJ Control Automation Generator
// Produces reproducible Q1.15 stereo stems via 4 xorshift32 LFSRs + 16-regime DJ EQ/Filter/Mix automation.
// All control outputs are registered cleanly on frame step for >= 81 MHz timing closure.
`timescale 1ns/1ps

module phase3c_stim_gen (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               run_clear,
    input  logic               step_en,
    output logic signed [15:0] deck_a_l_q15,
    output logic signed [15:0] deck_a_r_q15,
    output logic signed [15:0] deck_b_l_q15,
    output logic signed [15:0] deck_b_r_q15,
    output logic [15:0]        a_eq_low_uq15,
    output logic [15:0]        a_eq_mid_uq15,
    output logic [15:0]        a_eq_high_uq15,
    output logic [5:0]         a_filter_pos,
    output logic [1:0]         a_filter_res,
    output logic               a_bass_kill,
    output logic               a_eq_bypass,
    output logic [15:0]        b_eq_low_uq15,
    output logic [15:0]        b_eq_mid_uq15,
    output logic [15:0]        b_eq_high_uq15,
    output logic [5:0]         b_filter_pos,
    output logic [1:0]         b_filter_res,
    output logic               b_bass_kill,
    output logic               b_eq_bypass,
    output logic [15:0]        ctrl_gain_a_uq15,
    output logic [15:0]        ctrl_gain_b_uq15,
    output logic [15:0]        ctrl_master_uq15,
    output logic [15:0]        ctrl_xfade_uq0_16,
    output logic               ctrl_xfade_linear
);
    function automatic logic [31:0] xs_step(input logic [31:0] x);
        logic [31:0] x1, x2;
        x1 = x ^ (x << 13);
        x2 = x1 ^ (x1 >> 17);
        return x2 ^ (x2 << 5);
    endfunction

    logic [31:0] s0, s1, s2, s3;
    logic [10:0] frame_idx;
    logic [10:0] next_idx;
    assign next_idx = frame_idx + 11'd1;

    assign deck_a_l_q15 = $signed(s0[15:0]);
    assign deck_a_r_q15 = $signed(s1[15:0]);
    assign deck_b_l_q15 = $signed(s2[15:0]);
    assign deck_b_r_q15 = $signed(s3[15:0]);

    logic [3:0] nxt_regime;
    logic [7:0] nxt_tri_sweep;
    assign nxt_regime    = next_idx[10:7];
    assign nxt_tri_sweep = next_idx[8] ? ~next_idx[7:0] : next_idx[7:0];

    logic [15:0] nxt_a_low, nxt_a_mid, nxt_a_high;
    logic [5:0]  nxt_a_fpos;
    logic [1:0]  nxt_a_fres;
    logic        nxt_a_bk, nxt_a_byp;
    logic [15:0] nxt_b_low, nxt_b_mid, nxt_b_high;
    logic [5:0]  nxt_b_fpos;
    logic [1:0]  nxt_b_fres;
    logic        nxt_b_bk, nxt_b_byp;
    logic [15:0] nxt_ga, nxt_gb, nxt_gm, nxt_xf;
    logic        nxt_xf_lin;

    always_comb begin
        nxt_a_low  = 16'h8000;
        nxt_a_mid  = 16'h8000;
        nxt_a_high = 16'h8000;
        nxt_a_fpos = 6'd32;
        nxt_a_fres = 2'd0;
        nxt_a_bk   = 1'b0;
        nxt_a_byp  = 1'b0;

        nxt_b_low  = 16'h8000;
        nxt_b_mid  = 16'h8000;
        nxt_b_high = 16'h8000;
        nxt_b_fpos = 6'd32;
        nxt_b_fres = 2'd0;
        nxt_b_bk   = 1'b0;
        nxt_b_byp  = 1'b0;

        nxt_ga     = 16'h8000;
        nxt_gb     = 16'h8000;
        nxt_gm     = 16'h8000;
        nxt_xf     = {nxt_tri_sweep, nxt_tri_sweep};
        nxt_xf_lin = next_idx[9];

        case (nxt_regime)
            4'd0: begin end
            4'd1: begin
                nxt_a_low = 16'hFFFF;
                nxt_ga    = 16'hA800;
            end
            4'd2: begin
                nxt_a_bk   = 1'b1;
                nxt_b_mid  = 16'hC000;
                nxt_b_high = 16'hE000;
            end
            4'd3: begin
                nxt_a_fpos = 6'd10;
                nxt_a_fres = 2'd2;
                nxt_b_fpos = 6'd48;
                nxt_b_fres = 2'd1;
            end
            4'd4: begin
                nxt_a_mid  = 16'h0000;
                nxt_b_fpos = 6'd16;
                nxt_b_fres = 2'd3;
            end
            4'd5: begin
                nxt_b_bk   = 1'b1;
                nxt_a_high = 16'hFFFF;
                nxt_gm     = 16'hB000;
            end
            4'd6: begin
                nxt_a_fpos = 6'd56;
                nxt_a_fres = 2'd3;
                nxt_b_fpos = 6'd52;
                nxt_b_fres = 2'd3;
            end
            4'd7: begin
                nxt_a_byp = 1'b1;
                nxt_b_mid = 16'h2000;
            end
            4'd8: begin
                nxt_a_low  = 16'hD000;
                nxt_a_high = 16'hD000;
                nxt_b_low  = 16'hD000;
                nxt_gm     = 16'hC000;
            end
            4'd9: begin
                nxt_a_fpos = 6'd24;
                nxt_a_fres = 2'd1;
                nxt_b_byp  = 1'b1;
                nxt_b_fpos = 6'd22;
                nxt_b_fres = 2'd2;
            end
            4'd10: begin
                nxt_a_bk  = 1'b1;
                nxt_b_bk  = 1'b1;
                nxt_a_mid = 16'hF000;
                nxt_b_mid = 16'hF000;
            end
            4'd11: begin
                nxt_a_fpos = 6'd36;
                nxt_a_fres = 2'd2;
                nxt_b_fpos = 6'd28;
                nxt_b_fres = 2'd2;
                nxt_gb     = 16'hC000;
            end
            4'd12: begin
                nxt_a_low  = 16'hB800;
                nxt_a_mid  = 16'h3000;
                nxt_a_high = 16'hB800;
                nxt_b_low  = 16'hB800;
                nxt_b_mid  = 16'h3000;
                nxt_b_high = 16'hB800;
            end
            4'd13: begin
                nxt_a_low  = 16'h0000;
                nxt_a_mid  = 16'h0000;
                nxt_a_high = 16'h0000;
                nxt_b_low  = 16'hFFFF;
                nxt_b_mid  = 16'hA000;
                nxt_b_high = 16'hFFFF;
            end
            4'd14: begin
                nxt_a_fpos = 6'd4;
                nxt_a_fres = 2'd3;
                nxt_b_fpos = 6'd60;
                nxt_b_fres = 2'd3;
            end
            default: begin
                nxt_a_low  = 16'h8000;
                nxt_a_mid  = 16'h8000;
                nxt_a_high = 16'h8000;
                nxt_gm     = 16'h8000;
            end
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s0                <= 32'h13579BDF;
            s1                <= 32'h2468ACE1;
            s2                <= 32'hCAFEBABE;
            s3                <= 32'hDEADBEEF;
            frame_idx         <= 11'd0;
            a_eq_low_uq15     <= 16'h8000;
            a_eq_mid_uq15     <= 16'h8000;
            a_eq_high_uq15    <= 16'h8000;
            a_filter_pos      <= 6'd32;
            a_filter_res      <= 2'd0;
            a_bass_kill       <= 1'b0;
            a_eq_bypass       <= 1'b0;
            b_eq_low_uq15     <= 16'h8000;
            b_eq_mid_uq15     <= 16'h8000;
            b_eq_high_uq15    <= 16'h8000;
            b_filter_pos      <= 6'd32;
            b_filter_res      <= 2'd0;
            b_bass_kill       <= 1'b0;
            b_eq_bypass       <= 1'b0;
            ctrl_gain_a_uq15  <= 16'h8000;
            ctrl_gain_b_uq15  <= 16'h8000;
            ctrl_master_uq15  <= 16'h8000;
            ctrl_xfade_uq0_16 <= 16'h0000;
            ctrl_xfade_linear <= 1'b0;
        end else if (run_clear) begin
            s0                <= 32'h13579BDF;
            s1                <= 32'h2468ACE1;
            s2                <= 32'hCAFEBABE;
            s3                <= 32'hDEADBEEF;
            frame_idx         <= 11'd0;
            a_eq_low_uq15     <= 16'h8000;
            a_eq_mid_uq15     <= 16'h8000;
            a_eq_high_uq15    <= 16'h8000;
            a_filter_pos      <= 6'd32;
            a_filter_res      <= 2'd0;
            a_bass_kill       <= 1'b0;
            a_eq_bypass       <= 1'b0;
            b_eq_low_uq15     <= 16'h8000;
            b_eq_mid_uq15     <= 16'h8000;
            b_eq_high_uq15    <= 16'h8000;
            b_filter_pos      <= 6'd32;
            b_filter_res      <= 2'd0;
            b_bass_kill       <= 1'b0;
            b_eq_bypass       <= 1'b0;
            ctrl_gain_a_uq15  <= 16'h8000;
            ctrl_gain_b_uq15  <= 16'h8000;
            ctrl_master_uq15  <= 16'h8000;
            ctrl_xfade_uq0_16 <= 16'h0000;
            ctrl_xfade_linear <= 1'b0;
        end else if (step_en) begin
            s0                <= xs_step(s0);
            s1                <= xs_step(s1);
            s2                <= xs_step(s2);
            s3                <= xs_step(s3);
            frame_idx         <= next_idx;
            a_eq_low_uq15     <= nxt_a_low;
            a_eq_mid_uq15     <= nxt_a_mid;
            a_eq_high_uq15    <= nxt_a_high;
            a_filter_pos      <= nxt_a_fpos;
            a_filter_res      <= nxt_a_fres;
            a_bass_kill       <= nxt_a_bk;
            a_eq_bypass       <= nxt_a_byp;
            b_eq_low_uq15     <= nxt_b_low;
            b_eq_mid_uq15     <= nxt_b_mid;
            b_eq_high_uq15    <= nxt_b_high;
            b_filter_pos      <= nxt_b_fpos;
            b_filter_res      <= nxt_b_fres;
            b_bass_kill       <= nxt_b_bk;
            b_eq_bypass       <= nxt_b_byp;
            ctrl_gain_a_uq15  <= nxt_ga;
            ctrl_gain_b_uq15  <= nxt_gb;
            ctrl_master_uq15  <= nxt_gm;
            ctrl_xfade_uq0_16 <= nxt_xf;
            ctrl_xfade_linear <= nxt_xf_lin;
        end
    end
endmodule
