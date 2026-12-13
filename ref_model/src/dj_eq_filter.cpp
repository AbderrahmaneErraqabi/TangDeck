#include "tangdeck_ref/dj_eq_filter.hpp"
#include "tangdeck_ref/fixed_point.hpp"

namespace tangdeck::ref {

int32_t BiquadDf1::process(int32_t x0_q23, const BiquadCoeffsQ30& c, bool& clip) noexcept {
    const int64_t acc =
        static_cast<int64_t>(x0_q23) * static_cast<int64_t>(c.b0) +
        static_cast<int64_t>(x1) * static_cast<int64_t>(c.b1) +
        static_cast<int64_t>(x2) * static_cast<int64_t>(c.b2) +
        static_cast<int64_t>(y1) * static_cast<int64_t>(c.neg_a1) +
        static_cast<int64_t>(y2) * static_cast<int64_t>(c.neg_a2) +
        static_cast<int64_t>(err);

    bool c_sec = false;
    const int64_t y_rnd = rne_shift_s64(acc, 30);
    const int32_t y_q23 = sat_q23(y_rnd, c_sec);
    clip = c_sec;

    const int32_t err_next = c_sec ? 0 : static_cast<int32_t>(acc - (static_cast<int64_t>(y_q23) << 30));

    x2 = x1;
    x1 = x0_q23;
    y2 = y1;
    y1 = y_q23;
    err = err_next;
    return y_q23;
}

DeckEqFilter::DeckEqFilter(unsigned smoother_shift_k) noexcept
    : sm_low_(0x8000U, smoother_shift_k),
      sm_mid_(0x8000U, smoother_shift_k),
      sm_high_(0x8000U, smoother_shift_k),
      sm_filt_(static_cast<uint16_t>(32U << 10), smoother_shift_k) {}

void DeckEqFilter::reset(const DeckDspControls& init) noexcept {
    ctrl_ = init;
    ctrl_.filter_pos &= 0x3FU;
    ctrl_.filter_res &= 0x03U;
    sm_low_.reset(ctrl_.eq_low);
    sm_mid_.reset(ctrl_.eq_mid);
    sm_high_.reset(ctrl_.eq_high);
    sm_filt_.reset(static_cast<uint16_t>(ctrl_.filter_pos) << 10);
    for (auto& s : bq_l_) s.reset();
    for (auto& s : bq_r_) s.reset();
}

void DeckEqFilter::set_controls(const DeckDspControls& ctrl, bool snap) noexcept {
    ctrl_ = ctrl;
    ctrl_.filter_pos &= 0x3FU;
    ctrl_.filter_res &= 0x03U;
    sm_low_.set_target(ctrl_.eq_low);
    sm_mid_.set_target(ctrl_.eq_mid);
    sm_high_.set_target(ctrl_.eq_high);
    sm_filt_.set_target(static_cast<uint16_t>(ctrl_.filter_pos) << 10);
    if (snap) {
        sm_low_.snap(ctrl_.eq_low);
        sm_mid_.snap(ctrl_.eq_mid);
        sm_high_.snap(ctrl_.eq_high);
        sm_filt_.snap(static_cast<uint16_t>(ctrl_.filter_pos) << 10);
    }
}

int32_t DeckEqFilter::process_channel(
    int32_t x_q23,
    std::array<BiquadDf1, 6>& bq,
    uint16_t eff_low,
    uint16_t s_mid,
    uint16_t s_high,
    uint8_t filt_idx,
    bool& clip_ch
) noexcept {
    bool c = false;
    bool any_clip = false;

    const int32_t b0_out = bq[0].process(x_q23, kXoverCoeffsQ30[0], c);
    any_clip = any_clip || c;
    const int32_t b1_out = bq[1].process(x_q23, kXoverCoeffsQ30[1], c);
    any_clip = any_clip || c;
    const int32_t low_q23 = bq[2].process(b0_out, kXoverCoeffsQ30[2], c);
    any_clip = any_clip || c;
    const int32_t mid_q23 = bq[3].process(b1_out, kXoverCoeffsQ30[3], c);
    any_clip = any_clip || c;
    const int32_t high_q23 = bq[4].process(b1_out, kXoverCoeffsQ30[4], c);
    any_clip = any_clip || c;

    int32_t eq_out = x_q23;
    if (!ctrl_.eq_bypass) {
        const int64_t sum_q10_38 =
            static_cast<int64_t>(low_q23) * static_cast<int64_t>(eff_low) +
            static_cast<int64_t>(mid_q23) * static_cast<int64_t>(s_mid) +
            static_cast<int64_t>(high_q23) * static_cast<int64_t>(s_high);
        eq_out = sat_q23(rne_shift_s64(sum_q10_38, 15), c);
        any_clip = any_clip || c;
    }

    const int32_t filt_out = bq[5].process(eq_out, kFilterLutQ30[filt_idx], c);
    any_clip = any_clip || c;

    clip_ch = any_clip;
    return filt_out;
}

DeckDspOutput DeckEqFilter::process_sample(StereoQ15 in_q15, bool snap_smoothers) noexcept {
    uint16_t s_low = 0, s_mid = 0, s_high = 0, s_fpos = 0;
    if (snap_smoothers) {
        s_low = ctrl_.eq_low;
        s_mid = ctrl_.eq_mid;
        s_high = ctrl_.eq_high;
        s_fpos = static_cast<uint16_t>(ctrl_.filter_pos) << 10;
        sm_low_.snap(s_low);
        sm_mid_.snap(s_mid);
        sm_high_.snap(s_high);
        sm_filt_.snap(s_fpos);
    } else {
        s_low = sm_low_.step();
        s_mid = sm_mid_.step();
        s_high = sm_high_.step();
        s_fpos = sm_filt_.step();
    }

    const uint16_t eff_low = ctrl_.bass_kill ? 0U : s_low;
    const uint8_t pos_6b = static_cast<uint8_t>((s_fpos >> 10) & 0x3FU);
    const uint8_t filt_idx = static_cast<uint8_t>(((ctrl_.filter_res & 0x03U) << 6) | pos_6b);

    bool c_bq_l = false, c_bq_r = false, c_out_l = false, c_out_r = false;
    const int32_t y_l_q23 = process_channel(q15_to_q23(in_q15.l), bq_l_, eff_low, s_mid, s_high, filt_idx, c_bq_l);
    const int32_t y_r_q23 = process_channel(q15_to_q23(in_q15.r), bq_r_, eff_low, s_mid, s_high, filt_idx, c_bq_r);

    DeckDspOutput out{};
    out.audio_q15.l = q23_to_q15(y_l_q23, c_out_l);
    out.audio_q15.r = q23_to_q15(y_r_q23, c_out_r);
    out.clip_l = c_bq_l || c_out_l;
    out.clip_r = c_bq_r || c_out_r;
    return out;
}

Phase3bPipeline::Phase3bPipeline(unsigned smoother_shift_k) noexcept
    : deck_a_(smoother_shift_k), deck_b_(smoother_shift_k), mixer_(smoother_shift_k) {}

void Phase3bPipeline::reset(
    const DeckDspControls& a,
    const DeckDspControls& b,
    const MixerControls& mix
) noexcept {
    deck_a_.reset(a);
    deck_b_.reset(b);
    mixer_.reset(mix);
    clip_count_l_ = 0;
    clip_count_r_ = 0;
}

MixerOutput Phase3bPipeline::process_sample(StereoQ15 in_a, StereoQ15 in_b, bool snap_smoothers) noexcept {
    const DeckDspOutput da = deck_a_.process_sample(in_a, snap_smoothers);
    const DeckDspOutput db = deck_b_.process_sample(in_b, snap_smoothers);
    MixerOutput y = mixer_.process_sample(da.audio_q15, db.audio_q15, snap_smoothers);
    y.clip_l = y.clip_l || da.clip_l || db.clip_l;
    y.clip_r = y.clip_r || da.clip_r || db.clip_r;
    if (y.clip_l) ++clip_count_l_;
    if (y.clip_r) ++clip_count_r_;
    return y;
}

}  // namespace tangdeck::ref
