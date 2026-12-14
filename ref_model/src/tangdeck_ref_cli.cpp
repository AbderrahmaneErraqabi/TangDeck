#include "tangdeck_ref/deck_engine.hpp"
#include "tangdeck_ref/dj_eq_filter.hpp"
#include "tangdeck_ref/fixed_point.hpp"
#include "tangdeck_ref/mixer_core.hpp"
#include "tangdeck_ref/soft_limiter.hpp"

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <string>
#include <vector>

namespace {

using namespace tangdeck::ref;

void print_usage() {
    std::cerr << "Usage:\n"
              << "  tangdeck_ref_cli selftest\n"
              << "  tangdeck_ref_cli smoother --init <u16> --target <u16> --samples <n> [--shift <k>]\n"
              << "  tangdeck_ref_cli xfade-sweep [--step <s_u16>]\n"
              << "  tangdeck_ref_cli process-pcm --in <in.bin> --out <out.bin> "
                 "[--gain-a <u16>] [--gain-b <u16>] [--master <u16>] [--xfade <u16>] [--snap] [--shift <k>]\n"
              << "  tangdeck_ref_cli process-sweep --in <in.bin> --ctrl <ctrl.bin> --out <out.bin> [--snap] [--shift <k>]\n"
              << "  tangdeck_ref_cli process-dsp --in <in.bin> --out <out.bin> [--ctrl <dsp_ctrl.bin>] [--snap] ...\n"
              << "  tangdeck_ref_cli replay-session --deck-a <a.wav|bin> --deck-b <b.wav|bin> --events <ev.bin> --frames <n> --out <out.wav|bin>\n"
              << "  tangdeck_ref_cli interp-eval --in <in.bin> --speed-q24 <u32> --out <out.bin>\n"
              << "  tangdeck_ref_cli limiter-sweep [--step <u32>]\n";
}

uint16_t parse_u16(const std::string& s) {
    const unsigned long v = std::stoul(s, nullptr, 0);
    return static_cast<uint16_t>(v & 0xFFFFUL);
}

unsigned parse_uint(const std::string& s) {
    return static_cast<unsigned>(std::stoul(s, nullptr, 0));
}

int cmd_selftest() {
    // RNE ties
    if (rne_shift_s64(1, 1) != 0 || rne_shift_s64(3, 1) != 2 ||
        rne_shift_s64(-1, 1) != 0 || rne_shift_s64(-3, 1) != -2 ||
        rne_shift_s64(-5, 1) != -2) {
        std::cerr << "RNE tie check failed\n";
        return 1;
    }

    // Smoother exact convergence
    ParamSmoother sm(0x0000, 6);
    sm.set_target(0xFFFF);
    for (int i = 0; i < 600; ++i) {
        sm.step();
    }
    if (sm.value() != 0xFFFF) {
        std::cerr << "Smoother up convergence failed\n";
        return 1;
    }

    // Xfade endpoints and center
    const auto x0 = eval_xfade_lut(0x0000);
    const auto xc = eval_xfade_lut(0x8000);
    const auto x1 = eval_xfade_lut(0xFFFF);
    if (x0.gain_a != 32768 || x0.gain_b != 0 ||
        xc.gain_a != 23170 || xc.gain_b != 23170 ||
        x1.gain_a != 0 || x1.gain_b != 32768) {
        std::cerr << "Xfade LUT check failed\n";
        return 1;
    }

    std::cout << "PASS\n";
    return 0;
}

int cmd_smoother(int argc, char** argv) {
    uint16_t init_v = 0;
    uint16_t target_v = 0x8000;
    unsigned samples = 500;
    unsigned shift_k = 6;

    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--init" && i + 1 < argc) init_v = parse_u16(argv[++i]);
        else if (a == "--target" && i + 1 < argc) target_v = parse_u16(argv[++i]);
        else if (a == "--samples" && i + 1 < argc) samples = parse_uint(argv[++i]);
        else if (a == "--shift" && i + 1 < argc) shift_k = parse_uint(argv[++i]);
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }

