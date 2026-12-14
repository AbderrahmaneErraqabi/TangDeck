#include <algorithm>
#include <cmath>
#include <cstdint>
#include <numbers>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vphase4_full_sim_wrap.h"
#include "tangdeck_ref/deck_engine.hpp"
#include "verilated.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint32_t kBitTicks = 24; // 3,000,000 baud @ 72 MHz

constexpr uint8_t CMD_PING               = 0x01;
constexpr uint8_t CMD_SDRAM_WRITE_SECTOR = 0x03;
constexpr uint8_t CMD_SDRAM_CRC32        = 0x04;
constexpr uint8_t CMD_SDRAM_READ_WINDOW  = 0x05;
constexpr uint8_t CMD_SET_CTRL           = 0x10;
constexpr uint8_t CMD_SET_DECK_DSP       = 0x11;
constexpr uint8_t CMD_DECK_CMD           = 0x12;
constexpr uint8_t CMD_REC_CMD            = 0x13;
constexpr uint8_t CMD_READ_EVENT_LOG     = 0x14;
constexpr uint8_t CMD_STATUS             = 0x15;
constexpr uint8_t RSP_NACK               = 0xFF;

uint16_t crc16_ccitt(const uint8_t* data, size_t n) {
    uint16_t crc = 0xFFFFU;
    for (size_t i = 0; i < n; ++i) {
        crc ^= static_cast<uint16_t>(data[i]) << 8U;
        for (int b = 0; b < 8; ++b) {
            crc = (crc & 0x8000U) ? static_cast<uint16_t>((crc << 1U) ^ 0x1021U)
                                    : static_cast<uint16_t>(crc << 1U);
        }
    }
    return crc;
}

inline void push_u16(std::vector<uint8_t>& v, uint16_t x) {
    v.push_back(static_cast<uint8_t>(x & 0xFFU));
    v.push_back(static_cast<uint8_t>((x >> 8U) & 0xFFU));
}

inline void push_u32(std::vector<uint8_t>& v, uint32_t x) {
    v.push_back(static_cast<uint8_t>(x & 0xFFU));
    v.push_back(static_cast<uint8_t>((x >> 8U) & 0xFFU));
    v.push_back(static_cast<uint8_t>((x >> 16U) & 0xFFU));
    v.push_back(static_cast<uint8_t>((x >> 24U) & 0xFFU));
}

inline uint16_t rd_u16(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8U);
}

inline uint32_t rd_u32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8U) |
           (static_cast<uint32_t>(p[2]) << 16U) | (static_cast<uint32_t>(p[3]) << 24U);
}

struct RxPacket {
    uint16_t seq = 0;
    uint8_t  cmd = 0;
    std::vector<uint8_t> payload;
};

class SimHarness {
public:
    Vphase4_full_sim_wrap dut;
    uint64_t cyc = 0;

    // UART TX (from DUT) decoder state
    enum class UState { IDLE, START, DATA, STOP };
    UState   rx_st = UState::IDLE;
    uint32_t rx_tick = 0;
    uint8_t  rx_bit = 0;
    uint8_t  rx_byte = 0;
    std::deque<uint8_t> rx_bytes;

    // Packet parser state
    std::vector<uint8_t> pbuf;
    std::deque<RxPacket> pkts;

    SimHarness() {
        dut.clk     = 0;
        dut.rst_n   = 0;
        dut.uart_rx = 1;
    }

    void poll_dut_uart_tx() {
        uint8_t pin = dut.uart_tx ? 1 : 0;
        switch (rx_st) {
            case UState::IDLE:
                if (pin == 0) {
                    rx_st   = UState::START;
                    rx_tick = kBitTicks / 2U;
                }
                break;
            case UState::START:
                if (rx_tick > 0) {
                    --rx_tick;
                } else {
                    rx_st   = UState::DATA;
                    rx_tick = kBitTicks - 1U;
                    rx_bit  = 0;
                    rx_byte = 0;
                }
                break;
            case UState::DATA:
                if (rx_tick > 0) {
                    --rx_tick;
                } else {
                    rx_byte |= static_cast<uint8_t>(pin << rx_bit);
                    if (rx_bit == 7) {
                        rx_st   = UState::STOP;
                        rx_tick = kBitTicks - 1U;
                    } else {
                        ++rx_bit;
                        rx_tick = kBitTicks - 1U;
                    }
                }
                break;
            case UState::STOP:
                if (rx_tick > 0) {
                    --rx_tick;
                } else {
                    rx_bytes.push_back(rx_byte);
                    parse_rx_stream();
                    rx_st = UState::IDLE;
                }
                break;
        }
    }

