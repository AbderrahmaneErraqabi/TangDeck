// Hardware sample-indexed control event logger (1024 x 128-bit dual-port BSRAM)
// Latches 128-bit HwEvent128 records with exact 48 kHz rec_frame_idx at application time.
`timescale 1ns/1ps

module hw_event_logger #(
    parameter int DEPTH     = 1024,
    parameter int ADDR_BITS = 10
) (
    input  logic                 clk,
    input  logic                 rst_n,

    input  logic                 clear,
    input  logic                 wr_en,
    input  logic [127:0]         wr_data,

    input  logic [ADDR_BITS-1:0] rd_addr,
    output logic [127:0]         rd_data,

    output logic [ADDR_BITS:0]   event_count,
    output logic [15:0]          overflow_cnt
);

    // Split into four 32-bit arrays to ensure clean Gowin BSRAM inference without mux bloat
    (* syn_ramstyle = "block_ram" *) logic [31:0] mem_w0 [0:DEPTH-1];
    (* syn_ramstyle = "block_ram" *) logic [31:0] mem_w1 [0:DEPTH-1];
    (* syn_ramstyle = "block_ram" *) logic [31:0] mem_w2 [0:DEPTH-1];
    (* syn_ramstyle = "block_ram" *) logic [31:0] mem_w3 [0:DEPTH-1];

    logic [31:0] rd_w0, rd_w1, rd_w2, rd_w3;
    assign rd_data = {rd_w3, rd_w2, rd_w1, rd_w0};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            event_count  <= '0;
            overflow_cnt <= 16'd0;
            rd_w0        <= 32'd0;
            rd_w1        <= 32'd0;
            rd_w2        <= 32'd0;
            rd_w3        <= 32'd0;
        end else begin
            // Synchronous BSRAM read (1-cycle latency)
            rd_w0 <= mem_w0[rd_addr];
            rd_w1 <= mem_w1[rd_addr];
            rd_w2 <= mem_w2[rd_addr];
            rd_w3 <= mem_w3[rd_addr];

            if (clear) begin
                event_count  <= '0;
                overflow_cnt <= 16'd0;
            end else if (wr_en) begin
                if (event_count < DEPTH[ADDR_BITS:0]) begin
                    mem_w0[event_count[ADDR_BITS-1:0]] <= wr_data[31:0];
                    mem_w1[event_count[ADDR_BITS-1:0]] <= wr_data[63:32];
                    mem_w2[event_count[ADDR_BITS-1:0]] <= wr_data[95:64];
                    mem_w3[event_count[ADDR_BITS-1:0]] <= wr_data[127:96];
                    event_count <= event_count + {{ADDR_BITS{1'b0}}, 1'b1};
                end else begin
                    overflow_cnt <= overflow_cnt + 16'd1;
                end
            end
        end
    end

endmodule