    ParamSmoother sm(init_v, shift_k);
    sm.set_target(target_v);
    std::cout << "sample,value\n";
    for (unsigned s = 0; s < samples; ++s) {
        std::cout << s << "," << sm.step() << "\n";
    }
    return 0;
}

int cmd_xfade_sweep(int argc, char** argv) {
    unsigned step = 256;
    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--step" && i + 1 < argc) step = std::max(1U, parse_uint(argv[++i]));
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }
    std::cout << "pos,gain_a,gain_b\n";
    for (uint32_t pos = 0; pos <= 65535U; pos += step) {
        const auto g = eval_xfade_lut(static_cast<uint16_t>(pos));
        std::cout << pos << "," << g.gain_a << "," << g.gain_b << "\n";
    }
    if ((65535U % step) != 0U) {
        const auto g = eval_xfade_lut(0xFFFFU);
        std::cout << 65535U << "," << g.gain_a << "," << g.gain_b << "\n";
    }
    return 0;
}

int cmd_process_pcm(int argc, char** argv) {
    std::string in_path;
    std::string out_path;
    MixerControls ctrl{};
    bool snap = false;
    unsigned shift_k = 6;

    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--in" && i + 1 < argc) in_path = argv[++i];
        else if (a == "--out" && i + 1 < argc) out_path = argv[++i];
        else if (a == "--gain-a" && i + 1 < argc) ctrl.gain_a = parse_u16(argv[++i]);
        else if (a == "--gain-b" && i + 1 < argc) ctrl.gain_b = parse_u16(argv[++i]);
        else if (a == "--master" && i + 1 < argc) ctrl.master_gain = parse_u16(argv[++i]);
        else if (a == "--xfade" && i + 1 < argc) ctrl.xfade_pos = parse_u16(argv[++i]);
        else if (a == "--shift" && i + 1 < argc) shift_k = parse_uint(argv[++i]);
        else if (a == "--snap") snap = true;
        else if (a == "--xfade-linear") ctrl.xfade_linear = true;
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }

    if (in_path.empty() || out_path.empty()) {
        std::cerr << "--in and --out are required\n";
        return 2;
    }

    std::ifstream ifs(in_path, std::ios::binary | std::ios::ate);
    if (!ifs) {
        std::cerr << "Cannot open input: " << in_path << "\n";
        return 1;
    }
    const std::streamsize byte_sz = ifs.tellg();
    ifs.seekg(0);
    if (byte_sz < 0 || (byte_sz % 8) != 0) {
        std::cerr << "Input byte size must be a multiple of 8 bytes (4x int16 per frame)\n";
        return 1;
    }

    const size_t n_frames = static_cast<size_t>(byte_sz / 8);
    std::vector<int16_t> in_buf(n_frames * 4U);
    if (n_frames > 0) {
        ifs.read(reinterpret_cast<char*>(in_buf.data()), byte_sz);
    }

    MixerCore mixer(shift_k);
    if (snap) {
        mixer.reset(ctrl);
    } else {
        mixer.reset(MixerControls{});
        mixer.set_controls(ctrl, false);
    }

    std::vector<int16_t> out_buf(n_frames * 2U);
    for (size_t f = 0; f < n_frames; ++f) {
        const StereoQ15 da{in_buf[f * 4U + 0U], in_buf[f * 4U + 1U]};
        const StereoQ15 db{in_buf[f * 4U + 2U], in_buf[f * 4U + 3U]};
        const MixerOutput y = mixer.process_sample(da, db, snap);
        out_buf[f * 2U + 0U] = y.master_q15.l;
        out_buf[f * 2U + 1U] = y.master_q15.r;
    }

    std::ofstream ofs(out_path, std::ios::binary);
    if (!ofs) {
        std::cerr << "Cannot open output: " << out_path << "\n";
        return 1;
    }
    if (!out_buf.empty()) {
        ofs.write(reinterpret_cast<const char*>(out_buf.data()),
                  static_cast<std::streamsize>(out_buf.size() * sizeof(int16_t)));
    }

    std::cout << "{\"frames\":" << n_frames
              << ",\"clip_l\":" << mixer.clip_count_l()
              << ",\"clip_r\":" << mixer.clip_count_r() << "}\n";
    return 0;
}

