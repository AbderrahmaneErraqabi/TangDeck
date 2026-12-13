// TangDeck Phase 3B UART Protocol v2 Engine
// Integrates Per-Deck 3-Band LR2 Isolator EQ + Bass Kill + Resonant LPF/HPF (dj_eq_filter_core)
// ahead of untouched Phase 1/2 mixer_core. Enforces <= 64-byte response wire frames.
`timescale 1ns/1ps

module uart_proto_v2 #(
    parameter int unsigned CLK_FREQ_HZ       = 72_000_000,
    parameter logic [7:0]  CLK_MHZ_ID        = 8'd72,
    parameter int unsigned MAX_CHUNK_FRAMES  = 12,
    parameter int unsigned SMOOTHER_SHIFT_K  = 6,
    parameter int unsigned RX_TIMEOUT_CYCLES = 720_000
) (
    input  logic       clk,
    input  logic       rst_n,
    input  logic       rx_fifo_empty,
    output logic       rx_fifo_rd_en,
    input  logic [7:0] rx_fifo_rd_data,
    input  logic       tx_fifo_full,
    output logic       tx_fifo_wr_en,
    output logic [7:0] tx_fifo_wr_data,
    input  logic       uart_framing_err,
    input  logic       rx_fifo_overflow,
    input  logic       tx_fifo_overflow,
    input  logic       btn_clear_latches,
    output logic       fx_active,
    output logic       clip_latched,
    output logic       err_latched
);
    localparam logic [31:0] HW_ID_CONST = 32'h54443345; // "TD3E"
    localparam logic [7:0]  PROTO_VER   = 8'h02;
    localparam logic [7:0]  MAX_PAYLOAD = 8'(MAX_CHUNK_FRAMES * 8);

    typedef enum logic [3:0] {
        ST_SYNC0      = 4'd0,
        ST_SYNC1      = 4'd1,
        ST_VER        = 4'd2,
        ST_CMD        = 4'd3,
        ST_SEQ        = 4'd4,
        ST_LEN        = 4'd5,
        ST_PAYLOAD    = 4'd6,
        ST_CRC_HI     = 4'd7,
        ST_CRC_LO     = 4'd8,
        ST_CHECK      = 4'd9,
        ST_APPLY_CTRL = 4'd10,
        ST_MIX        = 4'd11,
        ST_TX         = 4'd12
    } state_t;

    state_t state;

    logic rx_fetch_pending;
    logic in_rx_state;
    logic rx_byte_valid;
    assign in_rx_state   = (state <= ST_CRC_LO);
    assign rx_fifo_rd_en = in_rx_state && !rx_fifo_empty && !rx_fetch_pending;
    assign rx_byte_valid = rx_fetch_pending;

    logic [7:0] rx_buf [0:95];
    logic [7:0] tx_buf [0:47];

    logic [7:0] rx_ver, rx_cmd, rx_seq, rx_len;
    logic [6:0] rx_pay_idx;
    logic [7:0] rx_crc_hi, rx_crc_lo;
    logic [7:0] tx_cmd, tx_len, tx_idx;

    logic [31:0] rx_timeout_cnt, uptime_ticks, uptime_sec;

    // Mixer controls
    logic [15:0] ctrl_gain_a, ctrl_gain_b, ctrl_master, ctrl_xfade;
    logic        ctrl_xfade_linear, ctrl_mix_snap_bypass, ctrl_mix_snap_now;

    // Per-deck EQ + Resonant Filter controls
    logic [15:0] a_eq_low, a_eq_mid, a_eq_high;
    logic [5:0]  a_fpos;
    logic [1:0]  a_fres;
    logic        a_bass_kill, a_eq_bypass;

    logic [15:0] b_eq_low, b_eq_mid, b_eq_high;
    logic [5:0]  b_fpos;
    logic [1:0]  b_fres;
    logic        b_bass_kill, b_eq_bypass;

    logic        ctrl_dsp_snap_bypass, ctrl_dsp_snap_now, ctrl_dsp_clear_states;

    assign fx_active = a_bass_kill || b_bass_kill || (a_fpos != 6'd32) || (b_fpos != 6'd32);

    // Telemetry
    logic [31:0] clip_count_l, clip_count_r, frames_mixed;
    logic [31:0] crc_err_cnt, uart_framing_err_cnt, fifo_overflow_cnt;

    logic btn_clr_d1, btn_clr_d2, btn_clr_rise;
    assign btn_clr_rise = btn_clr_d1 && !btn_clr_d2;

    // Shared CRC-16
    logic        crc_clr, crc_en;
    logic [7:0]  crc_data_in;
    logic [15:0] crc_out, crc_next_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    crc16_ccitt u_crc16 (
        .clk     (clk),
        .rst_n   (rst_n),
        .clr     (crc_clr),
        .en      (crc_en),
        .data_in (crc_data_in),
        .crc_out (crc_out),
        .crc_next(crc_next_unused)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Stream frame feeding: rx_buf -> dj_eq_filter_core -> mixer_core -> tx_buf
    logic [3:0]         mix_num_frames, mix_in_idx, mix_out_idx;
    logic               dsp_in_valid, dsp_in_ready, dsp_out_valid;
    logic signed [15:0] in_a_l, in_a_r, in_b_l, in_b_r;
    logic signed [15:0] eq_a_l, eq_a_r, eq_b_l, eq_b_r;
    logic               dsp_clip_l, dsp_clip_r;

    logic               mix_in_ready, mix_out_valid;
    logic signed [15:0] mix_m_l_q15, mix_m_r_q15;
    logic signed [23:0] mix_m_l_q23_unused, mix_m_r_q23_unused;
    logic               mix_clip_l, mix_clip_r;
    logic               lat_dsp_clip_l, lat_dsp_clip_r;

    assign dsp_in_valid = (state == ST_MIX) && (mix_in_idx < mix_num_frames);

    logic [6:0] mix_rx_base;
    assign mix_rx_base = {mix_in_idx, 3'b000};

    always_comb begin
        if (mix_rx_base <= 7'd88) begin
            in_a_l = $signed({rx_buf[mix_rx_base + 7'd1], rx_buf[mix_rx_base + 7'd0]});
            in_a_r = $signed({rx_buf[mix_rx_base + 7'd3], rx_buf[mix_rx_base + 7'd2]});
            in_b_l = $signed({rx_buf[mix_rx_base + 7'd5], rx_buf[mix_rx_base + 7'd4]});
            in_b_r = $signed({rx_buf[mix_rx_base + 7'd7], rx_buf[mix_rx_base + 7'd6]});
        end else begin
            in_a_l = 16'sd0;
            in_a_r = 16'sd0;
            in_b_l = 16'sd0;
            in_b_r = 16'sd0;
        end
    end

    dj_eq_filter_core #(.SMOOTHER_SHIFT_K(SMOOTHER_SHIFT_K)) u_eq_filter (
        .clk              (clk),
        .rst_n            (rst_n),
        .in_valid         (dsp_in_valid),
        .in_ready         (dsp_in_ready),
        .snap_smoothers   (ctrl_dsp_snap_bypass),
        .ctrl_snap_now    (ctrl_dsp_snap_now),
        .clear_states     (ctrl_dsp_clear_states),
        .deck_a_l_in_q15  (in_a_l),
        .deck_a_r_in_q15  (in_a_r),
        .deck_b_l_in_q15  (in_b_l),
        .deck_b_r_in_q15  (in_b_r),
        .a_eq_low_uq15    (a_eq_low),
        .a_eq_mid_uq15    (a_eq_mid),
        .a_eq_high_uq15   (a_eq_high),
        .a_filter_pos     (a_fpos),
        .a_filter_res     (a_fres),
        .a_bass_kill      (a_bass_kill),
        .a_eq_bypass      (a_eq_bypass),
        .b_eq_low_uq15    (b_eq_low),
        .b_eq_mid_uq15    (b_eq_mid),
        .b_eq_high_uq15   (b_eq_high),
        .b_filter_pos     (b_fpos),
        .b_filter_res     (b_fres),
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

    /* verilator lint_off PINCONNECTEMPTY */
    mixer_core #(.SMOOTHER_SHIFT_K(SMOOTHER_SHIFT_K)) u_mixer_core (
        .clk               (clk),
        .rst_n             (rst_n),
        .in_valid          (dsp_out_valid),
        .in_ready          (mix_in_ready),
        .snap_smoothers    (ctrl_mix_snap_bypass),
        .ctrl_snap_now     (ctrl_mix_snap_now),
        .deck_a_l_q15      (eq_a_l),
        .deck_a_r_q15      (eq_a_r),
        .deck_b_l_q15      (eq_b_l),
        .deck_b_r_q15      (eq_b_r),
        .ctrl_gain_a_uq15  (ctrl_gain_a),
        .ctrl_gain_b_uq15  (ctrl_gain_b),
        .ctrl_master_uq15  (ctrl_master),
        .ctrl_xfade_uq0_16 (ctrl_xfade),
        .ctrl_xfade_linear (ctrl_xfade_linear),
        .out_valid         (mix_out_valid),
        .out_ready         (1'b1),
        .master_l_q15      (mix_m_l_q15),
        .master_r_q15      (mix_m_r_q15),
        .master_l_q23      (mix_m_l_q23_unused),
        .master_r_q23      (mix_m_r_q23_unused),
        .clip_l            (mix_clip_l),
        .clip_r            (mix_clip_r)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // TX byte mux + CRC sharing
    logic [7:0] tx_pay_offset;
    assign tx_pay_offset = tx_idx - 8'd6;

    always_comb begin
        tx_fifo_wr_en   = (state == ST_TX) && !tx_fifo_full;
        tx_fifo_wr_data = 8'h00;

        if (state == ST_TX) begin
            if (tx_idx == 8'd0) tx_fifo_wr_data = 8'hAA;
            else if (tx_idx == 8'd1) tx_fifo_wr_data = 8'h55;
            else if (tx_idx == 8'd2) tx_fifo_wr_data = PROTO_VER;
            else if (tx_idx == 8'd3) tx_fifo_wr_data = tx_cmd;
            else if (tx_idx == 8'd4) tx_fifo_wr_data = rx_seq;
            else if (tx_idx == 8'd5) tx_fifo_wr_data = tx_len;
            else if (tx_idx < (8'd6 + tx_len)) begin
                tx_fifo_wr_data = (tx_pay_offset <= 8'd47) ? tx_buf[tx_pay_offset[5:0]] : 8'h00;
            end else if (tx_idx == (8'd6 + tx_len)) begin
                tx_fifo_wr_data = crc_out[15:8];
            end else begin
                tx_fifo_wr_data = crc_out[7:0];
            end
        end

        crc_clr     = 1'b0;
        crc_en      = 1'b0;
        crc_data_in = 8'h00;

        if (rx_byte_valid) begin
            if (state == ST_VER) begin
                crc_clr     = 1'b1;
                crc_en      = 1'b1;
                crc_data_in = rx_fifo_rd_data;
            end else if ((state == ST_CMD) || (state == ST_SEQ) || (state == ST_LEN) || (state == ST_PAYLOAD)) begin
                crc_en      = 1'b1;
                crc_data_in = rx_fifo_rd_data;
            end
        end else if (tx_fifo_wr_en) begin
            if (tx_idx == 8'd2) begin
                crc_clr     = 1'b1;
                crc_en      = 1'b1;
                crc_data_in = tx_fifo_wr_data;
            end else if ((tx_idx >= 8'd3) && (tx_idx < (8'd6 + tx_len))) begin
                crc_en      = 1'b1;
                crc_data_in = tx_fifo_wr_data;
            end
        end
    end

    logic [5:0] mix_tx_base;
    assign mix_tx_base = {mix_out_idx, 2'b00};

    integer i;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state                 <= ST_SYNC0;
            rx_fetch_pending      <= 1'b0;
            rx_ver                <= 8'h00;
            rx_cmd                <= 8'h00;
            rx_seq                <= 8'h00;
            rx_len                <= 8'h00;
            rx_pay_idx            <= 7'd0;
            rx_crc_hi             <= 8'h00;
            rx_crc_lo             <= 8'h00;
            tx_cmd                <= 8'h00;
            tx_len                <= 8'h00;
            tx_idx                <= 8'd0;
            rx_timeout_cnt        <= 32'd0;
            uptime_ticks          <= 32'd0;
            uptime_sec            <= 32'd0;
            ctrl_gain_a           <= 16'h8000;
            ctrl_gain_b           <= 16'h8000;
            ctrl_master           <= 16'h8000;
            ctrl_xfade            <= 16'h8000;
            ctrl_xfade_linear     <= 1'b0;
            ctrl_mix_snap_bypass  <= 1'b0;
            ctrl_mix_snap_now     <= 1'b0;
            a_eq_low              <= 16'h8000;
            a_eq_mid              <= 16'h8000;
            a_eq_high             <= 16'h8000;
            a_fpos                <= 6'd32;
            a_fres                <= 2'd0;
            a_bass_kill           <= 1'b0;
            a_eq_bypass           <= 1'b0;
            b_eq_low              <= 16'h8000;
            b_eq_mid              <= 16'h8000;
            b_eq_high             <= 16'h8000;
            b_fpos                <= 6'd32;
            b_fres                <= 2'd0;
            b_bass_kill           <= 1'b0;
            b_eq_bypass           <= 1'b0;
            ctrl_dsp_snap_bypass  <= 1'b0;
            ctrl_dsp_snap_now     <= 1'b0;
            ctrl_dsp_clear_states <= 1'b0;
            clip_count_l          <= 32'd0;
            clip_count_r          <= 32'd0;
            frames_mixed          <= 32'd0;
            crc_err_cnt           <= 32'd0;
            uart_framing_err_cnt  <= 32'd0;
            fifo_overflow_cnt     <= 32'd0;
            mix_num_frames        <= 4'd0;
            mix_in_idx            <= 4'd0;
            mix_out_idx           <= 4'd0;
            lat_dsp_clip_l        <= 1'b0;
            lat_dsp_clip_r        <= 1'b0;
            clip_latched          <= 1'b0;
            err_latched           <= 1'b0;
            btn_clr_d1            <= 1'b0;
            btn_clr_d2            <= 1'b0;
            for (i = 0; i < 96; i = i + 1) rx_buf[i] <= 8'h00;
            for (i = 0; i < 48; i = i + 1) tx_buf[i] <= 8'h00;
        end else begin
            ctrl_mix_snap_now     <= 1'b0;
            ctrl_dsp_snap_now     <= 1'b0;
            ctrl_dsp_clear_states <= 1'b0;

            btn_clr_d1 <= btn_clear_latches;
            btn_clr_d2 <= btn_clr_d1;
            if (btn_clr_rise) begin
                clip_latched <= 1'b0;
                err_latched  <= 1'b0;
            end

            if (uptime_ticks >= (CLK_FREQ_HZ - 1)) begin
                uptime_ticks <= 32'd0;
                uptime_sec   <= uptime_sec + 32'd1;
            end else begin
                uptime_ticks <= uptime_ticks + 32'd1;
            end

            if (uart_framing_err) begin
                uart_framing_err_cnt <= uart_framing_err_cnt + 32'd1;
                err_latched          <= 1'b1;
            end
            if (rx_fifo_overflow || tx_fifo_overflow) begin
                fifo_overflow_cnt <= fifo_overflow_cnt + 32'd1;
                err_latched       <= 1'b1;
            end

            if (rx_fifo_rd_en) begin
                rx_fetch_pending <= 1'b1;
            end else if (rx_byte_valid) begin
                rx_fetch_pending <= 1'b0;
            end

            if (!in_rx_state || (state == ST_SYNC0) || rx_byte_valid) begin
                rx_timeout_cnt <= 32'd0;
            end else if (rx_timeout_cnt >= (RX_TIMEOUT_CYCLES - 1)) begin
                rx_timeout_cnt <= 32'd0;
                state          <= ST_SYNC0;
            end else begin
                rx_timeout_cnt <= rx_timeout_cnt + 32'd1;
            end

            case (state)
                ST_SYNC0: begin
                    if (rx_byte_valid && (rx_fifo_rd_data == 8'hAA)) state <= ST_SYNC1;
                end

                ST_SYNC1: begin
                    if (rx_byte_valid) begin
                        if (rx_fifo_rd_data == 8'h55) state <= ST_VER;
                        else if (rx_fifo_rd_data == 8'hAA) state <= ST_SYNC1;
                        else state <= ST_SYNC0;
                    end
                end

                ST_VER: begin
                    if (rx_byte_valid) begin
                        rx_ver <= rx_fifo_rd_data;
                        state  <= ST_CMD;
                    end
                end

                ST_CMD: begin
                    if (rx_byte_valid) begin
                        rx_cmd <= rx_fifo_rd_data;
                        state  <= ST_SEQ;
                    end
                end

                ST_SEQ: begin
                    if (rx_byte_valid) begin
                        rx_seq <= rx_fifo_rd_data;
                        state  <= ST_LEN;
                    end
                end

                ST_LEN: begin
                    if (rx_byte_valid) begin
                        rx_len     <= rx_fifo_rd_data;
                        rx_pay_idx <= 7'd0;
                        if (rx_fifo_rd_data == 8'd0) begin
                            state <= ST_CRC_HI;
                        end else if (rx_fifo_rd_data > MAX_PAYLOAD) begin
                            tx_cmd    <= 8'hFE;
                            tx_len    <= 8'd2;
                            tx_buf[0] <= 8'h02;
                            tx_buf[1] <= rx_cmd;
                            tx_idx    <= 8'd0;
                            state     <= ST_TX;
                        end else begin
                            state <= ST_PAYLOAD;
                        end
                    end
                end

                ST_PAYLOAD: begin
                    if (rx_byte_valid) begin
                        rx_buf[rx_pay_idx] <= rx_fifo_rd_data;
                        if (rx_pay_idx == (rx_len[6:0] - 7'd1)) state <= ST_CRC_HI;
                        else rx_pay_idx <= rx_pay_idx + 7'd1;
                    end
                end

                ST_CRC_HI: begin
                    if (rx_byte_valid) begin
                        rx_crc_hi <= rx_fifo_rd_data;
                        state     <= ST_CRC_LO;
                    end
                end

                ST_CRC_LO: begin
                    if (rx_byte_valid) begin
                        rx_crc_lo <= rx_fifo_rd_data;
                        state     <= ST_CHECK;
                    end
                end

                ST_CHECK: begin
                    tx_idx <= 8'd0;
                    if ({rx_crc_hi, rx_crc_lo} != crc_out) begin
                        crc_err_cnt <= crc_err_cnt + 32'd1;
                        err_latched <= 1'b1;
                        tx_cmd      <= 8'hFE;
                        tx_len      <= 8'd2;
                        tx_buf[0]   <= 8'h01;
                        tx_buf[1]   <= rx_cmd;
                        state       <= ST_TX;
                    end else if (rx_ver != PROTO_VER) begin
                        tx_cmd    <= 8'hFE;
                        tx_len    <= 8'd2;
                        tx_buf[0] <= 8'h03;
                        tx_buf[1] <= rx_cmd;
                        state     <= ST_TX;
                    end else begin
                        case (rx_cmd)
                            8'h01: begin // CMD_PING
                                if (rx_len != 8'd0) begin
                                    tx_cmd <= 8'hFE; tx_len <= 8'd2; tx_buf[0] <= 8'h02; tx_buf[1] <= rx_cmd; state <= ST_TX;
                                end else begin
                                    tx_cmd <= 8'h81; tx_len <= 8'd12;
                                    tx_buf[0]  <= HW_ID_CONST[7:0];
                                    tx_buf[1]  <= HW_ID_CONST[15:8];
                                    tx_buf[2]  <= HW_ID_CONST[23:16];
                                    tx_buf[3]  <= HW_ID_CONST[31:24];
                                    tx_buf[4]  <= PROTO_VER;
                                    tx_buf[5]  <= CLK_MHZ_ID;
                                    tx_buf[6]  <= MAX_CHUNK_FRAMES[7:0];
                                    tx_buf[7]  <= SMOOTHER_SHIFT_K[7:0];
                                    tx_buf[8]  <= uptime_sec[7:0];
                                    tx_buf[9]  <= uptime_sec[15:8];
                                    tx_buf[10] <= uptime_sec[23:16];
                                    tx_buf[11] <= uptime_sec[31:24];
                                    state      <= ST_TX;
                                end
                            end

                            8'h02: begin // CMD_SET_CTRL (mixer controls + optional global reset)
                                if (rx_len != 8'd9) begin
                                    tx_cmd <= 8'hFE; tx_len <= 8'd2; tx_buf[0] <= 8'h02; tx_buf[1] <= rx_cmd; state <= ST_TX;
                                end else begin
                                    ctrl_gain_a          <= {rx_buf[1], rx_buf[0]};
                                    ctrl_gain_b          <= {rx_buf[3], rx_buf[2]};
                                    ctrl_master          <= {rx_buf[5], rx_buf[4]};
                                    ctrl_xfade           <= {rx_buf[7], rx_buf[6]};
                                    ctrl_xfade_linear    <= rx_buf[8][0];
                                    ctrl_mix_snap_bypass <= rx_buf[8][1];
                                    ctrl_dsp_snap_bypass <= rx_buf[8][1];
                                    if (rx_buf[8][2]) begin
                                        ctrl_mix_snap_now     <= 1'b1;
                                        ctrl_dsp_snap_now     <= 1'b1;
                                        ctrl_dsp_clear_states <= 1'b1;
                                        frames_mixed          <= 32'd0;
                                    end
                                    if (rx_buf[8][3]) begin
                                        clip_count_l <= 32'd0;
                                        clip_count_r <= 32'd0;
                                        clip_latched <= 1'b0;
                                    end
                                    if (rx_buf[8][4]) begin
                                        crc_err_cnt          <= 32'd0;
                                        uart_framing_err_cnt <= 32'd0;
                                        fifo_overflow_cnt    <= 32'd0;
                                        err_latched          <= 1'b0;
                                    end
                                    tx_cmd    <= 8'h82;
                                    tx_len    <= 8'd2;
                                    tx_buf[0] <= 8'h00;
                                    tx_buf[1] <= rx_buf[8] & 8'h1F;
                                    state     <= ST_APPLY_CTRL;
                                end
                            end

                            8'h03: begin // CMD_MIX_CHUNK
                                if ((rx_len[2:0] != 3'b000) || (rx_len < 8'd8) || (rx_len > MAX_PAYLOAD)) begin
                                    tx_cmd <= 8'hFE; tx_len <= 8'd2; tx_buf[0] <= 8'h02; tx_buf[1] <= rx_cmd; state <= ST_TX;
                                end else begin
                                    mix_num_frames <= rx_len[6:3];
                                    mix_in_idx     <= 4'd0;
                                    mix_out_idx    <= 4'd0;
                                    tx_cmd         <= 8'h83;
                                    tx_len         <= {1'b0, rx_len[7:1]};
                                    state          <= ST_MIX;
                                end
                            end

                            8'h04: begin // CMD_GET_TELEMETRY
                                if (rx_len != 8'd0) begin
                                    tx_cmd <= 8'hFE; tx_len <= 8'd2; tx_buf[0] <= 8'h02; tx_buf[1] <= rx_cmd; state <= ST_TX;
                                end else begin
                                    tx_cmd     <= 8'h84; tx_len <= 8'd24;
                                    tx_buf[0]  <= clip_count_l[7:0];
                                    tx_buf[1]  <= clip_count_l[15:8];
                                    tx_buf[2]  <= clip_count_l[23:16];
                                    tx_buf[3]  <= clip_count_l[31:24];
                                    tx_buf[4]  <= clip_count_r[7:0];
                                    tx_buf[5]  <= clip_count_r[15:8];
                                    tx_buf[6]  <= clip_count_r[23:16];
                                    tx_buf[7]  <= clip_count_r[31:24];
                                    tx_buf[8]  <= frames_mixed[7:0];
                                    tx_buf[9]  <= frames_mixed[15:8];
                                    tx_buf[10] <= frames_mixed[23:16];
                                    tx_buf[11] <= frames_mixed[31:24];
                                    tx_buf[12] <= crc_err_cnt[7:0];
                                    tx_buf[13] <= crc_err_cnt[15:8];
                                    tx_buf[14] <= crc_err_cnt[23:16];
                                    tx_buf[15] <= crc_err_cnt[31:24];
                                    tx_buf[16] <= uart_framing_err_cnt[7:0];
                                    tx_buf[17] <= uart_framing_err_cnt[15:8];
                                    tx_buf[18] <= uart_framing_err_cnt[23:16];
                                    tx_buf[19] <= uart_framing_err_cnt[31:24];
                                    tx_buf[20] <= fifo_overflow_cnt[7:0];
                                    tx_buf[21] <= fifo_overflow_cnt[15:8];
                                    tx_buf[22] <= fifo_overflow_cnt[23:16];
                                    tx_buf[23] <= fifo_overflow_cnt[31:24];
                                    state      <= ST_TX;
                                end
                            end

                            8'h05: begin // CMD_SET_DECK_DSP (10 bytes)
                                if (rx_len != 8'd10) begin
                                    tx_cmd <= 8'hFE; tx_len <= 8'd2; tx_buf[0] <= 8'h02; tx_buf[1] <= rx_cmd; state <= ST_TX;
                                end else begin
                                    if (rx_buf[0][0]) begin
                                        a_eq_low    <= {rx_buf[2], rx_buf[1]};
                                        a_eq_mid    <= {rx_buf[4], rx_buf[3]};
                                        a_eq_high   <= {rx_buf[6], rx_buf[5]};
                                        a_fpos      <= rx_buf[7][5:0];
                                        a_fres      <= rx_buf[8][1:0];
                                        a_bass_kill <= rx_buf[9][0];
                                        a_eq_bypass <= rx_buf[9][1];
                                    end
                                    if (rx_buf[0][1]) begin
                                        b_eq_low    <= {rx_buf[2], rx_buf[1]};
                                        b_eq_mid    <= {rx_buf[4], rx_buf[3]};
                                        b_eq_high   <= {rx_buf[6], rx_buf[5]};
                                        b_fpos      <= rx_buf[7][5:0];
                                        b_fres      <= rx_buf[8][1:0];
                                        b_bass_kill <= rx_buf[9][0];
                                        b_eq_bypass <= rx_buf[9][1];
                                    end
                                    if (rx_buf[9][2]) begin
                                        ctrl_dsp_snap_bypass <= rx_buf[9][2];
                                    end
                                    if (rx_buf[9][3]) begin
                                        ctrl_dsp_snap_now <= 1'b1;
                                    end
                                    if (rx_buf[9][4]) begin
                                        ctrl_dsp_clear_states <= 1'b1;
                                    end
                                    tx_cmd    <= 8'h85;
                                    tx_len    <= 8'd2;
                                    tx_buf[0] <= 8'h00;
                                    tx_buf[1] <= rx_buf[9] & 8'h1F;
                                    state     <= ST_APPLY_CTRL;
                                end
                            end

                            default: begin
                                tx_cmd <= 8'hFE; tx_len <= 8'd2; tx_buf[0] <= 8'h03; tx_buf[1] <= rx_cmd; state <= ST_TX;
                            end
                        endcase
                    end
                end

                ST_APPLY_CTRL: begin
                    // Wait until any 32-cycle biquad state clear has completed and smoothers settled
                    if (dsp_in_ready) begin
                        state <= ST_TX;
                    end
                end

                ST_MIX: begin
                    if (dsp_in_valid && dsp_in_ready) begin
                        mix_in_idx <= mix_in_idx + 4'd1;
                    end
                    if (dsp_out_valid && mix_in_ready) begin
                        lat_dsp_clip_l <= dsp_clip_l;
                        lat_dsp_clip_r <= dsp_clip_r;
                    end
                    if (mix_out_valid) begin
                        if (mix_tx_base <= 6'd44) begin
                            tx_buf[mix_tx_base + 6'd0] <= mix_m_l_q15[7:0];
                            tx_buf[mix_tx_base + 6'd1] <= mix_m_l_q15[15:8];
                            tx_buf[mix_tx_base + 6'd2] <= mix_m_r_q15[7:0];
                            tx_buf[mix_tx_base + 6'd3] <= mix_m_r_q15[15:8];
                        end
                        frames_mixed <= frames_mixed + 32'd1;
                        if (mix_clip_l || lat_dsp_clip_l) begin
                            clip_count_l <= clip_count_l + 32'd1;
                            clip_latched <= 1'b1;
                        end
                        if (mix_clip_r || lat_dsp_clip_r) begin
                            clip_count_r <= clip_count_r + 32'd1;
                            clip_latched <= 1'b1;
                        end
                        if (mix_out_idx == (mix_num_frames - 4'd1)) begin
                            state <= ST_TX;
                        end else begin
                            mix_out_idx <= mix_out_idx + 4'd1;
                        end
                    end
                end

                ST_TX: begin
                    if (!tx_fifo_full) begin
                        if (tx_idx == (tx_len + 8'd7)) state <= ST_SYNC0;
                        else tx_idx <= tx_idx + 8'd1;
                    end
                end

                default: state <= ST_SYNC0;
            endcase
        end
    end
endmodule
