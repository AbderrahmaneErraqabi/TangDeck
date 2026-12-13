#include "Vtangdeck_phase3c_stress_top.h"
#include "verilated.h"

#include "tangdeck_ref/dj_eq_filter.hpp"

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

using namespace tangdeck::ref;

double sc_time_stamp() { return 0.0; }

namespace {

constexpr uint16_t kBitTicks = 24U;
constexpr uint8_t kProtoVer = 0x03U;

uint32_t xs_step(uint32_t x) {
    uint32_t x1 = x ^ (x << 13);
    uint32_t x2 = x1 ^ (x1 >> 17);
    return x2 ^ (x2 << 5);
}

uint32_t crc32_update_byte(uint32_t crc_state, uint8_t b) {
    uint32_t x = crc_state ^ static_cast<uint32_t>(b);
    for (int i = 0; i < 8; ++i) {
        if (x & 1U) {
            x = (x >> 1) ^ 0xEDB88320U;
        } else {
            x >>= 1;
        }
    }
    return x;
}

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

uint16_t read_u16_le(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

uint32_t read_u32_le(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}

uint64_t read_u64_le(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
        v |= static_cast<uint64_t>(p[i]) << (8 * i);
    }
    return v;
}

void push_u32_le(std::vector<uint8_t>& b, uint32_t v) {
    b.push_back(static_cast<uint8_t>(v & 0xFFU));
    b.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
    b.push_back(static_cast<uint8_t>((v >> 16) & 0xFFU));
    b.push_back(static_cast<uint8_t>((v >> 24) & 0xFFU));
}

struct GoldenResult {
    uint32_t crc32 = 0;
    uint64_t clip_l = 0;
    uint64_t clip_r = 0;
};

void compute_regime_ctrls(
    uint32_t frame_idx,
    DeckDspControls& ca,
    DeckDspControls& cb,
    MixerControls& cm
) {
    ca = DeckDspControls{};
    cb = DeckDspControls{};
    cm = MixerControls{};

    const uint8_t raw8 = static_cast<uint8_t>(frame_idx & 0xFFU);
    const uint8_t tri_sweep = ((frame_idx >> 8) & 1U) ? static_cast<uint8_t>(~raw8) : raw8;
    cm.xfade_pos = static_cast<uint16_t>((static_cast<uint16_t>(tri_sweep) << 8) | tri_sweep);
    cm.xfade_linear = ((frame_idx >> 9) & 1U) != 0U;

    const uint32_t regime = (frame_idx >> 7) & 0xFU;
    switch (regime) {
        case 0:
            break;
        case 1:
            ca.eq_low = 0xFFFFU;
            cm.gain_a = 0xA800U;
            break;
        case 2:
            ca.bass_kill = true;
            cb.eq_mid = 0xC000U;
            cb.eq_high = 0xE000U;
            break;
        case 3:
            ca.filter_pos = 10U;
            ca.filter_res = 2U;
            cb.filter_pos = 48U;
            cb.filter_res = 1U;
            break;
        case 4:
            ca.eq_mid = 0x0000U;
            cb.filter_pos = 16U;
            cb.filter_res = 3U;
            break;
        case 5:
            cb.bass_kill = true;
            ca.eq_high = 0xFFFFU;
            cm.master_gain = 0xB000U;
            break;
        case 6:
            ca.filter_pos = 56U;
            ca.filter_res = 3U;
            cb.filter_pos = 52U;
            cb.filter_res = 3U;
            break;
        case 7:
            ca.eq_bypass = true;
            cb.eq_mid = 0x2000U;
            break;
        case 8:
            ca.eq_low = 0xD000U;
            ca.eq_high = 0xD000U;
            cb.eq_low = 0xD000U;
            cm.master_gain = 0xC000U;
            break;
        case 9:
            ca.filter_pos = 24U;
            ca.filter_res = 1U;
            cb.eq_bypass = true;
            cb.filter_pos = 22U;
            cb.filter_res = 2U;
            break;
        case 10:
            ca.bass_kill = true;
            cb.bass_kill = true;
            ca.eq_mid = 0xF000U;
            cb.eq_mid = 0xF000U;
            break;
        case 11:
            ca.filter_pos = 36U;
            ca.filter_res = 2U;
            cb.filter_pos = 28U;
            cb.filter_res = 2U;
            cm.gain_b = 0xC000U;
            break;
        case 12:
            ca.eq_low = 0xB800U;
            ca.eq_mid = 0x3000U;
            ca.eq_high = 0xB800U;
            cb.eq_low = 0xB800U;
            cb.eq_mid = 0x3000U;
            cb.eq_high = 0xB800U;
            break;
        case 13:
            ca.eq_low = 0x0000U;
            ca.eq_mid = 0x0000U;
            ca.eq_high = 0x0000U;
            cb.eq_low = 0xFFFFU;
            cb.eq_mid = 0xA000U;
            cb.eq_high = 0xFFFFU;
            break;
        case 14:
            ca.filter_pos = 4U;
            ca.filter_res = 3U;
            cb.filter_pos = 60U;
            cb.filter_res = 3U;
            break;
        default:
            break;
    }
}

GoldenResult run_golden(uint32_t n_frames) {
    Phase3bPipeline ref(6U);
    DeckDspControls ca{}, cb{};
    MixerControls cm{};
    compute_regime_ctrls(0U, ca, cb, cm);
    ref.reset(ca, cb, cm);

    uint32_t s0 = 0x13579BDFU;
    uint32_t s1 = 0x2468ACE1U;
    uint32_t s2 = 0xCAFEBABEU;
    uint32_t s3 = 0xDEADBEEFU;
    uint32_t crc = 0xFFFFFFFFU;

    for (uint32_t i = 0; i < n_frames; ++i) {
        compute_regime_ctrls(i, ca, cb, cm);
        ref.set_deck_a(ca, false);
        ref.set_deck_b(cb, false);
        ref.set_mixer(cm, false);

        const StereoQ15 da{static_cast<int16_t>(s0 & 0xFFFFU), static_cast<int16_t>(s1 & 0xFFFFU)};
        const StereoQ15 db{static_cast<int16_t>(s2 & 0xFFFFU), static_cast<int16_t>(s3 & 0xFFFFU)};
        const MixerOutput y = ref.process_sample(da, db, false);

        const uint16_t l_u = static_cast<uint16_t>(y.master_q15.l);
        const uint16_t r_u = static_cast<uint16_t>(y.master_q15.r);
        crc = crc32_update_byte(crc, static_cast<uint8_t>(l_u & 0xFFU));
        crc = crc32_update_byte(crc, static_cast<uint8_t>((l_u >> 8) & 0xFFU));
        crc = crc32_update_byte(crc, static_cast<uint8_t>(r_u & 0xFFU));
        crc = crc32_update_byte(crc, static_cast<uint8_t>((r_u >> 8) & 0xFFU));

        s0 = xs_step(s0);
        s1 = xs_step(s1);
        s2 = xs_step(s2);
        s3 = xs_step(s3);
    }

    GoldenResult res;
    res.crc32 = ~crc;
    res.clip_l = ref.clip_count_l();
    res.clip_r = ref.clip_count_r();
    return res;
}

std::vector<uint8_t> build_pkt(uint8_t cmd, uint8_t seq, const std::vector<uint8_t>& pay) {
    std::vector<uint8_t> pkt{0xAA, 0x55, kProtoVer, cmd, seq, static_cast<uint8_t>(pay.size())};
    pkt.insert(pkt.end(), pay.begin(), pay.end());
    uint16_t crc = crc16_ccitt_false(pkt.data() + 2, pkt.size() - 2);
    pkt.push_back(static_cast<uint8_t>(crc >> 8));
    pkt.push_back(static_cast<uint8_t>(crc & 0xFFU));
    return pkt;
}

struct Resp {
    uint8_t cmd;
    uint8_t seq;
    std::vector<uint8_t> pay;
};

struct StatusSnap {
    uint8_t flags;
    uint8_t uart_err_cnt;
    uint16_t cur_lat;
    uint32_t frame_count;
    uint32_t missed_deadlines;
    uint16_t min_lat;
    uint16_t max_lat;
    uint16_t min_ii;
    uint16_t max_ii;
    uint64_t total_busy;
    uint64_t total_idle;
    uint32_t clip_l;
    uint32_t clip_r;
    uint32_t out_crc32;
};

class TopSim {
public:
    TopSim() : dut_(new Vtangdeck_phase3c_stress_top) {
        dut_->clk_27m = 0;
        dut_->uart_rx = 1;
        dut_->btn_s1 = 0;
        dut_->btn_s2 = 0;
        dut_->eval();
        step_cycles(400);
        rx_.clear();
        rx_active_ = false;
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
                    std::cerr << "[FAIL] Invalid response header got="
                              << std::hex << static_cast<int>(rx_[0]) << " "
                              << static_cast<int>(rx_[1]) << " "
                              << static_cast<int>(rx_[2]) << " "
                              << static_cast<int>(rx_[3]) << std::dec << "\n";
                    std::exit(1);
                }
                const uint8_t len = rx_[5];
                const size_t total = 8U + len;
                if (total > 64U) {
                    std::cerr << "[FAIL] Response > 64B\n";
                    std::exit(1);
                }
                if (rx_.size() >= total) {
                    const uint16_t got_crc = (static_cast<uint16_t>(rx_[6 + len]) << 8) | rx_[7 + len];
                    const uint16_t exp_crc = crc16_ccitt_false(rx_.data() + 2, 4U + len);
                    if (got_crc != exp_crc) {
                        std::cerr << "[FAIL] RX CRC mismatch\n";
                        std::exit(1);
                    }
                    Resp r;
                    r.cmd = rx_[3];
                    r.seq = rx_[4];
                    r.pay.assign(rx_.begin() + 6, rx_.begin() + 6 + len);
                    return r;
                }
            }
            step_cycle(1);
        }
        std::cerr << "[FAIL] Timeout waiting UART response\n";
        std::exit(1);
    }

    StatusSnap poll_status(uint8_t seq) {
        Resp r = transact(build_pkt(0x04, seq, {}));
        if (r.cmd != 0x84 || r.pay.size() != 48) {
            std::cerr << "[FAIL] POLL_STATUS bad reply\n";
            std::exit(1);
        }
        const uint8_t* p = r.pay.data();
        StatusSnap s{};
        s.flags = p[0];
        s.uart_err_cnt = p[1];
        s.cur_lat = read_u16_le(p + 2);
        s.frame_count = read_u32_le(p + 4);
        s.missed_deadlines = read_u32_le(p + 8);
        s.min_lat = read_u16_le(p + 12);
        s.max_lat = read_u16_le(p + 14);
        s.min_ii = read_u16_le(p + 16);
        s.max_ii = read_u16_le(p + 18);
        s.total_busy = read_u64_le(p + 20);
        s.total_idle = read_u64_le(p + 28);
        s.clip_l = read_u32_le(p + 36);
        s.clip_r = read_u32_le(p + 40);
        s.out_crc32 = read_u32_le(p + 44);
        return s;
    }