int cmd_process_sweep(int argc, char** argv) {
    std::string in_path;
    std::string ctrl_path;
    std::string out_path;
    bool snap = false;
    bool xfade_linear = false;
    unsigned shift_k = 6;

    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--in" && i + 1 < argc) in_path = argv[++i];
        else if (a == "--ctrl" && i + 1 < argc) ctrl_path = argv[++i];
        else if (a == "--out" && i + 1 < argc) out_path = argv[++i];
        else if (a == "--shift" && i + 1 < argc) shift_k = parse_uint(argv[++i]);
        else if (a == "--snap") snap = true;
        else if (a == "--xfade-linear") xfade_linear = true;
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }

    if (in_path.empty() || ctrl_path.empty() || out_path.empty()) {
        std::cerr << "--in, --ctrl, and --out are required\n";
        return 2;
    }

    std::ifstream ifs(in_path, std::ios::binary | std::ios::ate);
    std::ifstream cfs(ctrl_path, std::ios::binary | std::ios::ate);
    if (!ifs || !cfs) {
        std::cerr << "Cannot open input or ctrl file\n";
        return 1;
    }
    const std::streamsize in_sz = ifs.tellg();
    const std::streamsize ctrl_sz = cfs.tellg();
    ifs.seekg(0);
    cfs.seekg(0);
    if (in_sz < 0 || ctrl_sz != in_sz || (in_sz % 8) != 0) {
        std::cerr << "Input and ctrl sizes must match and be multiples of 8 bytes\n";
        return 1;
    }

    const size_t n_frames = static_cast<size_t>(in_sz / 8);
    std::vector<int16_t> in_buf(n_frames * 4U);
    std::vector<uint16_t> ctrl_buf(n_frames * 4U);
    if (n_frames > 0) {
        ifs.read(reinterpret_cast<char*>(in_buf.data()), in_sz);
        cfs.read(reinterpret_cast<char*>(ctrl_buf.data()), ctrl_sz);
    }

    MixerCore mixer(shift_k);
    if (n_frames > 0) {
        mixer.reset(MixerControls{ctrl_buf[0], ctrl_buf[1], ctrl_buf[2], ctrl_buf[3], xfade_linear});
    }

    std::vector<int16_t> out_buf(n_frames * 2U);
    for (size_t f = 0; f < n_frames; ++f) {
        const MixerControls c{
            ctrl_buf[f * 4U + 0U],
            ctrl_buf[f * 4U + 1U],
            ctrl_buf[f * 4U + 2U],
            ctrl_buf[f * 4U + 3U],
            xfade_linear,
        };
        mixer.set_controls(c, snap);
        const StereoQ15 da{in_buf[f * 4U + 0U], in_buf[f * 4U + 1U]};
        const StereoQ15 db{in_buf[f * 4U + 2U], in_buf[f * 4U + 3U]};
        const MixerOutput y = mixer.process_sample(da, db, snap);
        out_buf[f * 2U + 0U] = y.master_q15.l;
        out_buf[f * 2U + 1U] = y.master_q15.r;
    }

    std::ofstream ofs(out_path, std::ios::binary);
    if (!ofs) {
        std::cerr << "Cannot open output: " << out_path << "\n";
        return 1;
    }
    if (!out_buf.empty()) {
        ofs.write(reinterpret_cast<const char*>(out_buf.data()),
                  static_cast<std::streamsize>(out_buf.size() * sizeof(int16_t)));
    }

    std::cout << "{\"frames\":" << n_frames
              << ",\"clip_l\":" << mixer.clip_count_l()
              << ",\"clip_r\":" << mixer.clip_count_r() << "}\n";
    return 0;
}

