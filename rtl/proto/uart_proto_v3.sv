// UART Protocol v3 for TangDeck Phase 4 (PC-to-FPGA bulk upload, streaming readback,
// hardware CRC-32 digest, frame-synchronous DJ control staging, and event log download).
// All TX frames are <= 57 bytes on the wire for BL616 USB-CDC safety.
`timescale 1ns/1ps

module uart_proto_v3 #(
    parameter logic [7:0] PING_PHASE_BYTE = 8'h40,
    parameter logic [7:0] PING_CAP_BYTE   = 8'h00
) (
    input  logic        clk,
    input  logic        rst_n,

    // UART RX byte stream & TX FIFO/port interface
    input  logic        rx_valid,
    input  logic [7:0]  rx_data,
    output logic        tx_fifo_wr_en,
    output logic [7:0]  tx_fifo_wr_data,
    input  logic        tx_fifo_full,
    input  logic        tx_idle,

    // 48 kHz audio engine synchronization
    input  logic        tick_48k,
    input  logic        audio_busy,
    output logic        frame_start,
    output logic        snap_all_now,

    // Live Mixer & EQ/Filter control outputs (latched synchronously before frame_start)
    output logic [15:0] ctrl_gain_a,
    output logic [15:0] ctrl_gain_b,
    output logic [15:0] ctrl_master_gain,
    output logic [15:0] ctrl_xfade_pos,
    output logic        ctrl_xfade_linear,
    output logic        mixer_snap_pend,

    output logic [15:0] a_eq_low,
    output logic [15:0] a_eq_mid,
    output logic [15:0] a_eq_high,
    output logic [5:0]  a_filter_pos,
    output logic [1:0]  a_filter_res,
    output logic        a_bass_kill,
    output logic        a_eq_bypass,
    output logic        a_dsp_snap_pend,
    output logic        a_dsp_clear_pend,

    output logic [15:0] b_eq_low,
    output logic [15:0] b_eq_mid,
    output logic [15:0] b_eq_high,
    output logic [5:0]  b_filter_pos,
    output logic [1:0]  b_filter_res,
    output logic        b_bass_kill,
    output logic        b_eq_bypass,
    output logic        b_dsp_snap_pend,
    output logic        b_dsp_clear_pend,

    output logic        clear_dsp_pends, // pulses after mixer/eq accepts frame

    // Deck Engine Command & Telemetry interface
    output logic        deck_cmd_valid,
    output logic        deck_cmd_id,
    output logic [7:0]  deck_cmd_op,
    output logic [7:0]  deck_cmd_arg0,
    output logic [31:0] deck_cmd_w2,
    output logic [31:0] deck_cmd_w3,

    input  logic        a_playing,
    input  logic        a_loop_en,
    input  logic [21:0] a_pos,
    input  logic [31:0] a_speed_target,
    input  logic [31:0] a_speed_cur,
    input  logic [21:0] a_cue_pos,
    input  logic [21:0] a_loop_start,
    input  logic [21:0] a_loop_end,
    input  logic [20:0] a_slot_base,
    input  logic [21:0] a_slot_len,

    input  logic        b_playing,
    input  logic        b_loop_en,
    input  logic [21:0] b_pos,
    input  logic [31:0] b_speed_target,
    input  logic [31:0] b_speed_cur,
    input  logic [21:0] b_cue_pos,
    input  logic [21:0] b_loop_start,
    input  logic [21:0] b_loop_end,
    input  logic [20:0] b_slot_base,
    input  logic [21:0] b_slot_len,

    // Mix Recorder control & status
    output logic [20:0] rec_cfg_base_addr,
    output logic [21:0] rec_cfg_max_frames,
    output logic        rec_arm_pulse,
    output logic        rec_start_pulse,
    output logic        rec_stop_pulse,

    input  logic        rec_armed,
    input  logic        rec_active,
    input  logic        rec_flushing,
    input  logic        rec_done,
    input  logic [31:0] rec_frames,
    input  logic [31:0] rec_crc32,
    input  logic [15:0] rec_ovf_cnt,

    // Hardware Event Logger interface
    output logic        ev_clear,
    output logic        ev_wr_en,
    output logic [127:0] ev_wr_data,
    output logic [9:0]  ev_rd_addr,
    input  logic [127:0] ev_rd_data,
    input  logic [10:0] ev_count,
    input  logic [15:0] ev_overflow_cnt,

    // SDRAM Arbiter Port 0 host bypass
    input  logic        sdram_init_done,
    output logic        p0_req_valid,
    input  logic        p0_req_ready,
    output logic        p0_req_we,
    output logic [20:0] p0_req_addr,
    output logic [6:0]  p0_req_len,
    input  logic        p0_wdata_ack,
    output logic [31:0] p0_wdata,
    output logic [3:0]  p0_wdqm,
    input  logic        p0_rdata_valid,
    input  logic [31:0] p0_rdata,
    input  logic        p0_burst_done,

    // Health / perf telemetry
    input  logic [15:0] p1_fifo_err_cnt,
    input  logic [15:0] p2_fifo_err_cnt,
    input  logic [15:0] p3_fifo_err_cnt,
    input  logic [15:0] underrun_cnt_a,
    input  logic [15:0] underrun_cnt_b,
    input  logic [31:0] clip_cnt_total,
    input  logic [31:0] max_cyc_in_frame,

    // Phase 5A / 6 Audio Config, Soft-Limiter, VU Meters & 256-pt FFT Spectrum
    output logic        cfg_i2s_enable,
    output logic        cfg_i2s_mute,
    output logic        cfg_i2s_swap_bck_data,
    output logic        cfg_i2s_test_tone,
    output logic        cfg_audio_pace_mode,
    output logic        cfg_limiter_enable,
    output logic        cfg_clear_i2s_err_pulse,

    input  logic        pll2_lock,
    input  logic [15:0] i2s_underrun_cnt,
    input  logic [15:0] i2s_overflow_cnt,
    input  logic [15:0] limiter_gr_cur_q15,

    output logic        vu_read_clear_pulse,
    input  logic [15:0] vu_peak_a_q15,
    input  logic [15:0] vu_peak_b_q15,
    input  logic [15:0] vu_peak_ml_q15,
    input  logic [15:0] vu_peak_mr_q15,
    input  logic [15:0] vu_rms_a_q15,
    input  logic [15:0] vu_rms_b_q15,
    input  logic [15:0] vu_rms_ml_q15,
    input  logic [15:0] vu_rms_mr_q15,
    input  logic [3:0]  vu_clip_flags,
    input  logic [15:0] vu_gr_min_q15,

    output logic [4:0]  spec_rd_idx,
    input  logic [7:0]  spec_rd_val,
    input  logic [15:0] fft_frame_cnt,
    input  logic        fft_busy,
    input  logic        fft_valid_seen
);

    // Command opcodes
    localparam logic [7:0] CMD_PING               = 8'h01;
    localparam logic [7:0] CMD_SDRAM_WRITE_SECTOR = 8'h03;
    localparam logic [7:0] CMD_SDRAM_CRC32        = 8'h04;
    localparam logic [7:0] CMD_SDRAM_READ_WINDOW  = 8'h05;
    localparam logic [7:0] CMD_SET_CTRL           = 8'h10;
    localparam logic [7:0] CMD_SET_DECK_DSP       = 8'h11;
    localparam logic [7:0] CMD_DECK_CMD           = 8'h12;
    localparam logic [7:0] CMD_REC_CMD            = 8'h13;
    localparam logic [7:0] CMD_READ_EVENT_LOG     = 8'h14;
    localparam logic [7:0] CMD_STATUS             = 8'h15;
    localparam logic [7:0] CMD_SET_AUDIO_CFG      = 8'h16;
    localparam logic [7:0] CMD_GET_METERS         = 8'h17;
    localparam logic [7:0] CMD_GET_SPECTRUM       = 8'h18;
    localparam logic [7:0] RSP_NACK               = 8'hFF;

    localparam int MAX_RX_PAYLOAD = 4112;
    localparam logic [20:0] RX_TIMEOUT_CYC = 21'd1500000; // ~20.8 ms @ 72 MHz

    // CRC helpers
    function automatic logic [15:0] crc16_byte(input logic [15:0] crc, input logic [7:0] d);
        logic [15:0] c;
        c = crc ^ {d, 8'h00};
        for (int i = 0; i < 8; i++) begin
            c = c[15] ? ((c << 1) ^ 16'h1021) : (c << 1);
        end
        return c;
    endfunction

    function automatic logic [31:0] crc32_byte(input logic [31:0] crc, input logic [7:0] d);
        logic [31:0] c;
        c = crc ^ {24'd0, d};
        for (int i = 0; i < 8; i++) begin
            c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
        end
        return c;
    endfunction

    // 4 KiB sector RAM (1024 x 32-bit BSRAM)
    (* syn_ramstyle = "block_ram" *) logic [31:0] sector_ram [0:1023];
    logic        sec_wr_en;
    logic [9:0]  sec_wr_addr, sec_rd_addr;
    logic [31:0] sec_wr_data, sec_rd_data;

    always_ff @(posedge clk) begin
        if (sec_wr_en) begin
            sector_ram[sec_wr_addr] <= sec_wr_data;
        end
        sec_rd_data <= sector_ram[sec_rd_addr];
    end

    // Pending control command queue (16 entries x 4 32-bit words)
    localparam logic [2:0] PQ_MIXER     = 3'd0;
    localparam logic [2:0] PQ_DSP       = 3'd1;
    localparam logic [2:0] PQ_DECK      = 3'd2;
    localparam logic [2:0] PQ_REC       = 3'd3;
    localparam logic [2:0] PQ_AUDIO_CFG = 3'd4;

    logic [2:0]  pq_kind [0:15];
    logic [31:0] pq_w1   [0:15];
    logic [31:0] pq_w2   [0:15];
    logic [31:0] pq_w3   [0:15];
    logic [3:0]  pq_wr_ptr, pq_rd_ptr;
    logic [4:0]  pq_count;
    logic        pq_push, pq_pop;
    logic [2:0]  pq_push_kind;
    logic [31:0] pq_push_w1, pq_push_w2, pq_push_w3;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pq_wr_ptr <= 4'd0;
            pq_rd_ptr <= 4'd0;
            pq_count  <= 5'd0;
        end else begin
            if (pq_push && (pq_count < 5'd16)) begin
                pq_kind[pq_wr_ptr] <= pq_push_kind;
                pq_w1[pq_wr_ptr]   <= pq_push_w1;
                pq_w2[pq_wr_ptr]   <= pq_push_w2;
                pq_w3[pq_wr_ptr]   <= pq_push_w3;
                pq_wr_ptr          <= pq_wr_ptr + 4'd1;
            end
            if (pq_pop && (pq_count > 5'd0)) begin
                pq_rd_ptr <= pq_rd_ptr + 4'd1;
            end
            case ({(pq_push && (pq_count < 5'd16)), (pq_pop && (pq_count > 5'd0))})
                2'b10:   pq_count <= pq_count + 5'd1;
                2'b01:   pq_count <= pq_count - 5'd1;
                default: pq_count <= pq_count;
            endcase
        end
    end

    // =========================================================================
    // 1. Frame-Synchronous Control Drain & Hardware Event Snapshot FSM
    // =========================================================================
    typedef enum logic [2:0] {
        DR_IDLE       = 3'd0,
        DR_POP        = 3'd1,
        DR_SNAP       = 3'd2,
        DR_SETTLE     = 3'd3,
        DR_WAIT_AUDIO = 3'd4
    } dr_state_t;

    dr_state_t   dr_state;
    logic        tick_pending;
    logic [3:0]  snap_idx;
    logic [31:0] snap_f0_ev_w1, snap_f0_ev_w2, snap_f0_ev_w3;
    logic        snap_f0_wr;

    // Track applied command event to log into hw_event_logger
    logic        cmd_ev_wr;
    logic [127:0] cmd_ev_data;

    always_comb begin
        ev_wr_en   = snap_f0_wr || (cmd_ev_wr && rec_active);
        ev_wr_data = snap_f0_wr ? {snap_f0_ev_w3, snap_f0_ev_w2, snap_f0_ev_w1, 32'd0} : cmd_ev_data;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dr_state          <= DR_IDLE;
            tick_pending      <= 1'b0;
            pq_pop            <= 1'b0;
            frame_start       <= 1'b0;
            snap_all_now      <= 1'b0;
            clear_dsp_pends   <= 1'b0;
            ctrl_gain_a       <= 16'h8000;
            ctrl_gain_b       <= 16'h8000;
            ctrl_master_gain  <= 16'h8000;
            ctrl_xfade_pos    <= 16'h8000;
            ctrl_xfade_linear <= 1'b0;
            mixer_snap_pend   <= 1'b0;

            a_eq_low          <= 16'h8000;
            a_eq_mid          <= 16'h8000;
            a_eq_high         <= 16'h8000;
            a_filter_pos      <= 6'd32;
            a_filter_res      <= 2'd0;
            a_bass_kill       <= 1'b0;
            a_eq_bypass       <= 1'b0;
            a_dsp_snap_pend   <= 1'b0;
            a_dsp_clear_pend  <= 1'b0;

            b_eq_low          <= 16'h8000;
            b_eq_mid          <= 16'h8000;
            b_eq_high         <= 16'h8000;
            b_filter_pos      <= 6'd32;
            b_filter_res      <= 2'd0;
            b_bass_kill       <= 1'b0;
            b_eq_bypass       <= 1'b0;
            b_dsp_snap_pend   <= 1'b0;
            b_dsp_clear_pend  <= 1'b0;

            deck_cmd_valid    <= 1'b0;
            deck_cmd_id       <= 1'b0;
            deck_cmd_op       <= 8'd0;
            deck_cmd_arg0     <= 8'd0;
            deck_cmd_w2       <= 32'd0;
            deck_cmd_w3       <= 32'd0;

            rec_cfg_base_addr  <= 21'd960000;
            rec_cfg_max_frames <= 22'd960000;
            rec_arm_pulse      <= 1'b0;
            rec_start_pulse    <= 1'b0;
            rec_stop_pulse     <= 1'b0;
            ev_clear           <= 1'b0;

            cfg_i2s_enable          <= 1'b1;
            cfg_i2s_mute            <= 1'b0;
            cfg_i2s_swap_bck_data   <= 1'b0;
            cfg_i2s_test_tone       <= 1'b0;
            cfg_audio_pace_mode     <= 1'b0;
            cfg_limiter_enable      <= 1'b0;
            cfg_clear_i2s_err_pulse <= 1'b0;

            snap_idx          <= 4'd0;
            snap_f0_wr        <= 1'b0;
            snap_f0_ev_w1     <= 32'd0;
            snap_f0_ev_w2     <= 32'd0;
            snap_f0_ev_w3     <= 32'd0;
            cmd_ev_wr         <= 1'b0;
            cmd_ev_data       <= 128'd0;
        end else begin
            pq_pop                  <= 1'b0;
            frame_start             <= 1'b0;
            snap_all_now            <= 1'b0;
            clear_dsp_pends         <= 1'b0;
            a_dsp_clear_pend        <= 1'b0;
            b_dsp_clear_pend        <= 1'b0;
            deck_cmd_valid          <= 1'b0;
            rec_arm_pulse           <= 1'b0;
            rec_start_pulse         <= 1'b0;
            rec_stop_pulse          <= 1'b0;
            ev_clear                <= 1'b0;
            cfg_clear_i2s_err_pulse <= 1'b0;
            snap_f0_wr              <= 1'b0;
            cmd_ev_wr               <= 1'b0;

            if (tick_48k) begin
                tick_pending <= 1'b1;
            end

            case (dr_state)
                DR_IDLE: begin
                    if (tick_pending && !audio_busy) begin
                        tick_pending <= 1'b0;
                        if (pq_count != 5'd0) begin
                            dr_state <= DR_POP;
                        end else begin
                            frame_start <= 1'b1;
                            dr_state    <= DR_WAIT_AUDIO;
                        end
                    end
                end

                DR_POP: begin
                    if (pq_count == 5'd0) begin
                        dr_state <= DR_SETTLE;
                    end else begin
                        logic [2:0]  k;
                        /* verilator lint_off UNUSEDSIGNAL */
                        logic [31:0] w1;
                        /* verilator lint_on UNUSEDSIGNAL */
                        logic [31:0] w2, w3;
                        k  = pq_kind[pq_rd_ptr];
                        w1 = pq_w1[pq_rd_ptr];
                        w2 = pq_w2[pq_rd_ptr];
                        w3 = pq_w3[pq_rd_ptr];
                        pq_pop <= 1'b1;

                        case (k)
                            PQ_MIXER: begin
                                ctrl_xfade_linear <= w1[8];
                                if (w1[9]) mixer_snap_pend <= 1'b1;
                                ctrl_gain_a       <= w2[15:0];
                                ctrl_gain_b       <= w2[31:16];
                                ctrl_master_gain  <= w3[15:0];
                                ctrl_xfade_pos    <= w3[31:16];
                                cmd_ev_wr         <= 1'b1;
                                cmd_ev_data       <= {w3, w2, 8'h00, 8'h00, {6'd0, w1[9:8]}, 8'h01, rec_frames};
                            end
                            PQ_DSP: begin
                                if (!w1[16]) begin
                                    a_bass_kill   <= w1[9];
                                    a_eq_bypass   <= w1[10];
                                    if (w1[11]) a_dsp_snap_pend  <= 1'b1;
                                    if (w1[12]) a_dsp_clear_pend <= 1'b1;
                                    a_filter_pos  <= w1[29:24];
                                    a_filter_res  <= w1[31:30];
                                    a_eq_low      <= w2[15:0];
                                    a_eq_mid      <= w2[31:16];
                                    a_eq_high     <= w3[15:0];
                                end else begin
                                    b_bass_kill   <= w1[9];
                                    b_eq_bypass   <= w1[10];
                                    if (w1[11]) b_dsp_snap_pend  <= 1'b1;
                                    if (w1[12]) b_dsp_clear_pend <= 1'b1;
                                    b_filter_pos  <= w1[29:24];
                                    b_filter_res  <= w1[31:30];
                                    b_eq_low      <= w2[15:0];
                                    b_eq_mid      <= w2[31:16];
                                    b_eq_high     <= w3[15:0];
                                end
                                cmd_ev_wr   <= 1'b1;
                                cmd_ev_data <= {{16'd0, w3[15:0]}, w2, w1[31:24], {7'd0, w1[16]}, {3'd0, w1[12:8]}, 8'h02, rec_frames};
                            end
                            PQ_DECK: begin
                                deck_cmd_valid <= 1'b1;
                                deck_cmd_id    <= w1[16];
                                deck_cmd_op    <= w1[15:8];
                                deck_cmd_arg0  <= w1[31:24];
                                deck_cmd_w2    <= w2;
                                deck_cmd_w3    <= w3;
                                cmd_ev_wr      <= 1'b1;
                                cmd_ev_data    <= {w3, w2, w1[31:8], 8'h03, rec_frames};
                            end
                            PQ_REC: begin
                                case (w1[15:8])
                                    8'h01: begin // ARM
                                        if (w2 != 32'd0 || w3 != 32'd0) begin
                                            rec_cfg_base_addr  <= w2[20:0];
                                            rec_cfg_max_frames <= (w3 > 32'h00200000) ? 22'h200000 : w3[21:0];
                                        end
                                        ev_clear      <= 1'b1;
                                        rec_arm_pulse <= 1'b1;
                                    end
                                    8'h02: begin // START_REC
                                        if (rec_armed) begin
                                            rec_start_pulse  <= 1'b1;
                                            snap_all_now     <= 1'b1;
                                            mixer_snap_pend  <= 1'b1;
                                            a_dsp_snap_pend  <= 1'b1;
                                            b_dsp_snap_pend  <= 1'b1;
                                            a_dsp_clear_pend <= 1'b1;
                                            b_dsp_clear_pend <= 1'b1;
                                            snap_idx         <= 4'd0;
                                            dr_state         <= DR_SNAP;
                                        end
                                    end
                                    8'h03: begin // STOP_REC
                                        rec_stop_pulse <= 1'b1;
                                    end
                                    8'h04: begin // CFG_REC
                                        rec_cfg_base_addr  <= w2[20:0];
                                        rec_cfg_max_frames <= (w3 > 32'h00200000) ? 22'h200000 : w3[21:0];
                                    end
                                    default: begin end
                                endcase
                            end
                            PQ_AUDIO_CFG: begin
                                logic [7:0] a_flags, a_mask;
                                a_flags = w1[15:8];
                                a_mask  = (w1[23:16] == 8'h00) ? 8'hFF : w1[23:16];
                                if (a_mask[0]) cfg_i2s_enable        <= a_flags[0];
                                if (a_mask[1]) cfg_i2s_mute          <= a_flags[1];
                                if (a_mask[2]) cfg_i2s_swap_bck_data <= a_flags[2];
                                if (a_mask[3]) cfg_i2s_test_tone     <= a_flags[3];
                                if (a_mask[4]) cfg_audio_pace_mode   <= a_flags[4];
                                if (a_mask[5]) cfg_limiter_enable    <= a_flags[5];
                                if (a_mask[6] && a_flags[6]) cfg_clear_i2s_err_pulse <= 1'b1;
                                cmd_ev_wr   <= 1'b1;
                                cmd_ev_data <= {32'd0, 32'd0, 8'h00, a_mask, a_flags, 8'h04, rec_frames};
                            end
                            default: begin end
                        endcase
                    end
                end

                DR_SNAP: begin
                    // Emit initial frame=0 snapshot HwEvent128 records (one per cycle)
                    snap_f0_wr <= 1'b1;
                    case (snap_idx)
                        4'd0: begin
                            snap_f0_ev_w1 <= {8'h00, 8'h00, {6'd0, 1'b1, ctrl_xfade_linear}, 8'h01};
                            snap_f0_ev_w2 <= {ctrl_gain_b, ctrl_gain_a};
                            snap_f0_ev_w3 <= {ctrl_xfade_pos, ctrl_master_gain};
                        end
                        4'd1: begin
                            snap_f0_ev_w1 <= {{a_filter_res, a_filter_pos}, 8'd0, {3'd0, 1'b0, 1'b1, a_eq_bypass, a_bass_kill, 1'b0}, 8'h02};
                            snap_f0_ev_w2 <= {a_eq_mid, a_eq_low};
                            snap_f0_ev_w3 <= {16'd0, a_eq_high};
                        end
                        4'd2: begin
                            snap_f0_ev_w1 <= {{b_filter_res, b_filter_pos}, 8'd1, {3'd0, 1'b0, 1'b1, b_eq_bypass, b_bass_kill, 1'b1}, 8'h02};
                            snap_f0_ev_w2 <= {b_eq_mid, b_eq_low};
                            snap_f0_ev_w3 <= {16'd0, b_eq_high};
                        end
                        4'd3: begin
                            snap_f0_ev_w1 <= {8'h00, 8'd0, 8'h08, 8'h03}; // CFG_SLOT A
                            snap_f0_ev_w2 <= {11'd0, a_slot_base};
                            snap_f0_ev_w3 <= {10'd0, a_slot_len};
                        end
                        4'd4: begin
                            snap_f0_ev_w1 <= {8'h00, 8'd1, 8'h08, 8'h03}; // CFG_SLOT B
                            snap_f0_ev_w2 <= {11'd0, b_slot_base};
                            snap_f0_ev_w3 <= {10'd0, b_slot_len};
                        end
                        4'd5: begin
                            snap_f0_ev_w1 <= {8'h00, 8'd0, 8'h04, 8'h03}; // SET_CUE A
                            snap_f0_ev_w2 <= {10'd0, a_cue_pos};
                            snap_f0_ev_w3 <= 32'd0;
                        end
                        4'd6: begin
                            snap_f0_ev_w1 <= {8'h00, 8'd1, 8'h04, 8'h03}; // SET_CUE B
                            snap_f0_ev_w2 <= {10'd0, b_cue_pos};
                            snap_f0_ev_w3 <= 32'd0;
                        end
                        4'd7: begin
                            snap_f0_ev_w1 <= {{7'd0, a_loop_en}, 8'd0, 8'h06, 8'h03}; // SET_LOOP A
                            snap_f0_ev_w2 <= {10'd0, a_loop_start};
                            snap_f0_ev_w3 <= {10'd0, a_loop_end};
                        end
                        4'd8: begin
                            snap_f0_ev_w1 <= {{7'd0, b_loop_en}, 8'd1, 8'h06, 8'h03}; // SET_LOOP B
                            snap_f0_ev_w2 <= {10'd0, b_loop_start};
                            snap_f0_ev_w3 <= {10'd0, b_loop_end};
                        end
                        4'd9: begin
                            snap_f0_ev_w1 <= {8'h01, 8'd0, 8'h07, 8'h03}; // SET_SPEED A snap=1
                            snap_f0_ev_w2 <= a_speed_target;
                            snap_f0_ev_w3 <= 32'd0;
                        end
                        4'd10: begin
                            snap_f0_ev_w1 <= {8'h01, 8'd1, 8'h07, 8'h03}; // SET_SPEED B snap=1
                            snap_f0_ev_w2 <= b_speed_target;
                            snap_f0_ev_w3 <= 32'd0;
                        end
                        4'd11: begin
                            if (a_pos != 22'd0) begin
                                snap_f0_ev_w1 <= {8'h00, 8'd0, 8'h03, 8'h03}; // SEEK A
                                snap_f0_ev_w2 <= {10'd0, a_pos};
                                snap_f0_ev_w3 <= 32'd0;
                            end else begin
                                snap_f0_wr <= 1'b0;
                            end
                        end
                        4'd12: begin
                            if (b_pos != 22'd0) begin
                                snap_f0_ev_w1 <= {8'h00, 8'd1, 8'h03, 8'h03}; // SEEK B
                                snap_f0_ev_w2 <= {10'd0, b_pos};
                                snap_f0_ev_w3 <= 32'd0;
                            end else begin
                                snap_f0_wr <= 1'b0;
                            end
                        end
                        4'd13: begin
                            snap_f0_ev_w1 <= {8'h00, 8'd0, (a_playing ? 8'h01 : 8'h02), 8'h03};
                            snap_f0_ev_w2 <= 32'd0;
                            snap_f0_ev_w3 <= 32'd0;
                        end
                        4'd14: begin
                            snap_f0_ev_w1 <= {8'h00, 8'd1, (b_playing ? 8'h01 : 8'h02), 8'h03};
                            snap_f0_ev_w2 <= 32'd0;
                            snap_f0_ev_w3 <= 32'd0;
                        end
                        default: begin
                            if (cfg_limiter_enable) begin
                                snap_f0_ev_w1 <= {8'h00, 8'h20, 8'h20, 8'h04}; // EV_AUDIO_CFG limiter=1
                                snap_f0_ev_w2 <= 32'd0;
                                snap_f0_ev_w3 <= 32'd0;
                            end else begin
                                snap_f0_wr <= 1'b0;
                            end
                        end
                    endcase

                    if (snap_idx == 4'd15) begin
                        // Resume draining any remaining queued commands after START_REC
                        dr_state <= (pq_count != 5'd0) ? DR_POP : DR_SETTLE;
                    end else begin
                        snap_idx <= snap_idx + 4'd1;
                    end
                end

                DR_SETTLE: begin
                    frame_start <= 1'b1;
                    dr_state    <= DR_WAIT_AUDIO;
                end

                DR_WAIT_AUDIO: begin
                    if (!frame_start && !audio_busy) begin
                        clear_dsp_pends  <= 1'b1;
                        mixer_snap_pend  <= 1'b0;
                        a_dsp_snap_pend  <= 1'b0;
                        a_dsp_clear_pend <= 1'b0;
                        b_dsp_snap_pend  <= 1'b0;
                        b_dsp_clear_pend <= 1'b0;
                        dr_state         <= DR_IDLE;
                    end
                end

                default: dr_state <= DR_IDLE;
            endcase
        end
    end

    // =========================================================================
    // 2. UART RX Parser & Protocol Command Dispatcher + TX Responder
    // =========================================================================
    typedef enum logic [3:0] {
        RX_SYNC0   = 4'd0,
        RX_SYNC1   = 4'd1,
        RX_HDR     = 4'd2,
        RX_PAYLOAD = 4'd3,
        RX_CRC0    = 4'd4,
        RX_CRC1    = 4'd5
    } rx_state_t;

    rx_state_t rx_state;
    logic [20:0] rx_timeout;
    logic [2:0]  rx_hdr_idx;
    logic [15:0] rx_seq, rx_len;
    logic [7:0]  rx_cmd;
    logic [12:0] rx_pay_idx;
    logic [15:0] rx_crc_calc;
    logic [7:0]  rx_crc_recv_lo;
    logic [7:0]  rx_small_buf [0:15];
    logic [23:0] rx_word_acc;
    logic        rx_pkt_ready, rx_pkt_bad_crc;

    typedef enum logic [4:0] {
        EX_IDLE          = 5'd0,
        EX_SDRAM_WR_PREP = 5'd1,
        EX_SDRAM_WR_REQ  = 5'd2,
        EX_SDRAM_WR_WAIT = 5'd3,
        EX_SDRAM_RD_PREP = 5'd4,
        EX_SDRAM_RD_REQ  = 5'd5,
        EX_SDRAM_RD_WAIT = 5'd6,
        EX_CRC32_NEXT    = 5'd7,
        EX_CRC32_BYTE    = 5'd8,
        EX_STREAM_PKT    = 5'd9,
        EX_EV_READ0      = 5'd10,
        EX_EV_READ1      = 5'd11,
        EX_TX_FETCH0     = 5'd12,
        EX_TX_EMIT       = 5'd13,
        EX_TX_WAIT_DONE  = 5'd14,
        EX_STREAM_GAP    = 5'd15,
        EX_CRC32_DONE    = 5'd16,
        EX_EV_PREP       = 5'd17,
        EX_STATUS_PREP   = 5'd18,
        EX_TX_FETCH1     = 5'd19,
        EX_METERS_PREP   = 5'd20,
        EX_SPECTRUM_PREP = 5'd21,
        EX_TX_INIT       = 5'd22
    } ex_state_t;

    typedef enum logic [3:0] {
        TXK_SHORT2    = 4'd0,
        TXK_PING      = 4'd1,
        TXK_WR_RSP    = 4'd2,
        TXK_CRC32_RSP = 4'd3,
        TXK_RD_ERR    = 4'd4,
        TXK_EV_EMPTY  = 4'd5,
        TXK_STATUS    = 4'd6,
        TXK_STREAM    = 4'd7,
        TXK_EV        = 4'd8,
        TXK_METERS    = 4'd9,
        TXK_SPECTRUM  = 4'd10
    } tx_kind_t;

    (* syn_maxfan = 32 *) ex_state_t ex_state;
    ex_state_t tx_next_state;
    tx_kind_t  tx_kind;

    // Sector write / SDRAM read / CRC-32 working registers
    logic [31:0] op_addr_w;
    logic [31:0] op_rem_words;
    logic [31:0] op_cur_offset;
    logic [15:0] op_written_words;
    logic        sdram_init_done_r;
    logic [6:0]  p0_cur_burst_len, p0_next_blen_r;
    logic        op_rem_zero_r;
    logic [6:0]  p0_ack_idx;
    logic [9:0]  crc_buf_idx, crc_buf_words;
    logic [1:0]  crc_b_idx;
    logic [31:0] op_crc32_acc;
    logic        op_is_crc32;
    logic [15:0] stream_pkt_seq;
    logic [15:0] stream_gap_us;
    logic [23:0] stream_gap_cyc;

    // Event log download working registers
    logic [15:0]  ev_req_s, ev_req_n;
    logic [10:0]  ev_dl_idx, ev_dl_rem;
    logic [1:0]   ev_dl_chunk_n;

    // Direct-streaming TX descriptor & serializer (feeds u_tx_fifo directly, zero tx_buf FFs)
    logic [15:0]  tx_seq_reg, tx_pay_len;
    logic [7:0]   tx_rsp_cmd, tx_arg0, tx_arg1, tx_cur_byte;
    logic [31:0]  tx_w0, tx_w1;
    logic [5:0]   tx_idx, tx_raw_len, tx_total_len;
    logic [15:0]  tx_crc_acc;
    logic [7:0]   tx_st_lo_r, tx_st_hi_r, tx_hdr_crc_r, tx_pay_r, tx_meters_r;
    logic         tx_use_st_lo_r, tx_use_st_hi_r, tx_use_hdr_crc_r, tx_use_meters_r, tx_use_spec_r;
    logic         tx_adv_stream_r, tx_adv_ev_r;
    logic         meters_no_clear_r;
    logic [31:0]  stream_word_reg;
    logic [1:0]   stream_byte_sel;
    logic [127:0] ev_shift_reg;
    logic [3:0]   ev_byte_sel;
    logic [15:0]  err_flags_r;
    logic         pll2_lock_r;
    logic [10:0]  ev_count_r;
    logic         wr_len_bad_r, small_w1_zero_r, small_w1_lo_zero_r, pq_full_r, p0_req_ready_r;

    // Atomic snapshots for CMD_GET_METERS and CMD_GET_SPECTRUM
    logic [15:0]  m_snap_pk_a, m_snap_pk_b, m_snap_pk_ml, m_snap_pk_mr;
    logic [15:0]  m_snap_rms_a, m_snap_rms_b, m_snap_rms_ml, m_snap_rms_mr;
    logic [15:0]  m_snap_gr_cur, m_snap_gr_min;
    logic [7:0]   m_snap_clip, m_snap_acfg;
    logic [15:0]  m_snap_underrun, m_snap_overflow, m_snap_fft_cnt;
    logic [31:0]  m_snap_rec_frames, m_snap_a_pos, m_snap_b_pos;

    logic [15:0]  spec_snap_frame_cnt, spec_snap_gr;
    logic [7:0]   spec_snap_flags, spec_snap_clips;

    assign spec_rd_idx = (tx_idx >= 6'd13) ? 5'(tx_idx - 6'd13) : 5'd0;

    // Helpers for little-endian extraction from rx_small_buf
    wire [31:0] small_w0 = {rx_small_buf[3],  rx_small_buf[2],  rx_small_buf[1],  rx_small_buf[0]};
    wire [31:0] small_w1 = {rx_small_buf[7],  rx_small_buf[6],  rx_small_buf[5],  rx_small_buf[4]};
    wire [31:0] small_w2 = {rx_small_buf[11], rx_small_buf[10], rx_small_buf[9],  rx_small_buf[8]};

    // Burst len helper clamping to 32 words and 256-word column boundary (pure 9-bit compare)
    function automatic logic [6:0] calc_p0_burst(input logic [7:0] addr_col, input logic [31:0] rem);
        logic [8:0] col_room, rem_cap, step;
        col_room = 9'd256 - {1'b0, addr_col};
        rem_cap  = (|rem[31:8]) ? 9'd256 : rem[8:0];
        step     = (rem_cap < col_room) ? rem_cap : col_room;
        if (step > 9'd32) return 7'd32;
        else if (step == 9'd0) return 7'd1;
        else return step[6:0];
    endfunction

    // Current byte from sec_rd_data for CRC-32 loop
    logic [7:0] op_crc32_byte;
    always_comb begin
        case (crc_b_idx)
            2'd0:    op_crc32_byte = sec_rd_data[7:0];
            2'd1:    op_crc32_byte = sec_rd_data[15:8];
            2'd2:    op_crc32_byte = sec_rd_data[23:16];
            default: op_crc32_byte = sec_rd_data[31:24];
        endcase
    end

    // Sector RAM port arbitration: RX fills during WRITE_SECTOR; EX reads/writes during SDRAM ops
    logic        rx_sec_wr_en;
    logic [9:0]  rx_sec_wr_addr;
    logic [31:0] rx_sec_wr_data;
    logic        ex_sec_wr_en;
    logic [9:0]  ex_sec_wr_addr, ex_sec_rd_addr;
    logic [31:0] ex_sec_wr_data;
    logic [9:0]  wr_sec_idx, wr_sec_idx_p1;
    logic        ex_in_wr_wait_r;

    assign sec_wr_en   = rx_sec_wr_en || ex_sec_wr_en;
    assign sec_wr_addr = rx_sec_wr_en ? rx_sec_wr_addr : ex_sec_wr_addr;
    assign sec_wr_data = rx_sec_wr_en ? rx_sec_wr_data : ex_sec_wr_data;
    // Combinational lookahead guarantees back-to-back 1-word/cycle SDRAM bursts
    assign sec_rd_addr = ex_in_wr_wait_r ? (p0_wdata_ack ? wr_sec_idx_p1 : wr_sec_idx) : ex_sec_rd_addr;
    assign p0_wdata    = sec_rd_data;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_state       <= RX_SYNC0;
            rx_timeout     <= 21'd0;
            rx_hdr_idx     <= 3'd0;
            rx_seq         <= 16'd0;
            rx_cmd         <= 8'd0;
            rx_len         <= 16'd0;
            rx_pay_idx     <= 13'd0;
            rx_crc_calc    <= 16'hFFFF;
            rx_crc_recv_lo <= 8'd0;
            rx_word_acc    <= 24'd0;
            rx_pkt_ready   <= 1'b0;
            rx_pkt_bad_crc <= 1'b0;
            rx_sec_wr_en   <= 1'b0;
            rx_sec_wr_addr <= 10'd0;
            rx_sec_wr_data <= 32'd0;
            for (int i = 0; i < 16; i++) rx_small_buf[i] <= 8'd0;

            ex_state           <= EX_IDLE;
            tx_next_state      <= EX_IDLE;
            tx_kind            <= TXK_SHORT2;
            pq_push            <= 1'b0;
            pq_push_kind       <= 3'd0;
            pq_push_w1         <= 32'd0;
            pq_push_w2         <= 32'd0;
            pq_push_w3         <= 32'd0;

            p0_req_valid       <= 1'b0;
            p0_req_we          <= 1'b0;
            p0_req_addr        <= 21'd0;
            p0_req_len         <= 7'd1;
            p0_wdqm            <= 4'b0000;
            ex_sec_wr_en       <= 1'b0;
            ex_sec_wr_addr     <= 10'd0;
            ex_sec_wr_data     <= 32'd0;
            ex_sec_rd_addr     <= 10'd0;
            wr_sec_idx         <= 10'd0;
            wr_sec_idx_p1      <= 10'd1;
            ex_in_wr_wait_r    <= 1'b0;
            ev_rd_addr         <= 10'd0;

            op_addr_w          <= 32'd0;
            op_rem_words       <= 32'd0;
            op_cur_offset      <= 32'd0;
            op_written_words   <= 16'd0;
            sdram_init_done_r  <= 1'b0;
            p0_cur_burst_len   <= 7'd0;
            p0_next_blen_r     <= 7'd1;
            op_rem_zero_r      <= 1'b0;
            p0_ack_idx         <= 7'd0;
            crc_buf_idx        <= 10'd0;
            crc_buf_words      <= 10'd0;
            crc_b_idx          <= 2'd0;
            op_crc32_acc       <= 32'hFFFFFFFF;
            op_is_crc32        <= 1'b0;
            stream_pkt_seq     <= 16'd0;
            stream_gap_us      <= 16'd0;
            stream_gap_cyc     <= 24'd0;
            ev_dl_idx          <= 11'd0;
            ev_req_s           <= 16'd0;
            ev_req_n           <= 16'd0;
            ev_dl_rem          <= 11'd0;
            ev_dl_chunk_n      <= 2'd0;

            tx_seq_reg         <= 16'd0;
            tx_pay_len         <= 16'd0;
            tx_rsp_cmd         <= 8'd0;
            tx_arg0            <= 8'd0;
            tx_arg1            <= 8'd0;
            tx_cur_byte        <= 8'd0;
            tx_st_lo_r         <= 8'd0;
            tx_st_hi_r         <= 8'd0;
            tx_hdr_crc_r       <= 8'd0;
            tx_pay_r           <= 8'd0;
            tx_meters_r        <= 8'd0;
            tx_use_st_lo_r     <= 1'b0;
            tx_use_st_hi_r     <= 1'b0;
            tx_use_hdr_crc_r   <= 1'b0;
            tx_use_meters_r    <= 1'b0;
            tx_use_spec_r      <= 1'b0;
            tx_adv_stream_r    <= 1'b0;
            tx_adv_ev_r        <= 1'b0;
            meters_no_clear_r  <= 1'b0;
            tx_w0              <= 32'd0;
            tx_w1              <= 32'd0;
            tx_idx             <= 6'd0;
            tx_raw_len         <= 6'd0;
            tx_total_len       <= 6'd0;
            tx_crc_acc         <= 16'hFFFF;
            stream_word_reg    <= 32'd0;
            stream_byte_sel    <= 2'd0;
            ev_shift_reg       <= 128'd0;
            ev_byte_sel        <= 4'd0;
            err_flags_r        <= 16'd0;
            pll2_lock_r        <= 1'b0;
            ev_count_r         <= 11'd0;
            wr_len_bad_r       <= 1'b1;
            small_w1_zero_r    <= 1'b1;
            small_w1_lo_zero_r <= 1'b1;
            pq_full_r          <= 1'b0;
            p0_req_ready_r     <= 1'b0;
            vu_read_clear_pulse <= 1'b0;
            m_snap_pk_a        <= 16'd0;
            m_snap_pk_b        <= 16'd0;
            m_snap_pk_ml       <= 16'd0;
            m_snap_pk_mr       <= 16'd0;
            m_snap_rms_a       <= 16'd0;
            m_snap_rms_b       <= 16'd0;
            m_snap_rms_ml      <= 16'd0;
            m_snap_rms_mr      <= 16'd0;
            m_snap_gr_cur      <= 16'h8000;
            m_snap_gr_min      <= 16'h8000;
            m_snap_clip        <= 8'd0;
            m_snap_acfg        <= 8'd0;
            m_snap_underrun    <= 16'd0;
            m_snap_overflow    <= 16'd0;
            m_snap_fft_cnt     <= 16'd0;
            m_snap_rec_frames  <= 32'd0;
            m_snap_a_pos       <= 32'd0;
            m_snap_b_pos       <= 32'd0;
            spec_snap_frame_cnt <= 16'd0;
            spec_snap_gr       <= 16'h8000;
            spec_snap_flags    <= 8'd0;
            spec_snap_clips    <= 8'd0;
            tx_fifo_wr_en      <= 1'b0;
            tx_fifo_wr_data    <= 8'd0;
        end else begin
            // Default 1-cycle strobes
            sdram_init_done_r   <= sdram_init_done;
            pll2_lock_r         <= pll2_lock;
            ev_count_r          <= ev_count;
            wr_len_bad_r        <= !sdram_init_done_r || ({rx_small_buf[5], rx_small_buf[4]} == 16'd0) ||
                                   ({rx_small_buf[5], rx_small_buf[4]} > 16'd4096) || (rx_small_buf[4][1:0] != 2'd0);
            small_w1_zero_r     <= (small_w1 == 32'd0);
            small_w1_lo_zero_r  <= (small_w1[15:0] == 16'd0);
            pq_full_r           <= (pq_count >= 5'd16);
            p0_req_ready_r      <= p0_req_valid && p0_req_ready;
            vu_read_clear_pulse <= 1'b0;
            rx_pkt_ready        <= 1'b0;
            rx_pkt_bad_crc <= 1'b0;
            rx_sec_wr_en   <= 1'b0;
            ex_sec_wr_en   <= 1'b0;
            pq_push        <= 1'b0;
            tx_fifo_wr_en  <= 1'b0;

            // -------------------------------------------------------------
            // RX Byte FSM
            // -------------------------------------------------------------
            if (rx_state != RX_SYNC0) begin
                if (rx_valid) begin
                    rx_timeout <= 21'd0;
                end else begin
                    rx_timeout <= rx_timeout + 21'd1;
                    if (rx_timeout >= RX_TIMEOUT_CYC) begin
                        rx_state   <= RX_SYNC0;
                        rx_timeout <= 21'd0;
                    end
                end
            end else begin
                rx_timeout <= 21'd0;
            end

            if (rx_valid) begin
                case (rx_state)
                    RX_SYNC0: begin
                        if (rx_data == 8'hA5) rx_state <= RX_SYNC1;
                    end
                    RX_SYNC1: begin
                        if (rx_data == 8'h5A) begin
                            rx_hdr_idx  <= 3'd0;
                            rx_crc_calc <= 16'hFFFF;
                            rx_state    <= RX_HDR;
                        end else if (rx_data != 8'hA5) begin
                            rx_state <= RX_SYNC0;
                        end
                    end
                    RX_HDR: begin
                        rx_crc_calc <= crc16_byte(rx_crc_calc, rx_data);
                        case (rx_hdr_idx)
                            3'd0: begin rx_seq[7:0]  <= rx_data; rx_hdr_idx <= 3'd1; end
                            3'd1: begin rx_seq[15:8] <= rx_data; rx_hdr_idx <= 3'd2; end
                            3'd2: begin rx_cmd       <= rx_data; rx_hdr_idx <= 3'd3; end
                            3'd3: begin rx_len[7:0]  <= rx_data; rx_hdr_idx <= 3'd4; end
                            default: begin
                                logic [15:0] full_len;
                                full_len     = {rx_data, rx_len[7:0]};
                                rx_len[15:8] <= rx_data;
                                rx_pay_idx   <= 13'd0;
                                if (full_len > MAX_RX_PAYLOAD[15:0]) begin
                                    rx_state <= RX_SYNC0;
                                end else if (full_len == 16'd0) begin
                                    rx_state <= RX_CRC0;
                                end else begin
                                    rx_state <= RX_PAYLOAD;
                                end
                            end
                        endcase
                    end
                    RX_PAYLOAD: begin
                        rx_crc_calc <= crc16_byte(rx_crc_calc, rx_data);
                        if (rx_cmd == CMD_SDRAM_WRITE_SECTOR) begin
                            if (rx_pay_idx < 13'd8) begin
                                rx_small_buf[rx_pay_idx[3:0]] <= rx_data;
                            end else begin
                                logic [12:0] data_off;
                                data_off = rx_pay_idx - 13'd8;
                                case (data_off[1:0])
                                    2'd0: rx_word_acc[7:0]   <= rx_data;
                                    2'd1: rx_word_acc[15:8]  <= rx_data;
                                    2'd2: rx_word_acc[23:16] <= rx_data;
                                    default: begin
                                        rx_sec_wr_en   <= !data_off[12];
                                        rx_sec_wr_addr <= data_off[11:2];
                                        rx_sec_wr_data <= {rx_data, rx_word_acc};
                                    end
                                endcase
                            end
                        end else if (rx_pay_idx < 13'd16) begin
                            rx_small_buf[rx_pay_idx[3:0]] <= rx_data;
                        end

                        if ({3'd0, rx_pay_idx} + 16'd1 >= rx_len) begin
                            rx_state <= RX_CRC0;
                        end else begin
                            rx_pay_idx <= rx_pay_idx + 13'd1;
                        end
                    end
                    RX_CRC0: begin
                        rx_crc_recv_lo <= rx_data;
                        rx_state       <= RX_CRC1;
                    end
                    RX_CRC1: begin
                        if ({rx_data, rx_crc_recv_lo} == rx_crc_calc) begin
                            rx_pkt_ready <= 1'b1;
                        end else begin
                            rx_pkt_bad_crc <= 1'b1;
                        end
                        rx_state <= RX_SYNC0;
                    end
                    default: rx_state <= RX_SYNC0;
                endcase
            end

            // -------------------------------------------------------------
            // Command Execution & TX FSM
            // -------------------------------------------------------------
            case (ex_state)
                EX_IDLE: begin
                    if (rx_pkt_bad_crc) begin
                        // Immediate NACK on CRC failure so host retries without timeout
                        tx_kind       <= TXK_SHORT2;
                        tx_seq_reg    <= rx_seq;
                        tx_rsp_cmd    <= RSP_NACK;
                        tx_pay_len    <= 16'd2;
                        tx_arg0       <= rx_cmd;
                        tx_arg1       <= 8'h01; // ERR_BAD_CRC
                        tx_raw_len    <= 6'd9;
                        tx_total_len  <= 6'd11;
                        tx_next_state <= EX_IDLE;
                        ex_state      <= EX_TX_INIT;
                    end else if (rx_pkt_ready) begin
                        tx_seq_reg    <= rx_seq;
                        tx_rsp_cmd    <= rx_cmd | 8'h80;
                        tx_w0         <= 32'd0;
                        tx_w1         <= small_w0;
                        tx_next_state <= EX_IDLE;

                        case (rx_cmd)
                            CMD_PING: begin
                                tx_kind      <= TXK_PING;
                                tx_pay_len   <= 16'd12;
                                tx_raw_len   <= 6'd19;
                                tx_total_len <= 6'd21;
                                ex_state     <= EX_TX_INIT;
                            end

                            CMD_SDRAM_WRITE_SECTOR: begin
                                if (wr_len_bad_r) begin
                                    tx_kind      <= TXK_WR_RSP;
                                    tx_pay_len   <= 16'd8;
                                    tx_arg0      <= 8'h02; // ERR_BAD_PARAM
                                    tx_raw_len   <= 6'd15;
                                    tx_total_len <= 6'd17;
                                    ex_state     <= EX_TX_INIT;
                                end else begin
                                    op_addr_w        <= small_w0;
                                    op_rem_words     <= {18'd0, rx_small_buf[5], rx_small_buf[4][7:2]};
                                    op_written_words <= {2'd0, rx_small_buf[5], rx_small_buf[4][7:2]};
                                    op_cur_offset    <= 32'd0;
                                    ex_sec_rd_addr   <= 10'd0;
                                    wr_sec_idx       <= 10'd0;
                                    wr_sec_idx_p1    <= 10'd1;
                                    ex_in_wr_wait_r  <= 1'b0;
                                    ex_state         <= EX_SDRAM_WR_PREP;
                                end
                            end

                            CMD_SDRAM_CRC32: begin
                                op_addr_w     <= small_w0;
                                op_rem_words  <= small_w1;
                                op_crc32_acc  <= 32'hFFFFFFFF;
                                crc_buf_idx   <= 10'd0;
                                crc_buf_words <= 10'd0;
                                crc_b_idx     <= 2'd0;
                                if (!sdram_init_done_r || small_w1_zero_r) begin
                                    tx_kind      <= TXK_CRC32_RSP;
                                    tx_pay_len   <= 16'd8;
                                    tx_arg0      <= small_w1_zero_r ? 8'h00 : 8'h02;
                                    tx_raw_len   <= 6'd15;
                                    tx_total_len <= 6'd17;
                                    ex_state     <= EX_TX_INIT;
                                end else begin
                                    ex_state    <= EX_SDRAM_RD_PREP;
                                    op_is_crc32 <= 1'b1;
                                end
                            end

                            CMD_SDRAM_READ_WINDOW: begin
                                op_addr_w      <= small_w0;
                                op_rem_words   <= {16'd0, small_w1[15:0]};
                                op_cur_offset  <= 32'd0;
                                op_is_crc32    <= 1'b0;
                                stream_pkt_seq <= rx_seq;
                                stream_gap_us  <= small_w1[31:16];
                                if (!sdram_init_done_r || small_w1_lo_zero_r) begin
                                    tx_kind      <= TXK_RD_ERR;
                                    tx_pay_len   <= 16'd4;
                                    tx_raw_len   <= 6'd11;
                                    tx_total_len <= 6'd13;
                                    ex_state     <= EX_TX_INIT;
                                end else begin
                                    ex_state <= EX_SDRAM_RD_PREP;
                                end
                            end

                            CMD_SET_CTRL: begin
                                if (!pq_full_r) begin
                                    pq_push      <= 1'b1;
                                    pq_push_kind <= PQ_MIXER;
                                    pq_push_w1   <= {16'd0, rx_small_buf[0], 8'h00};
                                    pq_push_w2   <= {rx_small_buf[5], rx_small_buf[4], rx_small_buf[3], rx_small_buf[2]};
                                    pq_push_w3   <= {rx_small_buf[9], rx_small_buf[8], rx_small_buf[7], rx_small_buf[6]};
                                    tx_arg0      <= 8'h00;
                                end else begin
                                    tx_rsp_cmd   <= RSP_NACK;
                                    tx_arg0      <= 8'h02;
                                end
                                tx_kind      <= TXK_SHORT2;
                                tx_pay_len   <= 16'd2;
                                tx_arg1      <= CMD_SET_CTRL;
                                tx_raw_len   <= 6'd9;
                                tx_total_len <= 6'd11;
                                ex_state     <= EX_TX_INIT;
                            end

                            CMD_SET_DECK_DSP: begin
                                if (!pq_full_r) begin
                                    pq_push      <= 1'b1;
                                    pq_push_kind <= PQ_DSP;
                                    pq_push_w1   <= {rx_small_buf[1], {7'd0, rx_small_buf[0][0]}, rx_small_buf[0], 8'h00};
                                    pq_push_w2   <= {rx_small_buf[5], rx_small_buf[4], rx_small_buf[3], rx_small_buf[2]};
                                    pq_push_w3   <= {16'd0, rx_small_buf[7], rx_small_buf[6]};
                                    tx_arg0      <= 8'h00;
                                end else begin
                                    tx_rsp_cmd   <= RSP_NACK;
                                    tx_arg0      <= 8'h02;
                                end
                                tx_kind      <= TXK_SHORT2;
                                tx_pay_len   <= 16'd2;
                                tx_arg1      <= CMD_SET_DECK_DSP;
                                tx_raw_len   <= 6'd9;
                                tx_total_len <= 6'd11;
                                ex_state     <= EX_TX_INIT;
                            end

                            CMD_DECK_CMD: begin
                                if (!pq_full_r) begin
                                    pq_push      <= 1'b1;
                                    pq_push_kind <= PQ_DECK;
                                    pq_push_w1   <= {rx_small_buf[2], {7'd0, rx_small_buf[0][0]}, rx_small_buf[1], 8'h00};
                                    pq_push_w2   <= small_w1;
                                    pq_push_w3   <= small_w2;
                                    tx_arg0      <= 8'h00;
                                end else begin
                                    tx_rsp_cmd   <= RSP_NACK;
                                    tx_arg0      <= 8'h02;
                                end
                                tx_kind      <= TXK_SHORT2;
                                tx_pay_len   <= 16'd2;
                                tx_arg1      <= CMD_DECK_CMD;
                                tx_raw_len   <= 6'd9;
                                tx_total_len <= 6'd11;
                                ex_state     <= EX_TX_INIT;
                            end

                            CMD_REC_CMD: begin
                                if (!pq_full_r) begin
                                    pq_push      <= 1'b1;
                                    pq_push_kind <= PQ_REC;
                                    pq_push_w1   <= {16'd0, rx_small_buf[0], 8'h00};
                                    pq_push_w2   <= small_w1;
                                    pq_push_w3   <= small_w2;
                                    tx_arg0      <= 8'h00;
                                end else begin
                                    tx_rsp_cmd   <= RSP_NACK;
                                    tx_arg0      <= 8'h02;
                                end
                                tx_kind      <= TXK_SHORT2;
                                tx_pay_len   <= 16'd2;
                                tx_arg1      <= CMD_REC_CMD;
                                tx_raw_len   <= 6'd9;
                                tx_total_len <= 6'd11;
                                ex_state     <= EX_TX_INIT;
                            end

                            CMD_READ_EVENT_LOG: begin
                                ev_req_s       <= {rx_small_buf[1], rx_small_buf[0]};
                                ev_req_n       <= {rx_small_buf[3], rx_small_buf[2]};
                                stream_pkt_seq <= rx_seq;
                                ex_state       <= EX_EV_PREP;
                            end

                            CMD_STATUS: begin
                                err_flags_r <= p1_fifo_err_cnt | p2_fifo_err_cnt | p3_fifo_err_cnt;
                                ex_state    <= EX_STATUS_PREP;
                            end

                            CMD_SET_AUDIO_CFG: begin
                                if (!pq_full_r) begin
                                    pq_push      <= 1'b1;
                                    pq_push_kind <= PQ_AUDIO_CFG;
                                    pq_push_w1   <= {8'd0, rx_small_buf[1], rx_small_buf[0], 8'h00};
                                    pq_push_w2   <= 32'd0;
                                    pq_push_w3   <= 32'd0;
                                    tx_arg0      <= 8'h00;
                                end else begin
                                    tx_rsp_cmd   <= RSP_NACK;
                                    tx_arg0      <= 8'h02;
                                end
                                tx_kind      <= TXK_SHORT2;
                                tx_pay_len   <= 16'd2;
                                tx_arg1      <= CMD_SET_AUDIO_CFG;
                                tx_raw_len   <= 6'd9;
                                tx_total_len <= 6'd11;
                                ex_state     <= EX_TX_INIT;
                            end

                            CMD_GET_METERS: begin
                                meters_no_clear_r <= (rx_len >= 16'd1) && rx_small_buf[0][0];
                                ex_state          <= EX_METERS_PREP;
                            end

                            CMD_GET_SPECTRUM: begin
                                ex_state          <= EX_SPECTRUM_PREP;
                            end

                            default: begin
                                tx_kind      <= TXK_SHORT2;
                                tx_rsp_cmd   <= RSP_NACK;
                                tx_pay_len   <= 16'd2;
                                tx_arg0      <= rx_cmd;
                                tx_arg1      <= 8'h03; // UNKNOWN_CMD
                                tx_raw_len   <= 6'd9;
                                tx_total_len <= 6'd11;
                                ex_state     <= EX_TX_INIT;
                            end
                        endcase
                    end
                end

                // ---------------------------------------------------------
                // SDRAM Burst Write (from sector_ram[0..words-1])
                // ---------------------------------------------------------
                EX_SDRAM_WR_PREP: begin
                    if (op_rem_words == 32'd0) begin
                        tx_kind       <= TXK_WR_RSP;
                        tx_pay_len    <= 16'd8;
                        tx_arg0       <= 8'h00;
                        tx_w0         <= {16'd0, op_written_words};
                        tx_raw_len    <= 6'd15;
                        tx_total_len  <= 6'd17;
                        tx_next_state <= EX_IDLE;
                        ex_state      <= EX_TX_INIT;
                    end else begin
                        p0_next_blen_r <= calc_p0_burst(op_addr_w[7:0], op_rem_words);
                        wr_sec_idx     <= op_cur_offset[9:0];
                        wr_sec_idx_p1  <= op_cur_offset[9:0] + 10'd1;
                        ex_sec_rd_addr <= op_cur_offset[9:0];
                        ex_state       <= EX_SDRAM_WR_REQ;
                    end
                end

                EX_SDRAM_WR_REQ: begin
                    p0_cur_burst_len <= p0_next_blen_r;
                    p0_req_valid     <= 1'b1;
                    p0_req_we        <= 1'b1;
                    p0_req_addr      <= op_addr_w[20:0];
                    p0_req_len       <= p0_next_blen_r;
                    p0_ack_idx       <= 7'd0;
                    p0_wdqm          <= 4'b0000;
                    if (p0_req_ready_r) begin
                        p0_req_valid    <= 1'b0;
                        ex_in_wr_wait_r <= 1'b1;
                        ex_state        <= EX_SDRAM_WR_WAIT;
                    end
                end

                EX_SDRAM_WR_WAIT: begin
                    if (p0_wdata_ack) begin
                        wr_sec_idx    <= wr_sec_idx_p1;
                        wr_sec_idx_p1 <= wr_sec_idx_p1 + 10'd1;
                    end
                    if (p0_burst_done) begin
                        logic [31:0] new_rem;
                        logic [31:0] new_off;
                        new_rem         = op_rem_words - {25'd0, p0_cur_burst_len};
                        new_off         = op_cur_offset + {25'd0, p0_cur_burst_len};
                        op_rem_words    <= new_rem;
                        op_addr_w       <= op_addr_w + {25'd0, p0_cur_burst_len};
                        op_cur_offset   <= new_off;
                        wr_sec_idx      <= new_off[9:0];
                        wr_sec_idx_p1   <= new_off[9:0] + 10'd1;
                        ex_sec_rd_addr  <= new_off[9:0];
                        ex_in_wr_wait_r <= 1'b0;
                        ex_state        <= EX_SDRAM_WR_PREP;
                    end
                end

                // ---------------------------------------------------------
                // SDRAM Burst Read -> sector_ram[0..burst-1]
                // Used by BOTH CMD_SDRAM_CRC32 and CMD_SDRAM_READ_WINDOW
                // ---------------------------------------------------------
                EX_SDRAM_RD_PREP: begin
                    logic [31:0] cap_rem;
                    cap_rem        = op_is_crc32 ? op_rem_words : ((op_rem_words > 32'd1024) ? 32'd1024 : op_rem_words);
                    p0_next_blen_r <= calc_p0_burst(op_addr_w[7:0], cap_rem);
                    ex_state       <= EX_SDRAM_RD_REQ;
                end

                EX_SDRAM_RD_REQ: begin
                    p0_cur_burst_len <= p0_next_blen_r;
                    p0_req_valid     <= 1'b1;
                    p0_req_we        <= 1'b0;
                    p0_req_addr      <= op_addr_w[20:0];
                    p0_req_len       <= p0_next_blen_r;
                    p0_ack_idx       <= 7'd0;
                    if (p0_req_ready_r) begin
                        p0_req_valid <= 1'b0;
                        ex_state     <= EX_SDRAM_RD_WAIT;
                    end
                end

                EX_SDRAM_RD_WAIT: begin
                    if (p0_rdata_valid) begin
                        ex_sec_wr_en   <= 1'b1;
                        ex_sec_wr_addr <= {3'd0, p0_ack_idx};
                        ex_sec_wr_data <= p0_rdata;
                        p0_ack_idx     <= p0_ack_idx + 7'd1;
                    end
                    if (p0_burst_done) begin
                        logic [31:0] new_rem;
                        new_rem        = op_rem_words - {25'd0, p0_cur_burst_len};
                        crc_buf_words  <= {3'd0, p0_cur_burst_len};
                        crc_buf_idx    <= 10'd0;
                        crc_b_idx      <= 2'd0;
                        op_addr_w      <= op_addr_w + {25'd0, p0_cur_burst_len};
                        op_rem_words   <= new_rem;
                        op_rem_zero_r  <= (new_rem == 32'd0);
                        ex_sec_rd_addr <= 10'd0;
                        ex_state       <= EX_CRC32_NEXT; // 1-cycle BSRAM read settle for both CRC32 and stream pkt
                    end
                end

                EX_CRC32_NEXT: begin
                    ex_state <= op_is_crc32 ? EX_CRC32_BYTE : EX_STREAM_PKT;
                end

                EX_CRC32_BYTE: begin
                    op_crc32_acc <= crc32_byte(op_crc32_acc, op_crc32_byte);
                    if (crc_b_idx == 2'd3) begin
                        crc_b_idx <= 2'd0;
                        if (crc_buf_idx + 10'd1 >= crc_buf_words) begin
                            if (op_rem_zero_r) begin
                                ex_state <= EX_CRC32_DONE;
                            end else begin
                                ex_state <= EX_SDRAM_RD_PREP;
                            end
                        end else begin
                            crc_buf_idx    <= crc_buf_idx + 10'd1;
                            ex_sec_rd_addr <= crc_buf_idx + 10'd1;
                            ex_state       <= EX_CRC32_NEXT;
                        end
                    end else begin
                        crc_b_idx <= crc_b_idx + 2'd1;
                    end
                end

                EX_CRC32_DONE: begin
                    tx_kind       <= TXK_CRC32_RSP;
                    tx_pay_len    <= 16'd8;
                    tx_arg0       <= 8'd0;
                    tx_w0         <= op_crc32_acc ^ 32'hFFFFFFFF;
                    tx_raw_len    <= 6'd15;
                    tx_total_len  <= 6'd17;
                    tx_next_state <= EX_IDLE;
                    ex_state      <= EX_TX_INIT;
                end

                // ---------------------------------------------------------
                // Streaming Readback Packetizer (<= 10 words = 40 B data -> 53 B wire <= 64 B)
                // ---------------------------------------------------------
                EX_STREAM_PKT: begin
                    logic [9:0] rem_in_buf, nxt_buf_idx;
                    logic [3:0] chunk_w;
                    rem_in_buf      = crc_buf_words - crc_buf_idx;
                    chunk_w         = (rem_in_buf >= 10'd10) ? 4'd10 : rem_in_buf[3:0];
                    nxt_buf_idx     = crc_buf_idx + {6'd0, chunk_w};
                    stream_word_reg <= sec_rd_data;
                    stream_byte_sel <= 2'd0;
                    ex_sec_rd_addr  <= crc_buf_idx + 10'd1;
                    tx_seq_reg      <= stream_pkt_seq;
                    stream_pkt_seq  <= stream_pkt_seq + 16'd1;
                    tx_rsp_cmd      <= CMD_SDRAM_READ_WINDOW | 8'h80;
                    tx_pay_len      <= 16'd4 + {10'd0, chunk_w, 2'b00};
                    tx_raw_len      <= 6'd11 + ({2'd0, chunk_w} << 2);
                    tx_total_len    <= 6'd13 + ({2'd0, chunk_w} << 2);
                    tx_w0           <= op_cur_offset;
                    op_cur_offset   <= op_cur_offset + {28'd0, chunk_w};
                    crc_buf_idx     <= nxt_buf_idx;
                    if ((rem_in_buf > 10'd10) || !op_rem_zero_r) begin
                        tx_next_state <= EX_STREAM_GAP;
                    end else begin
                        tx_next_state <= EX_IDLE;
                    end
                    tx_kind    <= TXK_STREAM;
                    ex_state   <= EX_TX_INIT;
                end

                EX_STREAM_GAP: begin
                    if (stream_gap_cyc != 24'd0) begin
                        stream_gap_cyc <= stream_gap_cyc - 24'd1;
                    end else if (crc_buf_idx < crc_buf_words) begin
                        ex_state <= EX_STREAM_PKT;
                    end else begin
                        ex_state <= EX_SDRAM_RD_PREP;
                    end
                end

                // ---------------------------------------------------------
                // Event Log Download (<= 2 events/pkt = 36 B payload = 45 B wire)
                // ---------------------------------------------------------
                EX_EV_PREP: begin
                    if ((ev_req_s >= {5'd0, ev_count_r}) || (ev_req_n == 16'd0)) begin
                        tx_kind       <= TXK_EV_EMPTY;
                        tx_pay_len    <= 16'd4;
                        tx_raw_len    <= 6'd11;
                        tx_total_len  <= 6'd13;
                        ex_state      <= EX_TX_INIT;
                    end else begin
                        logic [10:0] avail, take_n;
                        avail         = ev_count_r - ev_req_s[10:0];
                        take_n        = (ev_req_n < {5'd0, avail}) ? ev_req_n[10:0] : avail;
                        ev_dl_idx     <= ev_req_s[10:0];
                        ev_dl_rem     <= take_n;
                        ev_rd_addr    <= ev_req_s[9:0];
                        ev_dl_chunk_n <= (take_n >= 11'd2) ? 2'd2 : 2'd1;
                        ex_state      <= EX_EV_READ0;
                    end
                end

                EX_STATUS_PREP: begin
                    tx_kind       <= TXK_STATUS;
                    tx_seq_reg    <= rx_seq;
                    tx_rsp_cmd    <= CMD_STATUS | 8'h80;
                    tx_pay_len    <= 16'd48;
                    tx_raw_len    <= 6'd55;
                    tx_total_len  <= 6'd57;
                    tx_next_state <= EX_IDLE;
                    ex_state      <= EX_TX_INIT;
                end

                EX_EV_READ0: begin
                    // 1-cycle BSRAM read settle for event 0 of chunk
                    ex_state <= EX_EV_READ1;
                end

                EX_EV_READ1: begin
                    logic [10:0] nxt_idx, nxt_rem;
                    ev_shift_reg   <= ev_rd_data;
                    ev_byte_sel    <= 4'd0;
                    ev_rd_addr     <= ev_dl_idx[9:0] + 10'd1;
                    tx_seq_reg     <= stream_pkt_seq;
                    stream_pkt_seq <= stream_pkt_seq + 16'd1;
                    tx_rsp_cmd     <= CMD_READ_EVENT_LOG | 8'h80;
                    tx_pay_len     <= 16'd4 + ({14'd0, ev_dl_chunk_n} << 4);
                    tx_raw_len     <= 6'd11 + ({4'd0, ev_dl_chunk_n} << 4);
                    tx_total_len   <= 6'd13 + ({4'd0, ev_dl_chunk_n} << 4);
                    tx_arg0        <= {6'd0, ev_dl_chunk_n};
                    nxt_idx        = ev_dl_idx + {9'd0, ev_dl_chunk_n};
                    nxt_rem        = ev_dl_rem - {9'd0, ev_dl_chunk_n};
                    ev_dl_idx      <= nxt_idx;
                    ev_dl_rem      <= nxt_rem;
                    if (nxt_rem != 11'd0) begin
                        ev_dl_chunk_n <= (nxt_rem >= 11'd2) ? 2'd2 : 2'd1;
                        tx_next_state <= EX_EV_READ0;
                    end else begin
                        tx_next_state <= EX_IDLE;
                    end
                    tx_kind    <= TXK_EV;
                    ex_state   <= EX_TX_INIT;
                end

                EX_METERS_PREP: begin
                    m_snap_pk_a       <= vu_peak_a_q15;
                    m_snap_pk_b       <= vu_peak_b_q15;
                    m_snap_pk_ml      <= vu_peak_ml_q15;
                    m_snap_pk_mr      <= vu_peak_mr_q15;
                    m_snap_rms_a      <= vu_rms_a_q15;
                    m_snap_rms_b      <= vu_rms_b_q15;
                    m_snap_rms_ml     <= vu_rms_ml_q15;
                    m_snap_rms_mr     <= vu_rms_mr_q15;
                    m_snap_gr_cur     <= limiter_gr_cur_q15;
                    m_snap_gr_min     <= vu_gr_min_q15;
                    m_snap_clip       <= {4'd0, vu_clip_flags};
                    m_snap_acfg       <= {fft_valid_seen, pll2_lock_r, cfg_limiter_enable, cfg_audio_pace_mode,
                                          cfg_i2s_test_tone, cfg_i2s_swap_bck_data, cfg_i2s_mute, cfg_i2s_enable};
                    m_snap_underrun   <= i2s_underrun_cnt;
                    m_snap_overflow   <= i2s_overflow_cnt;
                    m_snap_fft_cnt    <= fft_frame_cnt;
                    m_snap_rec_frames <= rec_frames;
                    m_snap_a_pos      <= {10'd0, a_pos};
                    m_snap_b_pos      <= {10'd0, b_pos};
                    vu_read_clear_pulse <= !meters_no_clear_r;
                    tx_kind           <= TXK_METERS;
                    tx_pay_len        <= 16'd40;
                    tx_raw_len        <= 6'd47;
                    tx_total_len      <= 6'd49;
                    ex_state          <= EX_TX_INIT;
                end

                EX_SPECTRUM_PREP: begin
                    spec_snap_frame_cnt <= fft_frame_cnt;
                    spec_snap_flags     <= {3'd0, pll2_lock_r, fft_busy, fft_valid_seen, cfg_limiter_enable, cfg_audio_pace_mode};
                    spec_snap_clips     <= {4'd0, vu_clip_flags};
                    spec_snap_gr        <= limiter_gr_cur_q15;
                    tx_kind             <= TXK_SPECTRUM;
                    tx_pay_len          <= 16'd38;
                    tx_raw_len          <= 6'd45;
                    tx_total_len        <= 6'd47;
                    ex_state            <= EX_TX_INIT;
                end

                EX_TX_INIT: begin
                    tx_idx     <= 6'd0;
                    tx_crc_acc <= 16'hFFFF;
                    ex_state   <= EX_TX_FETCH0;
                end

                // ---------------------------------------------------------
                // 2-Stage Direct-Streaming Byte Fetch + On-The-Fly CRC-16 + TX FIFO Emit
                // ---------------------------------------------------------
                EX_TX_FETCH0: begin
                    case (tx_idx)
                        6'd7:    tx_st_lo_r <= {4'd0, rec_done, rec_flushing, rec_active, rec_armed};
                        6'd8:    tx_st_lo_r <= {3'd0, sdram_init_done_r, b_loop_en, a_loop_en, b_playing, a_playing};
                        6'd9:    tx_st_lo_r <= err_flags_r[7:0];
                        6'd10:   tx_st_lo_r <= err_flags_r[15:8];
                        6'd11:   tx_st_lo_r <= rec_frames[7:0];
                        6'd12:   tx_st_lo_r <= rec_frames[15:8];
                        6'd13:   tx_st_lo_r <= rec_frames[23:16];
                        6'd14:   tx_st_lo_r <= rec_frames[31:24];
                        6'd15:   tx_st_lo_r <= rec_crc32[7:0];
                        6'd16:   tx_st_lo_r <= rec_crc32[15:8];
                        6'd17:   tx_st_lo_r <= rec_crc32[23:16];
                        6'd18:   tx_st_lo_r <= rec_crc32[31:24];
                        6'd19:   tx_st_lo_r <= ev_count_r[7:0];
                        6'd20:   tx_st_lo_r <= {5'd0, ev_count_r[10:8]};
                        6'd21:   tx_st_lo_r <= ev_overflow_cnt[7:0];
                        6'd22:   tx_st_lo_r <= ev_overflow_cnt[15:8];
                        6'd23:   tx_st_lo_r <= rec_ovf_cnt[7:0];
                        6'd24:   tx_st_lo_r <= rec_ovf_cnt[15:8];
                        6'd25:   tx_st_lo_r <= (underrun_cnt_a > 16'd255) ? 8'hFF : underrun_cnt_a[7:0];
                        6'd26:   tx_st_lo_r <= (underrun_cnt_b > 16'd255) ? 8'hFF : underrun_cnt_b[7:0];
                        6'd27:   tx_st_lo_r <= a_pos[7:0];
                        6'd28:   tx_st_lo_r <= a_pos[15:8];
                        6'd29:   tx_st_lo_r <= {2'd0, a_pos[21:16]};
                        default: tx_st_lo_r <= 8'd0;
                    endcase

                    case (tx_idx)
                        6'd31:   tx_st_hi_r <= b_pos[7:0];
                        6'd32:   tx_st_hi_r <= b_pos[15:8];
                        6'd33:   tx_st_hi_r <= {2'd0, b_pos[21:16]};
                        6'd34:   tx_st_hi_r <= 8'd0;
                        6'd35:   tx_st_hi_r <= a_speed_cur[7:0];
                        6'd36:   tx_st_hi_r <= a_speed_cur[15:8];
                        6'd37:   tx_st_hi_r <= a_speed_cur[23:16];
                        6'd38:   tx_st_hi_r <= a_speed_cur[31:24];
                        6'd39:   tx_st_hi_r <= b_speed_cur[7:0];
                        6'd40:   tx_st_hi_r <= b_speed_cur[15:8];
                        6'd41:   tx_st_hi_r <= b_speed_cur[23:16];
                        6'd42:   tx_st_hi_r <= b_speed_cur[31:24];
                        6'd43:   tx_st_hi_r <= clip_cnt_total[7:0];
                        6'd44:   tx_st_hi_r <= clip_cnt_total[15:8];
                        6'd45:   tx_st_hi_r <= clip_cnt_total[23:16];
                        6'd46:   tx_st_hi_r <= clip_cnt_total[31:24];
                        6'd47:   tx_st_hi_r <= max_cyc_in_frame[7:0];
                        6'd48:   tx_st_hi_r <= max_cyc_in_frame[15:8];
                        6'd49:   tx_st_hi_r <= max_cyc_in_frame[23:16];
                        6'd50:   tx_st_hi_r <= max_cyc_in_frame[31:24];
                        6'd51:   tx_st_hi_r <= {3'd0, pq_count};
                        default: tx_st_hi_r <= 8'd0;
                    endcase

                    tx_use_hdr_crc_r <= (tx_idx < 6'd7) || (tx_idx >= tx_raw_len);
                    tx_use_st_lo_r   <= (tx_kind == TXK_STATUS) && (tx_idx >= 6'd7) && (tx_idx <= 6'd30);
                    tx_use_st_hi_r   <= (tx_kind == TXK_STATUS) && (tx_idx >= 6'd31) && (tx_idx < tx_raw_len);
                    tx_use_meters_r  <= (tx_kind == TXK_METERS) && (tx_idx >= 6'd7) && (tx_idx < tx_raw_len);
                    tx_use_spec_r    <= (tx_kind == TXK_SPECTRUM) && (tx_idx >= 6'd13) && (tx_idx < tx_raw_len);
                    tx_adv_stream_r  <= (tx_kind == TXK_STREAM) && (tx_idx >= 6'd11) && (tx_idx < tx_raw_len);
                    tx_adv_ev_r      <= (tx_kind == TXK_EV)     && (tx_idx >= 6'd11) && (tx_idx < tx_raw_len);

                    case (tx_idx)
                        6'd7:    tx_meters_r <= m_snap_pk_a[7:0];
                        6'd8:    tx_meters_r <= m_snap_pk_a[15:8];
                        6'd9:    tx_meters_r <= m_snap_pk_b[7:0];
                        6'd10:   tx_meters_r <= m_snap_pk_b[15:8];
                        6'd11:   tx_meters_r <= m_snap_pk_ml[7:0];
                        6'd12:   tx_meters_r <= m_snap_pk_ml[15:8];
                        6'd13:   tx_meters_r <= m_snap_pk_mr[7:0];
                        6'd14:   tx_meters_r <= m_snap_pk_mr[15:8];
                        6'd15:   tx_meters_r <= m_snap_rms_a[7:0];
                        6'd16:   tx_meters_r <= m_snap_rms_a[15:8];
                        6'd17:   tx_meters_r <= m_snap_rms_b[7:0];
                        6'd18:   tx_meters_r <= m_snap_rms_b[15:8];
                        6'd19:   tx_meters_r <= m_snap_rms_ml[7:0];
                        6'd20:   tx_meters_r <= m_snap_rms_ml[15:8];
                        6'd21:   tx_meters_r <= m_snap_rms_mr[7:0];
                        6'd22:   tx_meters_r <= m_snap_rms_mr[15:8];
                        6'd23:   tx_meters_r <= m_snap_gr_cur[7:0];
                        6'd24:   tx_meters_r <= m_snap_gr_cur[15:8];
                        6'd25:   tx_meters_r <= m_snap_gr_min[7:0];
                        6'd26:   tx_meters_r <= m_snap_gr_min[15:8];
                        6'd27:   tx_meters_r <= m_snap_clip;
                        6'd28:   tx_meters_r <= m_snap_acfg;
                        6'd29:   tx_meters_r <= m_snap_underrun[7:0];
                        6'd30:   tx_meters_r <= m_snap_underrun[15:8];
                        6'd31:   tx_meters_r <= m_snap_overflow[7:0];
                        6'd32:   tx_meters_r <= m_snap_overflow[15:8];
                        6'd33:   tx_meters_r <= m_snap_fft_cnt[7:0];
                        6'd34:   tx_meters_r <= m_snap_fft_cnt[15:8];
                        6'd35:   tx_meters_r <= m_snap_rec_frames[7:0];
                        6'd36:   tx_meters_r <= m_snap_rec_frames[15:8];
                        6'd37:   tx_meters_r <= m_snap_rec_frames[23:16];
                        6'd38:   tx_meters_r <= m_snap_rec_frames[31:24];
                        6'd39:   tx_meters_r <= m_snap_a_pos[7:0];
                        6'd40:   tx_meters_r <= m_snap_a_pos[15:8];
                        6'd41:   tx_meters_r <= m_snap_a_pos[23:16];
                        6'd42:   tx_meters_r <= m_snap_a_pos[31:24];
                        6'd43:   tx_meters_r <= m_snap_b_pos[7:0];
                        6'd44:   tx_meters_r <= m_snap_b_pos[15:8];
                        6'd45:   tx_meters_r <= m_snap_b_pos[23:16];
                        6'd46:   tx_meters_r <= m_snap_b_pos[31:24];
                        default: tx_meters_r <= 8'd0;
                    endcase

                    if (tx_idx < 6'd7) begin
                        case (tx_idx[2:0])
                            3'd0:    tx_hdr_crc_r <= 8'hA5;
                            3'd1:    tx_hdr_crc_r <= 8'h5A;
                            3'd2:    tx_hdr_crc_r <= tx_seq_reg[7:0];
                            3'd3:    tx_hdr_crc_r <= tx_seq_reg[15:8];
                            3'd4:    tx_hdr_crc_r <= tx_rsp_cmd;
                            3'd5:    tx_hdr_crc_r <= tx_pay_len[7:0];
                            default: tx_hdr_crc_r <= tx_pay_len[15:8];
                        endcase
                    end else if (tx_idx == tx_raw_len) begin
                        tx_hdr_crc_r <= tx_crc_acc[7:0];
                    end else begin
                        tx_hdr_crc_r <= tx_crc_acc[15:8];
                    end

                    case (tx_kind)
                        TXK_SHORT2: begin
                            tx_pay_r <= (tx_idx == 6'd7) ? tx_arg0 : tx_arg1;
                        end
                        TXK_PING: begin
                            case (tx_idx)
                                6'd7:    tx_pay_r <= 8'h54;
                                6'd8:    tx_pay_r <= 8'h44;
                                6'd9:    tx_pay_r <= 8'h34;
                                6'd10:   tx_pay_r <= 8'h00;
                                6'd11:   tx_pay_r <= 8'd3;
                                6'd12:   tx_pay_r <= PING_PHASE_BYTE;
                                6'd13:   tx_pay_r <= 8'd72;
                                6'd14:   tx_pay_r <= {7'd0, sdram_init_done_r};
                                6'd15:   tx_pay_r <= 8'd12;
                                6'd16:   tx_pay_r <= 8'd48;
                                6'd17:   tx_pay_r <= PING_CAP_BYTE;
                                default: tx_pay_r <= 8'd0;
                            endcase
                        end
                        TXK_WR_RSP: begin
                            case (tx_idx)
                                6'd7:    tx_pay_r <= tx_arg0;
                                6'd8:    tx_pay_r <= 8'd0;
                                6'd9:    tx_pay_r <= tx_w0[7:0];
                                6'd10:   tx_pay_r <= tx_w0[15:8];
                                6'd11:   tx_pay_r <= tx_w1[7:0];
                                6'd12:   tx_pay_r <= tx_w1[15:8];
                                6'd13:   tx_pay_r <= tx_w1[23:16];
                                default: tx_pay_r <= tx_w1[31:24];
                            endcase
                        end
                        TXK_CRC32_RSP: begin
                            case (tx_idx)
                                6'd7:    tx_pay_r <= tx_arg0;
                                6'd8,
                                6'd9,
                                6'd10:   tx_pay_r <= 8'd0;
                                6'd11:   tx_pay_r <= tx_w0[7:0];
                                6'd12:   tx_pay_r <= tx_w0[15:8];
                                6'd13:   tx_pay_r <= tx_w0[23:16];
                                default: tx_pay_r <= tx_w0[31:24];
                            endcase
                        end
                        TXK_RD_ERR: begin
                            tx_pay_r <= (tx_idx == 6'd7) ? 8'h02 : 8'd0;
                        end
                        TXK_EV_EMPTY: begin
                            case (tx_idx)
                                6'd9:    tx_pay_r <= ev_count[7:0];
                                6'd10:   tx_pay_r <= {5'd0, ev_count[10:8]};
                                default: tx_pay_r <= 8'd0;
                            endcase
                        end
                        TXK_STREAM: begin
                            case (tx_idx)
                                6'd7:    tx_pay_r <= tx_w0[7:0];
                                6'd8:    tx_pay_r <= tx_w0[15:8];
                                6'd9:    tx_pay_r <= tx_w0[23:16];
                                6'd10:   tx_pay_r <= tx_w0[31:24];
                                default: tx_pay_r <= stream_word_reg[7:0];
                            endcase
                        end
                        TXK_EV: begin
                            case (tx_idx)
                                6'd7:    tx_pay_r <= tx_arg0;
                                6'd8:    tx_pay_r <= 8'd0;
                                6'd9:    tx_pay_r <= ev_count[7:0];
                                6'd10:   tx_pay_r <= {5'd0, ev_count[10:8]};
                                default: tx_pay_r <= ev_shift_reg[7:0];
                            endcase
                        end
                        TXK_SPECTRUM: begin
                            case (tx_idx)
                                6'd7:    tx_pay_r <= spec_snap_frame_cnt[7:0];
                                6'd8:    tx_pay_r <= spec_snap_frame_cnt[15:8];
                                6'd9:    tx_pay_r <= spec_snap_flags;
                                6'd10:   tx_pay_r <= spec_snap_clips;
                                6'd11:   tx_pay_r <= spec_snap_gr[7:0];
                                6'd12:   tx_pay_r <= spec_snap_gr[15:8];
                                default: tx_pay_r <= 8'd0;
                            endcase
                        end
                        default: tx_pay_r <= 8'd0;
                    endcase
                    ex_state <= EX_TX_FETCH1;
                end

                EX_TX_FETCH1: begin
                    if (tx_use_hdr_crc_r)      tx_cur_byte <= tx_hdr_crc_r;
                    else if (tx_use_st_lo_r)   tx_cur_byte <= tx_st_lo_r;
                    else if (tx_use_st_hi_r)   tx_cur_byte <= tx_st_hi_r;
                    else if (tx_use_meters_r)  tx_cur_byte <= tx_meters_r;
                    else if (tx_use_spec_r)    tx_cur_byte <= spec_rd_val;
                    else                       tx_cur_byte <= tx_pay_r;

                    if (tx_adv_stream_r) begin
                        if (stream_byte_sel == 2'd3) begin
                            stream_byte_sel <= 2'd0;
                            stream_word_reg <= sec_rd_data;
                            ex_sec_rd_addr  <= ex_sec_rd_addr + 10'd1;
                        end else begin
                            stream_byte_sel <= stream_byte_sel + 2'd1;
                            stream_word_reg <= {8'd0, stream_word_reg[31:8]};
                        end
                    end
                    if (tx_adv_ev_r) begin
                        if (ev_byte_sel == 4'd15) begin
                            ev_byte_sel  <= 4'd0;
                            ev_shift_reg <= ev_rd_data;
                        end else begin
                            ev_byte_sel  <= ev_byte_sel + 4'd1;
                            ev_shift_reg <= {8'd0, ev_shift_reg[127:8]};
                        end
                    end
                    ex_state <= EX_TX_EMIT;
                end

                EX_TX_EMIT: begin
                    if (!tx_fifo_full && !tx_fifo_wr_en) begin
                        tx_fifo_wr_en   <= 1'b1;
                        tx_fifo_wr_data <= tx_cur_byte;
                        if ((tx_idx >= 6'd2) && (tx_idx < tx_raw_len)) begin
                            tx_crc_acc <= crc16_byte(tx_crc_acc, tx_cur_byte);
                        end
                        if (tx_idx + 6'd1 >= tx_total_len) begin
                            if (tx_kind == TXK_STREAM) begin
                                ex_sec_rd_addr <= crc_buf_idx;
                            end else if (tx_kind == TXK_EV) begin
                                ev_rd_addr <= ev_dl_idx[9:0];
                            end
                            if (tx_next_state == EX_STREAM_GAP) begin
                                stream_gap_cyc <= {2'd0, stream_gap_us, 6'd0} + {5'd0, stream_gap_us, 3'd0}; // ~72 cycles/us
                                ex_state       <= EX_TX_WAIT_DONE;
                            end else begin
                                ex_state <= tx_next_state;
                            end
                        end else begin
                            tx_idx   <= tx_idx + 6'd1;
                            ex_state <= EX_TX_FETCH0;
                        end
                    end
                end

                EX_TX_WAIT_DONE: begin
                    if (tx_idle) begin
                        ex_state <= tx_next_state;
                    end
                end

                default: ex_state <= EX_IDLE;
            endcase
        end
    end

endmodule
