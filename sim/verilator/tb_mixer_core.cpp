#include "Vmixer_core.h"
#include "verilated.h"

#include "tangdeck_ref/mixer_core.hpp"

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <iostream>
#include <random>
#include <tuple>
#include <vector>

using namespace tangdeck::ref;

double sc_time_stamp() { return 0.0; }

namespace {

struct ExpectedFrame {
    int16_t l_q15;
    int16_t r_q15;
    int32_t l_q23;
    int32_t r_q23;
    bool clip_l;
    bool clip_r;
};

int32_t sign_ext24(uint32_t v) {
    v &= 0xFFFFFFU;
    if (v & 0x800000U) {
        return static_cast<int32_t>(v | 0xFF000000U);
    }
    return static_cast<int32_t>(v);
}

class SimHarness {
public:
    SimHarness() : dut_(new Vmixer_core), ref_(6) {
        reset();
    }

    ~SimHarness() {
        dut_->final();
        delete dut_;
    }

    void reset() {
        exp_q_.clear();
        ref_.reset(MixerControls{0x8000, 0x8000, 0x8000, 0x8000, false});
        dut_->clk = 0;
        dut_->rst_n = 0;
        dut_->in_valid = 0;
        dut_->snap_smoothers = 0;
        dut_->ctrl_snap_now = 0;
        dut_->deck_a_l_q15 = 0;
        dut_->deck_a_r_q15 = 0;
        dut_->deck_b_l_q15 = 0;
        dut_->deck_b_r_q15 = 0;
        dut_->ctrl_gain_a_uq15 = 0x8000;
        dut_->ctrl_gain_b_uq15 = 0x8000;
        dut_->ctrl_master_uq15 = 0x8000;
        dut_->ctrl_xfade_uq0_16 = 0x8000;
        dut_->ctrl_xfade_linear = 0;
        dut_->out_ready = 1;
        for (int i = 0; i < 4; ++i) {
            dut_->clk = 0;
            dut_->eval();
            dut_->clk = 1;
            dut_->eval();
        }
        dut_->clk = 0;
        dut_->rst_n = 1;
        dut_->eval();
        rtl_clip_l_ = 0;
        rtl_clip_r_ = 0;
        checked_frames_ = 0;
        max_abs_err_q15_ = 0;
        max_abs_err_q23_ = 0;
    }

    bool step(
        bool in_valid,
        bool out_ready,
        bool snap,
        StereoQ15 da,
        StereoQ15 db,
        const MixerControls& ctrl
    ) {
        dut_->clk = 0;
        dut_->in_valid = in_valid ? 1 : 0;
        dut_->out_ready = out_ready ? 1 : 0;
        dut_->snap_smoothers = snap ? 1 : 0;
        dut_->deck_a_l_q15 = static_cast<uint16_t>(da.l);
        dut_->deck_a_r_q15 = static_cast<uint16_t>(da.r);
        dut_->deck_b_l_q15 = static_cast<uint16_t>(db.l);
        dut_->deck_b_r_q15 = static_cast<uint16_t>(db.r);
        dut_->ctrl_gain_a_uq15 = ctrl.gain_a;
        dut_->ctrl_gain_b_uq15 = ctrl.gain_b;
        dut_->ctrl_master_uq15 = ctrl.master_gain;
        dut_->ctrl_xfade_uq0_16 = ctrl.xfade_pos;
        dut_->ctrl_xfade_linear = ctrl.xfade_linear ? 1 : 0;
        dut_->eval();

        const bool accept = (dut_->in_valid != 0) && (dut_->in_ready != 0);
        const bool emit = (dut_->out_valid != 0) && (dut_->out_ready != 0);

        if (accept) {
            ref_.set_controls(ctrl, snap);
            const MixerOutput y = ref_.process_sample(da, db, snap);
            exp_q_.push_back(ExpectedFrame{
                y.master_q15.l,
                y.master_q15.r,
                y.master_l_q23,
                y.master_r_q23,
                y.clip_l,
                y.clip_r,
            });
        }

        if (emit) {
            if (exp_q_.empty()) {
                std::cerr << "[FAIL] RTL emitted unexpected frame!\n";
                std::exit(1);
            }
            const ExpectedFrame exp = exp_q_.front();
            exp_q_.pop_front();

            const int16_t got_l15 = static_cast<int16_t>(dut_->master_l_q15);
            const int16_t got_r15 = static_cast<int16_t>(dut_->master_r_q15);
            const int32_t got_l23 = sign_ext24(dut_->master_l_q23);
            const int32_t got_r23 = sign_ext24(dut_->master_r_q23);
            const bool got_cl = (dut_->clip_l != 0);
            const bool got_cr = (dut_->clip_r != 0);

            if (got_cl) ++rtl_clip_l_;
            if (got_cr) ++rtl_clip_r_;

            const int64_t err_l15 = std::abs(static_cast<int64_t>(got_l15) - static_cast<int64_t>(exp.l_q15));
            const int64_t err_r15 = std::abs(static_cast<int64_t>(got_r15) - static_cast<int64_t>(exp.r_q15));
            const int64_t err_l23 = std::abs(static_cast<int64_t>(got_l23) - static_cast<int64_t>(exp.l_q23));
            const int64_t err_r23 = std::abs(static_cast<int64_t>(got_r23) - static_cast<int64_t>(exp.r_q23));

            max_abs_err_q15_ = std::max<int64_t>(max_abs_err_q15_, std::max(err_l15, err_r15));
            max_abs_err_q23_ = std::max<int64_t>(max_abs_err_q23_, std::max(err_l23, err_r23));

            if (err_l15 != 0 || err_r15 != 0 || err_l23 != 0 || err_r23 != 0 ||
                got_cl != exp.clip_l || got_cr != exp.clip_r) {
                std::cerr << "[FAIL] Frame mismatch at checked_frame=" << checked_frames_
                          << " L15 got=" << got_l15 << " exp=" << exp.l_q15
                          << " R15 got=" << got_r15 << " exp=" << exp.r_q15
                          << " L23 got=" << got_l23 << " exp=" << exp.l_q23
                          << " R23 got=" << got_r23 << " exp=" << exp.r_q23
                          << " clip=(" << got_cl << "," << got_cr << ") exp=("
                          << exp.clip_l << "," << exp.clip_r << ")\n";
                std::exit(1);
            }
            ++checked_frames_;
        }

        dut_->clk = 1;
        dut_->eval();
        dut_->clk = 0;
        dut_->eval();
        return accept;
    }

