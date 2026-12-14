// Autonomous 48 kHz SDRAM stereo mix recorder via Arbiter Port 3
// Computes IEEE 802.3 CRC-32 matching tangdeck_ref::compute_stereo_crc32 / dsp_perf_counters
`timescale 1ns/1ps

module mix_recorder #(
    parameter logic [20:0] DEFAULT_BASE_ADDR  = 21'd960000,
    parameter logic [21:0] DEFAULT_MAX_FRAMES = 22'd960000
) (
    input  logic        clk,
    input  logic        rst_n,

    // Configuration (latched on ARM or CFG)
    input  logic [20:0] cfg_base_addr,
    input  logic [21:0] cfg_max_frames,

    // Control pulses
    input  logic        arm_pulse,
    input  logic        start_pulse,
    input  logic        stop_pulse,

    // Audio stream from mixer_core (only asserted for real 48 kHz frames)
    input  logic        frame_valid,
    input  logic signed [15:0] master_l_q15,
    input  logic signed [15:0] master_r_q15,

    // SDRAM Arbiter Port 3 interface
    output logic        p3_enable,
    output logic        p3_clear,
    output logic [20:0] p3_base_addr,
    output logic [21:0] p3_ring_words,
    output logic        p3_audio_wr_en,
    output logic [31:0] p3_audio_wr_data,
    input  logic        p3_audio_full,
    input  logic [31:0] p3_words_written,
    input  logic [15:0] p3_fifo_err_cnt,

    // Status outputs
    output logic        rec_armed,
    output logic        rec_active,
    output logic        rec_flushing,
    output logic        rec_done,
    output logic [31:0] rec_frames,
    output logic [31:0] rec_crc32,
    output logic [15:0] rec_ovf_cnt
);

    typedef enum logic [2:0] {
        ST_IDLE       = 3'd0,
        ST_ARMED      = 3'd1,
        ST_ACTIVE     = 3'd2,
        ST_FLUSH_PAD  = 3'd3,
        ST_WAIT_DRAIN = 3'd4,
        ST_DONE       = 3'd5
    } rec_state_t;

    rec_state_t state;
    logic [20:0] active_base_addr;
    logic [21:0] active_max_frames;
    logic [31:0] wr_words_pushed;
    logic [31:0] crc_acc;
    logic [31:0] crc_word_lat;
    logic [1:0]  crc_byte_idx;
    logic        crc_busy;

    function automatic logic [31:0] crc32_byte(input logic [31:0] crc, input logic [7:0] data);
        logic [31:0] c;
        c = crc ^ {24'd0, data};
        for (int i = 0; i < 8; i++) begin
            c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
        end
        return c;
    endfunction

    assign p3_enable     = (state == ST_ACTIVE) || (state == ST_FLUSH_PAD) || (state == ST_WAIT_DRAIN);
    assign p3_base_addr  = active_base_addr;
    // Align arbiter ring size to >= pushed words multiple of 32 so burst_done never wraps prematurely
    assign p3_ring_words = {active_max_frames[21:5], 5'd0} + 22'd64;

    assign rec_armed    = (state == ST_ARMED);
    assign rec_active   = (state == ST_ACTIVE);
    assign rec_flushing = (state == ST_FLUSH_PAD) || (state == ST_WAIT_DRAIN);
    assign rec_done     = (state == ST_DONE);
    assign rec_crc32    = crc_acc ^ 32'hFFFFFFFF;

    // Select current byte for 4-cycle CRC-32 calculation
    logic [7:0] cur_crc_byte;
    always_comb begin
        case (crc_byte_idx)
            2'd0:    cur_crc_byte = crc_word_lat[7:0];
            2'd1:    cur_crc_byte = crc_word_lat[15:8];
            2'd2:    cur_crc_byte = crc_word_lat[23:16];
            default: cur_crc_byte = crc_word_lat[31:24];
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state             <= ST_IDLE;
            p3_clear          <= 1'b0;
            p3_audio_wr_en    <= 1'b0;
            p3_audio_wr_data  <= 32'd0;
            active_base_addr  <= DEFAULT_BASE_ADDR;
            active_max_frames <= DEFAULT_MAX_FRAMES;
            rec_frames        <= 32'd0;
            wr_words_pushed   <= 32'd0;
            crc_acc           <= 32'hFFFFFFFF;
            crc_word_lat      <= 32'd0;
            crc_byte_idx      <= 2'd0;
            crc_busy          <= 1'b0;
            rec_ovf_cnt       <= 16'd0;
        end else begin
            p3_clear       <= 1'b0;
            p3_audio_wr_en <= 1'b0;

            // Sequential 4-cycle CRC-32 engine
            if (crc_busy) begin
                crc_acc <= crc32_byte(crc_acc, cur_crc_byte);
                if (crc_byte_idx == 2'd3) begin
                    crc_busy <= 1'b0;
                end else begin
                    crc_byte_idx <= crc_byte_idx + 2'd1;
                end
            end

            case (state)
                ST_IDLE, ST_DONE: begin
                    if (arm_pulse) begin
                        p3_clear          <= 1'b1;
                        active_base_addr  <= cfg_base_addr;
                        active_max_frames <= (cfg_max_frames == 22'd0) ? DEFAULT_MAX_FRAMES : cfg_max_frames;
                        rec_frames        <= 32'd0;
                        wr_words_pushed   <= 32'd0;
                        crc_acc           <= 32'hFFFFFFFF;
                        crc_busy          <= 1'b0;
                        rec_ovf_cnt       <= 16'd0;
                        state             <= ST_ARMED;
                    end
                end

                ST_ARMED: begin
                    if (arm_pulse) begin
                        p3_clear          <= 1'b1;
                        active_base_addr  <= cfg_base_addr;
                        active_max_frames <= (cfg_max_frames == 22'd0) ? DEFAULT_MAX_FRAMES : cfg_max_frames;
                        rec_frames        <= 32'd0;
                        wr_words_pushed   <= 32'd0;
                        crc_acc           <= 32'hFFFFFFFF;
                        crc_busy          <= 1'b0;
                        rec_ovf_cnt       <= 16'd0;
                    end else if (start_pulse) begin
                        p3_clear        <= 1'b1;
                        rec_frames      <= 32'd0;
                        wr_words_pushed <= 32'd0;
                        crc_acc         <= 32'hFFFFFFFF;
                        crc_busy        <= 1'b0;
                        rec_ovf_cnt     <= 16'd0;
                        state           <= ST_ACTIVE;
                    end
                end

                ST_ACTIVE: begin
                    if (frame_valid) begin
                        logic [31:0] packed_word;
                        packed_word = {master_r_q15, master_l_q15};
                        if (!p3_audio_full) begin
                            p3_audio_wr_en   <= 1'b1;
                            p3_audio_wr_data <= packed_word;
                            wr_words_pushed  <= wr_words_pushed + 32'd1;
                            rec_frames       <= rec_frames + 32'd1;
                            crc_word_lat     <= packed_word;
                            crc_byte_idx     <= 2'd0;
                            crc_busy         <= 1'b1;
                        end else begin
                            rec_ovf_cnt <= rec_ovf_cnt + 16'd1;
                        end

                        if ((rec_frames + 32'd1) >= {10'd0, active_max_frames}) begin
                            state <= ST_FLUSH_PAD;
                        end else if (stop_pulse) begin
                            state <= ST_FLUSH_PAD;
                        end
                    end else if (stop_pulse) begin
                        state <= ST_FLUSH_PAD;
                    end
                end

                ST_FLUSH_PAD: begin
                    if (!crc_busy) begin
                        if (wr_words_pushed[4:0] != 5'd0) begin
                            if (!p3_audio_full && !p3_audio_wr_en) begin
                                p3_audio_wr_en   <= 1'b1;
                                p3_audio_wr_data <= 32'd0;
                                wr_words_pushed  <= wr_words_pushed + 32'd1;
                            end
                        end else begin
                            state <= ST_WAIT_DRAIN;
                        end
                    end
                end

                ST_WAIT_DRAIN: begin
                    if (p3_words_written >= wr_words_pushed) begin
                        if (p3_fifo_err_cnt != 16'd0 && rec_ovf_cnt == 16'd0) begin
                            rec_ovf_cnt <= p3_fifo_err_cnt;
                        end
                        state <= ST_DONE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
