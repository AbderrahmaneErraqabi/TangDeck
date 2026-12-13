#pragma once

#include <cstdint>

namespace tangdeck::ref {

struct XfadeGains {
    uint16_t gain_a;  // UQ1.15
    uint16_t gain_b;  // UQ1.15
};

/// Evaluate 257-entry UQ1.15 equal-power (or linear) crossfader curve with RNE rounding.
XfadeGains eval_xfade_lut(uint16_t pos_uq0_16, bool linear = false) noexcept;

}  // namespace tangdeck::ref
