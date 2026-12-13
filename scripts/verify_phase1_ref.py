"""Python + C++20 verification suite for TangDeck Phase 1 golden reference model."""

from __future__ import annotations

import csv
import io
import json
import subprocess
import tempfile
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
PLOTS_DIR = ROOT / "docs" / "reports" / "plots"
METRICS_OUT = ROOT / "artifacts" / "phase1_ref_metrics.json"


def find_cli_exe() -> Path:
    candidates = [
        ROOT / "artifacts" / "build_ref_model" / "tangdeck_ref_cli.exe",
        ROOT / "artifacts" / "build_ref_model" / "Release" / "tangdeck_ref_cli.exe",
    ]
    for c in candidates:
        if c.exists():
            return c
    raise FileNotFoundError(f"tangdeck_ref_cli.exe not found in {candidates}")


def run_cli(args: list[str]) -> str:
    exe = find_cli_exe()
    proc = subprocess.run([str(exe), *args], capture_output=True, text=True, check=True)
    return proc.stdout


def verify_smoother() -> dict:
    cases = [
        ("1_lsb", 1000, 1001),
        ("5_lsb", 1000, 1005),
        ("1000_lsb", 1000, 2000),
        ("full_scale", 0, 65535),
    ]
    summary = {}
    trajectories = {}

    for label, a, b in cases:
        up_csv = run_cli(["smoother", "--init", str(a), "--target", str(b), "--samples", "600", "--shift", "6"])
        dn_csv = run_cli(["smoother", "--init", str(b), "--target", str(a), "--samples", "600", "--shift", "6"])

        up_vals = [int(r["value"]) for r in csv.DictReader(io.StringIO(up_csv))]
        dn_vals = [int(r["value"]) for r in csv.DictReader(io.StringIO(dn_csv))]

        assert up_vals[-1] == b, f"{label} up failed to converge: {up_vals[-1]} != {b}"
        assert dn_vals[-1] == a, f"{label} down failed to converge: {dn_vals[-1]} != {a}"

        # Monotonicity, zero overshoot, and exact symmetry
        for i in range(len(up_vals)):
            if i > 0:
                assert up_vals[i] >= up_vals[i - 1], f"{label} non-monotonic up at {i}"
                assert dn_vals[i] <= dn_vals[i - 1], f"{label} non-monotonic down at {i}"
            assert a <= up_vals[i] <= b, f"{label} up overshoot at {i}"
            assert a <= dn_vals[i] <= b, f"{label} down overshoot at {i}"
            assert (up_vals[i] - a) == (b - dn_vals[i]), f"{label} asymmetry at {i}"

        settle_idx = next(i for i, v in enumerate(up_vals) if v == b) + 1
        summary[label] = {"start": a, "end": b, "settling_samples": settle_idx, "final_error_lsb": 0}
        trajectories[label] = (up_vals, dn_vals)

    # Plot smoother trajectories
    PLOTS_DIR.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(1, 2, figsize=(11, 4.2), dpi=140)
    up_fs, dn_fs = trajectories["full_scale"]
    axes[0].plot(up_fs, label="0 -> 65535 (up)", linewidth=1.8)
    axes[0].plot(dn_fs, label="65535 -> 0 (down)", linewidth=1.8, linestyle="--")
    axes[0].set_title("Full-Scale Smoother Convergence (K=6)")
    axes[0].set_xlabel("Sample @ 48 kHz")
    axes[0].set_ylabel("UQ0.16 Code")
    axes[0].grid(True, alpha=0.3)
    axes[0].legend()

    up_5, dn_5 = trajectories["5_lsb"]
    axes[1].step(range(12), up_5[:12], where="post", marker="o", label="1000 -> 1005 (up)")
    axes[1].step(range(12), dn_5[:12], where="post", marker="s", label="1005 -> 1000 (down)")
    axes[1].set_title("Min-1-LSB Exact Convergence (5 LSB Step)")
    axes[1].set_xlabel("Sample @ 48 kHz")
    axes[1].set_ylabel("Value (LSB)")
    axes[1].grid(True, alpha=0.3)
    axes[1].legend()

    fig.tight_layout()
    fig.savefig(PLOTS_DIR / "phase1_ref_smoother.png")
    plt.close(fig)
    return summary


