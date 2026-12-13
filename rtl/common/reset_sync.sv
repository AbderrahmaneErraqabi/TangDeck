// Async-assert, synchronous-deassert reset synchronizer
`timescale 1ns/1ps

module reset_sync #(
    parameter int STAGES = 3
) (
    input  logic clk,
    input  logic async_rst_n,
    output logic rst_sync_n
);
    /* verilator lint_off SYNCASYNCNET */
    logic [STAGES-1:0] sync_pipe;
    /* verilator lint_on SYNCASYNCNET */

    always_ff @(posedge clk or negedge async_rst_n) begin
        if (!async_rst_n) begin
            sync_pipe <= '0;
        end else begin
            sync_pipe <= {sync_pipe[STAGES-2:0], 1'b1};
        end
    end

    assign rst_sync_n = sync_pipe[STAGES-1];
endmodule
