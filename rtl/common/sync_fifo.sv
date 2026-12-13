// Parameterized synchronous single-clock FIFO (1-cycle read latency, BSRAM-friendly)
`timescale 1ns/1ps

module sync_fifo #(
    parameter int DATA_WIDTH = 8,
    parameter int ADDR_BITS  = 9
) (
    input  logic                  clk,
    input  logic                  rst_n,
    input  logic                  wr_en,
    input  logic [DATA_WIDTH-1:0] wr_data,
    output logic                  full,
    input  logic                  rd_en,
    output logic [DATA_WIDTH-1:0] rd_data,
    output logic                  empty,
    output logic [ADDR_BITS:0]    count,
    output logic                  overflow_pulse
);
    localparam int DEPTH = (1 << ADDR_BITS);

    logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];
    logic [ADDR_BITS-1:0]  wr_ptr;
    logic [ADDR_BITS-1:0]  rd_ptr;

    logic do_write;
    logic do_read;

    assign full     = (count == DEPTH[ADDR_BITS:0]);
    assign empty    = (count == {ADDR_BITS+1{1'b0}});
    assign do_write = wr_en && !full;
    assign do_read  = rd_en && !empty;

    // Dedicated synchronous RAM block without async reset for Gowin BSRAM (SDPB) inference
    always_ff @(posedge clk) begin
        if (do_write) begin
            mem[wr_ptr] <= wr_data;
        end
        if (do_read) begin
            rd_data <= mem[rd_ptr];
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr         <= '0;
            rd_ptr         <= '0;
            count          <= '0;
            overflow_pulse <= 1'b0;
        end else begin
            overflow_pulse <= wr_en && full;

            if (do_write) begin
                wr_ptr <= wr_ptr + {{ADDR_BITS-1{1'b0}}, 1'b1};
            end

            if (do_read) begin
                rd_ptr <= rd_ptr + {{ADDR_BITS-1{1'b0}}, 1'b1};
            end

            case ({do_write, do_read})
                2'b10:   count <= count + {{ADDR_BITS{1'b0}}, 1'b1};
                2'b01:   count <= count - {{ADDR_BITS{1'b0}}, 1'b1};
                default: count <= count;
            endcase
        end
    end
endmodule