def verify_boundaries_and_rne() -> dict:
    selftest_out = run_cli(["selftest"]).strip()
    assert selftest_out == "PASS", f"CLI selftest failed: {selftest_out}"

    with tempfile.TemporaryDirectory() as td:
        td_path = Path(td)
        in_bin = td_path / "bound_in.bin"
        out_clip_bin = td_path / "bound_clip.bin"
        out_headroom_bin = td_path / "bound_headroom.bin"

        # 2 frames of extreme values (Deck A + Deck B in-phase at center crossfade)
        frames = np.array(
            [
                [32767, -32768, 32767, -32768],
                [32767, -32768, 32767, -32768],
            ],
            dtype="<i2",
        )
        in_bin.write_bytes(frames.tobytes())

        res_clip = json.loads(
            run_cli(
                [
                    "process-pcm",
                    "--in", str(in_bin),
                    "--out", str(out_clip_bin),
                    "--gain-a", "0x8000",
                    "--gain-b", "0x8000",
                    "--master", "0x8000",
                    "--xfade", "0x8000",
                    "--snap",
                ]
            )
        )
        assert res_clip["clip_l"] == 2 and res_clip["clip_r"] == 2
        y_clip = np.frombuffer(out_clip_bin.read_bytes(), dtype="<i2").reshape(-1, 2)
        assert np.all(y_clip[:, 0] == 32767) and np.all(y_clip[:, 1] == -32768)

        # With master = 0x4000 (0.5x), Q10.23 pre-master headroom prevents clipping!
        res_hr = json.loads(
            run_cli(
                [
                    "process-pcm",
                    "--in", str(in_bin),
                    "--out", str(out_headroom_bin),
                    "--gain-a", "0x8000",
                    "--gain-b", "0x8000",
                    "--master", "0x4000",
                    "--xfade", "0x8000",
                    "--snap",
                ]
            )
        )
        assert res_hr["clip_l"] == 0 and res_hr["clip_r"] == 0
        y_hr = np.frombuffer(out_headroom_bin.read_bytes(), dtype="<i2").reshape(-1, 2)
        assert abs(int(y_hr[0, 0]) - 23170) <= 1 and abs(int(y_hr[0, 1]) + 23170) <= 1

    return {"selftest": "PASS", "clip_test_clips": res_clip, "headroom_test_clips": res_hr}


