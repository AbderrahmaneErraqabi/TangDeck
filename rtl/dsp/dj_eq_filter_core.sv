// Per-Deck 3-Band LR2 Isolator EQ (250 Hz / 2500 Hz) + Bass Kill + Resonant LPF/HPF Filter
// Time-multiplexed over 1 shared pipelined 25x32 signed multiplier (2 DSP slices), ~272 cycles/frame
// (< 3.8 us @ 72 MHz vs. 20.8 us 48 kHz sample period), bit-exact to C++20 Phase3bPipeline.
`timescale 1ns/1ps

module dj_eq_filter_core #(
    parameter int SMOOTHER_SHIFT_K = 6
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               in_valid,
    output logic               in_ready,
    input  logic               snap_smoothers,
    input  logic               ctrl_snap_now,
    input  logic               clear_states,
    input  logic signed [15:0] deck_a_l_in_q15,
    input  logic signed [15:0] deck_a_r_in_q15,
    input  logic signed [15:0] deck_b_l_in_q15,
    input  logic signed [15:0] deck_b_r_in_q15,
    // Deck A controls
    input  logic [15:0]        a_eq_low_uq15,
    input  logic [15:0]        a_eq_mid_uq15,
    input  logic [15:0]        a_eq_high_uq15,
    input  logic [5:0]         a_filter_pos,
    input  logic [1:0]         a_filter_res,
    input  logic               a_bass_kill,
    input  logic               a_eq_bypass,
    // Deck B controls
    input  logic [15:0]        b_eq_low_uq15,
    input  logic [15:0]        b_eq_mid_uq15,
    input  logic [15:0]        b_eq_high_uq15,
    input  logic [5:0]         b_filter_pos,
    input  logic [1:0]         b_filter_res,
    input  logic               b_bass_kill,
    input  logic               b_eq_bypass,
    // Outputs -> mixer_core
    output logic               out_valid,
    input  logic               out_ready,
    output logic signed [15:0] deck_a_l_out_q15,
    output logic signed [15:0] deck_a_r_out_q15,
    output logic signed [15:0] deck_b_l_out_q15,
    output logic signed [15:0] deck_b_r_out_q15,
    output logic               clip_l,
    output logic               clip_r
);
    import fixed_point_pkg::*;
    `include "eq_filter_luts.svh"

    typedef enum logic [2:0] {
        ST_CLEAR = 3'd0,
        ST_IDLE  = 3'd1,
        ST_BQ    = 3'd2,
        ST_EQ    = 3'd3,
        ST_OUT   = 3'd4
    } state_t;

    state_t state;

    logic accept_in;
    assign in_ready  = (state == ST_IDLE) && (!out_valid || out_ready) && !clear_states;
    assign accept_in = in_valid && in_ready;

    // 8 exact-converging parameter smoothers (4 per deck)
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] a_low_nxt, a_mid_nxt, a_high_nxt, a_fpos_nxt;
    logic [15:0] b_low_nxt, b_mid_nxt, b_high_nxt, b_fpos_nxt;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        sm_tick, sm_snap;

    assign sm_snap = (accept_in && snap_smoothers) || ctrl_snap_now;
    assign sm_tick = accept_in && !snap_smoothers && !ctrl_snap_now;

    /* verilator lint_off PINCONNECTEMPTY */
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_a_low (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(a_eq_low_uq15), .cur_val(), .next_val(a_low_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_a_mid (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(a_eq_mid_uq15), .cur_val(), .next_val(a_mid_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_a_high (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(a_eq_high_uq15), .cur_val(), .next_val(a_high_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_a_filt (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val({a_filter_pos, 10'd0}), .cur_val(), .next_val(a_fpos_nxt)
    );

    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_b_low (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(b_eq_low_uq15), .cur_val(), .next_val(b_low_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_b_mid (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(b_eq_mid_uq15), .cur_val(), .next_val(b_mid_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_b_high (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val(b_eq_high_uq15), .cur_val(), .next_val(b_high_nxt)
    );
    param_smoother #(.SHIFT_K(SMOOTHER_SHIFT_K), .INIT_VAL(16'h8000)) u_sm_b_filt (
        .clk(clk), .rst_n(rst_n), .tick_en(sm_tick), .snap_en(sm_snap),
        .target_val({b_filter_pos, 10'd0}), .cur_val(), .next_val(b_fpos_nxt)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Latched per-frame inputs & smoothed parameters
    logic signed [23:0] frame_in_q23 [0:3];
    logic [15:0]        lat_a_low, lat_a_mid, lat_a_high;
    logic [7:0]         lat_a_fidx;
    logic               lat_a_eq_bypass;
    logic [15:0]        lat_b_low, lat_b_mid, lat_b_high;
    logic [7:0]         lat_b_fidx;
    logic               lat_b_eq_bypass;

    // 32-entry synchronous state memories (4 channels x 8 slots; slots 0..5 used per ch)
    logic signed [23:0] mem_x1  [0:31];
    logic signed [23:0] mem_x2  [0:31];
    logic signed [23:0] mem_y1  [0:31];
    logic signed [23:0] mem_y2  [0:31];
    logic signed [30:0] mem_err [0:31];

    logic [4:0]         ram_addr;
    logic               ram_wr_en;
    logic signed [23:0] wr_x1, wr_x2, wr_y1, wr_y2;
    logic signed [30:0] wr_err;
    logic signed [23:0] rd_x1, rd_x2, rd_y1, rd_y2;
    logic signed [30:0] rd_err;

    always_ff @(posedge clk) begin
        if (ram_wr_en) begin
            mem_x1[ram_addr]  <= wr_x1;
            mem_x2[ram_addr]  <= wr_x2;
            mem_y1[ram_addr]  <= wr_y1;
            mem_y2[ram_addr]  <= wr_y2;
            mem_err[ram_addr] <= wr_err;
        end
        rd_x1  <= mem_x1[ram_addr];
        rd_x2  <= mem_x2[ram_addr];
        rd_y1  <= mem_y1[ram_addr];
        rd_y2  <= mem_y2[ram_addr];
        rd_err <= mem_err[ram_addr];
    end

    // Synchronous filter LUT ROM read
    logic [7:0]         rom_addr;
    logic signed [31:0] rom_b0, rom_b1, rom_b2, rom_na1, rom_na2;
    always_ff @(posedge clk) begin
        rom_b0  <= FILT_B0_LUT[rom_addr];
        rom_b1  <= FILT_B1_LUT[rom_addr];
        rom_b2  <= FILT_B2_LUT[rom_addr];
        rom_na1 <= FILT_NA1_LUT[rom_addr];
        rom_na2 <= FILT_NA2_LUT[rom_addr];
    end

    // Execution counters & working registers
    logic [4:0]         clr_cnt;
    logic [1:0]         ch_idx;
    logic [2:0]         bq_idx;
    logic [3:0]         step_cnt;
    logic               ch_clip;
    logic               res_clip_l, res_clip_r;
    logic signed [15:0] res_q15 [0:3];

    logic signed [23:0] cur_x0, cur_x1, cur_x2, cur_y1, cur_y2;
    logic signed [23:0] b0_out_q23, b1_out_q23;
    logic signed [23:0] band_low_q23, band_mid_q23, band_high_q23, eq_out_q23;
    logic signed [31:0] c_b0, c_b1, c_b2, c_na1, c_na2;

    // Shared 25x32 signed multiplier (registered inputs + registered product) + 60-bit accumulator
    logic signed [24:0] mul_a, mul_a_reg;
    logic signed [31:0] mul_b, mul_b_reg;
    logic signed [56:0] mul_p;
    logic signed [59:0] acc;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mul_a_reg <= 25'sd0;
            mul_b_reg <= 32'sd0;
            mul_p     <= 57'sd0;
        end else begin
            mul_a_reg <= mul_a;
            mul_b_reg <= mul_b;
            mul_p     <= mul_a_reg * mul_b_reg;
        end
    end

    // Active deck controls for current channel
    logic [15:0] ch_eff_low, ch_mid, ch_high;
    logic        ch_eq_bypass;
    assign ch_eff_low   = ch_idx[1] ? lat_b_low : lat_a_low;
    assign ch_mid       = ch_idx[1] ? lat_b_mid : lat_a_mid;
    assign ch_high      = ch_idx[1] ? lat_b_high : lat_a_high;
    assign ch_eq_bypass = ch_idx[1] ? lat_b_eq_bypass : lat_a_eq_bypass;
    assign rom_addr     = ch_idx[1] ? lat_b_fidx : lat_a_fidx;

    // Biquad output rounding & saturation (60-bit acc >> 30 with RNE)
    logic               bq_guard, bq_sticky, bq_lsb, bq_rup;
    logic signed [29:0] bq_rnd30;
    logic               bq_clip;
    logic signed [23:0] bq_sat24;
    logic signed [30:0] bq_err_next;

    always_comb begin
        bq_guard  = acc[29];
        bq_sticky = (acc[28:0] != 29'd0);
        bq_lsb    = acc[30];
        bq_rup    = bq_guard & (bq_sticky | bq_lsb);
        bq_rnd30  = $signed(acc[59:30]) + (bq_rup ? 30'sd1 : 30'sd0);
        if (bq_rnd30 > 30'sd8388607) begin
            bq_sat24 = 24'sd8388607;
            bq_clip  = 1'b1;
        end else if (bq_rnd30 < -30'sd8388608) begin
            bq_sat24 = -24'sd8388608;
            bq_clip  = 1'b1;
        end else begin
            bq_sat24 = bq_rnd30[23:0];
            bq_clip  = 1'b0;
        end
        bq_err_next = bq_clip ? 31'sd0 : $signed({acc[30] ^ bq_sat24[0], acc[29:0]});
    end

    // EQ recombine rounding & saturation (48-bit acc >> 15 with RNE)
    logic signed [32:0] eq_rnd33;
    logic signed [23:0] eq_sat24;
    logic               eq_clip;
    assign eq_rnd33 = rne_shift_s48_15(acc[47:0]);
    assign eq_sat24 = sat_q23_val(eq_rnd33);
    assign eq_clip  = sat_q23_clip(eq_rnd33);

    // Final Q1.23 -> Q1.15 output conversion for current channel
    logic signed [23:0] out_rnd24;
    logic signed [15:0] out_sat16;
    logic               out_clip16;
    assign out_rnd24  = rne_shift_s32_8({{8{cur_y1[23]}}, cur_y1});
    assign out_sat16  = sat_q15_val(out_rnd24);
    assign out_clip16 = sat_q15_clip(out_rnd24);

    // RAM address & write mux
    always_comb begin
        ram_addr  = {ch_idx, bq_idx};
        ram_wr_en = 1'b0;
        wr_x1     = 24'sd0;
        wr_x2     = 24'sd0;
        wr_y1     = 24'sd0;
        wr_y2     = 24'sd0;
        wr_err    = 31'sd0;

        if (state == ST_CLEAR) begin
            ram_addr  = clr_cnt;
            ram_wr_en = 1'b1;
        end else if ((state == ST_BQ) && (step_cnt == 4'd8)) begin
            ram_wr_en = 1'b1;
            wr_x1     = cur_x0;
            wr_x2     = cur_x1;
            wr_y1     = bq_sat24;
            wr_y2     = cur_y1;
            wr_err    = bq_err_next;
        end
    end

    // Multiplier operand mux
    always_comb begin
        mul_a = 25'sd0;
        mul_b = 32'sd0;
        if (state == ST_BQ) begin
            case (step_cnt)
                4'd1: begin mul_a = {cur_x0[23], cur_x0}; mul_b = c_b0;  end
                4'd2: begin mul_a = {cur_x1[23], cur_x1}; mul_b = c_b1;  end
                4'd3: begin mul_a = {cur_x2[23], cur_x2}; mul_b = c_b2;  end
                4'd4: begin mul_a = {cur_y1[23], cur_y1}; mul_b = c_na1; end
                4'd5: begin mul_a = {cur_y2[23], cur_y2}; mul_b = c_na2; end
                default: begin mul_a = 25'sd0; mul_b = 32'sd0; end
            endcase
        end else if (state == ST_EQ) begin
            case (step_cnt)
                4'd0: begin mul_a = {band_low_q23[23], band_low_q23};   mul_b = $signed({16'd0, ch_eff_low}); end
                4'd1: begin mul_a = {band_mid_q23[23], band_mid_q23};   mul_b = $signed({16'd0, ch_mid});     end
                4'd2: begin mul_a = {band_high_q23[23], band_high_q23}; mul_b = $signed({16'd0, ch_high});    end
                default: begin mul_a = 25'sd0; mul_b = 32'sd0; end
            endcase
        end
    end

    // Current x0 selection per biquad section
    logic signed [23:0] bq_x0_sel;
    always_comb begin
        case (bq_idx)
            3'd0:    bq_x0_sel = frame_in_q23[ch_idx];
            3'd1:    bq_x0_sel = frame_in_q23[ch_idx];
            3'd2:    bq_x0_sel = b0_out_q23;
            3'd3:    bq_x0_sel = b1_out_q23;
            3'd4:    bq_x0_sel = b1_out_q23;
            default: bq_x0_sel = eq_out_q23;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= ST_CLEAR;
            clr_cnt          <= 5'd0;
            ch_idx           <= 2'd0;
            bq_idx           <= 3'd0;
            step_cnt         <= 4'd0;
            ch_clip          <= 1'b0;
            res_clip_l       <= 1'b0;
            res_clip_r       <= 1'b0;
            out_valid        <= 1'b0;
            deck_a_l_out_q15 <= 16'sd0;
            deck_a_r_out_q15 <= 16'sd0;
            deck_b_l_out_q15 <= 16'sd0;
            deck_b_r_out_q15 <= 16'sd0;
            clip_l           <= 1'b0;
            clip_r           <= 1'b0;
            lat_a_low        <= 16'h8000;
            lat_a_mid        <= 16'h8000;
            lat_a_high       <= 16'h8000;
            lat_a_fidx       <= 8'd32;
            lat_a_eq_bypass  <= 1'b0;
            lat_b_low        <= 16'h8000;
            lat_b_mid        <= 16'h8000;
            lat_b_high       <= 16'h8000;
            lat_b_fidx       <= 8'd32;
            lat_b_eq_bypass  <= 1'b0;
            cur_x0           <= 24'sd0;
            cur_x1           <= 24'sd0;
            cur_x2           <= 24'sd0;
            cur_y1           <= 24'sd0;
            cur_y2           <= 24'sd0;
            b0_out_q23       <= 24'sd0;
            b1_out_q23       <= 24'sd0;
            band_low_q23     <= 24'sd0;
            band_mid_q23     <= 24'sd0;
            band_high_q23    <= 24'sd0;
            eq_out_q23       <= 24'sd0;
            c_b0             <= 32'sd0;
            c_b1             <= 32'sd0;
            c_b2             <= 32'sd0;
            c_na1            <= 32'sd0;
            c_na2            <= 32'sd0;
            acc              <= 60'sd0;
            frame_in_q23[0]  <= 24'sd0;
            frame_in_q23[1]  <= 24'sd0;
            frame_in_q23[2]  <= 24'sd0;
            frame_in_q23[3]  <= 24'sd0;
            res_q15[0]       <= 16'sd0;
            res_q15[1]       <= 16'sd0;
            res_q15[2]       <= 16'sd0;
            res_q15[3]       <= 16'sd0;
        end else begin
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
            end

            case (state)
                ST_CLEAR: begin
                    if (clr_cnt == 5'd31) begin
                        state <= ST_IDLE;
                    end else begin
                        clr_cnt <= clr_cnt + 5'd1;
                    end
                end

                ST_IDLE: begin
                    if (clear_states) begin
                        clr_cnt <= 5'd0;
                        state   <= ST_CLEAR;
                    end else if (accept_in) begin
                        frame_in_q23[0] <= {deck_a_l_in_q15, 8'h00};
                        frame_in_q23[1] <= {deck_a_r_in_q15, 8'h00};
                        frame_in_q23[2] <= {deck_b_l_in_q15, 8'h00};
                        frame_in_q23[3] <= {deck_b_r_in_q15, 8'h00};

                        lat_a_low       <= a_bass_kill ? 16'd0 : a_low_nxt;
                        lat_a_mid       <= a_mid_nxt;
                        lat_a_high      <= a_high_nxt;
                        lat_a_fidx      <= {a_filter_res, a_fpos_nxt[15:10]};
                        lat_a_eq_bypass <= a_eq_bypass;

                        lat_b_low       <= b_bass_kill ? 16'd0 : b_low_nxt;
                        lat_b_mid       <= b_mid_nxt;
                        lat_b_high      <= b_high_nxt;
                        lat_b_fidx      <= {b_filter_res, b_fpos_nxt[15:10]};
                        lat_b_eq_bypass <= b_eq_bypass;

                        ch_idx          <= 2'd0;
                        bq_idx          <= 3'd0;
                        step_cnt        <= 4'd0;
                        ch_clip         <= 1'b0;
                        res_clip_l      <= 1'b0;
                        res_clip_r      <= 1'b0;
                        state           <= ST_BQ;
                    end
                end

                ST_BQ: begin
                    case (step_cnt)
                        4'd0: begin
                            // Cycle 0: RAM address active; capture x0 and biquad coefficients
                            cur_x0 <= bq_x0_sel;
                            if (bq_idx < 3'd5) begin
                                c_b0  <= xover_coeff_q30(bq_idx, 3'd0);
                                c_b1  <= xover_coeff_q30(bq_idx, 3'd1);
                                c_b2  <= xover_coeff_q30(bq_idx, 3'd2);
                                c_na1 <= xover_coeff_q30(bq_idx, 3'd3);
                                c_na2 <= xover_coeff_q30(bq_idx, 3'd4);
                            end else begin
                                c_b0  <= rom_b0;
                                c_b1  <= rom_b1;
                                c_b2  <= rom_b2;
                                c_na1 <= rom_na1;
                                c_na2 <= rom_na2;
                            end
                            step_cnt <= 4'd1;
                        end

                        4'd1: begin
                            // Cycle 1: RAM data valid -> latch delay line & err; launch tap 0 (x0 * b0)
                            cur_x1   <= rd_x1;
                            cur_x2   <= rd_x2;
                            cur_y1   <= rd_y1;
                            cur_y2   <= rd_y2;
                            acc      <= {{29{rd_err[30]}}, rd_err};
                            step_cnt <= 4'd2;
                        end

                        4'd2: begin
                            // Cycle 2: mul_a_reg/mul_b_reg latch tap 0 -> wait 1 cycle for mul_p
                            step_cnt <= 4'd3;
                        end

                        4'd3, 4'd4, 4'd5, 4'd6, 4'd7: begin
                            acc      <= acc + {{3{mul_p[56]}}, mul_p};
                            step_cnt <= step_cnt + 4'd1;
                        end

                        4'd8: begin
                            // Commit biquad output + write updated RAM state
                            if (bq_clip) begin
                                ch_clip <= 1'b1;
                            end
                            case (bq_idx)
                                3'd0: begin
                                    b0_out_q23 <= bq_sat24;
                                    bq_idx     <= 3'd1;
                                    step_cnt   <= 4'd0;
                                end
                                3'd1: begin
                                    b1_out_q23 <= bq_sat24;
                                    bq_idx     <= 3'd2;
                                    step_cnt   <= 4'd0;
                                end
                                3'd2: begin
                                    band_low_q23 <= bq_sat24;
                                    bq_idx       <= 3'd3;
                                    step_cnt     <= 4'd0;
                                end
                                3'd3: begin
                                    band_mid_q23 <= bq_sat24;
                                    bq_idx       <= 3'd4;
                                    step_cnt     <= 4'd0;
                                end
                                3'd4: begin
                                    band_high_q23 <= bq_sat24;
                                    if (ch_eq_bypass) begin
                                        eq_out_q23 <= frame_in_q23[ch_idx];
                                        bq_idx     <= 3'd5;
                                        step_cnt   <= 4'd0;
                                    end else begin
                                        acc      <= 60'sd0;
                                        step_cnt <= 4'd0;
                                        state    <= ST_EQ;
                                    end
                                end
                                default: begin
                                    // Biquad 5 (filter) done -> cur_y1 holds output for Q15 conversion
                                    cur_y1   <= bq_sat24;
                                    step_cnt <= 4'd0;
                                    state    <= ST_OUT;
                                end
                            endcase
                        end

                        default: step_cnt <= 4'd0;
                    endcase
                end

                ST_EQ: begin
                    case (step_cnt)
                        4'd0: step_cnt <= 4'd1;
                        4'd1: step_cnt <= 4'd2;
                        4'd2, 4'd3, 4'd4: begin
                            acc      <= acc + {{3{mul_p[56]}}, mul_p};
                            step_cnt <= step_cnt + 4'd1;
                        end
                        4'd5: begin
                            eq_out_q23 <= eq_sat24;
                            if (eq_clip) begin
                                ch_clip <= 1'b1;
                            end
                            bq_idx   <= 3'd5;
                            step_cnt <= 4'd0;
                            state    <= ST_BQ;
                        end
                        default: step_cnt <= 4'd0;
                    endcase
                end

                ST_OUT: begin
                    res_q15[ch_idx] <= out_sat16;
                    if (ch_idx[0] == 1'b0) begin
                        if (ch_clip || out_clip16) res_clip_l <= 1'b1;
                    end else begin
                        if (ch_clip || out_clip16) res_clip_r <= 1'b1;
                    end

                    if (ch_idx == 2'd3) begin
                        deck_a_l_out_q15 <= res_q15[0];
                        deck_a_r_out_q15 <= res_q15[1];
                        deck_b_l_out_q15 <= res_q15[2];
                        deck_b_r_out_q15 <= out_sat16;
                        clip_l           <= res_clip_l;
                        clip_r           <= res_clip_r || ch_clip || out_clip16;
                        out_valid        <= 1'b1;
                        state            <= ST_IDLE;
                    end else begin
                        ch_idx   <= ch_idx + 2'd1;
                        bq_idx   <= 3'd0;
                        step_cnt <= 4'd0;
                        ch_clip  <= 1'b0;
                        state    <= ST_BQ;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end
endmodule
