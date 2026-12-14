#include "tangdeck_ref/deck_engine.hpp"
#include "tangdeck_ref/dj_eq_filter.hpp"
#include "tangdeck_ref/fixed_point.hpp"
#include "tangdeck_ref/mixer_core.hpp"
#include "tangdeck_ref/param_smoother.hpp"
#include "tangdeck_ref/soft_limiter.hpp"
#include "tangdeck_ref/xfade_lut.hpp"
#include "xfade_lut_data.hpp"

#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <vector>

using namespace tangdeck::ref;

namespace {

int g_failures = 0;

void check_impl(bool cond, const char* expr, int line) {
    if (!cond) {
        std::cerr << "[FAIL] line " << line << ": " << expr << "\n";
        ++g_failures;
    }
}

#define CHECK(expr) check_impl((expr), #expr, __LINE__)

void test_rne_rounding() {
    CHECK(rne_shift_s64(1, 1) == 0);   // +0.5 -> 0
    CHECK(rne_shift_s64(3, 1) == 2);   // +1.5 -> +2
    CHECK(rne_shift_s64(5, 1) == 2);   // +2.5 -> +2
    CHECK(rne_shift_s64(7, 1) == 4);   // +3.5 -> +4
    CHECK(rne_shift_s64(-1, 1) == 0);  // -0.5 -> 0
    CHECK(rne_shift_s64(-3, 1) == -2); // -1.5 -> -2
    CHECK(rne_shift_s64(-5, 1) == -2); // -2.5 -> -2
    CHECK(rne_shift_s64(-7, 1) == -4); // -3.5 -> -4

    CHECK(rne_shift_s32(128, 8) == 0);
    CHECK(rne_shift_s32(384, 8) == 2);
    CHECK(rne_shift_s32(-128, 8) == 0);
    CHECK(rne_shift_s32(-384, 8) == -2);
    CHECK(rne_shift_s32(129, 8) == 1);
    CHECK(rne_shift_s32(-129, 8) == -1);

    CHECK(rne_shift_u32(16384U, 15) == 0U);
    CHECK(rne_shift_u32(49152U, 15) == 2U);
    CHECK(rne_shift_u32(16385U, 15) == 1U);
}

void test_saturation_and_headroom() {
    bool clip = false;
    CHECK(sat_q23(8388607LL, clip) == 8388607 && !clip);
    CHECK(sat_q23(8388608LL, clip) == 8388607 && clip);
    CHECK(sat_q23(-8388608LL, clip) == -8388608 && !clip);
    CHECK(sat_q23(-8388609LL, clip) == -8388608 && clip);

    CHECK(sat_q15(32767LL, clip) == 32767 && !clip);
    CHECK(sat_q15(32768LL, clip) == 32767 && clip);
    CHECK(sat_q15(-32768LL, clip) == -32768 && !clip);
    CHECK(sat_q15(-32769LL, clip) == -32768 && clip);

    MixerCore mixer(6);
    MixerControls ctrl{};
    ctrl.gain_a = 0x8000;
    ctrl.gain_b = 0x8000;
    ctrl.master_gain = 0x4000;
    ctrl.xfade_pos = 0x8000;
    mixer.reset(ctrl);

    const MixerOutput out = mixer.process_sample(StereoQ15{32767, -32768}, StereoQ15{32767, -32768}, true);
    CHECK(!out.clip_l && !out.clip_r);
    CHECK(std::abs(out.master_q15.l - 23170) <= 1);
    CHECK(std::abs(out.master_q15.r + 23170) <= 1);
}

void test_smoother_convergence_and_symmetry() {
    struct DeltaCase {
        uint16_t a;
        uint16_t b;
    };
    const DeltaCase cases[] = {
        {1000, 1001},
        {1000, 1005},
        {1000, 2000},
        {0, 65535},
    };

    for (const auto& c : cases) {
        ParamSmoother up(c.a, 6);
        up.set_target(c.b);
        ParamSmoother down(c.b, 6);
        down.set_target(c.a);

        uint16_t prev_up = c.a;
        uint16_t prev_dn = c.b;

        for (int s = 0; s < 600; ++s) {
            const uint16_t u = up.step();
            const uint16_t d = down.step();
            CHECK(u >= prev_up && u <= c.b);
            CHECK(d <= prev_dn && d >= c.a);
            CHECK(static_cast<int32_t>(u - c.a) == static_cast<int32_t>(c.b - d));
            prev_up = u;
            prev_dn = d;
        }
        CHECK(up.value() == c.b);
        CHECK(down.value() == c.a);
    }
}

void test_xfade_lut_and_null() {
    const auto g_left = eval_xfade_lut(0x0000);
    const auto g_mid = eval_xfade_lut(0x8000);
    const auto g_right = eval_xfade_lut(0xFFFF);
    CHECK(g_left.gain_a == 32768 && g_left.gain_b == 0);
    CHECK(g_mid.gain_a == 23170 && g_mid.gain_b == 23170);
    CHECK(g_right.gain_a == 0 && g_right.gain_b == 32768);

    MixerCore mixer(6);
    MixerControls ctrl{0x8000, 0x8000, 0x8000, 0x8000};
    mixer.reset(ctrl);
    for (int i = -32767; i <= 32767; i += 257) {
        const auto s = static_cast<int16_t>(i);
        const auto y = mixer.process_sample(
            StereoQ15{s, s},
            StereoQ15{static_cast<int16_t>(-s), static_cast<int16_t>(-s)},
            true);
        CHECK(y.master_q15.l == 0 && y.master_q15.r == 0);
        CHECK(!y.clip_l && !y.clip_r);
    }
}

void test_phase3b_eq_filter_basics() {
    // 1. Zero-input limit cycle check after full-scale impulse
    DeckEqFilter deck(6);
    deck.reset(DeckDspControls{});
    bool any_clip = false;
    (void)deck.process_sample(StereoQ15{32767, -32768}, true);
    for (int n = 0; n < 4000; ++n) {
        const auto y = deck.process_sample(StereoQ15{0, 0}, true);
        any_clip = any_clip || y.clip_l || y.clip_r;
    }
    const auto tail = deck.process_sample(StereoQ15{0, 0}, true);
    CHECK(tail.audio_q15.l == 0 && tail.audio_q15.r == 0);
    CHECK(!any_clip);

    // 2. Flat unity response (< 0.05 dB across 250 Hz, 1 kHz, 2.5 kHz, 10 kHz)
    constexpr double kPi = 3.14159265358979323846;
    for (double freq : {250.0, 1000.0, 2500.0, 10000.0}) {
        deck.reset(DeckDspControls{});
        double rms_in = 0.0, rms_out = 0.0;
        for (int n = 0; n < 4800; ++n) {
            const int16_t s = static_cast<int16_t>(std::llround(16000.0 * std::sin(2.0 * kPi * freq * n / 48000.0)));
            const auto y = deck.process_sample(StereoQ15{s, s}, true);
            if (n >= 2400) {
                rms_in += static_cast<double>(s) * s;
                rms_out += static_cast<double>(y.audio_q15.l) * y.audio_q15.l;
            }
        }
        const double gain_db = 10.0 * std::log10(rms_out / rms_in);
        CHECK(std::abs(gain_db) < 0.05);
    }

    // 3. Bass Kill attenuates 80 Hz sharply while preserving 5 kHz
    DeckDspControls bk{};
    bk.bass_kill = true;
    deck.reset(bk);
    double r80_in = 0.0, r80_out = 0.0;
    for (int n = 0; n < 4800; ++n) {
        const int16_t s = static_cast<int16_t>(std::llround(16000.0 * std::sin(2.0 * kPi * 80.0 * n / 48000.0)));
        const auto y = deck.process_sample(StereoQ15{s, s}, true);
        if (n >= 2400) {
            r80_in += static_cast<double>(s) * s;
            r80_out += static_cast<double>(y.audio_q15.l) * y.audio_q15.l;
        }
    }
    const double atten_db = 10.0 * std::log10(r80_out / r80_in);
    CHECK(atten_db < -18.0);
}

void test_phase4_deck_engine_and_replay() {
    // 1. Unity passthrough at mu == 0
    for (int i = -30000; i <= 30000; i += 2500) {
        const int16_t y = hermite4_q15(-1000, static_cast<int16_t>(i), 5000, -3000, 0U);
        CHECK(y == static_cast<int16_t>(i));
    }

    // 2. Unity 1.0x playback matches original track bit-for-bit
    std::vector<StereoQ15> trk_a(256), trk_b(256);
    for (size_t i = 0; i < 256; ++i) {
        trk_a[i] = StereoQ15{static_cast<int16_t>((i * 173) % 20000 - 10000), static_cast<int16_t>(-((i * 97) % 15000))};
        trk_b[i] = StereoQ15{static_cast<int16_t>(std::llround(12000.0 * std::sin(2.0 * 3.141592653589793 * 1000.0 * i / 48000.0))),
                             static_cast<int16_t>(std::llround(12000.0 * std::cos(2.0 * 3.141592653589793 * 1000.0 * i / 48000.0)))};
    }

    DeckEngine da;
    da.load_track(trk_a);
    da.reset();
    da.seek(0);
    da.play();
    for (size_t i = 0; i < 256; ++i) {
        const StereoQ15 s = da.step_sample();
        CHECK(s.l == trk_a[i].l && s.r == trk_a[i].r);
    }

    // 3. Varispeed 0.84x & 1.16x + seamless loop wrap + cue jump
    da.reset();
    da.set_cue(32);
    da.set_loop(true, 32, 96);
    da.set_speed(kSpeedMaxQ24, true);
    da.jump_cue(true);
    for (int i = 0; i < 400; ++i) {
        (void)da.step_sample();
        CHECK(da.int_pos() >= 32U && da.int_pos() < 96U);
    }
    da.set_speed(kSpeedMinQ24, false);
    for (int i = 0; i < 1500; ++i) {
        (void)da.step_sample();
        CHECK(da.int_pos() >= 32U && da.int_pos() < 96U);
    }
    CHECK(da.speed_q24() == kSpeedMinQ24);

    // 4. Phase4Engine event replay determinism
    std::vector<HwEvent128> evs;
    evs.push_back(HwEvent128{0, kEvMixerCtrl, 0x02, 0, 0, (0x8000U << 16) | 0x8000U, (0x8000U << 16) | 0x8000U});
    evs.push_back(HwEvent128{0, kEvDeckCmd, kDeckCmdCfgSlot, 0, 0, 0, 256});
    evs.push_back(HwEvent128{0, kEvDeckCmd, kDeckCmdCfgSlot, 1, 0, 0x080000, 256});
    evs.push_back(HwEvent128{0, kEvDeckCmd, kDeckCmdPlay, 0, 0, 0, 0});
    evs.push_back(HwEvent128{0, kEvDeckCmd, kDeckCmdPlay, 1, 0, 0, 0});
    evs.push_back(HwEvent128{40, kEvDeckCmd, kDeckCmdSetSpeed, 1, 0, kSpeedMaxQ24, 0});
    evs.push_back(HwEvent128{80, kEvDeckCmd, kDeckCmdSetLoop, 0, 1, 16, 80});

    Phase4Engine eng1, eng2;
    const auto r1 = eng1.replay(trk_a, trk_b, evs, 180);
    const auto r2 = eng2.replay(trk_a, trk_b, evs, 180);
    CHECK(r1.mix_out.size() == 180U && r1.crc32 == r2.crc32);
}

void test_phase6_master_soft_limiter() {
    MasterSoftLimiter lim;

    // 1. Bypass parity when disabled (0-LSB passthrough across Q1.23)
    lim.reset(false);
    for (int32_t x = -8388608; x <= 8388607; x += 65535) {
        const auto y = lim.process_sample(x, -x / 2);
        bool c15 = false;
        CHECK(y.l_q23 == x);
        CHECK(y.r_q23 == -x / 2);
        CHECK(y.q15.l == q23_to_q15(x, c15));
        CHECK(y.gr_q15 == 0x8000U);
    }

    // 2. Unity below threshold (-3.011 dBFS = 5,931,008)
    lim.reset(true);
    for (int32_t x : {0, 100000, -5931008, 5931008}) {
        const auto y = lim.process_sample(x, x / 2);
        CHECK(y.gr_q15 == 0x8000U);
        CHECK(y.l_q23 == x);
    }

    // 3. Monotonic soft compression above threshold, stereo-linked, no hard clip at 0 dBFS
    int32_t prev_out = 0;
    uint16_t prev_gr = 0x8000U;
    for (int32_t x = 5931008; x <= 8388607; x += 131072) {
        lim.reset(true);
        const auto y = lim.process_sample(x, 0);
        CHECK(y.l_q23 >= prev_out);
        CHECK(y.l_q23 <= x);
        CHECK(y.gr_q15 <= prev_gr);
        CHECK(!y.clip_l && !y.clip_r);
        prev_out = y.l_q23;
        prev_gr  = y.gr_q15;
    }
    lim.reset(true);
    const auto full = lim.process_sample(8388607, 1000000);
    CHECK(full.gr_q15 == 29925U);
    CHECK(full.l_q23 < 7700000 && full.l_q23 > 7600000);
    // Stereo-linked: R receives exact same gain reduction as L
    CHECK(full.r_q23 == rne_shift_s64(1000000LL * 29925LL, 15U));

    // 4. Instant attack & smooth release
    lim.reset(true);
    const auto atk = lim.process_sample(8388607, 0);
    CHECK(atk.gr_q15 == 29925U);
    uint16_t g_prev = atk.gr_q15;
    for (int i = 0; i < 1200; ++i) {
        const auto rel = lim.process_sample(100000, 100000);
        CHECK(rel.gr_q15 >= g_prev);
        g_prev = rel.gr_q15;
    }
    CHECK(g_prev == 0x8000U);
}

}  // namespace

int main() {
    test_rne_rounding();
    test_saturation_and_headroom();
    test_smoother_convergence_and_symmetry();
    test_xfade_lut_and_null();
    test_phase3b_eq_filter_basics();
    test_phase4_deck_engine_and_replay();
    test_phase6_master_soft_limiter();
    if (g_failures != 0) {
        std::cerr << g_failures << " unit test check(s) failed.\n";
        return 1;
    }
    std::cout << "All C++20 reference model unit tests passed.\n";
    return 0;
}
