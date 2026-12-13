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
CLI = ROOT / "artifacts" / "build_ref_model" / "tangdeck_ref_cli.exe"
PLOT_OUT = ROOT / "docs" / "reports" / "plots" / "phase3b_eq_filter_response.png"
METRICS_OUT = ROOT / "artifacts" / "bench" / "phase3b_ref_metrics.json"

FS = 48_000.0


def run_cli_dsp(
    deck_a: np.ndarray,
    extra_args: list[str],
) -> tuple[np.ndarray, dict]:
    n = deck_a.shape[0]
    in_buf = np.zeros((n, 4), dtype="<i2")
    in_buf[:, 0:2] = deck_a
    with tempfile.TemporaryDirectory() as td:
        in_p = Path(td) / "in.bin"
        out_p = Path(td) / "out.bin"
        in_p.write_bytes(in_buf.tobytes(order="C"))
        cmd = [
            str(CLI),
            "process-dsp",
            "--in", str(in_p),
            "--out", str(out_p),
            "--xfade", "0",
            "--snap",
            *extra_args,
        ]
        proc = subprocess.run(cmd, check=True, capture_output=True, text=True)
        stats = json.loads(proc.stdout.strip().splitlines()[-1])
        out = np.frombuffer(out_p.read_bytes(), dtype="<i2").reshape((n, 2)).copy()
        return out, stats


def measure_freq_curve(freqs: np.ndarray, extra_args: list[str], amp: float = 0.5) -> np.ndarray:
    mags_db = []
    n_skip = 4800
    n_eval = 4800
    n_total = n_skip + n_eval
    win = np.hanning(n_eval)
    t = np.arange(n_total, dtype=np.float64) / FS
    for f in freqs:
        x = np.rint(32767.0 * amp * np.sin(2.0 * np.pi * f * t)).astype("<i2")
        da = np.column_stack((x, x))
        y, _ = run_cli_dsp(da, extra_args)
        ref_rms = np.sqrt(np.mean((x[n_skip:].astype(np.float64) * win) ** 2))
        out_rms = np.sqrt(np.mean((y[n_skip:, 0].astype(np.float64) * win) ** 2))
        mags_db.append(20.0 * math.log10(max(1e-7, out_rms / max(1e-7, ref_rms))))
    return np.array(mags_db, dtype=np.float64)


def measure_1k_snr_thdn(extra_args: list[str]) -> tuple[float, float]:
    # Coherent bin at 1000 Hz in 4096-point Hann/rectangular? Use exact coherent freq f = 937.5 Hz (80 * 48000 / 4096)
    n_fft = 4096
    n_settle = 2048
    f_bin = 80
    f0 = f_bin * FS / n_fft  # 937.5 Hz exact coherent bin
    t = np.arange(n_settle + n_fft, dtype=np.float64) / FS
    x = np.rint(32767.0 * 0.9 * np.sin(2.0 * np.pi * f0 * t)).astype("<i2")
    da = np.column_stack((x, x))
    y, _ = run_cli_dsp(da, extra_args)
    seg = y[n_settle:, 0].astype(np.float64) / 32768.0
    spec = np.fft.rfft(seg) / (n_fft / 2.0)
    p = np.abs(spec) ** 2
    p[0] = 0.0  # exclude DC
    sig_p = float(p[f_bin])
    harm_bins = {f_bin * h for h in range(2, 12) if f_bin * h < len(p)}
    noise_only = float(np.sum([p[k] for k in range(1, len(p)) if k != f_bin and k not in harm_bins]))
    tot_err = float(np.sum([p[k] for k in range(1, len(p)) if k != f_bin]))
    snr_db = 10.0 * math.log10(sig_p / max(1e-18, noise_only))
    thdn_db = 10.0 * math.log10(tot_err / max(1e-18, sig_p))
    return snr_db, thdn_db


