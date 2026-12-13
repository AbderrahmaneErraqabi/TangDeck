// Phase 0 Diagnostic Engine:
// - Direct-counted UART RX/TX with runtime cfg_bit_ticks
// - 512-byte raw loopback FIFO (default MODE_RAW_LOOPBACK)
// - Idle-gap framed command parser ("TDCM" + CMD + ARG0 + ARG1 + CRC16-CCITT)
// - Telemetry & control commands ("TDRP"):
//     0x01 CMD_PING      -> 30-byte status/counters/config frame
//     0x02 CMD_SET_BAUD  -> 10-byte ACK at old baud, then updates cfg_bit_ticks
//     0x03 CMD_CLEAR_ERR -> 8-byte ACK, clears sticky/error counters
//     0x04 CMD_SET_MODE  -> 9-byte ACK, ARG0[0]=0 raw loopback, 1 cmd-only
`timescale 1ns/1ps

module phase0_diag_engine #(
    parameter int unsigned CLK_FREQ_HZ       = 72_000_000,
    parameter logic [15:0] DEFAULT_BIT_TICKS = 16'd625,
    parameter logic [7:0]  CLK_MHZ_ID        = 8'd72,
    parameter int unsigned IDLE_GAP_CYCLES   = 288_000
) (
    input  logic       clk,
    input  logic       rst_n,
    input  logic       uart_rx_pin,
    output logic       uart_tx_pin,
    input  logic       btn_clear_err,
    output logic [5:0] led_on
);
    localparam logic [7:0] CMD_PING      = 8'h01;
    localparam logic [7:0] CMD_SET_BAUD  = 8'h02;
    localparam logic [7:0] CMD_CLEAR_ERR = 8'h03;
    localparam logic [7:0] CMD_SET_MODE  = 8'h04;

    localparam logic [15:0] MIN_CMD_BIT_TICKS = 16'd8;

    localparam int unsigned HEARTBEAT_HALF_CYCLES = (CLK_FREQ_HZ / 2 > 0) ? (CLK_FREQ_HZ / 2) : 1;
    localparam int unsigned ONE_SEC_CYCLES        = (CLK_FREQ_HZ > 0) ? CLK_FREQ_HZ : 1;
    localparam int unsigned LED_PULSE_CYCLES      = (CLK_FREQ_HZ / 20 > 0) ? (CLK_FREQ_HZ / 20) : 1;

    // Runtime UART configuration & mode
    logic [15:0] cfg_bit_ticks;
    logic        mode_cmd_only;

    // UART signals
    logic [7:0]  rx_data;
    logic        rx_valid;
    logic        rx_framing_err;
    logic        rx_busy;

    logic [7:0]  tx_data;
    logic        tx_valid;
    logic        tx_ready;
    logic        tx_busy;

    // Loopback FIFO signals
    logic        fifo_wr_en;
    logic        fifo_rd_en;
    logic [7:0]  fifo_rd_data;
    logic        fifo_empty;
    logic        fifo_ovf_pulse;

    // Counters & LEDs
    logic [31:0] hb_cnt;
    logic        hb_led;
    logic [31:0] sec_cnt;
    logic [31:0] uptime_sec;
    logic [31:0] rx_pulse_cnt;
    logic [31:0] tx_pulse_cnt;
    logic        framing_err_sticky;
    logic [31:0] framing_err_cnt;
    logic [31:0] rx_byte_cnt;
    logic [15:0] fifo_ovf_cnt;
    logic        btn_clr_d1;
    logic        btn_clr_d2;
    logic        btn_clr_pulse;

    // Command parser state
    logic [31:0] rx_idle_cnt;
    logic        cmd_armed;
    logic [3:0]  cmd_byte_idx;
    logic [7:0]  rx_cmd_code;
    logic [7:0]  rx_cmd_arg0;
    logic [7:0]  rx_cmd_arg1;
    logic [7:0]  rx_cmd_crc_hi;

    logic        rx_crc_clr;
    logic        rx_crc_en;
    logic [15:0] rx_crc_out;

    // Pending / active command execution
    logic        cmd_pending;
    logic [7:0]  exec_cmd_code;
    logic [7:0]  exec_arg0;
    logic [7:0]  exec_arg1;
    logic [7:0]  exec_status;

    // Snapshot telemetry for atomic Ping response
    logic [31:0] snap_uptime;
    logic [31:0] snap_ferr_cnt;
    logic [31:0] snap_rx_cnt;
    logic [15:0] snap_ovf_cnt;
    logic [15:0] snap_bit_ticks;
    logic        snap_ferr_sticky;
    logic        snap_mode_cmd_only;

    // Response & TX arbitration state
    localparam logic [2:0] RESP_IDLE       = 3'd0;
    localparam logic [2:0] RESP_WAIT_DRAIN = 3'd1;
    localparam logic [2:0] RESP_SEND_BODY  = 3'd2;
    localparam logic [2:0] RESP_SEND_CRC0  = 3'd3;
    localparam logic [2:0] RESP_SEND_CRC1  = 3'd4;
    localparam logic [2:0] RESP_WAIT_TX    = 3'd5;
    localparam logic [2:0] RESP_BAUD_GUARD = 3'd6;

    logic [2:0]  resp_state;
    logic [4:0]  resp_idx;
    logic [4:0]  resp_body_len;
    logic [7:0]  resp_body_byte;
    logic [15:0] baud_guard_cnt;

    logic        resp_crc_clr;
    logic        resp_crc_en;
    logic [15:0] resp_crc_out;

    localparam logic [1:0] TXA_IDLE       = 2'd0;
    localparam logic [1:0] TXA_FIFO_READ  = 2'd1;
    localparam logic [1:0] TXA_FIFO_ISSUE = 2'd2;
    localparam logic [1:0] TXA_FIFO_BUSY  = 2'd3;
    logic [1:0]  txa_state;

    // Instantiate UART RX & TX
    uart_rx u_uart_rx (
        .clk           (clk),
        .rst_n         (rst_n),
        .cfg_bit_ticks (cfg_bit_ticks),
        .rx_pin        (uart_rx_pin),
        .rx_data       (rx_data),
        .rx_valid      (rx_valid),
        .framing_err   (rx_framing_err),
        .rx_busy       (rx_busy)
    );

    uart_tx u_uart_tx (
        .clk           (clk),
        .rst_n         (rst_n),
        .cfg_bit_ticks (cfg_bit_ticks),
        .tx_data       (tx_data),
        .tx_valid      (tx_valid),
        .tx_ready      (tx_ready),
        .tx_busy       (tx_busy),
        .tx_pin        (uart_tx_pin)
    );

    // 512-byte loopback FIFO
    /* verilator lint_off PINCONNECTEMPTY */
    sync_fifo #(
        .DATA_WIDTH (8),
        .ADDR_BITS  (9)
    ) u_loopback_fifo (
        .clk            (clk),
        .rst_n          (rst_n),
        .wr_en          (fifo_wr_en),
        .wr_data        (rx_data),
        .full           (),
        .rd_en          (fifo_rd_en),
        .rd_data        (fifo_rd_data),
        .empty          (fifo_empty),
        .count          (),
        .overflow_pulse (fifo_ovf_pulse)
    );

    // CRC-16/CCITT-FALSE for RX command check & TX response generation
    crc16_ccitt u_rx_crc (
        .clk      (clk),
        .rst_n    (rst_n),
        .clr      (rx_crc_clr),
        .en       (rx_crc_en),
        .data_in  (rx_data),
        .crc_out  (rx_crc_out),
        .crc_next ()
    );

    crc16_ccitt u_resp_crc (
        .clk      (clk),
        .rst_n    (rst_n),
        .clr      (resp_crc_clr),
        .en       (resp_crc_en),
        .data_in  (resp_body_byte),
        .crc_out  (resp_crc_out),
        .crc_next ()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    assign fifo_wr_en = rx_valid && !mode_cmd_only;
    assign btn_clr_pulse = btn_clr_d1 && !btn_clr_d2;

    // LEDs (active-high outputs; inverted at top-level for active-low LEDs)
    assign led_on[0] = hb_led;
    assign led_on[1] = (rx_pulse_cnt != 32'd0);
    assign led_on[2] = (tx_pulse_cnt != 32'd0);
    assign led_on[3] = framing_err_sticky;
    assign led_on[4] = !mode_cmd_only;
    assign led_on[5] = mode_cmd_only;

    // Heartbeat, uptime, error counters, and activity pulse stretchers
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hb_cnt             <= 32'd0;
            hb_led             <= 1'b0;
            sec_cnt            <= 32'd0;
            uptime_sec         <= 32'd0;
            rx_pulse_cnt       <= 32'd0;
            tx_pulse_cnt       <= 32'd0;
            framing_err_sticky <= 1'b0;
            framing_err_cnt    <= 32'd0;
            rx_byte_cnt        <= 32'd0;
            fifo_ovf_cnt       <= 16'd0;
            btn_clr_d1         <= 1'b0;
            btn_clr_d2         <= 1'b0;
        end else begin
            btn_clr_d1 <= btn_clear_err;
            btn_clr_d2 <= btn_clr_d1;

            // 1 Hz heartbeat
            if (hb_cnt >= (HEARTBEAT_HALF_CYCLES - 1)) begin
                hb_cnt <= 32'd0;
                hb_led <= ~hb_led;
            end else begin
                hb_cnt <= hb_cnt + 32'd1;
            end

            // 1-second uptime counter
            if (sec_cnt >= (ONE_SEC_CYCLES - 1)) begin
                sec_cnt    <= 32'd0;
                uptime_sec <= uptime_sec + 32'd1;
            end else begin
                sec_cnt <= sec_cnt + 32'd1;
            end

            // RX activity stretcher
            if (rx_valid) begin
                rx_pulse_cnt <= LED_PULSE_CYCLES;
                rx_byte_cnt  <= rx_byte_cnt + 32'd1;
            end else if (rx_pulse_cnt != 32'd0) begin
                rx_pulse_cnt <= rx_pulse_cnt - 32'd1;
            end

            // TX activity stretcher
            if (tx_valid && tx_ready) begin
                tx_pulse_cnt <= LED_PULSE_CYCLES;
            end else if (tx_pulse_cnt != 32'd0) begin
                tx_pulse_cnt <= tx_pulse_cnt - 32'd1;
            end

            // Framing error & FIFO overflow tracking
            if (resp_state == RESP_WAIT_DRAIN && fifo_empty && !tx_busy && exec_cmd_code == CMD_CLEAR_ERR) begin
                framing_err_sticky <= 1'b0;
                framing_err_cnt    <= 32'd0;
                fifo_ovf_cnt       <= 16'd0;
            end else begin
                if (rx_framing_err) begin
                    framing_err_sticky <= 1'b1;
                    framing_err_cnt    <= framing_err_cnt + 32'd1;
                end else if (btn_clr_pulse) begin
                    framing_err_sticky <= 1'b0;
                end

                if (fifo_ovf_pulse) begin
                    fifo_ovf_cnt <= fifo_ovf_cnt + 16'd1;
                end
            end
        end
    end

    // Idle-gap framed command detector ("TDCM" + CMD + ARG0 + ARG1 + CRC_HI + CRC_LO)
    always_comb begin
        rx_crc_clr = 1'b0;
        rx_crc_en  = 1'b0;

        if (rx_valid && cmd_armed) begin
            if (cmd_byte_idx == 4'd0) begin
                rx_crc_clr = 1'b1;
                rx_crc_en  = (rx_data == 8'h54);
            end else if (cmd_byte_idx <= 4'd6) begin
                rx_crc_en = 1'b1;
            end
        end else if (rx_idle_cnt >= IDLE_GAP_CYCLES) begin
            rx_crc_clr = 1'b1;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_idle_cnt   <= 32'd0;
            cmd_armed     <= 1'b0;
            cmd_byte_idx  <= 4'd0;
            rx_cmd_code   <= 8'd0;
            rx_cmd_arg0   <= 8'd0;
            rx_cmd_arg1   <= 8'd0;
            rx_cmd_crc_hi <= 8'd0;
            cmd_pending   <= 1'b0;
            exec_cmd_code <= 8'd0;
            exec_arg0     <= 8'd0;
            exec_arg1     <= 8'd0;
        end else begin
            // Clear cmd_pending once response engine picks it up
            if (resp_state == RESP_IDLE && cmd_pending) begin
                cmd_pending <= 1'b0;
            end

            if (rx_valid || rx_busy) begin
                rx_idle_cnt <= 32'd0;
            end else if (rx_idle_cnt < IDLE_GAP_CYCLES) begin
                rx_idle_cnt <= rx_idle_cnt + 32'd1;
            end else if (resp_state == RESP_IDLE && !cmd_pending) begin
                cmd_armed    <= 1'b1;
                cmd_byte_idx <= 4'd0;
            end

            if (rx_valid && cmd_armed) begin
                case (cmd_byte_idx)
                    4'd0: begin
                        if (rx_data == 8'h54) cmd_byte_idx <= 4'd1; // 'T'
                        else cmd_armed <= 1'b0;
                    end
                    4'd1: begin
                        if (rx_data == 8'h44) cmd_byte_idx <= 4'd2; // 'D'
                        else cmd_armed <= 1'b0;
                    end
                    4'd2: begin
                        if (rx_data == 8'h43) cmd_byte_idx <= 4'd3; // 'C'
                        else cmd_armed <= 1'b0;
                    end
                    4'd3: begin
                        if (rx_data == 8'h4D) cmd_byte_idx <= 4'd4; // 'M'
                        else cmd_armed <= 1'b0;
                    end
                    4'd4: begin
                        rx_cmd_code  <= rx_data;
                        cmd_byte_idx <= 4'd5;
                    end
                    4'd5: begin
                        rx_cmd_arg0  <= rx_data;
                        cmd_byte_idx <= 4'd6;
                    end
                    4'd6: begin
                        rx_cmd_arg1  <= rx_data;
                        cmd_byte_idx <= 4'd7;
                    end
                    4'd7: begin
                        rx_cmd_crc_hi <= rx_data;
                        cmd_byte_idx  <= 4'd8;
                    end
                    4'd8: begin
                        cmd_armed    <= 1'b0;
                        cmd_byte_idx <= 4'd0;
                        if ({rx_cmd_crc_hi, rx_data} == rx_crc_out && resp_state == RESP_IDLE && !cmd_pending) begin
                            cmd_pending   <= 1'b1;
                            exec_cmd_code <= rx_cmd_code;
                            exec_arg0     <= rx_cmd_arg0;
                            exec_arg1     <= rx_cmd_arg1;
                        end
                    end
                    default: begin
                        cmd_armed    <= 1'b0;
                        cmd_byte_idx <= 4'd0;
                    end
                endcase
            end
        end
    end

    // Response body length & byte lookup
    always_comb begin
        case (exec_cmd_code)
            CMD_PING:      resp_body_len = 5'd28; // + 2 CRC = 30 bytes
            CMD_SET_BAUD:  resp_body_len = 5'd8;  // + 2 CRC = 10 bytes
            CMD_CLEAR_ERR: resp_body_len = 5'd6;  // + 2 CRC = 8 bytes
            CMD_SET_MODE:  resp_body_len = 5'd7;  // + 2 CRC = 9 bytes
            default:       resp_body_len = 5'd6;  // + 2 CRC = 8 bytes
        endcase
    end

    always_comb begin
        resp_body_byte = 8'h00;
        case (resp_idx)
            5'd0: resp_body_byte = 8'h54; // 'T'
            5'd1: resp_body_byte = 8'h44; // 'D'
            5'd2: resp_body_byte = 8'h52; // 'R'
            5'd3: resp_body_byte = 8'h50; // 'P'
            5'd4: resp_body_byte = exec_cmd_code;
            5'd5: resp_body_byte = exec_status;
            5'd6: begin
                if (exec_cmd_code == CMD_PING)          resp_body_byte = 8'h54; // HW_ID[0] 'T'
                else if (exec_cmd_code == CMD_SET_BAUD) resp_body_byte = exec_arg0;
                else if (exec_cmd_code == CMD_SET_MODE) resp_body_byte = {7'd0, exec_arg0[0]};
            end
            5'd7: begin
                if (exec_cmd_code == CMD_PING)          resp_body_byte = 8'h44; // HW_ID[1] 'D'
                else if (exec_cmd_code == CMD_SET_BAUD) resp_body_byte = exec_arg1;
            end
            5'd8:  resp_body_byte = 8'h20; // HW_ID[2] ' '
            5'd9:  resp_body_byte = 8'h00; // HW_ID[3] '\0'
            5'd10: resp_body_byte = CLK_MHZ_ID;
            5'd11: resp_body_byte = snap_bit_ticks[7:0];
            5'd12: resp_body_byte = snap_bit_ticks[15:8];
            5'd13: resp_body_byte = snap_uptime[7:0];
            5'd14: resp_body_byte = snap_uptime[15:8];
            5'd15: resp_body_byte = snap_uptime[23:16];
            5'd16: resp_body_byte = snap_uptime[31:24];
            5'd17: resp_body_byte = snap_ferr_cnt[7:0];
            5'd18: resp_body_byte = snap_ferr_cnt[15:8];
            5'd19: resp_body_byte = snap_ferr_cnt[23:16];
            5'd20: resp_body_byte = snap_ferr_cnt[31:24];
            5'd21: resp_body_byte = snap_rx_cnt[7:0];
            5'd22: resp_body_byte = snap_rx_cnt[15:8];
            5'd23: resp_body_byte = snap_rx_cnt[23:16];
            5'd24: resp_body_byte = snap_rx_cnt[31:24];
            5'd25: resp_body_byte = {6'd0, snap_ferr_sticky, snap_mode_cmd_only};
            5'd26: resp_body_byte = snap_ovf_cnt[7:0];
            5'd27: resp_body_byte = snap_ovf_cnt[15:8];
            default: resp_body_byte = 8'h00;
        endcase
    end

    // TX Arbitration & Response Serializer
    always_comb begin
        tx_valid     = 1'b0;
        tx_data      = 8'h00;
        resp_crc_clr = 1'b0;
        resp_crc_en  = 1'b0;

        case (resp_state)
            RESP_IDLE: begin
                if (txa_state == TXA_FIFO_ISSUE) begin
                    tx_valid = 1'b1;
                    tx_data  = fifo_rd_data;
                end
            end

            RESP_WAIT_DRAIN: begin
                resp_crc_clr = 1'b1;
                if (txa_state == TXA_FIFO_ISSUE) begin
                    tx_valid = 1'b1;
                    tx_data  = fifo_rd_data;
                end
            end

            RESP_SEND_BODY: begin
                tx_valid    = 1'b1;
                tx_data     = resp_body_byte;
                resp_crc_en = tx_ready;
            end

            RESP_SEND_CRC0: begin
                tx_valid = 1'b1;
                tx_data  = resp_crc_out[15:8];
            end

            RESP_SEND_CRC1: begin
                tx_valid = 1'b1;
                tx_data  = resp_crc_out[7:0];
            end

            default: begin
                tx_valid = 1'b0;
            end
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg_bit_ticks      <= DEFAULT_BIT_TICKS;
            mode_cmd_only      <= 1'b0;
            resp_state         <= RESP_IDLE;
            resp_idx           <= 5'd0;
            exec_status        <= 8'h00;
            baud_guard_cnt     <= 16'd0;
            snap_uptime        <= 32'd0;
            snap_ferr_cnt      <= 32'd0;
            snap_rx_cnt        <= 32'd0;
            snap_ovf_cnt       <= 16'd0;
            snap_bit_ticks     <= DEFAULT_BIT_TICKS;
            snap_ferr_sticky   <= 1'b0;
            snap_mode_cmd_only <= 1'b0;
            txa_state          <= TXA_IDLE;
            fifo_rd_en         <= 1'b0;
        end else begin
            fifo_rd_en <= 1'b0;

            // Loopback FIFO -> UART TX arbiter (active when idle or draining before response)
            if (resp_state == RESP_IDLE || resp_state == RESP_WAIT_DRAIN) begin
                case (txa_state)
                    TXA_IDLE: begin
                        if (!fifo_empty && tx_ready) begin
                            fifo_rd_en <= 1'b1;
                            txa_state  <= TXA_FIFO_READ;
                        end
                    end
                    TXA_FIFO_READ: begin
                        txa_state <= TXA_FIFO_ISSUE;
                    end
                    TXA_FIFO_ISSUE: begin
                        if (tx_ready) begin
                            txa_state <= TXA_FIFO_BUSY;
                        end
                    end
                    TXA_FIFO_BUSY: begin
                        if (tx_ready) begin
                            if (!fifo_empty) begin
                                fifo_rd_en <= 1'b1;
                                txa_state  <= TXA_FIFO_READ;
                            end else begin
                                txa_state <= TXA_IDLE;
                            end
                        end
                    end
                    default: txa_state <= TXA_IDLE;
                endcase
            end else begin
                txa_state <= TXA_IDLE;
            end

            // Command execution & response FSM
            case (resp_state)
                RESP_IDLE: begin
                    if (cmd_pending) begin
                        resp_state <= RESP_WAIT_DRAIN;
                    end
                end

                RESP_WAIT_DRAIN: begin
                    if (fifo_empty && (txa_state == TXA_IDLE) && !tx_busy) begin
                        // Snapshot telemetry & apply side-effects (except SET_BAUD which waits until ACK finishes)
                        snap_uptime        <= uptime_sec;
                        snap_ferr_cnt      <= framing_err_cnt;
                        snap_rx_cnt        <= rx_byte_cnt;
                        snap_ovf_cnt       <= fifo_ovf_cnt;
                        snap_bit_ticks     <= cfg_bit_ticks;
                        snap_ferr_sticky   <= framing_err_sticky;
                        snap_mode_cmd_only <= mode_cmd_only;
                        resp_idx           <= 5'd0;

                        case (exec_cmd_code)
                            CMD_PING: begin
                                exec_status <= 8'h00;
                            end
                            CMD_SET_BAUD: begin
                                if ({exec_arg1, exec_arg0} >= MIN_CMD_BIT_TICKS) begin
                                    exec_status <= 8'h00;
                                end else begin
                                    exec_status <= 8'hEE;
                                end
                            end
                            CMD_CLEAR_ERR: begin
                                exec_status <= 8'h00;
                            end
                            CMD_SET_MODE: begin
                                exec_status   <= 8'h00;
                                mode_cmd_only <= exec_arg0[0];
                            end
                            default: begin
                                exec_status <= 8'hFF;
                            end
                        endcase

                        resp_state <= RESP_SEND_BODY;
                    end
                end

                RESP_SEND_BODY: begin
                    if (tx_ready) begin
                        if ((resp_idx + 5'd1) == resp_body_len) begin
                            resp_state <= RESP_SEND_CRC0;
                        end else begin
                            resp_idx <= resp_idx + 5'd1;
                        end
                    end
                end

                RESP_SEND_CRC0: begin
                    if (tx_ready) begin
                        resp_state <= RESP_SEND_CRC1;
                    end
                end

                RESP_SEND_CRC1: begin
                    if (tx_ready) begin
                        resp_state <= RESP_WAIT_TX;
                    end
                end

                RESP_WAIT_TX: begin
                    if (!tx_busy) begin
                        if (exec_cmd_code == CMD_SET_BAUD && exec_status == 8'h00) begin
                            baud_guard_cnt <= cfg_bit_ticks;
                            resp_state     <= RESP_BAUD_GUARD;
                        end else begin
                            resp_state <= RESP_IDLE;
                        end
                    end
                end

                RESP_BAUD_GUARD: begin
                    if (baud_guard_cnt != 16'd0) begin
                        baud_guard_cnt <= baud_guard_cnt - 16'd1;
                    end else begin
                        cfg_bit_ticks <= {exec_arg1, exec_arg0};
                        resp_state    <= RESP_IDLE;
                    end
                end

                default: begin
                    resp_state <= RESP_IDLE;
                end
            endcase
        end
    end
endmodule
