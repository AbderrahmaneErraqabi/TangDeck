// Hardware 256-Point Streaming Radix-2 DIT FFT Spectrum Analyzer (32 Log-Spaced Bands)
// Taps post-limiter mono master (L+R)>>>1, captures 256 samples into a ping-pong BSRAM,
// applies 256-pt Hann window, computes 8-stage in-place Radix-2 DIT FFT, and aggregates
// bins 1..127 into 32 perceptual bands (0..255 = -72..0 dBFS).
// Resource target: <= 3 BSRAMs (cap_mem SDPB + fft_mem SP + rom pROM) and <= 2 DSPs (1 MULT18X18).
`timescale 1ns/1ps

module fft256_spectrum (
    input  logic               clk,
    input  logic               rst_n,

    input  logic               sample_valid,
    input  logic signed [15:0] in_l_q15,
    input  logic signed [15:0] in_r_q15,

    input  logic [4:0]         spec_rd_idx,
    output logic [7:0]         spec_rd_val,
    output logic [15:0]        fft_frame_cnt,
    output logic               fft_busy,
    output logic               fft_valid_seen
);
    `include "fft256_rom_data.svh"

    function automatic logic [7:0] bitrev8(input logic [7:0] x);
        bitrev8 = {x[0], x[1], x[2], x[3], x[4], x[5], x[6], x[7]};
    endfunction

    function automatic logic signed [17:0] sat18(input logic signed [18:0] x);
        if (x > 19'sd131071)       sat18 = 18'sd131071;
        else if (x < -19'sd131072) sat18 = -18'sd131072;
        else                       sat18 = x[17:0];
    endfunction

    function automatic logic [3:0] get_band_width(input logic [4:0] b);
        if (b < 5'd14)      get_band_width = 4'd1;
        else if (b < 5'd20) get_band_width = 4'd2;
        else if (b < 5'd24) get_band_width = 4'd4;
        else if (b < 5'd28) get_band_width = 4'd8;
        else if (b < 5'd31) get_band_width = 4'd13;
        else                get_band_width = 4'd14;
    endfunction

    // -------------------------------------------------------------------------
    // 3 BSRAMs: Ping-Pong Capture (SDPB), Working FFT (SP), Unified ROM (pROM)
    // -------------------------------------------------------------------------
    (* syn_ramstyle = "block_ram" *) logic signed [15:0] cap_mem [0:511];
    (* syn_ramstyle = "block_ram" *) logic [35:0]        fft_mem [0:255];

    logic               cap_wr_en;
    logic [8:0]         cap_wr_addr, cap_rd_addr;
    logic signed [15:0] cap_wr_data, cap_rd_q;

    logic               fft_we;
    logic [7:0]         fft_addr;
    logic [35:0]        fft_wdata, fft_rdata;

    logic [8:0]         rom_addr;
    logic [31:0]        rom_q;

    always_ff @(posedge clk) begin
        if (cap_wr_en) cap_mem[cap_wr_addr] <= cap_wr_data;
        cap_rd_q <= cap_mem[cap_rd_addr];
    end

    always_ff @(posedge clk) begin
        if (fft_we) fft_mem[fft_addr] <= fft_wdata;
        fft_rdata <= fft_mem[fft_addr];
    end

    always_ff @(posedge clk) begin
        rom_q <= fft256_rom_lookup(rom_addr);
    end

    // Single shared signed 18x18 -> 36 registered multiplier (1 MULT18X18 DSP)
    logic signed [17:0] mul_a, mul_b;
    logic signed [35:0] mul_p;
    always_ff @(posedge clk) begin
        mul_p <= mul_a * mul_b;
    end

    // Capture logic
    logic        wr_bank, proc_bank, block_ready;
    logic [7:0]  wr_idx;
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [16:0] mono_sum;
    /* verilator lint_on UNUSEDSIGNAL */
    assign mono_sum    = $signed({in_l_q15[15], in_l_q15}) + $signed({in_r_q15[15], in_r_q15});
    assign cap_wr_en   = sample_valid;
    assign cap_wr_addr = {wr_bank, wr_idx};
    assign cap_wr_data = mono_sum[16:1];

    // Output band storage (ping-pong 64 x 8-bit distributed SSRAM, 0 BSRAMs)
    (* syn_ramstyle = "distributed_ram" *) logic [7:0] bands_mem [0:63];
    logic       bands_rd_bank;
    logic       bands_we;
    logic [5:0] bands_waddr;
    logic [7:0] bands_wdata;
    always_ff @(posedge clk) begin
        if (bands_we) bands_mem[bands_waddr] <= bands_wdata;
    end

    // FFT State Machine
    typedef enum logic [4:0] {
        ST_IDLE     = 5'd0,
        ST_LD_ADDR  = 5'd1,
        ST_LD_WAIT  = 5'd2,
        ST_LD_MUL   = 5'd3,
        ST_LD_MULW  = 5'd4,
        ST_LD_WR    = 5'd5,
        ST_BF_AD_A  = 5'd6,
        ST_BF_AD_B  = 5'd7,
        ST_BF_CAP_A = 5'd8,
        ST_BF_CAP_B = 5'd9,
        ST_BF_M0    = 5'd10,
        ST_BF_M1    = 5'd11,
        ST_BF_M2    = 5'd12,
        ST_BF_M3    = 5'd13,
        ST_BF_M4    = 5'd14,
        ST_BF_SUB   = 5'd15,
        ST_BF_WR_A  = 5'd16,
        ST_BF_WR_B  = 5'd17,
        ST_MG_ADDR  = 5'd18,
        ST_MG_WAIT  = 5'd19,
        ST_MG_CAP   = 5'd20,
        ST_MG_M0    = 5'd21,
        ST_MG_M1    = 5'd22,
        ST_MG_M2    = 5'd23,
        ST_MG_ACC   = 5'd24,
        ST_MG_MSB   = 5'd25,
        ST_MG_SHIFT = 5'd26,
        ST_MG_LOG   = 5'd27,
        ST_MG_SCALE = 5'd28,
        ST_MG_DB    = 5'd29,
        ST_PUBLISH  = 5'd30
    } state_t;

    state_t state;
    assign fft_busy = (state != ST_IDLE);

    logic [7:0]  ld_n;
    logic [2:0]  bf_stage;
    logic [7:0]  bf_half, bf_base, bf_j, bf_tw_step, bf_tw_idx;
    logic [7:0]  bf_p, bf_q;

    logic signed [17:0] ar, ai, br, bi, br_new_r, bi_new_r;
    logic signed [18:0] tr_r, ti_r;
    logic signed [15:0] wr_tw, wi_tw;
    logic signed [35:0] p1, p2, p3;

    logic [4:0]  mg_band;
    logic [7:0]  mg_bin;
    logic [3:0]  mg_rem;
    logic [35:0] mg_pmax;

    // Pipelined priority encoder -> barrel shift -> log2 -> dB scale registers
    logic        pmax_nz, pmax_nz_r, db_zero_r;
    logic [5:0]  pmax_msb, pmax_msb_r;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [35:0] pmax_norm;
    logic [19:0] prod20_r;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [4:0]  pmax_frac5_r;
    logic [11:0] log2_q6_r;
    always_comb begin
        pmax_nz  = |mg_pmax;
        pmax_msb = 6'd0;
        for (int b = 0; b < 36; b++) begin
            if (mg_pmax[b]) pmax_msb = b[5:0];
        end
        pmax_norm = mg_pmax << (6'd35 - pmax_msb_r);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_bank        <= 1'b0;
            proc_bank      <= 1'b0;
            block_ready    <= 1'b0;
            wr_idx         <= 8'd0;
            state          <= ST_IDLE;
            cap_rd_addr    <= 9'd0;
            rom_addr       <= 9'd0;
            fft_we         <= 1'b0;
            fft_addr       <= 8'd0;
            fft_wdata      <= 36'd0;
            mul_a          <= 18'sd0;
            mul_b          <= 18'sd0;
            ld_n           <= 8'd0;
            bf_stage       <= 3'd0;
            bf_half        <= 8'd1;
            bf_base        <= 8'd0;
            bf_j           <= 8'd0;
            bf_tw_step     <= 8'd128;
            bf_tw_idx      <= 8'd0;
            bf_p           <= 8'd0;
            bf_q           <= 8'd0;
            ar             <= 18'sd0;
            ai             <= 18'sd0;
            br             <= 18'sd0;
            bi             <= 18'sd0;
            br_new_r       <= 18'sd0;
            bi_new_r       <= 18'sd0;
            wr_tw          <= 16'sd0;
            wi_tw          <= 16'sd0;
            p1             <= 36'sd0;
            p2             <= 36'sd0;
            p3             <= 36'sd0;
            tr_r           <= 19'sd0;
            ti_r           <= 19'sd0;
            mg_band        <= 5'd0;
            mg_bin         <= 8'd1;
            mg_rem         <= 4'd1;
            mg_pmax        <= 36'd0;
            pmax_nz_r      <= 1'b0;
            pmax_msb_r     <= 6'd0;
            pmax_frac5_r   <= 5'd0;
            log2_q6_r      <= 12'd0;
            db_zero_r      <= 1'b1;
            prod20_r       <= 20'd0;
            fft_frame_cnt  <= 16'd0;
            fft_valid_seen <= 1'b0;
            bands_rd_bank  <= 1'b0;
            bands_we       <= 1'b0;
            bands_waddr    <= 6'd0;
            bands_wdata    <= 8'd0;
            spec_rd_val    <= 8'd0;
        end else begin
            fft_we      <= 1'b0;
            bands_we    <= 1'b0;
            spec_rd_val <= fft_valid_seen ? bands_mem[{bands_rd_bank, spec_rd_idx}] : 8'd0;

            if (sample_valid) begin
                if (wr_idx == 8'd255) begin
                    wr_idx      <= 8'd0;
                    wr_bank     <= ~wr_bank;
                    proc_bank   <= wr_bank;
                    block_ready <= 1'b1;
                end else begin
                    wr_idx <= wr_idx + 8'd1;
                end
            end

            case (state)
                ST_IDLE: begin
                    if (block_ready) begin
                        block_ready <= 1'b0;
                        ld_n        <= 8'd0;
                        state       <= ST_LD_ADDR;
                    end
                end

                // ---------------------------------------------------------
                // Phase A: Hann Window + Bit-Reversed Load into fft_mem
                // ---------------------------------------------------------
                ST_LD_ADDR: begin
                    cap_rd_addr <= {proc_bank, ld_n};
                    rom_addr    <= {1'b0, ld_n};
                    state       <= ST_LD_WAIT;
                end

                ST_LD_WAIT: begin
                    state <= ST_LD_MUL;
                end

                ST_LD_MUL: begin
                    mul_a <= {{2{cap_rd_q[15]}}, cap_rd_q};
                    mul_b <= {3'b000, rom_q[15:1]};
                    state <= ST_LD_MULW;
                end

                ST_LD_MULW: begin
                    state <= ST_LD_WR;
                end

                ST_LD_WR: begin
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic signed [35:0] win_rnd;
                    /* verilator lint_on UNUSEDSIGNAL */
                    win_rnd   = ($signed(mul_p) + 36'sd4096) >>> 13;
                    fft_we    <= 1'b1;
                    fft_addr  <= bitrev8(ld_n);
                    fft_wdata <= {18'd0, win_rnd[17:0]};
                    if (ld_n == 8'd255) begin
                        bf_stage   <= 3'd0;
                        bf_half    <= 8'd1;
                        bf_base    <= 8'd0;
                        bf_j       <= 8'd0;
                        bf_tw_step <= 8'd128;
                        bf_tw_idx  <= 8'd0;
                        state      <= ST_BF_AD_A;
                    end else begin
                        ld_n  <= ld_n + 8'd1;
                        state <= ST_LD_ADDR;
                    end
                end

                // ---------------------------------------------------------
                // Phase B: 8-Stage In-Place Radix-2 DIT FFT
                // ---------------------------------------------------------
                ST_BF_AD_A: begin
                    logic [7:0] p_cur, q_cur;
                    p_cur    = bf_base + bf_j;
                    q_cur    = p_cur + bf_half;
                    bf_p     <= p_cur;
                    bf_q     <= q_cur;
                    fft_addr <= p_cur;
                    rom_addr <= {2'b10, bf_tw_idx[6:0]};
                    state    <= ST_BF_AD_B;
                end

                ST_BF_AD_B: begin
                    fft_addr <= bf_q;
                    state    <= ST_BF_CAP_A;
                end

                ST_BF_CAP_A: begin
                    ar    <= $signed(fft_rdata[17:0]);
                    ai    <= $signed(fft_rdata[35:18]);
                    wr_tw <= $signed(rom_q[15:0]);
                    wi_tw <= $signed(rom_q[31:16]);
                    state <= ST_BF_CAP_B;
                end

                ST_BF_CAP_B: begin
                    br    <= $signed(fft_rdata[17:0]);
                    bi    <= $signed(fft_rdata[35:18]);
                    state <= ST_BF_M0;
                end

                ST_BF_M0: begin
                    mul_a <= br;
                    mul_b <= {{2{wr_tw[15]}}, wr_tw};
                    state <= ST_BF_M1;
                end

                ST_BF_M1: begin
                    mul_a <= bi;
                    mul_b <= {{2{wi_tw[15]}}, wi_tw};
                    state <= ST_BF_M2;
                end

                ST_BF_M2: begin
                    p1    <= mul_p; // Br * Wr
                    mul_a <= br;
                    mul_b <= {{2{wi_tw[15]}}, wi_tw};
                    state <= ST_BF_M3;
                end

                ST_BF_M3: begin
                    p2    <= mul_p; // Bi * Wi
                    mul_a <= bi;
                    mul_b <= {{2{wr_tw[15]}}, wr_tw};
                    state <= ST_BF_M4;
                end

                ST_BF_M4: begin
                    p3    <= mul_p; // Br * Wi
                    state <= ST_BF_SUB;
                end

                ST_BF_SUB: begin
                    /* verilator lint_off UNUSEDSIGNAL */
                    logic signed [35:0] tr36, ti36;
                    /* verilator lint_on UNUSEDSIGNAL */
                    tr36  = ($signed(p1 - p2) + 36'sd16384) >>> 15;
                    ti36  = ($signed(p3 + mul_p) + 36'sd16384) >>> 15;
                    tr_r  <= tr36[18:0];
                    ti_r  <= ti36[18:0];
                    state <= ST_BF_WR_A;
                end

                ST_BF_WR_A: begin
                    logic signed [18:0] ar19, ai19;
                    logic signed [17:0] ar_n, ai_n;
                    ar19      = {ar[17], ar};
                    ai19      = {ai[17], ai};
                    ar_n      = sat18((ar19 + tr_r + 19'sd1) >>> 1);
                    ai_n      = sat18((ai19 + ti_r + 19'sd1) >>> 1);
                    br_new_r  <= sat18((ar19 - tr_r + 19'sd1) >>> 1);
                    bi_new_r  <= sat18((ai19 - ti_r + 19'sd1) >>> 1);
                    fft_we    <= 1'b1;
                    fft_addr  <= bf_p;
                    fft_wdata <= {ai_n, ar_n};
                    state     <= ST_BF_WR_B;
                end

                ST_BF_WR_B: begin
                    fft_we    <= 1'b1;
                    fft_addr  <= bf_q;
                    fft_wdata <= {bi_new_r, br_new_r};

                    if (bf_j + 8'd1 < bf_half) begin
                        bf_j      <= bf_j + 8'd1;
                        bf_tw_idx <= bf_tw_idx + bf_tw_step;
                        state     <= ST_BF_AD_A;
                    end else begin
                        logic [8:0] next_base;
                        next_base = {1'b0, bf_base} + {bf_half, 1'b0};
                        bf_j      <= 8'd0;
                        bf_tw_idx <= 8'd0;
                        if (!next_base[8]) begin
                            bf_base <= next_base[7:0];
                            state   <= ST_BF_AD_A;
                        end else if (bf_stage == 3'd7) begin
                            mg_band <= 5'd0;
                            mg_bin  <= 8'd1;
                            mg_rem  <= 4'd1;
                            mg_pmax <= 36'd0;
                            state   <= ST_MG_ADDR;
                        end else begin
                            bf_stage   <= bf_stage + 3'd1;
                            bf_half    <= {bf_half[6:0], 1'b0};
                            bf_tw_step <= {1'b0, bf_tw_step[7:1]};
                            bf_base    <= 8'd0;
                            state      <= ST_BF_AD_A;
                        end
                    end
                end

                // ---------------------------------------------------------
                // Phase C: 32-Band Peak Power -> Log2 dB (0..255 = -72..0 dBFS)
                // ---------------------------------------------------------
                ST_MG_ADDR: begin
                    fft_addr <= mg_bin;
                    state    <= ST_MG_WAIT;
                end

                ST_MG_WAIT: begin
                    state <= ST_MG_CAP;
                end

                ST_MG_CAP: begin
                    br    <= $signed(fft_rdata[17:0]);
                    bi    <= $signed(fft_rdata[35:18]);
                    state <= ST_MG_M0;
                end

                ST_MG_M0: begin
                    mul_a <= br;
                    mul_b <= br;
                    state <= ST_MG_M1;
                end

                ST_MG_M1: begin
                    mul_a <= bi;
                    mul_b <= bi;
                    state <= ST_MG_M2;
                end

                ST_MG_M2: begin
                    p1    <= mul_p; // Re^2
                    state <= ST_MG_ACC;
                end

                ST_MG_ACC: begin
                    logic [35:0] pwr36;
                    pwr36 = $unsigned(p1) + $unsigned(mul_p);
                    if (pwr36 > mg_pmax) mg_pmax <= pwr36;
                    mg_bin <= mg_bin + 8'd1;
                    if (mg_rem == 4'd1) begin
                        state <= ST_MG_MSB;
                    end else begin
                        mg_rem <= mg_rem - 4'd1;
                        state  <= ST_MG_ADDR;
                    end
                end

                ST_MG_MSB: begin
                    pmax_nz_r  <= pmax_nz;
                    pmax_msb_r <= pmax_msb;
                    state      <= ST_MG_SHIFT;
                end

                ST_MG_SHIFT: begin
                    pmax_frac5_r <= pmax_norm[34:30];
                    state        <= ST_MG_LOG;
                end

                ST_MG_LOG: begin
                    log2_q6_r <= {pmax_msb_r, 6'd0} + {6'd0, fft256_log2_frac_lut(pmax_frac5_r)};
                    state     <= ST_MG_SCALE;
                end

                ST_MG_SCALE: begin
                    logic [11:0] d12;
                    db_zero_r <= !pmax_nz_r || (log2_q6_r <= 12'd389);
                    d12       = log2_q6_r - 12'd389;
                    prod20_r  <= ({8'd0, d12} << 7) + ({8'd0, d12} << 5)
                               + ({8'd0, d12} << 3) + ({8'd0, d12} << 1)
                               + {8'd0, d12} + 20'd512;
                    state     <= ST_MG_DB;
                end

                ST_MG_DB: begin
                    logic [7:0] db_u8;
                    if (db_zero_r) begin
                        db_u8 = 8'd0;
                    end else begin
                        db_u8 = (prod20_r[19:10] > 10'd255) ? 8'd255 : prod20_r[17:10];
                    end
                    bands_we    <= 1'b1;
                    bands_waddr <= {!bands_rd_bank, mg_band};
                    bands_wdata <= db_u8;
                    mg_pmax     <= 36'd0;

                    if (mg_band == 5'd31) begin
                        state <= ST_PUBLISH;
                    end else begin
                        logic [4:0] nxt_b;
                        nxt_b   = mg_band + 5'd1;
                        mg_band <= nxt_b;
                        mg_rem  <= get_band_width(nxt_b);
                        state   <= ST_MG_ADDR;
                    end
                end

                ST_PUBLISH: begin
                    bands_rd_bank  <= !bands_rd_bank;
                    fft_frame_cnt  <= fft_frame_cnt + 16'd1;
                    fft_valid_seen <= 1'b1;
                    state          <= ST_IDLE;
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
