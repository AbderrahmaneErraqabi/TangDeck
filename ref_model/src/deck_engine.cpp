#include "tangdeck_ref/deck_engine.hpp"

#include <algorithm>

namespace tangdeck::ref {

uint32_t ParamSmootherU32::step() noexcept {
    if (target_ > cur_) {
        const uint32_t diff = target_ - cur_;
        const uint32_t mag  = diff >> shift_k_;
        const uint32_t inc  = (mag == 0U) ? 1U : mag;
        cur_ += inc;
    } else if (target_ < cur_) {
        const uint32_t diff = cur_ - target_;
        const uint32_t mag  = diff >> shift_k_;
        const uint32_t dec  = (mag == 0U) ? 1U : mag;
        cur_ -= dec;
    }
    return cur_;
}

int16_t hermite4_q15(int16_t y0, int16_t y1, int16_t y2, int16_t y3, uint16_t mu_q15) noexcept {
    const int64_t iy0 = static_cast<int64_t>(y0);
    const int64_t iy1 = static_cast<int64_t>(y1);
    const int64_t iy2 = static_cast<int64_t>(y2);
    const int64_t iy3 = static_cast<int64_t>(y3);
    const int64_t mu  = static_cast<int64_t>(mu_q15 & 0x7FFFU);

    // 2 * Catmull-Rom coefficients (exact integer arithmetic)
    const int64_t c3 = -iy0 + 3LL * iy1 - 3LL * iy2 + iy3;
    const int64_t c2 = 2LL * iy0 - 5LL * iy1 + 4LL * iy2 - iy3;
    const int64_t c1 = iy2 - iy0;
    const int64_t c0 = 2LL * iy1;

    const int64_t p1 = rne_shift_s64(c3 * mu, 15U) + c2;
    const int64_t p2 = rne_shift_s64(p1 * mu, 15U) + c1;
    const int64_t p3 = rne_shift_s64(p2 * mu, 15U) + c0;

    bool clip = false;
    return sat_q15(rne_shift_s64(p3, 1U), clip);
}

void DeckEngine::load_track(const std::vector<StereoQ15>& samples) noexcept {
    buf_ = samples;
    track_len_ = static_cast<uint32_t>(samples.size());
}

void DeckEngine::set_track_len(uint32_t len) noexcept {
    track_len_ = std::min<uint32_t>(len, static_cast<uint32_t>(buf_.size()));
}

void DeckEngine::reset() noexcept {
    playing_    = false;
    loop_en_    = false;
    loop_start_ = 0;
    loop_end_   = 0;
    cue_pos_    = 0;
    int_pos_    = 0;
    frac_q24_   = 0;
    speed_sm_.reset(kSpeedUnityQ24);
    reload_window_from(0);
}

StereoQ15 DeckEngine::fetch_sample(uint32_t idx) const noexcept {
    if (idx < track_len_ && idx < buf_.size()) {
        return buf_[idx];
    }
    return StereoQ15{0, 0};
}

uint32_t DeckEngine::advance_pos_one(uint32_t p) const noexcept {
    if (loop_en_ && (loop_end_ > loop_start_) && (p < loop_end_)) {
        const uint32_t nxt = p + 1U;
        return (nxt >= loop_end_) ? loop_start_ : nxt;
    }
    return p + 1U;
}

void DeckEngine::reload_window_from(uint32_t pos) noexcept {
    const uint32_t p0 = pos;
    const uint32_t p1 = advance_pos_one(p0);
    const uint32_t p2 = advance_pos_one(p1);
    s_0_  = fetch_sample(p0);
    s_m1_ = s_0_;
    s_p1_ = fetch_sample(p1);
    s_p2_ = fetch_sample(p2);
}

void DeckEngine::seek(uint32_t pos) noexcept {
    int_pos_  = pos;
    frac_q24_ = 0;
    reload_window_from(pos);
}

void DeckEngine::jump_cue(bool play_after) noexcept {
    int_pos_  = cue_pos_;
    frac_q24_ = 0;
    playing_  = play_after;
    reload_window_from(cue_pos_);
}

void DeckEngine::set_loop(bool enable, uint32_t loop_start, uint32_t loop_end) noexcept {
    loop_en_    = enable;
    loop_start_ = loop_start;
    loop_end_   = loop_end;
    if (loop_en_ && (loop_end_ > loop_start_) && (int_pos_ >= loop_end_)) {
        int_pos_  = loop_start_;
        frac_q24_ = 0;
    }
    reload_window_from(int_pos_);
}

void DeckEngine::set_speed(uint32_t speed_q24, bool snap) noexcept {
    const uint32_t clamped = clamp_speed_q24(speed_q24);
    if (snap) {
        speed_sm_.snap(clamped);
    } else {
        speed_sm_.set_target(clamped);
    }
}

StereoQ15 DeckEngine::step_sample(bool snap_speed) noexcept {
    const uint32_t cur_speed = snap_speed ? speed_sm_.value() : speed_sm_.step();

    if (!playing_ || (!loop_en_ && int_pos_ >= track_len_)) {
        if (!loop_en_ && int_pos_ >= track_len_) {
            playing_ = false;
        }
        return StereoQ15{0, 0};
    }

    const uint16_t mu_q15 = static_cast<uint16_t>((frac_q24_ >> 9U) & 0x7FFFU);
    const StereoQ15 out{
        hermite4_q15(s_m1_.l, s_0_.l, s_p1_.l, s_p2_.l, mu_q15),
        hermite4_q15(s_m1_.r, s_0_.r, s_p1_.r, s_p2_.r, mu_q15),
    };

    const uint64_t next_p = static_cast<uint64_t>(frac_q24_) + static_cast<uint64_t>(cur_speed);
    const uint32_t adv    = static_cast<uint32_t>(next_p >> 24U);
    frac_q24_             = static_cast<uint32_t>(next_p & 0x00FFFFFFULL);

    for (uint32_t k = 0; k < adv; ++k) {
        int_pos_ = advance_pos_one(int_pos_);
        const uint32_t p1   = advance_pos_one(int_pos_);
        const uint32_t p2   = advance_pos_one(p1);
        s_m1_ = s_0_;
        s_0_  = s_p1_;
        s_p1_ = s_p2_;
        s_p2_ = fetch_sample(p2);
    }

    return out;
}

uint32_t compute_stereo_crc32(const std::vector<StereoQ15>& frames) noexcept {
    uint32_t crc = 0xFFFFFFFFU;
    auto feed = [&crc](uint8_t b) noexcept {
        crc ^= static_cast<uint32_t>(b);
        for (int i = 0; i < 8; ++i) {
            crc = (crc & 1U) ? ((crc >> 1U) ^ 0xEDB88320U) : (crc >> 1U);
        }
    };
    for (const auto& f : frames) {
        const uint16_t ul = static_cast<uint16_t>(f.l);
        const uint16_t ur = static_cast<uint16_t>(f.r);
        feed(static_cast<uint8_t>(ul & 0xFFU));
        feed(static_cast<uint8_t>((ul >> 8U) & 0xFFU));
        feed(static_cast<uint8_t>(ur & 0xFFU));
        feed(static_cast<uint8_t>((ur >> 8U) & 0xFFU));
    }
    return ~crc;
}

void Phase4Engine::reset() noexcept {
    deck_a_.reset();
    deck_b_.reset();
    dsp_.reset();
    limiter_.reset(false);
}

void Phase4Engine::apply_event(const HwEvent128& ev) noexcept {
    if (ev.ev_type == kEvMixerCtrl) {
        MixerControls mc{};
        mc.gain_a       = static_cast<uint16_t>(ev.word2 & 0xFFFFU);
        mc.gain_b       = static_cast<uint16_t>((ev.word2 >> 16U) & 0xFFFFU);
        mc.master_gain  = static_cast<uint16_t>(ev.word3 & 0xFFFFU);
        mc.xfade_pos    = static_cast<uint16_t>((ev.word3 >> 16U) & 0xFFFFU);
        mc.xfade_linear = (ev.sub_id & 0x01U) != 0U;
        const bool snap = (ev.sub_id & 0x02U) != 0U;
        dsp_.set_mixer(mc, snap);
    } else if (ev.ev_type == kEvDeckDsp) {
        DeckDspControls dc{};
        dc.eq_low     = static_cast<uint16_t>(ev.word2 & 0xFFFFU);
        dc.eq_mid     = static_cast<uint16_t>((ev.word2 >> 16U) & 0xFFFFU);
        dc.eq_high    = static_cast<uint16_t>(ev.word3 & 0xFFFFU);
        dc.filter_pos = static_cast<uint8_t>(ev.arg0 & 0x3FU);
        dc.filter_res = static_cast<uint8_t>((ev.arg0 >> 6U) & 0x03U);
        dc.bass_kill  = (ev.sub_id & 0x02U) != 0U;
        dc.eq_bypass  = (ev.sub_id & 0x04U) != 0U;
        const bool snap = (ev.sub_id & 0x08U) != 0U;
        if ((ev.sub_id & 0x01U) == 0U) {
            dsp_.set_deck_a(dc, snap);
        } else {
            dsp_.set_deck_b(dc, snap);
        }
    } else if (ev.ev_type == kEvDeckCmd) {
        DeckEngine& d = (ev.deck_id == 0U) ? deck_a_ : deck_b_;
        switch (ev.sub_id) {
            case kDeckCmdPlay:
                d.play();
                break;
            case kDeckCmdPause:
                d.pause();
                break;
            case kDeckCmdSeek:
                d.seek(ev.word2);
                break;
            case kDeckCmdSetCue:
                d.set_cue(ev.word2);
                break;
            case kDeckCmdJumpCue:
                d.jump_cue((ev.arg0 & 0x01U) != 0U);
                break;
            case kDeckCmdSetLoop:
                d.set_loop((ev.arg0 & 0x01U) != 0U, ev.word2, ev.word3);
                break;
            case kDeckCmdSetSpeed: {
                const bool snap = (ev.arg0 & 0x01U) != 0U;
                d.set_speed(ev.word2, snap);
                break;
            }
            case kDeckCmdCfgSlot:
                d.set_track_len(ev.word3);
                break;
            default:
                break;
        }
    } else if (ev.ev_type == kEvAudioCfg) {
        const uint8_t flags = ev.sub_id;
        const uint8_t mask  = (ev.deck_id == 0U) ? 0xFFU : ev.deck_id;
        if ((mask & 0x20U) != 0U) {
            limiter_.set_enabled((flags & 0x20U) != 0U);
        }
    }
}

Phase4ReplayResult Phase4Engine::replay(
    const std::vector<StereoQ15>& deck_a_buf,
    const std::vector<StereoQ15>& deck_b_buf,
    const std::vector<HwEvent128>& events,
    uint32_t num_frames
) noexcept {
    reset();
    deck_a_.load_track(deck_a_buf);
    deck_b_.load_track(deck_b_buf);

    Phase4ReplayResult res{};
    res.mix_out.resize(num_frames);
    res.mix_l_q23.resize(num_frames);
    res.mix_r_q23.resize(num_frames);
    res.gr_q15.resize(num_frames);

    size_t ev_i = 0;
    for (uint32_t f = 0; f < num_frames; ++f) {
        while (ev_i < events.size() && events[ev_i].frame_idx <= f) {
            apply_event(events[ev_i]);
            ++ev_i;
        }

        const StereoQ15 sa = deck_a_.step_sample(false);
        const StereoQ15 sb = deck_b_.step_sample(false);
        const MixerOutput y = dsp_.process_sample(sa, sb, false);
        const SoftLimiterOutput lim = limiter_.process_sample(
            y.master_l_q23, y.master_r_q23, y.clip_l, y.clip_r);
        res.mix_out[f]   = lim.q15;
        res.mix_l_q23[f] = lim.l_q23;
        res.mix_r_q23[f] = lim.r_q23;
        res.gr_q15[f]    = lim.gr_q15;
        if (lim.clip_l) {
            ++res.lim_clip_l;
        }
        if (lim.clip_r) {
            ++res.lim_clip_r;
        }
    }

    res.crc32  = compute_stereo_crc32(res.mix_out);
    res.clip_l = dsp_.clip_count_l();
    res.clip_r = dsp_.clip_count_r();
    return res;
}

}  // namespace tangdeck::ref
