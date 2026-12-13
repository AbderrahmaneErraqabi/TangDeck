#include "Vtangdeck_phase2_top.h"
#include "verilated.h"

#include "tangdeck_ref/mixer_core.hpp"

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <random>
#include <stdexcept>
#include <vector>

using namespace tangdeck::ref;

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint16_t kBitTicks = 24U; // 72 MHz / 24 = 3,000,000 baud

uint16_t crc16_ccitt_false(const uint8_t* data, size_t len) {
    uint16_t crc = 0xFFFFU;
    for (size_t i = 0; i < len; ++i) {
        crc ^= static_cast<uint16_t>(data[i]) << 8;
        for (int b = 0; b < 8; ++b) {
            if (crc & 0x8000U) {
                crc = static_cast<uint16_t>((crc << 1) ^ 0x1021U);
            } else {
                crc = static_cast<uint16_t>(crc << 1);
            }
        }
    }
    return crc;
}

void push_u16_le(std::vector<uint8_t>& buf, uint16_t v) {
    buf.push_back(static_cast<uint8_t>(v & 0xFFU));
    buf.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
}

void push_i16_le(std::vector<uint8_t>& buf, int16_t v) {
    push_u16_le(buf, static_cast<uint16_t>(v));
}

uint16_t read_u16_le(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

int16_t read_i16_le(const uint8_t* p) {
    return static_cast<int16_t>(read_u16_le(p));
}

uint32_t read_u32_le(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

std::vector<uint8_t> build_packet(uint8_t cmd, uint8_t seq, const std::vector<uint8_t>& payload, bool corrupt_crc = false) {
    std::vector<uint8_t> pkt;
    pkt.reserve(8 + payload.size());
    pkt.push_back(0xAA);
    pkt.push_back(0x55);
    pkt.push_back(0x01);
    pkt.push_back(cmd);
    pkt.push_back(seq);
    pkt.push_back(static_cast<uint8_t>(payload.size()));
    pkt.insert(pkt.end(), payload.begin(), payload.end());
    uint16_t crc = crc16_ccitt_false(pkt.data() + 2, pkt.size() - 2);
    if (corrupt_crc) {
        crc ^= 0x0001U;
    }
    pkt.push_back(static_cast<uint8_t>((crc >> 8) & 0xFFU));
    pkt.push_back(static_cast<uint8_t>(crc & 0xFFU));
    return pkt;
}

struct DecodedResp {
    uint8_t cmd = 0;
    uint8_t seq = 0;
    std::vector<uint8_t> payload;
};

class TopUartSim {
public:
    TopUartSim() : dut_(new Vtangdeck_phase2_top) {
        dut_->clk_27m = 0;
        dut_->uart_rx = 1;
        dut_->btn_s1 = 0;
        dut_->btn_s2 = 0;
        dut_->eval();
        // Advance past SIM_FAST_POR (15 cycles + 3 sync + margin)
        step_cycles(40);
    }

    ~TopUartSim() {
        dut_->final();
        delete dut_;
    }

    void step_cycle(uint8_t rx_bit = 1) {
        dut_->clk_27m = 0;
        dut_->uart_rx = rx_bit;
        dut_->eval();

        // Sample uart_tx
        poll_uart_tx();

        dut_->clk_27m = 1;
        dut_->eval();
        dut_->clk_27m = 0;
        dut_->eval();
        ++cycle_;
    }

    void step_cycles(uint64_t n, uint8_t rx_bit = 1) {
        for (uint64_t i = 0; i < n; ++i) {
            step_cycle(rx_bit);
        }
    }

    void send_uart_byte(uint8_t b) {
        // Start bit
        step_cycles(kBitTicks, 0);
        // 8 data bits LSB first
        for (int i = 0; i < 8; ++i) {
            step_cycles(kBitTicks, (b >> i) & 1U);
        }
        // Stop bit
        step_cycles(kBitTicks, 1);
    }

    DecodedResp transact(const std::vector<uint8_t>& req) {
        rx_bytes_.clear();
        for (uint8_t b : req) {
            send_uart_byte(b);
        }

        // Wait until a complete valid response frame arrives
        const uint64_t max_wait = 120000ULL;
        for (uint64_t w = 0; w < max_wait; ++w) {
            if (rx_bytes_.size() >= 8) {
                if (rx_bytes_[0] != 0xAA || rx_bytes_[1] != 0x55) {
                    std::cerr << "[FAIL] Invalid response sync bytes\n";
                    std::exit(1);
                }
                const uint8_t len = rx_bytes_[5];
                const size_t total = 8U + static_cast<size_t>(len);
                if (total > 64U) {
                    std::cerr << "[FAIL] Response exceeded 64B BL616 limit: " << total << "\n";
                    std::exit(1);
                }
                if (rx_bytes_.size() >= total) {
                    const uint16_t exp_crc = crc16_ccitt_false(rx_bytes_.data() + 2, 4U + len);
                    const uint16_t got_crc = (static_cast<uint16_t>(rx_bytes_[6U + len]) << 8) |
                                              static_cast<uint16_t>(rx_bytes_[7U + len]);
                    if (exp_crc != got_crc) {
                        std::cerr << "[FAIL] Response CRC mismatch\n";
                        std::exit(1);
                    }
                    DecodedResp resp;
                    resp.cmd = rx_bytes_[3];
                    resp.seq = rx_bytes_[4];
                    resp.payload.assign(rx_bytes_.begin() + 6, rx_bytes_.begin() + 6 + len);
                    return resp;
                }
            }
            step_cycle(1);
        }
        std::cerr << "[FAIL] Timed out waiting for UART response (received " << rx_bytes_.size() << " bytes)\n";
        std::exit(1);
    }

    uint8_t led_n() const { return dut_->led_n; }

private:
    void poll_uart_tx() {
        const uint8_t tx = dut_->uart_tx ? 1U : 0U;
        if (!tx_in_frame_) {
            if (tx_prev_ == 1U && tx == 0U) {
                tx_in_frame_ = true;
                tx_tick_ = 1;
                tx_bit_idx_ = 0;
                tx_shift_ = 0;
            }
        } else {
            ++tx_tick_;
            if (tx_bit_idx_ == 0) {
                if (tx_tick_ == (kBitTicks / 2U)) {
                    if (tx != 0U) {
                        tx_in_frame_ = false;
                    } else {
                        tx_bit_idx_ = 1;
                        tx_tick_ = 0;
                    }
                }
            } else if (tx_bit_idx_ >= 1 && tx_bit_idx_ <= 8) {
                if (tx_tick_ == kBitTicks) {
                    tx_shift_ |= static_cast<uint8_t>(tx << (tx_bit_idx_ - 1));
                    ++tx_bit_idx_;
                    tx_tick_ = 0;
                }
            } else { // stop bit
                if (tx_tick_ == kBitTicks) {
                    if (tx != 1U) {
                        std::cerr << "[FAIL] TX UART stop bit framing error!\n";
                        std::exit(1);
                    }
                    rx_bytes_.push_back(tx_shift_);
                    tx_in_frame_ = false;
                }
            }
        }
        tx_prev_ = tx;
    }

    Vtangdeck_phase2_top* dut_;
    uint64_t cycle_ = 0;
    uint8_t tx_prev_ = 1;
    bool tx_in_frame_ = false;
    uint32_t tx_tick_ = 0;
    int tx_bit_idx_ = 0;
    uint8_t tx_shift_ = 0;
    std::vector<uint8_t> rx_bytes_;
};

DecodedResp cmd_ping(TopUartSim& sim, uint8_t seq) {
    auto r = sim.transact(build_packet(0x01, seq, {}));
    if (r.cmd != 0x81 || r.seq != seq || r.payload.size() != 12) {
        std::cerr << "[FAIL] PING response header mismatch\n";
        std::exit(1);
    }
    return r;
}

DecodedResp cmd_set_ctrl(
    TopUartSim& sim,
    uint8_t seq,
    const MixerControls& ctrl,
    bool smoother_bypass,
    bool reset_state,
    bool clear_clips,
    bool clear_err_cnts,
    bool corrupt_crc = false
) {
    std::vector<uint8_t> pay;
    push_u16_le(pay, ctrl.gain_a);
    push_u16_le(pay, ctrl.gain_b);
    push_u16_le(pay, ctrl.master_gain);
    push_u16_le(pay, ctrl.xfade_pos);
    const uint8_t flags = (ctrl.xfade_linear ? 0x01U : 0x00U) |
                          (smoother_bypass ? 0x02U : 0x00U) |
                          (reset_state ? 0x04U : 0x00U) |
                          (clear_clips ? 0x08U : 0x00U) |
                          (clear_err_cnts ? 0x10U : 0x00U);
    pay.push_back(flags);
    return sim.transact(build_packet(0x02, seq, pay, corrupt_crc));
}

struct Telemetry {
    uint32_t clip_l;
    uint32_t clip_r;
    uint32_t frames_mixed;
    uint32_t crc_err;
    uint32_t framing_err;
    uint32_t fifo_ovf;
};

Telemetry cmd_get_telemetry(TopUartSim& sim, uint8_t seq) {
    auto r = sim.transact(build_packet(0x04, seq, {}));
    if (r.cmd != 0x84 || r.seq != seq || r.payload.size() != 24) {
        std::cerr << "[FAIL] GET_TELEMETRY response mismatch\n";
        std::exit(1);
    }
    Telemetry t{};
    t.clip_l       = read_u32_le(r.payload.data() + 0);
    t.clip_r       = read_u32_le(r.payload.data() + 4);
    t.frames_mixed = read_u32_le(r.payload.data() + 8);
    t.crc_err      = read_u32_le(r.payload.data() + 12);
    t.framing_err  = read_u32_le(r.payload.data() + 16);
    t.fifo_ovf     = read_u32_le(r.payload.data() + 20);
    return t;
}

std::vector<StereoQ15> cmd_mix_chunk(
    TopUartSim& sim,
    uint8_t seq,
    const std::vector<std::pair<StereoQ15, StereoQ15>>& frames
) {
    std::vector<uint8_t> pay;
    pay.reserve(frames.size() * 8U);
    for (const auto& [da, db] : frames) {
        push_i16_le(pay, da.l);
        push_i16_le(pay, da.r);
        push_i16_le(pay, db.l);
        push_i16_le(pay, db.r);
    }
    auto r = sim.transact(build_packet(0x03, seq, pay));
    if (r.cmd != 0x83 || r.seq != seq || r.payload.size() != frames.size() * 4U) {
        std::cerr << "[FAIL] MIX_CHUNK response mismatch\n";
        std::exit(1);
    }
    std::vector<StereoQ15> out(frames.size());
    for (size_t i = 0; i < frames.size(); ++i) {
        out[i].l = read_i16_le(r.payload.data() + i * 4U + 0);
        out[i].r = read_i16_le(r.payload.data() + i * 4U + 2);
    }
    return out;
}

}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    TopUartSim sim;
    MixerCore ref(6);
    uint8_t seq = 1;

    // 1. PING check
    const auto ping = cmd_ping(sim, seq++);
    const uint32_t hw_id = read_u32_le(ping.payload.data());
    if (hw_id != 0x54443230U || ping.payload[4] != 1 || ping.payload[5] != 72 ||
        ping.payload[6] != 12 || ping.payload[7] != 6) {
        std::cerr << "[FAIL] PING info fields unexpected\n";
        return 1;
    }
    // Check pll_lock LED5 is lit (active-low -> bit 5 == 0)
    if ((sim.led_n() & 0x20U) != 0U) {
        std::cerr << "[FAIL] LED5 pll_lock should be lit (active-low 0)\n";
        return 1;
    }
    std::cout << "[PASS] Test 1: PING & LED5 pll_lock OK\n";

    // 2. SET_CTRL + Corrupted CRC rejection
    const MixerControls init_ctrl{0x6000, 0x4000, 0x8000, 0x4000, false};
    auto r_set = cmd_set_ctrl(sim, seq++, init_ctrl, true, true, true, true, false);
    if (r_set.cmd != 0x82 || r_set.payload[0] != 0x00) {
        std::cerr << "[FAIL] SET_CTRL failed\n";
        return 1;
    }
    ref.reset(init_ctrl);

    // Send corrupted SET_CTRL & corrupted MIX_CHUNK
    const MixerControls bad_ctrl{0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, true};
    auto nack1 = cmd_set_ctrl(sim, seq++, bad_ctrl, true, false, false, false, true);
    if (nack1.cmd != 0xFE || nack1.payload[0] != 0x01 || nack1.payload[1] != 0x02) {
        std::cerr << "[FAIL] Expected NACK(0x01, 0x02) for bad SET_CTRL CRC\n";
        return 1;
    }
    std::vector<uint8_t> fake_mix_pay(8, 0x55);
    auto nack2 = sim.transact(build_packet(0x03, seq++, fake_mix_pay, true));
    if (nack2.cmd != 0xFE || nack2.payload[0] != 0x01 || nack2.payload[1] != 0x03) {
        std::cerr << "[FAIL] Expected NACK(0x01, 0x03) for bad MIX_CHUNK CRC\n";
        return 1;
    }
    const auto tel1 = cmd_get_telemetry(sim, seq++);
    if (tel1.crc_err != 2 || tel1.frames_mixed != 0 || tel1.framing_err != 0 || tel1.fifo_ovf != 0) {
        std::cerr << "[FAIL] Telemetry after bad CRCs unexpected: crc=" << tel1.crc_err
                  << " frames=" << tel1.frames_mixed << "\n";
        return 1;
    }
    std::cout << "[PASS] Test 2: Corrupted-CRC rejection & telemetry OK (crc_err=2, frames_mixed=0)\n";

    // 3. Directed boundary, RNE ties, and clipping check (smoothers bypassed + active)
    const std::vector<std::pair<StereoQ15, StereoQ15>> dir_frames = {
        {StereoQ15{32767, -32768}, StereoQ15{32767, -32768}},
        {StereoQ15{1, -1},         StereoQ15{3, -3}},
        {StereoQ15{129, -129},     StereoQ15{255, -255}},
        {StereoQ15{-16384, 16384}, StereoQ15{8192, -8192}},
        {StereoQ15{32767, -32768}, StereoQ15{-32768, 32767}},
        {StereoQ15{0, 0},          StereoQ15{0, 0}},
    };
    const auto out_dir1 = cmd_mix_chunk(sim, seq++, dir_frames);
    for (size_t i = 0; i < dir_frames.size(); ++i) {
        const auto exp = ref.process_sample(dir_frames[i].first, dir_frames[i].second, true);
        if (out_dir1[i].l != exp.master_q15.l || out_dir1[i].r != exp.master_q15.r) {
            std::cerr << "[FAIL] Directed frame " << i << " mismatch got=(" << out_dir1[i].l << ","
                      << out_dir1[i].r << ") exp=(" << exp.master_q15.l << "," << exp.master_q15.r << ")\n";
            return 1;
        }
    }

    // Overdrive to trigger clip_count_l & clip_count_r
    const MixerControls ovd_ctrl{0xFFFF, 0xFFFF, 0xFFFF, 0x8000, false};
    cmd_set_ctrl(sim, seq++, ovd_ctrl, true, false, false, false, false);
    ref.set_controls(ovd_ctrl, true);
    const std::vector<std::pair<StereoQ15, StereoQ15>> ovd_frames = {
        {StereoQ15{32767, -32768}, StereoQ15{32767, -32768}},
        {StereoQ15{25000, -25000}, StereoQ15{25000, -25000}},
        {StereoQ15{1000, -1000},   StereoQ15{1000, -1000}},
    };
    const auto out_ovd = cmd_mix_chunk(sim, seq++, ovd_frames);
    for (size_t i = 0; i < ovd_frames.size(); ++i) {
        const auto exp = ref.process_sample(ovd_frames[i].first, ovd_frames[i].second, true);
        if (out_ovd[i].l != exp.master_q15.l || out_ovd[i].r != exp.master_q15.r) {
            std::cerr << "[FAIL] Overdrive frame " << i << " mismatch\n";
            return 1;
        }
    }
    const auto tel2 = cmd_get_telemetry(sim, seq++);
    if (tel2.clip_l != ref.clip_count_l() || tel2.clip_r != ref.clip_count_r() ||
        tel2.frames_mixed != 9 || tel2.clip_l == 0 || tel2.clip_r == 0) {
        std::cerr << "[FAIL] Clip telemetry mismatch got=(" << tel2.clip_l << "," << tel2.clip_r
                  << ") exp=(" << ref.clip_count_l() << "," << ref.clip_count_r() << ")\n";
        return 1;
    }
    std::cout << "[PASS] Test 3: Directed boundaries & clips OK (clips=("
              << tel2.clip_l << "," << tel2.clip_r << "), 0 LSB err)\n";

    // 4. Multi-chunk dynamic sweep (240 frames in N=12 chunks, smoothers ON, equal-power + linear)
    const MixerControls sweep_init{0x8000, 0x8000, 0x8000, 0x0000, false};
    cmd_set_ctrl(sim, seq++, sweep_init, false, true, true, true, false);
    ref.reset(sweep_init);

    std::mt19937 rng(0x504832U);
    std::uniform_int_distribution<int> d_pcm(-32768, 32767);
    const int num_chunks = 20; // 240 frames
    for (int c = 0; c < num_chunks; ++c) {
        const uint16_t xf = static_cast<uint16_t>((c * 65535) / (num_chunks - 1));
        const uint16_t mg = static_cast<uint16_t>(0x5000 + c * 0x0300);
        const bool lin = (c >= num_chunks / 2);
        const MixerControls ctrl{0x9000, 0x7000, mg, xf, lin};
        cmd_set_ctrl(sim, seq++, ctrl, false, false, false, false, false);
        ref.set_controls(ctrl, false);

        std::vector<std::pair<StereoQ15, StereoQ15>> chunk(12);
        for (int k = 0; k < 12; ++k) {
            chunk[k] = {
                StereoQ15{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))},
                StereoQ15{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))},
            };
        }
        const auto got = cmd_mix_chunk(sim, seq++, chunk);
        for (size_t k = 0; k < chunk.size(); ++k) {
            const auto exp = ref.process_sample(chunk[k].first, chunk[k].second, false);
            if (got[k].l != exp.master_q15.l || got[k].r != exp.master_q15.r) {
                std::cerr << "[FAIL] Sweep mismatch chunk=" << c << " k=" << k
                          << " got=(" << got[k].l << "," << got[k].r
                          << ") exp=(" << exp.master_q15.l << "," << exp.master_q15.r << ")\n";
                return 1;
            }
        }
    }

    const auto tel3 = cmd_get_telemetry(sim, seq++);
    if (tel3.frames_mixed != 240 || tel3.clip_l != ref.clip_count_l() || tel3.clip_r != ref.clip_count_r() ||
        tel3.crc_err != 0 || tel3.framing_err != 0 || tel3.fifo_ovf != 0) {
        std::cerr << "[FAIL] Sweep final telemetry mismatch: frames=" << tel3.frames_mixed
                  << " clips=(" << tel3.clip_l << "," << tel3.clip_r << ") vs ("
                  << ref.clip_count_l() << "," << ref.clip_count_r() << ")\n";
        return 1;
    }
    std::cout << "[PASS] Test 4: 240-frame multi-chunk sweep OK (clips=("
              << tel3.clip_l << "," << tel3.clip_r << "), 0 LSB err, 0 UART/CRC/FIFO errs)\n";
    std::cout << "ALL PHASE 2 FULL-TOP VERILATOR TESTS PASSED.\n";
    return 0;
}
