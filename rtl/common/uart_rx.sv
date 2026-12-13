// Direct bit-period counter UART receiver (8N1) with 3-sample midpoint majority voting
`timescale 1ns/1ps

module uart_rx (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [15:0] cfg_bit_ticks,
    input  logic        rx_pin,
    output logic [7:0]  rx_data,
    output logic        rx_valid,
    output logic        framing_err,
    output logic        rx_busy
);
    localparam logic [15:0] MIN_BIT_TICKS = 16'd6;

    localparam logic [1:0] ST_IDLE  = 2'd0;
    localparam logic [1:0] ST_START = 2'd1;
    localparam logic [1:0] ST_DATA  = 2'd2;
    localparam logic [1:0] ST_STOP  = 2'd3;

    logic [1:0]  state;
    logic        rx_sync1;
    logic        rx_sync2;
    logic        rx_prev;

    logic [15:0] bt;
    logic [15:0] half_bt;
    logic [15:0] tick_cnt;
    logic [2:0]  bit_idx;
    logic [7:0]  shift_reg;
    logic        s0;
    logic        s1;

    logic [15:0] eff_bit_ticks;
    logic        maj3;

    assign eff_bit_ticks = (cfg_bit_ticks < MIN_BIT_TICKS) ? MIN_BIT_TICKS : cfg_bit_ticks;
    assign maj3 = (s0 & s1) | (s1 & rx_sync2) | (s0 & rx_sync2);
    assign rx_busy = (state != ST_IDLE);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state       <= ST_IDLE;
            rx_sync1    <= 1'b1;
            rx_sync2    <= 1'b1;
            rx_prev     <= 1'b1;
            bt          <= 16'd625;
            half_bt     <= 16'd312;
            tick_cnt    <= 16'd0;
            bit_idx     <= 3'd0;
            shift_reg   <= 8'd0;
            s0          <= 1'b1;
            s1          <= 1'b1;
            rx_data     <= 8'd0;
            rx_valid    <= 1'b0;
            framing_err <= 1'b0;
        end else begin
            rx_sync1 <= rx_pin;
            rx_sync2 <= rx_sync1;
            rx_prev  <= rx_sync2;

            rx_valid    <= 1'b0;
            framing_err <= 1'b0;

            case (state)
                ST_IDLE: begin
                    if (rx_prev && !rx_sync2) begin
                        bt       <= eff_bit_ticks;
                        half_bt  <= {1'b0, eff_bit_ticks[15:1]};
                        tick_cnt <= 16'd1;
                        state    <= ST_START;
                    end
                end

                ST_START: begin
                    if (tick_cnt == (half_bt - 16'd1)) begin
                        s0       <= rx_sync2;
                        tick_cnt <= tick_cnt + 16'd1;
                    end else if (tick_cnt == half_bt) begin
                        s1       <= rx_sync2;
                        tick_cnt <= tick_cnt + 16'd1;
                    end else if (tick_cnt == (half_bt + 16'd1)) begin
                        if (maj3 == 1'b0) begin
                            state    <= ST_DATA;
                            bit_idx  <= 3'd0;
                            tick_cnt <= 16'd2;
                        end else begin
                            state <= ST_IDLE;
                        end
                    end else begin
                        tick_cnt <= tick_cnt + 16'd1;
                    end
                end

                ST_DATA: begin
                    if (tick_cnt == (bt - 16'd1)) begin
                        s0       <= rx_sync2;
                        tick_cnt <= tick_cnt + 16'd1;
                    end else if (tick_cnt == bt) begin
                        s1       <= rx_sync2;
                        tick_cnt <= tick_cnt + 16'd1;
                    end else if (tick_cnt == (bt + 16'd1)) begin
                        shift_reg[bit_idx] <= maj3;
                        tick_cnt <= 16'd2;
                        if (bit_idx == 3'd7) begin
                            state <= ST_STOP;
                        end else begin
                            bit_idx <= bit_idx + 3'd1;
                        end
                    end else begin
                        tick_cnt <= tick_cnt + 16'd1;
                    end
                end

                ST_STOP: begin
                    if (tick_cnt == (bt - 16'd1)) begin
                        s0       <= rx_sync2;
                        tick_cnt <= tick_cnt + 16'd1;
                    end else if (tick_cnt == bt) begin
                        s1       <= rx_sync2;
                        tick_cnt <= tick_cnt + 16'd1;
                    end else if (tick_cnt == (bt + 16'd1)) begin
                        if (maj3 == 1'b1) begin
                            rx_data  <= shift_reg;
                            rx_valid <= 1'b1;
                        end else begin
                            framing_err <= 1'b1;
                        end
                        state <= ST_IDLE;
                    end else begin
                        tick_cnt <= tick_cnt + 16'd1;
                    end
                end

                default: begin
                    state <= ST_IDLE;
                end
            endcase
        end
    end
endmodule