def main() -> None:
    freqs = np.geomspace(25.0, 20000.0, 48)
    db_flat = measure_freq_curve(freqs, [])
    db_bass_kill = measure_freq_curve(freqs, ["--a-bass-kill"])
    db_low_boost = measure_freq_curve(freqs, ["--a-low", str(0xFFFF)], amp=0.35)
    db_mid_cut = measure_freq_curve(freqs, ["--a-mid", "0"])
    db_high_boost = measure_freq_curve(freqs, ["--a-high", str(0xFFFF)], amp=0.35)
    db_lpf_q0 = measure_freq_curve(freqs, ["--a-fpos", "15", "--a-fres", "0"])
    db_lpf_q3 = measure_freq_curve(freqs, ["--a-fpos", "15", "--a-fres", "3"], amp=0.20)
    db_hpf_q2 = measure_freq_curve(freqs, ["--a-fpos", "48", "--a-fres", "2"], amp=0.25)

    snr_flat, thdn_flat = measure_1k_snr_thdn([])
    snr_bk, thdn_bk = measure_1k_snr_thdn(["--a-bass-kill"])

    # Two-tone Bass Kill test (80 Hz + 2000 Hz)
    t2 = np.arange(4800, dtype=np.float64) / FS
    x_two = np.rint(12000.0 * (np.sin(2.0 * np.pi * 80.0 * t2) + np.sin(2.0 * np.pi * 2000.0 * t2))).astype("<i2")
    y_two, _ = run_cli_dsp(np.column_stack((x_two, x_two)), ["--a-bass-kill"])
    spec_in = np.abs(np.fft.rfft(x_two[2400:].astype(np.float64)))
    spec_out = np.abs(np.fft.rfft(y_two[2400:, 0].astype(np.float64)))
    ff = np.fft.rfftfreq(2400, 1.0 / FS)
    idx80 = int(np.argmin(np.abs(ff - 80.0)))
    idx2k = int(np.argmin(np.abs(ff - 2000.0)))
    bk_80_db = 20.0 * math.log10(max(1e-9, spec_out[idx80] / spec_in[idx80]))
    bk_2k_db = 20.0 * math.log10(max(1e-9, spec_out[idx2k] / spec_in[idx2k]))

    # Zero-input impulse tail (limit cycle test)
    imp = np.zeros((4096, 2), dtype="<i2")
    imp[0] = (32767, -32768)
    y_imp, _ = run_cli_dsp(imp, [])
    tail_max = int(np.max(np.abs(y_imp[3500:])))

    metrics = {
        "flat_max_ripple_db": round(float(np.max(np.abs(db_flat))), 5),
        "bass_kill_80hz_atten_db": round(bk_80_db, 3),
        "bass_kill_2khz_shift_db": round(bk_2k_db, 4),
        "snr_flat_937hz_db": round(snr_flat, 3),
        "thdn_flat_937hz_db": round(thdn_flat, 3),
        "snr_bass_kill_937hz_db": round(snr_bk, 3),
        "thdn_bass_kill_937hz_db": round(thdn_bk, 3),
        "lpf_q3_peak_db": round(float(np.max(db_lpf_q3)), 3),
        "impulse_tail_max_lsb": tail_max,
    }
    METRICS_OUT.parent.mkdir(parents=True, exist_ok=True)
    METRICS_OUT.write_text(json.dumps(metrics, indent=2), encoding="utf-8")
    print("[MEASURED/REF]", json.dumps(metrics))

    assert metrics["flat_max_ripple_db"] < 0.05
    assert metrics["bass_kill_80hz_atten_db"] < -19.0
    assert abs(metrics["bass_kill_2khz_shift_db"]) < 0.25
    assert metrics["snr_flat_937hz_db"] > 92.0
    assert metrics["thdn_flat_937hz_db"] < -90.0
    assert tail_max == 0

    PLOT_OUT.parent.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(1, 2, figsize=(13, 5))
    axes[0].semilogx(freqs, db_flat, label="Unity Flat (0 dB)", linewidth=2.0, color="#1a202c")
    axes[0].semilogx(freqs, db_bass_kill, label="Bass Kill (Low=0)", linewidth=1.8, color="#e53e3e")
    axes[0].semilogx(freqs, db_low_boost, "--", label="Low Boost (+6 dB)", linewidth=1.4)
    axes[0].semilogx(freqs, db_mid_cut, "--", label="Mid Kill (-inf)", linewidth=1.4)
    axes[0].semilogx(freqs, db_high_boost, "--", label="High Boost (+6 dB)", linewidth=1.4)
    axes[0].set_ylim(-45, 10)
    axes[0].set_xlim(25, 20000)
    axes[0].set_title("3-Band LR2 Isolator EQ + Bass Kill (250 Hz / 2500 Hz)")
    axes[0].set_xlabel("Frequency (Hz)")
    axes[0].set_ylabel("Magnitude (dB)")
    axes[0].legend(fontsize=8)
    axes[0].grid(True, which="both", alpha=0.3)

    axes[1].semilogx(freqs, db_flat, label="Bypass (pos=32)", linewidth=1.8, color="#1a202c")
    axes[1].semilogx(freqs, db_lpf_q0, label="LPF pos=15 (Q=0.707)", linewidth=1.6)
    axes[1].semilogx(freqs, db_lpf_q3, label="LPF pos=15 (Q=4.0)", linewidth=1.6)
    axes[1].semilogx(freqs, db_hpf_q2, label="HPF pos=48 (Q=2.5)", linewidth=1.6)
    axes[1].set_ylim(-45, 16)
    axes[1].set_xlim(25, 20000)
    axes[1].set_title("Resonant LPF / HPF DJ Filter Responses")
    axes[1].set_xlabel("Frequency (Hz)")
    axes[1].set_ylabel("Magnitude (dB)")
    axes[1].legend(fontsize=8)
    axes[1].grid(True, which="both", alpha=0.3)

    fig.tight_layout()
    fig.savefig(PLOT_OUT, dpi=150)
    plt.close(fig)
    print(f"[OK] Saved plot to {PLOT_OUT}")


if __name__ == "__main__":
    main()
