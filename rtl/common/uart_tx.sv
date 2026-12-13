// Direct bit-period counter UART transmitter (8N1, LSB-first)
`timescale 1ns/1ps

module uart_tx (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [15:0] cfg_bit_ticks,
    input  logic [7:0]  tx_data,
    input  logic        tx_valid,
    output logic        tx_ready,
    output logic        tx_busy,
    output logic        tx_pin
);
    localparam logic [15:0] MIN_BIT_TICKS = 16'd4;

    localparam logic ST_IDLE   = 1'b0;
    localparam logic ST_ACTIVE = 1'b1;

    logic        state;
    logic [15:0] bit_ticks;
    logic [15:0] tick_cnt;
    logic [3:0]  bit_idx;
    logic [8:0]  shift_reg;

    logic [15:0] eff_bit_ticks;
    assign eff_bit_ticks = (cfg_bit_ticks < MIN_BIT_TICKS) ? MIN_BIT_TICKS : cfg_bit_ticks;

    assign tx_ready = (state == ST_IDLE);
    assign tx_busy  = (state != ST_IDLE);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= ST_IDLE;
            bit_ticks <= 16'd625;
            tick_cnt  <= 16'd0;
            bit_idx   <= 4'd0;
            shift_reg <= 9'h1FF;
            tx_pin    <= 1'b1;
        end else begin
            case (state)
                ST_IDLE: begin
                    tx_pin <= 1'b1;
                    if (tx_valid) begin
                        bit_ticks <= eff_bit_ticks;
                        shift_reg <= {1'b1, tx_data};
                        tick_cnt  <= 16'd0;
                        bit_idx   <= 4'd0;
                        tx_pin    <= 1'b0;
                        state     <= ST_ACTIVE;
                    end
                end

                ST_ACTIVE: begin
                    if (tick_cnt == (bit_ticks - 16'd1)) begin
                        tick_cnt <= 16'd0;
                        if (bit_idx == 4'd9) begin
                            state  <= ST_IDLE;
                            tx_pin <= 1'b1;
                        end else begin
                            bit_idx   <= bit_idx + 4'd1;
                            shift_reg <= {1'b1, shift_reg[8:1]};
                            tx_pin    <= shift_reg[0];
                        end
                    end else begin
                        tick_cnt <= tick_cnt + 16'd1;
                    end
                end

                default: begin
                    state  <= ST_IDLE;
                    tx_pin <= 1'b1;
                end
            endcase
        end
    end
endmodule
