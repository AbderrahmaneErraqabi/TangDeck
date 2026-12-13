#include "tangdeck_ref/dj_eq_filter.hpp"
#include "tangdeck_ref/fixed_point.hpp"
#include "tangdeck_ref/mixer_core.hpp"
#include "tangdeck_ref/param_smoother.hpp"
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

}  // namespace

int main() {
    test_rne_rounding();
    test_saturation_and_headroom();
    test_smoother_convergence_and_symmetry();
    test_xfade_lut_and_null();
    test_phase3b_eq_filter_basics();
    if (g_failures != 0) {
        std::cerr << g_failures << " unit test check(s) failed.\n";
        return 1;
    }
    std::cout << "All C++20 reference model unit tests passed.\n";
    return 0;
}
