// TangDeck Phase 3C Top-Level: Hardened 72 MHz Dual-Deck 3-Band EQ + Bass Kill + Filter + Mixer
// Autonomous 48.000 kHz / Full-Rate Hardware Stress Engine + Performance Counters + CRC-32 Digest
// Target: Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7) @ 72.000 MHz
`timescale 1ns/1ps

module tangdeck_phase3c_stress_top #(
    parameter int unsigned SIM_FAST_POR   = 0,
    parameter int unsigned SIM_RX_TIMEOUT = 0
) (
    input  logic       clk_27m,
    input  logic       uart_rx,
    output logic       uart_tx,
    input  logic       btn_s1,
    input  logic       btn_s2,
    output logic [5:0] led_n
);
    localparam int unsigned CLK_FREQ_HZ    = 72_000_000;
    localparam logic [15:0] UART_BIT_TICKS = 16'd24; // 3,000,000 baud @ 72.000 MHz
    localparam int unsigned RX_TIMEOUT_EFF = (SIM_RX_TIMEOUT > 0) ? SIM_RX_TIMEOUT : 720_000;
    localparam logic [25:0] HB_HALF_M1     = 26'd35_999_999;
    localparam logic [21:0] STRETCH_CYCLES = 22'd2_880_000;
    localparam logic [15:0] POR_TERM_COUNT = (SIM_FAST_POR != 0) ? 16'd15 : 16'hFFFF;
    localparam logic [19:0] S2_HOLD_TERM   = (SIM_FAST_POR != 0) ? 20'd16 : 20'd540_000;

    localparam logic [31:0] HW_ID_CONST    = 32'h54443343; // "TD3C"
    localparam logic [7:0]  PROTO_VER      = 8'h03;
    localparam int unsigned FRAME_BUDGET   = CLK_FREQ_HZ / 48_000;

    logic clk_sys;
    logic pll_lock;

`ifdef SIM_BYPASS_PLL
    assign clk_sys  = clk_27m;
    assign pll_lock = 1'b1;
