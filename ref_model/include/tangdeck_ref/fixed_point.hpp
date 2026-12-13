#pragma once

#include <cstdint>

namespace tangdeck::ref {

inline constexpr int32_t kQ23Min = -(1 << 23);       // -8388608
inline constexpr int32_t kQ23Max = (1 << 23) - 1;    // +8388607
inline constexpr int16_t kQ15Min = -32768;
inline constexpr int16_t kQ15Max = 32767;
inline constexpr uint16_t kUq15Unity = 32768;        // 0x8000 = 1.0
inline constexpr uint16_t kUq16Center = 32768;       // 0x8000 = 0.5

/// Round-to-Nearest-Even (RNE) signed right shift by S >= 1.
constexpr int64_t rne_shift_s64(int64_t x, unsigned shift) noexcept {
    if (shift == 0) {
        return x;
    }
    const uint64_t ux = static_cast<uint64_t>(x);
    const uint64_t guard = (ux >> (shift - 1U)) & 1ULL;
    const bool sticky = (shift > 1U) ? ((ux & ((1ULL << (shift - 1U)) - 1ULL)) != 0ULL) : false;
    const uint64_t lsb = (ux >> shift) & 1ULL;
    const int64_t round_up = (guard && (sticky || (lsb != 0ULL))) ? 1LL : 0LL;
    return (x >> shift) + round_up;
}

constexpr int32_t rne_shift_s32(int32_t x, unsigned shift) noexcept {
    return static_cast<int32_t>(rne_shift_s64(static_cast<int64_t>(x), shift));
}

constexpr uint32_t rne_shift_u32(uint32_t x, unsigned shift) noexcept {
    if (shift == 0) {
        return x;
    }
    const uint32_t guard = (x >> (shift - 1U)) & 1U;
    const bool sticky = (shift > 1U) ? ((x & ((1U << (shift - 1U)) - 1U)) != 0U) : false;
    const uint32_t lsb = (x >> shift) & 1U;
    const uint32_t round_up = (guard && (sticky || (lsb != 0U))) ? 1U : 0U;
    return (x >> shift) + round_up;
}

constexpr int32_t sat_q23(int64_t v, bool& clip) noexcept {
    if (v > static_cast<int64_t>(kQ23Max)) {
        clip = true;
        return kQ23Max;
    }
    if (v < static_cast<int64_t>(kQ23Min)) {
        clip = true;
        return kQ23Min;
    }
    clip = false;
    return static_cast<int32_t>(v);
}

constexpr int16_t sat_q15(int64_t v, bool& clip) noexcept {
    if (v > static_cast<int64_t>(kQ15Max)) {
        clip = true;
        return kQ15Max;
    }
    if (v < static_cast<int64_t>(kQ15Min)) {
        clip = true;
        return kQ15Min;
    }
    clip = false;
    return static_cast<int16_t>(v);
}

constexpr int32_t q15_to_q23(int16_t x) noexcept {
    return static_cast<int32_t>(x) << 8;
}

constexpr int16_t q23_to_q15(int32_t x_q23, bool& clip) noexcept {
    return sat_q15(static_cast<int64_t>(rne_shift_s32(x_q23, 8)), clip);
}

}  // namespace tangdeck::ref
