#include "Vtangdeck_phase3b_top.h"
#include "verilated.h"

#include "tangdeck_ref/dj_eq_filter.hpp"

#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <random>
#include <vector>

using namespace tangdeck::ref;

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint16_t kBitTicks = 24U;
constexpr uint8_t kProtoVer = 0x02U;

uint16_t crc16_ccitt_false(const uint8_t* data, size_t len) {
    uint16_t crc = 0xFFFFU;
    for (size_t i = 0; i < len; ++i) {
        crc ^= static_cast<uint16_t>(data[i]) << 8;
        for (int b = 0; b < 8; ++b) {
            crc = (crc & 0x8000U) ? static_cast<uint16_t>((crc << 1) ^ 0x1021U) : static_cast<uint16_t>(crc << 1);
        }
    }
    return crc;
}

void push_u16_le(std::vector<uint8_t>& b, uint16_t v) {
    b.push_back(static_cast<uint8_t>(v & 0xFFU));
    b.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
}

void push_i16_le(std::vector<uint8_t>& b, int16_t v) {
    push_u16_le(b, static_cast<uint16_t>(v));
}

uint16_t read_u16_le(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

int16_t read_i16_le(const uint8_t* p) {
    return static_cast<int16_t>(read_u16_le(p));
}

uint32_t read_u32_le(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}

std::vector<uint8_t> build_pkt(uint8_t cmd, uint8_t seq, const std::vector<uint8_t>& pay, bool bad_crc = false) {
    std::vector<uint8_t> pkt{0xAA, 0x55, kProtoVer, cmd, seq, static_cast<uint8_t>(pay.size())};
    pkt.insert(pkt.end(), pay.begin(), pay.end());
    uint16_t crc = crc16_ccitt_false(pkt.data() + 2, pkt.size() - 2);
    if (bad_crc) crc ^= 0x0001U;
    pkt.push_back(static_cast<uint8_t>(crc >> 8));
    pkt.push_back(static_cast<uint8_t>(crc & 0xFFU));
    return pkt;
}

struct Resp {
    uint8_t cmd;
    uint8_t seq;
    std::vector<uint8_t> pay;
};

class TopSim {
public:
    TopSim() : dut_(new Vtangdeck_phase3b_top) {
        dut_->clk_27m = 0;
        dut_->uart_rx = 1;
        dut_->btn_s1 = 0;
        dut_->btn_s2 = 0;
        dut_->eval();
        step_cycles(100);
    }

    ~TopSim() {
        dut_->final();
        delete dut_;
    }

    void step_cycle(uint8_t rx_bit = 1) {
        dut_->clk_27m = 0;
        dut_->uart_rx = rx_bit;
        dut_->eval();
        poll_tx();
        dut_->clk_27m = 1;
        dut_->eval();
        dut_->clk_27m = 0;
        dut_->eval();
    }

    void step_cycles(uint64_t n, uint8_t rx_bit = 1) {
        for (uint64_t i = 0; i < n; ++i) step_cycle(rx_bit);
    }

    void send_byte(uint8_t b) {
        step_cycles(kBitTicks, 0);
        for (int i = 0; i < 8; ++i) step_cycles(kBitTicks, (b >> i) & 1U);
        step_cycles(kBitTicks, 1);
    }

    Resp transact(const std::vector<uint8_t>& req) {
        rx_.clear();
        for (uint8_t b : req) send_byte(b);
        for (uint64_t w = 0; w < 200000ULL; ++w) {
            if (rx_.size() >= 8) {
                if (rx_[0] != 0xAA || rx_[1] != 0x55 || rx_[2] != kProtoVer) {
                    std::cerr << "[FAIL] Invalid response header\n";
                    std::exit(1);
                }
                const uint8_t len = rx_[5];
                const size_t total = 8U + len;
                if (total > 64U) {
                    std::cerr << "[FAIL] Response > 64B\n";
                    std::exit(1);
                }
                if (rx_.size() >= total) {
                    const uint16_t exp = crc16_ccitt_false(rx_.data() + 2, 4U + len);
                    const uint16_t got = (static_cast<uint16_t>(rx_[6U + len]) << 8) | rx_[7U + len];
                    if (exp != got) {
                        std::cerr << "[FAIL] Response CRC mismatch\n";
                        std::exit(1);
                    }
                    return Resp{rx_[3], rx_[4], std::vector<uint8_t>(rx_.begin() + 6, rx_.begin() + 6 + len)};
                }
            }
            step_cycle(1);
        }
        std::cerr << "[FAIL] Timeout waiting for response\n";
        std::exit(1);
    }

    uint8_t led_n() const { return dut_->led_n; }

private:
    void poll_tx() {
        const uint8_t tx = dut_->uart_tx ? 1U : 0U;
        if (!in_f_) {
            if (prev_ == 1U && tx == 0U) {
                in_f_ = true;
                tick_ = 1;
                bidx_ = 0;
                shift_ = 0;
            }
        } else {
            ++tick_;
            if (bidx_ == 0) {
                if (tick_ == (kBitTicks / 2U)) {
                    if (tx != 0U) in_f_ = false;
                    else { bidx_ = 1; tick_ = 0; }
                }
            } else if (bidx_ <= 8) {
                if (tick_ == kBitTicks) {
                    shift_ |= static_cast<uint8_t>(tx << (bidx_ - 1));
                    ++bidx_;
                    tick_ = 0;
                }
            } else {
                if (tick_ == kBitTicks) {
                    if (tx != 1U) { std::cerr << "[FAIL] TX framing error\n"; std::exit(1); }
                    rx_.push_back(shift_);
                    in_f_ = false;
                }
            }
        }
        prev_ = tx;
    }

    Vtangdeck_phase3b_top* dut_;
    uint8_t prev_ = 1;
    bool in_f_ = false;
    uint32_t tick_ = 0;
    int bidx_ = 0;
    uint8_t shift_ = 0;
    std::vector<uint8_t> rx_;
};

}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    TopSim sim;
    Phase3bPipeline ref(6);
    uint8_t seq = 1;

    // 1. PING check (TD3E, proto_ver=2)
    auto p = sim.transact(build_pkt(0x01, seq++, {}));
    if (p.cmd != 0x81 || read_u32_le(p.pay.data()) != 0x54443345U || p.pay[4] != 2 || p.pay[5] != 72) {
        std::cerr << "[FAIL] PING mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Top Test 1: PING OK (hw_id=TD3E, proto_ver=2, clk=72MHz)\n";

    // 2. SET_DECK_DSP & SET_CTRL + Corrupted CRC test
    auto set_dsp = [&](uint8_t deck_mask, const DeckDspControls& c, bool bypass_sm, bool snap_now, bool clr_st, bool bad = false) {
        std::vector<uint8_t> pay;
        pay.push_back(deck_mask);
        push_u16_le(pay, c.eq_low);
        push_u16_le(pay, c.eq_mid);
        push_u16_le(pay, c.eq_high);
        pay.push_back(c.filter_pos & 0x3FU);
        pay.push_back(c.filter_res & 0x03U);
        const uint8_t f = (c.bass_kill ? 1U : 0U) | (c.eq_bypass ? 2U : 0U) |
                          (bypass_sm ? 4U : 0U) | (snap_now ? 8U : 0U) | (clr_st ? 16U : 0U);
        pay.push_back(f);
        return sim.transact(build_pkt(0x05, seq++, pay, bad));
    };

    auto set_mix = [&](const MixerControls& m, bool bypass_sm, bool reset_st, bool clr_c, bool clr_e) {
        std::vector<uint8_t> pay;
        push_u16_le(pay, m.gain_a);
        push_u16_le(pay, m.gain_b);
        push_u16_le(pay, m.master_gain);
        push_u16_le(pay, m.xfade_pos);
        const uint8_t f = (m.xfade_linear ? 1U : 0U) | (bypass_sm ? 2U : 0U) |
                          (reset_st ? 4U : 0U) | (clr_c ? 8U : 0U) | (clr_e ? 16U : 0U);
        pay.push_back(f);
        return sim.transact(build_pkt(0x02, seq++, pay));
    };

    const DeckDspControls ca{0x8000, 0x9000, 0x7000, 18, 2, true, false};
    const DeckDspControls cb{0xFFFF, 0x4000, 0x8000, 48, 1, false, false};
    const MixerControls cm{0x8000, 0x8000, 0x8000, 0x6000, false};

    set_dsp(0x01, ca, false, true, true);
    set_dsp(0x02, cb, false, true, true);
    set_mix(cm, false, true, true, true);
    ref.reset(ca, cb, cm);

    // Check LED4 fx_active is lit (active-low -> bit 4 == 0)
    if ((sim.led_n() & 0x10U) != 0U) {
        std::cerr << "[FAIL] LED4 fx_active expected lit\n";
        return 1;
    }

    // Send corrupted SET_DECK_DSP -> expect NACK(0x01, 0x05)
    auto nack = set_dsp(0x03, DeckDspControls{0, 0, 0, 0, 0, false, true}, true, true, true, true);
    if (nack.cmd != 0xFE || nack.pay[0] != 0x01 || nack.pay[1] != 0x05) {
        std::cerr << "[FAIL] Bad CRC NACK mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Top Test 2: SET_DECK_DSP + corrupted-CRC rejection OK\n";

    // 3. Stream 120 frames (10 chunks of N=12) + verify 0-LSB match & telemetry
    std::mt19937 rng(0x3B003U);
    std::uniform_int_distribution<int> d_pcm(-32768, 32767);
    for (int chk = 0; chk < 10; ++chk) {
        std::vector<uint8_t> pay;
        std::vector<std::pair<StereoQ15, StereoQ15>> frames(12);
        for (int k = 0; k < 12; ++k) {
            const StereoQ15 da{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
            const StereoQ15 db{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
            frames[k] = {da, db};
            push_i16_le(pay, da.l);
            push_i16_le(pay, da.r);
            push_i16_le(pay, db.l);
            push_i16_le(pay, db.r);
        }
        auto r = sim.transact(build_pkt(0x03, seq++, pay));
        if (r.cmd != 0x83 || r.pay.size() != 48U) {
            std::cerr << "[FAIL] MIX_CHUNK header error\n";
            return 1;
        }
        for (int k = 0; k < 12; ++k) {
            const auto exp = ref.process_sample(frames[k].first, frames[k].second, false);
            const int16_t gl = read_i16_le(r.pay.data() + k * 4 + 0);
            const int16_t gr = read_i16_le(r.pay.data() + k * 4 + 2);
            if (gl != exp.master_q15.l || gr != exp.master_q15.r) {
                std::cerr << "[FAIL] Top sample mismatch chk=" << chk << " k=" << k
                          << " got=(" << gl << "," << gr << ") exp=("
                          << exp.master_q15.l << "," << exp.master_q15.r << ")\n";
                return 1;
            }
        }
    }

    auto tel = sim.transact(build_pkt(0x04, seq++, {}));
    const uint32_t cl = read_u32_le(tel.pay.data() + 0);
    const uint32_t cr = read_u32_le(tel.pay.data() + 4);
    const uint32_t fm = read_u32_le(tel.pay.data() + 8);
    const uint32_t ce = read_u32_le(tel.pay.data() + 12);
    const uint32_t fe = read_u32_le(tel.pay.data() + 16);
    const uint32_t ov = read_u32_le(tel.pay.data() + 20);
    if (fm != 120 || cl != ref.clip_count_l() || cr != ref.clip_count_r() || ce != 1 || fe != 0 || ov != 0) {
        std::cerr << "[FAIL] Telemetry mismatch fm=" << fm << " clips=(" << cl << "," << cr
                  << ") crc=" << ce << "\n";
        return 1;
    }
    std::cout << "[PASS] Top Test 3: 120-frame UART EQ+Filter+Mix OK (0 LSB err, clips=("
              << cl << "," << cr << "), crc_err=1)\n";
    std::cout << "ALL PHASE 3B FULL-TOP VERILATOR TESTS PASSED.\n";
    return 0;
}
