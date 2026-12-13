#pragma once

#include <cstdint>

namespace tangdeck::ref {

/// Exact-converging minimum-1-LSB exponential smoother (0-LSB steady-state error).
class ParamSmoother {
public:
    explicit constexpr ParamSmoother(uint16_t initial = 0x8000, unsigned shift_k = 6) noexcept
        : cur_(initial), target_(initial), shift_k_(shift_k) {}

    constexpr void reset(uint16_t val) noexcept {
        cur_ = val;
        target_ = val;
    }

    constexpr void set_target(uint16_t target) noexcept {
        target_ = target;
    }

    constexpr void snap(uint16_t val) noexcept {
        cur_ = val;
        target_ = val;
    }

    constexpr void set_shift_k(unsigned k) noexcept {
        shift_k_ = k;
    }

    uint16_t step() noexcept;

    constexpr uint16_t value() const noexcept { return cur_; }
    constexpr uint16_t target() const noexcept { return target_; }

private:
    uint16_t cur_;
    uint16_t target_;
    unsigned shift_k_;
};

}  // namespace tangdeck::ref
