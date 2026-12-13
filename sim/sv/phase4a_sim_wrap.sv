// Simulation harness connecting sdram_arbiter + gw2ar_sdram_ctrl + JEDEC sdram_model_gw2ar18
// Uses 180-degree phase-shifted sdram_clk (~clk) matching rPLL CLKOUTP.
`timescale 1ns/1ps

module phase4a_sim_wrap #(
    parameter int unsigned INIT_CYCLES   = 15000,
    parameter int unsigned CAS_LATENCY   = 3,
    parameter int unsigned RD_PIPE_EXTRA = 0
) (
    input  logic        clk,
    input  logic        sdram_clk,
    input  logic        rst_n,
    output logic        init_done,
    output logic        init_verified,
    output logic [31:0] violation_cnt,
    output logic [31:0] viol_mask,
    output logic [31:0] refresh_cnt,
    output logic [31:0] ref_seen_cnt,

    // Port 0: Host/DMA
    input  logic        p0_req_valid,
    output logic        p0_req_ready,
    input  logic        p0_req_we,
    input  logic [20:0] p0_req_addr,
    input  logic [6:0]  p0_req_len,
    output logic        p0_wdata_ack,
    input  logic [31:0] p0_wdata,
    input  logic [3:0]  p0_wdqm,
    output logic        p0_rdata_valid,
    output logic [31:0] p0_rdata,
    output logic        p0_burst_done,

    // Port 1: Deck A Prefetch
    input  logic        p1_enable,
    input  logic        p1_clear,
    input  logic [20:0] p1_base_addr,
    input  logic [21:0] p1_ring_words,
    input  logic        p1_audio_rd_en,
    output logic [31:0] p1_audio_rd_data,
    output logic        p1_audio_empty,
    output logic [8:0]  p1_fifo_level,
    output logic [31:0] p1_words_fetched,
    output logic [15:0] p1_fifo_err_cnt,

    // Port 2: Deck B Prefetch
    input  logic        p2_enable,
    input  logic        p2_clear,
    input  logic [20:0] p2_base_addr,
    input  logic [21:0] p2_ring_words,
    input  logic        p2_audio_rd_en,
    output logic [31:0] p2_audio_rd_data,
    output logic        p2_audio_empty,
    output logic [8:0]  p2_fifo_level,
    output logic [31:0] p2_words_fetched,
    output logic [15:0] p2_fifo_err_cnt,

    // Port 3: Mix Record Writeback
    input  logic        p3_enable,
    input  logic        p3_clear,
    input  logic [20:0] p3_base_addr,
    input  logic [21:0] p3_ring_words,
    input  logic        p3_audio_wr_en,
    input  logic [31:0] p3_audio_wr_data,
    output logic        p3_audio_full,
    output logic [8:0]  p3_fifo_level,
    output logic [31:0] p3_words_written,
    output logic [15:0] p3_fifo_err_cnt
);
    logic        sdram_req_valid, sdram_req_ready, sdram_req_we;
    logic [20:0] sdram_req_addr;
    logic [6:0]  sdram_req_len;
    logic        sdram_wdata_ack, sdram_rdata_valid, sdram_burst_done;
    logic [31:0] sdram_wdata, sdram_rdata;
    logic [3:0]  sdram_wdqm;

    logic        sdram_cke, sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_wen_n;
    logic [1:0]  sdram_ba;
    logic [10:0] sdram_addr;
    logic [3:0]  sdram_dqm;
    logic [31:0] sdram_dq_out, sdram_dq_in;
    logic        sdram_dq_oe;
    logic        model_dq_driving_unused;

    sdram_arbiter #(.AUDIO_BURST_LEN(32)) u_arb (
        .clk               (clk),
        .rst_n             (rst_n),
        .p0_req_valid      (p0_req_valid),
        .p0_req_ready      (p0_req_ready),
        .p0_req_we         (p0_req_we),
        .p0_req_addr       (p0_req_addr),
        .p0_req_len        (p0_req_len),
        .p0_wdata_ack      (p0_wdata_ack),
        .p0_wdata          (p0_wdata),
        .p0_wdqm           (p0_wdqm),
        .p0_rdata_valid    (p0_rdata_valid),
        .p0_rdata          (p0_rdata),
        .p0_burst_done     (p0_burst_done),
        .p1_enable         (p1_enable),
        .p1_clear          (p1_clear),
        .p1_base_addr      (p1_base_addr),
        .p1_ring_words     (p1_ring_words),
        .p1_audio_rd_en    (p1_audio_rd_en),
        .p1_audio_rd_data  (p1_audio_rd_data),
        .p1_audio_empty    (p1_audio_empty),
        .p1_fifo_level     (p1_fifo_level),
        .p1_words_fetched  (p1_words_fetched),
        .p1_fifo_err_cnt   (p1_fifo_err_cnt),
        .p2_enable         (p2_enable),
        .p2_clear          (p2_clear),
        .p2_base_addr      (p2_base_addr),
        .p2_ring_words     (p2_ring_words),
        .p2_audio_rd_en    (p2_audio_rd_en),
        .p2_audio_rd_data  (p2_audio_rd_data),
        .p2_audio_empty    (p2_audio_empty),
        .p2_fifo_level     (p2_fifo_level),
        .p2_words_fetched  (p2_words_fetched),
        .p2_fifo_err_cnt   (p2_fifo_err_cnt),
        .p3_enable         (p3_enable),
        .p3_clear          (p3_clear),
        .p3_base_addr      (p3_base_addr),
        .p3_ring_words     (p3_ring_words),
        .p3_audio_wr_en    (p3_audio_wr_en),
        .p3_audio_wr_data  (p3_audio_wr_data),
        .p3_audio_full     (p3_audio_full),
        .p3_fifo_level     (p3_fifo_level),
        .p3_words_written  (p3_words_written),
        .p3_fifo_err_cnt   (p3_fifo_err_cnt),
        .sdram_init_done   (init_done),
        .sdram_req_valid   (sdram_req_valid),
        .sdram_req_ready   (sdram_req_ready),
        .sdram_req_we      (sdram_req_we),
        .sdram_req_addr    (sdram_req_addr),
        .sdram_req_len     (sdram_req_len),
        .sdram_wdata_ack   (sdram_wdata_ack),
        .sdram_wdata       (sdram_wdata),
        .sdram_wdqm        (sdram_wdqm),
        .sdram_rdata_valid (sdram_rdata_valid),
        .sdram_rdata       (sdram_rdata),
        .sdram_burst_done  (sdram_burst_done)
    );

    gw2ar_sdram_ctrl #(
        .INIT_CYCLES   (INIT_CYCLES),
        .CAS_LATENCY   (CAS_LATENCY),
        .RD_PIPE_EXTRA (RD_PIPE_EXTRA)
    ) u_ctrl (
        .clk          (clk),
        .rst_n        (rst_n),
        .init_done    (init_done),
        .refresh_cnt  (refresh_cnt),
        .req_valid    (sdram_req_valid),
        .req_ready    (sdram_req_ready),
        .req_we       (sdram_req_we),
        .req_addr     (sdram_req_addr),
        .req_len      (sdram_req_len),
        .wdata_ack    (sdram_wdata_ack),
        .wdata        (sdram_wdata),
        .wdqm         (sdram_wdqm),
        .rdata_valid  (sdram_rdata_valid),
        .rdata        (sdram_rdata),
        .burst_done   (sdram_burst_done),
        .sdram_cke    (sdram_cke),
        .sdram_cs_n   (sdram_cs_n),
        .sdram_ras_n  (sdram_ras_n),
        .sdram_cas_n  (sdram_cas_n),
        .sdram_wen_n  (sdram_wen_n),
        .sdram_ba     (sdram_ba),
        .sdram_addr   (sdram_addr),
        .sdram_dqm    (sdram_dqm),
        .sdram_dq_out (sdram_dq_out),
        .sdram_dq_oe  (sdram_dq_oe),
        .sdram_dq_in  (sdram_dq_in)
    );

    sdram_model_gw2ar18 u_model (
        .sdram_clk             (sdram_clk),
        .rst_n                 (rst_n),
        .sdram_cke             (sdram_cke),
        .sdram_cs_n            (sdram_cs_n),
        .sdram_ras_n           (sdram_ras_n),
        .sdram_cas_n           (sdram_cas_n),
        .sdram_wen_n           (sdram_wen_n),
        .sdram_ba              (sdram_ba),
        .sdram_addr            (sdram_addr),
        .sdram_dqm             (sdram_dqm),
        .sdram_dq_from_ctrl    (sdram_dq_out),
        .sdram_dq_oe_from_ctrl (sdram_dq_oe),
        .sdram_dq_to_ctrl      (sdram_dq_in),
        .sdram_dq_driving      (model_dq_driving_unused),
        .init_verified         (init_verified),
        .violation_cnt         (violation_cnt),
        .viol_mask             (viol_mask),
        .ref_seen_cnt          (ref_seen_cnt)
    );
endmodule
