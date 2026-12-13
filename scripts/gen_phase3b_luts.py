from __future__ import annotations

import math
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SV_OUT = ROOT / "rtl" / "dsp" / "eq_filter_luts.svh"
HPP_OUT = ROOT / "ref_model" / "include" / "tangdeck_ref" / "eq_filter_luts.hpp"

FS = 48_000.0
Q30_SCALE = 1 << 30
Q30_MIN = -(1 << 31)
Q30_MAX = (1 << 31) - 1

Q_LEVELS = [math.sqrt(0.5), math.sqrt(2.0), 2.5, 4.0]


def quant_q30(val: float) -> int:
    q = int(round(val * Q30_SCALE))
    if q < Q30_MIN or q > Q30_MAX:
        raise ValueError(f"Q2.30 overflow for {val}: {q}")
    return q


def check_pole_stability(neg_a1_f: float, neg_a2_f: float, label: str) -> None:
    a1 = -neg_a1_f
    a2 = -neg_a2_f
    # Jury stability criterion for 1 + a1*z^-1 + a2*z^-2
    if not (abs(a2) < 1.0 and (1.0 + a1 + a2) > 0.0 and (1.0 - a1 + a2) > 0.0):
        raise ValueError(f"Unstable poles in {label}: a1={a1}, a2={a2}")


def make_rbj_biquad(kind: str, fc: float, q: float) -> tuple[int, int, int, int, int]:
    w0 = 2.0 * math.pi * fc / FS
    cos_w = math.cos(w0)
    sin_w = math.sin(w0)
    alpha = sin_w / (2.0 * q)
    a0 = 1.0 + alpha
    a1 = -2.0 * cos_w / a0
    a2 = (1.0 - alpha) / a0

    if kind == "lp":
        b0 = (1.0 - cos_w) * 0.5 / a0
        b1 = (1.0 - cos_w) / a0
        b2 = b0
    elif kind == "hp":
        b0 = (1.0 + cos_w) * 0.5 / a0
        b1 = -(1.0 + cos_w) / a0
        b2 = b0
    elif kind == "nhp":
        b0 = -((1.0 + cos_w) * 0.5 / a0)
        b1 = (1.0 + cos_w) / a0
        b2 = b0
    else:
        raise ValueError(kind)

    neg_a1 = -a1
    neg_a2 = -a2
    check_pole_stability(neg_a1, neg_a2, f"{kind}@{fc}Hz")
    return tuple(quant_q30(v) for v in (b0, b1, b2, neg_a1, neg_a2))  # type: ignore[return-value]


def make_ap1(fc: float) -> tuple[int, int, int, int, int]:
    k = math.tan(math.pi * fc / FS)
    p = (k - 1.0) / (k + 1.0)
    check_pole_stability(-p, 0.0, f"ap1@{fc}Hz")
    return tuple(quant_q30(v) for v in (p, 1.0, 0.0, -p, 0.0))  # type: ignore[return-value]


def freq_mag_db(coeffs: tuple[int, int, int, int, int], f_hz: float) -> float:
    b0, b1, b2, na1, na2 = [c / Q30_SCALE for c in coeffs]
    w = 2.0 * math.pi * f_hz / FS
    z1 = complex(math.cos(-w), math.sin(-w))
    z2 = z1 * z1
    h = (b0 + b1 * z1 + b2 * z2) / (1.0 - na1 * z1 - na2 * z2)
    return 20.0 * math.log10(max(1e-12, abs(h)))


