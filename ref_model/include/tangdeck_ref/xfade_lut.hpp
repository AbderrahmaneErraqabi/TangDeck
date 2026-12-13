#pragma once

#include <cstdint>

namespace tangdeck::ref {

struct XfadeGains {
    uint16_t gain_a;  // UQ1.15
    uint16_t gain_b;  // UQ1.15
};

/// Evaluate 257-entry UQ1.15 equal-power crossfader LUT with RNE linear interpolation.
XfadeGains eval_xfade_lut(uint16_t pos_uq0_16) noexcept;

}  // namespace tangdeck::ref
