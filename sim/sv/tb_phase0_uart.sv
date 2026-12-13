// Self-checking Phase 0 testbench:
// 1. CRC-16/CCITT-FALSE ("123456789" == 0x29B1 + 256 random frames)
// 2. uart_tx -> uart_rx at 72 MHz across 115200, 921600, 2M, 3M, 4M (boundary + 2000 random bytes each)
// 3. +/-1.8% TX/RX clock mismatch check (115200 & 4Mbaud) + bad stop bit framing_err check
// 4. phase0_diag_engine burst FIFO loopback, CMD_PING, CMD_SET_BAUD runtime switching, S1 clear_err
`timescale 1ns/1ps

module tb_phase0_uart;
    // 72.000 MHz nominal period = 13.888889 ns
    localparam real CLK72_HALF_NS = 1000.0 / 144.0;

    logic clk72 = 1'b0;
    always #(CLK72_HALF_NS) clk72 = ~clk72;

    // Independent TX clock for mismatch testing (default nominal 72 MHz)
    real tx_half_ns = CLK72_HALF_NS;
    logic clk_tx = 1'b0;
    always #(tx_half_ns) clk_tx = ~clk_tx;

    int total_assertions = 0;
    int total_errors     = 0;

    function automatic logic [15:0] ref_crc16_step(input logic [15:0] crc_in, input logic [7:0] data_b);
        logic [15:0] c;
        int i;
        begin
            c = crc_in ^ {data_b, 8'h00};
            for (i = 0; i < 8; i = i + 1) begin
                if (c[15]) c = {c[14:0], 1'b0} ^ 16'h1021;
                else       c = {c[14:0], 1'b0};
            end
            return c;
        end
    endfunction

    function automatic logic [31:0] prbs31_step(input logic [31:0] s);
        logic fb;
        begin
            fb = s[30] ^ s[27];
            return {s[30:0], fb};
        end
    endfunction

    // -------------------------------------------------------------------------
    // DUT 1: crc16_ccitt
    // -------------------------------------------------------------------------
    logic        crc_rst_n = 1'b0;
    logic        crc_clr   = 1'b0;
    logic        crc_en    = 1'b0;
    logic [7:0]  crc_din   = 8'h00;
    logic [15:0] crc_out;
    logic [15:0] crc_next;

    crc16_ccitt u_dut_crc (
        .clk      (clk72),
        .rst_n    (crc_rst_n),
        .clr      (crc_clr),
        .en       (crc_en),
        .data_in  (crc_din),
        .crc_out  (crc_out),
        .crc_next (crc_next)
    );

    // -------------------------------------------------------------------------
    // DUT 2: uart_tx (on clk_tx) -> uart_rx (on clk72)
    // -------------------------------------------------------------------------
    logic        u_rst_n = 1'b0;
    logic [15:0] u_tx_ticks = 16'd625;
    logic [15:0] u_rx_ticks = 16'd625;
    logic [7:0]  u_tx_data  = 8'h00;
    logic        u_tx_valid = 1'b0;
    logic        u_tx_ready;
    logic        u_tx_busy;
    logic        u_tx_pin;

    logic        u_rx_pin_mux;
    logic        u_force_line = 1'b0;
    logic        u_forced_val = 1'b1;

    logic [7:0]  u_rx_data;
    logic        u_rx_valid;
    logic        u_rx_ferr;
    logic        u_rx_busy;

    assign u_rx_pin_mux = u_force_line ? u_forced_val : u_tx_pin;

    uart_tx u_dut_tx (
        .clk           (clk_tx),
        .rst_n         (u_rst_n),
        .cfg_bit_ticks (u_tx_ticks),
        .tx_data       (u_tx_data),
        .tx_valid      (u_tx_valid),
        .tx_ready      (u_tx_ready),
        .tx_busy       (u_tx_busy),
        .tx_pin        (u_tx_pin)
    );

    uart_rx u_dut_rx (
        .clk           (clk72),
        .rst_n         (u_rst_n),
        .cfg_bit_ticks (u_rx_ticks),
        .rx_pin        (u_rx_pin_mux),
        .rx_data       (u_rx_data),
        .rx_valid      (u_rx_valid),
        .framing_err   (u_rx_ferr),
        .rx_busy       (u_rx_busy)
    );

    logic [7:0] u_rx_buf [0:4095];
    int         u_rx_len = 0;
    logic [7:0] exp_buf  [0:4095];
    int         exp_len  = 0;
    int         u_ferr_count = 0;

    always @(posedge clk72) begin
        if (u_rst_n) begin
            if (u_rx_valid && u_rx_len < 4096) begin
                u_rx_buf[u_rx_len] <= u_rx_data;
                u_rx_len <= u_rx_len + 1;
            end
            if (u_rx_ferr) begin
                u_ferr_count <= u_ferr_count + 1;
            end
        end
    end

    // -------------------------------------------------------------------------
    // DUT 3: phase0_diag_engine + Host TB UART Transceiver (on clk_tx)
    // -------------------------------------------------------------------------
    logic        eng_rst_n = 1'b0;
    logic        eng_rx_pin;
    logic        eng_tx_pin;
    logic        eng_btn_clr = 1'b0;
    logic [5:0]  eng_led_on;

    logic        tb_force_rx = 1'b0;
    logic        tb_forced_rx_val = 1'b1;

    logic [15:0] tb_host_ticks = 16'd625;
    logic [7:0]  tb_tx_data    = 8'h00;
    logic        tb_tx_valid   = 1'b0;
    logic        tb_tx_ready;
    logic        tb_tx_busy;
    logic        tb_tx_pin;

    logic [7:0]  tb_rx_data;
    logic        tb_rx_valid;
    logic        tb_rx_ferr;
    logic        tb_rx_busy;

    assign eng_rx_pin = tb_force_rx ? tb_forced_rx_val : tb_tx_pin;

    phase0_diag_engine #(
        .CLK_FREQ_HZ       (72_000_000),
        .DEFAULT_BIT_TICKS (16'd625),
        .CLK_MHZ_ID        (8'd72),
        .IDLE_GAP_CYCLES   (2000)
    ) u_dut_engine (
        .clk           (clk72),
        .rst_n         (eng_rst_n),
        .uart_rx_pin   (eng_rx_pin),
        .uart_tx_pin   (eng_tx_pin),
        .btn_clear_err (eng_btn_clr),
        .led_on        (eng_led_on)
    );

    uart_tx u_tb_host_tx (
        .clk           (clk_tx),
        .rst_n         (eng_rst_n),
        .cfg_bit_ticks (tb_host_ticks),
        .tx_data       (tb_tx_data),
        .tx_valid      (tb_tx_valid),
        .tx_ready      (tb_tx_ready),
        .tx_busy       (tb_tx_busy),
        .tx_pin        (tb_tx_pin)
    );

    uart_rx u_tb_host_rx (
        .clk           (clk72),
        .rst_n         (eng_rst_n),
        .cfg_bit_ticks (tb_host_ticks),
        .rx_pin        (eng_tx_pin),
        .rx_data       (tb_rx_data),
        .rx_valid      (tb_rx_valid),
        .framing_err   (tb_rx_ferr),
        .rx_busy       (tb_rx_busy)
    );

    logic [7:0] tb_rx_buf [0:4095];
    int         tb_rx_head = 0;
    int         tb_rx_tail = 0;
    logic [7:0] resp_buf [0:63];

    always @(posedge clk72) begin
        if (eng_rst_n && tb_rx_valid && tb_rx_tail < 4096) begin
            tb_rx_buf[tb_rx_tail] <= tb_rx_data;
            tb_rx_tail <= tb_rx_tail + 1;
        end
    end

    function automatic int tb_rx_avail();
        return tb_rx_tail - tb_rx_head;
    endfunction

    task automatic tb_rx_clear();
        begin
            tb_rx_head = 0;
            tb_rx_tail = 0;
        end
    endtask

    task automatic check_cond(input bit cond, input string msg);
        begin
            total_assertions++;
            if (!cond) begin
                total_errors++;
                $display("[FAIL] %s (time=%0t)", msg, $time);
            end
        end
    endtask

    task automatic u_send_byte(input logic [7:0] b);
        begin
            @(posedge clk_tx);
            while (!u_tx_ready) @(posedge clk_tx);
            u_tx_data  <= b;
            u_tx_valid <= 1'b1;
            @(posedge clk_tx);
            u_tx_valid <= 1'b0;
        end
    endtask

    task automatic u_wait_idle_and_check(input string tag);
        int timeout_cycles;
        int k;
        begin
            timeout_cycles = 0;
            while ((u_rx_len < exp_len || u_tx_busy || u_rx_busy) && timeout_cycles < 2_000_000) begin
                @(posedge clk72);
                timeout_cycles++;
            end
            check_cond(u_rx_len == exp_len,
                $sformatf("%s: byte count mismatch got=%0d exp=%0d", tag, u_rx_len, exp_len));
            for (k = 0; k < exp_len && k < u_rx_len; k++) begin
                total_assertions++;
                if (u_rx_buf[k] !== exp_buf[k]) begin
                    total_errors++;
                    $display("[FAIL] %s idx=%0d got=0x%02x exp=0x%02x", tag, k, u_rx_buf[k], exp_buf[k]);
                end
            end
            u_rx_len = 0;
            exp_len  = 0;
        end
    endtask

    task automatic tb_host_send_byte(input logic [7:0] b);
        begin
            @(posedge clk_tx);
            while (!tb_tx_ready) @(posedge clk_tx);
            tb_tx_data  <= b;
            tb_tx_valid <= 1'b1;
            @(posedge clk_tx);
            tb_tx_valid <= 1'b0;
        end
    endtask

    task automatic tb_send_cmd(input logic [7:0] cmd, input logic [7:0] a0, input logic [7:0] a1);
        logic [7:0] frame[0:8];
        logic [15:0] crc;
        int i;
        begin
            repeat (2200) @(posedge clk72);
            frame[0] = 8'h54; // 'T'
            frame[1] = 8'h44; // 'D'
            frame[2] = 8'h43; // 'C'
            frame[3] = 8'h4D; // 'M'
            frame[4] = cmd;
            frame[5] = a0;
            frame[6] = a1;
            crc = 16'hFFFF;
            for (i = 0; i < 7; i++) crc = ref_crc16_step(crc, frame[i]);
            frame[7] = crc[15:8];
            frame[8] = crc[7:0];
            for (i = 0; i < 9; i++) tb_host_send_byte(frame[i]);
        end
    endtask

    task automatic tb_wait_resp(input int resp_len, input string tag, output bit ok);
        int timeout_cycles;
        int idx;
        logic [15:0] crc_calc;
        logic [15:0] crc_rx;
        begin
            ok = 1'b0;
            timeout_cycles = 0;
            while (timeout_cycles < 2_000_000) begin
                if (tb_rx_avail() >= 4) begin
                    if (tb_rx_buf[tb_rx_head]   == 8'h54 &&
                        tb_rx_buf[tb_rx_head+1] == 8'h44 &&
                        tb_rx_buf[tb_rx_head+2] == 8'h52 &&
                        tb_rx_buf[tb_rx_head+3] == 8'h50) begin
                        break;
                    end else begin
                        tb_rx_head = tb_rx_head + 1;
                    end
                end
                @(posedge clk72);
                timeout_cycles++;
            end

            while (tb_rx_avail() < resp_len && timeout_cycles < 2_000_000) begin
                @(posedge clk72);
                timeout_cycles++;
            end

            check_cond(tb_rx_avail() >= resp_len,
                $sformatf("%s: timeout waiting for %0d response bytes (got %0d)", tag, resp_len, tb_rx_avail()));
            if (tb_rx_avail() >= resp_len) begin
                crc_calc = 16'hFFFF;
                for (idx = 0; idx < resp_len; idx++) begin
                    resp_buf[idx] = tb_rx_buf[tb_rx_head];
                    tb_rx_head = tb_rx_head + 1;
                    if (idx < (resp_len - 2)) crc_calc = ref_crc16_step(crc_calc, resp_buf[idx]);
                end
                crc_rx = {resp_buf[resp_len-2], resp_buf[resp_len-1]};
                check_cond(crc_calc == crc_rx,
                    $sformatf("%s: response CRC mismatch calc=0x%04x rx=0x%04x", tag, crc_calc, crc_rx));
                ok = (crc_calc == crc_rx);
            end
        end
    endtask

    // -------------------------------------------------------------------------
    // Main Test Sequence
    // -------------------------------------------------------------------------
    initial begin
        int dump_vcd;
        logic [31:0] prbs;
        logic [15:0] ref_crc;
        int baud_ticks[0:4];
        int baud_rates[0:4];
        logic [7:0] boundary[0:5];
        bit resp_ok;

        if ($value$plusargs("DUMP_VCD=%d", dump_vcd) && dump_vcd == 1) begin
            $dumpfile("artifacts/sim/tb_phase0_uart.vcd");
            $dumpvars(0, tb_phase0_uart);
        end

        baud_rates[0] = 115200;  baud_ticks[0] = 625;
        baud_rates[1] = 921600;  baud_ticks[1] = 78;
        baud_rates[2] = 2000000; baud_ticks[2] = 36;
        baud_rates[3] = 3000000; baud_ticks[3] = 24;
        baud_rates[4] = 4000000; baud_ticks[4] = 18;

        boundary[0] = 8'h00; boundary[1] = 8'hFF; boundary[2] = 8'h55;
        boundary[3] = 8'hAA; boundary[4] = 8'h01; boundary[5] = 8'h80;

        prbs = 32'h1357_9BDF;

        // =====================================================================
        // CHECK 1: CRC-16/CCITT-FALSE
        // =====================================================================
        $display("=== CHECK 1: crc16_ccitt ===");
        crc_rst_n = 1'b0;
        repeat (5) @(posedge clk72);
        crc_rst_n = 1'b1;
        @(posedge clk72);

        // Standard test vector "123456789" -> 0x29B1
        @(posedge clk72);
        crc_clr <= 1'b1;
        crc_en  <= 1'b0;
        @(posedge clk72);
        crc_clr <= 1'b0;
        for (int i = 0; i < 9; i++) begin
            crc_en  <= 1'b1;
            crc_din <= 8'h31 + i[7:0];
            @(posedge clk72);
        end
        crc_en <= 1'b0;
        @(posedge clk72);
        #1;
        check_cond(crc_out == 16'h29B1, $sformatf("CRC16 '123456789' got=0x%04x exp=0x29B1", crc_out));

        for (int f = 0; f < 256; f++) begin
            int flen;
            flen = (prbs[4:0]) + 1;
            prbs = prbs31_step(prbs);
            ref_crc = 16'hFFFF;
            @(posedge clk72);
            crc_clr <= 1'b1;
            crc_en  <= 1'b0;
            @(posedge clk72);
            crc_clr <= 1'b0;
            for (int b = 0; b < flen; b++) begin
                logic [7:0] d;
                d = prbs[7:0];
                prbs = prbs31_step(prbs);
                ref_crc = ref_crc16_step(ref_crc, d);
                crc_en  <= 1'b1;
                crc_din <= d;
                @(posedge clk72);
            end
            crc_en <= 1'b0;
            @(posedge clk72);
            #1;
            check_cond(crc_out == ref_crc, $sformatf("CRC16 random frame %0d got=0x%04x exp=0x%04x", f, crc_out, ref_crc));
        end
        $display("Check 1 complete.");
        $fflush();

        // =====================================================================
        // CHECK 2: uart_tx -> uart_rx across baud rates, +/-1.8% mismatch, bad stop
        // =====================================================================
        $display("=== CHECK 2: uart_tx -> uart_rx (5 baud rates, +/-1.8%% clock mismatch, bad stop) ===");
        u_rst_n = 1'b0;
        repeat (10) @(posedge clk72);
        u_rst_n = 1'b1;
        repeat (10) @(posedge clk72);

        for (int br = 0; br < 5; br++) begin
            tx_half_ns = CLK72_HALF_NS;
            u_tx_ticks = baud_ticks[br][15:0];
            u_rx_ticks = baud_ticks[br][15:0];
            u_rx_len   = 0;
            exp_len    = 0;
            repeat (20) @(posedge clk72);

            for (int k = 0; k < 6; k++) begin
                exp_buf[exp_len] = boundary[k];
                exp_len++;
                u_send_byte(boundary[k]);
            end
            for (int k = 0; k < 2000; k++) begin
                logic [7:0] d;
                d = prbs[7:0];
                prbs = prbs31_step(prbs);
                exp_buf[exp_len] = d;
                exp_len++;
                u_send_byte(d);
            end
            u_wait_idle_and_check($sformatf("UART_%0d_nominal", baud_rates[br]));
            check_cond(u_ferr_count == 0, $sformatf("UART_%0d_nominal ferr=%0d", baud_rates[br], u_ferr_count));
            $display("  [PASS] %0d baud (ticks=%0d): 2006 bytes, 0 errors", baud_rates[br], baud_ticks[br]);
            $fflush();
        end

        for (int m = 0; m < 2; m++) begin
            int ticks_sel;
            int rate_sel;
            ticks_sel = (m == 0) ? 625 : 18;
            rate_sel  = (m == 0) ? 115200 : 4000000;
            u_tx_ticks = ticks_sel[15:0];
            u_rx_ticks = ticks_sel[15:0];

            tx_half_ns = CLK72_HALF_NS / 1.018;
            u_rx_len   = 0;
            exp_len    = 0;
            repeat (30) @(posedge clk72);
            for (int k = 0; k < 200; k++) begin
                logic [7:0] d;
                d = prbs[7:0];
                prbs = prbs31_step(prbs);
                exp_buf[exp_len] = d;
                exp_len++;
                u_send_byte(d);
            end
            u_wait_idle_and_check($sformatf("UART_%0d_+1.8pct", rate_sel));
            check_cond(u_ferr_count == 0, $sformatf("UART_%0d_+1.8pct ferr=%0d", rate_sel, u_ferr_count));

            tx_half_ns = CLK72_HALF_NS / 0.982;
            u_rx_len   = 0;
            exp_len    = 0;
            repeat (30) @(posedge clk72);
            for (int k = 0; k < 200; k++) begin
                logic [7:0] d;
                d = prbs[7:0];
                prbs = prbs31_step(prbs);
                exp_buf[exp_len] = d;
                exp_len++;
                u_send_byte(d);
            end
            u_wait_idle_and_check($sformatf("UART_%0d_-1.8pct", rate_sel));
            check_cond(u_ferr_count == 0, $sformatf("UART_%0d_-1.8pct ferr=%0d", rate_sel, u_ferr_count));
            $display("  [PASS] %0d baud +/-1.8%% clock mismatch: 400 bytes, 0 errors", rate_sel);
        end

        tx_half_ns = CLK72_HALF_NS;
        u_rx_ticks = 16'd18;
        u_tx_ticks = 16'd18;
        u_rx_len   = 0;
        u_ferr_count = 0;
        u_force_line = 1'b1;
        u_forced_val = 1'b1;
        repeat (40) @(posedge clk72);
        u_forced_val = 1'b0; repeat (18) @(posedge clk72);
        u_forced_val = 1'b1; repeat (18) @(posedge clk72);
        u_forced_val = 1'b0; repeat (18) @(posedge clk72);
        u_forced_val = 1'b1; repeat (18) @(posedge clk72);
        u_forced_val = 1'b0; repeat (18) @(posedge clk72);
        u_forced_val = 1'b0; repeat (18) @(posedge clk72);
        u_forced_val = 1'b1; repeat (18) @(posedge clk72);
        u_forced_val = 1'b0; repeat (18) @(posedge clk72);
        u_forced_val = 1'b1; repeat (18) @(posedge clk72);
        u_forced_val = 1'b0; repeat (18) @(posedge clk72);
        u_forced_val = 1'b1; repeat (40) @(posedge clk72);
        u_force_line = 1'b0;
        check_cond(u_ferr_count == 1, $sformatf("Bad stop bit: expected ferr==1 got %0d", u_ferr_count));
        check_cond(u_rx_len == 0, $sformatf("Bad stop bit: expected rx_len==0 got %0d", u_rx_len));
        exp_buf[0] = 8'h5A;
        exp_len    = 1;
        u_send_byte(8'h5A);
        u_wait_idle_and_check("Bad_stop_recovery");
        $display("  [PASS] Bad stop bit detected cleanly and RX recovered.");

        // =====================================================================
        // CHECK 3: phase0_diag_engine (FIFO burst loopback, Ping, SetBaud, S1 clear)
        // =====================================================================
        $display("=== CHECK 3: phase0_diag_engine ===");
        tx_half_ns    = CLK72_HALF_NS;
        tb_host_ticks = 16'd625;
        eng_rst_n     = 1'b0;
        repeat (20) @(posedge clk72);
        eng_rst_n = 1'b1;
        repeat (50) @(posedge clk72);

        check_cond(eng_led_on[4] == 1'b1 && eng_led_on[5] == 1'b0, "Default mode LED[5:4] == 2'b01");

        tb_rx_clear();
        tb_send_cmd(8'h01, 8'h00, 8'h00);
        tb_wait_resp(30, "PING_115200", resp_ok);
        if (resp_ok) begin
            check_cond(resp_buf[4] == 8'h01 && resp_buf[5] == 8'h00, "PING status OK");
            check_cond(resp_buf[6] == 8'h54 && resp_buf[7] == 8'h44 && resp_buf[8] == 8'h20 && resp_buf[9] == 8'h00, "PING HW_ID == 'TD \\0'");
            check_cond(resp_buf[10] == 8'd72, $sformatf("PING CLK_MHZ=%0d exp=72", resp_buf[10]));
            check_cond({resp_buf[12], resp_buf[11]} == 16'd625, $sformatf("PING BIT_TICKS=%0d exp=625", {resp_buf[12], resp_buf[11]}));
        end
        $display("  [PASS] CMD_PING verified at 115200.");

        tb_rx_clear();
        tb_send_cmd(8'h02, 8'h24, 8'h00);
        tb_wait_resp(10, "SET_BAUD_2M", resp_ok);
        if (resp_ok) begin
            check_cond(resp_buf[4] == 8'h02 && resp_buf[5] == 8'h00, "SET_BAUD 2M ACK OK");
            check_cond({resp_buf[7], resp_buf[6]} == 16'd36, "SET_BAUD 2M echoed ticks=36");
        end
        repeat (1000) @(posedge clk72);
        tb_host_ticks = 16'd36;
        tb_rx_clear();

        tx_half_ns = CLK72_HALF_NS / 1.010;
        repeat (50) @(posedge clk72);
        exp_len = 0;
        for (int k = 0; k < 64; k++) begin
            logic [7:0] d;
            d = prbs[7:0];
            prbs = prbs31_step(prbs);
            exp_buf[exp_len] = d;
            exp_len++;
            tb_host_send_byte(d);
        end
        begin
            int w;
            w = 0;
            while (tb_rx_avail() < 64 && w < 200_000) begin
                @(posedge clk72);
                w++;
            end
            check_cond(tb_rx_avail() == 64, $sformatf("2M burst loopback count=%0d exp=64", tb_rx_avail()));
            for (int k = 0; k < 64 && k < tb_rx_avail(); k++) begin
                total_assertions++;
                if (tb_rx_buf[tb_rx_head + k] !== exp_buf[k]) begin
                    total_errors++;
                    $display("[FAIL] 2M burst idx=%0d got=0x%02x exp=0x%02x", k, tb_rx_buf[tb_rx_head + k], exp_buf[k]);
                end
            end
            tb_rx_clear();
        end
        $display("  [PASS] 2Mbaud runtime switch + 64-byte +1%% overspeed burst loopback.");

        tx_half_ns = CLK72_HALF_NS;
        tb_send_cmd(8'h02, 8'h12, 8'h00);
        tb_wait_resp(10, "SET_BAUD_4M", resp_ok);
        if (resp_ok) begin
            check_cond(resp_buf[4] == 8'h02 && resp_buf[5] == 8'h00, "SET_BAUD 4M ACK OK");
        end
        repeat (200) @(posedge clk72);
        tb_host_ticks = 16'd18;
        tb_rx_clear();

        tb_send_cmd(8'h01, 8'h00, 8'h00);
        tb_wait_resp(30, "PING_4M", resp_ok);
        if (resp_ok) begin
            check_cond({resp_buf[12], resp_buf[11]} == 16'd18, $sformatf("PING_4M BIT_TICKS=%0d exp=18", {resp_buf[12], resp_buf[11]}));
        end
        $display("  [PASS] 4Mbaud runtime switch + CMD_PING verified.");

        tb_force_rx      = 1'b1;
        tb_forced_rx_val = 1'b1;
        repeat (100) @(posedge clk72);
        tb_forced_rx_val = 1'b0; repeat (18) @(posedge clk72);
        tb_forced_rx_val = 1'b1; repeat (18*8) @(posedge clk72);
        tb_forced_rx_val = 1'b0; repeat (18) @(posedge clk72);
        tb_forced_rx_val = 1'b1; repeat (60) @(posedge clk72);
        tb_force_rx      = 1'b0;

        check_cond(eng_led_on[3] == 1'b1, "Sticky framing error LED[3] asserted");
        tb_rx_clear();
        tb_send_cmd(8'h01, 8'h00, 8'h00);
        tb_wait_resp(30, "PING_AFTER_FERR", resp_ok);
        if (resp_ok) begin
            logic [31:0] ferr_val;
            ferr_val = {resp_buf[20], resp_buf[19], resp_buf[18], resp_buf[17]};
            check_cond(ferr_val == 32'd1, $sformatf("PING ferr_cnt=%0d exp=1", ferr_val));
        end

        eng_btn_clr = 1'b1;
        repeat (10) @(posedge clk72);
        eng_btn_clr = 1'b0;
        repeat (10) @(posedge clk72);
        check_cond(eng_led_on[3] == 1'b0, "Button S1 cleared sticky LED[3]");

        tb_rx_clear();
        tb_send_cmd(8'h04, 8'h01, 8'h00);
        tb_wait_resp(9, "SET_MODE_CMD_ONLY", resp_ok);
        check_cond(eng_led_on[4] == 1'b0 && eng_led_on[5] == 1'b1, "CMD_ONLY mode LED[5:4] == 2'b10");

        tb_rx_clear();
        tb_send_cmd(8'h04, 8'h00, 8'h00);
        tb_wait_resp(9, "SET_MODE_RAW", resp_ok);
        check_cond(eng_led_on[4] == 1'b1 && eng_led_on[5] == 1'b0, "RAW_LOOPBACK mode LED[5:4] == 2'b01");

        $display("============================================================");
        $display("SUMMARY: assertions=%0d errors=%0d", total_assertions, total_errors);
        $display("============================================================");
        if (total_errors != 0) begin
            $fatal(1, "Testbench failed with %0d errors.", total_errors);
        end
        $finish;
    end
endmodule