    void parse_rx_stream() {
        while (!rx_bytes.empty()) {
            pbuf.push_back(rx_bytes.front());
            rx_bytes.pop_front();
            // Align sync bytes 0xA5, 0x5A
            while (pbuf.size() >= 1 && pbuf[0] != 0xA5U) {
                pbuf.erase(pbuf.begin());
            }
            if (pbuf.size() >= 2 && pbuf[1] != 0x5AU) {
                pbuf.erase(pbuf.begin());
                continue;
            }
            if (pbuf.size() >= 7) {
                uint16_t plen = rd_u16(&pbuf[5]);
                if (plen > 64U) {
                    std::fprintf(stderr, "ERROR: DUT emitted oversized packet len=%u\n", plen);
                    pbuf.erase(pbuf.begin());
                    continue;
                }
                size_t total = 7U + static_cast<size_t>(plen) + 2U;
                if (pbuf.size() >= total) {
                    uint16_t calc = crc16_ccitt(&pbuf[2], 5U + plen);
                    uint16_t got  = rd_u16(&pbuf[7U + plen]);
                    if (calc != got) {
                        std::fprintf(stderr, "CRC16 fail: seq=%u cmd=0x%02X plen=%u calc=0x%04X got=0x%04X cyc=%llu\n",
                                     rd_u16(&pbuf[2]), pbuf[4], plen, calc, got, static_cast<unsigned long long>(cyc));
                        for (size_t k = 0; k < total; ++k) std::fprintf(stderr, "%02X ", pbuf[k]);
                        std::fprintf(stderr, "\n");
                        throw std::runtime_error("DUT -> Host CRC16 mismatch!");
                    }
                    RxPacket p;
                    p.seq = rd_u16(&pbuf[2]);
                    p.cmd = pbuf[4];
                    p.payload.assign(pbuf.begin() + 7, pbuf.begin() + 7 + plen);
                    pkts.push_back(std::move(p));
                    pbuf.erase(pbuf.begin(), pbuf.begin() + static_cast<ptrdiff_t>(total));
                }
            }
        }
    }

    void step_cycles(uint64_t n) {
        for (uint64_t i = 0; i < n; ++i) {
            dut.clk = 1;
            dut.eval();
            poll_dut_uart_tx();
            dut.clk = 0;
            dut.eval();
            ++cyc;
        }
    }

    void uart_send_byte(uint8_t b) {
        dut.uart_rx = 0;
        step_cycles(kBitTicks);
        for (int i = 0; i < 8; ++i) {
            dut.uart_rx = (b >> i) & 1U;
            step_cycles(kBitTicks);
        }
        dut.uart_rx = 1;
        step_cycles(kBitTicks);
    }

    std::vector<uint8_t> build_frame(uint16_t seq, uint8_t cmd, const std::vector<uint8_t>& pay, bool corrupt_crc = false) {
        std::vector<uint8_t> f;
        f.reserve(9 + pay.size());
        f.push_back(0xA5U);
        f.push_back(0x5AU);
        push_u16(f, seq);
        f.push_back(cmd);
        push_u16(f, static_cast<uint16_t>(pay.size()));
        f.insert(f.end(), pay.begin(), pay.end());
        uint16_t crc = crc16_ccitt(&f[2], 5 + pay.size());
        if (corrupt_crc) crc ^= 0x00FFU;
        push_u16(f, crc);
        return f;
    }

    RxPacket send_and_wait(uint16_t seq, uint8_t cmd, const std::vector<uint8_t>& pay, uint64_t timeout_cyc = 300000) {
        auto wire = build_frame(seq, cmd, pay, false);
        for (uint8_t b : wire) uart_send_byte(b);
        uint64_t start = cyc;
        while (pkts.empty()) {
            if (cyc - start > timeout_cyc) {
                throw std::runtime_error("Timeout waiting for response packet cmd=" + std::to_string(cmd));
            }
            step_cycles(1);
        }
        RxPacket r = std::move(pkts.front());
        pkts.pop_front();
        return r;
    }

