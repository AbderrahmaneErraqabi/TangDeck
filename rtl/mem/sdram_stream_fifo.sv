// Zero-Bubble First-Word Fall-Through (FWFT) 32-bit BSRAM-Backed SDRAM Stream FIFO
// Default depth = 256 words (1 Gowin SDPB BSRAM) + 2-word output staging for 1 word/clock streaming.
`timescale 1ns/1ps

module sdram_stream_fifo #(
    parameter int DATA_WIDTH  = 32,
    parameter int ADDR_BITS   = 8,
    parameter int LOW_WM      = 128,
    parameter int URGENT_LOW  = 64,
    parameter int HIGH_WM     = 32,
    parameter int URGENT_HIGH = 192
) (
    input  logic                  clk,
    input  logic                  rst_n,
    input  logic                  clear,
    input  logic                  wr_en,
    input  logic [DATA_WIDTH-1:0] wr_data,
    output logic                  full,
    input  logic                  rd_en,
    output logic [DATA_WIDTH-1:0] rd_data,
    output logic                  empty,
    output logic [ADDR_BITS:0]    level,
    output logic                  need_refill,
    output logic                  urgent_refill,
    output logic                  need_flush,
    output logic                  urgent_flush,
    output logic [15:0]           overflow_cnt,
    output logic [15:0]           underflow_cnt
);
    localparam int DEPTH = (1 << ADDR_BITS);

    logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];
    logic [ADDR_BITS-1:0]  wr_ptr;
    logic [ADDR_BITS-1:0]  rd_ptr;
    logic [ADDR_BITS:0]    raw_cnt;

    // 2-word FWFT output queue + 1-cycle BSRAM read pipeline
    logic [DATA_WIDTH-1:0] q0, q1;
    logic [1:0]            q_cnt;
    logic                  bsram_valid_d1;
    logic [DATA_WIDTH-1:0] bsram_rd_data;

    logic [ADDR_BITS:0]    total_level;
    logic                  do_wr, do_pop, do_bsram_rd;
    logic [1:0]            out_occup;

    assign total_level   = raw_cnt + {{(ADDR_BITS-1){1'b0}}, q_cnt} + {{ADDR_BITS{1'b0}}, bsram_valid_d1};
    assign level         = total_level;
    assign full          = (total_level >= DEPTH[ADDR_BITS:0]);
    assign empty         = (q_cnt == 2'd0);
    assign rd_data       = q0;

    assign need_refill   = need_refill_q;
    assign urgent_refill = urgent_refill_q;
    assign need_flush    = need_flush_q;
    assign urgent_flush  = urgent_flush_q;

    logic need_refill_q, urgent_refill_q, need_flush_q, urgent_flush_q;

    assign do_wr  = wr_en && !full;
    assign do_pop = rd_en && (q_cnt != 2'd0);

    // Maintain up to 2 words in (q_cnt + in-flight BSRAM read) after accounting for current pop
    assign out_occup   = q_cnt + {1'b0, bsram_valid_d1} - {1'b0, do_pop};
    assign do_bsram_rd = (raw_cnt != '0) && (out_occup < 2'd2);

    always_ff @(posedge clk) begin
        if (do_wr) begin
            mem[wr_ptr] <= wr_data;
        end
        if (do_bsram_rd) begin
            bsram_rd_data <= mem[rd_ptr];
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr         <= '0;
            rd_ptr         <= '0;
            raw_cnt        <= '0;
            q0             <= '0;
            q1             <= '0;
            q_cnt          <= 2'd0;
            bsram_valid_d1  <= 1'b0;
            need_refill_q   <= 1'b1;
            urgent_refill_q <= 1'b1;
            need_flush_q    <= 1'b0;
            urgent_flush_q  <= 1'b0;
            overflow_cnt    <= 16'd0;
            underflow_cnt   <= 16'd0;
        end else if (clear) begin
            wr_ptr          <= '0;
            rd_ptr          <= '0;
            raw_cnt         <= '0;
            q0              <= '0;
            q1              <= '0;
            q_cnt           <= 2'd0;
            bsram_valid_d1  <= 1'b0;
            need_refill_q   <= 1'b1;
            urgent_refill_q <= 1'b1;
            need_flush_q    <= 1'b0;
            urgent_flush_q  <= 1'b0;
            overflow_cnt    <= 16'd0;
            underflow_cnt   <= 16'd0;
        end else begin
            need_refill_q   <= (total_level <= LOW_WM[ADDR_BITS:0]);
            urgent_refill_q <= (total_level <= URGENT_LOW[ADDR_BITS:0]);
            need_flush_q    <= (total_level >= HIGH_WM[ADDR_BITS:0]);
            urgent_flush_q  <= (total_level >= URGENT_HIGH[ADDR_BITS:0]);
            if (wr_en && full && (overflow_cnt != 16'hFFFF)) begin
                overflow_cnt <= overflow_cnt + 16'd1;
            end
            if (rd_en && empty && (underflow_cnt != 16'hFFFF)) begin
                underflow_cnt <= underflow_cnt + 16'd1;
            end

            if (do_wr) begin
                wr_ptr <= wr_ptr + {{ADDR_BITS-1{1'b0}}, 1'b1};
            end
            if (do_bsram_rd) begin
                rd_ptr <= rd_ptr + {{ADDR_BITS-1{1'b0}}, 1'b1};
            end

            case ({do_wr, do_bsram_rd})
                2'b10:   raw_cnt <= raw_cnt + {{ADDR_BITS{1'b0}}, 1'b1};
                2'b01:   raw_cnt <= raw_cnt - {{ADDR_BITS{1'b0}}, 1'b1};
                default: raw_cnt <= raw_cnt;
            endcase

            bsram_valid_d1 <= do_bsram_rd;

            case ({do_pop, bsram_valid_d1})
                2'b10: begin
                    q0    <= q1;
                    q_cnt <= q_cnt - 2'd1;
                end
                2'b01: begin
                    if (q_cnt == 2'd0) q0 <= bsram_rd_data;
                    else               q1 <= bsram_rd_data;
                    q_cnt <= q_cnt + 2'd1;
                end
                2'b11: begin
                    if (q_cnt == 2'd1) begin
                        q0 <= bsram_rd_data;
                    end else begin
                        q0 <= q1;
                        q1 <= bsram_rd_data;
                    end
                    q_cnt <= q_cnt;
                end
                default: q_cnt <= q_cnt;
            endcase
        end
    end
endmodule
