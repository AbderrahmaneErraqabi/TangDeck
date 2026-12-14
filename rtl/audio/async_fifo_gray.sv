// Gray-coded Dual-Clock Asynchronous CDC FIFO (FWFT read)
// Bridges clk_sys (72 MHz) -> clk_i2s (rPLL #2) for 48-bit stereo Q1.23 frames.
`timescale 1ns/1ps

module async_fifo_gray #(
    parameter int DATA_WIDTH = 48,
    parameter int ADDR_BITS  = 4
) (
    input  logic                  wr_clk,
    /* verilator lint_off SYNCASYNCNET */
    input  logic                  wr_rst_n,
    /* verilator lint_on SYNCASYNCNET */
    input  logic                  wr_en,
    input  logic [DATA_WIDTH-1:0] wr_data,
    output logic                  wr_full,
    output logic [ADDR_BITS:0]    wr_level,
    output logic                  wr_overflow_pulse,

    input  logic                  rd_clk,
    /* verilator lint_off SYNCASYNCNET */
    input  logic                  rd_rst_n,
    /* verilator lint_on SYNCASYNCNET */
    input  logic                  rd_en,
    output logic [DATA_WIDTH-1:0] rd_data,
    output logic                  rd_empty,
    output logic                  rd_underrun_pulse
);
    localparam int DEPTH = (1 << ADDR_BITS);

    function automatic logic [ADDR_BITS:0] bin2gray(input logic [ADDR_BITS:0] b);
        bin2gray = b ^ (b >> 1);
    endfunction

    function automatic logic [ADDR_BITS:0] gray2bin(input logic [ADDR_BITS:0] g);
        logic [ADDR_BITS:0] b;
        b[ADDR_BITS] = g[ADDR_BITS];
        for (int i = ADDR_BITS - 1; i >= 0; i--) begin
            b[i] = b[i + 1] ^ g[i];
        end
        gray2bin = b;
    endfunction

    logic [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    logic [ADDR_BITS:0] wr_bin, wr_gray;
    logic [ADDR_BITS:0] rd_bin, rd_gray;

    (* syn_preserve = 1 *) logic [ADDR_BITS:0] rd_gray_w1, rd_gray_w2;
    (* syn_preserve = 1 *) logic [ADDR_BITS:0] wr_gray_r1, wr_gray_r2;

    // Write clock domain
    wire do_wr = wr_en && !wr_full;
    wire [ADDR_BITS:0] wr_bin_nxt  = wr_bin + {{ADDR_BITS{1'b0}}, 1'b1};
    wire [ADDR_BITS:0] wr_gray_nxt = bin2gray(wr_bin_nxt);

    always_ff @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) begin
            wr_bin            <= '0;
            wr_gray           <= '0;
            rd_gray_w1        <= '0;
            rd_gray_w2        <= '0;
            wr_overflow_pulse <= 1'b0;
        end else begin
            rd_gray_w1 <= rd_gray;
            rd_gray_w2 <= rd_gray_w1;
            wr_overflow_pulse <= wr_en && wr_full;

            if (do_wr) begin
                mem[wr_bin[ADDR_BITS-1:0]] <= wr_data;
                wr_bin  <= wr_bin_nxt;
                wr_gray <= wr_gray_nxt;
            end
        end
    end

    assign wr_full  = (wr_gray == {~rd_gray_w2[ADDR_BITS:ADDR_BITS-1], rd_gray_w2[ADDR_BITS-2:0]});
    assign wr_level = wr_bin - gray2bin(rd_gray_w2);

    // Read clock domain (FWFT)
    wire do_rd = rd_en && !rd_empty;
    wire [ADDR_BITS:0] rd_bin_nxt  = rd_bin + {{ADDR_BITS{1'b0}}, 1'b1};
    wire [ADDR_BITS:0] rd_gray_nxt = bin2gray(rd_bin_nxt);

    always_ff @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            rd_bin            <= '0;
            rd_gray           <= '0;
            wr_gray_r1        <= '0;
            wr_gray_r2        <= '0;
            rd_underrun_pulse <= 1'b0;
        end else begin
            wr_gray_r1 <= wr_gray;
            wr_gray_r2 <= wr_gray_r1;
            rd_underrun_pulse <= rd_en && rd_empty;

            if (do_rd) begin
                rd_bin  <= rd_bin_nxt;
                rd_gray <= rd_gray_nxt;
            end
        end
    end

    assign rd_empty = (rd_gray == wr_gray_r2);
    assign rd_data  = mem[rd_bin[ADDR_BITS-1:0]];

endmodule