    std::vector<RxPacket> send_and_wait_many(uint16_t seq, uint8_t cmd, const std::vector<uint8_t>& pay,
                                             size_t expected_total_words_or_items, bool is_events, uint64_t timeout_cyc = 2000000) {
        auto wire = build_frame(seq, cmd, pay, false);
        for (uint8_t b : wire) uart_send_byte(b);
        std::vector<RxPacket> out;
        size_t got_items = 0;
        uint64_t start = cyc;
        while (got_items < expected_total_words_or_items) {
            if (cyc - start > timeout_cyc) {
                throw std::runtime_error("Timeout waiting for multi-packet stream");
            }
            if (pkts.empty()) {
                step_cycles(1);
                continue;
            }
            RxPacket r = std::move(pkts.front());
            pkts.pop_front();
            if (r.cmd == RSP_NACK) throw std::runtime_error("Unexpected NACK during stream");
            if (is_events) {
                uint16_t chunk_n = rd_u16(&r.payload[0]);
                got_items += chunk_n;
            } else {
                got_items += (r.payload.size() - 4U) / 4U;
            }
            out.push_back(std::move(r));
        }
        return out;
    }

    void upload_words(uint16_t& seq, uint32_t base_word_addr, const std::vector<tangdeck::ref::StereoQ15>& words, size_t sector_words = 512) {
        for (size_t off = 0; off < words.size(); off += sector_words) {
            size_t cnt = std::min(sector_words, words.size() - off);
            std::vector<uint8_t> pay;
            pay.reserve(8 + cnt * 4);
            push_u32(pay, base_word_addr + static_cast<uint32_t>(off));
            push_u16(pay, static_cast<uint16_t>(cnt * 4));
            push_u16(pay, 0);
            for (size_t i = 0; i < cnt; ++i) {
                push_u16(pay, static_cast<uint16_t>(words[off + i].l));
                push_u16(pay, static_cast<uint16_t>(words[off + i].r));
            }
            auto r = send_and_wait(seq++, CMD_SDRAM_WRITE_SECTOR, pay);
            if (r.cmd != (CMD_SDRAM_WRITE_SECTOR | 0x80U) || r.payload[0] != 0) {
                throw std::runtime_error("SDRAM write sector failed");
            }
        }
    }

    uint32_t sdram_crc32(uint16_t& seq, uint32_t base_addr, uint32_t count) {
        std::vector<uint8_t> pay;
        push_u32(pay, base_addr);
        push_u32(pay, count);
        auto r = send_and_wait(seq++, CMD_SDRAM_CRC32, pay, 1500000);
        if (r.cmd != (CMD_SDRAM_CRC32 | 0x80U) || r.payload[0] != 0) {
            throw std::runtime_error("SDRAM CRC32 cmd failed");
        }
        return rd_u32(&r.payload[4]);
    }

    std::vector<tangdeck::ref::StereoQ15> download_words(uint16_t& seq, uint32_t base_addr, uint16_t count) {
        std::vector<uint8_t> pay;
        push_u32(pay, base_addr);
        push_u16(pay, count);
        push_u16(pay, 0); // gap_us = 0 in sim
        auto pkts_out = send_and_wait_many(seq++, CMD_SDRAM_READ_WINDOW, pay, count, false);
        std::vector<tangdeck::ref::StereoQ15> res(count);
        for (const auto& p : pkts_out) {
            uint32_t off = rd_u32(&p.payload[0]);
            size_t n_w   = (p.payload.size() - 4U) / 4U;
            for (size_t i = 0; i < n_w; ++i) {
                if (off + i < count) {
                    res[off + i].l = static_cast<int16_t>(rd_u16(&p.payload[4 + i * 4]));
                    res[off + i].r = static_cast<int16_t>(rd_u16(&p.payload[4 + i * 4 + 2]));
                }
            }
        }
        return res;
    }

