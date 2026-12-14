// Dual-deck autonomous 48 kHz SDRAM varispeed engine with 4-point Cubic Hermite (Catmull-Rom)
// Bit-exact against C++20 tangdeck_ref::DeckEngine (0-LSB difference)
`timescale 1ns/1ps

module deck_engine_dual (
    input  logic        clk,
    input  logic        rst_n,

    // 48.000 kHz audio frame trigger (asserted after frame commands are drained)
    input  logic        frame_start,
    input  logic        snap_speeds_now,

    // Control command port (1 command/cycle before frame_start)
    input  logic        cmd_valid,
    input  logic        cmd_deck_id,  // 0 = Deck A, 1 = Deck B
    input  logic [7:0]  cmd_op,       // 01=PLAY,02=PAUSE,03=SEEK,04=SET_CUE,05=JUMP_CUE,06=SET_LOOP,07=SET_SPEED,08=CFG_SLOT
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]  cmd_arg0,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] cmd_w2,
    input  logic [31:0] cmd_w3,

    // SDRAM Arbiter Port 1 (Deck A)
    output logic        p1_enable,
    output logic        p1_clear,
    output logic [21:0] p1_clear_off,
    output logic [20:0] p1_base_addr,
    output logic [21:0] p1_ring_words,
    output logic        p1_loop_en,
    output logic [21:0] p1_loop_start,
    output logic [21:0] p1_loop_end,
    output logic        p1_audio_rd_en,
    input  logic [31:0] p1_audio_rd_data,
    input  logic        p1_audio_empty,

    // SDRAM Arbiter Port 2 (Deck B)
    output logic        p2_enable,
    output logic        p2_clear,
    output logic [21:0] p2_clear_off,
    output logic [20:0] p2_base_addr,
    output logic [21:0] p2_ring_words,
    output logic        p2_loop_en,
    output logic [21:0] p2_loop_start,
    output logic [21:0] p2_loop_end,
    output logic        p2_audio_rd_en,
    input  logic [31:0] p2_audio_rd_data,
    input  logic        p2_audio_empty,

    // Output to dj_eq_filter_core
    output logic        out_valid,
    input  logic        out_ready,
    output logic signed [15:0] deck_a_l_q15,
    output logic signed [15:0] deck_a_r_q15,
    output logic signed [15:0] deck_b_l_q15,
    output logic signed [15:0] deck_b_r_q15,

    // Live state telemetry (for event snapshots & status)
    output logic        busy,
    output logic        a_playing,
    output logic        a_loop_en,
    output logic [21:0] a_pos,
    output logic [23:0] a_frac_q24,
    output logic [31:0] a_speed_target,
    output logic [31:0] a_speed_cur,
    output logic [21:0] a_cue_pos,
    output logic [21:0] a_loop_start,
    output logic [21:0] a_loop_end,
    output logic [20:0] a_slot_base,
    output logic [21:0] a_slot_len,

    output logic        b_playing,
    output logic        b_loop_en,
    output logic [21:0] b_pos,
    output logic [23:0] b_frac_q24,
    output logic [31:0] b_speed_target,
    output logic [31:0] b_speed_cur,
    output logic [21:0] b_cue_pos,
    output logic [21:0] b_loop_start,
    output logic [21:0] b_loop_end,
    output logic [20:0] b_slot_base,
    output logic [21:0] b_slot_len,

    output logic [15:0] underrun_cnt_a,
    output logic [15:0] underrun_cnt_b
);

    localparam logic [7:0] OP_PLAY      = 8'h01;
    localparam logic [7:0] OP_PAUSE     = 8'h02;
    localparam logic [7:0] OP_SEEK      = 8'h03;
    localparam logic [7:0] OP_SET_CUE   = 8'h04;
    localparam logic [7:0] OP_JUMP_CUE  = 8'h05;
    localparam logic [7:0] OP_SET_LOOP  = 8'h06;
    localparam logic [7:0] OP_SET_SPEED = 8'h07;
    localparam logic [7:0] OP_CFG_SLOT  = 8'h08;

    localparam logic [25:0] SPEED_UNITY_Q24 = 26'h0100000;
    localparam logic [25:0] SPEED_MIN_Q24   = 26'h00D70A3D; // 0.84x
    localparam logic [25:0] SPEED_MAX_Q24   = 26'h0128F5C3; // 1.16x

    localparam logic [20:0] DEF_A_BASE = 21'd0;
    localparam logic [20:0] DEF_B_BASE = 21'd480000;
    localparam logic [21:0] DEF_LEN    = 22'd480000;

    function automatic logic [25:0] clamp_speed(input logic [31:0] raw);
        if (raw < {6'd0, SPEED_MIN_Q24})      return SPEED_MIN_Q24;
        else if (raw > {6'd0, SPEED_MAX_Q24}) return SPEED_MAX_Q24;
        else                                  return raw[25:0];
    endfunction

    // Per-deck state
    logic        a_need_prime, b_need_prime;
    logic        a_len_nonzero, b_len_nonzero;
    logic        a_loop_valid_r, b_loop_valid_r;
    logic        p1_enable_r, p2_enable_r;
    logic [21:0] p1_ring_words_r, p2_ring_words_r;
    logic [21:0] p1_loop_end_r, p2_loop_end_r;
    logic [21:0] a_fetch_pos, b_fetch_pos;

    // 1-cycle input command pipeline registers (breaks cross-chip cmd_w3 -> frac/pos path)
    logic        cmd_arg0_r, cmd_w3_nz_r, cmd_loop_gt_r;
    logic        cmd_a_play_r, cmd_a_pause_r, cmd_a_seek_r, cmd_a_set_cue_r;
    logic        cmd_a_jump_cue_r, cmd_a_set_loop_r, cmd_a_set_speed_r, cmd_a_cfg_slot_r;
    logic        cmd_b_play_r, cmd_b_pause_r, cmd_b_seek_r, cmd_b_set_cue_r;
    logic        cmd_b_jump_cue_r, cmd_b_set_loop_r, cmd_b_set_speed_r, cmd_b_cfg_slot_r;
    logic [31:0] cmd_w2_r;
    logic [21:0] cmd_w3_clamp_r;
    logic        a_speed_snap_pend, b_speed_snap_pend;
    logic [25:0] a_speed_target_q26, b_speed_target_q26;
    logic [25:0] a_speed_cur_q26, b_speed_cur_q26;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [25:0] a_speed_next_q26_u, b_speed_next_q26_u;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        smoother_tick, a_snap_pulse, b_snap_pulse;

    logic [31:0] a_s_m1, a_s_0, a_s_p1, a_s_p2;
    logic [31:0] b_s_m1, b_s_0, b_s_p1, b_s_p2;

    param_smoother #(.WIDTH(26), .SHIFT_K(6), .INIT_VAL(SPEED_UNITY_Q24)) u_spd_smooth_a (
        .clk        (clk),
        .rst_n      (rst_n),
        .tick_en    (smoother_tick),
        .snap_en    (a_snap_pulse),
        .target_val (a_speed_target_q26),
        .cur_val    (a_speed_cur_q26),
        .next_val   (a_speed_next_q26_u)
    );

    param_smoother #(.WIDTH(26), .SHIFT_K(6), .INIT_VAL(SPEED_UNITY_Q24)) u_spd_smooth_b (
        .clk        (clk),
        .rst_n      (rst_n),
        .tick_en    (smoother_tick),
        .snap_en    (b_snap_pulse),
        .target_val (b_speed_target_q26),
        .cur_val    (b_speed_cur_q26),
        .next_val   (b_speed_next_q26_u)
    );

    assign a_speed_target = {6'd0, a_speed_target_q26};
    assign a_speed_cur    = {6'd0, a_speed_cur_q26};
    assign b_speed_target = {6'd0, b_speed_target_q26};
    assign b_speed_cur    = {6'd0, b_speed_cur_q26};

    // Arbiter wiring (registered arbiter boundary breaks cross-die combinational paths)
    assign p1_enable     = p1_enable_r;
    assign p1_clear_off  = a_pos;
    assign p1_base_addr  = a_slot_base;
    assign p1_ring_words = p1_ring_words_r;
    assign p1_loop_en    = a_loop_en;
    assign p1_loop_start = a_loop_start;
    assign p1_loop_end   = p1_loop_end_r;

    assign p2_enable     = p2_enable_r;
    assign p2_clear_off  = b_pos;
    assign p2_base_addr  = b_slot_base;
    assign p2_ring_words = p2_ring_words_r;
    assign p2_loop_en    = b_loop_en;
    assign p2_loop_start = b_loop_start;
    assign p2_loop_end   = p2_loop_end_r;

    // Shared pipelined Hermite evaluator registers
    typedef enum logic [3:0] {
        ST_IDLE       = 4'd0,
        ST_START      = 4'd1,
        ST_PRIME_CLR  = 4'd2,
        ST_PRIME_A    = 4'd3,
        ST_PRIME_B    = 4'd4,
        ST_HERM_MUX   = 4'd5,
        ST_HERM_PREP  = 4'd6,
        ST_HERM_LOAD  = 4'd7,
        ST_HERM_M1    = 4'd8,
        ST_HERM_M1D   = 4'd9,
        ST_HERM_M2    = 4'd10,
        ST_HERM_SAT   = 4'd11,
        ST_ADV_A      = 4'd12,
        ST_ADV_B      = 4'd13,
        ST_OUT_WAIT   = 4'd14
    } state_t;

    state_t state;
    logic [2:0]  sub_step;
    logic        pop_gap;       // 1-cycle settle & loop-wrap cycle after each FIFO pop
    logic [11:0] wait_timeout;

    logic [1:0]  herm_slot;     // 0=A_L, 1=A_R, 2=B_L, 3=B_R
    logic [1:0]  herm_iter;     // 0, 1, 2
    logic [14:0] herm_mu_q15;
    logic signed [20:0] herm_y0_r, herm_y1_r, herm_y2_r, herm_y3_r;
    logic signed [20:0] herm_t1, herm_t2, herm_t3, herm_t4;
    logic signed [20:0] herm_c2, herm_c1, herm_c0;
    logic signed [20:0] herm_acc;
    logic signed [36:0] herm_prod_r, herm_prod_d;
    logic signed [21:0] herm_p3_r;
    logic signed [20:0] herm_coeff_add;
    logic signed [15:0] herm_res [0:3];

    logic [1:0]  adv_a_rem, adv_b_rem;
    logic [23:0] a_frac_next, b_frac_next;
    logic        a_will_stop_r, b_will_stop_r;
    logic                           a_active_frame, b_active_frame;
    (* syn_maxfan = 16 *) logic     a_fetch_eof_r, b_fetch_eof_r;
    (* syn_preserve = 1 *) logic    a_fetch_eof_data_r, b_fetch_eof_data_r;

    // Select 4 samples (signed [20:0]) for current herm_slot
    logic signed [20:0] y0_s, y1_s, y2_s, y3_s;
    logic [14:0]        slot_mu_q15;

    always_comb begin
        logic [15:0] u0, u1, u2, u3;
        case (herm_slot)
            2'd0: begin
                u0 = a_s_m1[15:0]; u1 = a_s_0[15:0]; u2 = a_s_p1[15:0]; u3 = a_s_p2[15:0];
                slot_mu_q15 = a_frac_q24[23:9];
            end
            2'd1: begin
                u0 = a_s_m1[31:16]; u1 = a_s_0[31:16]; u2 = a_s_p1[31:16]; u3 = a_s_p2[31:16];
                slot_mu_q15 = a_frac_q24[23:9];
            end
            2'd2: begin
                u0 = b_s_m1[15:0]; u1 = b_s_0[15:0]; u2 = b_s_p1[15:0]; u3 = b_s_p2[15:0];
                slot_mu_q15 = b_frac_q24[23:9];
            end
            default: begin
                u0 = b_s_m1[31:16]; u1 = b_s_0[31:16]; u2 = b_s_p1[31:16]; u3 = b_s_p2[31:16];
                slot_mu_q15 = b_frac_q24[23:9];
            end
        endcase
        y0_s = {{5{u0[15]}}, u0};
        y1_s = {{5{u1[15]}}, u1};
        y2_s = {{5{u2[15]}}, u2};
        y3_s = {{5{u3[15]}}, u3};
    end

    // RNE >> 15 and RNE >> 1 combinational helpers for M2 stage
    logic signed [21:0] rne15_val;
    logic               rne15_up;
    logic signed [21:0] p_next_sum;
    logic               rne1_up;
    logic signed [21:0] p3_half;
    logic signed [15:0] p3_sat;

    always_comb begin
        logic signed [21:0] base22;
        base22    = herm_prod_d[36:15];
        rne15_up  = herm_prod_d[14] && ((herm_prod_d[13:0] != 14'd0) || herm_prod_d[15]);
        rne15_val = base22 + (rne15_up ? 22'sd1 : 22'sd0);
        p_next_sum = rne15_val + {{1{herm_coeff_add[20]}}, herm_coeff_add};

        rne1_up   = herm_p3_r[0] && herm_p3_r[1];
        p3_half   = (herm_p3_r >>> 1) + (rne1_up ? 22'sd1 : 22'sd0);
        if (p3_half > 22'sd32767)       p3_sat = 16'sd32767;
        else if (p3_half < -22'sd32768) p3_sat = -16'sd32768;
        else                            p3_sat = p3_half[15:0];
    end

    assign busy = (state != ST_IDLE);

    // Phase sum combinational helper for advance step
    logic [25:0] a_frac_sum_q26, b_frac_sum_q26;
    assign a_frac_sum_q26 = {2'b00, a_frac_q24} + a_speed_cur_q26;
    assign b_frac_sum_q26 = {2'b00, b_frac_q24} + b_speed_cur_q26;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state              <= ST_IDLE;
            sub_step           <= 3'd0;
            pop_gap            <= 1'b0;
            wait_timeout       <= 12'd0;
            p1_clear           <= 1'b0;
            p2_clear           <= 1'b0;
            p1_audio_rd_en     <= 1'b0;
            p2_audio_rd_en     <= 1'b0;
            out_valid          <= 1'b0;
            deck_a_l_q15       <= 16'sd0;
            deck_a_r_q15       <= 16'sd0;
            deck_b_l_q15       <= 16'sd0;
            deck_b_r_q15       <= 16'sd0;
            smoother_tick      <= 1'b0;
            a_snap_pulse       <= 1'b0;
            b_snap_pulse       <= 1'b0;

            a_playing          <= 1'b0;
            a_loop_en          <= 1'b0;
            a_pos              <= 22'd0;
            a_frac_q24         <= 24'd0;
            a_speed_target_q26 <= SPEED_UNITY_Q24;
            a_speed_snap_pend  <= 1'b0;
            a_cue_pos          <= 22'd0;
            a_loop_start       <= 22'd0;
            a_loop_end         <= DEF_LEN;
            a_slot_base        <= DEF_A_BASE;
            a_slot_len         <= DEF_LEN;
            a_len_nonzero      <= 1'b1;
            a_loop_valid_r     <= 1'b0;
            p1_enable_r        <= 1'b0;
            p1_ring_words_r    <= DEF_LEN;
            p1_loop_end_r      <= DEF_LEN;
            a_need_prime       <= 1'b1;
            a_fetch_pos        <= 22'd0;
            a_s_m1             <= 32'd0;
            a_s_0              <= 32'd0;
            a_s_p1             <= 32'd0;
            a_s_p2             <= 32'd0;

            b_playing          <= 1'b0;
            b_loop_en          <= 1'b0;
            b_pos              <= 22'd0;
            b_frac_q24         <= 24'd0;
            b_speed_target_q26 <= SPEED_UNITY_Q24;
            b_speed_snap_pend  <= 1'b0;
            b_cue_pos          <= 22'd0;
            b_loop_start       <= 22'd0;
            b_loop_end         <= DEF_LEN;
            b_slot_base        <= DEF_B_BASE;
            b_slot_len         <= DEF_LEN;
            b_len_nonzero      <= 1'b1;
            b_loop_valid_r     <= 1'b0;
            p2_enable_r        <= 1'b0;
            p2_ring_words_r    <= DEF_LEN;
            p2_loop_end_r      <= DEF_LEN;
            b_need_prime       <= 1'b1;
            b_fetch_pos        <= 22'd0;
            b_s_m1             <= 32'd0;
            b_s_0              <= 32'd0;
            b_s_p1             <= 32'd0;
            b_s_p2             <= 32'd0;

            herm_slot          <= 2'd0;
            herm_iter          <= 2'd0;
            herm_mu_q15        <= 15'd0;
            herm_y0_r          <= 21'sd0;
            herm_y1_r          <= 21'sd0;
            herm_y2_r          <= 21'sd0;
            herm_y3_r          <= 21'sd0;
            herm_t1            <= 21'sd0;
            herm_t2            <= 21'sd0;
            herm_t3            <= 21'sd0;
            herm_t4            <= 21'sd0;
            herm_c2            <= 21'sd0;
            herm_c1            <= 21'sd0;
            herm_c0            <= 21'sd0;
            herm_acc           <= 21'sd0;
            herm_prod_r        <= 37'sd0;
            herm_prod_d        <= 37'sd0;
            herm_p3_r          <= 22'sd0;
            herm_coeff_add     <= 21'sd0;
            for (int i = 0; i < 4; i++) herm_res[i] <= 16'sd0;
            adv_a_rem          <= 2'd0;
            adv_b_rem          <= 2'd0;
            a_frac_next        <= 24'd0;
            b_frac_next        <= 24'd0;
            a_will_stop_r      <= 1'b0;
            b_will_stop_r      <= 1'b0;
            a_active_frame     <= 1'b0;
            b_active_frame     <= 1'b0;
            a_fetch_eof_r      <= 1'b0;
            b_fetch_eof_r      <= 1'b0;
            a_fetch_eof_data_r <= 1'b0;
            b_fetch_eof_data_r <= 1'b0;
            cmd_a_play_r       <= 1'b0;
            cmd_a_pause_r      <= 1'b0;
            cmd_a_seek_r       <= 1'b0;
            cmd_a_set_cue_r    <= 1'b0;
            cmd_a_jump_cue_r   <= 1'b0;
            cmd_a_set_loop_r   <= 1'b0;
            cmd_a_set_speed_r  <= 1'b0;
            cmd_a_cfg_slot_r   <= 1'b0;
            cmd_b_play_r       <= 1'b0;
            cmd_b_pause_r      <= 1'b0;
            cmd_b_seek_r       <= 1'b0;
            cmd_b_set_cue_r    <= 1'b0;
            cmd_b_jump_cue_r   <= 1'b0;
            cmd_b_set_loop_r   <= 1'b0;
            cmd_b_set_speed_r  <= 1'b0;
            cmd_b_cfg_slot_r   <= 1'b0;
            cmd_arg0_r         <= 1'b0;
            cmd_w3_nz_r        <= 1'b0;
            cmd_loop_gt_r      <= 1'b0;
            cmd_w2_r           <= 32'd0;
            cmd_w3_clamp_r     <= 22'd0;
            underrun_cnt_a     <= 16'd0;
            underrun_cnt_b     <= 16'd0;
        end else begin
            // Unconditional DSP multiply + OREG isolation stage for >=80 MHz Gowin timing
            herm_prod_r <= herm_acc * $signed({1'b0, herm_mu_q15});
            herm_prod_d <= herm_prod_r;

            // Default 1-cycle pulses & registered port enable
            p1_clear       <= 1'b0;
            p2_clear       <= 1'b0;
            p1_audio_rd_en <= 1'b0;
            p2_audio_rd_en <= 1'b0;
            smoother_tick  <= 1'b0;
            a_snap_pulse   <= 1'b0;
            b_snap_pulse   <= 1'b0;
            p1_enable_r     <= a_playing && a_len_nonzero;
            p2_enable_r     <= b_playing && b_len_nonzero;
            p1_ring_words_r <= a_len_nonzero ? a_slot_len : 22'd1;
            p2_ring_words_r <= b_len_nonzero ? b_slot_len : 22'd1;
            p1_loop_end_r   <= a_loop_end;
            p2_loop_end_r   <= b_loop_end;
            a_loop_valid_r  <= a_loop_en && (a_loop_end > a_loop_start);
            b_loop_valid_r  <= b_loop_en && (b_loop_end > b_loop_start);

            // Register & pre-decode incoming commands into per-deck 1-bit strobes
            cmd_a_play_r      <= cmd_valid && !cmd_deck_id && (cmd_op == OP_PLAY);
            cmd_a_pause_r     <= cmd_valid && !cmd_deck_id && (cmd_op == OP_PAUSE);
            cmd_a_seek_r      <= cmd_valid && !cmd_deck_id && (cmd_op == OP_SEEK);
            cmd_a_set_cue_r   <= cmd_valid && !cmd_deck_id && (cmd_op == OP_SET_CUE);
            cmd_a_jump_cue_r  <= cmd_valid && !cmd_deck_id && (cmd_op == OP_JUMP_CUE);
            cmd_a_set_loop_r  <= cmd_valid && !cmd_deck_id && (cmd_op == OP_SET_LOOP);
            cmd_a_set_speed_r <= cmd_valid && !cmd_deck_id && (cmd_op == OP_SET_SPEED);
            cmd_a_cfg_slot_r  <= cmd_valid && !cmd_deck_id && (cmd_op == OP_CFG_SLOT);

            cmd_b_play_r      <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_PLAY);
            cmd_b_pause_r     <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_PAUSE);
            cmd_b_seek_r      <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_SEEK);
            cmd_b_set_cue_r   <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_SET_CUE);
            cmd_b_jump_cue_r  <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_JUMP_CUE);
            cmd_b_set_loop_r  <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_SET_LOOP);
            cmd_b_set_speed_r <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_SET_SPEED);
            cmd_b_cfg_slot_r  <= cmd_valid &&  cmd_deck_id && (cmd_op == OP_CFG_SLOT);

            if (cmd_valid) begin
                logic [21:0] w3c;
                w3c = (cmd_w3 > 32'h00200000) ? 22'h200000 : cmd_w3[21:0];
                cmd_arg0_r     <= cmd_arg0[0];
                cmd_w2_r       <= cmd_w2;
                cmd_w3_clamp_r <= w3c;
                cmd_w3_nz_r    <= (cmd_w3 != 32'd0);
                cmd_loop_gt_r  <= (w3c > cmd_w2[21:0]);
            end

            // Process pre-decoded Deck A command strobes
            if (cmd_a_play_r) begin
                a_playing <= 1'b1;
            end else if (cmd_a_pause_r) begin
                a_playing <= 1'b0;
            end else if (cmd_a_seek_r) begin
                a_pos        <= cmd_w2_r[21:0];
                a_frac_q24   <= 24'd0;
                a_need_prime <= 1'b1;
            end else if (cmd_a_set_cue_r) begin
                a_cue_pos <= cmd_w2_r[21:0];
            end else if (cmd_a_jump_cue_r) begin
                a_pos        <= a_cue_pos;
                a_frac_q24   <= 24'd0;
                a_need_prime <= 1'b1;
                a_playing    <= cmd_arg0_r;
            end else if (cmd_a_set_loop_r) begin
                if (cmd_arg0_r && cmd_loop_gt_r) begin
                    a_loop_en    <= 1'b1;
                    a_loop_start <= cmd_w2_r[21:0];
                    a_loop_end   <= cmd_w3_clamp_r;
                    if (a_pos >= cmd_w3_clamp_r) begin
                        a_pos      <= cmd_w2_r[21:0];
                        a_frac_q24 <= 24'd0;
                    end
                end else begin
                    a_loop_en    <= 1'b0;
                    a_loop_start <= cmd_w2_r[21:0];
                    a_loop_end   <= cmd_w3_clamp_r;
                end
                a_need_prime <= 1'b1;
            end else if (cmd_a_set_speed_r) begin
                a_speed_target_q26 <= clamp_speed(cmd_w2_r);
                if (cmd_arg0_r) a_speed_snap_pend <= 1'b1;
            end else if (cmd_a_cfg_slot_r) begin
                a_playing     <= 1'b0;
                a_slot_base   <= cmd_w2_r[20:0];
                a_slot_len    <= cmd_w3_clamp_r;
                a_len_nonzero <= cmd_w3_nz_r;
                a_pos         <= 22'd0;
                a_frac_q24    <= 24'd0;
                a_cue_pos     <= 22'd0;
                a_loop_en     <= 1'b0;
                a_loop_start  <= 22'd0;
                a_loop_end    <= cmd_w3_clamp_r;
                a_need_prime  <= 1'b1;
            end

            // Process pre-decoded Deck B command strobes
            if (cmd_b_play_r) begin
                b_playing <= 1'b1;
            end else if (cmd_b_pause_r) begin
                b_playing <= 1'b0;
            end else if (cmd_b_seek_r) begin
                b_pos        <= cmd_w2_r[21:0];
                b_frac_q24   <= 24'd0;
                b_need_prime <= 1'b1;
            end else if (cmd_b_set_cue_r) begin
                b_cue_pos <= cmd_w2_r[21:0];
            end else if (cmd_b_jump_cue_r) begin
                b_pos        <= b_cue_pos;
                b_frac_q24   <= 24'd0;
                b_need_prime <= 1'b1;
                b_playing    <= cmd_arg0_r;
            end else if (cmd_b_set_loop_r) begin
                if (cmd_arg0_r && cmd_loop_gt_r) begin
                    b_loop_en    <= 1'b1;
                    b_loop_start <= cmd_w2_r[21:0];
                    b_loop_end   <= cmd_w3_clamp_r;
                    if (b_pos >= cmd_w3_clamp_r) begin
                        b_pos      <= cmd_w2_r[21:0];
                        b_frac_q24 <= 24'd0;
                    end
                end else begin
                    b_loop_en    <= 1'b0;
                    b_loop_start <= cmd_w2_r[21:0];
                    b_loop_end   <= cmd_w3_clamp_r;
                end
                b_need_prime <= 1'b1;
            end else if (cmd_b_set_speed_r) begin
                b_speed_target_q26 <= clamp_speed(cmd_w2_r);
                if (cmd_arg0_r) b_speed_snap_pend <= 1'b1;
            end else if (cmd_b_cfg_slot_r) begin
                b_playing     <= 1'b0;
                b_slot_base   <= cmd_w2_r[20:0];
                b_slot_len    <= cmd_w3_clamp_r;
                b_len_nonzero <= cmd_w3_nz_r;
                b_pos         <= 22'd0;
                b_frac_q24    <= 24'd0;
                b_cue_pos     <= 22'd0;
                b_loop_en     <= 1'b0;
                b_loop_start  <= 22'd0;
                b_loop_end    <= cmd_w3_clamp_r;
                b_need_prime  <= 1'b1;
            end

            case (state)
                ST_IDLE: begin
                    if (frame_start) begin
                        logic aws, bws;
                        aws = a_playing && !a_loop_en && (a_pos >= a_slot_len);
                        bws = b_playing && !b_loop_en && (b_pos >= b_slot_len);
                        a_will_stop_r     <= aws;
                        b_will_stop_r     <= bws;
                        a_active_frame    <= a_playing && !aws && (a_slot_len != 22'd0);
                        b_active_frame    <= b_playing && !bws && (b_slot_len != 22'd0);
                        smoother_tick     <= 1'b1;
                        a_snap_pulse      <= a_speed_snap_pend || snap_speeds_now;
                        b_snap_pulse      <= b_speed_snap_pend || snap_speeds_now;
                        a_speed_snap_pend <= 1'b0;
                        b_speed_snap_pend <= 1'b0;
                        state             <= ST_START;
                    end
                end

                ST_START: begin
                    if (a_will_stop_r) a_playing <= 1'b0;
                    if (b_will_stop_r) b_playing <= 1'b0;
                    for (int i = 0; i < 4; i++) herm_res[i] <= 16'sd0;

                    if ((a_active_frame && a_need_prime) || (b_active_frame && b_need_prime)) begin
                        if (a_active_frame && a_need_prime) p1_clear <= 1'b1;
                        if (b_active_frame && b_need_prime) p2_clear <= 1'b1;
                        state <= ST_PRIME_CLR;
                    end else if (a_active_frame) begin
                        herm_slot <= 2'd0;
                        state     <= ST_HERM_MUX;
                    end else if (b_active_frame) begin
                        herm_slot <= 2'd2;
                        state     <= ST_HERM_MUX;
                    end else begin
                        deck_a_l_q15 <= 16'sd0;
                        deck_a_r_q15 <= 16'sd0;
                        deck_b_l_q15 <= 16'sd0;
                        deck_b_r_q15 <= 16'sd0;
                        out_valid    <= 1'b1;
                        state        <= ST_OUT_WAIT;
                    end
                end

                ST_PRIME_CLR: begin
                    sub_step     <= 3'd0;
                    pop_gap      <= 1'b0;
                    wait_timeout <= 12'd0;
                    if (a_active_frame && a_need_prime) begin
                        a_fetch_pos        <= a_pos;
                        a_fetch_eof_r      <= !a_loop_en && (a_pos >= a_slot_len);
                        a_fetch_eof_data_r <= !a_loop_en && (a_pos >= a_slot_len);
                    end
                    if (b_active_frame && b_need_prime) begin
                        b_fetch_pos        <= b_pos;
                        b_fetch_eof_r      <= !b_loop_en && (b_pos >= b_slot_len);
                        b_fetch_eof_data_r <= !b_loop_en && (b_pos >= b_slot_len);
                    end
                    if (a_active_frame && a_need_prime) begin
                        state <= ST_PRIME_A;
                    end else begin
                        state <= ST_PRIME_B;
                    end
                end

                ST_PRIME_A: begin
                    if (pop_gap) begin
                        pop_gap <= 1'b0;
                        if (a_loop_valid_r && (a_fetch_pos >= a_loop_end)) begin
                            a_fetch_pos        <= a_loop_start;
                            a_fetch_eof_r      <= 1'b0;
                            a_fetch_eof_data_r <= 1'b0;
                        end else begin
                            a_fetch_eof_r      <= !a_loop_en && (a_fetch_pos >= a_slot_len);
                            a_fetch_eof_data_r <= !a_loop_en && (a_fetch_pos >= a_slot_len);
                        end
                        if (sub_step == 3'd3) begin
                            a_need_prime <= 1'b0;
                            sub_step     <= 3'd0;
                            if (b_active_frame && b_need_prime) begin
                                state <= ST_PRIME_B;
                            end else begin
                                herm_slot <= 2'd0;
                                state     <= ST_HERM_MUX;
                            end
                        end
                    end else if (a_fetch_eof_r || !p1_audio_empty) begin
                        logic [31:0] w_cur;
                        w_cur = a_fetch_eof_data_r ? 32'd0 : p1_audio_rd_data;
                        wait_timeout <= 12'd0;
                        if (!a_fetch_eof_r) p1_audio_rd_en <= 1'b1;
                        pop_gap     <= 1'b1;
                        a_fetch_pos <= a_fetch_pos + 22'd1;
                        case (sub_step)
                            3'd0: begin
                                a_s_m1   <= w_cur;
                                a_s_0    <= w_cur;
                                sub_step <= 3'd1;
                            end
                            3'd1: begin
                                a_s_p1   <= w_cur;
                                sub_step <= 3'd2;
                            end
                            default: begin
                                a_s_p2   <= w_cur;
                                sub_step <= 3'd3;
                            end
                        endcase
                    end else begin
                        wait_timeout <= wait_timeout + 12'd1;
                        if (wait_timeout == 12'd1023) begin
                            underrun_cnt_a <= underrun_cnt_a + 16'd1;
                            a_need_prime   <= 1'b0;
                            sub_step       <= 3'd0;
                            if (b_active_frame && b_need_prime) begin
                                state <= ST_PRIME_B;
                            end else begin
                                herm_slot <= 2'd0;
                                state     <= ST_HERM_MUX;
                            end
                        end
                    end
                end

                ST_PRIME_B: begin
                    if (pop_gap) begin
                        pop_gap <= 1'b0;
                        if (b_loop_valid_r && (b_fetch_pos >= b_loop_end)) begin
                            b_fetch_pos        <= b_loop_start;
                            b_fetch_eof_r      <= 1'b0;
                            b_fetch_eof_data_r <= 1'b0;
                        end else begin
                            b_fetch_eof_r      <= !b_loop_en && (b_fetch_pos >= b_slot_len);
                            b_fetch_eof_data_r <= !b_loop_en && (b_fetch_pos >= b_slot_len);
                        end
                        if (sub_step == 3'd3) begin
                            b_need_prime <= 1'b0;
                            sub_step     <= 3'd0;
                            herm_slot    <= a_active_frame ? 2'd0 : 2'd2;
                            state        <= ST_HERM_MUX;
                        end
                    end else if (b_fetch_eof_r || !p2_audio_empty) begin
                        logic [31:0] w_cur;
                        w_cur = b_fetch_eof_data_r ? 32'd0 : p2_audio_rd_data;
                        wait_timeout <= 12'd0;
                        if (!b_fetch_eof_r) p2_audio_rd_en <= 1'b1;
                        pop_gap     <= 1'b1;
                        b_fetch_pos <= b_fetch_pos + 22'd1;
                        case (sub_step)
                            3'd0: begin
                                b_s_m1   <= w_cur;
                                b_s_0    <= w_cur;
                                sub_step <= 3'd1;
                            end
                            3'd1: begin
                                b_s_p1   <= w_cur;
                                sub_step <= 3'd2;
                            end
                            default: begin
                                b_s_p2   <= w_cur;
                                sub_step <= 3'd3;
                            end
                        endcase
                    end else begin
                        wait_timeout <= wait_timeout + 12'd1;
                        if (wait_timeout == 12'd1023) begin
                            underrun_cnt_b <= underrun_cnt_b + 16'd1;
                            b_need_prime   <= 1'b0;
                            sub_step       <= 3'd0;
                            herm_slot      <= a_active_frame ? 2'd0 : 2'd2;
                            state          <= a_active_frame ? ST_HERM_MUX : ST_OUT_WAIT;
                        end
                    end
                end

                ST_HERM_MUX: begin
                    herm_y0_r   <= y0_s;
                    herm_y1_r   <= y1_s;
                    herm_y2_r   <= y2_s;
                    herm_y3_r   <= y3_s;
                    herm_mu_q15 <= slot_mu_q15;
                    state       <= ST_HERM_PREP;
                end

                ST_HERM_PREP: begin
                    logic signed [20:0] dy12;
                    dy12 = herm_y1_r - herm_y2_r;
                    herm_t1 <= (dy12 <<< 1) + dy12;
                    herm_t2 <= herm_y3_r - herm_y0_r;
                    herm_t3 <= ((herm_y2_r - herm_y1_r) <<< 2) + (herm_y0_r <<< 1);
                    herm_t4 <= herm_y1_r + herm_y3_r;
                    herm_c1 <= herm_y2_r - herm_y0_r;
                    herm_c0 <= (herm_y1_r <<< 1);
                    state   <= ST_HERM_LOAD;
                end

                ST_HERM_LOAD: begin
                    logic signed [20:0] c3_w;
                    c3_w = herm_t1 + herm_t2;
                    herm_c2   <= herm_t3 - herm_t4;
                    herm_acc  <= c3_w;
                    herm_iter <= 2'd0;
                    state     <= ST_HERM_M1;
                end

                ST_HERM_M1: begin
                    case (herm_iter)
                        2'd0:    herm_coeff_add <= herm_c2;
                        2'd1:    herm_coeff_add <= herm_c1;
                        default: herm_coeff_add <= herm_c0;
                    endcase
                    state <= ST_HERM_M1D;
                end

                ST_HERM_M1D: begin
                    state <= ST_HERM_M2;
                end

                ST_HERM_M2: begin
                    if (herm_iter < 2'd2) begin
                        herm_acc  <= p_next_sum[20:0];
                        herm_iter <= herm_iter + 2'd1;
                        state     <= ST_HERM_M1;
                    end else begin
                        herm_p3_r <= p_next_sum;
                        state     <= ST_HERM_SAT;
                    end
                end

                ST_HERM_SAT: begin
                    herm_res[herm_slot] <= p3_sat;
                    if (herm_slot == 2'd0) begin
                        herm_slot <= 2'd1;
                        state     <= ST_HERM_MUX;
                    end else if (herm_slot == 2'd1) begin
                        if (b_active_frame) begin
                            herm_slot <= 2'd2;
                            state     <= ST_HERM_MUX;
                        end else begin
                            adv_a_rem    <= a_frac_sum_q26[25:24];
                            a_frac_next  <= a_frac_sum_q26[23:0];
                            pop_gap      <= 1'b0;
                            wait_timeout <= 12'd0;
                            state        <= ST_ADV_A;
                        end
                    end else if (herm_slot == 2'd2) begin
                        herm_slot <= 2'd3;
                        state     <= ST_HERM_MUX;
                    end else begin
                        if (a_active_frame) begin
                            adv_a_rem    <= a_frac_sum_q26[25:24];
                            a_frac_next  <= a_frac_sum_q26[23:0];
                            pop_gap      <= 1'b0;
                            wait_timeout <= 12'd0;
                            state        <= ST_ADV_A;
                        end else begin
                            adv_b_rem    <= b_frac_sum_q26[25:24];
                            b_frac_next  <= b_frac_sum_q26[23:0];
                            pop_gap      <= 1'b0;
                            wait_timeout <= 12'd0;
                            state        <= ST_ADV_B;
                        end
                    end
                end

                ST_ADV_A: begin
                    if (pop_gap) begin
                        pop_gap <= 1'b0;
                        if (a_loop_valid_r && (a_pos >= a_loop_end)) begin
                            a_pos <= a_loop_start;
                        end
                        if (a_loop_valid_r && (a_fetch_pos >= a_loop_end)) begin
                            a_fetch_pos        <= a_loop_start;
                            a_fetch_eof_r      <= 1'b0;
                            a_fetch_eof_data_r <= 1'b0;
                        end else begin
                            a_fetch_eof_r      <= !a_loop_en && (a_fetch_pos >= a_slot_len);
                            a_fetch_eof_data_r <= !a_loop_en && (a_fetch_pos >= a_slot_len);
                        end
                    end else if (adv_a_rem == 2'd0) begin
                        a_frac_q24 <= a_frac_next;
                        if (b_active_frame) begin
                            adv_b_rem    <= b_frac_sum_q26[25:24];
                            b_frac_next  <= b_frac_sum_q26[23:0];
                            pop_gap      <= 1'b0;
                            wait_timeout <= 12'd0;
                            state        <= ST_ADV_B;
                        end else begin
                            deck_a_l_q15 <= herm_res[0];
                            deck_a_r_q15 <= herm_res[1];
                            deck_b_l_q15 <= 16'sd0;
                            deck_b_r_q15 <= 16'sd0;
                            out_valid    <= 1'b1;
                            state        <= ST_OUT_WAIT;
                        end
                    end else if (a_fetch_eof_r || !p1_audio_empty) begin
                        logic [31:0] w_cur;
                        w_cur = a_fetch_eof_data_r ? 32'd0 : p1_audio_rd_data;
                        wait_timeout <= 12'd0;
                        if (!a_fetch_eof_r) p1_audio_rd_en <= 1'b1;
                        pop_gap     <= 1'b1;
                        a_s_m1      <= a_s_0;
                        a_s_0       <= a_s_p1;
                        a_s_p1      <= a_s_p2;
                        a_s_p2      <= w_cur;
                        a_pos       <= a_pos + 22'd1;
                        a_fetch_pos <= a_fetch_pos + 22'd1;
                        adv_a_rem   <= adv_a_rem - 2'd1;
                    end else begin
                        wait_timeout <= wait_timeout + 12'd1;
                        if (wait_timeout == 12'd1023) begin
                            underrun_cnt_a <= underrun_cnt_a + 16'd1;
                            adv_a_rem      <= 2'd0;
                        end
                    end
                end

                ST_ADV_B: begin
                    if (pop_gap) begin
                        pop_gap <= 1'b0;
                        if (b_loop_valid_r && (b_pos >= b_loop_end)) begin
                            b_pos <= b_loop_start;
                        end
                        if (b_loop_valid_r && (b_fetch_pos >= b_loop_end)) begin
                            b_fetch_pos        <= b_loop_start;
                            b_fetch_eof_r      <= 1'b0;
                            b_fetch_eof_data_r <= 1'b0;
                        end else begin
                            b_fetch_eof_r      <= !b_loop_en && (b_fetch_pos >= b_slot_len);
                            b_fetch_eof_data_r <= !b_loop_en && (b_fetch_pos >= b_slot_len);
                        end
                    end else if (adv_b_rem == 2'd0) begin
                        b_frac_q24   <= b_frac_next;
                        deck_a_l_q15 <= herm_res[0];
                        deck_a_r_q15 <= herm_res[1];
                        deck_b_l_q15 <= herm_res[2];
                        deck_b_r_q15 <= herm_res[3];
                        out_valid    <= 1'b1;
                        state        <= ST_OUT_WAIT;
                    end else if (b_fetch_eof_r || !p2_audio_empty) begin
                        logic [31:0] w_cur;
                        w_cur = b_fetch_eof_data_r ? 32'd0 : p2_audio_rd_data;
                        wait_timeout <= 12'd0;
                        if (!b_fetch_eof_r) p2_audio_rd_en <= 1'b1;
                        pop_gap     <= 1'b1;
                        b_s_m1      <= b_s_0;
                        b_s_0       <= b_s_p1;
                        b_s_p1      <= b_s_p2;
                        b_s_p2      <= w_cur;
                        b_pos       <= b_pos + 22'd1;
                        b_fetch_pos <= b_fetch_pos + 22'd1;
                        adv_b_rem   <= adv_b_rem - 2'd1;
                    end else begin
                        wait_timeout <= wait_timeout + 12'd1;
                        if (wait_timeout == 12'd1023) begin
                            underrun_cnt_b <= underrun_cnt_b + 16'd1;
                            adv_b_rem      <= 2'd0;
                        end
                    end
                end

                ST_OUT_WAIT: begin
                    if (out_valid && out_ready) begin
                        out_valid <= 1'b0;
                        state     <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
