#pragma once

#include <array>
#include <cstdint>

#include "tangdeck_ref/eq_filter_luts.hpp"
#include "tangdeck_ref/mixer_core.hpp"
#include "tangdeck_ref/param_smoother.hpp"

namespace tangdeck::ref {

struct BiquadDf1 {
    int32_t x1 = 0;
    int32_t x2 = 0;
    int32_t y1 = 0;
    int32_t y2 = 0;
    int32_t err = 0; // signed 31-bit residual [-2^29, +2^29]

    void reset() noexcept {
        x1 = x2 = y1 = y2 = err = 0;
    }

    int32_t process(int32_t x0_q23, const BiquadCoeffsQ30& c, bool& clip) noexcept;
};

struct DeckDspControls {
    uint16_t eq_low = 0x8000;   // UQ1.15
    uint16_t eq_mid = 0x8000;   // UQ1.15
    uint16_t eq_high = 0x8000;  // UQ1.15
    uint8_t filter_pos = 32;    // 0..30 LPF, 31..32 bypass, 33..63 HPF
    uint8_t filter_res = 0;     // 0..3 (Q = 0.707, 1.414, 2.5, 4.0)
    bool bass_kill = false;
    bool eq_bypass = false;
};

struct DeckDspOutput {
    StereoQ15 audio_q15{};
    bool clip_l = false;
    bool clip_r = false;
};

class DeckEqFilter {
public:
    explicit DeckEqFilter(unsigned smoother_shift_k = 6) noexcept;

    void reset(const DeckDspControls& init = DeckDspControls{}) noexcept;
    void set_controls(const DeckDspControls& ctrl, bool snap = false) noexcept;

    DeckDspOutput process_sample(StereoQ15 in_q15, bool snap_smoothers = false) noexcept;

private:
    int32_t process_channel(
        int32_t x_q23,
        std::array<BiquadDf1, 6>& bq,
        uint16_t eff_low,
        uint16_t s_mid,
        uint16_t s_high,
        uint8_t filt_idx,
        bool& clip_ch
    ) noexcept;

    ParamSmoother sm_low_;
    ParamSmoother sm_mid_;
    ParamSmoother sm_high_;
    ParamSmoother sm_filt_;
    DeckDspControls ctrl_{};
    std::array<BiquadDf1, 6> bq_l_{};
    std::array<BiquadDf1, 6> bq_r_{};
};

class Phase3bPipeline {
public:
    explicit Phase3bPipeline(unsigned smoother_shift_k = 6) noexcept;

    void reset(
        const DeckDspControls& a = DeckDspControls{},
        const DeckDspControls& b = DeckDspControls{},
        const MixerControls& mix = MixerControls{}
    ) noexcept;

    void set_deck_a(const DeckDspControls& ctrl, bool snap = false) noexcept { deck_a_.set_controls(ctrl, snap); }
    void set_deck_b(const DeckDspControls& ctrl, bool snap = false) noexcept { deck_b_.set_controls(ctrl, snap); }
    void set_mixer(const MixerControls& ctrl, bool snap = false) noexcept { mixer_.set_controls(ctrl, snap); }

    MixerOutput process_sample(StereoQ15 in_a, StereoQ15 in_b, bool snap_smoothers = false) noexcept;

    uint64_t clip_count_l() const noexcept { return clip_count_l_; }
    uint64_t clip_count_r() const noexcept { return clip_count_r_; }
    void clear_clip_counts() noexcept {
        clip_count_l_ = 0;
        clip_count_r_ = 0;
        mixer_.clear_clip_counts();
    }

private:
    DeckEqFilter deck_a_;
    DeckEqFilter deck_b_;
    MixerCore mixer_;
    uint64_t clip_count_l_ = 0;
    uint64_t clip_count_r_ = 0;
};

}  // namespace tangdeck::ref