    void drain(uint64_t expected_total) {
        MixerControls idle_ctrl{};
        int guard = 0;
        while (checked_frames_ < expected_total && guard < 1000) {
            step(false, true, false, StereoQ15{0, 0}, StereoQ15{0, 0}, idle_ctrl);
            ++guard;
        }
        if (checked_frames_ != expected_total || !exp_q_.empty()) {
            std::cerr << "[FAIL] Drain mismatch: checked=" << checked_frames_
                      << " expected=" << expected_total << " rem_q=" << exp_q_.size() << "\n";
            std::exit(1);
        }
        if (rtl_clip_l_ != ref_.clip_count_l() || rtl_clip_r_ != ref_.clip_count_r()) {
            std::cerr << "[FAIL] Clip count mismatch L=(" << rtl_clip_l_ << "/" << ref_.clip_count_l()
                      << ") R=(" << rtl_clip_r_ << "/" << ref_.clip_count_r() << ")\n";
            std::exit(1);
        }
    }

    uint64_t checked_frames() const { return checked_frames_; }
    uint64_t rtl_clip_l() const { return rtl_clip_l_; }
    uint64_t rtl_clip_r() const { return rtl_clip_r_; }
    int64_t max_err_q15() const { return max_abs_err_q15_; }
    int64_t max_err_q23() const { return max_abs_err_q23_; }
    bool ready_to_accept() const { return dut_->in_ready != 0; }

private:
    Vmixer_core* dut_;
    MixerCore ref_;
    std::deque<ExpectedFrame> exp_q_;
    uint64_t rtl_clip_l_ = 0;
    uint64_t rtl_clip_r_ = 0;
    uint64_t checked_frames_ = 0;
    int64_t max_abs_err_q15_ = 0;
    int64_t max_abs_err_q23_ = 0;
};

void run_suite_a(SimHarness& sim) {
    sim.reset();
    const std::vector<std::tuple<StereoQ15, StereoQ15, MixerControls>> vectors = {
        // Boundary & saturation
        {StereoQ15{32767, -32768}, StereoQ15{32767, -32768}, MixerControls{0x8000, 0x8000, 0x8000, 0x8000, false}},
        {StereoQ15{32767, -32768}, StereoQ15{32767, -32768}, MixerControls{0x8000, 0x8000, 0x4000, 0x8000, false}},
        {StereoQ15{32767, -32768}, StereoQ15{-32768, 32767}, MixerControls{0xFFFF, 0xFFFF, 0xFFFF, 0x8000, false}},
        // Stage 1 & Stage 4 half-LSB tie cases (odd/even audio with odd/even gains)
        {StereoQ15{1, -1}, StereoQ15{3, -3}, MixerControls{0x8001, 0x8001, 0x8001, 0x0001, false}},
        {StereoQ15{1, -1}, StereoQ15{3, -3}, MixerControls{0x8001, 0x8001, 0x8001, 0x0001, true}},
        {StereoQ15{128, -128}, StereoQ15{384, -384}, MixerControls{0x4000, 0x4000, 0x8000, 0x8000, true}},
        {StereoQ15{129, -129}, StereoQ15{255, -255}, MixerControls{0x8000, 0x8000, 0xFFFF, 0xFFFF, false}},
        {StereoQ15{129, -129}, StereoQ15{255, -255}, MixerControls{0x8000, 0x8000, 0xFFFF, 0xFFFF, true}},
        {StereoQ15{0, 0}, StereoQ15{0, 0}, MixerControls{0x0000, 0x0000, 0x0000, 0x0000, false}},
    };

    for (const auto& [da, db, ctrl] : vectors) {
        sim.step(true, true, true, da, db, ctrl);
    }
    sim.drain(vectors.size());
    std::cout << "[PASS] Suite A (Directed boundaries & RNE ties): frames=" << sim.checked_frames()
              << " max_err_q15=" << sim.max_err_q15() << " max_err_q23=" << sim.max_err_q23() << "\n";
}

void run_suite_b(SimHarness& sim) {
    sim.reset();
    struct Delta { uint16_t a; uint16_t b; };
    const Delta deltas[] = {{1000, 1001}, {1000, 1005}, {1000, 2000}, {0, 65535}};
    uint64_t total = 0;
    for (const auto& d : deltas) {
        // Up
        sim.step(true, true, true, StereoQ15{12345, -12345}, StereoQ15{5432, -5432},
                 MixerControls{d.a, d.a, d.a, d.a, false});
        ++total;
        for (int i = 0; i < 600; ++i) {
            sim.step(true, true, false, StereoQ15{12345, -12345}, StereoQ15{5432, -5432},
                     MixerControls{d.b, d.b, d.b, d.b, false});
            ++total;
        }
        // Down
        for (int i = 0; i < 600; ++i) {
            sim.step(true, true, false, StereoQ15{-7777, 7777}, StereoQ15{3333, -3333},
                     MixerControls{d.a, d.a, d.a, d.a, false});
            ++total;
        }
    }
    sim.drain(total);
    std::cout << "[PASS] Suite B (Smoother exact convergence 1/5/1000/65535 up+down): frames="
              << sim.checked_frames() << " max_err_q15=" << sim.max_err_q15()
              << " max_err_q23=" << sim.max_err_q23() << "\n";
}

void run_suite_c(SimHarness& sim) {
    sim.reset();
    std::mt19937 rng(0x20261212U);
    std::uniform_int_distribution<int> d_pcm(-32768, 32767);
    std::uniform_int_distribution<uint32_t> d_u16(0, 65535);
    std::uniform_int_distribution<int> d_pct(0, 99);

    const int stall_rates[] = {0, 25, 50, 75, 85};
    const uint64_t total_frames = 20000;
    uint64_t accepted = 0;

    StereoQ15 hold_da{};
    StereoQ15 hold_db{};
    MixerControls hold_ctrl{};
    bool holding = false;

    while (accepted < total_frames) {
        const int stage_idx = static_cast<int>((accepted * 5ULL) / total_frames);
        const int stall_pct = stall_rates[stage_idx];

        if (!holding) {
            hold_da = StereoQ15{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
            hold_db = StereoQ15{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
            hold_ctrl = MixerControls{
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                (d_pct(rng) & 1) != 0,
            };
            holding = true;
        }

        const bool in_valid = (d_pct(rng) >= stall_pct);
        const bool out_ready = (d_pct(rng) >= stall_pct);
        const bool snap = (d_pct(rng) < 10);

        if (sim.step(in_valid, out_ready, snap, hold_da, hold_db, hold_ctrl)) {
            ++accepted;
            holding = false;
        }
    }

    sim.drain(total_frames);
    std::cout << "[PASS] Suite C (20,000-frame backpressure stress 0%-85% stalls): frames="
              << sim.checked_frames() << " max_err_q15=" << sim.max_err_q15()
              << " max_err_q23=" << sim.max_err_q23() << "\n";
}

void run_suite_d(SimHarness& sim) {
    sim.reset();
    std::mt19937 rng(0xCAFEBABEU);
    std::uniform_int_distribution<int> d_pcm(-32768, 32767);
    std::uniform_int_distribution<uint32_t> d_u16(0, 65535);
    std::uniform_int_distribution<int> d_bit(0, 1);

    const uint64_t total_frames = 60000;
    for (uint64_t f = 0; f < total_frames; ++f) {
        const StereoQ15 da{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
        const StereoQ15 db{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
        const MixerControls ctrl{
            static_cast<uint16_t>(d_u16(rng)),
            static_cast<uint16_t>(d_u16(rng)),
            static_cast<uint16_t>(d_u16(rng)),
            static_cast<uint16_t>(d_u16(rng)),
            d_bit(rng) != 0,
        };
        const bool snap = (f % 17ULL) == 0ULL;
        sim.step(true, true, snap, da, db, ctrl);
    }

    sim.drain(total_frames);
    std::cout << "[PASS] Suite D (60,000-frame Monte Carlo fuzz): frames=" << sim.checked_frames()
              << " clips=(" << sim.rtl_clip_l() << "," << sim.rtl_clip_r() << ")"
              << " max_err_q15=" << sim.max_err_q15()
              << " max_err_q23=" << sim.max_err_q23() << "\n";
}

}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    SimHarness sim;
    run_suite_a(sim);
    run_suite_b(sim);
    run_suite_c(sim);
    run_suite_d(sim);
    std::cout << "ALL PHASE 1 VERILATOR RTL-VS-CPP20 SUITES PASSED (0 LSB ERROR).\n";
    return 0;
}
