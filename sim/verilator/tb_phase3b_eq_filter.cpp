#include "Vphase3b_core_wrap.h"
#include "verilated.h"

#include "tangdeck_ref/dj_eq_filter.hpp"

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <iostream>
#include <random>

using namespace tangdeck::ref;

double sc_time_stamp() { return 0.0; }

namespace {

struct ExpectedFrame {
    int16_t l;
    int16_t r;
    bool cl;
    bool cr;
};

class CoreSim {
public:
    CoreSim() : dut_(new Vphase3b_core_wrap), ref_(6) {
        reset();
    }

    ~CoreSim() {
        dut_->final();
        delete dut_;
    }

    void reset(
        const DeckDspControls& ca = DeckDspControls{},
        const DeckDspControls& cb = DeckDspControls{},
        const MixerControls& cm = MixerControls{}
    ) {
        exp_q_.clear();
        ref_.reset(ca, cb, cm);
        dut_->clk = 0;
        dut_->rst_n = 0;
        dut_->in_valid = 0;
        dut_->snap_smoothers = 0;
        dut_->ctrl_snap_now = 0;
        dut_->clear_states = 0;
        dut_->out_ready = 1;
        apply_ctrls(ca, cb, cm);
        for (int i = 0; i < 4; ++i) tick();
        dut_->rst_n = 1;
        // Wait for 32-cycle ST_CLEAR
        for (int i = 0; i < 40; ++i) tick();
        // Snap smoothers to initial reset values
        dut_->ctrl_snap_now = 1;
        tick();
        dut_->ctrl_snap_now = 0;
        rtl_clip_l_ = 0;
        rtl_clip_r_ = 0;
        checked_ = 0;
        max_err_ = 0;
    }

    void process_frame(
        StereoQ15 da,
        StereoQ15 db,
        const DeckDspControls& ca,
        const DeckDspControls& cb,
        const MixerControls& cm,
        bool snap,
        int backpressure_pct = 0
    ) {
        dut_->snap_smoothers = snap ? 1 : 0;
        dut_->deck_a_l_q15 = static_cast<uint16_t>(da.l);
        dut_->deck_a_r_q15 = static_cast<uint16_t>(da.r);
        dut_->deck_b_l_q15 = static_cast<uint16_t>(db.l);
        dut_->deck_b_r_q15 = static_cast<uint16_t>(db.r);
        apply_ctrls(ca, cb, cm);

        while (true) {
            dut_->in_valid = 1;
            dut_->out_ready = ((rng_() % 100U) >= static_cast<uint32_t>(backpressure_pct)) ? 1 : 0;
            dut_->eval();
            const bool acc = (dut_->in_ready != 0);
            check_emit();
            tick_edge();
            if (acc) {
                ref_.set_deck_a(ca, snap);
                ref_.set_deck_b(cb, snap);
                ref_.set_mixer(cm, snap);
                const MixerOutput y = ref_.process_sample(da, db, snap);
                exp_q_.push_back(ExpectedFrame{y.master_q15.l, y.master_q15.r, y.clip_l, y.clip_r});
                dut_->in_valid = 0;
                break;
            }
        }
    }

    void drain(int backpressure_pct = 0) {
        dut_->in_valid = 0;
        int guard = 0;
        while (!exp_q_.empty() && guard < 5000) {
            dut_->out_ready = ((rng_() % 100U) >= static_cast<uint32_t>(backpressure_pct)) ? 1 : 0;
            dut_->eval();
            check_emit();
            tick_edge();
            ++guard;
        }
        if (!exp_q_.empty()) {
            std::cerr << "[FAIL] Drain timeout with " << exp_q_.size() << " remaining frames\n";
            std::exit(1);
        }
        if (rtl_clip_l_ != ref_.clip_count_l() || rtl_clip_r_ != ref_.clip_count_r()) {
            std::cerr << "[FAIL] Clip mismatch L=" << rtl_clip_l_ << "/" << ref_.clip_count_l()
                      << " R=" << rtl_clip_r_ << "/" << ref_.clip_count_r() << "\n";
            std::exit(1);
        }
    }

    uint64_t checked() const { return checked_; }
    int64_t max_err() const { return max_err_; }
    uint64_t clip_l() const { return rtl_clip_l_; }
    uint64_t clip_r() const { return rtl_clip_r_; }

private:
    void apply_ctrls(const DeckDspControls& ca, const DeckDspControls& cb, const MixerControls& cm) {
        dut_->a_eq_low_uq15 = ca.eq_low;
        dut_->a_eq_mid_uq15 = ca.eq_mid;
        dut_->a_eq_high_uq15 = ca.eq_high;
        dut_->a_filter_pos = ca.filter_pos & 0x3FU;
        dut_->a_filter_res = ca.filter_res & 0x03U;
        dut_->a_bass_kill = ca.bass_kill ? 1 : 0;
        dut_->a_eq_bypass = ca.eq_bypass ? 1 : 0;

        dut_->b_eq_low_uq15 = cb.eq_low;
        dut_->b_eq_mid_uq15 = cb.eq_mid;
        dut_->b_eq_high_uq15 = cb.eq_high;
        dut_->b_filter_pos = cb.filter_pos & 0x3FU;
        dut_->b_filter_res = cb.filter_res & 0x03U;
        dut_->b_bass_kill = cb.bass_kill ? 1 : 0;
        dut_->b_eq_bypass = cb.eq_bypass ? 1 : 0;

        dut_->ctrl_gain_a_uq15 = cm.gain_a;
        dut_->ctrl_gain_b_uq15 = cm.gain_b;
        dut_->ctrl_master_uq15 = cm.master_gain;
        dut_->ctrl_xfade_uq0_16 = cm.xfade_pos;
        dut_->ctrl_xfade_linear = cm.xfade_linear ? 1 : 0;
    }

