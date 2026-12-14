#pragma once

#include <cstdint>

#include "tangdeck_ref/mixer_core.hpp"

namespace tangdeck::ref {

struct SoftLimiterOutput {
    StereoQ15 q15{};
    int32_t   l_q23  = 0;
    int32_t   r_q23  = 0;
    uint16_t  gr_q15 = 0x8000U;
    bool      clip_l = false;
    bool      clip_r = false;
};

/// Stereo-linked master soft-limiter matching rtl/dsp/master_soft_limiter.sv bit-for-bit.
/// Threshold T = 181/256 (-3.011 dBFS), knee M = 0.250 (-0.38 dBFS asymptotic ceiling).
class MasterSoftLimiter {
public:
    MasterSoftLimiter() noexcept = default;

    void reset(bool enabled = false) noexcept;
    void set_enabled(bool enabled) noexcept;

    bool     enabled() const noexcept { return enabled_; }
    uint16_t env_q15() const noexcept { return g_env_; }

    /// Evaluate instantaneous static gain curve (UQ1.15) for a Q1.23 peak magnitude [0..8388607].
    static uint16_t eval_inst_gain_q15(uint32_t peak_u23) noexcept;

    SoftLimiterOutput process_sample(
        int32_t in_l_q23,
        int32_t in_r_q23,
        bool    in_clip_l = false,
        bool    in_clip_r = false
    ) noexcept;

private:
    bool     enabled_ = false;
    uint16_t g_env_   = 0x8000U;
};

}  // namespace tangdeck::ref
