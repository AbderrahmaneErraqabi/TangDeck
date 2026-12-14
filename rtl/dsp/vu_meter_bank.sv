// 4-Channel Real-Time Hardware VU Meter Bank (Deck A Mono, Deck B Mono, Master L, Master R)
// Computes Peak (with read-and-clear transient latches), leaky RMS (tau ~256 frames = 5.3 ms),
// sticky clip flags, and minimum limiter gain-reduction latch.
// Uses 1 shared 16x16 squarer and 1 shared 16-step restoring integer sqrt (~76 cycles / 48 kHz frame).
`timescale 1ns/1ps

module vu_meter_bank (
    input  logic               clk,
    input  logic               rst_n,

    input  logic               eq_out_valid,
    input  logic signed [15:0] deck_a_l_q15,
    input  logic signed [15:0] deck_a_r_q15,
    input  logic signed [15:0] deck_b_l_q15,
    input  logic signed [15:0] deck_b_r_q15,
    input  logic               eq_clip_a,
    input  logic               eq_clip_b,

    input  logic               sample_valid, // post-limiter valid strobe
    input  logic signed [15:0] master_l_q15,
    input  logic signed [15:0] master_r_q15,
    input  logic               master_clip_l,
    input  logic               master_clip_r,
    input  logic [15:0]        limiter_gr_q15,

    input  logic               read_clear_pulse,

    output logic [15:0]        peak_a_q15,
    output logic [15:0]        peak_b_q15,
    output logic [15:0]        peak_ml_q15,
    output logic [15:0]        peak_mr_q15,
    output logic [15:0]        rms_a_q15,
    output logic [15:0]        rms_b_q15,
    output logic [15:0]        rms_ml_q15,
    output logic [15:0]        rms_mr_q15,
    output logic [3:0]         clip_flags,      // {mr, ml, b, a}
    output logic [15:0]        limiter_gr_min_q15
);

    function automatic logic [15:0] abs_s16(input logic signed [15:0] x);
        logic [15:0] neg_x;
        begin
            neg_x   = -x;
            abs_s16 = x[15] ? neg_x : x[15:0];
        end
    endfunction

    // Latched Deck A/B inputs from eq_out_valid
    logic signed [15:0] da_l_r, da_r_r, db_l_r, db_r_r;
    logic               eq_ca_r, eq_cb_r;

    // 4-channel latches & leaky mean-square accumulators
    logic [15:0] ch_abs     [0:3];
    logic [15:0] peak_latch [0:3];
    logic [15:0] rms_out    [0:3];
    logic [38:0] ms_acc     [0:3];

    assign peak_a_q15  = peak_latch[0];
    assign peak_b_q15  = peak_latch[1];
    assign peak_ml_q15 = peak_latch[2];
    assign peak_mr_q15 = peak_latch[3];
    assign rms_a_q15   = rms_out[0];
    assign rms_b_q15   = rms_out[1];
    assign rms_ml_q15  = rms_out[2];
    assign rms_mr_q15  = rms_out[3];

    // Sequential RMS engine
    typedef enum logic [1:0] {
        RMS_IDLE = 2'd0,
        RMS_MUL  = 2'd1,
        RMS_SQ   = 2'd2,
        RMS_SQRT = 2'd3
    } rms_state_t;

    rms_state_t  rms_state;
    logic [1:0]  ch_idx;
    logic [4:0]  sqrt_step;
    logic [31:0] sqrt_rad;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [17:0] sqrt_rem;
    logic [31:0] sq_prod;
    logic signed [16:0] sum_a, sum_b;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [15:0] sqrt_root;
    logic signed [15:0] da_mono, db_mono;
    always_comb begin
        sum_a   = $signed({da_l_r[15], da_l_r}) + $signed({da_r_r[15], da_r_r});
        sum_b   = $signed({db_l_r[15], db_l_r}) + $signed({db_r_r[15], db_r_r});
        da_mono = sum_a[16:1];
        db_mono = sum_b[16:1];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            da_l_r  <= 16'sd0; da_r_r  <= 16'sd0;
            db_l_r  <= 16'sd0; db_r_r  <= 16'sd0;
            eq_ca_r <= 1'b0;   eq_cb_r <= 1'b0;
            for (int i = 0; i < 4; i++) begin
                ch_abs[i]     <= 16'd0;
                peak_latch[i] <= 16'd0;
                rms_out[i]    <= 16'd0;
                ms_acc[i]     <= 39'd0;
            end
            clip_flags         <= 4'd0;
            limiter_gr_min_q15 <= 16'h8000;
            rms_state          <= RMS_IDLE;
            ch_idx             <= 2'd0;
            sqrt_step          <= 5'd0;
            sqrt_rad           <= 32'd0;
            sqrt_rem           <= 18'd0;
            sqrt_root          <= 16'd0;
            sq_prod            <= 32'd0;
        end else begin
            if (eq_out_valid) begin
                da_l_r  <= deck_a_l_q15;
                da_r_r  <= deck_a_r_q15;
                db_l_r  <= deck_b_l_q15;
                db_r_r  <= deck_b_r_q15;
                eq_ca_r <= eq_clip_a;
                eq_cb_r <= eq_clip_b;
            end

            if (read_clear_pulse && !sample_valid) begin
                for (int i = 0; i < 4; i++) peak_latch[i] <= 16'd0;
                clip_flags         <= 4'd0;
                limiter_gr_min_q15 <= 16'h8000;
            end

            if (sample_valid) begin
                logic [15:0] a0, a1, a2, a3;
                logic [3:0]  cnew;
                a0   = abs_s16(da_mono);
                a1   = abs_s16(db_mono);
                a2   = abs_s16(master_l_q15);
                a3   = abs_s16(master_r_q15);
                cnew = {master_clip_r, master_clip_l, eq_cb_r, eq_ca_r};

                ch_abs[0] <= a0;
                ch_abs[1] <= a1;
                ch_abs[2] <= a2;
                ch_abs[3] <= a3;

                if (read_clear_pulse) begin
                    peak_latch[0]      <= a0;
                    peak_latch[1]      <= a1;
                    peak_latch[2]      <= a2;
                    peak_latch[3]      <= a3;
                    clip_flags         <= cnew;
                    limiter_gr_min_q15 <= limiter_gr_q15;
                end else begin
                    if (a0 > peak_latch[0]) peak_latch[0] <= a0;
                    if (a1 > peak_latch[1]) peak_latch[1] <= a1;
                    if (a2 > peak_latch[2]) peak_latch[2] <= a2;
                    if (a3 > peak_latch[3]) peak_latch[3] <= a3;
                    clip_flags <= clip_flags | cnew;
                    if (limiter_gr_q15 < limiter_gr_min_q15) begin
                        limiter_gr_min_q15 <= limiter_gr_q15;
                    end
                end

                ch_idx    <= 2'd0;
                rms_state <= RMS_MUL;
            end else begin
                case (rms_state)
                    RMS_MUL: begin
                        sq_prod   <= {16'd0, ch_abs[ch_idx]} * {16'd0, ch_abs[ch_idx]};
                        rms_state <= RMS_SQ;
                    end

                    RMS_SQ: begin
                        logic [38:0] new_acc;
                        new_acc = ms_acc[ch_idx] - {8'd0, ms_acc[ch_idx][38:8]} + {8'd0, sq_prod[30:0]};
                        ms_acc[ch_idx] <= new_acc;
                        sqrt_rad       <= {1'b0, new_acc[38:8]};
                        sqrt_rem       <= 18'd0;
                        sqrt_root      <= 16'd0;
                        sqrt_step      <= 5'd0;
                        rms_state      <= RMS_SQRT;
                    end

                    RMS_SQRT: begin
                        logic [17:0] rem_shift, trial;
                        logic [15:0] next_root;
                        rem_shift = {sqrt_rem[15:0], sqrt_rad[31:30]};
                        trial     = {sqrt_root, 2'b01};
                        if (rem_shift >= trial) begin
                            sqrt_rem  <= rem_shift - trial;
                            next_root = {sqrt_root[14:0], 1'b1};
                        end else begin
                            sqrt_rem  <= rem_shift;
                            next_root = {sqrt_root[14:0], 1'b0};
                        end
                        sqrt_root <= next_root;
                        sqrt_rad  <= {sqrt_rad[29:0], 2'b00};

                        if (sqrt_step == 5'd15) begin
                            rms_out[ch_idx] <= next_root;
                            if (ch_idx == 2'd3) begin
                                rms_state <= RMS_IDLE;
                            end else begin
                                ch_idx    <= ch_idx + 2'd1;
                                rms_state <= RMS_MUL;
                            end
                        end else begin
                            sqrt_step <= sqrt_step + 5'd1;
                        end
                    end

                    default: rms_state <= RMS_IDLE;
                endcase
            end
        end
    end

endmodule