def verify_snr_and_thdn() -> dict:
    fs = 48_000.0
    n_samples = 16384
    bin_sig = 340  # coherent integer cycles (~996.09375 Hz)
    f0 = bin_sig * fs / n_samples
    amp = 32767.0 * (10.0 ** (-1.0 / 20.0))  # -1 dBFS

    t = np.arange(n_samples, dtype=np.float64)
    sine = np.round(amp * np.sin(2.0 * np.pi * bin_sig * t / n_samples)).astype(np.int16)

    frames = np.zeros((n_samples, 4), dtype="<i2")
    frames[:, 0] = sine
    frames[:, 1] = sine

    with tempfile.TemporaryDirectory() as td:
        td_path = Path(td)
        in_bin = td_path / "sine_in.bin"
        out_bin = td_path / "sine_out.bin"
        in_bin.write_bytes(frames.tobytes())

        res = json.loads(
            run_cli(
                [
                    "process-pcm",
                    "--in", str(in_bin),
                    "--out", str(out_bin),
                    "--gain-a", "0x8000",
                    "--gain-b", "0x8000",
                    "--master", "0x8000",
                    "--xfade", "0x0000",
                    "--snap",
                ]
            )
        )
        assert res["clip_l"] == 0 and res["clip_r"] == 0
        y = np.frombuffer(out_bin.read_bytes(), dtype="<i2").reshape(-1, 2)[:, 0].astype(np.float64)

    spec = np.fft.rfft(y)
    mag2 = np.abs(spec) ** 2
    p_sig = mag2[bin_sig]

    harm_bins = [h * bin_sig for h in range(2, 11) if h * bin_sig < len(mag2)]
    p_harm = float(np.sum(mag2[harm_bins]))
    p_dist_noise = float(np.sum(mag2[1:]) - p_sig)
    p_noise = max(1e-30, p_dist_noise - p_harm)

    snr_db = float(10.0 * np.log10(p_sig / p_noise))
    thdn_db = float(10.0 * np.log10(p_dist_noise / p_sig))

    assert snr_db >= 93.0, f"SNR below target: {snr_db:.2f} dB"
    assert thdn_db <= -92.0, f"THD+N above target: {thdn_db:.2f} dB"

    # Plot spectrum
    freqs_khz = np.fft.rfftfreq(n_samples, d=1.0 / fs) / 1000.0
    mag_dbfs = 20.0 * np.log10(np.maximum(np.abs(spec) / (n_samples * 32768.0 / 2.0), 1e-12))
    PLOTS_DIR.mkdir(parents=True, exist_ok=True)
    fig, ax = plt.subplots(figsize=(9.5, 4.2), dpi=140)
    ax.plot(freqs_khz, mag_dbfs, linewidth=0.9)
    ax.set_xlim(0.0, 24.0)
    ax.set_ylim(-145.0, 5.0)
    ax.set_title(f"48 kHz Reference Spectrum (-1 dBFS @ {f0:.2f} Hz) | SNR={snr_db:.2f} dB, THD+N={thdn_db:.2f} dB")
    ax.set_xlabel("Frequency (kHz)")
    ax.set_ylabel("Magnitude (dBFS)")
    ax.grid(True, alpha=0.3)
    fig.tight_layout()
    fig.savefig(PLOTS_DIR / "phase1_ref_spectrum_snr_thdn.png")
    plt.close(fig)

    return {"f0_hz": round(f0, 4), "snr_db": round(snr_db, 3), "thdn_db": round(thdn_db, 3)}