int cmd_process_dsp(int argc, char** argv) {
    std::string in_path;
    std::string ctrl_path;
    std::string out_path;
    bool snap = false;
    unsigned shift_k = 6;
    MixerControls mix{};
    DeckDspControls da_c{};
    DeckDspControls db_c{};

    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--in" && i + 1 < argc) in_path = argv[++i];
        else if (a == "--ctrl" && i + 1 < argc) ctrl_path = argv[++i];
        else if (a == "--out" && i + 1 < argc) out_path = argv[++i];
        else if (a == "--shift" && i + 1 < argc) shift_k = parse_uint(argv[++i]);
        else if (a == "--snap") snap = true;
        else if (a == "--gain-a" && i + 1 < argc) mix.gain_a = parse_u16(argv[++i]);
        else if (a == "--gain-b" && i + 1 < argc) mix.gain_b = parse_u16(argv[++i]);
        else if (a == "--master" && i + 1 < argc) mix.master_gain = parse_u16(argv[++i]);
        else if (a == "--xfade" && i + 1 < argc) mix.xfade_pos = parse_u16(argv[++i]);
        else if (a == "--xfade-linear") mix.xfade_linear = true;
        else if (a == "--a-low" && i + 1 < argc) da_c.eq_low = parse_u16(argv[++i]);
        else if (a == "--a-mid" && i + 1 < argc) da_c.eq_mid = parse_u16(argv[++i]);
        else if (a == "--a-high" && i + 1 < argc) da_c.eq_high = parse_u16(argv[++i]);
        else if (a == "--a-fpos" && i + 1 < argc) da_c.filter_pos = static_cast<uint8_t>(parse_uint(argv[++i]) & 0x3FU);
        else if (a == "--a-fres" && i + 1 < argc) da_c.filter_res = static_cast<uint8_t>(parse_uint(argv[++i]) & 0x03U);
        else if (a == "--a-bass-kill") da_c.bass_kill = true;
        else if (a == "--a-eq-bypass") da_c.eq_bypass = true;
        else if (a == "--b-low" && i + 1 < argc) db_c.eq_low = parse_u16(argv[++i]);
        else if (a == "--b-mid" && i + 1 < argc) db_c.eq_mid = parse_u16(argv[++i]);
        else if (a == "--b-high" && i + 1 < argc) db_c.eq_high = parse_u16(argv[++i]);
        else if (a == "--b-fpos" && i + 1 < argc) db_c.filter_pos = static_cast<uint8_t>(parse_uint(argv[++i]) & 0x3FU);
        else if (a == "--b-fres" && i + 1 < argc) db_c.filter_res = static_cast<uint8_t>(parse_uint(argv[++i]) & 0x03U);
        else if (a == "--b-bass-kill") db_c.bass_kill = true;
        else if (a == "--b-eq-bypass") db_c.eq_bypass = true;
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }

    if (in_path.empty() || out_path.empty()) {
        std::cerr << "--in and --out are required\n";
        return 2;
    }

    std::ifstream ifs(in_path, std::ios::binary | std::ios::ate);
    if (!ifs) {
        std::cerr << "Cannot open input: " << in_path << "\n";
        return 1;
    }
    const std::streamsize in_sz = ifs.tellg();
    ifs.seekg(0);
    if (in_sz < 0 || (in_sz % 8) != 0) {
        std::cerr << "Input byte size must be a multiple of 8 bytes\n";
        return 1;
    }
    const size_t n_frames = static_cast<size_t>(in_sz / 8);
    std::vector<int16_t> in_buf(n_frames * 4U);
    if (n_frames > 0) {
        ifs.read(reinterpret_cast<char*>(in_buf.data()), in_sz);
    }

    // Optional per-frame schedule: 15 uint16 values (30 bytes) per frame
    std::vector<uint16_t> sched;
    if (!ctrl_path.empty()) {
        std::ifstream cfs(ctrl_path, std::ios::binary | std::ios::ate);
        if (!cfs) {
            std::cerr << "Cannot open ctrl: " << ctrl_path << "\n";
            return 1;
        }
        const std::streamsize c_sz = cfs.tellg();
        cfs.seekg(0);
        if (c_sz != static_cast<std::streamsize>(n_frames * 30U)) {
            std::cerr << "DSP ctrl schedule must be n_frames * 30 bytes\n";
            return 1;
        }
        sched.resize(n_frames * 15U);
        if (n_frames > 0) {
            cfs.read(reinterpret_cast<char*>(sched.data()), c_sz);
        }
    }

    auto parse_rec = [](const uint16_t* r, MixerControls& m, DeckDspControls& a, DeckDspControls& b) {
        m = MixerControls{r[0], r[1], r[2], r[3], (r[4] & 1U) != 0};
        a = DeckDspControls{r[5], r[6], r[7], static_cast<uint8_t>(r[8] & 0x3FU), static_cast<uint8_t>((r[8] >> 8) & 0x03U), (r[9] & 1U) != 0, (r[9] & 2U) != 0};
        b = DeckDspControls{r[10], r[11], r[12], static_cast<uint8_t>(r[13] & 0x3FU), static_cast<uint8_t>((r[13] >> 8) & 0x03U), (r[14] & 1U) != 0, (r[14] & 2U) != 0};
    };

    Phase3bPipeline pipe(shift_k);
    if (!sched.empty() && n_frames > 0) {
        parse_rec(sched.data(), mix, da_c, db_c);
        pipe.reset(da_c, db_c, mix);
    } else if (snap) {
        pipe.reset(da_c, db_c, mix);
    } else {
        pipe.reset();
        pipe.set_mixer(mix, false);
        pipe.set_deck_a(da_c, false);
        pipe.set_deck_b(db_c, false);
    }

    std::vector<int16_t> out_buf(n_frames * 2U);
    for (size_t f = 0; f < n_frames; ++f) {
        if (!sched.empty()) {
            parse_rec(&sched[f * 15U], mix, da_c, db_c);
            pipe.set_mixer(mix, snap);
            pipe.set_deck_a(da_c, snap);
            pipe.set_deck_b(db_c, snap);
        }
        const StereoQ15 da{in_buf[f * 4U + 0U], in_buf[f * 4U + 1U]};
        const StereoQ15 db{in_buf[f * 4U + 2U], in_buf[f * 4U + 3U]};
        const MixerOutput y = pipe.process_sample(da, db, snap);
        out_buf[f * 2U + 0U] = y.master_q15.l;
        out_buf[f * 2U + 1U] = y.master_q15.r;
    }

    std::ofstream ofs(out_path, std::ios::binary);
    if (!ofs) {
        std::cerr << "Cannot open output: " << out_path << "\n";
        return 1;
    }
    if (!out_buf.empty()) {
        ofs.write(reinterpret_cast<const char*>(out_buf.data()),
                  static_cast<std::streamsize>(out_buf.size() * sizeof(int16_t)));
    }

    std::cout << "{\"frames\":" << n_frames
              << ",\"clip_l\":" << pipe.clip_count_l()
              << ",\"clip_r\":" << pipe.clip_count_r() << "}\n";
    return 0;
}

