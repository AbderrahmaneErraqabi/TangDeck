// Phase 3C Hardware Performance Counter & IEEE CRC-32 Output Digest Unit
// Measures exact 72.000 MHz cycles: latency, initiation interval, busy/idle headroom,
// 48 kHz missed deadlines, stereo clip counts, and running IEEE CRC-32 across Q1.15 stereo outputs.
`timescale 1ns/1ps

module dsp_perf_counters (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               run_clear,
    input  logic               run_active,
    input  logic               tick_48k,
    input  logic               in_accept,
    input  logic               in_ready_now,
    input  logic               out_fire,
    input  logic signed [15:0] out_l_q15,
    input  logic signed [15:0] out_r_q15,
    input  logic               clip_l_evt,
    input  logic               clip_r_evt,
    output logic               crc_busy,
    output logic [31:0]        frame_count,
    output logic [31:0]        missed_deadlines,
    output logic [15:0]        cur_lat_cycles,
    output logic [15:0]        min_lat_cycles,
    output logic [15:0]        max_lat_cycles,
    output logic [15:0]        min_ii_cycles,
    output logic [15:0]        max_ii_cycles,
    output logic [63:0]        total_busy_cycles,
    output logic [63:0]        total_idle_cycles,
    output logic [31:0]        clip_count_l,
    output logic [31:0]        clip_count_r,
    output logic [31:0]        out_crc32
);
    function automatic logic [31:0] crc32_byte(input logic [31:0] c, input logic [7:0] b);
        logic [31:0] x;
        x = c ^ {24'd0, b};
        for (int i = 0; i < 8; i++) begin
            if (x[0]) begin
                x = {1'b0, x[31:1]} ^ 32'hEDB88320;
            end else begin
                x = {1'b0, x[31:1]};
            end
        end
        return x;
    endfunction

    logic        busy;
    logic        have_prev_accept;
    logic [15:0] lat_cnt;
    logic [15:0] ii_cnt;
    logic [31:0] crc_reg;
    logic [31:0] crc_shift;
    logic [2:0]  crc_rem;

    assign crc_busy  = (crc_rem != 3'd0);
    assign out_crc32 = ~crc_reg;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy              <= 1'b0;
            have_prev_accept  <= 1'b0;
            lat_cnt           <= 16'd0;
            ii_cnt            <= 16'd0;
            frame_count       <= 32'd0;
            missed_deadlines  <= 32'd0;
            cur_lat_cycles    <= 16'd0;
            min_lat_cycles    <= 16'hFFFF;
            max_lat_cycles    <= 16'd0;
            min_ii_cycles     <= 16'hFFFF;
            max_ii_cycles     <= 16'd0;
            total_busy_cycles <= 64'd0;
            total_idle_cycles <= 64'd0;
            clip_count_l      <= 32'd0;
            clip_count_r      <= 32'd0;
            crc_reg           <= 32'hFFFFFFFF;
            crc_shift         <= 32'd0;
            crc_rem           <= 3'd0;
        end else if (run_clear) begin
            busy              <= 1'b0;
            have_prev_accept  <= 1'b0;
            lat_cnt           <= 16'd0;
            ii_cnt            <= 16'd0;
            frame_count       <= 32'd0;
            missed_deadlines  <= 32'd0;
            cur_lat_cycles    <= 16'd0;
            min_lat_cycles    <= 16'hFFFF;
            max_lat_cycles    <= 16'd0;
            min_ii_cycles     <= 16'hFFFF;
            max_ii_cycles     <= 16'd0;
            total_busy_cycles <= 64'd0;
            total_idle_cycles <= 64'd0;
            clip_count_l      <= 32'd0;
            clip_count_r      <= 32'd0;
            crc_reg           <= 32'hFFFFFFFF;
            crc_shift         <= 32'd0;
            crc_rem           <= 3'd0;
        end else begin
            // Shift out 4 bytes per output frame: L[7:0], L[15:8], R[7:0], R[15:8]
            if (crc_rem != 3'd0) begin
                crc_reg   <= crc32_byte(crc_reg, crc_shift[7:0]);
                crc_shift <= {8'd0, crc_shift[31:8]};
                crc_rem   <= crc_rem - 3'd1;
            end

            if (run_active) begin
                if (busy || in_accept) begin
                    total_busy_cycles <= total_busy_cycles + 64'd1;
                end else begin
                    total_idle_cycles <= total_idle_cycles + 64'd1;
                end

                if (tick_48k && (busy || !in_ready_now)) begin
                    missed_deadlines <= missed_deadlines + 32'd1;
                end

                if (in_accept) begin
                    if (have_prev_accept) begin
                        if (ii_cnt < min_ii_cycles) min_ii_cycles <= ii_cnt;
                        if (ii_cnt > max_ii_cycles) max_ii_cycles <= ii_cnt;
                    end
                    have_prev_accept <= 1'b1;
                    ii_cnt           <= 16'd1;
                end else if (have_prev_accept && (ii_cnt != 16'hFFFF)) begin
                    ii_cnt <= ii_cnt + 16'd1;
                end
            end

            if (in_accept && !out_fire) begin
                busy    <= 1'b1;
                lat_cnt <= 16'd1;
            end else if (!in_accept && out_fire) begin
                busy <= 1'b0;
            end else if (busy) begin
                if (lat_cnt != 16'hFFFF) lat_cnt <= lat_cnt + 16'd1;
            end

            if (out_fire) begin
                frame_count    <= frame_count + 32'd1;
                cur_lat_cycles <= lat_cnt;
                if (lat_cnt < min_lat_cycles) min_lat_cycles <= lat_cnt;
                if (lat_cnt > max_lat_cycles) max_lat_cycles <= lat_cnt;
                if (clip_l_evt) clip_count_l <= clip_count_l + 32'd1;
                if (clip_r_evt) clip_count_r <= clip_count_r + 32'd1;
                crc_shift <= {out_r_q15[15:8], out_r_q15[7:0], out_l_q15[15:8], out_l_q15[7:0]};
                crc_rem   <= 3'd4;
            end
        end
    end
endmodule
