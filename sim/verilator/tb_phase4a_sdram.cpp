#include "Vphase4a_sim_wrap.h"
#include "verilated.h"

#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <random>
#include <unordered_map>
#include <vector>

double sc_time_stamp() { return 0.0; }

namespace {

class SdramSim {
public:
    SdramSim() : dut_(new Vphase4a_sim_wrap) {
        dut_->clk = 0;
        dut_->sdram_clk = 1; // 180-deg phase shift vs clk
        dut_->rst_n = 0;
        dut_->p0_req_valid = 0;
        dut_->p0_req_we = 0;
        dut_->p0_req_addr = 0;
        dut_->p0_req_len = 0;
        dut_->p0_wdata = 0;
        dut_->p0_wdqm = 0;
        dut_->p1_enable = 0;
        dut_->p1_clear = 0;
        dut_->p1_base_addr = 0;
        dut_->p1_ring_words = 1024;
        dut_->p1_audio_rd_en = 0;
        dut_->p2_enable = 0;
        dut_->p2_clear = 0;
        dut_->p2_base_addr = 0;
        dut_->p2_ring_words = 1024;
        dut_->p2_audio_rd_en = 0;
        dut_->p3_enable = 0;
        dut_->p3_clear = 0;
        dut_->p3_base_addr = 0;
        dut_->p3_ring_words = 1024;
        dut_->p3_audio_wr_en = 0;
        dut_->p3_audio_wr_data = 0;
        for (int i = 0; i < 6; ++i) step();
        dut_->rst_n = 1;
    }

    ~SdramSim() {
        dut_->final();
        delete dut_;
    }

    void step() {
        // Phase 0: clk=0, sdram_clk=1 (falling clk_sys / rising sdram_clk already happened)
        dut_->clk = 0;
        dut_->sdram_clk = 1;
        dut_->eval();
        // Rising clk_sys (sdram_clk=0)
        dut_->clk = 1;
        dut_->sdram_clk = 0;
        dut_->eval();
        // Mid-cycle rising sdram_clk (clk=0, sdram_clk=1)
        dut_->clk = 0;
        dut_->sdram_clk = 1;
        dut_->eval();
    }

    Vphase4a_sim_wrap* dut() { return dut_; }

    void p0_write(uint32_t addr, const std::vector<uint32_t>& words, const std::vector<uint8_t>* dqms = nullptr) {
        dut_->p0_req_valid = 1;
        dut_->p0_req_we = 1;
        dut_->p0_req_addr = addr & 0x1FFFFFU;
        dut_->p0_req_len = static_cast<uint8_t>(words.size());
        size_t widx = 0;
        uint64_t guard = 0;
        bool accepted = false;
        while (true) {
            dut_->p0_wdata = (widx < words.size()) ? words[widx] : 0U;
            dut_->p0_wdqm = (dqms && widx < dqms->size()) ? (*dqms)[widx] : 0U;
            dut_->eval();
            const bool ready = (dut_->p0_req_ready != 0);
            const bool ack = (dut_->p0_wdata_ack != 0);
            const bool done = (dut_->p0_burst_done != 0);
            step();
            if (!accepted && ready) {
                accepted = true;
                dut_->p0_req_valid = 0;
            }
            if (ack && widx < words.size()) {
                ++widx;
            }
            if (done) break;
            if (++guard > 50000ULL) {
                std::cerr << "[FAIL] p0_write timeout\n";
                std::exit(1);
            }
        }
        if (dut_->violation_cnt != 0) {
            std::cerr << "[FAIL] JEDEC violation during p0_write cnt=" << dut_->violation_cnt
                      << " mask=0x" << std::hex << dut_->viol_mask << std::dec << "\n";
            std::exit(1);
        }
    }