    std::vector<tangdeck::ref::HwEvent128> download_events(uint16_t& seq, uint16_t count) {
        std::vector<uint8_t> pay;
        push_u16(pay, 0);
        push_u16(pay, count);
        auto pkts_out = send_and_wait_many(seq++, CMD_READ_EVENT_LOG, pay, count, true);
        std::vector<tangdeck::ref::HwEvent128> evs;
        for (const auto& p : pkts_out) {
            uint16_t n = rd_u16(&p.payload[0]);
            for (uint16_t i = 0; i < n; ++i) {
                const uint8_t* ep = &p.payload[4 + i * 16];
                tangdeck::ref::HwEvent128 ev;
                ev.frame_idx = rd_u32(ep + 0);
                ev.ev_type   = ep[4];
                ev.sub_id    = ep[5];
                ev.deck_id   = ep[6];
                ev.arg0      = ep[7];
                ev.word2     = rd_u32(ep + 8);
                ev.word3     = rd_u32(ep + 12);
                evs.push_back(ev);
            }
        }
        return evs;
    }

    void set_ctrl(uint16_t& seq, uint8_t flags, uint16_t ga, uint16_t gb, uint16_t gm, uint16_t xf) {
        std::vector<uint8_t> p;
        p.push_back(flags);
        p.push_back(0);
        push_u16(p, ga);
        push_u16(p, gb);
        push_u16(p, gm);
        push_u16(p, xf);
        auto r = send_and_wait(seq++, CMD_SET_CTRL, p);
        if (r.cmd != (CMD_SET_CTRL | 0x80U)) throw std::runtime_error("SET_CTRL failed");
    }

    void set_deck_dsp(uint16_t& seq, uint8_t flags, uint8_t fpos, uint8_t fres, uint16_t low, uint16_t mid, uint16_t high) {
        std::vector<uint8_t> p;
        p.push_back(flags);
        p.push_back(static_cast<uint8_t>((fres << 6U) | (fpos & 0x3FU)));
        push_u16(p, low);
        push_u16(p, mid);
        push_u16(p, high);
        push_u16(p, 0);
        auto r = send_and_wait(seq++, CMD_SET_DECK_DSP, p);
        if (r.cmd != (CMD_SET_DECK_DSP | 0x80U)) throw std::runtime_error("SET_DECK_DSP failed");
    }

    void deck_cmd(uint16_t& seq, uint8_t deck, uint8_t op, uint8_t arg0, uint32_t w2, uint32_t w3) {
        std::vector<uint8_t> p;
        p.push_back(deck);
        p.push_back(op);
        p.push_back(arg0);
        p.push_back(0);
        push_u32(p, w2);
        push_u32(p, w3);
        auto r = send_and_wait(seq++, CMD_DECK_CMD, p);
        if (r.cmd != (CMD_DECK_CMD | 0x80U)) throw std::runtime_error("DECK_CMD failed");
    }

    void rec_cmd(uint16_t& seq, uint8_t op, uint32_t base = 0, uint32_t max_frames = 0) {
        std::vector<uint8_t> p;
        p.push_back(op);
        p.push_back(0); p.push_back(0); p.push_back(0);
        push_u32(p, base);
        push_u32(p, max_frames);
        auto r = send_and_wait(seq++, CMD_REC_CMD, p);
        if (r.cmd != (CMD_REC_CMD | 0x80U)) throw std::runtime_error("REC_CMD failed");
    }

    struct Status {
        uint8_t  rec_flags, deck_flags;
        uint16_t err_flags, ev_count, ev_ovf, rec_ovf;
        uint32_t rec_frames, rec_crc32, a_pos, b_pos, a_spd, b_spd, clip_cnt, max_cyc;
        uint8_t  und_a, und_b, pq_cnt;
    };

