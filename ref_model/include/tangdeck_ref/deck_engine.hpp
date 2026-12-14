#pragma once

#include <cstdint>
#include <vector>

#include "tangdeck_ref/dj_eq_filter.hpp"
#include "tangdeck_ref/fixed_point.hpp"
#include "tangdeck_ref/soft_limiter.hpp"

namespace tangdeck::ref {

inline constexpr uint32_t kSpeedUnityQ24 = 0x01000000U; // 1.0x in UQ8.24
inline constexpr uint32_t kSpeedMinQ24   = 0x00D70A3DU; // ~0.84x in UQ8.24
inline constexpr uint32_t kSpeedMaxQ24   = 0x0128F5C3U; // ~1.16x in UQ8.24

inline constexpr uint8_t kEvMixerCtrl = 0x01U;
inline constexpr uint8_t kEvDeckDsp   = 0x02U;
inline constexpr uint8_t kEvDeckCmd   = 0x03U;
inline constexpr uint8_t kEvAudioCfg  = 0x04U;

inline constexpr uint8_t kDeckCmdPlay     = 0x01U;
inline constexpr uint8_t kDeckCmdPause    = 0x02U;
inline constexpr uint8_t kDeckCmdSeek     = 0x03U;
inline constexpr uint8_t kDeckCmdSetCue   = 0x04U;
inline constexpr uint8_t kDeckCmdJumpCue  = 0x05U;
inline constexpr uint8_t kDeckCmdSetLoop  = 0x06U;
inline constexpr uint8_t kDeckCmdSetSpeed = 0x07U;
inline constexpr uint8_t kDeckCmdCfgSlot  = 0x08U;

/// Exact-converging minimum-1-LSB exponential smoother for 26-bit UQ8.24 speed values.
class ParamSmootherU32 {
public:
    explicit constexpr ParamSmootherU32(uint32_t initial = kSpeedUnityQ24, unsigned shift_k = 6) noexcept
        : cur_(initial), target_(initial), shift_k_(shift_k) {}

    constexpr void reset(uint32_t val) noexcept {
        cur_ = val;
        target_ = val;
    }

    constexpr void set_target(uint32_t target) noexcept {
        target_ = target;
    }

    constexpr void snap(uint32_t val) noexcept {
        cur_ = val;
        target_ = val;
    }

    uint32_t step() noexcept;

    constexpr uint32_t value() const noexcept { return cur_; }
    constexpr uint32_t target() const noexcept { return target_; }

private:
    uint32_t cur_;
    uint32_t target_;
    unsigned shift_k_;
};

/// Clamp varispeed rate to [0.84x, 1.16x] in UQ8.24.
constexpr uint32_t clamp_speed_q24(uint32_t speed_q24) noexcept {
    if (speed_q24 < kSpeedMinQ24) return kSpeedMinQ24;
    if (speed_q24 > kSpeedMaxQ24) return kSpeedMaxQ24;
    return speed_q24;
}

/// Bit-exact fixed-point 4-point Cubic Hermite (Catmull-Rom) interpolator.
/// Evaluates y(mu) on [y1, y2] with 4-point stencil (y0, y1, y2, y3) and mu in UQ0.15 [0, 32767].
int16_t hermite4_q15(int16_t y0, int16_t y1, int16_t y2, int16_t y3, uint16_t mu_q15) noexcept;

/// 128-bit hardware-stamped control event matching hw_event_logger.sv.
struct HwEvent128 {
    uint32_t frame_idx = 0;
    uint8_t  ev_type   = 0;
    uint8_t  sub_id    = 0;
    uint8_t  deck_id   = 0;
    uint8_t  arg0      = 0;
    uint32_t word2     = 0;
    uint32_t word3     = 0;
};

/// Autonomous single-deck varispeed playback engine matching RTL deck_engine_dual.sv bit-for-bit.
class DeckEngine {
public:
    DeckEngine() noexcept = default;

    void load_track(const std::vector<StereoQ15>& samples) noexcept;
    void set_track_len(uint32_t len) noexcept;
    void reset() noexcept;

    void play() noexcept { playing_ = true; }
    void pause() noexcept { playing_ = false; }
    void set_cue(uint32_t pos) noexcept { cue_pos_ = pos; }
    void seek(uint32_t pos) noexcept;
    void jump_cue(bool play_after) noexcept;
    void set_loop(bool enable, uint32_t loop_start, uint32_t loop_end) noexcept;
    void set_speed(uint32_t speed_q24, bool snap = false) noexcept;
    void snap_speed_now() noexcept { speed_sm_.snap(speed_sm_.target()); }

    StereoQ15 step_sample(bool snap_speed = false) noexcept;

    bool     playing() const noexcept { return playing_; }
    bool     loop_en() const noexcept { return loop_en_; }
    uint32_t int_pos() const noexcept { return int_pos_; }
    uint32_t frac_q24() const noexcept { return frac_q24_; }
    uint32_t speed_q24() const noexcept { return speed_sm_.value(); }
    uint32_t cue_pos() const noexcept { return cue_pos_; }
    uint32_t track_len() const noexcept { return track_len_; }

private:
    StereoQ15 fetch_sample(uint32_t idx) const noexcept;
    uint32_t  advance_pos_one(uint32_t p) const noexcept;
    void      reload_window_from(uint32_t pos) noexcept;

    std::vector<StereoQ15> buf_;
    uint32_t track_len_  = 0;
    bool     playing_    = false;
    bool     loop_en_    = false;
    uint32_t loop_start_ = 0;
    uint32_t loop_end_   = 0;
    uint32_t cue_pos_    = 0;
    uint32_t int_pos_    = 0;
    uint32_t frac_q24_   = 0;
    ParamSmootherU32 speed_sm_{kSpeedUnityQ24, 6};

    StereoQ15 s_m1_{};
    StereoQ15 s_0_{};
    StereoQ15 s_p1_{};
    StereoQ15 s_p2_{};
};

struct Phase4ReplayResult {
    std::vector<StereoQ15> mix_out;
    std::vector<int32_t>   mix_l_q23;
    std::vector<int32_t>   mix_r_q23;
    std::vector<uint16_t>  gr_q15;
    uint32_t crc32      = 0;
    uint64_t clip_l     = 0;
    uint64_t clip_r     = 0;
    uint64_t lim_clip_l = 0;
    uint64_t lim_clip_r = 0;
};

/// IEEE 802.3 CRC-32 over little-endian Q1.15 stereo frames (L_lo, L_hi, R_lo, R_hi).
uint32_t compute_stereo_crc32(const std::vector<StereoQ15>& frames) noexcept;

/// Full Phase 4 dual-deck + EQ/Filter + Mixer bit-exact session replay engine.
class Phase4Engine {
public:
    Phase4Engine() noexcept = default;

    void reset() noexcept;
    void apply_event(const HwEvent128& ev) noexcept;

    Phase4ReplayResult replay(
        const std::vector<StereoQ15>& deck_a_buf,
        const std::vector<StereoQ15>& deck_b_buf,
        const std::vector<HwEvent128>& events,
        uint32_t num_frames
    ) noexcept;

private:
    DeckEngine        deck_a_;
    DeckEngine        deck_b_;
    Phase3bPipeline   dsp_{6};
    MasterSoftLimiter limiter_{};
};

}  // namespace tangdeck::ref
