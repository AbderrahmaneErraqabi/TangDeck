// Byte-wise CRC-16/CCITT-FALSE (polynomial 0x1021, initial value 0xFFFF)
`timescale 1ns/1ps

module crc16_ccitt (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        clr,
    input  logic        en,
    input  logic [7:0]  data_in,
    output logic [15:0] crc_out,
    output logic [15:0] crc_next
);
    function automatic logic [15:0] crc16_step(
        input logic [15:0] crc_in,
        input logic [7:0]  d
    );
        logic [15:0] c;
        integer i;
        begin
            c = crc_in ^ {d, 8'h00};
            for (i = 0; i < 8; i = i + 1) begin
                if (c[15]) begin
                    c = {c[14:0], 1'b0} ^ 16'h1021;
                end else begin
                    c = {c[14:0], 1'b0};
                end
            end
            crc16_step = c;
        end
    endfunction

    logic [15:0] crc_base;
    assign crc_base = clr ? 16'hFFFF : crc_out;
    assign crc_next = en ? crc16_step(crc_base, data_in) : crc_base;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            crc_out <= 16'hFFFF;
        end else if (clr && !en) begin
            crc_out <= 16'hFFFF;
        end else if (clr || en) begin
            crc_out <= crc_next;
        end
    end
endmodule
