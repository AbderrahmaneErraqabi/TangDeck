#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <numbers>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vphase5_6_sim_wrap.h"
#include "tangdeck_ref/deck_engine.hpp"
#include "tangdeck_ref/soft_limiter.hpp"
#include "verilated.h"

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint32_t kBitTicks       = 24;    // 3,000,000 baud @ 72 MHz
constexpr uint64_t kSysHalfPs      = 6944;  // 72.0046 MHz half-period
constexpr uint64_t kI2sHalfPs      = 40668; // 12.29468 MHz half-period (async to clk_sys!)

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
constexpr uint8_t CMD_SET_AUDIO_CFG      = 0x16;
constexpr uint8_t CMD_GET_METERS         = 0x17;
constexpr uint8_t CMD_GET_SPECTRUM       = 0x18;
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

struct I2sFrame24 {
    int32_t l_q23 = 0;
    int32_t r_q23 = 0;
};

/// Strict Philips 24-bit Stereo I2S Protocol Checker (64-BCK frame, 1-BCK delay, 8-bit zero pad).
class I2sRxChecker {
public:
    bool                     enabled     = false;
    uint8_t                  prev_bck    = 0;
    uint8_t                  prev_lrck   = 1;
    bool                     synced      = false;
    bool                     in_right    = false;
    uint32_t                 bck_in_ch   = 0;
    uint32_t                 shift_reg   = 0;
    int32_t                  cur_left    = 0;
    int32_t                  cur_right   = 0;
    bool                     got_left    = false;
    bool                     got_right   = false;
    uint64_t                 proto_errs  = 0;
    uint64_t                 bck_edges   = 0;
    std::vector<I2sFrame24>  frames;

    void reset_capture() {
        synced    = false;
        in_right  = false;
        bck_in_ch = 0;
        shift_reg = 0;
        cur_left  = 0;
        cur_right = 0;
        got_left  = false;
        got_right = false;
        proto_errs = 0;
        bck_edges = 0;
        frames.clear();
    }

    void sample(uint8_t bck, uint8_t lrck, uint8_t data) {
        if (!enabled) {
            prev_bck  = bck;
            prev_lrck = lrck;
            return;
        }
        if (prev_bck == 0U && bck == 1U) {
            ++bck_edges;
            if (lrck != prev_lrck) {
                if (synced && bck_in_ch != 32U) {
                    ++proto_errs;
                }
                if (data != 0U) {
                    // 1-BCK Philips delay / 8th zero-pad bit must be 0
                    ++proto_errs;
                }
                if (synced && lrck == 0U && got_left && got_right) {
                    frames.push_back(I2sFrame24{cur_left, cur_right});
                }
                synced    = true;
                in_right  = (lrck == 1U);
                bck_in_ch = 1U;
                shift_reg = 0U;
                if (lrck == 0U) {
                    got_left  = false;
                    got_right = false;
                }
            } else if (synced) {
                ++bck_in_ch;
                if (bck_in_ch >= 2U && bck_in_ch <= 25U) {
                    shift_reg = (shift_reg << 1U) | static_cast<uint32_t>(data & 1U);
                    if (bck_in_ch == 25U) {
                        const int32_t s24 = static_cast<int32_t>(shift_reg << 8U) >> 8;
                        if (!in_right) {
                            cur_left = s24;
                            got_left = true;
                        } else {
                            cur_right = s24;
                            got_right = true;
                        }
                    }
                } else if (bck_in_ch >= 26U && bck_in_ch <= 32U) {
                    if (data != 0U) {
                        ++proto_errs;
                    }
                } else {
                    ++proto_errs;
                }
            }
            prev_lrck = lrck;
        }
        prev_bck = bck;
    }
};

struct RxPacket {
    uint16_t seq = 0;
    uint8_t  cmd = 0;
    std::vector<uint8_t> payload;
};

struct AudioMeters {
    uint16_t peak_a, peak_b, peak_ml, peak_mr;
    uint16_t rms_a, rms_b, rms_ml, rms_mr;
    uint16_t gr_cur, gr_min;
    uint8_t  clip_flags, audio_cfg;
    uint16_t i2s_underrun, i2s_overflow, fft_frame_cnt;
    uint32_t rec_frames, a_pos, b_pos;
};

struct SpectrumFrame {
    uint16_t frame_cnt;
    uint8_t  flags;
    uint8_t  clips;
    uint16_t gr_cur;
    std::array<uint8_t, 32> bands{};
};

class SimHarness {
public:
    Vphase5_6_sim_wrap dut;
    I2sRxChecker       i2s_chk;
    uint64_t           cyc = 0;
    uint64_t           t_now_ps = 0;
    uint64_t           t_i2s_next_ps = kI2sHalfPs;

    enum class UState { IDLE, START, DATA, STOP };
    UState   rx_st   = UState::IDLE;
    uint32_t rx_tick = 0;
    uint8_t  rx_bit  = 0;
    uint8_t  rx_byte = 0;
    std::deque<uint8_t>  rx_bytes;
    std::vector<uint8_t> pbuf;
    std::deque<RxPacket> pkts;