def verify_crossfader_3case() -> dict:
    fs = 48_000.0
    win_len = 512
    n_wins = 64
    n_samples = win_len * n_wins
    amp = 32767.0 * (10.0 ** (-6.0 / 20.0))  # -6 dBFS per deck

    t = np.arange(n_samples, dtype=np.float64)
    # Coherent frequencies inside every 512-sample window (bin 10 and bin 29)
    sig_a = np.round(amp * np.sin(2.0 * np.pi * 10.0 * t / win_len)).astype(np.int16)
    sig_b_uncorr = np.round(amp * np.sin(2.0 * np.pi * 29.0 * t / win_len)).astype(np.int16)
    sig_b_inphase = sig_a.copy()
    sig_b_opposed = (-sig_a.astype(np.int32)).astype(np.int16)

    # Sweep positions 0..65535 with exact 0x8000 at center window
    pos_per_win = np.round(np.linspace(0, 65535, n_wins)).astype(np.uint16)
    pos_per_win[n_wins // 2] = 0x8000
    pos_samples = np.repeat(pos_per_win, win_len)

    ctrl = np.zeros((n_samples, 4), dtype="<u2")
    ctrl[:, 0] = 0x8000
    ctrl[:, 1] = 0x8000
    ctrl[:, 2] = 0x8000
    ctrl[:, 3] = pos_samples

    def run_case(b_sig: np.ndarray) -> tuple[np.ndarray, dict]:
        frames = np.zeros((n_samples, 4), dtype="<i2")
        frames[:, 0] = sig_a
        frames[:, 1] = sig_a
        frames[:, 2] = b_sig
        frames[:, 3] = b_sig
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            in_bin = td_path / "xf_in.bin"
            ctrl_bin = td_path / "xf_ctrl.bin"
            out_bin = td_path / "xf_out.bin"
            in_bin.write_bytes(frames.tobytes())
            ctrl_bin.write_bytes(ctrl.tobytes())
            stats = json.loads(
                run_cli(
                    [
                        "process-sweep",
                        "--in", str(in_bin),
                        "--ctrl", str(ctrl_bin),
                        "--out", str(out_bin),
                        "--snap",
                    ]
                )
            )
            y = np.frombuffer(out_bin.read_bytes(), dtype="<i2").reshape(-1, 2)[:, 0].astype(np.float64)
        return y, stats

    y_uncorr, st_uncorr = run_case(sig_b_uncorr)
    y_inph, st_inph = run_case(sig_b_inphase)
    y_opp, st_opp = run_case(sig_b_opposed)

    assert st_uncorr["clip_l"] == 0 and st_inph["clip_l"] == 0 and st_opp["clip_l"] == 0

    def win_rms_dbfs(y: np.ndarray) -> np.ndarray:
        w = y.reshape(n_wins, win_len)
        rms = np.sqrt(np.mean(w ** 2, axis=1)) / (32768.0 / np.sqrt(2.0))
        return 20.0 * np.log10(np.maximum(rms, 1e-12))

    rms_uncorr = win_rms_dbfs(y_uncorr)
    rms_inph = win_rms_dbfs(y_inph)
    rms_opp = win_rms_dbfs(y_opp)

    flatness_err_db = float(np.max(np.abs(rms_uncorr - (-6.0))))
    assert flatness_err_db < 0.10, f"Uncorrelated flatness error too large: {flatness_err_db:.4f} dB"

    center_boost_db = float(rms_inph[n_wins // 2] - (-6.0))
    assert abs(center_boost_db - 3.0103) < 0.05, f"In-phase center boost error: {center_boost_db:.4f} dB"

    center_slice = y_opp.reshape(n_wins, win_len)[n_wins // 2]
    center_null_max_lsb = int(np.max(np.abs(center_slice)))
    assert center_null_max_lsb == 0, f"Phase-opposed center null nonzero: {center_null_max_lsb}"

    # Plot 3-case crossfader response
    x_norm = pos_per_win.astype(np.float64) / 65535.0
    PLOTS_DIR.mkdir(parents=True, exist_ok=True)
    fig, ax = plt.subplots(figsize=(9.5, 4.5), dpi=140)
    ax.plot(x_norm, rms_uncorr, label=f"Uncorrelated (max dev {flatness_err_db:.3f} dB)", linewidth=2.0)
    ax.plot(x_norm, rms_inph, label=f"Correlated In-Phase (center +{center_boost_db:.2f} dB)", linewidth=1.8)
    ax.plot(x_norm, rms_opp, label="Phase-Opposed (exact 0 LSB center null)", linewidth=1.8, linestyle="--")
    ax.axhline(-6.0, color="gray", linestyle=":", linewidth=1.0, label="-6.0 dBFS reference")
    ax.set_ylim(-60.0, 0.0)
    ax.set_title("Equal-Power Crossfader 3-Case Validation (UQ0.16 Sweep)")
    ax.set_xlabel("Crossfader Position (0.0 = Deck A, 0.5 = Center, 1.0 = Deck B)")
    ax.set_ylabel("Output RMS Level (dBFS)")
    ax.grid(True, alpha=0.3)
    ax.legend(loc="lower right")
    fig.tight_layout()
    fig.savefig(PLOTS_DIR / "phase1_ref_crossfader_3case.png")
    plt.close(fig)

    return {
        "uncorrelated_max_flatness_err_db": round(flatness_err_db, 4),
        "inphase_center_boost_db": round(center_boost_db, 4),
        "phase_opposed_center_max_lsb": center_null_max_lsb,
    }


def main() -> dict:
    metrics = {
        "smoother": verify_smoother(),
        "boundaries": verify_boundaries_and_rne(),
        "spectrum": verify_snr_and_thdn(),
        "crossfader": verify_crossfader_3case(),
    }
    METRICS_OUT.parent.mkdir(parents=True, exist_ok=True)
    METRICS_OUT.write_text(json.dumps(metrics, indent=2), encoding="utf-8")
    print(json.dumps(metrics, indent=2))
    return metrics


if __name__ == "__main__":
    main()