    std::vector<uint32_t> p0_read(uint32_t addr, size_t len) {
        std::vector<uint32_t> out;
        out.reserve(len);
        dut_->p0_req_valid = 1;
        dut_->p0_req_we = 0;
        dut_->p0_req_addr = addr & 0x1FFFFFU;
        dut_->p0_req_len = static_cast<uint8_t>(len);
        uint64_t guard = 0;
        bool accepted = false;
        while (true) {
            dut_->eval();
            const bool ready = (dut_->p0_req_ready != 0);
            const bool rvld = (dut_->p0_rdata_valid != 0);
            const uint32_t rdat = dut_->p0_rdata;
            const bool done = (dut_->p0_burst_done != 0);
            step();
            if (!accepted && ready) {
                accepted = true;
                dut_->p0_req_valid = 0;
            }
            if (rvld) out.push_back(rdat);
            if (done) break;
            if (++guard > 50000ULL) {
                std::cerr << "[FAIL] p0_read timeout\n";
                std::exit(1);
            }
        }
        if (out.size() != len) {
            std::cerr << "[FAIL] p0_read count mismatch got=" << out.size() << " exp=" << len << "\n";
            std::exit(1);
        }
        if (dut_->violation_cnt != 0) {
            std::cerr << "[FAIL] JEDEC violation during p0_read cnt=" << dut_->violation_cnt
                      << " mask=0x" << std::hex << dut_->viol_mask << std::dec << "\n";
            std::exit(1);
        }
        return out;
    }

private:
    Vphase4a_sim_wrap* dut_;
};

uint32_t prbs_word(uint32_t idx) {
    uint32_t x = idx ^ 0xA5A55A5AU;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return x + 0x9E3779B9U;
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    SdramSim sim;
    auto* d = sim.dut();

    // 1. Verify full JEDEC init (~15,000 cycles)
    uint64_t init_cycles = 0;
    while (!d->init_done && init_cycles < 25000ULL) {
        sim.step();
        ++init_cycles;
    }
    if (!d->init_done || !d->init_verified || d->violation_cnt != 0) {
        std::cerr << "[FAIL] Init failed init_done=" << static_cast<int>(d->init_done)
                  << " init_ver=" << static_cast<int>(d->init_verified)
                  << " viol=" << d->violation_cnt << "\n";
        return 1;
    }
    std::cout << "[PASS] Test 1: JEDEC 200us power-up init OK in " << init_cycles
              << " cycles (0 violations)\n";

    // 2. Single-word & burst writes/reads across bank boundaries & 256-word row/page splits + DQM masks
    std::unordered_map<uint32_t, uint32_t> shadow;

    // 2a. Explicit 256-word page boundary split: row 0 col 250 len 16 (crosses col 255 -> row 1 col 0..9)
    std::vector<uint32_t> split_w(16);
    for (uint32_t i = 0; i < 16; ++i) {
        split_w[i] = 0xCAFE0000U + i;
        shadow[250U + i] = split_w[i];
    }
    sim.p0_write(250U, split_w);
    auto split_r = sim.p0_read(250U, 16);
    for (size_t i = 0; i < 16; ++i) {
        if (split_r[i] != split_w[i]) {
            std::cerr << "[FAIL] Page-split mismatch at i=" << i << "\n";
            return 1;
        }
    }

    // 2b. Bank-to-bank rollover: bank 0 last row (row 2047 col 252) len 12 -> bank 1 row 0 col 0..7
    const uint32_t bank_edge = (2047U << 8) + 252U;
    std::vector<uint32_t> bank_w(12);
    for (uint32_t i = 0; i < 12; ++i) {
        bank_w[i] = 0xBEEF1000U + i;
        shadow[bank_edge + i] = bank_w[i];
    }
    sim.p0_write(bank_edge, bank_w);
    auto bank_r = sim.p0_read(bank_edge, 12);
    for (size_t i = 0; i < 12; ++i) {
        if (bank_r[i] != bank_w[i]) {
            std::cerr << "[FAIL] Bank-edge mismatch at i=" << i << "\n";
            return 1;
        }
    }

    // 2c. Byte-mask DQM[3:0] partial byte overwrites
    sim.p0_write(0x100U, {0x11223344U});
    sim.p0_write(0x100U, {0xAABBCCDDU}, new std::vector<uint8_t>{0xAU}); // mask bytes 3 & 1 -> keep 0x11,0x33; write BB,DD
    auto dqm_r = sim.p0_read(0x100U, 1);
    if (dqm_r[0] != 0x11BB33DDU) {
        std::cerr << "[FAIL] DQM mask mismatch got=0x" << std::hex << dqm_r[0] << " exp=0x11BB33DD\n" << std::dec;
        return 1;
    }

    // 2d. Address uniqueness across all 21 address bits + 64-word bursts
    for (int bit = 0; bit < 21; ++bit) {
        uint32_t a = 1U << bit;
        uint32_t v = 0x5A000000U ^ (0x111111U * static_cast<uint32_t>(bit + 1));
        sim.p0_write(a, {v});
        shadow[a] = v;
    }
    // Check base word 0 wasn't aliased!
    sim.p0_write(0U, {0x12345678U});
    shadow[0U] = 0x12345678U;
    for (int bit = 0; bit < 21; ++bit) {
        uint32_t a = 1U << bit;
        auto got = sim.p0_read(a, 1);
        if (got[0] != shadow[a]) {
            std::cerr << "[FAIL] Addr alias at bit " << bit << "\n";
            return 1;
        }
    }
    if (sim.p0_read(0U, 1)[0] != 0x12345678U) {
        std::cerr << "[FAIL] Addr 0 clobbered by power-of-2 writes\n";
        return 1;
    }
    std::cout << "[PASS] Test 2: Page-split, bank-boundary, DQM byte-mask, and 21-bit address uniqueness OK\n";

    // 3. Seed SDRAM regions for concurrent 4-port audio-profile + refresh soak (60,000+ cycles)
    // Port 1 (Deck A): base 0x040000 (bank 0, row 1024), ring 2048 words
    // Port 2 (Deck B): base 0x0C0000 (bank 1, row 1024), ring 2048 words
    // Port 3 (Record): base 0x140000 (bank 2, row 1024), ring 2048 words
    const uint32_t p1_base = 0x040000U;
    const uint32_t p2_base = 0x0C0000U;
    const uint32_t p3_base = 0x140000U;
    const uint32_t ring_len = 2048U;

    for (uint32_t off = 0; off < ring_len; off += 64U) {
        std::vector<uint32_t> va(64), vb(64);
        for (uint32_t j = 0; j < 64U; ++j) {
            va[j] = prbs_word(0x100000U + off + j);
            vb[j] = prbs_word(0x200000U + off + j);
        }
        sim.p0_write(p1_base + off, va);
        sim.p0_write(p2_base + off, vb);
    }

    d->p1_base_addr = p1_base;
    d->p1_ring_words = ring_len;
    d->p2_base_addr = p2_base;
    d->p2_ring_words = ring_len;
    d->p3_base_addr = p3_base;
    d->p3_ring_words = ring_len;

    d->p1_enable = 1;
    d->p2_enable = 1;
    d->p3_enable = 1;

    // Warm up Deck A/B prefetch FIFOs (>= 128 words) before 48 kHz consumer starts
    for (int i = 0; i < 4000; ++i) sim.step();
    if (d->p1_fifo_level < 128 || d->p2_fifo_level < 128) {
        std::cerr << "[FAIL] Prefetch FIFOs failed to fill levels=(" << d->p1_fifo_level
                  << "," << d->p2_fifo_level << ")\n";
        return 1;
    }

    // Run 60,000 cycles with high-rate audio consumers (every 40 cyc ~= 37.5x 48 kHz!),
    // Mix record producer, AND Port 0 random single/burst writes & reads simultaneously!
    std::mt19937 rng(20261213U);
    std::unordered_map<uint32_t, uint32_t> p0_golden;
    uint32_t p1_idx = 0, p2_idx = 0, p3_idx = 0;

    bool p0_active = false;
    bool p0_is_wr = false;
    uint32_t p0_addr = 0;
    uint32_t p0_len = 0;
    std::vector<uint32_t> p0_buf;
    size_t p0_w_pos = 0;
    std::vector<uint32_t> p0_rd_got;

    for (uint32_t cyc = 0; cyc < 65000U; ++cyc) {
        const bool audio_tick = ((cyc % 40U) == 0U); // Aggressive 37.5x real-time stress!
        d->p1_audio_rd_en = 0;
        d->p2_audio_rd_en = 0;
        d->p3_audio_wr_en = 0;

        if (audio_tick) {
            if (d->p1_audio_empty || d->p2_audio_empty || d->p3_audio_full) {
                std::cerr << "[FAIL] Audio FIFO stall at cyc=" << cyc
                          << " empty=(" << static_cast<int>(d->p1_audio_empty) << ","
                          << static_cast<int>(d->p2_audio_empty) << ") full="
                          << static_cast<int>(d->p3_audio_full) << "\n";
                return 1;
            }
            const uint32_t got_a = d->p1_audio_rd_data;
            const uint32_t exp_a = prbs_word(0x100000U + (p1_idx % ring_len));
            const uint32_t got_b = d->p2_audio_rd_data;
            const uint32_t exp_b = prbs_word(0x200000U + (p2_idx % ring_len));
            if (got_a != exp_a || got_b != exp_b) {
                std::cerr << "[FAIL] Stream data mismatch at idx=" << p1_idx
                          << " A=0x" << std::hex << got_a << "/0x" << exp_a
                          << " B=0x" << got_b << "/0x" << exp_b << std::dec << "\n";
                return 1;
            }
            d->p1_audio_rd_en = 1;
            d->p2_audio_rd_en = 1;
            d->p3_audio_wr_en = 1;
            d->p3_audio_wr_data = prbs_word(0x300000U + p3_idx);
            ++p1_idx;
            ++p2_idx;
            ++p3_idx;
        }

        // Port 0 concurrent random burst writes/reads inside bank 3 (0x180000..0x180FFF)
        if (!p0_active && ((cyc % 97U) == 13U)) {
            p0_addr = 0x180000U + (rng() % 512U);
            p0_len = 1U + (rng() % 16U);
            p0_is_wr = p0_golden.empty() || ((rng() & 1U) == 0U);
            if (!p0_is_wr) {
                // Only read addresses already written
                bool all_known = true;
                for (uint32_t j = 0; j < p0_len; ++j) {
                    if (p0_golden.find(p0_addr + j) == p0_golden.end()) {
                        all_known = false;
                        break;
                    }
                }
                if (!all_known) p0_is_wr = true;
            }
            p0_buf.resize(p0_len);
            if (p0_is_wr) {
                for (uint32_t j = 0; j < p0_len; ++j) {
                    p0_buf[j] = rng();
                }
            }
            p0_w_pos = 0;
            p0_rd_got.clear();
            p0_active = true;
            d->p0_req_valid = 1;
            d->p0_req_we = p0_is_wr ? 1 : 0;
            d->p0_req_addr = p0_addr;
            d->p0_req_len = static_cast<uint8_t>(p0_len);
            d->p0_wdqm = 0;
        }

        if (p0_active) {
            d->p0_wdata = (p0_is_wr && p0_w_pos < p0_buf.size()) ? p0_buf[p0_w_pos] : 0U;
        }
        d->eval();
        const bool p0_acc = p0_active && (d->p0_req_valid != 0) && (d->p0_req_ready != 0);
        const bool p0_ack = p0_active && (d->p0_wdata_ack != 0);
        const bool p0_rv = p0_active && (d->p0_rdata_valid != 0);
        const uint32_t p0_rdat = d->p0_rdata;
        const bool p0_done = p0_active && (d->p0_burst_done != 0);

        sim.step();

        if (p0_acc) d->p0_req_valid = 0;
        if (p0_ack && p0_w_pos < p0_buf.size()) ++p0_w_pos;
        if (p0_rv) p0_rd_got.push_back(p0_rdat);
        if (p0_done) {
            if (p0_is_wr) {
                for (uint32_t j = 0; j < p0_len; ++j) {
                    p0_golden[p0_addr + j] = p0_buf[j];
                }
            } else {
                if (p0_rd_got.size() != p0_len) {
                    std::cerr << "[FAIL] Concurrent P0 read len mismatch\n";
                    return 1;
                }
                for (uint32_t j = 0; j < p0_len; ++j) {
                    if (p0_rd_got[j] != p0_golden[p0_addr + j]) {
                        std::cerr << "[FAIL] Concurrent P0 read data mismatch\n";
                        return 1;
                    }
                }
            }
            p0_active = false;
        }
    }

    // Drain any in-flight P0 transaction & let P3 finish flushing
    while (p0_active) {
        d->eval();
        const bool p0_acc = (d->p0_req_valid != 0) && (d->p0_req_ready != 0);
        const bool p0_ack = (d->p0_wdata_ack != 0);
        const bool p0_rv = (d->p0_rdata_valid != 0);
        const uint32_t p0_rdat = d->p0_rdata;
        const bool p0_done = (d->p0_burst_done != 0);
        if (p0_is_wr && p0_w_pos < p0_buf.size()) d->p0_wdata = p0_buf[p0_w_pos];
        sim.step();
        if (p0_acc) d->p0_req_valid = 0;
        if (p0_ack && p0_w_pos < p0_buf.size()) ++p0_w_pos;
        if (p0_rv) p0_rd_got.push_back(p0_rdat);
        if (p0_done) {
            if (p0_is_wr) {
                for (uint32_t j = 0; j < p0_len; ++j) p0_golden[p0_addr + j] = p0_buf[j];
            }
            p0_active = false;
        }
    }
    d->p1_audio_rd_en = 0;
    d->p2_audio_rd_en = 0;
    d->p3_audio_wr_en = 0;
    for (int i = 0; i < 1000; ++i) sim.step();
    d->p1_enable = 0;
    d->p2_enable = 0;
    d->p3_enable = 0;
    for (int i = 0; i < 400; ++i) sim.step();

    // Verify Mix Record data written to SDRAM via Port 3 (up to words_written)
    const uint32_t p3_written = d->p3_words_written;
    if (p3_written < 512U) {
        std::cerr << "[FAIL] Too few P3 recorded words=" << p3_written << "\n";
        return 1;
    }
    for (uint32_t off = 0; off < p3_written; off += 32U) {
        auto rec = sim.p0_read(p3_base + (off % ring_len), 32U);
        // Latest ring pass overwrote earlier passes; verify last pass covering [off % ring_len]
        for (uint32_t j = 0; j < 32U; ++j) {
            const uint32_t slot = (off + j) % ring_len;
            // Only verify up to final non-wrapped window if > 1 pass
            uint32_t latest_idx = slot;
            while (latest_idx + ring_len < p3_written) latest_idx += ring_len;
            if (rec[j] != prbs_word(0x300000U + latest_idx)) {
                std::cerr << "[FAIL] P3 SDRAM record mismatch at slot=" << slot << "\n";
                return 1;
            }
        }
    }

    if (d->violation_cnt != 0 || d->p1_fifo_err_cnt != 0 || d->p2_fifo_err_cnt != 0 || d->p3_fifo_err_cnt != 0) {
        std::cerr << "[FAIL] Errors: jedec_viol=" << d->violation_cnt
                  << " fifo_errs=(" << d->p1_fifo_err_cnt << "," << d->p2_fifo_err_cnt
                  << "," << d->p3_fifo_err_cnt << ")\n";
        return 1;
    }

    std::cout << "[PASS] Test 3: 65,000-cycle 4-port concurrent stress OK ("
              << "A_frames=" << p1_idx << ", B_frames=" << p2_idx
              << ", rec_written=" << p3_written << ", refreshes=" << d->ref_seen_cnt
              << ", 0 FIFO errs, 0 JEDEC violations)\n";
    std::cout << "ALL PHASE 4A VERILATOR JEDEC SDRAM GATES PASSED.\n";
    return 0;
}