    void check_emit() {
        if ((dut_->out_valid != 0) && (dut_->out_ready != 0)) {
            if (exp_q_.empty()) {
                std::cerr << "[FAIL] Unexpected out_valid\n";
                std::exit(1);
            }
            const auto exp = exp_q_.front();
            exp_q_.pop_front();
            const int16_t gl = static_cast<int16_t>(dut_->master_l_q15);
            const int16_t gr = static_cast<int16_t>(dut_->master_r_q15);
            const bool gcl = (dut_->clip_l != 0);
            const bool gcr = (dut_->clip_r != 0);
            if (gcl) ++rtl_clip_l_;
            if (gcr) ++rtl_clip_r_;
            const int64_t el = std::abs(static_cast<int64_t>(gl) - exp.l);
            const int64_t er = std::abs(static_cast<int64_t>(gr) - exp.r);
            max_err_ = std::max<int64_t>(max_err_, std::max(el, er));
            if (el != 0 || er != 0 || gcl != exp.cl || gcr != exp.cr) {
                std::cerr << "[FAIL] Mismatch at frame=" << checked_
                          << " got=(" << gl << "," << gr << ",c=" << gcl << "," << gcr << ")"
                          << " exp=(" << exp.l << "," << exp.r << ",c=" << exp.cl << "," << exp.cr << ")\n";
                std::exit(1);
            }
            ++checked_;
        }
    }

    void tick_edge() {
        dut_->clk = 1;
        dut_->eval();
        dut_->clk = 0;
        dut_->eval();
    }

    void tick() {
        dut_->eval();
        tick_edge();
    }

    Vphase3b_core_wrap* dut_;
    Phase3bPipeline ref_;
    std::deque<ExpectedFrame> exp_q_;
    std::mt19937 rng_{0x3B001U};
    uint64_t rtl_clip_l_ = 0;
    uint64_t rtl_clip_r_ = 0;
    uint64_t checked_ = 0;
    int64_t max_err_ = 0;
};

}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    CoreSim sim;
    std::mt19937 rng(0xB3002U);
    std::uniform_int_distribution<int> d_pcm(-32768, 32767);
    std::uniform_int_distribution<uint32_t> d_u16(0, 65535);

    // 20,000-frame comprehensive sweep: flat unity, Bass Kill, EQ boost/cut, LPF/HPF Q=0..3, overdrive, backpressure
    const DeckDspControls init_a{0x8000, 0x8000, 0x8000, 32, 0, false, false};
    const DeckDspControls init_b{0x8000, 0x8000, 0x8000, 32, 0, false, false};
    const MixerControls init_m{0x8000, 0x8000, 0x8000, 0x8000, false};
    sim.reset(init_a, init_b, init_m);

    for (int f = 0; f < 20000; ++f) {
        DeckDspControls ca = init_a;
        DeckDspControls cb = init_b;
        MixerControls cm = init_m;
        bool snap = false;
        int bp = 0;

        if (f < 2000) {
            // Flat unity + impulse
            snap = true;
        } else if (f < 5000) {
            // Bass Kill + EQ boost/cut + smoothers active
            ca = DeckDspControls{0xC000, 0x4000, 0xFFFF, static_cast<uint8_t>((f / 64) % 64), static_cast<uint8_t>((f / 500) % 4), (f % 300) < 150, false};
            cb = DeckDspControls{0xFFFF, 0x0000, 0x6000, static_cast<uint8_t>(63 - ((f / 64) % 64)), static_cast<uint8_t>((f / 400) % 4), false, (f % 500) < 100};
            cm.xfade_pos = static_cast<uint16_t>((f * 13) & 0xFFFF);
        } else if (f < 7000) {
            // Deliberate overdrive saturation + Q=4.0 resonant peak
            ca = DeckDspControls{0xFFFF, 0xFFFF, 0xFFFF, 15, 3, false, false};
            cb = DeckDspControls{0xFFFF, 0xFFFF, 0xFFFF, 48, 3, false, false};
            cm = MixerControls{0xFFFF, 0xFFFF, 0xFFFF, 0x8000, false};
            snap = true;
        } else {
            // 13,000 frames randomized fuzz + 50% out_ready backpressure
            ca = DeckDspControls{
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint8_t>(d_u16(rng) & 0x3F),
                static_cast<uint8_t>(d_u16(rng) & 0x03),
                (d_u16(rng) & 1) != 0,
                (d_u16(rng) & 2) != 0,
            };
            cb = DeckDspControls{
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint8_t>(d_u16(rng) & 0x3F),
                static_cast<uint8_t>(d_u16(rng) & 0x03),
                (d_u16(rng) & 1) != 0,
                (d_u16(rng) & 2) != 0,
            };
            cm = MixerControls{
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                static_cast<uint16_t>(d_u16(rng)),
                (d_u16(rng) & 1) != 0,
            };
            snap = (f % 23 == 0);
            bp = 50;
        }

        const StereoQ15 da{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
        const StereoQ15 db{static_cast<int16_t>(d_pcm(rng)), static_cast<int16_t>(d_pcm(rng))};
        sim.process_frame(da, db, ca, cb, cm, snap, bp);
    }
    sim.drain(50);

    std::cout << "[PASS] Phase 3B Core Co-Sim: frames=" << sim.checked()
              << " max_abs_err=" << sim.max_err() << " LSB"
              << " clips=(" << sim.clip_l() << "," << sim.clip_r() << ")\n";
    return 0;
}