private:
    void poll_tx() {
        const uint8_t tx = dut_->uart_tx;
        if (!rx_active_) {
            if (tx == 0) {
                rx_active_ = true;
                rx_cnt_ = 0;
                rx_bit_idx_ = 0;
                rx_shift_ = 0;
            }
        } else {
            ++rx_cnt_;
            if (rx_bit_idx_ == 0) {
                if (rx_cnt_ == (kBitTicks / 2U)) {
                    rx_bit_idx_ = 1;
                    rx_cnt_ = 0;
                }
            } else if (rx_cnt_ == kBitTicks) {
                rx_cnt_ = 0;
                if (rx_bit_idx_ <= 8) {
                    rx_shift_ |= static_cast<uint8_t>((tx & 1U) << (rx_bit_idx_ - 1));
                    ++rx_bit_idx_;
                } else {
                    rx_.push_back(rx_shift_);
                    rx_active_ = false;
                }
            }
        }
    }

    Vtangdeck_phase3c_stress_top* dut_;
    bool rx_active_ = false;
    uint32_t rx_cnt_ = 0;
    uint32_t rx_bit_idx_ = 0;
    uint8_t rx_shift_ = 0;
    std::vector<uint8_t> rx_;
};

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    if (argc >= 3 && std::strcmp(argv[1], "--golden-frames") == 0) {
        const uint32_t n = static_cast<uint32_t>(std::strtoul(argv[2], nullptr, 10));
        const GoldenResult g = run_golden(n);
        std::cout << "GOLDEN_FRAMES=" << n
                  << " GOLDEN_CRC32=0x" << std::hex << std::uppercase << g.crc32 << std::dec
                  << " GOLDEN_CLIP_L=" << g.clip_l
                  << " GOLDEN_CLIP_R=" << g.clip_r << "\n";
        return 0;
    }

    TopSim sim;
    uint8_t seq = 1;

    // 1. PING
    Resp ping = sim.transact(build_pkt(0x01, seq++, {}));
    if (ping.cmd != 0x81 || ping.pay.size() != 8 ||
        ping.pay[0] != 'T' || ping.pay[1] != 'D' || ping.pay[2] != '3' || ping.pay[3] != 'C' ||
        ping.pay[4] != kProtoVer || ping.pay[5] != 72 || read_u16_le(ping.pay.data() + 6) != 1500) {
        std::cerr << "[FAIL] PING mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Test 1: PING OK (TD3C, ver=3, clk=72MHz, budget=1500)\n";

    // 2. 4,800-frame (0.1 s @ 48 kHz) paced deterministic soak + CRC-32 digest check
    const uint32_t kPacedFrames = 4800U;
    const GoldenResult g4800 = run_golden(kPacedFrames);
    std::vector<uint8_t> start_pay;
    push_u32_le(start_pay, kPacedFrames);
    start_pay.push_back(0x00U); // paced mode
    Resp start_r = sim.transact(build_pkt(0x02, seq++, start_pay));
    if (start_r.cmd != 0x82) {
        std::cerr << "[FAIL] START_RUN rejected\n";
        return 1;
    }

    // Advance slightly beyond 4,800 * 1,500 = 7,200,000 cycles
    sim.step_cycles(static_cast<uint64_t>(kPacedFrames) * 1500ULL + 5000ULL);
    StatusSnap st = sim.poll_status(seq++);
    if ((st.flags & 0x02U) == 0U || (st.flags & 0x01U) != 0U) {
        std::cerr << "[FAIL] Paced run not done cleanly flags=" << static_cast<int>(st.flags) << "\n";
        return 1;
    }
    if (st.frame_count != kPacedFrames || st.missed_deadlines != 0 || st.uart_err_cnt != 0 ||
        st.min_ii != 1500 || st.max_ii != 1500 ||
        st.clip_l != g4800.clip_l || st.clip_r != g4800.clip_r || st.out_crc32 != g4800.crc32) {
        std::cerr << "[FAIL] 4800-frame digest/perf mismatch:"
                  << " frames=" << st.frame_count << "/" << kPacedFrames
                  << " missed=" << st.missed_deadlines
                  << " ii=[" << st.min_ii << "," << st.max_ii << "]"
                  << " clips=(" << st.clip_l << "," << st.clip_r << ")/(" << g4800.clip_l << "," << g4800.clip_r << ")"
                  << " crc=0x" << std::hex << st.out_crc32 << "/0x" << g4800.crc32 << std::dec << "\n";
        return 1;
    }
    const double busy_pct = 100.0 * static_cast<double>(st.total_busy) /
                            static_cast<double>(st.total_busy + st.total_idle);
    std::cout << "[PASS] Test 2: 4,800-frame paced 48kHz run OK (lat=[" << st.min_lat << "," << st.max_lat
              << "] ii=[" << st.min_ii << "," << st.max_ii << "] busy=" << busy_pct
              << "% clips=(" << st.clip_l << "," << st.clip_r << ") crc32=0x"
              << std::hex << std::uppercase << st.out_crc32 << std::dec << " MATCH)\n";

    // 3. 128-frame continuous full-rate burst test
    const uint32_t kBurstFrames = 128U;
    const GoldenResult g128 = run_golden(kBurstFrames);
    std::vector<uint8_t> burst_pay;
    push_u32_le(burst_pay, kBurstFrames);
    burst_pay.push_back(0x01U); // burst mode
    sim.transact(build_pkt(0x02, seq++, burst_pay));
    sim.step_cycles(80000ULL);
    StatusSnap sb = sim.poll_status(seq++);
    if ((sb.flags & 0x02U) == 0U || sb.frame_count != kBurstFrames || sb.missed_deadlines != 0 ||
        sb.out_crc32 != g128.crc32 || sb.clip_l != g128.clip_l || sb.clip_r != g128.clip_r) {
        std::cerr << "[FAIL] Burst run mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Test 3: 128-frame continuous burst OK (lat=[" << sb.min_lat << "," << sb.max_lat
              << "] ii=[" << sb.min_ii << "," << sb.max_ii << "] crc32=0x"
              << std::hex << std::uppercase << sb.out_crc32 << std::dec << " MATCH)\n";

    std::cout << "ALL PHASE 3C VERILATOR CO-SIMULATION GATES PASSED.\n";
    return 0;
}