def main() -> None:
    # 5 Fixed LR2 Crossover Biquads (Q = 0.5 -> exact 1st-order all-pass flat sum)
    xover = [
        ("B0_LP_250",  make_rbj_biquad("lp",  250.0,  0.5)),
        ("B1_NHP_250", make_rbj_biquad("nhp", 250.0,  0.5)),
        ("B2_AP_2500", make_ap1(2500.0)),
        ("B3_LP_2500", make_rbj_biquad("lp",  2500.0, 0.5)),
        ("B4_NHP_2500", make_rbj_biquad("nhp", 2500.0, 0.5)),
    ]

    # Verify unity crossover flatness across 10 Hz..22 kHz
    max_flat_err_db = 0.0
    for idx in range(1, 220):
        f = idx * 100.0
        w = 2.0 * math.pi * f / FS
        z1 = complex(math.cos(-w), math.sin(-w))
        z2 = z1 * z1

        def eval_c(c: tuple[int, int, int, int, int]) -> complex:
            b0, b1, b2, na1, na2 = [v / Q30_SCALE for v in c]
            return (b0 + b1 * z1 + b2 * z2) / (1.0 - na1 * z1 - na2 * z2)

        h_low = eval_c(xover[0][1]) * eval_c(xover[2][1])
        h_mh = eval_c(xover[1][1])
        h_mid = h_mh * eval_c(xover[3][1])
        h_high = h_mh * eval_c(xover[4][1])
        db = 20.0 * math.log10(abs(h_low + h_mid + h_high))
        max_flat_err_db = max(max_flat_err_db, abs(db))
    print(f"[CHECK] Quantized Q2.30 3-band LR2 unity sum max ripple (100Hz..21.9kHz): {max_flat_err_db:.6f} dB")
    assert max_flat_err_db < 0.005

    # 256 Resonant Filter Entries (4 Q levels x 64 pos indices)
    filt_entries: list[tuple[int, int, int, int, int]] = []
    for r_idx, q_val in enumerate(Q_LEVELS):
        for pos in range(64):
            if pos <= 30:
                fc = 80.0 * ((18000.0 / 80.0) ** (pos / 30.0))
                filt_entries.append(make_rbj_biquad("lp", fc, q_val))
            elif pos in (31, 32):
                filt_entries.append((Q30_SCALE, 0, 0, 0, 0))
            else:
                fc = 40.0 * ((12000.0 / 40.0) ** ((pos - 33) / 30.0))
                filt_entries.append(make_rbj_biquad("hp", fc, q_val))

    assert len(filt_entries) == 256

    # Write C++20 header
    hpp_lines = [
        "#pragma once",
        "#include <array>",
        "#include <cstdint>",
        "",
        "namespace tangdeck::ref {",
        "",
        "struct BiquadCoeffsQ30 {",
        "    int32_t b0;",
        "    int32_t b1;",
        "    int32_t b2;",
        "    int32_t neg_a1;",
        "    int32_t neg_a2;",
        "};",
        "",
        "inline constexpr std::array<BiquadCoeffsQ30, 5> kXoverCoeffsQ30 = {{",
    ]
    for name, (b0, b1, b2, na1, na2) in xover:
        hpp_lines.append(f"    {{{b0}, {b1}, {b2}, {na1}, {na2}}}, // {name}")
    hpp_lines += [
        "}};",
        "",
        "inline constexpr std::array<BiquadCoeffsQ30, 256> kFilterLutQ30 = {{",
    ]
    for i, (b0, b1, b2, na1, na2) in enumerate(filt_entries):
        hpp_lines.append(f"    {{{b0}, {b1}, {b2}, {na1}, {na2}}}, // idx {i}")
    hpp_lines += [
        "}};",
        "",
        "}  // namespace tangdeck::ref",
        "",
    ]
    HPP_OUT.write_text("\n".join(hpp_lines), encoding="utf-8")

    # Write SystemVerilog header (ROM lookup functions for Gowin pROM inference)
    sv_lines = [
        "// Auto-generated by scripts/gen_phase3b_luts.py — DO NOT EDIT MANUALLY",
        "// Q2.30 biquad coefficients (unity = 32'sd1073741824)",
        "",
        "function automatic logic signed [31:0] xover_coeff_q30(",
        "    input logic [2:0] sec,",
        "    input logic [2:0] tap",
        ");",
        "    case ({sec, tap})",
    ]
    for s_idx, (name, taps) in enumerate(xover):
        for t_idx, val in enumerate(taps):
            sv_val = f"-32'sd{-val}" if val < 0 else f"32'sd{val}"
            sv_lines.append(f"        6'd{(s_idx << 3) | t_idx}: xover_coeff_q30 = {sv_val}; // {name}[{t_idx}]")
    sv_lines += [
        "        default: xover_coeff_q30 = 32'sd0;",
        "    endcase",
        "endfunction",
        "",
        "localparam logic signed [31:0] FILT_B0_LUT [0:255] = '{",
    ]
    for idx_t, fname in enumerate(["FILT_B0_LUT", "FILT_B1_LUT", "FILT_B2_LUT", "FILT_NA1_LUT", "FILT_NA2_LUT"]):
        if idx_t > 0:
            sv_lines.append(f"localparam logic signed [31:0] {fname} [0:255] = '{{")
        for i, taps in enumerate(filt_entries):
            val = taps[idx_t]
            sv_val = f"-32'sd{-val}" if val < 0 else f"32'sd{val}"
            comma = "," if i < 255 else ""
            sv_lines.append(f"    {sv_val}{comma}")
        sv_lines.append("};")
        sv_lines.append("")

    SV_OUT.write_text("\n".join(sv_lines), encoding="utf-8")
    print(f"[OK] Wrote {HPP_OUT} and {SV_OUT}")


if __name__ == "__main__":
    main()