`else
    logic clkoutp_unused, clkoutd_unused, clkoutd3_unused;
    rPLL #(
        .FCLKIN         ("27"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (2),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (7),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (8),
        .PSDA_SEL       ("0000"),
        .DYN_DA_EN      ("false"),
        .DUTYDA_SEL     ("1000"),
        .CLKOUT_FT_DIR  (1'b1),
        .CLKOUTP_FT_DIR (1'b1),
        .CLKOUT_DLY_STEP(0),
        .CLKOUTP_DLY_STEP(0),
        .CLKFB_SEL      ("internal"),
        .CLKOUT_BYPASS  ("false"),
        .CLKOUTP_BYPASS ("false"),
        .CLKOUTD_BYPASS ("false"),
        .DYN_SDIV_SEL   (2),
        .CLKOUTD_SRC    ("CLKOUT"),
        .CLKOUTD3_SRC   ("CLKOUT"),
        .DEVICE         ("GW2A-18C")
    ) u_rpll (
        .CLKOUT   (clk_sys),
        .LOCK     (pll_lock),
        .CLKOUTP  (clkoutp_unused),
        .CLKOUTD  (clkoutd_unused),
        .CLKOUTD3 (clkoutd3_unused),
        .RESET    (1'b0),
        .RESET_P  (1'b0),
        .CLKIN    (clk_27m),
        .CLKFB    (1'b0),
        .FBDSEL   (6'b000000),
        .IDSEL    (6'b000000),
        .ODSEL    (6'b000000),
        .PSDA     (4'b0000),
        .DUTYDA   (4'b0000),
        .FDLY     (4'b0000)
    );
`endif

    /* verilator lint_off PROCASSINIT */
    logic [15:0] por_cnt = 16'd0;
    logic        por_done = 1'b0;
    logic        s2_sync1 = 1'b0;
    logic        s2_sync2 = 1'b0;
    logic [19:0] s2_hold_cnt = 20'd0;
    logic        soft_rst_req = 1'b0;
    /* verilator lint_on PROCASSINIT */

    always_ff @(posedge clk_27m) begin
        if (por_cnt < POR_TERM_COUNT) begin
            por_cnt  <= por_cnt + 16'd1;
            por_done <= 1'b0;
        end else begin
            por_done <= 1'b1;
        end

        s2_sync1 <= btn_s2;
        s2_sync2 <= s2_sync1;
        if (s2_sync2) begin
            if (s2_hold_cnt < S2_HOLD_TERM) begin
                s2_hold_cnt  <= s2_hold_cnt + 20'd1;
                soft_rst_req <= 1'b0;
            end else begin
                soft_rst_req <= 1'b1;
            end
        end else begin
            s2_hold_cnt  <= 20'd0;
            soft_rst_req <= 1'b0;
        end
    end

    logic rst_sync_n;
    reset_sync #(.STAGES(3)) u_rst_sync (
        .clk        (clk_sys),
        .async_rst_n(por_done && pll_lock && !soft_rst_req),
        .rst_sync_n (rst_sync_n)
    );

    // UART + FIFOs
    logic [7:0] uart_rx_data;
    logic       uart_rx_valid, uart_framing_err, uart_rx_busy_unused;
    logic [7:0] uart_tx_data;
    logic       uart_tx_valid, uart_tx_ready, uart_tx_busy_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    uart_rx u_uart_rx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (UART_BIT_TICKS),
        .rx_pin        (uart_rx),
        .rx_data       (uart_rx_data),
        .rx_valid      (uart_rx_valid),
        .framing_err   (uart_framing_err),
        .rx_busy       (uart_rx_busy_unused)
    );

    uart_tx u_uart_tx (
        .clk           (clk_sys),
        .rst_n         (rst_sync_n),
        .cfg_bit_ticks (UART_BIT_TICKS),
        .tx_data       (uart_tx_data),
        .tx_valid      (uart_tx_valid),
        .tx_ready      (uart_tx_ready),
        .tx_busy       (uart_tx_busy_unused),
        .tx_pin        (uart_tx)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic       rx_fifo_full_unused, rx_fifo_empty, rx_fifo_rd_en, rx_fifo_overflow;
    logic [7:0] rx_fifo_rd_data;
    logic [8:0] rx_fifo_count_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(8)) u_rx_fifo (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .wr_en          (uart_rx_valid),
        .wr_data        (uart_rx_data),
        .full           (rx_fifo_full_unused),
        .rd_en          (rx_fifo_rd_en),
        .rd_data        (rx_fifo_rd_data),
        .empty          (rx_fifo_empty),
        .count          (rx_fifo_count_unused),
        .overflow_pulse (rx_fifo_overflow)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic       tx_fifo_wr_en, tx_fifo_full, tx_fifo_rd_en, tx_fifo_empty, tx_fifo_overflow;
    logic [7:0] tx_fifo_wr_data, tx_fifo_rd_data;
    logic [8:0] tx_fifo_count_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(.DATA_WIDTH(8), .ADDR_BITS(8)) u_tx_fifo (
        .clk            (clk_sys),
        .rst_n          (rst_sync_n),
        .wr_en          (tx_fifo_wr_en),
        .wr_data        (tx_fifo_wr_data),
        .full           (tx_fifo_full),
        .rd_en          (tx_fifo_rd_en),
        .rd_data        (tx_fifo_rd_data),
        .empty          (tx_fifo_empty),
        .count          (tx_fifo_count_unused),
        .overflow_pulse (tx_fifo_overflow)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic tx_rd_pending;
    assign tx_fifo_rd_en = !tx_fifo_empty && !tx_rd_pending;
    assign uart_tx_valid = tx_rd_pending;
    assign uart_tx_data  = tx_fifo_rd_data;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            tx_rd_pending <= 1'b0;
        end else begin
            if (tx_rd_pending && uart_tx_ready) tx_rd_pending <= 1'b0;
            else if (tx_fifo_rd_en) tx_rd_pending <= 1'b1;
        end
    end

    // Deterministic Stimulus -> Full Phase 3B DSP Pipeline -> Mixer Core -> Perf Counters
    logic        run_clear_pulse, run_arm, run_snap1, run_snap2, run_active, run_done, burst_mode;
    logic [31:0] target_frames, frames_sent;
    logic [10:0] tick_div;
    logic        tick_48k;
    logic        dsp_in_valid, dsp_in_ready, dsp_in_accept;
    logic        dsp_snap_now;

    logic signed [15:0] st_a_l, st_a_r, st_b_l, st_b_r;
    logic [15:0]        st_a_low, st_a_mid, st_a_high;
    logic [5:0]         st_a_fpos;
    logic [1:0]         st_a_fres;
    logic               st_a_bk, st_a_byp;
    logic [15:0]        st_b_low, st_b_mid, st_b_high;
    logic [5:0]         st_b_fpos;
    logic [1:0]         st_b_fres;
    logic               st_b_bk, st_b_byp;
    logic [15:0]        st_ga, st_gb, st_gm, st_xf;
    logic               st_xf_lin;

    assign dsp_in_accept = dsp_in_valid && dsp_in_ready;
    assign tick_48k      = run_active && !burst_mode && (frames_sent < target_frames) && (tick_div == 11'd0);
    assign dsp_in_valid  = run_active && (frames_sent < target_frames) && (burst_mode || (tick_div == 11'd0));

    phase3c_stim_gen u_stim (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .run_clear         (run_clear_pulse),
        .step_en           (dsp_in_accept),
        .deck_a_l_q15      (st_a_l),
        .deck_a_r_q15      (st_a_r),
        .deck_b_l_q15      (st_b_l),
        .deck_b_r_q15      (st_b_r),
        .a_eq_low_uq15     (st_a_low),
        .a_eq_mid_uq15     (st_a_mid),
        .a_eq_high_uq15    (st_a_high),
        .a_filter_pos      (st_a_fpos),
        .a_filter_res      (st_a_fres),
        .a_bass_kill       (st_a_bk),
        .a_eq_bypass       (st_a_byp),
        .b_eq_low_uq15     (st_b_low),
        .b_eq_mid_uq15     (st_b_mid),
        .b_eq_high_uq15    (st_b_high),
        .b_filter_pos      (st_b_fpos),
        .b_filter_res      (st_b_fres),
        .b_bass_kill       (st_b_bk),
        .b_eq_bypass       (st_b_byp),
        .ctrl_gain_a_uq15  (st_ga),
        .ctrl_gain_b_uq15  (st_gb),
        .ctrl_master_uq15  (st_gm),
        .ctrl_xfade_uq0_16 (st_xf),
        .ctrl_xfade_linear (st_xf_lin)
    );

    logic               dsp_out_valid, mix_in_ready;
    logic signed [15:0] eq_a_l, eq_a_r, eq_b_l, eq_b_r;
    logic               dsp_clip_l, dsp_clip_r;

    dj_eq_filter_core #(.SMOOTHER_SHIFT_K(6)) u_eq_filter (
        .clk              (clk_sys),
        .rst_n            (rst_sync_n),
        .in_valid         (dsp_in_valid),
        .in_ready         (dsp_in_ready),
        .snap_smoothers   (1'b0),
        .ctrl_snap_now    (dsp_snap_now),
        .clear_states     (run_clear_pulse),
        .deck_a_l_in_q15  (st_a_l),
        .deck_a_r_in_q15  (st_a_r),
        .deck_b_l_in_q15  (st_b_l),
        .deck_b_r_in_q15  (st_b_r),
        .a_eq_low_uq15    (st_a_low),
        .a_eq_mid_uq15    (st_a_mid),
        .a_eq_high_uq15   (st_a_high),
        .a_filter_pos     (st_a_fpos),
        .a_filter_res     (st_a_fres),
        .a_bass_kill      (st_a_bk),
        .a_eq_bypass      (st_a_byp),
        .b_eq_low_uq15    (st_b_low),
        .b_eq_mid_uq15    (st_b_mid),
        .b_eq_high_uq15   (st_b_high),
        .b_filter_pos     (st_b_fpos),
        .b_filter_res     (st_b_fres),
        .b_bass_kill      (st_b_bk),
        .b_eq_bypass      (st_b_byp),
        .out_valid        (dsp_out_valid),
        .out_ready        (mix_in_ready),
        .deck_a_l_out_q15 (eq_a_l),
        .deck_a_r_out_q15 (eq_a_r),
        .deck_b_l_out_q15 (eq_b_l),
        .deck_b_r_out_q15 (eq_b_r),
        .clip_l           (dsp_clip_l),
        .clip_r           (dsp_clip_r)
    );

    // Align mixer controls & EQ clip flags to exact frame traveling through pipeline
    logic        lat_xf_lin, lat_dsp_clip_l, lat_dsp_clip_r;
    logic [15:0] lat_ga, lat_gb, lat_gm, lat_xf;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            lat_xf_lin     <= 1'b0;
            lat_ga         <= 16'h8000;
            lat_gb         <= 16'h8000;
            lat_gm         <= 16'h8000;
            lat_xf         <= 16'h0000;
            lat_dsp_clip_l <= 1'b0;
            lat_dsp_clip_r <= 1'b0;
        end else begin
            if (dsp_snap_now || dsp_in_accept) begin
                lat_xf_lin <= st_xf_lin;
                lat_ga     <= st_ga;
                lat_gb     <= st_gb;
                lat_gm     <= st_gm;
                lat_xf     <= st_xf;
            end
            if (run_clear_pulse) begin
                lat_dsp_clip_l <= 1'b0;
                lat_dsp_clip_r <= 1'b0;
            end else if (dsp_out_valid && mix_in_ready) begin
                lat_dsp_clip_l <= dsp_clip_l;
                lat_dsp_clip_r <= dsp_clip_r;
            end
        end
    end

    logic               mix_out_valid, mix_clip_l, mix_clip_r;
    logic signed [15:0] mix_m_l_q15, mix_m_r_q15;
    logic signed [23:0] unused_l23, unused_r23;

    /* verilator lint_off PINCONNECTEMPTY */
    mixer_core #(.SMOOTHER_SHIFT_K(6)) u_mix (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .in_valid          (dsp_out_valid),
        .in_ready          (mix_in_ready),
        .snap_smoothers    (1'b0),
        .ctrl_snap_now     (dsp_snap_now),
        .deck_a_l_q15      (eq_a_l),
        .deck_a_r_q15      (eq_a_r),
        .deck_b_l_q15      (eq_b_l),
        .deck_b_r_q15      (eq_b_r),
        .ctrl_gain_a_uq15  (lat_ga),
        .ctrl_gain_b_uq15  (lat_gb),
        .ctrl_master_uq15  (lat_gm),
        .ctrl_xfade_uq0_16 (lat_xf),
        .ctrl_xfade_linear (lat_xf_lin),
        .out_valid         (mix_out_valid),
        .out_ready         (1'b1),
        .master_l_q15      (mix_m_l_q15),
        .master_r_q15      (mix_m_r_q15),
        .master_l_q23      (unused_l23),
        .master_r_q23      (unused_r23),
        .clip_l            (mix_clip_l),
        .clip_r            (mix_clip_r)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    logic        crc_busy;
    logic [31:0] frame_count, missed_deadlines;
    logic [15:0] cur_lat_cycles, min_lat_cycles, max_lat_cycles, min_ii_cycles, max_ii_cycles;
    logic [63:0] total_busy_cycles, total_idle_cycles;
    logic [31:0] clip_count_l, clip_count_r, out_crc32;

    dsp_perf_counters u_perf (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .run_clear         (run_clear_pulse),
        .run_active        (run_active && (frame_count < target_frames)),
        .tick_48k          (tick_48k),
        .in_accept         (dsp_in_accept),
        .in_ready_now      (dsp_in_ready),
        .out_fire          (mix_out_valid),
        .out_l_q15         (mix_m_l_q15),
        .out_r_q15         (mix_m_r_q15),
        .clip_l_evt        (mix_clip_l || lat_dsp_clip_l),
        .clip_r_evt        (mix_clip_r || lat_dsp_clip_r),
        .crc_busy          (crc_busy),
        .frame_count       (frame_count),
        .missed_deadlines  (missed_deadlines),
        .cur_lat_cycles    (cur_lat_cycles),
        .min_lat_cycles    (min_lat_cycles),
        .max_lat_cycles    (max_lat_cycles),
        .min_ii_cycles     (min_ii_cycles),
        .max_ii_cycles     (max_ii_cycles),
        .total_busy_cycles (total_busy_cycles),
        .total_idle_cycles (total_idle_cycles),
        .clip_count_l      (clip_count_l),
        .clip_count_r      (clip_count_r),
        .out_crc32         (out_crc32)
    );

    // UART Protocol v3 Parser & Responder (strictly <= 64-byte wire frames)
    typedef enum logic [3:0] {
        ST_SYNC0   = 4'd0,
        ST_SYNC1   = 4'd1,
        ST_VER     = 4'd2,
        ST_CMD     = 4'd3,
        ST_SEQ     = 4'd4,
        ST_LEN     = 4'd5,
        ST_PAYLOAD = 4'd6,
        ST_CRC_HI  = 4'd7,
        ST_CRC_LO  = 4'd8,
        ST_CHECK   = 4'd9,
        ST_EXEC    = 4'd10,
        ST_TX      = 4'd11
    } proto_state_t;

    proto_state_t pstate;
    logic         rx_fetch_pending;
    logic         in_rx_state, rx_byte_valid;
    assign in_rx_state   = (pstate <= ST_CRC_LO);
    assign rx_fifo_rd_en = in_rx_state && !rx_fifo_empty && !rx_fetch_pending;
    assign rx_byte_valid = rx_fetch_pending;

    logic [7:0] rx_buf [0:15];
    logic [7:0] tx_buf [0:47];
    logic [7:0] rx_ver, rx_cmd, rx_seq, rx_len;
    logic [3:0] rx_pay_idx;
    logic [7:0] rx_crc_hi, rx_crc_lo;
    logic [7:0] tx_cmd, tx_len, tx_idx;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [7:0] tx_pay_off;
    /* verilator lint_on UNUSEDSIGNAL */
    assign tx_pay_off = tx_idx - 8'd6;
    logic [7:0] uart_err_cnt;
    logic [31:0] rx_timeout_cnt;

    logic        crc_clr, crc_en;
    logic [7:0]  crc_data_in;
    logic [15:0] crc_out, crc_next_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    crc16_ccitt u_crc16 (
        .clk     (clk_sys),
        .rst_n   (rst_sync_n),
        .clr     (crc_clr),
        .en      (crc_en),
        .data_in (crc_data_in),
        .crc_out (crc_out),
        .crc_next(crc_next_unused)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    always_comb begin
        tx_fifo_wr_en   = (pstate == ST_TX) && !tx_fifo_full;
        tx_fifo_wr_data = 8'h00;

        if (pstate == ST_TX) begin
            if (tx_idx == 8'd0) tx_fifo_wr_data = 8'hAA;
            else if (tx_idx == 8'd1) tx_fifo_wr_data = 8'h55;
            else if (tx_idx == 8'd2) tx_fifo_wr_data = PROTO_VER;
            else if (tx_idx == 8'd3) tx_fifo_wr_data = tx_cmd;
            else if (tx_idx == 8'd4) tx_fifo_wr_data = rx_seq;
            else if (tx_idx == 8'd5) tx_fifo_wr_data = tx_len;
            else if (tx_idx < (8'd6 + tx_len)) begin
                tx_fifo_wr_data = (tx_pay_off <= 8'd47) ? tx_buf[tx_pay_off[5:0]] : 8'h00;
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
            if (pstate == ST_VER) begin
                crc_clr     = 1'b1;
                crc_en      = 1'b1;
                crc_data_in = rx_fifo_rd_data;
            end else if ((pstate == ST_CMD) || (pstate == ST_SEQ) || (pstate == ST_LEN) || (pstate == ST_PAYLOAD)) begin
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

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            pstate           <= ST_SYNC0;
            rx_fetch_pending <= 1'b0;
            rx_ver           <= 8'd0;
            rx_cmd           <= 8'd0;
            rx_seq           <= 8'd0;
            rx_len           <= 8'd0;
            rx_pay_idx       <= 4'd0;
            rx_crc_hi        <= 8'd0;
            rx_crc_lo        <= 8'd0;
            tx_cmd           <= 8'd0;
            tx_len           <= 8'd0;
            tx_idx           <= 8'd0;
            uart_err_cnt     <= 8'd0;
            rx_timeout_cnt   <= 32'd0;
            run_clear_pulse  <= 1'b0;
            dsp_snap_now     <= 1'b0;
            run_arm          <= 1'b0;
            run_snap1        <= 1'b0;
            run_snap2        <= 1'b0;
            run_active       <= 1'b0;
            run_done         <= 1'b0;
            burst_mode       <= 1'b0;
            target_frames    <= 32'd0;
            frames_sent      <= 32'd0;
            tick_div         <= 11'd0;
        end else begin
            run_clear_pulse <= 1'b0;
            dsp_snap_now    <= 1'b0;
            rx_fetch_pending <= rx_fifo_rd_en;

            if ((uart_framing_err || rx_fifo_overflow || tx_fifo_overflow) && (uart_err_cnt != 8'hFF)) begin
                uart_err_cnt <= uart_err_cnt + 8'd1;
            end

            // Autonomous 48 kHz run engine sequencing (clear -> 2-cycle smoother snap to frame 0 -> active)
            if (run_arm && !run_clear_pulse) begin
                if (dsp_in_ready) begin
                    dsp_snap_now <= 1'b1;
                    run_arm      <= 1'b0;
                    run_snap1    <= 1'b1;
                end
            end else if (run_snap1) begin
                dsp_snap_now <= 1'b1;
                run_snap1    <= 1'b0;
                run_snap2    <= 1'b1;
            end else if (run_snap2) begin
                run_snap2   <= 1'b0;
                run_active  <= 1'b1;
                tick_div    <= 11'd0;
                frames_sent <= 32'd0;
            end else if (run_active) begin
                if (dsp_in_accept) begin
                    frames_sent <= frames_sent + 32'd1;
                end
                if (!burst_mode) begin
                    if (tick_div == 11'd1499) tick_div <= 11'd0;
                    else tick_div <= tick_div + 11'd1;
                end
                if ((frame_count >= target_frames) && !crc_busy) begin
                    run_active <= 1'b0;
                    run_done   <= 1'b1;
                end
            end

            // RX Timeout guard
            if (in_rx_state && (pstate != ST_SYNC0)) begin
                if (rx_byte_valid) rx_timeout_cnt <= 32'd0;
                else if (rx_timeout_cnt >= RX_TIMEOUT_EFF) begin
                    rx_timeout_cnt <= 32'd0;
                    pstate         <= ST_SYNC0;
                    if (uart_err_cnt != 8'hFF) uart_err_cnt <= uart_err_cnt + 8'd1;
                end else begin
                    rx_timeout_cnt <= rx_timeout_cnt + 32'd1;
                end
            end else begin
                rx_timeout_cnt <= 32'd0;
            end

            case (pstate)
                ST_SYNC0: begin
                    if (rx_byte_valid && (rx_fifo_rd_data == 8'hAA)) begin
                        pstate <= ST_SYNC1;
                    end
                end
                ST_SYNC1: begin
                    if (rx_byte_valid) begin
                        if (rx_fifo_rd_data == 8'h55) begin
                            pstate  <= ST_VER;
                        end else if (rx_fifo_rd_data != 8'hAA) begin
                            pstate <= ST_SYNC0;
                        end
                    end
                end
                ST_VER: begin
                    if (rx_byte_valid) begin
                        rx_ver <= rx_fifo_rd_data;
                        pstate <= ST_CMD;
                    end
                end
                ST_CMD: begin
                    if (rx_byte_valid) begin
                        rx_cmd <= rx_fifo_rd_data;
                        pstate <= ST_SEQ;
                    end
                end
                ST_SEQ: begin
                    if (rx_byte_valid) begin
                        rx_seq <= rx_fifo_rd_data;
                        pstate <= ST_LEN;
                    end
                end
                ST_LEN: begin
                    if (rx_byte_valid) begin
                        rx_len     <= rx_fifo_rd_data;
                        rx_pay_idx <= 4'd0;
                        if (rx_fifo_rd_data > 8'd16) begin
                            if (uart_err_cnt != 8'hFF) uart_err_cnt <= uart_err_cnt + 8'd1;
                            pstate <= ST_SYNC0;
                        end else if (rx_fifo_rd_data == 8'd0) begin
                            pstate <= ST_CRC_HI;
                        end else begin
                            pstate <= ST_PAYLOAD;
                        end
                    end
                end
                ST_PAYLOAD: begin
                    if (rx_byte_valid) begin
                        rx_buf[rx_pay_idx] <= rx_fifo_rd_data;
                        if ({4'd0, rx_pay_idx} + 8'd1 >= rx_len) begin
                            pstate <= ST_CRC_HI;
                        end else begin
                            rx_pay_idx <= rx_pay_idx + 4'd1;
                        end
                    end
                end
                ST_CRC_HI: begin
                    if (rx_byte_valid) begin
                        rx_crc_hi <= rx_fifo_rd_data;
                        pstate    <= ST_CRC_LO;
                    end
                end
                ST_CRC_LO: begin
                    if (rx_byte_valid) begin
                        rx_crc_lo <= rx_fifo_rd_data;
                        pstate    <= ST_CHECK;
                    end
                end
                ST_CHECK: begin
                    if (crc_out != {rx_crc_hi, rx_crc_lo}) begin
                        if (uart_err_cnt != 8'hFF) uart_err_cnt <= uart_err_cnt + 8'd1;
                        tx_cmd    <= 8'hFF;
                        tx_len    <= 8'd2;
                        tx_buf[0] <= 8'h01;
                        tx_buf[1] <= rx_cmd;
                        tx_idx    <= 8'd0;
                        pstate    <= ST_TX;
                    end else if (rx_ver != PROTO_VER) begin
                        tx_cmd    <= 8'hFF;
                        tx_len    <= 8'd2;
                        tx_buf[0] <= 8'h02;
                        tx_buf[1] <= rx_ver;
                        tx_idx    <= 8'd0;
                        pstate    <= ST_TX;
                    end else begin
                        pstate <= ST_EXEC;
                    end
                end
                ST_EXEC: begin
                    tx_idx  <= 8'd0;
                    case (rx_cmd)
                        8'h01: begin // PING -> 8 B payload (16 B wire)
                            tx_cmd    <= 8'h81;
                            tx_len    <= 8'd8;
                            tx_buf[0] <= HW_ID_CONST[31:24];
                            tx_buf[1] <= HW_ID_CONST[23:16];
                            tx_buf[2] <= HW_ID_CONST[15:8];
                            tx_buf[3] <= HW_ID_CONST[7:0];
                            tx_buf[4] <= PROTO_VER;
                            tx_buf[5] <= 8'd72;
                            tx_buf[6] <= FRAME_BUDGET[7:0];
                            tx_buf[7] <= FRAME_BUDGET[15:8];
                            pstate    <= ST_TX;
                        end
                        8'h02: begin // START_RUN
                            if (rx_len == 8'd5) begin
                                target_frames   <= {rx_buf[3], rx_buf[2], rx_buf[1], rx_buf[0]};
                                burst_mode      <= rx_buf[4][0];
                                run_clear_pulse <= 1'b1;
                                run_arm         <= 1'b1;
                                run_snap1       <= 1'b0;
                                run_snap2       <= 1'b0;
                                run_active      <= 1'b0;
                                run_done        <= 1'b0;
                                tx_cmd          <= 8'h82;
                                tx_len          <= 8'd4;
                                tx_buf[0]       <= rx_buf[0];
                                tx_buf[1]       <= rx_buf[1];
                                tx_buf[2]       <= rx_buf[2];
                                tx_buf[3]       <= rx_buf[3];
                                pstate          <= ST_TX;
                            end else begin
                                tx_cmd    <= 8'hFF;
                                tx_len    <= 8'd2;
                                tx_buf[0] <= 8'h04;
                                tx_buf[1] <= rx_cmd;
                                pstate    <= ST_TX;
                            end
                        end
                        8'h03: begin // STOP_RUN
                            run_arm    <= 1'b0;
                            run_snap1  <= 1'b0;
                            run_snap2  <= 1'b0;
                            run_active <= 1'b0;
                            tx_cmd     <= 8'h83;
                            tx_len     <= 8'd1;
                            tx_buf[0]  <= 8'd0;
                            pstate     <= ST_TX;
                        end
                        8'h04: begin // POLL_STATUS -> 48 B payload (56 B wire <= 64 B)
                            tx_cmd     <= 8'h84;
                            tx_len     <= 8'd48;
                            tx_buf[0]  <= {3'd0, crc_busy, pll_lock, burst_mode, run_done, run_active};
                            tx_buf[1]  <= uart_err_cnt;
                            tx_buf[2]  <= cur_lat_cycles[7:0];
                            tx_buf[3]  <= cur_lat_cycles[15:8];
                            tx_buf[4]  <= frame_count[7:0];
                            tx_buf[5]  <= frame_count[15:8];
                            tx_buf[6]  <= frame_count[23:16];
                            tx_buf[7]  <= frame_count[31:24];
                            tx_buf[8]  <= missed_deadlines[7:0];
                            tx_buf[9]  <= missed_deadlines[15:8];
                            tx_buf[10] <= missed_deadlines[23:16];
                            tx_buf[11] <= missed_deadlines[31:24];
                            tx_buf[12] <= min_lat_cycles[7:0];
                            tx_buf[13] <= min_lat_cycles[15:8];
                            tx_buf[14] <= max_lat_cycles[7:0];
                            tx_buf[15] <= max_lat_cycles[15:8];
                            tx_buf[16] <= min_ii_cycles[7:0];
                            tx_buf[17] <= min_ii_cycles[15:8];
                            tx_buf[18] <= max_ii_cycles[7:0];
                            tx_buf[19] <= max_ii_cycles[15:8];
                            tx_buf[20] <= total_busy_cycles[7:0];
                            tx_buf[21] <= total_busy_cycles[15:8];
                            tx_buf[22] <= total_busy_cycles[23:16];
                            tx_buf[23] <= total_busy_cycles[31:24];
                            tx_buf[24] <= total_busy_cycles[39:32];
                            tx_buf[25] <= total_busy_cycles[47:40];
                            tx_buf[26] <= total_busy_cycles[55:48];
                            tx_buf[27] <= total_busy_cycles[63:56];
                            tx_buf[28] <= total_idle_cycles[7:0];
                            tx_buf[29] <= total_idle_cycles[15:8];
                            tx_buf[30] <= total_idle_cycles[23:16];
                            tx_buf[31] <= total_idle_cycles[31:24];
                            tx_buf[32] <= total_idle_cycles[39:32];
                            tx_buf[33] <= total_idle_cycles[47:40];
                            tx_buf[34] <= total_idle_cycles[55:48];
                            tx_buf[35] <= total_idle_cycles[63:56];
                            tx_buf[36] <= clip_count_l[7:0];
                            tx_buf[37] <= clip_count_l[15:8];
                            tx_buf[38] <= clip_count_l[23:16];
                            tx_buf[39] <= clip_count_l[31:24];
                            tx_buf[40] <= clip_count_r[7:0];
                            tx_buf[41] <= clip_count_r[15:8];
                            tx_buf[42] <= clip_count_r[23:16];
                            tx_buf[43] <= clip_count_r[31:24];
                            tx_buf[44] <= out_crc32[7:0];
                            tx_buf[45] <= out_crc32[15:8];
                            tx_buf[46] <= out_crc32[23:16];
                            tx_buf[47] <= out_crc32[31:24];
                            pstate     <= ST_TX;
                        end
                        default: begin
                            tx_cmd    <= 8'hFF;
                            tx_len    <= 8'd2;
                            tx_buf[0] <= 8'h03;
                            tx_buf[1] <= rx_cmd;
                            pstate    <= ST_TX;
                        end
                    endcase
                end
                ST_TX: begin
                    if (!tx_fifo_full) begin
                        if (tx_idx >= (8'd7 + tx_len)) begin
                            pstate <= ST_SYNC0;
                        end else begin
                            tx_idx <= tx_idx + 8'd1;
                        end
                    end
                end
                default: pstate <= ST_SYNC0;
            endcase
        end
    end

    // LEDs (active-low): 0=1Hz hb, 1=UART act, 2=running, 3=missed_deadlines/err, 4=done, 5=pll_lock
    logic [25:0] hb_cnt;
    logic        hb_led;
    logic [21:0] uart_act_cnt;
    logic        uart_act_evt;
    assign uart_act_evt = uart_rx_valid || (uart_tx_valid && uart_tx_ready);

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            hb_cnt       <= 26'd0;
            hb_led       <= 1'b0;
            uart_act_cnt <= 22'd0;
        end else begin
            if (hb_cnt >= HB_HALF_M1) begin
                hb_cnt <= 26'd0;
                hb_led <= ~hb_led;
            end else begin
                hb_cnt <= hb_cnt + 26'd1;
            end
            if (uart_act_evt) uart_act_cnt <= STRETCH_CYCLES;
            else if (uart_act_cnt != 22'd0) uart_act_cnt <= uart_act_cnt - 22'd1;
        end
    end

    logic btn_clr_unused;
    assign btn_clr_unused = btn_s1;

    logic [5:0] led_on;
    assign led_on[0] = hb_led;
    assign led_on[1] = (uart_act_cnt != 22'd0);
    assign led_on[2] = run_active;
    assign led_on[3] = (missed_deadlines != 32'd0) || (uart_err_cnt != 8'd0);
    assign led_on[4] = run_done;
    assign led_on[5] = pll_lock;
    assign led_n     = ~led_on;
endmodule
