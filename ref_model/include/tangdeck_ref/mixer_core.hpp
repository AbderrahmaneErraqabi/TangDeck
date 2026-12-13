#pragma once

#include <cstdint>

#include "tangdeck_ref/param_smoother.hpp"
#include "tangdeck_ref/xfade_lut.hpp"

namespace tangdeck::ref {

struct StereoQ15 {
    int16_t l = 0;
    int16_t r = 0;
};

struct MixerControls {
    uint16_t gain_a = 0x8000;       // UQ1.15 (0x8000 = 1.0)
    uint16_t gain_b = 0x8000;       // UQ1.15
    uint16_t master_gain = 0x8000;  // UQ1.15
    uint16_t xfade_pos = 0x8000;    // UQ0.16 (0x8000 = center)
    bool xfade_linear = false;      // false = equal-power LUT, true = linear curve
};

struct MixerOutput {
    StereoQ15 master_q15{};
    int32_t master_l_q23 = 0;
    int32_t master_r_q23 = 0;
    bool clip_l = false;
    bool clip_r = false;
};

class MixerCore {
public:
    explicit MixerCore(unsigned smoother_shift_k = 6) noexcept;

    void reset(const MixerControls& init = MixerControls{}) noexcept;
    void set_controls(const MixerControls& ctrl, bool snap = false) noexcept;
    void set_smoother_shift(unsigned k) noexcept;

    MixerOutput process_sample(StereoQ15 deck_a, StereoQ15 deck_b, bool snap_smoothers = false) noexcept;

    MixerControls smoothed_controls() const noexcept;
    uint64_t clip_count_l() const noexcept { return clip_count_l_; }
    uint64_t clip_count_r() const noexcept { return clip_count_r_; }
    void clear_clip_counts() noexcept {
        clip_count_l_ = 0;
        clip_count_r_ = 0;
    }

private:
    ParamSmoother sm_gain_a_;
    ParamSmoother sm_gain_b_;
    ParamSmoother sm_master_;
    ParamSmoother sm_xfade_;
    bool xfade_linear_ = false;
    uint64_t clip_count_l_ = 0;
    uint64_t clip_count_r_ = 0;
};

}  // namespace tangdeck::ref