bool ends_with_ci(const std::string& s, const char* suf) {
    const size_t sl = s.size();
    const size_t fl = std::strlen(suf);
    if (sl < fl) return false;
    for (size_t i = 0; i < fl; ++i) {
        char a = s[sl - fl + i];
        char b = suf[i];
        if (a >= 'A' && a <= 'Z') a = static_cast<char>(a + ('a' - 'A'));
        if (b >= 'A' && b <= 'Z') b = static_cast<char>(b + ('a' - 'A'));
        if (a != b) return false;
    }
    return true;
}

uint32_t read_le32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8U) |
           (static_cast<uint32_t>(p[2]) << 16U) | (static_cast<uint32_t>(p[3]) << 24U);
}

uint16_t read_le16(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8U);
}

bool load_stereo_file(const std::string& path, std::vector<StereoQ15>& out) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs) return false;
    const std::streamsize sz = ifs.tellg();
    ifs.seekg(0);
    if (sz < 0) return false;
    std::vector<uint8_t> raw(static_cast<size_t>(sz));
    if (sz > 0) ifs.read(reinterpret_cast<char*>(raw.data()), sz);

    if (ends_with_ci(path, ".wav")) {
        if (raw.size() < 44 || std::memcmp(raw.data(), "RIFF", 4) != 0 ||
            std::memcmp(raw.data() + 8, "WAVE", 4) != 0) {
            return false;
        }
        size_t pos = 12;
        uint16_t fmt_tag = 0, ch = 0, bps = 0;
        size_t data_off = 0, data_sz = 0;
        while (pos + 8 <= raw.size()) {
            const uint32_t csz = read_le32(&raw[pos + 4]);
            if (std::memcmp(&raw[pos], "fmt ", 4) == 0 && csz >= 16 && pos + 8 + csz <= raw.size()) {
                fmt_tag = read_le16(&raw[pos + 8]);
                ch      = read_le16(&raw[pos + 10]);
                bps     = read_le16(&raw[pos + 22]);
            } else if (std::memcmp(&raw[pos], "data", 4) == 0 && pos + 8 + csz <= raw.size()) {
                data_off = pos + 8;
                data_sz  = csz;
            }
            pos += 8 + csz + (csz & 1U);
        }
        if (fmt_tag != 1 || ch != 2 || bps != 16 || data_off == 0 || (data_sz % 4) != 0) {
            return false;
        }
        const size_t nf = data_sz / 4U;
        out.resize(nf);
        for (size_t i = 0; i < nf; ++i) {
            out[i].l = static_cast<int16_t>(read_le16(&raw[data_off + i * 4U]));
            out[i].r = static_cast<int16_t>(read_le16(&raw[data_off + i * 4U + 2U]));
        }
        return true;
    }

    if ((raw.size() % 4U) != 0) return false;
    const size_t nf = raw.size() / 4U;
    out.resize(nf);
    for (size_t i = 0; i < nf; ++i) {
        out[i].l = static_cast<int16_t>(read_le16(&raw[i * 4U]));
        out[i].r = static_cast<int16_t>(read_le16(&raw[i * 4U + 2U]));
    }
    return true;
}