    Status get_status(uint16_t& seq) {
        auto r = send_and_wait(seq++, CMD_STATUS, {});
        if (r.cmd != (CMD_STATUS | 0x80U) || r.payload.size() != 48U) {
            throw std::runtime_error("CMD_STATUS failed");
        }
        Status s{};
        s.rec_flags  = r.payload[0];
        s.deck_flags = r.payload[1];
        s.err_flags  = rd_u16(&r.payload[2]);
        s.rec_frames = rd_u32(&r.payload[4]);
        s.rec_crc32  = rd_u32(&r.payload[8]);
        s.ev_count   = rd_u16(&r.payload[12]);
        s.ev_ovf     = rd_u16(&r.payload[14]);
        s.rec_ovf    = rd_u16(&r.payload[16]);
        s.und_a      = r.payload[18];
        s.und_b      = r.payload[19];
        s.a_pos      = rd_u32(&r.payload[20]);
        s.b_pos      = rd_u32(&r.payload[24]);
        s.a_spd      = rd_u32(&r.payload[28]);
        s.b_spd      = rd_u32(&r.payload[32]);
        s.clip_cnt   = rd_u32(&r.payload[36]);
        s.max_cyc    = rd_u32(&r.payload[40]);
        s.pq_cnt     = r.payload[44];
        return s;
    }
};

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    try {
        SimHarness sim;
        // Release reset and wait for POR + fast SDRAM init
        sim.step_cycles(40);
        sim.dut.rst_n = 1;
        sim.step_cycles(300);

        uint16_t seq = 1;

        // 1. PING check
        auto ping = sim.send_and_wait(seq++, CMD_PING, {});
        if (ping.cmd != (CMD_PING | 0x80U) || ping.payload.size() != 12 ||
            ping.payload[0] != 'T' || ping.payload[1] != 'D' || ping.payload[2] != '4' ||
            ping.payload[4] != 3 || ping.payload[7] != 1) {
            std::fprintf(stderr, "PING check failed!\n");
            return 1;
        }
        std::printf("[SIM] PING PASS: proto=v%u, clk=%u MHz, sdram_ok=%u, max_sector=%u B\n",
                    ping.payload[4], ping.payload[6], ping.payload[7], 1U << ping.payload[8]);

        // 2. CRC fault-injection NACK retry test
        {
            std::vector<uint8_t> pay(12, 0xAB);
            pay[0] = pay[1] = pay[2] = pay[3] = 0; // word_addr=0
            pay[4] = 4; pay[5] = 0;                // byte_len=4
            pay[6] = pay[7] = 0;
            pay[8] = 0x11; pay[9] = 0x22; pay[10] = 0x33; pay[11] = 0x44;
            auto bad_wire = sim.build_frame(seq++, CMD_SDRAM_WRITE_SECTOR, pay, true);
            for (uint8_t b : bad_wire) sim.uart_send_byte(b);
            while (sim.pkts.empty()) sim.step_cycles(1);
            auto nack = std::move(sim.pkts.front());
            sim.pkts.pop_front();
            if (nack.cmd != RSP_NACK || nack.payload[1] != 0x01) {
                std::fprintf(stderr, "Expected RSP_NACK(BAD_CRC), got 0x%02X\n", nack.cmd);
                return 1;
            }
            std::printf("[SIM] CRC fault-injection NACK recovery check PASS\n");
        }

        // 3. Upload rich synthetic Deck A (base=0, 1024 words) & Deck B (base=2048, 1024 words)
        const size_t kTrackLen = 1024;
        std::vector<tangdeck::ref::StereoQ15> deck_a(kTrackLen), deck_b(kTrackLen);
        for (size_t i = 0; i < kTrackLen; ++i) {
            double t = static_cast<double>(i) / 48000.0;
            double a_l = 0.50 * std::sin(2.0 * std::numbers::pi * 110.0 * t) + 0.30 * std::sin(2.0 * std::numbers::pi * 2400.0 * t);
            double a_r = 0.45 * std::sin(2.0 * std::numbers::pi * 220.0 * t + 0.3) + 0.25 * std::cos(2.0 * std::numbers::pi * 4100.0 * t);
            double b_l = 0.50 * std::sin(2.0 * std::numbers::pi * 330.0 * t) + 0.25 * std::sin(2.0 * std::numbers::pi * 5200.0 * t);
            double b_r = 0.45 * std::cos(2.0 * std::numbers::pi * 440.0 * t) + 0.25 * std::sin(2.0 * std::numbers::pi * 1600.0 * t);
            deck_a[i] = {static_cast<int16_t>(std::lrint(a_l * 32000.0)), static_cast<int16_t>(std::lrint(a_r * 32000.0))};
            deck_b[i] = {static_cast<int16_t>(std::lrint(b_l * 32000.0)), static_cast<int16_t>(std::lrint(b_r * 32000.0))};
        }

        sim.upload_words(seq, 0, deck_a, 512);
        sim.upload_words(seq, 2048, deck_b, 256);

        uint32_t crc_a_host = tangdeck::ref::compute_stereo_crc32(deck_a);
        uint32_t crc_b_host = tangdeck::ref::compute_stereo_crc32(deck_b);
        uint32_t crc_a_hw   = sim.sdram_crc32(seq, 0, kTrackLen);
        uint32_t crc_b_hw   = sim.sdram_crc32(seq, 2048, kTrackLen);
        if (crc_a_host != crc_a_hw || crc_b_host != crc_b_hw) {
            std::fprintf(stderr, "Track upload CRC mismatch! A(%08X vs %08X) B(%08X vs %08X)\n",
                         crc_a_host, crc_a_hw, crc_b_host, crc_b_hw);
            return 1;
        }
        auto rb = sim.download_words(seq, 0, 64);
        for (size_t i = 0; i < 64; ++i) {
            if (rb[i].l != deck_a[i].l || rb[i].r != deck_a[i].r) {
                std::fprintf(stderr, "Streaming readback mismatch at %zu!\n", i);
                return 1;
            }
        }
        std::printf("[SIM] Track upload + HW CRC32 (A=0x%08X, B=0x%08X) + streaming readback PASS\n", crc_a_hw, crc_b_hw);

        // 4. Configure dual decks & DSP, arm & start recorder (rec base = 8192, max = 900)
        sim.deck_cmd(seq, 0, tangdeck::ref::kDeckCmdCfgSlot, 0, 0, kTrackLen);
        sim.deck_cmd(seq, 1, tangdeck::ref::kDeckCmdCfgSlot, 0, 2048, kTrackLen);
        sim.deck_cmd(seq, 0, tangdeck::ref::kDeckCmdSetSpeed, 1, 0x01147AE1U, 0); // 1.08x snap
        sim.deck_cmd(seq, 1, tangdeck::ref::kDeckCmdSetSpeed, 1, 0x00EB851FU, 0); // 0.92x snap
        sim.deck_cmd(seq, 1, tangdeck::ref::kDeckCmdSetCue,   0, 250, 0);
        sim.set_ctrl(seq, 0x02, 0x8000, 0x8000, 0x8000, 0x2000); // snap left-leaning equal-power xfade
        sim.set_deck_dsp(seq, 0x08, 32, 0, 0x8000, 0x8000, 0x8000); // snap Deck A
        sim.set_deck_dsp(seq, 0x09, 32, 0, 0x8000, 0x8000, 0x8000); // snap Deck B

        sim.rec_cmd(seq, 0x01, 8192, 900); // ARM
        sim.rec_cmd(seq, 0x02);            // START_REC

        // Start playback & send live commands spaced across ~720 audio frames
        sim.deck_cmd(seq, 0, tangdeck::ref::kDeckCmdPlay, 0, 0, 0);
        sim.deck_cmd(seq, 1, tangdeck::ref::kDeckCmdPlay, 0, 0, 0);

        sim.step_cycles(1500ULL * 80); // ~80 frames
        sim.deck_cmd(seq, 0, tangdeck::ref::kDeckCmdSetSpeed, 0, tangdeck::ref::kSpeedMaxQ24, 0); // smooth ramp to +16%
        sim.deck_cmd(seq, 1, tangdeck::ref::kDeckCmdSetSpeed, 0, tangdeck::ref::kSpeedMinQ24, 0); // smooth ramp to -16%
        sim.set_deck_dsp(seq, 0x02, 46, 2, 0x7000, 0x8000, 0xA000); // Deck A bass kill + resonant filter

        sim.step_cycles(1500ULL * 140); // ~220 frames
        sim.deck_cmd(seq, 0, tangdeck::ref::kDeckCmdSetLoop, 1, 150, 320); // seamless loop on A
        sim.set_ctrl(seq, 0x00, 0x8000, 0x8000, 0x8000, 0xD000);           // smooth xfade to B

        sim.step_cycles(1500ULL * 140); // ~360 frames
        sim.deck_cmd(seq, 1, tangdeck::ref::kDeckCmdJumpCue, 1, 0, 0);     // Cue jump B + keep playing
        sim.set_deck_dsp(seq, 0x00, 32, 1, 0x9000, 0x7000, 0x8000);       // release Bass Kill on A

        sim.step_cycles(1500ULL * 140); // ~500+ frames
        // Stop early to test partial-burst 32-word padding flush!
        sim.rec_cmd(seq, 0x03); // STOP_REC

        SimHarness::Status st{};
        for (int tries = 0; tries < 50; ++tries) {
            sim.step_cycles(2000);
            st = sim.get_status(seq);
            if ((st.rec_flags & 0x08U) && !(st.rec_flags & 0x04U)) break;
        }

        std::printf("[SIM] REC DONE: flags=0x%02X dflags=0x%02X pq=%u frames=%u, ev=%u, hw_crc32=0x%08X, max_cyc=%u/1500, viol=0x%X(%u)\n",
                    st.rec_flags, st.deck_flags, st.pq_cnt, st.rec_frames, st.ev_count, st.rec_crc32,
                    st.max_cyc, sim.dut.viol_mask, sim.dut.violation_cnt);

        if (!(st.rec_flags & 0x08U) || st.rec_frames == 0) {
            std::fprintf(stderr, "Recorder did not finish cleanly!\n");
            return 1;
        }
        if (st.err_flags != 0 || st.rec_ovf != 0 || st.ev_ovf != 0 ||
            st.und_a != 0 || st.und_b != 0 || sim.dut.violation_cnt != 0 ||
            st.max_cyc >= 1500U) {
            std::fprintf(stderr, "Health/timing/JEDEC failure! err=%u rec_ovf=%u ev_ovf=%u und=(%u,%u) viol=%u max_cyc=%u\n",
                         st.err_flags, st.rec_ovf, st.ev_ovf, st.und_a, st.und_b, sim.dut.violation_cnt, st.max_cyc);
            return 1;
        }

        // 5. Verify SDRAM CRC-32 of recorded buffer & download recorded audio + event log
        uint32_t sdram_rec_crc = sim.sdram_crc32(seq, 8192, st.rec_frames);
        auto hw_audio  = sim.download_words(seq, 8192, static_cast<uint16_t>(st.rec_frames));
        auto hw_events = sim.download_events(seq, st.ev_count);
        uint32_t dl_crc = tangdeck::ref::compute_stereo_crc32(hw_audio);

        if (sdram_rec_crc != st.rec_crc32 || dl_crc != st.rec_crc32) {
            std::fprintf(stderr, "CRC mismatch! status=0x%08X sdram=0x%08X dl=0x%08X\n",
                         st.rec_crc32, sdram_rec_crc, dl_crc);
            return 1;
        }

        // 6. Replay in C++20 Phase4Engine and assert 0-LSB error across every single frame!
        tangdeck::ref::Phase4Engine ref;
        auto rep = ref.replay(deck_a, deck_b, hw_events, st.rec_frames);

        int max_err = 0;
        size_t mismatches = 0;
        for (size_t i = 0; i < st.rec_frames; ++i) {
            int el = std::abs(static_cast<int>(hw_audio[i].l) - static_cast<int>(rep.mix_out[i].l));
            int er = std::abs(static_cast<int>(hw_audio[i].r) - static_cast<int>(rep.mix_out[i].r));
            int e  = std::max(el, er);
            if (e > max_err) max_err = e;
            if (e != 0) {
                if (mismatches < 10) {
                    std::fprintf(stderr, "  MISMATCH frame %zu: HW=(%d,%d) REF=(%d,%d)\n",
                                 i, hw_audio[i].l, hw_audio[i].r, rep.mix_out[i].l, rep.mix_out[i].r);
                }
                ++mismatches;
            }
        }

        std::printf("[SIM] 0-LSB CHECK: frames=%u, max_abs_err=%d LSB, mismatches=%zu, ref_crc=0x%08X, hw_crc=0x%08X\n",
                    st.rec_frames, max_err, mismatches, rep.crc32, st.rec_crc32);

        if (max_err != 0 || rep.crc32 != st.rec_crc32) {
            std::fprintf(stderr, "FAILED 0-LSB bit-exactness check!\n");
            return 1;
        }

        std::printf("=== VERILATOR PHASE 4 FULL CO-SIM PASS (0-LSB, 0 JEDEC VIOL, 0 FIFO ERR) ===\n");
        return 0;
    } catch (const std::exception& ex) {
        std::fprintf(stderr, "EXCEPTION: %s\n", ex.what());
        return 1;
    }
}
