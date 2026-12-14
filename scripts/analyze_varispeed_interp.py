"""Quantitative Varispeed Interpolation & Anti-Aliasing Analysis (ZOH vs Linear vs Fixed-Point Cubic Hermite)."""

from __future__ import annotations

import json
import math
import subprocess
import tempfile
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
REF_CLI = ROOT / "artifacts" / "build_ref_model" / "tangdeck_ref_cli.exe"
PLOT_PATH = ROOT / "docs" / "reports" / "plots" / "phase4_varispeed_interpolation.png"
OUT_JSON = ROOT / "artifacts" / "phase4_interp_analysis.json"

FS = 48_000.0


def blackman_harris_4term(n: int) -> np.ndarray:
    k = np.arange(n, dtype=np.float64)
    return (
        0.35875
        - 0.48829 * np.cos(2.0 * math.pi * k / (n - 1))
        + 0.14128 * np.cos(4.0 * math.pi * k / (n - 1))
        - 0.01168 * np.cos(6.0 * math.pi * k / (n - 1))
    )


def zoh_resample(x: np.ndarray, speed: float, n_out: int) -> np.ndarray:
    idx = np.floor(np.arange(n_out) * speed).astype(np.int64)
    idx = np.clip(idx, 0, len(x) - 1)
    return x[idx]


def linear_resample(x: np.ndarray, speed: float, n_out: int) -> np.ndarray:
    pos = np.arange(n_out) * speed
    i0 = np.clip(np.floor(pos).astype(np.int64), 0, len(x) - 2)
    mu = pos - i0
    return (1.0 - mu) * x[i0] + mu * x[i0 + 1]


def hermite4_cpp_resample(x_q15: np.ndarray, speed_q24: int, n_out: int) -> np.ndarray:
    with tempfile.TemporaryDirectory() as td:
        td_p = Path(td)
        in_bin = td_p / "in.bin"
        out_bin = td_p / "out.bin"
        st = np.column_stack([x_q15, np.zeros_like(x_q15)]).astype(np.int16)
        in_bin.write_bytes(st.tobytes())
        subprocess.run(
            [str(REF_CLI), "interp-eval", "--in", str(in_bin), "--speed-q24", str(speed_q24), "--frames", str(n_out), "--out", str(out_bin)],
            check=True,
            capture_output=True,
        )
        y = np.frombuffer(out_bin.read_bytes(), dtype=np.int16).reshape(-1, 2)[:, 0]
        return y.astype(np.float64)


def measure_tone_metrics(f_in: float, speed: float, method: str) -> dict:
    n_in = 16384
    n_out = 8192
    amp = 24000.0
    n = np.arange(n_in, dtype=np.float64)
    x_f = amp * np.sin(2.0 * math.pi * f_in * n / FS)
    x_q15 = np.rint(x_f).astype(np.int16)

    if method == "zoh":
        y = zoh_resample(x_q15.astype(np.float64), speed, n_out)
    elif method == "linear":
        y = linear_resample(x_q15.astype(np.float64), speed, n_out)
    else:
        spd_q24 = int(round(speed * (1 << 24)))
        y = hermite4_cpp_resample(x_q15, spd_q24, n_out)

    ys = y[64 : 64 + 4096]
    win = blackman_harris_4term(len(ys))
    norm_pow = float(np.sum(win ** 2)) * float(len(ys)) * 0.25
    spec = np.fft.rfft(ys * win)
    pow_bins = np.abs(spec) ** 2 / norm_pow
    freqs = np.fft.rfftfreq(len(ys), 1.0 / FS)

    f_target = f_in * speed
    if f_target > FS / 2.0:
        f_alias = abs(f_target - FS * round(f_target / FS))
        idx_sig = int(np.argmin(np.abs(freqs - f_alias)))
    else:
        idx_sig = int(np.argmin(np.abs(freqs - f_target)))

    lo = max(1, idx_sig - 6)
    hi = min(len(pow_bins), idx_sig + 7)
    p_sig = float(np.sum(pow_bins[lo:hi]))

    pow_spur = pow_bins.copy()
    pow_spur[:6] = 0.0
    pow_spur[max(0, idx_sig - 8) : min(len(pow_spur), idx_sig + 9)] = 0.0
    peak_spur_p = float(np.max(pow_spur))
    p_noise = float(np.sum(pow_spur))

    p_ref = amp ** 2
    droop_db = 10.0 * math.log10(max(p_sig, 1e-18) / p_ref)
    sfdr_db = 10.0 * math.log10(max(p_sig, 1e-18) / max(peak_spur_p, 1e-18))
    sinad_db = 10.0 * math.log10(max(p_sig, 1e-18) / max(p_noise, 1e-18))
    return {
        "f_in": f_in,
        "speed": speed,
        "droop_db": droop_db,
        "sfdr_db": sfdr_db,
        "sinad_db": sinad_db,
    }


