// 4-Port Watermark-Priority + Fair Round-Robin SDRAM Arbiter
// Clients:
//   Port 0: Host / BIST / DMA arbitrary R/W (1..64 words, byte-masked)
//   Port 1: Deck A Burst Read Streamer + 256-word BSRAM Prefetch FIFO
//   Port 2: Deck B Burst Read Streamer + 256-word BSRAM Prefetch FIFO
//   Port 3: Stereo Mix Record Burst Write Streamer + 256-word BSRAM Write-Back FIFO
`timescale 1ns/1ps

module sdram_arbiter #(
    parameter int unsigned AUDIO_BURST_LEN = 32
) (
    input  logic        clk,
    input  logic        rst_n,

    // Port 0: Host / BIST / DMA R/W
    input  logic        p0_req_valid,
    output logic        p0_req_ready,
    input  logic        p0_req_we,
    input  logic [20:0] p0_req_addr,
    input  logic [6:0]  p0_req_len,
    output logic        p0_wdata_ack,
    input  logic [31:0] p0_wdata,
    input  logic [3:0]  p0_wdqm,
    output logic        p0_rdata_valid,
    output logic [31:0] p0_rdata,
    output logic        p0_burst_done,

    // Port 1: Deck A Prefetch Read Streamer -> Audio Consumer
    input  logic        p1_enable,
    input  logic        p1_clear,
    input  logic [20:0] p1_base_addr,
    input  logic [21:0] p1_ring_words,
    input  logic        p1_audio_rd_en,
    output logic [31:0] p1_audio_rd_data,
    output logic        p1_audio_empty,
    output logic [8:0]  p1_fifo_level,
    output logic [31:0] p1_words_fetched,
    output logic [15:0] p1_fifo_err_cnt,
    input  logic [21:0] p1_clear_off  = 22'd0,
    input  logic        p1_loop_en    = 1'b0,
    input  logic [21:0] p1_loop_start = 22'd0,
    input  logic [21:0] p1_loop_end   = 22'd0,

    // Port 2: Deck B Prefetch Read Streamer -> Audio Consumer
    input  logic        p2_enable,
    input  logic        p2_clear,
    input  logic [20:0] p2_base_addr,
    input  logic [21:0] p2_ring_words,
    input  logic        p2_audio_rd_en,
    output logic [31:0] p2_audio_rd_data,
    output logic        p2_audio_empty,
    output logic [8:0]  p2_fifo_level,
    output logic [31:0] p2_words_fetched,
    output logic [15:0] p2_fifo_err_cnt,
    input  logic [21:0] p2_clear_off  = 22'd0,
    input  logic        p2_loop_en    = 1'b0,
    input  logic [21:0] p2_loop_start = 22'd0,
    input  logic [21:0] p2_loop_end   = 22'd0,

    // Port 3: Mix Record Write Streamer <- Audio Producer
    input  logic        p3_enable,
    input  logic        p3_clear,
    input  logic [20:0] p3_base_addr,
    input  logic [21:0] p3_ring_words,
    input  logic        p3_audio_wr_en,
    input  logic [31:0] p3_audio_wr_data,
    output logic        p3_audio_full,
    output logic [8:0]  p3_fifo_level,
    output logic [31:0] p3_words_written,
    output logic [15:0] p3_fifo_err_cnt,

    // Downstream gw2ar_sdram_ctrl interface
    input  logic        sdram_init_done,
    output logic        sdram_req_valid,
    input  logic        sdram_req_ready,
    output logic        sdram_req_we,
    output logic [20:0] sdram_req_addr,
    output logic [6:0]  sdram_req_len,
    input  logic        sdram_wdata_ack,
    output logic [31:0] sdram_wdata,
    output logic [3:0]  sdram_wdqm,
    input  logic        sdram_rdata_valid,
    input  logic [31:0] sdram_rdata,
    input  logic        sdram_burst_done
);
    // Stream FIFOs (1 BSRAM each = 3 BSRAM total)
    /* verilator lint_off UNUSEDSIGNAL */
    logic        p1_full_unused, p1_nf_u, p1_uf_u;
    logic        p2_full_unused, p2_nf_u, p2_uf_u;
    logic        p3_empty_unused, p3_nr_u, p3_ur_u;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        p1_need_refill, p1_urgent_refill;
    logic [15:0] p1_ovf, p1_udf;
    logic        p2_need_refill, p2_urgent_refill;
    logic [15:0] p2_ovf, p2_udf;
    logic        p3_need_flush, p3_urgent_flush;
    logic [31:0] p3_fifo_rd_data;
    logic [15:0] p3_ovf, p3_udf;

    logic [1:0] active_port;
    logic       busy;
    logic       p1_discard_burst, p2_discard_burst;

    logic p1_fifo_wr_en, p2_fifo_wr_en, p3_fifo_rd_en;
    assign p1_fifo_wr_en = busy && (active_port == 2'd1) && !p1_discard_burst && !p1_clear && sdram_rdata_valid;
    assign p2_fifo_wr_en = busy && (active_port == 2'd2) && !p2_discard_burst && !p2_clear && sdram_rdata_valid;
    assign p3_fifo_rd_en = busy && (active_port == 2'd3) && sdram_wdata_ack;

    /* verilator lint_off PINCONNECTEMPTY */
    sdram_stream_fifo #(.ADDR_BITS(8), .LOW_WM(128), .URGENT_LOW(64)) u_fifo_p1 (
        .clk           (clk),
        .rst_n         (rst_n),
        .clear         (p1_clear),
        .wr_en         (p1_fifo_wr_en),
        .wr_data       (sdram_rdata),
        .full          (p1_full_unused),
        .rd_en         (p1_audio_rd_en),
        .rd_data       (p1_audio_rd_data),
        .empty         (p1_audio_empty),
        .level         (p1_fifo_level),
        .need_refill   (p1_need_refill),
        .urgent_refill (p1_urgent_refill),
        .need_flush    (p1_nf_u),
        .urgent_flush  (p1_uf_u),
        .overflow_cnt  (p1_ovf),
        .underflow_cnt (p1_udf)
    );

    sdram_stream_fifo #(.ADDR_BITS(8), .LOW_WM(128), .URGENT_LOW(64)) u_fifo_p2 (
        .clk           (clk),
        .rst_n         (rst_n),
        .clear         (p2_clear),
        .wr_en         (p2_fifo_wr_en),
        .wr_data       (sdram_rdata),
        .full          (p2_full_unused),
        .rd_en         (p2_audio_rd_en),
        .rd_data       (p2_audio_rd_data),
        .empty         (p2_audio_empty),
        .level         (p2_fifo_level),
        .need_refill   (p2_need_refill),
        .urgent_refill (p2_urgent_refill),
        .need_flush    (p2_nf_u),
        .urgent_flush  (p2_uf_u),
        .overflow_cnt  (p2_ovf),
        .underflow_cnt (p2_udf)
    );

    sdram_stream_fifo #(.ADDR_BITS(8), .HIGH_WM(32), .URGENT_HIGH(192)) u_fifo_p3 (
        .clk           (clk),
        .rst_n         (rst_n),
        .clear         (p3_clear),
        .wr_en         (p3_audio_wr_en),
        .wr_data       (p3_audio_wr_data),
        .full          (p3_audio_full),
        .rd_en         (p3_fifo_rd_en),
        .rd_data       (p3_fifo_rd_data),
        .empty         (p3_empty_unused),
        .level         (p3_fifo_level),
        .need_refill   (p3_nr_u),
        .urgent_refill (p3_ur_u),
        .need_flush    (p3_need_flush),
        .urgent_flush  (p3_urgent_flush),
        .overflow_cnt  (p3_ovf),
        .underflow_cnt (p3_udf)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    assign p1_fifo_err_cnt = p1_ovf + p1_udf;
    assign p2_fifo_err_cnt = p2_ovf + p2_udf;
    assign p3_fifo_err_cnt = p3_ovf + p3_udf;

    // Registered Ring / loop buffer offsets & burst lengths per streaming port (72 MHz STA pipelined)
    logic [21:0] p1_off, p2_off, p3_off;
    logic [21:0] p1_rem_r, p2_rem_r, p3_rem_r;
    logic [6:0]  p1_burst_len_r, p2_burst_len_r, p3_burst_len_r;
    logic [20:0] p1_next_addr_r, p2_next_addr_r, p3_next_addr_r;
    logic        p1_eff_loop_r, p2_eff_loop_r;
    logic [21:0] p1_end_off_r, p1_wrap_off_r;
    logic [21:0] p2_end_off_r, p2_wrap_off_r;
    logic [2:0]  p1_pipe_wait, p2_pipe_wait, p3_pipe_wait;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p1_eff_loop_r  <= 1'b0;
            p2_eff_loop_r  <= 1'b0;
            p1_end_off_r   <= 22'd1;
            p2_end_off_r   <= 22'd1;
            p1_wrap_off_r  <= 22'd0;
            p2_wrap_off_r  <= 22'd0;
            p1_rem_r       <= 22'd1;
            p2_rem_r       <= 22'd1;
            p3_rem_r       <= 22'd1;
            p1_burst_len_r <= AUDIO_BURST_LEN[6:0];
            p2_burst_len_r <= AUDIO_BURST_LEN[6:0];
            p3_burst_len_r <= AUDIO_BURST_LEN[6:0];
            p1_next_addr_r <= 21'd0;
            p2_next_addr_r <= 21'd0;
            p3_next_addr_r <= 21'd0;
        end else begin
            p1_eff_loop_r  <= p1_loop_en && (p1_loop_end > p1_loop_start) && (p1_loop_end <= p1_ring_words);
            p2_eff_loop_r  <= p2_loop_en && (p2_loop_end > p2_loop_start) && (p2_loop_end <= p2_ring_words);
            p1_end_off_r   <= (p1_eff_loop_r && (p1_off < p1_loop_end)) ? p1_loop_end : p1_ring_words;
            p2_end_off_r   <= (p2_eff_loop_r && (p2_off < p2_loop_end)) ? p2_loop_end : p2_ring_words;
            p1_wrap_off_r  <= p1_eff_loop_r ? p1_loop_start : 22'd0;
            p2_wrap_off_r  <= p2_eff_loop_r ? p2_loop_start : 22'd0;
            p1_rem_r       <= (p1_end_off_r > p1_off) ? (p1_end_off_r - p1_off) : 22'd1;
            p2_rem_r       <= (p2_end_off_r > p2_off) ? (p2_end_off_r - p2_off) : 22'd1;
            p3_rem_r       <= (p3_ring_words > p3_off) ? (p3_ring_words - p3_off) : 22'd1;
            p1_burst_len_r <= (p1_rem_r < AUDIO_BURST_LEN[21:0]) ? p1_rem_r[6:0] : AUDIO_BURST_LEN[6:0];
            p2_burst_len_r <= (p2_rem_r < AUDIO_BURST_LEN[21:0]) ? p2_rem_r[6:0] : AUDIO_BURST_LEN[6:0];
            p3_burst_len_r <= (p3_rem_r < AUDIO_BURST_LEN[21:0]) ? p3_rem_r[6:0] : AUDIO_BURST_LEN[6:0];
            p1_next_addr_r <= p1_base_addr + p1_off[20:0];
            p2_next_addr_r <= p2_base_addr + p2_off[20:0];
            p3_next_addr_r <= p3_base_addr + p3_off[20:0];
        end
    end

    // Port 0 host bypass outputs
    assign p0_wdata_ack   = busy && (active_port == 2'd0) && sdram_wdata_ack;
    assign p0_rdata_valid = busy && (active_port == 2'd0) && sdram_rdata_valid;
    assign p0_rdata       = sdram_rdata;
    assign p0_burst_done  = busy && (active_port == 2'd0) && sdram_burst_done;

    // Write data mux to SDRAM controller
    assign sdram_wdata = (active_port == 2'd0) ? p0_wdata : p3_fifo_rd_data;
    assign sdram_wdqm  = (active_port == 2'd0) ? p0_wdqm  : 4'b0000;

    // Arbitration signals
    logic [3:0] req_vec, urg_vec;
    assign req_vec[0] = p0_req_valid;
    assign req_vec[1] = p1_enable && p1_need_refill && (p1_pipe_wait == 3'd0);
    assign req_vec[2] = p2_enable && p2_need_refill && (p2_pipe_wait == 3'd0);
    assign req_vec[3] = p3_enable && p3_need_flush  && (p3_pipe_wait == 3'd0);

    assign urg_vec[0] = 1'b0;
    assign urg_vec[1] = p1_enable && p1_urgent_refill && (p1_pipe_wait == 3'd0);
    assign urg_vec[2] = p2_enable && p2_urgent_refill && (p2_pipe_wait == 3'd0);
    assign urg_vec[3] = p3_enable && p3_urgent_flush  && (p3_pipe_wait == 3'd0);

    logic [1:0] rr_ptr;
    logic [1:0] win_port;
    logic       have_win;

    always_comb begin
        logic [3:0] mask;
        mask     = (urg_vec != 4'd0) ? urg_vec : req_vec;
        have_win = 1'b0;
        win_port = rr_ptr;
        for (int k = 0; k < 4; k++) begin
            logic [1:0] cand;
            cand = rr_ptr + 2'(k);
            if (!have_win && mask[cand]) begin
                have_win = 1'b1;
                win_port = cand;
            end
        end
    end

    logic       grant_valid;
    logic [1:0] grant_port;
    logic       grant_we;
    logic [20:0] grant_addr;
    logic [6:0] grant_len;
    logic       issuing;
    logic [6:0] cur_burst_words;

    // Wait: if P1/P2/P3 cleared while granted before issue, cancel grant cleanly;
    // also keep P0 request handshaking exact via grant_valid && sdram_req_ready
    assign sdram_req_valid = grant_valid && !busy && sdram_init_done;
    assign sdram_req_we    = grant_we;
    assign sdram_req_addr  = grant_addr;
    assign sdram_req_len   = grant_len;
    assign p0_req_ready    = sdram_req_valid && sdram_req_ready && (grant_port == 2'd0);
    assign issuing         = sdram_req_valid && sdram_req_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy             <= 1'b0;
            grant_valid      <= 1'b0;
            grant_port       <= 2'd0;
            grant_we         <= 1'b0;
            grant_addr       <= 21'd0;
            grant_len        <= 7'd1;
            active_port      <= 2'd0;
            rr_ptr           <= 2'd0;
            cur_burst_words  <= 7'd0;
            p1_discard_burst <= 1'b0;
            p2_discard_burst <= 1'b0;
            p1_off           <= 22'd0;
            p2_off           <= 22'd0;
            p3_off           <= 22'd0;
            p1_pipe_wait     <= 3'd4;
            p2_pipe_wait     <= 3'd4;
            p3_pipe_wait     <= 3'd4;
            p1_words_fetched <= 32'd0;
            p2_words_fetched <= 32'd0;
            p3_words_written <= 32'd0;
        end else begin
            if (!p1_enable) begin
                p1_pipe_wait <= 3'd4;
            end else if (p1_pipe_wait != 3'd0) begin
                p1_pipe_wait <= p1_pipe_wait - 3'd1;
            end
            if (!p2_enable) begin
                p2_pipe_wait <= 3'd4;
            end else if (p2_pipe_wait != 3'd0) begin
                p2_pipe_wait <= p2_pipe_wait - 3'd1;
            end
            if (!p3_enable) begin
                p3_pipe_wait <= 3'd4;
            end else if (p3_pipe_wait != 3'd0) begin
                p3_pipe_wait <= p3_pipe_wait - 3'd1;
            end

            if (p1_clear) begin
                p1_off           <= (p1_clear_off < p1_ring_words) ? p1_clear_off : 22'd0;
                p1_pipe_wait     <= 3'd4;
                p1_words_fetched <= 32'd0;
                if (grant_valid && (grant_port == 2'd1) && !issuing) grant_valid <= 1'b0;
                if ((busy && (active_port == 2'd1) && !sdram_burst_done) || (issuing && (grant_port == 2'd1))) begin
                    p1_discard_burst <= 1'b1;
                end
            end
            if (p2_clear) begin
                p2_off           <= (p2_clear_off < p2_ring_words) ? p2_clear_off : 22'd0;
                p2_pipe_wait     <= 3'd4;
                p2_words_fetched <= 32'd0;
                if (grant_valid && (grant_port == 2'd2) && !issuing) grant_valid <= 1'b0;
                if ((busy && (active_port == 2'd2) && !sdram_burst_done) || (issuing && (grant_port == 2'd2))) begin
                    p2_discard_burst <= 1'b1;
                end
            end
            if (p3_clear) begin
                p3_off           <= 22'd0;
                p3_pipe_wait     <= 3'd4;
                p3_words_written <= 32'd0;
                if (grant_valid && (grant_port == 2'd3) && !issuing) grant_valid <= 1'b0;
            end

            if (issuing) begin
                grant_valid     <= 1'b0;
                busy            <= 1'b1;
                active_port     <= grant_port;
                cur_burst_words <= grant_len;
                rr_ptr          <= grant_port + 2'd1;
            end else if (!busy && !grant_valid && sdram_init_done && have_win) begin
                grant_valid <= 1'b1;
                grant_port  <= win_port;
                case (win_port)
                    2'd0: begin
                        grant_we   <= p0_req_we;
                        grant_addr <= p0_req_addr;
                        grant_len  <= p0_req_len;
                    end
                    2'd1: begin
                        grant_we   <= 1'b0;
                        grant_addr <= p1_next_addr_r;
                        grant_len  <= p1_burst_len_r;
                    end
                    2'd2: begin
                        grant_we   <= 1'b0;
                        grant_addr <= p2_next_addr_r;
                        grant_len  <= p2_burst_len_r;
                    end
                    default: begin
                        grant_we   <= 1'b1;
                        grant_addr <= p3_next_addr_r;
                        grant_len  <= p3_burst_len_r;
                    end
                endcase
            end else if (busy && sdram_burst_done) begin
                busy <= 1'b0;
                case (active_port)
                    2'd1: begin
                        p1_pipe_wait <= 3'd4;
                        if (p1_discard_burst || p1_clear) begin
                            p1_discard_burst <= 1'b0;
                        end else begin
                            logic [21:0] nxt;
                            nxt = p1_off + {15'd0, cur_burst_words};
                            p1_off <= (nxt >= p1_end_off_r) ? p1_wrap_off_r : nxt;
                            p1_words_fetched <= p1_words_fetched + {25'd0, cur_burst_words};
                        end
                    end
                    2'd2: begin
                        p2_pipe_wait <= 3'd4;
                        if (p2_discard_burst || p2_clear) begin
                            p2_discard_burst <= 1'b0;
                        end else begin
                            logic [21:0] nxt;
                            nxt = p2_off + {15'd0, cur_burst_words};
                            p2_off <= (nxt >= p2_end_off_r) ? p2_wrap_off_r : nxt;
                            p2_words_fetched <= p2_words_fetched + {25'd0, cur_burst_words};
                        end
                    end
                    2'd3: begin
                        logic [21:0] nxt;
                        p3_pipe_wait <= 3'd4;
                        nxt = p3_off + {15'd0, cur_burst_words};
                        p3_off <= (nxt >= p3_ring_words) ? 22'd0 : nxt;
                        p3_words_written <= p3_words_written + {25'd0, cur_burst_words};
                    end
                    default: begin end
                endcase
            end
        end
    end
endmodule
