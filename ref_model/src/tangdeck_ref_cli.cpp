#include "tangdeck_ref/fixed_point.hpp"
#include "tangdeck_ref/mixer_core.hpp"

#include <cstdint>
#include <cstdlib>
#include <fstream>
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
              << "  tangdeck_ref_cli process-sweep --in <in.bin> --ctrl <ctrl.bin> --out <out.bin> [--snap] [--shift <k>]\n";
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

    print_usage();
    return 2;
}
