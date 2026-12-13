// Phase 1 STA & Gowin Synthesis Wrapper for mixer_core @ 72.000 MHz on Tang Nano 20K
// Feeds all mixer_core inputs from serial-shift + LFSR stimulus so zero DSP paths are pruned.
`timescale 1ns/1ps

module tangdeck_phase1_sta_wrap (
    input  logic       clk_27m,
    input  logic       uart_rx,
    output logic       uart_tx,
    input  logic       btn_s1,
    input  logic       btn_s2,
    output logic [5:0] led_n
);
    logic clk_sys;
    logic pll_lock;
    logic clkoutp_unused, clkoutd_unused, clkoutd3_unused;

    rPLL #(
        .FCLKIN         ("27"),
        .DYN_IDIV_SEL   ("false"),
        .IDIV_SEL       (2),
        .DYN_FBDIV_SEL  ("false"),
        .FBDIV_SEL      (7),
        .DYN_ODIV_SEL   ("false"),
        .ODIV_SEL       (8),
        .PSDA_SEL       ("0000"),
        .DYN_DA_EN      ("true"),
        .DUTYDA_SEL     ("1000"),
        .CLKOUT_FT_DIR  (1'b1),
        .CLKOUTP_FT_DIR (1'b1),
        .CLKOUT_DLY_STEP(0),
        .CLKOUTP_DLY_STEP(0),
        .CLKFB_SEL      ("internal"),
        .CLKOUT_BYPASS  ("false"),
        .CLKOUTP_BYPASS ("false"),
        .CLKOUTD_BYPASS ("false"),
        .DYN_SDIV_SEL   (2),
        .CLKOUTD_SRC    ("CLKOUT"),
        .CLKOUTD3_SRC   ("CLKOUT"),
        .DEVICE         ("GW2A-18C")
    ) u_rpll (
        .CLKOUT   (clk_sys),
        .LOCK     (pll_lock),
        .CLKOUTP  (clkoutp_unused),
        .CLKOUTD  (clkoutd_unused),
        .CLKOUTD3 (clkoutd3_unused),
        .RESET    (1'b0),
        .RESET_P  (1'b0),
        .CLKIN    (clk_27m),
        .CLKFB    (1'b0),
        .FBDSEL   (6'b000000),
        .IDSEL    (6'b000000),
        .ODSEL    (6'b000000),
        .PSDA     (4'b0000),
        .DUTYDA   (4'b0000),
        .FDLY     (4'b0000)
    );

    logic [11:0] por_cnt = 12'd0;
    logic        por_done = 1'b0;
    always_ff @(posedge clk_27m) begin
        if (por_cnt != 12'hFFF) begin
            por_cnt  <= por_cnt + 12'd1;
            por_done <= 1'b0;
        end else begin
            por_done <= 1'b1;
        end
    end

    logic rst_sync_n;
    reset_sync #(.STAGES(3)) u_rst_sync (
        .clk         (clk_sys),
        .async_rst_n (por_done && pll_lock),
        .rst_sync_n  (rst_sync_n)
    );

    // Serial shift + LFSR stimulus to keep every mixer_core input dynamic
    logic [131:0] stim_sr;
    logic [2:0]   in_sync;

    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            in_sync <= 3'b000;
            stim_sr <= 132'h1357_9BDF_2468_ACE0_FDB9_7531_0246_8ACE_5;
        end else begin
            in_sync <= {uart_rx, btn_s1, btn_s2};
            stim_sr <= {stim_sr[130:0], stim_sr[131] ^ stim_sr[97] ^ in_sync[0] ^ in_sync[1] ^ in_sync[2]};
        end
    end

    logic               in_ready;
    logic               out_valid;
    logic signed [15:0] master_l_q15, master_r_q15;
    logic signed [23:0] master_l_q23, master_r_q23;
    logic               clip_l, clip_r;

    mixer_core #(.SMOOTHER_SHIFT_K(6)) u_mixer_core (
        .clk               (clk_sys),
        .rst_n             (rst_sync_n),
        .in_valid          (stim_sr[131]),
        .in_ready          (in_ready),
        .snap_smoothers    (stim_sr[130]),
        .ctrl_snap_now     (1'b0),
        .deck_a_l_q15      ($signed(stim_sr[15:0])),
        .deck_a_r_q15      ($signed(stim_sr[31:16])),
        .deck_b_l_q15      ($signed(stim_sr[47:32])),
        .deck_b_r_q15      ($signed(stim_sr[63:48])),
        .ctrl_gain_a_uq15  (stim_sr[79:64]),
        .ctrl_gain_b_uq15  (stim_sr[95:80]),
        .ctrl_master_uq15  (stim_sr[111:96]),
        .ctrl_xfade_uq0_16 (stim_sr[127:112]),
        .ctrl_xfade_linear (stim_sr[128]),
        .out_valid         (out_valid),
        .out_ready         (stim_sr[129]),
        .master_l_q15      (master_l_q15),
        .master_r_q15      (master_r_q15),
        .master_l_q23      (master_l_q23),
        .master_r_q23      (master_r_q23),
        .clip_l            (clip_l),
        .clip_r            (clip_r)
    );

    logic [6:0] out_reg;
    always_ff @(posedge clk_sys or negedge rst_sync_n) begin
        if (!rst_sync_n) begin
            out_reg <= 7'b1111111;
        end else begin
            out_reg[0] <= ^master_l_q15 ^ ^master_r_q15 ^ in_ready;
            out_reg[1] <= ^master_l_q23;
            out_reg[2] <= ^master_r_q23;
            out_reg[3] <= out_valid;
            out_reg[4] <= clip_l;
            out_reg[5] <= clip_r;
            out_reg[6] <= (^master_l_q15[7:0]) ^ (^master_r_q23[15:8]) ^ out_valid;
        end
    end

    assign led_n   = ~out_reg[5:0];
    assign uart_tx = out_reg[6];
endmodule
