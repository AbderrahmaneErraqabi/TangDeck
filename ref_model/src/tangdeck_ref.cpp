#include "tangdeck_ref/mixer_core.hpp"
#include "tangdeck_ref/fixed_point.hpp"
#include "xfade_lut_data.hpp"

#include <algorithm>

namespace tangdeck::ref {

uint16_t ParamSmoother::step() noexcept {
    const int32_t diff = static_cast<int32_t>(target_) - static_cast<int32_t>(cur_);
    int32_t delta = 0;
    if (diff > 0) {
        const int32_t mag = diff >> shift_k_;
        delta = (mag == 0) ? 1 : mag;
    } else if (diff < 0) {
        const int32_t mag = (-diff) >> shift_k_;
        delta = (mag == 0) ? -1 : -mag;
    }
    cur_ = static_cast<uint16_t>(static_cast<int32_t>(cur_) + delta);
    return cur_;
}

XfadeGains eval_xfade_lut(uint16_t pos_uq0_16, bool linear) noexcept {
    if (pos_uq0_16 == 0xFFFFU) {
        return XfadeGains{0U, 32768U};
    }
    if (linear) {
        const uint32_t gb = rne_shift_u32(static_cast<uint32_t>(pos_uq0_16), 1U);
        const uint32_t ga = 32768U - gb;
        return XfadeGains{
            static_cast<uint16_t>(ga),
            static_cast<uint16_t>(gb),
        };
    }
    const uint32_t idx = static_cast<uint32_t>(pos_uq0_16) >> 8U;
    const int32_t frac = static_cast<int32_t>(pos_uq0_16 & 0xFFU);

    const int32_t a0 = static_cast<int32_t>(kXfadeLutA[idx]);
    const int32_t a1 = static_cast<int32_t>(kXfadeLutA[idx + 1U]);
    const int32_t b0 = static_cast<int32_t>(kXfadeLutB[idx]);
    const int32_t b1 = static_cast<int32_t>(kXfadeLutB[idx + 1U]);

    const int32_t da = rne_shift_s32((a1 - a0) * frac, 8U);
    const int32_t db = rne_shift_s32((b1 - b0) * frac, 8U);

    return XfadeGains{
        static_cast<uint16_t>(a0 + da),
        static_cast<uint16_t>(b0 + db),
    };
}

MixerCore::MixerCore(unsigned smoother_shift_k) noexcept
    : sm_gain_a_(0x8000, smoother_shift_k),
      sm_gain_b_(0x8000, smoother_shift_k),
      sm_master_(0x8000, smoother_shift_k),
      sm_xfade_(0x8000, smoother_shift_k) {}

void MixerCore::reset(const MixerControls& init) noexcept {
    sm_gain_a_.reset(init.gain_a);
    sm_gain_b_.reset(init.gain_b);
    sm_master_.reset(init.master_gain);
    sm_xfade_.reset(init.xfade_pos);
    xfade_linear_ = init.xfade_linear;
    clip_count_l_ = 0;
    clip_count_r_ = 0;
}

void MixerCore::set_controls(const MixerControls& ctrl, bool snap) noexcept {
    xfade_linear_ = ctrl.xfade_linear;
    if (snap) {
        sm_gain_a_.snap(ctrl.gain_a);
        sm_gain_b_.snap(ctrl.gain_b);
        sm_master_.snap(ctrl.master_gain);
        sm_xfade_.snap(ctrl.xfade_pos);
    } else {
        sm_gain_a_.set_target(ctrl.gain_a);
        sm_gain_b_.set_target(ctrl.gain_b);
        sm_master_.set_target(ctrl.master_gain);
        sm_xfade_.set_target(ctrl.xfade_pos);
    }
}

void MixerCore::set_smoother_shift(unsigned k) noexcept {
    sm_gain_a_.set_shift_k(k);
    sm_gain_b_.set_shift_k(k);
    sm_master_.set_shift_k(k);
    sm_xfade_.set_shift_k(k);
}

MixerControls MixerCore::smoothed_controls() const noexcept {
    return MixerControls{
        sm_gain_a_.value(),
        sm_gain_b_.value(),
        sm_master_.value(),
        sm_xfade_.value(),
        xfade_linear_,
    };
}

namespace {

inline int16_t process_mono_channel(
    int16_t a_q15,
    int16_t b_q15,
    uint16_t eff_a_uq15,
    uint16_t eff_b_uq15,
    uint16_t master_uq15,
    int32_t& out_q23,
    bool& clip_out
) noexcept {
    const int64_t a_q23 = static_cast<int64_t>(q15_to_q23(a_q15));
    const int64_t b_q23 = static_cast<int64_t>(q15_to_q23(b_q15));

    // Q1.23 * UQ1.15 -> Q10.38 sum (full headroom before master gain)
    const int64_t sum_q10_38 = a_q23 * static_cast<int64_t>(eff_a_uq15)
                             + b_q23 * static_cast<int64_t>(eff_b_uq15);
    const int64_t sum_q10_23 = rne_shift_s64(sum_q10_38, 15U);

    // Master stage: Q10.23 * UQ1.15 -> Q10.38 -> RNE >> 15 -> sat Q1.23 -> RNE >> 8 -> sat Q1.15
    const int64_t master_q10_38 = sum_q10_23 * static_cast<int64_t>(master_uq15);
    bool clip23 = false;
    bool clip15 = false;
    out_q23 = sat_q23(rne_shift_s64(master_q10_38, 15U), clip23);
    const int16_t out_q15 = q23_to_q15(out_q23, clip15);
    clip_out = clip23 || clip15;
    return out_q15;
}

}  // namespace

MixerOutput MixerCore::process_sample(StereoQ15 deck_a, StereoQ15 deck_b, bool snap_smoothers) noexcept {
    const uint16_t s_gain_a = snap_smoothers ? sm_gain_a_.value() : sm_gain_a_.step();
    const uint16_t s_gain_b = snap_smoothers ? sm_gain_b_.value() : sm_gain_b_.step();
    const uint16_t s_master = snap_smoothers ? sm_master_.value() : sm_master_.step();
    const uint16_t s_xfade  = snap_smoothers ? sm_xfade_.value()  : sm_xfade_.step();

    const XfadeGains xg = eval_xfade_lut(s_xfade, xfade_linear_);
    const uint32_t eff_a = std::min<uint32_t>(
        65535U, rne_shift_u32(static_cast<uint32_t>(s_gain_a) * static_cast<uint32_t>(xg.gain_a), 15U));
    const uint32_t eff_b = std::min<uint32_t>(
        65535U, rne_shift_u32(static_cast<uint32_t>(s_gain_b) * static_cast<uint32_t>(xg.gain_b), 15U));

    MixerOutput out{};
    out.master_q15.l = process_mono_channel(
        deck_a.l, deck_b.l, static_cast<uint16_t>(eff_a), static_cast<uint16_t>(eff_b), s_master,
        out.master_l_q23, out.clip_l);
    out.master_q15.r = process_mono_channel(
        deck_a.r, deck_b.r, static_cast<uint16_t>(eff_a), static_cast<uint16_t>(eff_b), s_master,
        out.master_r_q23, out.clip_r);

    if (out.clip_l) {
        ++clip_count_l_;
    }
    if (out.clip_r) {
        ++clip_count_r_;
    }
    return out;
}

}  // namespace tangdeck::ref