bool write_stereo_file(const std::string& path, const std::vector<StereoQ15>& frames) {
    std::ofstream ofs(path, std::ios::binary);
    if (!ofs) return false;
    const uint32_t data_sz = static_cast<uint32_t>(frames.size() * 4U);
    if (ends_with_ci(path, ".wav")) {
        uint8_t hdr[44]{};
        std::memcpy(hdr, "RIFF", 4);
        const uint32_t riff_sz = 36U + data_sz;
        hdr[4] = static_cast<uint8_t>(riff_sz & 0xFFU);
        hdr[5] = static_cast<uint8_t>((riff_sz >> 8U) & 0xFFU);
        hdr[6] = static_cast<uint8_t>((riff_sz >> 16U) & 0xFFU);
        hdr[7] = static_cast<uint8_t>((riff_sz >> 24U) & 0xFFU);
        std::memcpy(hdr + 8, "WAVEfmt ", 8);
        hdr[16] = 16; hdr[20] = 1; hdr[22] = 2;
        const uint32_t sr = 48000U;
        hdr[24] = static_cast<uint8_t>(sr & 0xFFU);
        hdr[25] = static_cast<uint8_t>((sr >> 8U) & 0xFFU);
        const uint32_t br = sr * 4U;
        hdr[28] = static_cast<uint8_t>(br & 0xFFU);
        hdr[29] = static_cast<uint8_t>((br >> 8U) & 0xFFU);
        hdr[30] = static_cast<uint8_t>((br >> 16U) & 0xFFU);
        hdr[32] = 4; hdr[34] = 16;
        std::memcpy(hdr + 36, "data", 4);
        hdr[40] = static_cast<uint8_t>(data_sz & 0xFFU);
        hdr[41] = static_cast<uint8_t>((data_sz >> 8U) & 0xFFU);
        hdr[42] = static_cast<uint8_t>((data_sz >> 16U) & 0xFFU);
        hdr[43] = static_cast<uint8_t>((data_sz >> 24U) & 0xFFU);
        ofs.write(reinterpret_cast<const char*>(hdr), 44);
    }
    if (!frames.empty()) {
        std::vector<uint8_t> bytes(data_sz);
        for (size_t i = 0; i < frames.size(); ++i) {
            const uint16_t ul = static_cast<uint16_t>(frames[i].l);
            const uint16_t ur = static_cast<uint16_t>(frames[i].r);
            bytes[i * 4U + 0U] = static_cast<uint8_t>(ul & 0xFFU);
            bytes[i * 4U + 1U] = static_cast<uint8_t>((ul >> 8U) & 0xFFU);
            bytes[i * 4U + 2U] = static_cast<uint8_t>(ur & 0xFFU);
            bytes[i * 4U + 3U] = static_cast<uint8_t>((ur >> 8U) & 0xFFU);
        }
        ofs.write(reinterpret_cast<const char*>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
    }
    return true;
}

int cmd_replay_session(int argc, char** argv) {
    std::string da_path, db_path, ev_path, out_path;
    uint32_t num_frames = 0;

    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--deck-a" && i + 1 < argc) da_path = argv[++i];
        else if (a == "--deck-b" && i + 1 < argc) db_path = argv[++i];
        else if (a == "--events" && i + 1 < argc) ev_path = argv[++i];
        else if (a == "--frames" && i + 1 < argc) num_frames = static_cast<uint32_t>(std::stoul(argv[++i], nullptr, 0));
        else if (a == "--out" && i + 1 < argc) out_path = argv[++i];
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }

    if (da_path.empty() || db_path.empty() || ev_path.empty() || out_path.empty()) {
        std::cerr << "--deck-a, --deck-b, --events, --frames, and --out are required\n";
        return 2;
    }

    std::vector<StereoQ15> da, db;
    if (!load_stereo_file(da_path, da) || !load_stereo_file(db_path, db)) {
        std::cerr << "Failed to load Deck A or Deck B 16-bit 48kHz stereo input\n";
        return 1;
    }

    std::ifstream efs(ev_path, std::ios::binary | std::ios::ate);
    if (!efs) {
        std::cerr << "Cannot open events: " << ev_path << "\n";
        return 1;
    }
    const std::streamsize esz = efs.tellg();
    efs.seekg(0);
    if (esz < 0 || (esz % 16) != 0) {
        std::cerr << "Events file must be a multiple of 16 bytes\n";
        return 1;
    }
    std::vector<uint8_t> eraw(static_cast<size_t>(esz));
    if (esz > 0) efs.read(reinterpret_cast<char*>(eraw.data()), esz);
    const size_t nev = eraw.size() / 16U;
    std::vector<HwEvent128> events(nev);
    for (size_t i = 0; i < nev; ++i) {
        const uint8_t* p = &eraw[i * 16U];
        events[i].frame_idx = read_le32(p + 0U);
        events[i].ev_type   = p[4];
        events[i].sub_id    = p[5];
        events[i].deck_id   = p[6];
        events[i].arg0      = p[7];
        events[i].word2     = read_le32(p + 8U);
        events[i].word3     = read_le32(p + 12U);
    }

    Phase4Engine eng;
    const Phase4ReplayResult res = eng.replay(da, db, events, num_frames);
    if (!write_stereo_file(out_path, res.mix_out)) {
        std::cerr << "Cannot write output: " << out_path << "\n";
        return 1;
    }

    std::cout << "{\"frames\":" << res.mix_out.size()
              << ",\"crc32\":\"0x" << std::hex << std::uppercase << std::setw(8) << std::setfill('0') << res.crc32 << std::dec << "\""
              << ",\"clip_l\":" << res.clip_l
              << ",\"clip_r\":" << res.clip_r << "}\n";
    return 0;
}