def main() -> None:
    freqs_sweep = [1000.0, 5000.0, 10000.0, 15000.0, 18000.0, 20000.0]
    methods = ["zoh", "linear", "hermite4_q15"]
    speeds = [0.84, 1.00, 1.16]

    results: dict = {"speeds": {}, "foldover_limit_1_16x_hz": FS / (2.0 * 1.16)}

    for spd in speeds:
        skey = f"{spd:.2f}"
        results["speeds"][skey] = {}
        for m in methods:
            rows = [measure_tone_metrics(f, spd, m) for f in freqs_sweep]
            results["speeds"][skey][m] = rows

    foldover_rows = []
    for f_above in [21500.0, 22500.0]:
        foldover_rows.append(
            {
                "f_in_hz": f_above,
                "f_aliased_hz": abs(f_above * 1.16 - FS),
                "hermite4_q15": measure_tone_metrics(f_above, 1.16, "hermite4_q15"),
            }
        )
    results["foldover_1_16x"] = foldover_rows

    fine_freqs = np.linspace(1000.0, 20000.0, 20)
    curves_droop = {m: [] for m in methods}
    curves_sfdr = {m: [] for m in methods}
    for f in fine_freqs:
        for m in methods:
            r = measure_tone_metrics(float(f), 1.08, m)
            curves_droop[m].append(r["droop_db"])
            curves_sfdr[m].append(r["sfdr_db"])

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(results, indent=2), encoding="utf-8")

    PLOT_PATH.parent.mkdir(parents=True, exist_ok=True)
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(11.5, 4.6))
    lbls = {"zoh": "Zero-Order Hold", "linear": "Linear", "hermite4_q15": "4-pt Cubic Hermite (Fixed-Pt RTL/C++20)"}
    cols = {"zoh": "#9E2A2B", "linear": "#E09F3E", "hermite4_q15": "#0B6E4F"}

    for m in methods:
        ax1.plot(fine_freqs / 1000.0, curves_droop[m], marker="o", markersize=3.5, linewidth=1.8, color=cols[m], label=lbls[m])
        ax2.plot(fine_freqs / 1000.0, curves_sfdr[m], marker="o", markersize=3.5, linewidth=1.8, color=cols[m], label=lbls[m])

    ax1.set_title("Passband Droop @ 1.08x Varispeed (48 kHz)")
    ax1.set_xlabel("Input Frequency (kHz)")
    ax1.set_ylabel("Magnitude Response (dB)")
    ax1.set_ylim(-6.0, 0.5)
    ax1.grid(True, linestyle="--", alpha=0.35)
    ax1.legend(loc="lower left", fontsize=8.5)

    ax2.set_title("Out-of-Band Imaging Rejection (SFDR @ 1.08x)")
    ax2.set_xlabel("Input Frequency (kHz)")
    ax2.set_ylabel("Imaging Rejection / SFDR (dB)")
    ax2.set_ylim(0.0, 100.0)
    ax2.grid(True, linestyle="--", alpha=0.35)
    ax2.legend(loc="upper right", fontsize=8.5)

    fig.tight_layout()
    fig.savefig(PLOT_PATH, dpi=150)
    plt.close(fig)
    print("Wrote:", PLOT_PATH)
    for m in methods:
        r20 = results["speeds"]["1.16"][m][-1]
        r10 = results["speeds"]["1.16"][m][2]
        r5 = results["speeds"]["1.16"][m][1]
        print(f"[1.16x] {m:13s}: 5kHz droop={r5['droop_db']:+.2f}dB SFDR={r5['sfdr_db']:.2f}dB | 10kHz droop={r10['droop_db']:+.2f}dB SFDR={r10['sfdr_db']:.2f}dB | 20kHz droop={r20['droop_db']:+.2f}dB SFDR={r20['sfdr_db']:.2f}dB")


if __name__ == "__main__":
    main()