    SimHarness() {
        dut.clk     = 0;
        dut.clk_i2s = 0;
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
                    pbuf.erase(pbuf.begin());
                    continue;
                }
                size_t total = 7U + static_cast<size_t>(plen) + 2U;
                if (pbuf.size() >= total) {
                    uint16_t calc = crc16_ccitt(&pbuf[2], 5U + plen);
                    uint16_t got  = rd_u16(&pbuf[7U + plen]);
                    if (calc != got) {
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

    void advance_i2s_to(uint64_t target_ps) {
        while (t_i2s_next_ps <= target_ps) {
            dut.clk_i2s = dut.clk_i2s ? 0 : 1;
            dut.eval();
            i2s_chk.sample(dut.i2s_bck, dut.i2s_lrck, dut.i2s_data);
            t_i2s_next_ps += kI2sHalfPs;
        }
    }

    void step_cycles(uint64_t n) {
        for (uint64_t i = 0; i < n; ++i) {
            t_now_ps += kSysHalfPs;
            advance_i2s_to(t_now_ps);
            dut.clk = 1;
            dut.eval();
            poll_dut_uart_tx();

            t_now_ps += kSysHalfPs;
            advance_i2s_to(t_now_ps);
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

    RxPacket send_and_wait(uint16_t seq, uint8_t cmd, const std::vector<uint8_t>& pay, uint64_t timeout_cyc = 400000) {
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
                                             size_t expected_items, bool is_events, uint64_t timeout_cyc = 3000000) {
        auto wire = build_frame(seq, cmd, pay, false);
        for (uint8_t b : wire) uart_send_byte(b);
        std::vector<RxPacket> out;
        size_t got_items = 0;
        uint64_t start = cyc;
        while (got_items < expected_items) {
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
                got_items += rd_u16(&r.payload[0]);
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

    std::vector<tangdeck::ref::StereoQ15> download_words(uint16_t& seq, uint32_t base_addr, uint16_t count) {
        std::vector<uint8_t> pay;
        push_u32(pay, base_addr);
        push_u16(pay, count);
        push_u16(pay, 0);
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
        std::vector<uint8_t> p{flags, 0};
        push_u16(p, ga); push_u16(p, gb); push_u16(p, gm); push_u16(p, xf);
        auto r = send_and_wait(seq++, CMD_SET_CTRL, p);
        if (r.cmd != (CMD_SET_CTRL | 0x80U)) throw std::runtime_error("SET_CTRL failed");
    }

    void set_deck_dsp(uint16_t& seq, uint8_t flags, uint8_t fpos, uint8_t fres, uint16_t low, uint16_t mid, uint16_t high) {
        std::vector<uint8_t> p{flags, static_cast<uint8_t>((fres << 6U) | (fpos & 0x3FU))};
        push_u16(p, low); push_u16(p, mid); push_u16(p, high); push_u16(p, 0);
        auto r = send_and_wait(seq++, CMD_SET_DECK_DSP, p);
        if (r.cmd != (CMD_SET_DECK_DSP | 0x80U)) throw std::runtime_error("SET_DECK_DSP failed");
    }

    void deck_cmd(uint16_t& seq, uint8_t deck, uint8_t op, uint8_t arg0, uint32_t w2, uint32_t w3) {
        std::vector<uint8_t> p{deck, op, arg0, 0};
        push_u32(p, w2); push_u32(p, w3);
        auto r = send_and_wait(seq++, CMD_DECK_CMD, p);
        if (r.cmd != (CMD_DECK_CMD | 0x80U)) throw std::runtime_error("DECK_CMD failed");
    }

    void rec_cmd(uint16_t& seq, uint8_t op, uint32_t base = 0, uint32_t max_frames = 0) {
        std::vector<uint8_t> p{op, 0, 0, 0};
        push_u32(p, base); push_u32(p, max_frames);
        auto r = send_and_wait(seq++, CMD_REC_CMD, p);
        if (r.cmd != (CMD_REC_CMD | 0x80U)) throw std::runtime_error("REC_CMD failed");
    }

    void set_audio_cfg(uint16_t& seq, uint8_t flags, uint8_t mask) {
        std::vector<uint8_t> p{flags, mask, 0, 0};
        auto r = send_and_wait(seq++, CMD_SET_AUDIO_CFG, p);
        if (r.cmd != (CMD_SET_AUDIO_CFG | 0x80U) || r.payload[0] != 0) {
            throw std::runtime_error("CMD_SET_AUDIO_CFG failed");
        }
    }

    AudioMeters get_meters(uint16_t& seq, bool no_clear = false) {
        std::vector<uint8_t> p{static_cast<uint8_t>(no_clear ? 1 : 0)};
        auto r = send_and_wait(seq++, CMD_GET_METERS, p);
        if (r.cmd != (CMD_GET_METERS | 0x80U) || r.payload.size() != 40U) {
            throw std::runtime_error("CMD_GET_METERS failed");
        }
        AudioMeters m{};
        m.peak_a        = rd_u16(&r.payload[0]);
        m.peak_b        = rd_u16(&r.payload[2]);
        m.peak_ml       = rd_u16(&r.payload[4]);
        m.peak_mr       = rd_u16(&r.payload[6]);
        m.rms_a         = rd_u16(&r.payload[8]);
        m.rms_b         = rd_u16(&r.payload[10]);
        m.rms_ml        = rd_u16(&r.payload[12]);
        m.rms_mr        = rd_u16(&r.payload[14]);
        m.gr_cur        = rd_u16(&r.payload[16]);
        m.gr_min        = rd_u16(&r.payload[18]);
        m.clip_flags    = r.payload[20];
        m.audio_cfg     = r.payload[21];
        m.i2s_underrun  = rd_u16(&r.payload[22]);
        m.i2s_overflow  = rd_u16(&r.payload[24]);
        m.fft_frame_cnt = rd_u16(&r.payload[26]);
        m.rec_frames    = rd_u32(&r.payload[28]);
        m.a_pos         = rd_u32(&r.payload[32]);
        m.b_pos         = rd_u32(&r.payload[36]);
        return m;
    }

    SpectrumFrame get_spectrum(uint16_t& seq) {
        auto r = send_and_wait(seq++, CMD_GET_SPECTRUM, {});
        if (r.cmd != (CMD_GET_SPECTRUM | 0x80U) || r.payload.size() != 38U) {
            throw std::runtime_error("CMD_GET_SPECTRUM failed");
        }
        SpectrumFrame s{};
        s.frame_cnt = rd_u16(&r.payload[0]);
        s.flags     = r.payload[2];
        s.clips     = r.payload[3];
        s.gr_cur    = rd_u16(&r.payload[4]);
        std::memcpy(s.bands.data(), &r.payload[6], 32);
        return s;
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

// Reference 256-pt Hann FFT -> 32 log-spaced bands (matches fft256_spectrum.sv)
std::array<uint8_t, 32> compute_ref_fft256_bands(const std::vector<int16_t>& mono_256) {
    constexpr int N = 256;
    struct Edge { int lo, hi; };
    static const std::array<Edge, 32> kEdges = {{
        {1,1},{2,2},{3,3},{4,4},{5,5},{6,6},{7,7},{8,8},{9,9},{10,10},{11,11},{12,12},{13,13},{14,14},
        {15,16},{17,18},{19,20},{21,22},{23,24},{25,26},
        {27,30},{31,34},{35,38},{39,42},
        {43,50},{51,58},{59,66},{67,74},
        {75,87},{88,100},{101,113},{114,127}
    }};
    std::array<double, 128> mag_db{};
    for (int k = 1; k < 128; ++k) {
        double re = 0.0, im = 0.0;
        for (int n = 0; n < N; ++n) {
            const double w = 0.5 * (1.0 - std::cos(2.0 * std::numbers::pi * n / N));
            const double x = (static_cast<double>(mono_256[n]) / 32768.0) * w;
            const double ang = 2.0 * std::numbers::pi * k * n / N;
            re += x * std::cos(ang);
            im -= x * std::sin(ang);
        }
        const double amp = std::sqrt(re * re + im * im) / (N / 4.0);
        mag_db[k] = 20.0 * std::log10(std::max(amp, 1e-12));
    }
    std::array<uint8_t, 32> out{};
    for (size_t b = 0; b < 32; ++b) {
        double pk = -120.0;
        for (int k = kEdges[b].lo; k <= kEdges[b].hi; ++k) {
            pk = std::max(pk, mag_db[k]);
        }
        const long v = std::lround((pk + 72.0) / 72.0 * 255.0);
        out[b] = static_cast<uint8_t>(std::clamp(v, 0L, 255L));
    }
    return out;
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    try {
        SimHarness sim;
        sim.step_cycles(40);
        sim.dut.rst_n = 1;
        sim.step_cycles(300);

        uint16_t seq = 1;

        // -----------------------------------------------------------------
        // 0. PING & Capability Verification
        // -----------------------------------------------------------------
        auto ping = sim.send_and_wait(seq++, CMD_PING, {});
        if (ping.cmd != (CMD_PING | 0x80U) || ping.payload.size() != 12 ||
            ping.payload[0] != 'T' || ping.payload[1] != 'D' || ping.payload[2] != '4' ||
            ping.payload[4] != 3 || ping.payload[5] != 0x56 || ping.payload[7] != 1 ||
            ping.payload[10] != 0x0F) {
            std::fprintf(stderr, "PING check failed! phase=0x%02X cap=0x%02X\n",
                         ping.payload[5], ping.payload[10]);
            return 1;
        }
        std::printf("[SIM] PING PASS: proto=v%u phase=0x%02X clk=%u MHz sdram_ok=%u cap=0x%02X\n",
                    ping.payload[4], ping.payload[5], ping.payload[6], ping.payload[7], ping.payload[10]);

        // -----------------------------------------------------------------
        // TEST 1: Phase 5A I2S Protocol, Pin Swap, Test Tone (1k/500Hz), & Pace Mode 1
        // -----------------------------------------------------------------
        // 1a. Test Tone (Left ~1000.5 Hz, Right ~500.3 Hz)
        sim.i2s_chk.reset_capture();
        sim.i2s_chk.enabled = true;
        sim.set_audio_cfg(seq, 0x09, 0x0F); // enable=1, mute=0, swap=0, test_tone=1
        sim.step_cycles(120U * 1500U);      // ~120 frames
        sim.i2s_chk.enabled = false;
        if (sim.i2s_chk.proto_errs != 0 || sim.i2s_chk.frames.size() < 96) {
            std::fprintf(stderr, "I2S test tone failed: errs=%llu frames=%zu\n",
                         static_cast<unsigned long long>(sim.i2s_chk.proto_errs),
                         sim.i2s_chk.frames.size());
            return 1;
        }
        // Check Left (~48-sample period) vs Right (~96-sample period) zero-crossings & amplitude
        int32_t max_l = 0, max_r = 0;
        int zc_l = 0, zc_r = 0;
        const size_t n_chk = 96;
        const size_t base_i = sim.i2s_chk.frames.size() - n_chk;
        for (size_t i = 0; i < n_chk; ++i) {
            const auto& f = sim.i2s_chk.frames[base_i + i];
            max_l = std::max(max_l, std::abs(f.l_q23));
            max_r = std::max(max_r, std::abs(f.r_q23));
            if (i > 0) {
                const auto& fp = sim.i2s_chk.frames[base_i + i - 1];
                if (fp.l_q23 <= 0 && f.l_q23 > 0) ++zc_l;
                if (fp.r_q23 <= 0 && f.r_q23 > 0) ++zc_r;
            }
        }
        if (std::abs(max_l - 4193575) > 20000 || std::abs(max_r - 4193575) > 20000 ||
            zc_l != 2 || zc_r != 1) {
            std::fprintf(stderr, "Test tone freq/amp mismatch: max_l=%d max_r=%d zc_l=%d zc_r=%d\n",
                         max_l, max_r, zc_l, zc_r);
            return 1;
        }
        std::printf("[SIM] TEST 1a I2S Test Tone PASS: %zu frames, 0 proto errs, L_zc=%d (~1kHz) R_zc=%d (~500Hz), amp=%d Q1.23\n",
                    sim.i2s_chk.frames.size(), zc_l, zc_r, max_l);

        // 1b. BCK/DATA Pin Swap Check
        sim.set_audio_cfg(seq, 0x0D, 0x0F); // enable=1, test_tone=1, swap=1
        sim.step_cycles(4000);
        uint32_t swapped_data_edges = 0, swapped_bck_edges = 0;
        uint8_t prev_d = sim.dut.i2s_data, prev_b = sim.dut.i2s_bck;
        for (int i = 0; i < 6000; ++i) {
            sim.step_cycles(1);
            if (sim.dut.i2s_data != prev_d) ++swapped_data_edges;
            if (sim.dut.i2s_bck != prev_b) ++swapped_bck_edges;
            prev_d = sim.dut.i2s_data;
            prev_b = sim.dut.i2s_bck;
        }
        // In swap mode, i2s_data carries the 3.07 MHz BCK square wave -> many more edges than i2s_bck (DATA)
        if (swapped_data_edges < 300 || swapped_data_edges <= swapped_bck_edges) {
            std::fprintf(stderr, "Pin swap check failed: data_edges=%u bck_edges=%u\n",
                         swapped_data_edges, swapped_bck_edges);
            return 1;
        }
        std::printf("[SIM] TEST 1b I2S BCK/DATA Swap PASS: data_pin_edges=%u > bck_pin_edges=%u\n",
                    swapped_data_edges, swapped_bck_edges);

        // Restore normal I2S (enable=1, mute=0, swap=0, test_tone=0, pace_mode=1, limiter=0, clear_err=1)
        sim.set_audio_cfg(seq, 0x51, 0x7F);
        sim.step_cycles(3000);

        // -----------------------------------------------------------------
        // TEST 2: Soft-Limiter 0-LSB & VU Meter Bank (Overdrive + Normal)
        // -----------------------------------------------------------------
        const uint32_t kSlotA = 0x00000;
        const uint32_t kSlotB = 0x10000;
        const uint32_t kRecBase = 0x40000;
        const size_t kLimLen = 600;
        std::vector<tangdeck::ref::StereoQ15> lim_a(kLimLen), lim_b(kLimLen);
        for (size_t i = 0; i < kLimLen; ++i) {
            // First 250 frames: quiet -9 dBFS; next 250 frames: 0 dBFS overdrive sum; last 100: quiet release
            const double amp = (i >= 250 && i < 500) ? 23170.0 : 10000.0;
            const double s = amp * std::sin(2.0 * std::numbers::pi * 1000.0 * i / 48000.0);
            const int16_t v = static_cast<int16_t>(std::llround(s));
            lim_a[i] = tangdeck::ref::StereoQ15{v, static_cast<int16_t>(v / 2)};
            lim_b[i] = tangdeck::ref::StereoQ15{v, static_cast<int16_t>(v / 2)};
        }
        sim.upload_words(seq, kSlotA, lim_a);
        sim.upload_words(seq, kSlotB, lim_b);

        // Enable limiter=1, pace_mode=1, clear_err=1; reset decks/DSP and record
        sim.set_audio_cfg(seq, 0x71, 0x7F); // enable=1, pace=1, limiter=1, clear_err=1
        sim.set_ctrl(seq, 0x02, 0x8000, 0x8000, 0x8000, 0x8000);
        sim.set_deck_dsp(seq, 0x18, 32, 0, 0x8000, 0x8000, 0x8000);
        sim.set_deck_dsp(seq, 0x19, 32, 0, 0x8000, 0x8000, 0x8000);
        sim.deck_cmd(seq, 0, 0x08, 0, kSlotA, kLimLen);
        sim.deck_cmd(seq, 1, 0x08, 0, kSlotB, kLimLen);
        sim.deck_cmd(seq, 0, 0x03, 0, 0, 0);
        sim.deck_cmd(seq, 1, 0x03, 0, 0, 0);
        sim.deck_cmd(seq, 0, 0x07, 1, tangdeck::ref::kSpeedUnityQ24, 0);
        sim.deck_cmd(seq, 1, 0x07, 1, tangdeck::ref::kSpeedUnityQ24, 0);
        sim.deck_cmd(seq, 0, 0x01, 0, 0, 0);
        sim.deck_cmd(seq, 1, 0x01, 0, 0, 0);
        sim.rec_cmd(seq, 0x01, kRecBase, 4096);
        // Sync I2S capture right before starting recording
        sim.step_cycles(4000);
        sim.i2s_chk.reset_capture();
        sim.i2s_chk.enabled = true;
        sim.rec_cmd(seq, 0x02);

        // Run ~550 frames and check VU meters during overdrive
        sim.step_cycles(350U * 1500U);
        auto m_mid = sim.get_meters(seq, false); // read-and-clear
        sim.step_cycles(200U * 1500U);
        auto m_end = sim.get_meters(seq, false);

        sim.rec_cmd(seq, 0x03); // STOP
        sim.deck_cmd(seq, 0, 0x02, 0, 0, 0);
        sim.deck_cmd(seq, 1, 0x02, 0, 0, 0);
        sim.i2s_chk.enabled = false;
        sim.step_cycles(5000);

        auto st_lim = sim.get_status(seq);
        while ((st_lim.rec_flags & 0x08U) == 0U) {
            sim.step_cycles(2000);
            st_lim = sim.get_status(seq);
        }
        auto hw_lim_rec = sim.download_words(seq, kRecBase, static_cast<uint16_t>(st_lim.rec_frames));
        auto ev_lim     = sim.download_events(seq, st_lim.ev_count);

        tangdeck::ref::Phase4Engine ref_eng;
        auto ref_lim = ref_eng.replay(lim_a, lim_b, ev_lim, st_lim.rec_frames);
        int32_t lim_max_err = 0;
        size_t lim_mismatches = 0;
        for (size_t i = 0; i < st_lim.rec_frames; ++i) {
            int32_t dl = std::abs(static_cast<int32_t>(hw_lim_rec[i].l) - static_cast<int32_t>(ref_lim.mix_out[i].l));
            int32_t dr = std::abs(static_cast<int32_t>(hw_lim_rec[i].r) - static_cast<int32_t>(ref_lim.mix_out[i].r));
            lim_max_err = std::max({lim_max_err, dl, dr});
            if (dl != 0 || dr != 0) ++lim_mismatches;
        }
        if (lim_max_err != 0 || st_lim.rec_crc32 != ref_lim.crc32 ||
            m_end.i2s_underrun != 0 || m_end.i2s_overflow != 0 || sim.i2s_chk.proto_errs != 0) {
            std::fprintf(stderr, "TEST 2 Limiter failed: err=%d mismatches=%zu hw_crc=0x%08X ref_crc=0x%08X und=%u ovf=%u i2s_err=%llu\n",
                         lim_max_err, lim_mismatches, st_lim.rec_crc32, ref_lim.crc32,
                         m_end.i2s_underrun, m_end.i2s_overflow,
                         static_cast<unsigned long long>(sim.i2s_chk.proto_errs));
            return 1;
        }
        // Check 24-bit Q1.23 I2S stream contains exact sequence of post-limiter Q1.23 frames!
        size_t i2s_q23_match_start = SIZE_MAX;
        for (size_t off = 0; off + 50 < sim.i2s_chk.frames.size(); ++off) {
            if (sim.i2s_chk.frames[off].l_q23 == ref_lim.mix_l_q23[0] &&
                sim.i2s_chk.frames[off].r_q23 == ref_lim.mix_r_q23[0] &&
                sim.i2s_chk.frames[off + 1].l_q23 == ref_lim.mix_l_q23[1] &&
                sim.i2s_chk.frames[off + 10].l_q23 == ref_lim.mix_l_q23[10]) {
                i2s_q23_match_start = off;
                break;
            }
        }
        if (i2s_q23_match_start == SIZE_MAX) {
            std::fprintf(stderr, "Failed to find 0-LSB 24-bit Q1.23 I2S alignment in %zu captured frames!\n",
                         sim.i2s_chk.frames.size());
            return 1;
        }
        size_t q23_checked = std::min(sim.i2s_chk.frames.size() - i2s_q23_match_start, ref_lim.mix_l_q23.size());
        int32_t q23_max_err = 0;
        for (size_t i = 0; i < q23_checked; ++i) {
            const auto& cf = sim.i2s_chk.frames[i2s_q23_match_start + i];
            q23_max_err = std::max({q23_max_err,
                                    std::abs(cf.l_q23 - ref_lim.mix_l_q23[i]),
                                    std::abs(cf.r_q23 - ref_lim.mix_r_q23[i])});
        }
        if (q23_max_err != 0 || m_mid.gr_min >= 0x8000U || m_mid.peak_ml < 25000) {
            std::fprintf(stderr, "24-bit I2S Q1.23 or VU check failed: q23_err=%d gr_min=0x%04X pk_ml=%u\n",
                         q23_max_err, m_mid.gr_min, m_mid.peak_ml);
            return 1;
        }
        std::printf("[SIM] TEST 2 Soft-Limiter + 24-bit I2S + VU PASS: frames=%u, Q1.15 err=%d LSB, Q1.23 I2S (%zu frames) err=%d LSB, gr_min=0x%04X, pk_ml=%u, rms_ml=%u, und=%u, ovf=%u\n",
                    st_lim.rec_frames, lim_max_err, q23_checked, q23_max_err,
                    m_mid.gr_min, m_mid.peak_ml, m_mid.rms_ml, m_end.i2s_underrun, m_end.i2s_overflow);

        // -----------------------------------------------------------------
        // TEST 3: Hardware 256-Point Streaming FFT Spectrum Analyzer Gate
        // -----------------------------------------------------------------
        auto run_fft_case = [&](const char* label, const std::vector<tangdeck::ref::StereoQ15>& sig,
                                bool bass_kill, std::array<uint8_t, 32>& hw_bands_out,
                                std::array<uint8_t, 32>& ref_bands_out) {
            sim.set_audio_cfg(seq, 0x11, 0x7F); // limiter=0, pace_mode=1
            sim.set_ctrl(seq, 0x02, 0x8000, 0x0000, 0x8000, 0x0000); // full Deck A
            sim.set_deck_dsp(seq, static_cast<uint8_t>(0x18 | (bass_kill ? 0x02 : 0x00)),
                             32, 0, 0x8000, 0x8000, 0x8000);
            sim.upload_words(seq, kSlotA, sig);
            sim.deck_cmd(seq, 0, 0x08, 0, kSlotA, static_cast<uint32_t>(sig.size()));
            sim.deck_cmd(seq, 0, 0x06, 1, 0, static_cast<uint32_t>(sig.size())); // loop
            sim.deck_cmd(seq, 0, 0x03, 0, 0, 0);
            sim.deck_cmd(seq, 0, 0x07, 1, tangdeck::ref::kSpeedUnityQ24, 0);
            sim.deck_cmd(seq, 0, 0x01, 0, 0, 0);

            // Wait for 2 FFT blocks (512+ frames) so filter settles & ping-pong captures steady tone
            uint16_t start_cnt = sim.get_spectrum(seq).frame_cnt;
            uint16_t target_cnt = static_cast<uint16_t>(start_cnt + 3U);
            SpectrumFrame sp{};
            for (int w = 0; w < 20; ++w) {
                sim.step_cycles(150U * 1500U);
                sp = sim.get_spectrum(seq);
                if (static_cast<uint16_t>(sp.frame_cnt - start_cnt) >= 3U) break;
            }
            if (static_cast<uint16_t>(sp.frame_cnt - start_cnt) < 3U) {
                throw std::runtime_error(std::string("FFT frame_cnt did not advance for ") + label);
            }
            hw_bands_out = sp.bands;
            sim.deck_cmd(seq, 0, 0x02, 0, 0, 0);

            // Generate steady-state mono 256-sample reference after EQ/Bass-Kill
            tangdeck::ref::Phase3bPipeline ref_pipe(6);
            tangdeck::ref::DeckDspControls da_c{};
            da_c.bass_kill = bass_kill;
            tangdeck::ref::MixerControls mc{0x8000, 0x0000, 0x8000, 0x0000, false};
            ref_pipe.reset(da_c, tangdeck::ref::DeckDspControls{}, mc);
            std::vector<int16_t> mono_ref(256);
            for (int n = 0; n < 1024; ++n) {
                auto s = sig[static_cast<size_t>(n) % sig.size()];
                auto y = ref_pipe.process_sample(s, tangdeck::ref::StereoQ15{0, 0}, false);
                if (n >= 768) {
                    mono_ref[static_cast<size_t>(n - 768)] = static_cast<int16_t>((y.master_q15.l + y.master_q15.r) >> 1);
                }
            }
            ref_bands_out = compute_ref_fft256_bands(mono_ref);
            int max_b_err = 0;
            for (size_t b = 0; b < 32; ++b) {
                max_b_err = std::max(max_b_err, std::abs(static_cast<int>(hw_bands_out[b]) - static_cast<int>(ref_bands_out[b])));
            }
            size_t pk_hw = static_cast<size_t>(std::max_element(hw_bands_out.begin(), hw_bands_out.end()) - hw_bands_out.begin());
            size_t pk_rf = static_cast<size_t>(std::max_element(ref_bands_out.begin(), ref_bands_out.end()) - ref_bands_out.begin());
            std::printf("[SIM] FFT %-16s: pk_band hw=%zu(%u) ref=%zu(%u), max_err=%d LSB\n",
                        label, pk_hw, hw_bands_out[pk_hw], pk_rf, ref_bands_out[pk_rf], max_b_err);
            if (pk_hw != pk_rf || max_b_err > 2) {
                throw std::runtime_error(std::string("FFT tolerance failed for ") + label);
            }
            (void)target_cnt;
        };

        // 256-sample coherent periods at 48 kHz: bin 5 = 937.5 Hz (~1 kHz), bin 32 = 6000 Hz, bin 1 = 187.5 Hz, bin 43 = 8062.5 Hz
        std::vector<tangdeck::ref::StereoQ15> tone_1k(256), tone_6k(256), tone_dual(256);
        for (int n = 0; n < 256; ++n) {
            int16_t v1 = static_cast<int16_t>(std::llround(24000.0 * std::sin(2.0 * std::numbers::pi * 5.0 * n / 256.0)));
            int16_t v6 = static_cast<int16_t>(std::llround(16000.0 * std::sin(2.0 * std::numbers::pi * 32.0 * n / 256.0)));
            int16_t vd = static_cast<int16_t>(std::llround(
                16000.0 * std::sin(2.0 * std::numbers::pi * 1.0 * n / 256.0) +
                12000.0 * std::sin(2.0 * std::numbers::pi * 43.0 * n / 256.0)));
            tone_1k[n]   = tangdeck::ref::StereoQ15{v1, v1};
            tone_6k[n]   = tangdeck::ref::StereoQ15{v6, v6};
            tone_dual[n] = tangdeck::ref::StereoQ15{vd, vd};
        }
        std::array<uint8_t, 32> b1k_hw, b1k_rf, b6k_hw, b6k_rf, bdu_off_hw, bdu_off_rf, bdu_on_hw, bdu_on_rf;
        run_fft_case("1kHz (bin 5)",  tone_1k,   false, b1k_hw, b1k_rf);
        run_fft_case("6kHz (bin 32)", tone_6k,   false, b6k_hw, b6k_rf);
        run_fft_case("Dual BassKill=0", tone_dual, false, bdu_off_hw, bdu_off_rf);
        run_fft_case("Dual BassKill=1", tone_dual, true,  bdu_on_hw,  bdu_on_rf);
        if (static_cast<int>(bdu_off_hw[0]) - static_cast<int>(bdu_on_hw[0]) < 28 ||
            std::abs(static_cast<int>(bdu_off_hw[24]) - static_cast<int>(bdu_on_hw[24])) > 2) {
            std::fprintf(stderr, "Bass Kill FFT delta failed: band0 %u->%u, band24 %u->%u\n",
                         bdu_off_hw[0], bdu_on_hw[0], bdu_off_hw[24], bdu_on_hw[24]);
            return 1;
        }
        std::printf("[SIM] TEST 3 FFT Bass-Kill Gate PASS: band0 %u -> %u (-%.1f dB @ 187.5Hz), band24 %u -> %u\n",
                    bdu_off_hw[0], bdu_on_hw[0],
                    (static_cast<int>(bdu_off_hw[0]) - static_cast<int>(bdu_on_hw[0])) * (72.0 / 255.0),
                    bdu_off_hw[24], bdu_on_hw[24]);

        // Also verify 80 Hz + 8 kHz Bass Kill (> 18 dB attenuation on 80 Hz while 8 kHz stays intact)
        std::vector<tangdeck::ref::StereoQ15> tone_80_8k(600);
        for (int n = 0; n < 600; ++n) {
            int16_t v = static_cast<int16_t>(std::llround(
                16000.0 * std::sin(2.0 * std::numbers::pi * 80.0 * n / 48000.0) +
                12000.0 * std::sin(2.0 * std::numbers::pi * 8000.0 * n / 48000.0)));
            tone_80_8k[n] = tangdeck::ref::StereoQ15{v, v};
        }
        auto poll_steady_spectrum = [&](bool bk) {
            sim.set_deck_dsp(seq, static_cast<uint8_t>(0x18 | (bk ? 0x02 : 0x00)), 32, 0, 0x8000, 0x8000, 0x8000);
            sim.upload_words(seq, kSlotA, tone_80_8k);
            sim.deck_cmd(seq, 0, 0x08, 0, kSlotA, 600);
            sim.deck_cmd(seq, 0, 0x06, 1, 0, 600);
            sim.deck_cmd(seq, 0, 0x03, 0, 0, 0);
            sim.deck_cmd(seq, 0, 0x07, 1, tangdeck::ref::kSpeedUnityQ24, 0);
            sim.deck_cmd(seq, 0, 0x01, 0, 0, 0);
            uint16_t c0 = sim.get_spectrum(seq).frame_cnt;
            SpectrumFrame sp{};
            for (int w = 0; w < 20; ++w) {
                sim.step_cycles(150U * 1500U);
                sp = sim.get_spectrum(seq);
                if (static_cast<uint16_t>(sp.frame_cnt - c0) >= 4U) break;
            }
            sim.deck_cmd(seq, 0, 0x02, 0, 0, 0);
            return sp;
        };
        auto sp80_off = poll_steady_spectrum(false);
        auto sp80_on  = poll_steady_spectrum(true);
        double drop80_db = (static_cast<int>(sp80_off.bands[0]) - static_cast<int>(sp80_on.bands[0])) * (72.0 / 255.0);
        if (drop80_db < 18.0 || std::abs(static_cast<int>(sp80_off.bands[24]) - static_cast<int>(sp80_on.bands[24])) > 2) {
            std::fprintf(stderr, "80Hz+8kHz Bass Kill failed: drop=%.2f dB, band24 %u->%u\n",
                         drop80_db, sp80_off.bands[24], sp80_on.bands[24]);
            return 1;
        }
        std::printf("[SIM] TEST 3b 80Hz+8kHz Bass-Kill PASS: band0 %u -> %u (-%.2f dB), band24 %u -> %u\n",
                    sp80_off.bands[0], sp80_on.bands[0], drop80_db, sp80_off.bands[24], sp80_on.bands[24]);

        // -----------------------------------------------------------------
        // TEST 4: Full End-to-End Phase 4 + 5A + 6 Gate (Varispeed + EQ + Limiter + I2S + Rec)
        // -----------------------------------------------------------------
        const size_t kTrkLen = 768;
        std::vector<tangdeck::ref::StereoQ15> trk_a(kTrkLen), trk_b(kTrkLen);
        for (size_t i = 0; i < kTrkLen; ++i) {
            double ta = static_cast<double>(i) / 48000.0;
            trk_a[i].l = static_cast<int16_t>(std::llround(22000.0 * std::sin(2.0 * std::numbers::pi * 440.0 * ta)));
            trk_a[i].r = static_cast<int16_t>(std::llround(18000.0 * std::cos(2.0 * std::numbers::pi * 660.0 * ta)));
            trk_b[i].l = static_cast<int16_t>(std::llround(20000.0 * std::sin(2.0 * std::numbers::pi * 1200.0 * ta)));
            trk_b[i].r = static_cast<int16_t>(std::llround(17000.0 * std::cos(2.0 * std::numbers::pi * 1800.0 * ta)));
        }
        sim.upload_words(seq, kSlotA, trk_a);
        sim.upload_words(seq, kSlotB, trk_b);

        sim.set_audio_cfg(seq, 0x71, 0x7F); // enable=1, pace=1, limiter=1, clear_err=1
        sim.set_ctrl(seq, 0x02, 0x8000, 0x8000, 0x8000, 0x8000);
        sim.set_deck_dsp(seq, 0x18, 32, 0, 0x8000, 0x8000, 0x8000);
        sim.set_deck_dsp(seq, 0x19, 32, 0, 0x8000, 0x8000, 0x8000);
        sim.deck_cmd(seq, 0, 0x08, 0, kSlotA, kTrkLen);
        sim.deck_cmd(seq, 1, 0x08, 0, kSlotB, kTrkLen);
        sim.deck_cmd(seq, 0, 0x03, 0, 0, 0);
        sim.deck_cmd(seq, 1, 0x03, 0, 0, 0);
        sim.deck_cmd(seq, 0, 0x06, 1, 100, 300);
        sim.deck_cmd(seq, 1, 0x04, 0, 120, 0);
        sim.deck_cmd(seq, 0, 0x07, 1, 0x01100000U, 0);
        sim.deck_cmd(seq, 1, 0x07, 1, 0x00F00000U, 0);

        sim.rec_cmd(seq, 0x01, kRecBase, 4096);
        sim.rec_cmd(seq, 0x02);
        sim.deck_cmd(seq, 0, 0x01, 0, 0, 0);
        sim.deck_cmd(seq, 1, 0x01, 0, 0, 0);
        sim.step_cycles(150U * 1500U);
        sim.set_deck_dsp(seq, 0x02, 42, 2, 0x8000, 0x8000, 0x8000);
        sim.set_ctrl(seq, 0x00, 0x8000, 0x8000, 0x8000, 0xB000);
        sim.step_cycles(180U * 1500U);
        sim.deck_cmd(seq, 1, 0x05, 1, 0, 0);
        sim.step_cycles(120U * 1500U);
        sim.rec_cmd(seq, 0x03);
        sim.step_cycles(4000);

        auto st4 = sim.get_status(seq);
        while ((st4.rec_flags & 0x08U) == 0U) {
            sim.step_cycles(2000);
            st4 = sim.get_status(seq);
        }
        auto m4 = sim.get_meters(seq, true);
        auto hw4 = sim.download_words(seq, kRecBase, static_cast<uint16_t>(st4.rec_frames));
        auto ev4 = sim.download_events(seq, st4.ev_count);
        auto ref4 = ref_eng.replay(trk_a, trk_b, ev4, st4.rec_frames);

        int32_t max_e4 = 0;
        for (size_t i = 0; i < st4.rec_frames; ++i) {
            max_e4 = std::max({max_e4,
                               std::abs(static_cast<int32_t>(hw4[i].l) - static_cast<int32_t>(ref4.mix_out[i].l)),
                               std::abs(static_cast<int32_t>(hw4[i].r) - static_cast<int32_t>(ref4.mix_out[i].r))});
        }
        if (max_e4 != 0 || st4.rec_crc32 != ref4.crc32 || sim.dut.violation_cnt != 0 ||
            m4.i2s_underrun != 0 || m4.i2s_overflow != 0) {
            std::fprintf(stderr, "TEST 4 E2E failed: err=%d hw_crc=0x%08X ref_crc=0x%08X jedec=%u und=%u ovf=%u\n",
                         max_e4, st4.rec_crc32, ref4.crc32, sim.dut.violation_cnt, m4.i2s_underrun, m4.i2s_overflow);
            return 1;
        }
        std::printf("[SIM] TEST 4 Full E2E Phase 4+5A+6 PASS: frames=%u, events=%u, max_err=%d LSB, crc=0x%08X, max_cyc=%u/1500, jedec_viol=0, i2s_und=0, i2s_ovf=0\n",
                    st4.rec_frames, st4.ev_count, max_e4, st4.rec_crc32, st4.max_cyc);

        std::printf("ALL PHASE 5A+6 VERILATOR CO-SIMULATION GATES PASSED!\n");
        return 0;
    } catch (const std::exception& ex) {
        std::fprintf(stderr, "EXCEPTION: %s\n", ex.what());
        return 1;
    }
}
