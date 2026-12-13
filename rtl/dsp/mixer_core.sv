// 2-Deck Stereo Digital DJ Mixer Core (Q1.15 -> Q1.23 -> Q10.38 -> Q10.23 -> Q10.38 -> Q1.23 -> Q1.15)
// 8-stage stallable pipeline (in_valid/in_ready/out_valid/out_ready) matching ref_model bit-for-bit.
`timescale 1ns/1ps

module mixer_core #(
    parameter int SMOOTHER_SHIFT_K = 6
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               in_valid,
    output logic               in_ready,
    input  logic               snap_smoothers,
    input  logic               ctrl_snap_now,
    input  logic signed [15:0] deck_a_l_q15,
    input  logic signed [15:0] deck_a_r_q15,
    input  logic signed [15:0] deck_b_l_q15,
    input  logic signed [15:0] deck_b_r_q15,
    input  logic [15:0]        ctrl_gain_a_uq15,
    input  logic [15:0]        ctrl_gain_b_uq15,
    input  logic [15:0]        ctrl_master_uq15,
    input  logic [15:0]        ctrl_xfade_uq0_16,
    input  logic               ctrl_xfade_linear,
    output logic               out_valid,
    input  logic               out_ready,
    output logic signed [15:0] master_l_q15,
    output logic signed [15:0] master_r_q15,
    output logic signed [23:0] master_l_q23,
    output logic signed [23:0] master_r_q23,
    output logic               clip_l,
    output logic               clip_r
);
    import fixed_point_pkg::*;

    logic pipe_en;
    logic accept_in;
    assign pipe_en   = !out_valid || out_ready;
    assign in_ready  = pipe_en;
    assign accept_in = in_valid && in_ready;

    // Smoothers (step/snap on accepted frame, or immediate snap on ctrl_snap_now)
    logic [15:0] s_gain_a_nxt, s_gain_b_nxt, s_master_nxt, s_xfade_nxt;
    logic        sm_tick;
    logic        sm_snap;
    assign sm_snap = (accept_in && snap_smoothers) || ctrl_snap_now;
    assign sm_tick = accept_in && !snap_smoothers && !ctrl_snap_now;

    /* verilator lint_off PINCONNECTEMPTY */
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_gain_a (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(ctrl_gain_a_uq15), .cur_val(), .next_val(s_gain_a_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_gain_b (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(ctrl_gain_b_uq15), .cur_val(), .next_val(s_gain_b_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_master (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(ctrl_master_uq15), .cur_val(), .next_val(s_master_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_xfade (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(ctrl_xfade_uq0_16), .cur_val(), .next_val(s_xfade_nxt)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Stage 0 -> Stage 0b: Register post-step smoother controls & audio before LUT lookup
    logic               st0_valid, st0_linear;
    logic [15:0]        st0_gain_a, st0_gain_b, st0_master, st0_xfade;
    logic signed [23:0] st0_a_l_q23, st0_a_r_q23, st0_b_l_q23, st0_b_r_q23;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st0_valid   <= 1'b0;
            st0_linear  <= 1'b0;
            st0_gain_a  <= 16'h8000;
            st0_gain_b  <= 16'h8000;
            st0_master  <= 16'h8000;
            st0_xfade   <= 16'h8000;
            st0_a_l_q23 <= 24'sd0;
            st0_a_r_q23 <= 24'sd0;
            st0_b_l_q23 <= 24'sd0;
            st0_b_r_q23 <= 24'sd0;
        end else if (pipe_en) begin
            st0_valid <= accept_in;
            if (accept_in) begin
                st0_linear  <= ctrl_xfade_linear;
                st0_gain_a  <= s_gain_a_nxt;
                st0_gain_b  <= s_gain_b_nxt;
                st0_master  <= s_master_nxt;
                st0_xfade   <= s_xfade_nxt;
                st0_a_l_q23 <= {deck_a_l_q15, 8'h00};
                st0_a_r_q23 <= {deck_a_r_q15, 8'h00};
                st0_b_l_q23 <= {deck_b_l_q15, 8'h00};
                st0_b_r_q23 <= {deck_b_r_q15, 8'h00};
            end
        end
    end

    // Stage 0b -> Stage 1 (2-cycle xfade_lut)
    logic        st1_valid;
    logic [15:0] lut_gain_a, lut_gain_b;

    xfade_lut u_xfade_lut (
        .clk           (clk),
        .rst_n         (rst_n),
        .pipe_en       (pipe_en),
        .valid_in      (st0_valid),
        .linear_curve  (st0_linear),
        .pos_uq0_16    (st0_xfade),
        .valid_out     (st1_valid),
        .gain_a_uq1_15 (lut_gain_a),
        .gain_b_uq1_15 (lut_gain_b)
    );

    // Explicit valid-gated FFs prevent Gowin SSRAM(RAM16) shift-register inference
    logic               st1a_valid;
    (* syn_srlstyle = "registers" *) logic signed [23:0] st1a_a_l_q23, st1a_a_r_q23, st1a_b_l_q23, st1a_b_r_q23;
    (* syn_srlstyle = "registers" *) logic [15:0]        st1a_gain_a, st1a_gain_b, st1a_master;
    (* syn_srlstyle = "registers" *) logic signed [23:0] st1_a_l_q23, st1_a_r_q23, st1_b_l_q23, st1_b_r_q23;
    (* syn_srlstyle = "registers" *) logic [15:0]        st1_gain_a, st1_gain_b, st1_master;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st1a_valid   <= 1'b0;
            st1a_a_l_q23 <= 24'sd0;
            st1a_a_r_q23 <= 24'sd0;
            st1a_b_l_q23 <= 24'sd0;
            st1a_b_r_q23 <= 24'sd0;
            st1a_gain_a  <= 16'h8000;
            st1a_gain_b  <= 16'h8000;
            st1a_master  <= 16'h8000;
            st1_a_l_q23  <= 24'sd0;
            st1_a_r_q23  <= 24'sd0;
            st1_b_l_q23  <= 24'sd0;
            st1_b_r_q23  <= 24'sd0;
            st1_gain_a   <= 16'h8000;
            st1_gain_b   <= 16'h8000;
            st1_master   <= 16'h8000;
        end else if (pipe_en) begin
            st1a_valid <= st0_valid;
            if (st0_valid) begin
                st1a_a_l_q23 <= st0_a_l_q23;
                st1a_a_r_q23 <= st0_a_r_q23;
                st1a_b_l_q23 <= st0_b_l_q23;
                st1a_b_r_q23 <= st0_b_r_q23;
                st1a_gain_a  <= st0_gain_a;
                st1a_gain_b  <= st0_gain_b;
                st1a_master  <= st0_master;
            end
            if (st1a_valid) begin
                st1_a_l_q23  <= st1a_a_l_q23;
                st1_a_r_q23  <= st1a_a_r_q23;
                st1_b_l_q23  <= st1a_b_l_q23;
                st1_b_r_q23  <= st1a_b_r_q23;
                st1_gain_a   <= st1a_gain_a;
                st1_gain_b   <= st1a_gain_b;
                st1_master   <= st1a_master;
            end
        end
    end

    // Stage 1 -> Stage 2a: Registered 16x16 unsigned gain multiply (dedicated DSP/multiplier stage)
    logic               st2a_valid;
    logic [31:0]        st2a_eff_a_prod, st2a_eff_b_prod;
    logic [15:0]        st2a_master;
    logic signed [23:0] st2a_a_l_q23, st2a_a_r_q23, st2a_b_l_q23, st2a_b_r_q23;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st2a_valid      <= 1'b0;
            st2a_eff_a_prod <= 32'd0;
            st2a_eff_b_prod <= 32'd0;
            st2a_master     <= 16'h8000;
            st2a_a_l_q23    <= 24'sd0;
            st2a_a_r_q23    <= 24'sd0;
            st2a_b_l_q23    <= 24'sd0;
            st2a_b_r_q23    <= 24'sd0;
        end else if (pipe_en) begin
            st2a_valid <= st1_valid;
            if (st1_valid) begin
                st2a_eff_a_prod <= {16'd0, st1_gain_a} * {16'd0, lut_gain_a};
                st2a_eff_b_prod <= {16'd0, st1_gain_b} * {16'd0, lut_gain_b};
                st2a_master     <= st1_master;
                st2a_a_l_q23    <= st1_a_l_q23;
                st2a_a_r_q23    <= st1_a_r_q23;
                st2a_b_l_q23    <= st1_b_l_q23;
                st2a_b_r_q23    <= st1_b_r_q23;
            end
        end
    end

    // Stage 2a -> Stage 2b: RNE >> 15 and clamp to UQ1.15
    logic               st2_valid;
    logic [15:0]        st2_eff_a, st2_eff_b, st2_master;
    logic signed [23:0] st2_a_l_q23, st2_a_r_q23, st2_b_l_q23, st2_b_r_q23;

    logic [16:0] eff_a_raw, eff_b_raw;
    always_comb begin
        eff_a_raw = rne_shift_u32_15(st2a_eff_a_prod);
        eff_b_raw = rne_shift_u32_15(st2a_eff_b_prod);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st2_valid   <= 1'b0;
            st2_eff_a   <= 16'd0;
            st2_eff_b   <= 16'd0;
            st2_master  <= 16'h8000;
            st2_a_l_q23 <= 24'sd0;
            st2_a_r_q23 <= 24'sd0;
            st2_b_l_q23 <= 24'sd0;
            st2_b_r_q23 <= 24'sd0;
        end else if (pipe_en) begin
            st2_valid <= st2a_valid;
            if (st2a_valid) begin
                st2_eff_a   <= (eff_a_raw > 17'd65535) ? 16'hFFFF : eff_a_raw[15:0];
                st2_eff_b   <= (eff_b_raw > 17'd65535) ? 16'hFFFF : eff_b_raw[15:0];
                st2_master  <= st2a_master;
                st2_a_l_q23 <= st2a_a_l_q23;
                st2_a_r_q23 <= st2a_a_r_q23;
                st2_b_l_q23 <= st2a_b_l_q23;
                st2_b_r_q23 <= st2a_b_r_q23;
            end
        end
    end

    // Stage 2b -> Stage 3a: Channel MAC in Q10.38 (registered before RNE)
    logic               st3a_valid;
    logic signed [47:0] st3a_sum_l_q10_38, st3a_sum_r_q10_38;
    logic [15:0]        st3a_master;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st3a_valid        <= 1'b0;
            st3a_sum_l_q10_38 <= 48'sd0;
            st3a_sum_r_q10_38 <= 48'sd0;
            st3a_master       <= 16'h8000;
        end else if (pipe_en) begin
            st3a_valid <= st2_valid;
            if (st2_valid) begin
                st3a_sum_l_q10_38 <= ($signed(st2_a_l_q23) * $signed({1'b0, st2_eff_a}))
                                   + ($signed(st2_b_l_q23) * $signed({1'b0, st2_eff_b}));
                st3a_sum_r_q10_38 <= ($signed(st2_a_r_q23) * $signed({1'b0, st2_eff_a}))
                                   + ($signed(st2_b_r_q23) * $signed({1'b0, st2_eff_b}));
                st3a_master       <= st2_master;
            end
        end
    end

    // Stage 3a -> Stage 3b: RNE >> 15 -> Q10.23
    logic               st3_valid;
    logic signed [32:0] st3_sum_l_q10_23, st3_sum_r_q10_23;
    logic [15:0]        st3_master;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st3_valid        <= 1'b0;
            st3_sum_l_q10_23 <= 33'sd0;
            st3_sum_r_q10_23 <= 33'sd0;
            st3_master       <= 16'h8000;
        end else if (pipe_en) begin
            st3_valid <= st3a_valid;
            if (st3a_valid) begin
                st3_sum_l_q10_23 <= rne_shift_s48_15(st3a_sum_l_q10_38);
                st3_sum_r_q10_23 <= rne_shift_s48_15(st3a_sum_r_q10_38);
                st3_master       <= st3a_master;
            end
        end
    end

    // Stage 3 -> Stage 4: Master gain multiplication in Q10.38 (dedicated DSP register stage)
    logic               st4_valid;
    logic signed [47:0] st4_m_l_q10_38, st4_m_r_q10_38;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st4_valid      <= 1'b0;
            st4_m_l_q10_38 <= 48'sd0;
            st4_m_r_q10_38 <= 48'sd0;
        end else if (pipe_en) begin
            st4_valid <= st3_valid;
            if (st3_valid) begin
                st4_m_l_q10_38 <= st3_sum_l_q10_23 * $signed({1'b0, st3_master});
                st4_m_r_q10_38 <= st3_sum_r_q10_23 * $signed({1'b0, st3_master});
            end
        end
    end

    // Stage 4 -> Stage 5: Master RNE >> 15 -> sat Q1.23 -> RNE >> 8 -> sat Q1.15
    logic signed [32:0] m_l_rnd23, m_r_rnd23;
    logic signed [23:0] l_q23_sat, r_q23_sat;
    logic               l_c23, r_c23;
    logic signed [23:0] l_q15_rnd, r_q15_rnd;

    always_comb begin
        m_l_rnd23 = rne_shift_s48_15(st4_m_l_q10_38);
        m_r_rnd23 = rne_shift_s48_15(st4_m_r_q10_38);
        l_q23_sat = sat_q23_val(m_l_rnd23);
        r_q23_sat = sat_q23_val(m_r_rnd23);
        l_c23     = sat_q23_clip(m_l_rnd23);
        r_c23     = sat_q23_clip(m_r_rnd23);
        l_q15_rnd = rne_shift_s32_8({{8{l_q23_sat[23]}}, l_q23_sat});
        r_q15_rnd = rne_shift_s32_8({{8{r_q23_sat[23]}}, r_q23_sat});
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid    <= 1'b0;
            master_l_q15 <= 16'sd0;
            master_r_q15 <= 16'sd0;
            master_l_q23 <= 24'sd0;
            master_r_q23 <= 24'sd0;
            clip_l       <= 1'b0;
            clip_r       <= 1'b0;
        end else if (pipe_en) begin
            out_valid <= st4_valid;
            if (st4_valid) begin
                master_l_q23 <= l_q23_sat;
                master_r_q23 <= r_q23_sat;
                master_l_q15 <= sat_q15_val(l_q15_rnd);
                master_r_q15 <= sat_q15_val(r_q15_rnd);
                clip_l       <= l_c23 || sat_q15_clip(l_q15_rnd);
                clip_r       <= r_c23 || sat_q15_clip(r_q15_rnd);
            end
        end
    end
endmodule
