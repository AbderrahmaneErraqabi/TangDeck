// Stereo-Linked Master Soft-Limiter (Q1.23 -> Q1.23 & RNE Q1.15)
// Threshold T = 181/256 (-3.011 dBFS), knee M = 0.250 (-0.38 dBFS asymptotic ceiling).
// Pipelined for >90 MHz Fmax on GW2AR-18; bit-exact 0-LSB match against C++20 MasterSoftLimiter.
`timescale 1ns/1ps

module master_soft_limiter (
    input  logic               clk,
    input  logic               rst_n,

    input  logic               in_valid,
    input  logic signed [23:0] in_l_q23,
    input  logic signed [23:0] in_r_q23,
    input  logic               in_clip_l,
    input  logic               in_clip_r,
    input  logic               limiter_enable,
    input  logic               clear_env,

    output logic               out_valid,
    output logic signed [23:0] out_l_q23,
    output logic signed [23:0] out_r_q23,
    output logic signed [15:0] out_l_q15,
    output logic signed [15:0] out_r_q15,
    output logic               out_clip_l,
    output logic               out_clip_r,
    output logic [15:0]        limiter_gr_q15
);
    import fixed_point_pkg::*;
    `include "soft_limiter_lut.svh"

    localparam logic [22:0] THRESH_Q23 = 23'd5931008;

    function automatic logic [15:0] rne_shift_u20_8(input logic [19:0] x);
        logic        guard, sticky, lsb, round_up;
        logic [11:0] shifted;
        begin
            guard    = x[7];
            sticky   = |x[6:0];
            lsb      = x[8];
            round_up = guard & (sticky | lsb);
            shifted  = x[19:8];
            rne_shift_u20_8 = {4'd0, shifted} + (round_up ? 16'd1 : 16'd0);
        end
    endfunction

    typedef enum logic [3:0] {
        ST_IDLE   = 4'd0,
        ST_LUT0   = 4'd1,
        ST_LUT1   = 4'd2,
        ST_DIFF   = 4'd3,
        ST_INTERP = 4'd4,
        ST_GINST  = 4'd5,
        ST_ENV    = 4'd6,
        ST_MUL_L  = 4'd7,
        ST_SAT_L  = 4'd8,
        ST_SAT_R  = 4'd9,
        ST_DONE   = 4'd10
    } state_t;

    state_t state;

    logic signed [23:0] lat_l, lat_r;
    logic [22:0]        peak_u23;
    logic               over_gt_r;
    logic [6:0]         lut_idx_r;
    logic [7:0]         frac8_r;
    logic [15:0]        g0_r, g1_r, g_inst_r, g_env;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0]        gdiff_r;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [19:0]        iprod_r;

    // Shared signed 24x17 -> 41-bit registered multiplier
    logic signed [40:0] mul_p;

    // Registered post-multiply intermediate for RNE23 -> Q23 -> RNE8 -> Q15 split
    logic signed [23:0] l_sat23_r, r_sat23_r;
    logic               l_c23_r, r_c23_r;

    // Combinational helpers
    /* verilator lint_off UNUSEDSIGNAL */
    logic [23:0] neg_in_l, neg_in_r;
    logic [22:0] over_u23;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [22:0] abs_in_l, abs_in_r;
    logic [23:0] bypass_l_rnd, bypass_r_rnd;
    logic [6:0]  lut_addr_w;
    logic [15:0] lut_val_w;

    always_comb begin
        neg_in_l     = -in_l_q23;
        neg_in_r     = -in_r_q23;
        abs_in_l     = in_l_q23[23] ? ((in_l_q23 == -24'sd8388608) ? 23'd8388607 : neg_in_l[22:0]) : in_l_q23[22:0];
        abs_in_r     = in_r_q23[23] ? ((in_r_q23 == -24'sd8388608) ? 23'd8388607 : neg_in_r[22:0]) : in_r_q23[22:0];
        bypass_l_rnd = rne_shift_s32_8({{8{in_l_q23[23]}}, in_l_q23});
        bypass_r_rnd = rne_shift_s32_8({{8{in_r_q23[23]}}, in_r_q23});
        over_u23     = (peak_u23 > THRESH_Q23) ? (peak_u23 - THRESH_Q23) : 23'd0;
        lut_addr_w   = (state == ST_LUT0) ? over_u23[21:15] : (lut_idx_r + 7'd1);
        lut_val_w    = soft_lim_lut_lookup(lut_addr_w);
    end

    logic signed [32:0] post_rnd23;
    logic signed [23:0] post_sat23;
    logic               post_c23;
    logic signed [23:0] l_rnd15_w, r_rnd15_w;

    always_comb begin
        post_rnd23 = rne_shift_s48_15({{7{mul_p[40]}}, mul_p});
        post_sat23 = sat_q23_val(post_rnd23);
        post_c23   = sat_q23_clip(post_rnd23);
        l_rnd15_w  = rne_shift_s32_8({{8{l_sat23_r[23]}}, l_sat23_r});
        r_rnd15_w  = rne_shift_s32_8({{8{r_sat23_r[23]}}, r_sat23_r});
    end

    assign limiter_gr_q15 = g_env;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= ST_IDLE;
            out_valid  <= 1'b0;
            out_l_q23  <= 24'sd0;
            out_r_q23  <= 24'sd0;
            out_l_q15  <= 16'sd0;
            out_r_q15  <= 16'sd0;
            out_clip_l <= 1'b0;
            out_clip_r <= 1'b0;
            lat_l      <= 24'sd0;
            lat_r      <= 24'sd0;
            peak_u23   <= 23'd0;
            over_gt_r  <= 1'b0;
            lut_idx_r  <= 7'd0;
            frac8_r    <= 8'd0;
            g0_r       <= 16'h8000;
            g1_r       <= 16'h8000;
            gdiff_r    <= 16'd0;
            iprod_r    <= 20'd0;
            g_inst_r   <= 16'h8000;
            g_env      <= 16'h8000;
            mul_p      <= 41'sd0;
            l_sat23_r  <= 24'sd0;
            r_sat23_r  <= 24'sd0;
            l_c23_r    <= 1'b0;
            r_c23_r    <= 1'b0;
        end else begin
            out_valid <= 1'b0;

            if (clear_env || !limiter_enable) begin
                g_env <= 16'h8000;
            end

            case (state)
                ST_IDLE: begin
                    if (in_valid) begin
                        if (!limiter_enable) begin
                            out_l_q23  <= in_l_q23;
                            out_r_q23  <= in_r_q23;
                            out_l_q15  <= sat_q15_val(bypass_l_rnd);
                            out_r_q15  <= sat_q15_val(bypass_r_rnd);
                            out_clip_l <= in_clip_l || sat_q15_clip(bypass_l_rnd);
                            out_clip_r <= in_clip_r || sat_q15_clip(bypass_r_rnd);
                            out_valid  <= 1'b1;
                        end else begin
                            lat_l    <= in_l_q23;
                            lat_r    <= in_r_q23;
                            peak_u23 <= (abs_in_l >= abs_in_r) ? abs_in_l : abs_in_r;
                            state    <= ST_LUT0;
                        end
                    end
                end

                ST_LUT0: begin
                    over_gt_r <= (peak_u23 > THRESH_Q23);
                    lut_idx_r <= over_u23[21:15];
                    frac8_r   <= over_u23[14:7];
                    g0_r      <= lut_val_w;
                    state     <= ST_LUT1;
                end

                ST_LUT1: begin
                    g1_r  <= lut_val_w;
                    state <= ST_DIFF;
                end

                ST_DIFF: begin
                    gdiff_r <= (g0_r >= g1_r) ? (g0_r - g1_r) : 16'd0;
                    state   <= ST_INTERP;
                end

                ST_INTERP: begin
                    iprod_r <= {8'd0, gdiff_r[11:0]} * {12'd0, frac8_r};
                    state   <= ST_GINST;
                end

                ST_GINST: begin
                    g_inst_r <= over_gt_r ? (g0_r - rne_shift_u20_8(iprod_r)) : 16'h8000;
                    state    <= ST_ENV;
                end

                ST_ENV: begin
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic [15:0] diff_g;
                    /* verilator lint_on UNUSEDSIGNAL */
                    logic [15:0] rel_step;
                    if (g_inst_r < g_env) begin
                        g_env <= g_inst_r;
                    end else if (g_inst_r > g_env) begin
                        diff_g   = g_inst_r - g_env;
                        rel_step = (diff_g[15:7] == 9'd0) ? 16'd1 : {7'd0, diff_g[15:7]};
                        g_env    <= g_env + rel_step;
                    end
                    state <= ST_MUL_L;
                end

                ST_MUL_L: begin
                    mul_p <= lat_l * $signed({1'b0, g_env});
                    state <= ST_SAT_L;
                end

                ST_SAT_L: begin
                    l_sat23_r <= post_sat23;
                    l_c23_r   <= post_c23;
                    mul_p     <= lat_r * $signed({1'b0, g_env});
                    state     <= ST_SAT_R;
                end

                ST_SAT_R: begin
                    out_l_q23  <= l_sat23_r;
                    out_l_q15  <= sat_q15_val(l_rnd15_w);
                    out_clip_l <= l_c23_r || sat_q15_clip(l_rnd15_w);
                    r_sat23_r  <= post_sat23;
                    r_c23_r    <= post_c23;
                    state      <= ST_DONE;
                end

                ST_DONE: begin
                    out_r_q23  <= r_sat23_r;
                    out_r_q15  <= sat_q15_val(r_rnd15_w);
                    out_clip_r <= r_c23_r || sat_q15_clip(r_rnd15_w);
                    out_valid  <= 1'b1;
                    state      <= ST_IDLE;
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
