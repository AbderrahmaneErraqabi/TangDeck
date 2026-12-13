// TangDeck Phase 3A Continuous USB Streaming Benchmark Engine
// Supports runtime SET_BAUD (with auto-revert watchdog), SET_STREAM_CFG, fire-and-forget SET_CTRL,
// GET_STATS, and continuous CRC-16 framed 0xAA 0x55 packet generation into deep BSRAM TX FIFO.
`timescale 1ns/1ps

module stream_bench_engine #(
    parameter logic [7:0]  CLK_MHZ_ID         = 8'd72,
    parameter logic [15:0] DEFAULT_BIT_TICKS  = 16'd24,
    parameter int unsigned BAUD_REVERT_CYCLES = 144_000_000,
    parameter int unsigned RX_TIMEOUT_CYCLES  = 720_000
) (
    input  logic        clk,
    input  logic        rst_n,
    // RX sync_fifo interface (1-cycle read latency)
    input  logic        rx_fifo_empty,
    output logic        rx_fifo_rd_en,
    input  logic [7:0]  rx_fifo_rd_data,
    // TX sync_fifo interface (4096-byte deep BSRAM FIFO)
    input  logic        tx_fifo_full,
    input  logic        tx_fifo_empty,
    input  logic [12:0] tx_fifo_count,
    output logic        tx_fifo_wr_en,
    output logic [7:0]  tx_fifo_wr_data,
    input  logic        tx_uart_busy,
    // Runtime UART baud & pacing controls
    output logic [15:0] cfg_bit_ticks,
    output logic [15:0] cfg_inter_byte_ticks,
    // Error strobes
    input  logic        uart_framing_err,
    input  logic        rx_fifo_overflow,
    input  logic        tx_fifo_overflow,
    // Status indicators
    output logic        stream_active,
    output logic        ctrl_rx_pulse,
    output logic        err_latched
);
    localparam logic [31:0] HW_ID_CONST = 32'h54443342; // "TD3B"
    localparam logic [7:0]  PROTO_VER   = 8'h01;
    localparam logic [7:0]  MAX_RX_PAY  = 8'd16;

    // Decoupled RX command parser FSM
    typedef enum logic [3:0] {
        RX_SYNC0   = 4'd0,
        RX_SYNC1   = 4'd1,
        RX_VER     = 4'd2,
        RX_CMD     = 4'd3,
        RX_SEQ     = 4'd4,
        RX_LEN     = 4'd5,
        RX_PAYLOAD = 4'd6,
        RX_CRC_HI  = 4'd7,
        RX_CRC_LO  = 4'd8,
        RX_CHECK   = 4'd9
    } rx_state_t;

    // TX generator & reply arbiter FSM
    typedef enum logic [1:0] {
        TX_IDLE      = 2'd0,
        TX_REPLY     = 2'd1,
        TX_STREAM    = 2'd2,
        TX_WAIT_BAUD = 2'd3
    } tx_state_t;

    rx_state_t rx_state;
    tx_state_t tx_state;

    // 1-cycle RX FIFO read handshake
    logic rx_fetch_pending;
    logic in_rx_state;
    logic rx_byte_valid;

    assign in_rx_state   = (rx_state <= RX_CRC_LO);
    assign rx_fifo_rd_en = in_rx_state && !rx_fifo_empty && !rx_fetch_pending;
    assign rx_byte_valid = rx_fetch_pending;

    // RX parser storage
    logic [7:0]  rx_buf [0:15];
    logic [7:0]  rx_ver;
    logic [7:0]  rx_cmd;
    logic [7:0]  rx_seq;
    logic [7:0]  rx_len;
    logic [3:0]  rx_pay_idx;
    logic [7:0]  rx_crc_hi;
    logic [7:0]  rx_crc_lo;
    logic [31:0] rx_timeout_cnt;

    // Dedicated RX CRC-16
    logic        rx_crc_clr;
    logic        rx_crc_en;
    logic [7:0]  rx_crc_data;
    logic [15:0] rx_crc_out;
    logic [15:0] rx_crc_next_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    crc16_ccitt u_rx_crc (
        .clk     (clk),
        .rst_n   (rst_n),
        .clr     (rx_crc_clr),
        .en      (rx_crc_en),
        .data_in (rx_crc_data),
        .crc_out (rx_crc_out),
        .crc_next(rx_crc_next_unused)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    always_comb begin
        rx_crc_clr  = 1'b0;
        rx_crc_en   = 1'b0;
        rx_crc_data = rx_fifo_rd_data;
        if (rx_byte_valid) begin
            if (rx_state == RX_VER) begin
                rx_crc_clr = 1'b1;
                rx_crc_en  = 1'b1;
            end else if ((rx_state == RX_CMD) || (rx_state == RX_SEQ) || (rx_state == RX_LEN) || (rx_state == RX_PAYLOAD)) begin
                rx_crc_en  = 1'b1;
            end
        end
    end

    // Dedicated TX CRC-16
    logic        tx_crc_clr;
    logic        tx_crc_en;
    logic [7:0]  tx_crc_data;
    logic [15:0] tx_crc_out;
    logic [15:0] tx_crc_next_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    crc16_ccitt u_tx_crc (
        .clk     (clk),
        .rst_n   (rst_n),
        .clr     (tx_crc_clr),
        .en      (tx_crc_en),
        .data_in (tx_crc_data),
        .crc_out (tx_crc_out),
        .crc_next(tx_crc_next_unused)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // Stream & command state
    logic        stream_en;
    logic [7:0]  cfg_pay_len_m1;
    logic [31:0] cfg_pkt_period;
    logic        cfg_ramp_mode;
    logic [15:0] stream_seq16;
    logic [31:0] pkt_period_cnt;
    logic        pkt_due_pending;

    // Baud watchdog state
    logic        baud_switch_req;
    logic [15:0] pending_bit_ticks;
    logic        baud_confirm_pending;
    logic [31:0] baud_revert_cnt;
    logic [7:0]  baud_guard_cnt;

    // Pending control reply (0xAA 0x56)
    logic       reply_pending;
    logic [7:0] reply_cmd;
    logic [7:0] reply_seq;
    logic [7:0] reply_len;
    logic [7:0] reply_buf [0:23];
    logic [7:0] tx_reply_idx;

    // Telemetry counters
    logic [31:0] tx_pkts_sent;
    logic [31:0] tx_fifo_ovf_cnt;
    logic [31:0] ctrl_rx_cnt;
    logic [31:0] ctrl_crc_err_cnt;
    logic [31:0] uart_framing_err_cnt;
    logic [31:0] rx_fifo_ovf_cnt;
    logic        sticky_tx_ovf;
    logic        sticky_crc_err;
    logic        sticky_fram_err;
    logic        sticky_rx_ovf;

    // TX stream state
    logic [8:0]  tx_strm_idx;
    logic [15:0] tx_strm_seq_latched;
    logic [7:0]  tx_strm_flags_latched;
    logic [7:0]  tx_strm_len_m1_latched;
    logic [15:0] tx_strm_lfsr;

    logic [8:0]  strm_pay_len;
    assign strm_pay_len = {1'b0, tx_strm_len_m1_latched} + 9'd1;

    logic [12:0] tx_fifo_space;
    logic [12:0] req_fifo_space;
    assign tx_fifo_space  = 13'd4096 - tx_fifo_count;
    assign req_fifo_space = {5'd0, cfg_pay_len_m1} + 13'd16;

    assign stream_active = stream_en;
    assign err_latched   = sticky_tx_ovf || sticky_crc_err || sticky_fram_err || sticky_rx_ovf;

    // TX data & CRC mux
    logic [7:0] strm_pay_byte;
    logic [7:0] tx_strm_pay_off;
    logic [7:0] tx_rep_pay_off;
    assign tx_strm_pay_off = tx_strm_idx[7:0] - 8'd6;
    assign tx_rep_pay_off  = tx_reply_idx - 8'd6;

    always_comb begin
        strm_pay_byte = cfg_ramp_mode
            ? (tx_strm_seq_latched[7:0] + tx_strm_pay_off)
            : (tx_strm_lfsr[7:0] ^ tx_strm_pay_off);

        tx_fifo_wr_en   = 1'b0;
        tx_fifo_wr_data = 8'h00;
        tx_crc_clr      = 1'b0;
        tx_crc_en       = 1'b0;
        tx_crc_data     = 8'h00;

        if ((tx_state == TX_REPLY) && !tx_fifo_full) begin
            tx_fifo_wr_en = 1'b1;
            if (tx_reply_idx == 8'd0) begin
                tx_fifo_wr_data = 8'hAA;
            end else if (tx_reply_idx == 8'd1) begin
                tx_fifo_wr_data = 8'h56;
            end else if (tx_reply_idx == 8'd2) begin
                tx_fifo_wr_data = PROTO_VER;
                tx_crc_clr      = 1'b1;
                tx_crc_en       = 1'b1;
            end else if (tx_reply_idx == 8'd3) begin
                tx_fifo_wr_data = reply_cmd;
                tx_crc_en       = 1'b1;
            end else if (tx_reply_idx == 8'd4) begin
                tx_fifo_wr_data = reply_seq;
                tx_crc_en       = 1'b1;
            end else if (tx_reply_idx == 8'd5) begin
                tx_fifo_wr_data = reply_len;
                tx_crc_en       = 1'b1;
            end else if (tx_reply_idx < (8'd6 + reply_len)) begin
                tx_fifo_wr_data = (tx_rep_pay_off <= 8'd23) ? reply_buf[tx_rep_pay_off[4:0]] : 8'h00;
                tx_crc_en       = 1'b1;
            end else if (tx_reply_idx == (8'd6 + reply_len)) begin
                tx_fifo_wr_data = tx_crc_out[15:8];
            end else begin
                tx_fifo_wr_data = tx_crc_out[7:0];
            end
            tx_crc_data = tx_fifo_wr_data;
        end else if ((tx_state == TX_STREAM) && !tx_fifo_full) begin
            tx_fifo_wr_en = 1'b1;
            if (tx_strm_idx == 9'd0) begin
                tx_fifo_wr_data = 8'hAA;
            end else if (tx_strm_idx == 9'd1) begin
                tx_fifo_wr_data = 8'h55;
            end else if (tx_strm_idx == 9'd2) begin
                tx_fifo_wr_data = tx_strm_seq_latched[7:0];
                tx_crc_clr      = 1'b1;
                tx_crc_en       = 1'b1;
            end else if (tx_strm_idx == 9'd3) begin
                tx_fifo_wr_data = tx_strm_seq_latched[15:8];
                tx_crc_en       = 1'b1;
            end else if (tx_strm_idx == 9'd4) begin
                tx_fifo_wr_data = tx_strm_flags_latched;
                tx_crc_en       = 1'b1;
            end else if (tx_strm_idx == 9'd5) begin
                tx_fifo_wr_data = tx_strm_len_m1_latched;
                tx_crc_en       = 1'b1;
            end else if (tx_strm_idx < (9'd6 + strm_pay_len)) begin
                tx_fifo_wr_data = strm_pay_byte;
                tx_crc_en       = 1'b1;
            end else if (tx_strm_idx == (9'd6 + strm_pay_len)) begin
                tx_fifo_wr_data = tx_crc_out[15:8];
            end else begin
                tx_fifo_wr_data = tx_crc_out[7:0];
            end
            tx_crc_data = tx_fifo_wr_data;
        end
    end

    logic [15:0] cmd_bit_ticks_req;
    assign cmd_bit_ticks_req = {rx_buf[1], rx_buf[0]};

    integer i;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_state               <= RX_SYNC0;
            tx_state               <= TX_IDLE;
            rx_fetch_pending       <= 1'b0;
            rx_ver                 <= 8'h00;
            rx_cmd                 <= 8'h00;
            rx_seq                 <= 8'h00;
            rx_len                 <= 8'h00;
            rx_pay_idx             <= 4'd0;
            rx_crc_hi              <= 8'h00;
            rx_crc_lo              <= 8'h00;
            rx_timeout_cnt         <= 32'd0;
            cfg_bit_ticks          <= DEFAULT_BIT_TICKS;
            cfg_inter_byte_ticks   <= 16'd0;
            stream_en              <= 1'b0;
            cfg_pay_len_m1         <= 8'd127; // default 128 B
            cfg_pkt_period         <= 32'd0;
            cfg_ramp_mode          <= 1'b0;
            stream_seq16           <= 16'd0;
            pkt_period_cnt         <= 32'd0;
            pkt_due_pending        <= 1'b0;
            baud_switch_req        <= 1'b0;
            pending_bit_ticks      <= DEFAULT_BIT_TICKS;
            baud_confirm_pending   <= 1'b0;
            baud_revert_cnt        <= 32'd0;
            baud_guard_cnt         <= 8'd0;
            reply_pending          <= 1'b0;
            reply_cmd              <= 8'h00;
            reply_seq              <= 8'h00;
            reply_len              <= 8'd0;
            tx_reply_idx           <= 8'd0;
            tx_pkts_sent           <= 32'd0;
            tx_fifo_ovf_cnt        <= 32'd0;
            ctrl_rx_cnt            <= 32'd0;
            ctrl_crc_err_cnt       <= 32'd0;
            uart_framing_err_cnt   <= 32'd0;
            rx_fifo_ovf_cnt        <= 32'd0;
            sticky_tx_ovf          <= 1'b0;
            sticky_crc_err         <= 1'b0;
            sticky_fram_err        <= 1'b0;
            sticky_rx_ovf          <= 1'b0;
            tx_strm_idx            <= 9'd0;
            tx_strm_seq_latched    <= 16'd0;
            tx_strm_flags_latched  <= 8'h00;
            tx_strm_len_m1_latched <= 8'd127;
            tx_strm_lfsr           <= 16'hACE1;
            ctrl_rx_pulse          <= 1'b0;
            for (i = 0; i < 16; i = i + 1) rx_buf[i] <= 8'h00;
            for (i = 0; i < 24; i = i + 1) reply_buf[i] <= 8'h00;
        end else begin
            ctrl_rx_pulse <= 1'b0;

            // Physical UART/FIFO error accounting
            if (uart_framing_err) begin
                uart_framing_err_cnt <= uart_framing_err_cnt + 32'd1;
                sticky_fram_err      <= 1'b1;
            end
            if (rx_fifo_overflow) begin
                rx_fifo_ovf_cnt <= rx_fifo_ovf_cnt + 32'd1;
                sticky_rx_ovf   <= 1'b1;
            end
            if (tx_fifo_overflow) begin
                tx_fifo_ovf_cnt <= tx_fifo_ovf_cnt + 32'd1;
                sticky_tx_ovf   <= 1'b1;
            end

            // Baud auto-revert watchdog
            if (baud_confirm_pending) begin
                if (baud_revert_cnt >= (BAUD_REVERT_CYCLES - 1)) begin
                    baud_confirm_pending <= 1'b0;
                    baud_revert_cnt      <= 32'd0;
                    cfg_bit_ticks        <= DEFAULT_BIT_TICKS;
                    stream_en            <= 1'b0;
                end else begin
                    baud_revert_cnt <= baud_revert_cnt + 32'd1;
                end
            end else begin
                baud_revert_cnt <= 32'd0;
            end

            // Timed packet cadence tracking
            if (!stream_en || (cfg_pkt_period == 32'd0)) begin
                pkt_period_cnt  <= 32'd0;
                pkt_due_pending <= 1'b0;
            end else begin
                if (pkt_period_cnt >= (cfg_pkt_period - 32'd1)) begin
                    pkt_period_cnt <= 32'd0;
                    if (pkt_due_pending) begin
                        // Previous period wasn't even serviced in time -> overflow + skip seq16
                        tx_fifo_ovf_cnt <= tx_fifo_ovf_cnt + 32'd1;
                        sticky_tx_ovf   <= 1'b1;
                        stream_seq16    <= stream_seq16 + 16'd1;
                    end else begin
                        pkt_due_pending <= 1'b1;
                    end
                end else begin
                    pkt_period_cnt <= pkt_period_cnt + 32'd1;
                end
            end

            // RX FIFO fetch handshake
            if (rx_fifo_rd_en) begin
                rx_fetch_pending <= 1'b1;
            end else if (rx_byte_valid) begin
                rx_fetch_pending <= 1'b0;
            end

            // RX parser watchdog
            if (!in_rx_state || (rx_state == RX_SYNC0) || rx_byte_valid) begin
                rx_timeout_cnt <= 32'd0;
            end else if (rx_timeout_cnt >= (RX_TIMEOUT_CYCLES - 1)) begin
                rx_timeout_cnt <= 32'd0;
                rx_state       <= RX_SYNC0;
            end else begin
                rx_timeout_cnt <= rx_timeout_cnt + 32'd1;
            end

            // RX Command Parser FSM
            case (rx_state)
                RX_SYNC0: begin
                    if (rx_byte_valid && (rx_fifo_rd_data == 8'hAA)) begin
                        rx_state <= RX_SYNC1;
                    end
                end

                RX_SYNC1: begin
                    if (rx_byte_valid) begin
                        if (rx_fifo_rd_data == 8'h55) begin
                            rx_state <= RX_VER;
                        end else if (rx_fifo_rd_data == 8'hAA) begin
                            rx_state <= RX_SYNC1;
                        end else begin
                            rx_state <= RX_SYNC0;
                        end
                    end
                end

                RX_VER: begin
                    if (rx_byte_valid) begin
                        rx_ver   <= rx_fifo_rd_data;
                        rx_state <= RX_CMD;
                    end
                end

                RX_CMD: begin
                    if (rx_byte_valid) begin
                        rx_cmd   <= rx_fifo_rd_data;
                        rx_state <= RX_SEQ;
                    end
                end

                RX_SEQ: begin
                    if (rx_byte_valid) begin
                        rx_seq   <= rx_fifo_rd_data;
                        rx_state <= RX_LEN;
                    end
                end

                RX_LEN: begin
                    if (rx_byte_valid) begin
                        rx_len     <= rx_fifo_rd_data;
                        rx_pay_idx <= 4'd0;
                        if (rx_fifo_rd_data == 8'd0) begin
                            rx_state <= RX_CRC_HI;
                        end else if (rx_fifo_rd_data > MAX_RX_PAY) begin
                            ctrl_crc_err_cnt <= ctrl_crc_err_cnt + 32'd1;
                            sticky_crc_err   <= 1'b1;
                            rx_state         <= RX_SYNC0;
                        end else begin
                            rx_state <= RX_PAYLOAD;
                        end
                    end
                end

                RX_PAYLOAD: begin
                    if (rx_byte_valid) begin
                        rx_buf[rx_pay_idx] <= rx_fifo_rd_data;
                        if (rx_pay_idx == (rx_len[3:0] - 4'd1)) begin
                            rx_state <= RX_CRC_HI;
                        end else begin
                            rx_pay_idx <= rx_pay_idx + 4'd1;
                        end
                    end
                end

                RX_CRC_HI: begin
                    if (rx_byte_valid) begin
                        rx_crc_hi <= rx_fifo_rd_data;
                        rx_state  <= RX_CRC_LO;
                    end
                end

                RX_CRC_LO: begin
                    if (rx_byte_valid) begin
                        rx_crc_lo <= rx_fifo_rd_data;
                        rx_state  <= RX_CHECK;
                    end
                end

                RX_CHECK: begin
                    if (({rx_crc_hi, rx_crc_lo} != rx_crc_out) || (rx_ver != PROTO_VER)) begin
                        ctrl_crc_err_cnt <= ctrl_crc_err_cnt + 32'd1;
                        sticky_crc_err   <= 1'b1;
                        rx_state         <= RX_SYNC0;
                    end else begin
                        case (rx_cmd)
                            8'h01: begin // CMD_PING (also confirms baud rate!)
                                if ((rx_len == 8'd0) && !reply_pending) begin
                                    baud_confirm_pending <= 1'b0;
                                    reply_cmd            <= 8'h81;
                                    reply_seq            <= rx_seq;
                                    reply_len            <= 8'd8;
                                    reply_buf[0]         <= HW_ID_CONST[7:0];
                                    reply_buf[1]         <= HW_ID_CONST[15:8];
                                    reply_buf[2]         <= HW_ID_CONST[23:16];
                                    reply_buf[3]         <= HW_ID_CONST[31:24];
                                    reply_buf[4]         <= CLK_MHZ_ID;
                                    reply_buf[5]         <= cfg_bit_ticks[7:0];
                                    reply_buf[6]         <= cfg_bit_ticks[15:8];
                                    reply_buf[7]         <= {7'd0, stream_en};
                                    reply_pending        <= 1'b1;
                                end
                            end

                            8'h02: begin // CMD_SET_BAUD
                                if ((rx_len == 8'd2) && (cmd_bit_ticks_req >= 16'd12) &&
                                    (cmd_bit_ticks_req <= 16'd625) && !reply_pending) begin
                                    stream_en         <= 1'b0;
                                    pending_bit_ticks <= cmd_bit_ticks_req;
                                    baud_switch_req   <= 1'b1;
                                    reply_cmd         <= 8'h82;
                                    reply_seq         <= rx_seq;
                                    reply_len         <= 8'd2;
                                    reply_buf[0]      <= rx_buf[0];
                                    reply_buf[1]      <= rx_buf[1];
                                    reply_pending     <= 1'b1;
                                end
                            end

                            8'h03: begin // CMD_SET_STREAM_CFG
                                if ((rx_len == 8'd10) && !reply_pending) begin
                                    if (rx_buf[0][0] && !stream_en) begin
                                        // 0 -> 1 start resets soak counters & sticky flags cleanly
                                        stream_seq16         <= 16'd0;
                                        tx_pkts_sent         <= 32'd0;
                                        tx_fifo_ovf_cnt      <= 32'd0;
                                        ctrl_rx_cnt          <= 32'd0;
                                        ctrl_crc_err_cnt     <= 32'd0;
                                        uart_framing_err_cnt <= 32'd0;
                                        rx_fifo_ovf_cnt      <= 32'd0;
                                        sticky_tx_ovf        <= 1'b0;
                                        sticky_crc_err       <= 1'b0;
                                        sticky_fram_err      <= 1'b0;
                                        sticky_rx_ovf        <= 1'b0;
                                    end
                                    stream_en            <= rx_buf[0][0];
                                    cfg_pay_len_m1       <= rx_buf[1];
                                    cfg_pkt_period       <= {rx_buf[5], rx_buf[4], rx_buf[3], rx_buf[2]};
                                    cfg_inter_byte_ticks <= {rx_buf[7], rx_buf[6]};
                                    cfg_ramp_mode        <= rx_buf[8][0];
                                    pkt_period_cnt       <= 32'd0;
                                    pkt_due_pending      <= 1'b0;
                                    reply_cmd            <= 8'h83;
                                    reply_seq            <= rx_seq;
                                    reply_len            <= 8'd2;
                                    reply_buf[0]         <= {7'd0, rx_buf[0][0]};
                                    reply_buf[1]         <= rx_buf[1];
                                    reply_pending        <= 1'b1;
                                end
                            end

                            8'h04: begin // CMD_SET_CTRL (fire-and-forget, zero TX reply)
                                if (rx_len == 8'd8) begin
                                    ctrl_rx_cnt   <= ctrl_rx_cnt + 32'd1;
                                    ctrl_rx_pulse <= 1'b1;
                                end else begin
                                    ctrl_crc_err_cnt <= ctrl_crc_err_cnt + 32'd1;
                                    sticky_crc_err   <= 1'b1;
                                end
                            end

                            8'h05: begin // CMD_GET_STATS
                                if ((rx_len == 8'd0) && !reply_pending) begin
                                    reply_cmd     <= 8'h85;
                                    reply_seq     <= rx_seq;
                                    reply_len     <= 8'd24;
                                    reply_buf[0]  <= tx_pkts_sent[7:0];
                                    reply_buf[1]  <= tx_pkts_sent[15:8];
                                    reply_buf[2]  <= tx_pkts_sent[23:16];
                                    reply_buf[3]  <= tx_pkts_sent[31:24];
                                    reply_buf[4]  <= tx_fifo_ovf_cnt[7:0];
                                    reply_buf[5]  <= tx_fifo_ovf_cnt[15:8];
                                    reply_buf[6]  <= tx_fifo_ovf_cnt[23:16];
                                    reply_buf[7]  <= tx_fifo_ovf_cnt[31:24];
                                    reply_buf[8]  <= ctrl_rx_cnt[7:0];
                                    reply_buf[9]  <= ctrl_rx_cnt[15:8];
                                    reply_buf[10] <= ctrl_rx_cnt[23:16];
                                    reply_buf[11] <= ctrl_rx_cnt[31:24];
                                    reply_buf[12] <= ctrl_crc_err_cnt[7:0];
                                    reply_buf[13] <= ctrl_crc_err_cnt[15:8];
                                    reply_buf[14] <= ctrl_crc_err_cnt[23:16];
                                    reply_buf[15] <= ctrl_crc_err_cnt[31:24];
                                    reply_buf[16] <= uart_framing_err_cnt[7:0];
                                    reply_buf[17] <= uart_framing_err_cnt[15:8];
                                    reply_buf[18] <= uart_framing_err_cnt[23:16];
                                    reply_buf[19] <= uart_framing_err_cnt[31:24];
                                    reply_buf[20] <= rx_fifo_ovf_cnt[7:0];
                                    reply_buf[21] <= rx_fifo_ovf_cnt[15:8];
                                    reply_buf[22] <= rx_fifo_ovf_cnt[23:16];
                                    reply_buf[23] <= rx_fifo_ovf_cnt[31:24];
                                    reply_pending <= 1'b1;
                                end
                            end

                            default: begin
                                ctrl_crc_err_cnt <= ctrl_crc_err_cnt + 32'd1;
                                sticky_crc_err   <= 1'b1;
                            end
                        endcase
                        rx_state <= RX_SYNC0;
                    end
                end

                default: begin
                    rx_state <= RX_SYNC0;
                end
            endcase

            // TX Generator & Reply Arbiter FSM
            case (tx_state)
                TX_IDLE: begin
                    if (reply_pending) begin
                        tx_reply_idx <= 8'd0;
                        tx_state     <= TX_REPLY;
                    end else if (stream_en) begin
                        if (cfg_pkt_period == 32'd0) begin
                            if (tx_fifo_space >= req_fifo_space) begin
                                tx_strm_seq_latched    <= stream_seq16;
                                tx_strm_flags_latched  <= {ctrl_rx_cnt[3:0], sticky_rx_ovf, sticky_fram_err, sticky_crc_err, sticky_tx_ovf};
                                tx_strm_len_m1_latched <= cfg_pay_len_m1;
                                tx_strm_lfsr           <= {stream_seq16[15:1], stream_seq16[0] | (stream_seq16 == 16'd0)} ^ 16'hA55A;
                                tx_strm_idx            <= 9'd0;
                                tx_state               <= TX_STREAM;
                            end
                        end else if (pkt_due_pending) begin
                            pkt_due_pending <= 1'b0;
                            if (tx_fifo_space >= req_fifo_space) begin
                                tx_strm_seq_latched    <= stream_seq16;
                                tx_strm_flags_latched  <= {ctrl_rx_cnt[3:0], sticky_rx_ovf, sticky_fram_err, sticky_crc_err, sticky_tx_ovf};
                                tx_strm_len_m1_latched <= cfg_pay_len_m1;
                                tx_strm_lfsr           <= {stream_seq16[15:1], stream_seq16[0] | (stream_seq16 == 16'd0)} ^ 16'hA55A;
                                tx_strm_idx            <= 9'd0;
                                tx_state               <= TX_STREAM;
                            end else begin
                                tx_fifo_ovf_cnt <= tx_fifo_ovf_cnt + 32'd1;
                                sticky_tx_ovf   <= 1'b1;
                                stream_seq16    <= stream_seq16 + 16'd1;
                            end
                        end
                    end
                end

                TX_REPLY: begin
                    if (!tx_fifo_full) begin
                        if (tx_reply_idx == (reply_len + 8'd7)) begin
                            reply_pending <= 1'b0;
                            if (baud_switch_req) begin
                                baud_guard_cnt <= 8'd0;
                                tx_state       <= TX_WAIT_BAUD;
                            end else begin
                                tx_state <= TX_IDLE;
                            end
                        end else begin
                            tx_reply_idx <= tx_reply_idx + 8'd1;
                        end
                    end
                end

                TX_STREAM: begin
                    if (!tx_fifo_full) begin
                        if ((tx_strm_idx >= 9'd6) && (tx_strm_idx < (9'd6 + strm_pay_len))) begin
                            tx_strm_lfsr <= {tx_strm_lfsr[14:0],
                                             tx_strm_lfsr[15] ^ tx_strm_lfsr[13] ^ tx_strm_lfsr[12] ^ tx_strm_lfsr[10]};
                        end
                        if (tx_strm_idx == (strm_pay_len + 9'd7)) begin
                            stream_seq16 <= stream_seq16 + 16'd1;
                            tx_pkts_sent <= tx_pkts_sent + 32'd1;
                            tx_state     <= TX_IDLE;
                        end else begin
                            tx_strm_idx <= tx_strm_idx + 9'd1;
                        end
                    end
                end

                TX_WAIT_BAUD: begin
                    if (tx_fifo_empty && !tx_uart_busy) begin
                        if (baud_guard_cnt >= 8'd63) begin
                            baud_switch_req      <= 1'b0;
                            cfg_bit_ticks        <= pending_bit_ticks;
                            baud_confirm_pending <= 1'b1;
                            baud_revert_cnt      <= 32'd0;
                            tx_state             <= TX_IDLE;
                        end else begin
                            baud_guard_cnt <= baud_guard_cnt + 8'd1;
                        end
                    end else begin
                        baud_guard_cnt <= 8'd0;
                    end
                end

                default: begin
                    tx_state <= TX_IDLE;
                end
            endcase
        end
    end
endmodule