int cmd_interp_eval(int argc, char** argv) {
    std::string in_path, out_path;
    uint32_t speed_q24 = kSpeedUnityQ24;
    uint32_t out_frames = 0;
    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--in" && i + 1 < argc) in_path = argv[++i];
        else if (a == "--out" && i + 1 < argc) out_path = argv[++i];
        else if (a == "--speed-q24" && i + 1 < argc) speed_q24 = static_cast<uint32_t>(std::stoul(argv[++i], nullptr, 0));
        else if (a == "--frames" && i + 1 < argc) out_frames = static_cast<uint32_t>(std::stoul(argv[++i], nullptr, 0));
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }
    std::vector<StereoQ15> buf;
    if (in_path.empty() || out_path.empty() || !load_stereo_file(in_path, buf)) {
        std::cerr << "Invalid --in or --out\n";
        return 2;
    }
    if (out_frames == 0) out_frames = static_cast<uint32_t>(buf.size());
    DeckEngine dk;
    dk.load_track(buf);
    dk.reset();
    dk.set_speed(speed_q24, true);
    dk.seek(0);
    dk.play();
    std::vector<StereoQ15> out(out_frames);
    for (uint32_t i = 0; i < out_frames; ++i) {
        out[i] = dk.step_sample(true);
    }
    if (!write_stereo_file(out_path, out)) return 1;
    std::cout << "{\"frames\":" << out.size() << "}\n";
    return 0;
}

