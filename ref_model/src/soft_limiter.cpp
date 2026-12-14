#include "tangdeck_ref/soft_limiter.hpp"
#include "tangdeck_ref/fixed_point.hpp"
#include "soft_limiter_lut_data.hpp"

#include <algorithm>
#include <cstdlib>

namespace tangdeck::ref {

void MasterSoftLimiter::reset(bool enabled) noexcept {
    enabled_ = enabled;
    g_env_   = 0x8000U;
}

void MasterSoftLimiter::set_enabled(bool enabled) noexcept {
    enabled_ = enabled;
    if (!enabled_) {
        g_env_ = 0x8000U;
    }
}

uint16_t MasterSoftLimiter::eval_inst_gain_q15(uint32_t peak_u23) noexcept {
    if (peak_u23 > 8388607U) {
        peak_u23 = 8388607U;
    }
    if (peak_u23 <= kSoftLimiterThreshQ23) {
        return 32768U;
    }
    const uint32_t over   = peak_u23 - kSoftLimiterThreshQ23;
    const uint32_t idx    = over >> 15U;
    const uint32_t frac8  = (over >> 7U) & 0xFFU;
    const uint32_t g0     = kSoftLimiterGainLut[idx];
    const uint32_t g1     = kSoftLimiterGainLut[idx + 1U];
    const uint32_t diff   = (g0 >= g1) ? (g0 - g1) : 0U;
    const uint32_t interp = rne_shift_u32(diff * frac8, 8U);
    return static_cast<uint16_t>(g0 - interp);
}

SoftLimiterOutput MasterSoftLimiter::process_sample(
    int32_t in_l_q23,
    int32_t in_r_q23,
    bool    in_clip_l,
    bool    in_clip_r
) noexcept {
    SoftLimiterOutput out{};
    if (!enabled_) {
        g_env_ = 0x8000U;
        bool c15_l = false;
        bool c15_r = false;
        out.l_q23  = in_l_q23;
        out.r_q23  = in_r_q23;
        out.q15.l  = q23_to_q15(in_l_q23, c15_l);
        out.q15.r  = q23_to_q15(in_r_q23, c15_r);
        out.gr_q15 = 0x8000U;
        out.clip_l = in_clip_l || c15_l;
        out.clip_r = in_clip_r || c15_r;
        return out;
    }

    const uint32_t abs_l = (in_l_q23 <= -8388608) ? 8388607U : static_cast<uint32_t>(std::abs(in_l_q23));
    const uint32_t abs_r = (in_r_q23 <= -8388608) ? 8388607U : static_cast<uint32_t>(std::abs(in_r_q23));
    const uint32_t peak  = std::max(abs_l, abs_r);

    const uint16_t g_inst = eval_inst_gain_q15(peak);
    if (g_inst < g_env_) {
        g_env_ = g_inst;
    } else if (g_inst > g_env_) {
        const uint32_t d    = static_cast<uint32_t>(g_inst) - static_cast<uint32_t>(g_env_);
        const uint32_t step = d >> 7U;
        g_env_ = static_cast<uint16_t>(static_cast<uint32_t>(g_env_) + ((step == 0U) ? 1U : step));
    }

    const int64_t pl = static_cast<int64_t>(in_l_q23) * static_cast<int64_t>(g_env_);
    const int64_t pr = static_cast<int64_t>(in_r_q23) * static_cast<int64_t>(g_env_);

    bool c23_l = false, c23_r = false;
    bool c15_l = false, c15_r = false;
    out.l_q23  = sat_q23(rne_shift_s64(pl, 15U), c23_l);
    out.r_q23  = sat_q23(rne_shift_s64(pr, 15U), c23_r);
    out.q15.l  = q23_to_q15(out.l_q23, c15_l);
    out.q15.r  = q23_to_q15(out.r_q23, c15_r);
    out.gr_q15 = g_env_;
    out.clip_l = c23_l || c15_l;
    out.clip_r = c23_r || c15_r;
    return out;
}

}  // namespace tangdeck::ref
