// Simulation wrapper connecting dj_eq_filter_core -> mixer_core for bit-exact Verilator co-sim
`timescale 1ns/1ps

module phase3b_core_wrap #(
    parameter int SMOOTHER_SHIFT_K = 6
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               in_valid,
    output logic               in_ready,
    input  logic               snap_smoothers,
    input  logic               ctrl_snap_now,
    input  logic               clear_states,
    input  logic signed [15:0] deck_a_l_q15,
    input  logic signed [15:0] deck_a_r_q15,
    input  logic signed [15:0] deck_b_l_q15,
    input  logic signed [15:0] deck_b_r_q15,
    input  logic [15:0]        a_eq_low_uq15,
    input  logic [15:0]        a_eq_mid_uq15,
    input  logic [15:0]        a_eq_high_uq15,
    input  logic [5:0]         a_filter_pos,
    input  logic [1:0]         a_filter_res,
    input  logic               a_bass_kill,
    input  logic               a_eq_bypass,
    input  logic [15:0]        b_eq_low_uq15,
    input  logic [15:0]        b_eq_mid_uq15,
    input  logic [15:0]        b_eq_high_uq15,
    input  logic [5:0]         b_filter_pos,
    input  logic [1:0]         b_filter_res,
    input  logic               b_bass_kill,
    input  logic               b_eq_bypass,
    input  logic [15:0]        ctrl_gain_a_uq15,
    input  logic [15:0]        ctrl_gain_b_uq15,
    input  logic [15:0]        ctrl_master_uq15,
    input  logic [15:0]        ctrl_xfade_uq0_16,
    input  logic               ctrl_xfade_linear,
    output logic               out_valid,
    input  logic               out_ready,
    output logic signed [15:0] master_l_q15,
    output logic signed [15:0] master_r_q15,
    output logic               clip_l,
    output logic               clip_r
);
    logic               dsp_out_valid, mix_in_ready;
    logic signed [15:0] eq_a_l, eq_a_r, eq_b_l, eq_b_r;
    logic               dsp_clip_l, dsp_clip_r;
    logic               mix_clip_l, mix_clip_r;
    logic               lat_dsp_clip_l, lat_dsp_clip_r;
    logic signed [23:0] unused_l23, unused_r23;

    dj_eq_filter_core #(.SMOOTHER_SHIFT_K(SMOOTHER_SHIFT_K)) u_dsp (
        .clk              (clk),
        .rst_n            (rst_n),
        .in_valid         (in_valid),
        .in_ready         (in_ready),
        .snap_smoothers   (snap_smoothers),
        .ctrl_snap_now    (ctrl_snap_now),
        .clear_states     (clear_states),
        .deck_a_l_in_q15  (deck_a_l_q15),
        .deck_a_r_in_q15  (deck_a_r_q15),
        .deck_b_l_in_q15  (deck_b_l_q15),
        .deck_b_r_in_q15  (deck_b_r_q15),
        .a_eq_low_uq15    (a_eq_low_uq15),
        .a_eq_mid_uq15    (a_eq_mid_uq15),
        .a_eq_high_uq15   (a_eq_high_uq15),
        .a_filter_pos     (a_filter_pos),
        .a_filter_res     (a_filter_res),
        .a_bass_kill      (a_bass_kill),
        .a_eq_bypass      (a_eq_bypass),
        .b_eq_low_uq15    (b_eq_low_uq15),
        .b_eq_mid_uq15    (b_eq_mid_uq15),
        .b_eq_high_uq15   (b_eq_high_uq15),
        .b_filter_pos     (b_filter_pos),
        .b_filter_res     (b_filter_res),
        .b_bass_kill      (b_bass_kill),
        .b_eq_bypass      (b_eq_bypass),
        .out_valid        (dsp_out_valid),
        .out_ready        (mix_in_ready),
        .deck_a_l_out_q15 (eq_a_l),
        .deck_a_r_out_q15 (eq_a_r),
        .deck_b_l_out_q15 (eq_b_l),
        .deck_b_r_out_q15 (eq_b_r),
        .clip_l           (dsp_clip_l),
        .clip_r           (dsp_clip_r)
    );

    logic               lat_snap, lat_xfade_lin;
    logic [15:0]        lat_ga, lat_gb, lat_gm, lat_xf;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lat_snap      <= 1'b0;
            lat_xfade_lin <= 1'b0;
            lat_ga        <= 16'h8000;
            lat_gb        <= 16'h8000;
            lat_gm        <= 16'h8000;
            lat_xf        <= 16'h8000;
        end else if (in_valid && in_ready) begin
            lat_snap      <= snap_smoothers;
            lat_xfade_lin <= ctrl_xfade_linear;
            lat_ga        <= ctrl_gain_a_uq15;
            lat_gb        <= ctrl_gain_b_uq15;
            lat_gm        <= ctrl_master_uq15;
            lat_xf        <= ctrl_xfade_uq0_16;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lat_dsp_clip_l <= 1'b0;
            lat_dsp_clip_r <= 1'b0;
        end else if (dsp_out_valid && mix_in_ready) begin
            lat_dsp_clip_l <= dsp_clip_l;
            lat_dsp_clip_r <= dsp_clip_r;
        end
    end

    /* verilator lint_off PINCONNECTEMPTY */
    mixer_core #(.SMOOTHER_SHIFT_K(SMOOTHER_SHIFT_K)) u_mix (
        .clk               (clk),
        .rst_n             (rst_n),
        .in_valid          (dsp_out_valid),
        .in_ready          (mix_in_ready),
        .snap_smoothers    (lat_snap),
        .ctrl_snap_now     (ctrl_snap_now),
        .deck_a_l_q15      (eq_a_l),
        .deck_a_r_q15      (eq_a_r),
        .deck_b_l_q15      (eq_b_l),
        .deck_b_r_q15      (eq_b_r),
        .ctrl_gain_a_uq15  (lat_ga),
        .ctrl_gain_b_uq15  (lat_gb),
        .ctrl_master_uq15  (lat_gm),
        .ctrl_xfade_uq0_16 (lat_xf),
        .ctrl_xfade_linear (lat_xfade_lin),
        .out_valid         (out_valid),
        .out_ready         (out_ready),
        .master_l_q15      (master_l_q15),
        .master_r_q15      (master_r_q15),
        .master_l_q23      (unused_l23),
        .master_r_q23      (unused_r23),
        .clip_l            (mix_clip_l),
        .clip_r            (mix_clip_r)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    assign clip_l = mix_clip_l || lat_dsp_clip_l;
    assign clip_r = mix_clip_r || lat_dsp_clip_r;
endmodule