int cmd_limiter_sweep(int argc, char** argv) {
    uint32_t step = 32768U;
    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--step" && i + 1 < argc) step = std::max(1U, parse_uint(argv[++i]));
        else {
            std::cerr << "Unknown argument: " << a << "\n";
            return 2;
        }
    }
    std::cout << "in_q23,out_q23,out_q15,gr_q15\n";
    MasterSoftLimiter lim;
    for (uint32_t x = 0; x <= 8388607U; x += step) {
        lim.reset(true);
        const auto y = lim.process_sample(static_cast<int32_t>(x), 0);
        std::cout << x << "," << y.l_q23 << "," << y.q15.l << "," << y.gr_q15 << "\n";
    }
    if ((8388607U % step) != 0U) {
        lim.reset(true);
        const auto y = lim.process_sample(8388607, 0);
        std::cout << 8388607 << "," << y.l_q23 << "," << y.q15.l << "," << y.gr_q15 << "\n";
    }
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        print_usage();
        return 2;
    }
    const std::string cmd = argv[1];
    if (cmd == "selftest") return cmd_selftest();
    if (cmd == "smoother") return cmd_smoother(argc, argv);
    if (cmd == "xfade-sweep") return cmd_xfade_sweep(argc, argv);
    if (cmd == "process-pcm") return cmd_process_pcm(argc, argv);
    if (cmd == "process-sweep") return cmd_process_sweep(argc, argv);
    if (cmd == "process-dsp") return cmd_process_dsp(argc, argv);
    if (cmd == "replay-session") return cmd_replay_session(argc, argv);
    if (cmd == "interp-eval") return cmd_interp_eval(argc, argv);
    if (cmd == "limiter-sweep") return cmd_limiter_sweep(argc, argv);

    print_usage();
    return 2;
}
