// 24-Bit Stereo Philips I2S Transmitter for External PCM5102A / PCM5102MK 2.0 DAC
// Operates in dedicated rPLL #2 clk_i2s domain (12.2946 MHz -> BCK = 3.07366 MHz, LRCK = 48.026 kHz).
// Features: exact 64-BCK frame, 1-BCK Philips delay, MSB-first 24-bit Q1.23 + 8-bit zero pad,
// falling-edge launch for clean rising-edge DAC capture, BCK/DATA pin swap, mute, and 1kHz/500Hz stereo test tone.
`timescale 1ns/1ps

module i2s_tx_24bit #(
    parameter int BCK_HALF_DIV = 2
) (
    input  logic        clk_i2s,
    /* verilator lint_off SYNCASYNCNET */
    input  logic        rst_i2s_n,
    /* verilator lint_on SYNCASYNCNET */

    // Controls from clk_sys (2-FF CDC synchronized internally)
    input  logic        cfg_i2s_enable,
    input  logic        cfg_i2s_mute,
    input  logic        cfg_i2s_swap_bck_data,
    input  logic        cfg_i2s_test_tone,
    input  logic        cfg_clear_err_tog,

    // Async FIFO read port (FWFT, in clk_i2s domain)
    input  logic        fifo_empty,
    input  logic [47:0] fifo_rd_data,
    output logic        fifo_rd_en,

    // Pacing handshake & diagnostics
    output logic        frame_consumed_tog,
    output logic [15:0] underrun_cnt,

    // Physical I2S pins
    output logic        i2s_bck,
    output logic        i2s_lrck,
    output logic        i2s_data
);

    // Quarter-wave 96-step sine table scaled to -6 dBFS (peak = 4,193,575 in Q1.23)
    function automatic logic signed [23:0] sin96_q23(input logic [6:0] phase);
        logic        neg;
        logic [4:0]  idx;
        logic [22:0] mag;
        begin
            if (phase < 7'd24) begin
                neg = 1'b0;
                idx = phase[4:0];
            end else if (phase < 7'd48) begin
                neg = 1'b0;
                idx = 5'(7'd48 - phase);
            end else if (phase < 7'd72) begin
                neg = 1'b1;
                idx = 5'(phase - 7'd48);
            end else begin
                neg = 1'b1;
                idx = 5'(7'd96 - phase);
            end
            case (idx)
                5'd0:  mag = 23'd0;
                5'd1:  mag = 23'd274317;
                5'd2:  mag = 23'd547461;
                5'd3:  mag = 23'd818262;
                5'd4:  mag = 23'd1085560;
                5'd5:  mag = 23'd1348204;
                5'd6:  mag = 23'd1605067;
                5'd7:  mag = 23'd1855052;
                5'd8:  mag = 23'd2097086;
                5'd9:  mag = 23'd2330135;
                5'd10: mag = 23'd2553200;
                5'd11: mag = 23'd2765327;
                5'd12: mag = 23'd2965604;
                5'd13: mag = 23'd3153175;
                5'd14: mag = 23'd3327240;
                5'd15: mag = 23'd3487054;
                5'd16: mag = 23'd3631937;
                5'd17: mag = 23'd3761270;
                5'd18: mag = 23'd3874498;
                5'd19: mag = 23'd3971138;
                5'd20: mag = 23'd4050773;
                5'd21: mag = 23'd4113061;
                5'd22: mag = 23'd4157736;
                5'd23: mag = 23'd4184607;
                default: mag = 23'd4193575; // 24 (pi/2) slightly below 2^22
            endcase
            sin96_q23 = neg ? -$signed({1'b0, mag}) : $signed({1'b0, mag});
        end
    endfunction

    // 2-FF CDC synchronizers for host audio config & clear toggle
    (* syn_preserve = 1 *) logic en_s1, en_s2;
    (* syn_preserve = 1 *) logic mute_s1, mute_s2;
    (* syn_preserve = 1 *) logic swap_s1, swap_s2;
    (* syn_preserve = 1 *) logic tone_s1, tone_s2;
    (* syn_preserve = 1 *) logic clr_s1, clr_s2, clr_s3;

    always_ff @(posedge clk_i2s or negedge rst_i2s_n) begin
        if (!rst_i2s_n) begin
            en_s1   <= 1'b1; en_s2   <= 1'b1;
            mute_s1 <= 1'b0; mute_s2 <= 1'b0;
            swap_s1 <= 1'b0; swap_s2 <= 1'b0;
            tone_s1 <= 1'b0; tone_s2 <= 1'b0;
            clr_s1  <= 1'b0; clr_s2  <= 1'b0; clr_s3 <= 1'b0;
        end else begin
            en_s1   <= cfg_i2s_enable;        en_s2   <= en_s1;
            mute_s1 <= cfg_i2s_mute;          mute_s2 <= mute_s1;
            swap_s1 <= cfg_i2s_swap_bck_data; swap_s2 <= swap_s1;
            tone_s1 <= cfg_i2s_test_tone;     tone_s2 <= tone_s1;
            clr_s1  <= cfg_clear_err_tog;     clr_s2  <= clr_s1; clr_s3 <= clr_s2;
        end
    end

    wire clear_pulse = (clr_s2 != clr_s3);

    localparam int DIV_W = (BCK_HALF_DIV <= 2) ? 2 : $clog2(BCK_HALF_DIV);
    logic [DIV_W-1:0] bck_div_cnt;
    logic             bck_r, lrck_r, data_r;
    logic [5:0]       slot;
    logic [23:0]      shift_l, shift_r;
    logic [6:0]       tone_phase_96;
    logic             fifo_primed;

    // Next-frame sample selection
    logic signed [23:0] next_l_q23, next_r_q23;
    logic [5:0]         phase_l_48;
    always_comb begin
        phase_l_48 = (tone_phase_96 >= 7'd48) ? 6'(tone_phase_96 - 7'd48) : tone_phase_96[5:0];
        if (mute_s2) begin
            next_l_q23 = 24'sd0;
            next_r_q23 = 24'sd0;
        end else if (tone_s2) begin
            next_l_q23 = sin96_q23({phase_l_48, 1'b0}); // ~1000.5 Hz
            next_r_q23 = sin96_q23(tone_phase_96);           // ~500.3 Hz
        end else if (!fifo_empty) begin
            next_l_q23 = $signed(fifo_rd_data[23:0]);
            next_r_q23 = $signed(fifo_rd_data[47:24]);
        end else begin
            next_l_q23 = 24'sd0;
            next_r_q23 = 24'sd0;
        end
    end

    always_ff @(posedge clk_i2s or negedge rst_i2s_n) begin
        if (!rst_i2s_n) begin
            bck_div_cnt        <= '0;
            bck_r              <= 1'b0;
            lrck_r             <= 1'b1;
            data_r             <= 1'b0;
            slot               <= 6'd63;
            shift_l            <= 24'd0;
            shift_r            <= 24'd0;
            tone_phase_96      <= 7'd0;
            fifo_rd_en         <= 1'b0;
            frame_consumed_tog <= 1'b0;
            fifo_primed        <= 1'b0;
            underrun_cnt       <= 16'd0;
        end else begin
            fifo_rd_en <= 1'b0;

            if (clear_pulse) begin
                underrun_cnt <= 16'd0;
                fifo_primed  <= 1'b0;
            end

            if (!en_s2) begin
                bck_div_cnt <= '0;
                bck_r       <= 1'b0;
                lrck_r      <= 1'b1;
                data_r      <= 1'b0;
                slot        <= 6'd63;
                fifo_primed <= 1'b0;
            end else begin
                if (bck_div_cnt >= DIV_W'(BCK_HALF_DIV - 1)) begin
                    bck_div_cnt <= '0;
                    bck_r       <= ~bck_r;

                    // Launch LRCK & DATA strictly on BCK falling edge (bck_r == 1 -> 0)
                    if (bck_r == 1'b1) begin
                        if (slot == 6'd63) begin
                            slot               <= 6'd0;
                            lrck_r             <= 1'b0;
                            data_r             <= 1'b0; // 1-BCK Philips delay
                            shift_l            <= next_l_q23;
                            shift_r            <= next_r_q23;
                            frame_consumed_tog <= ~frame_consumed_tog;

                            if (tone_phase_96 == 7'd95) tone_phase_96 <= 7'd0;
                            else                        tone_phase_96 <= tone_phase_96 + 7'd1;

                            if (!fifo_empty) begin
                                fifo_rd_en <= 1'b1;
                                if (!mute_s2 && !tone_s2) begin
                                    fifo_primed <= 1'b1;
                                end
                            end else if (!mute_s2 && !tone_s2 && fifo_primed && (underrun_cnt != 16'hFFFF)) begin
                                underrun_cnt <= underrun_cnt + 16'd1;
                            end
                        end else begin
                            logic [5:0] nxt_slot;
                            nxt_slot = slot + 6'd1;
                            slot <= nxt_slot;

                            if (nxt_slot <= 6'd31) begin
                                lrck_r <= 1'b0;
                                if ((nxt_slot >= 6'd1) && (nxt_slot <= 6'd24)) begin
                                    data_r  <= shift_l[23];
                                    shift_l <= {shift_l[22:0], 1'b0};
                                end else begin
                                    data_r  <= 1'b0;
                                end
                            end else begin
                                lrck_r <= 1'b1;
                                if ((nxt_slot >= 6'd33) && (nxt_slot <= 6'd56)) begin
                                    data_r  <= shift_r[23];
                                    shift_r <= {shift_r[22:0], 1'b0};
                                end else begin
                                    data_r  <= 1'b0;
                                end
                            end
                        end
                    end
                end else begin
                    bck_div_cnt <= bck_div_cnt + {{(DIV_W-1){1'b0}}, 1'b1};
                end
            end
        end
    end

    always_comb begin
        if (!en_s2) begin
            i2s_bck  = 1'b0;
            i2s_lrck = 1'b0;
            i2s_data = 1'b0;
        end else begin
            i2s_lrck = lrck_r;
            i2s_bck  = swap_s2 ? data_r : bck_r;
            i2s_data = swap_s2 ? bck_r  : data_r;
        end
    end

endmodule
