from __future__ import annotations

import json
import os
import wave
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pytest

from tangdeck.hil_runner import (
    CMD_MIX_CHUNK,
    CMD_SET_CTRL,
    RefCliBackend,
    SerialFpgaBackend,
)

ROOT = Path(__file__).resolve().parents[3]
CLI_EXE = ROOT / "artifacts" / "build_ref_model" / "tangdeck_ref_cli.exe"
AUDIO_DIR = ROOT / "artifacts" / "audio"
PLOT_PATH = ROOT / "docs" / "reports" / "plots" / "phase2_hw_mix_verification.png"
COM_PORT = os.environ.get("TANGDECK_COM_PORT", "COM9")
BAUD_RATE = 3_000_000


def write_stereo_wav(path: Path, samples_q15: np.ndarray, sample_rate: int = 48_000) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    pcm = np.asarray(samples_q15, dtype="<i2")
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm.tobytes(order="C"))


@pytest.fixture(scope="module")
def fpga() -> SerialFpgaBackend:
    backend = SerialFpgaBackend(port=COM_PORT, baud=BAUD_RATE, timeout=1.5)
    backend.open()
    try:
        yield backend
    finally:
        backend.close()


@pytest.fixture(scope="module")
def ref_cli() -> RefCliBackend:
    return RefCliBackend(CLI_EXE)


def test_ping_telemetry_and_bad_crc(fpga: SerialFpgaBackend) -> None:
    info = fpga.ping()
    assert info.hw_id == 0x54443230  # "TD20"
    assert info.proto_ver == 1
    assert info.clk_mhz == 72
    assert info.max_chunk_frames == 12
    assert info.smoother_shift_k == 6

    # Deterministic initial control state + reset telemetry
    applied = fpga.set_ctrl(
        0x6000,
        0x4000,
        0x8000,
        0x4000,
        xfade_linear=False,
        smoother_bypass=True,
        reset_state=True,
        clear_clips=True,
        clear_err_cnts=True,
    )
    assert applied == 0x1E

    # Inject bad CRC on SET_CTRL and MIX_CHUNK -> NACK(0x01) + state untouched
    bad_ctrl_pay = bytes([0xFF] * 9)
    err1, cmd1 = fpga.send_corrupt_packet(CMD_SET_CTRL, bad_ctrl_pay)
    assert (err1, cmd1) == (0x01, CMD_SET_CTRL)

    bad_mix_pay = bytes([0x55] * 8)
    err2, cmd2 = fpga.send_corrupt_packet(CMD_MIX_CHUNK, bad_mix_pay)
    assert (err2, cmd2) == (0x01, CMD_MIX_CHUNK)

    tel = fpga.get_telemetry()
    assert tel.crc_err_cnt == 2
    assert tel.frames_mixed == 0
    assert tel.clip_count_l == 0
    assert tel.clip_count_r == 0
    assert tel.uart_framing_err_cnt == 0
    assert tel.fifo_overflow_cnt == 0

    print(
        f"\n[MEASURED] PING hw_id=0x{info.hw_id:08X} clk={info.clk_mhz}MHz "
        f"max_chunk={info.max_chunk_frames} shift_k={info.smoother_shift_k} "
        f"uptime={info.uptime_sec}s; bad-CRC NACK & state isolation verified."
    )


def test_directed_boundaries_rne_and_clips(
    fpga: SerialFpgaBackend, ref_cli: RefCliBackend
) -> None:
    # Subtest A: Boundary & RNE half-LSB ties across equal-power & linear curves (N=6 and N=12)
    directed_frames = np.array(
        [
            [32767, -32768, 32767, -32768],
            [1, -1, 3, -3],
            [129, -129, 255, -255],
            [-16384, 16384, 8192, -8192],
            [32767, -32768, -32768, 32767],
            [0, 0, 0, 0],
            [17, -19, -23, 29],
            [-32768, 32767, -32768, 32767],
            [1025, -1025, 2049, -2049],
            [4097, -4097, -8191, 8191],
            [256, -256, 512, -512],
            [-1, 1, -1, 1],
        ],
        dtype="<i2",
    )

    for curve_name, is_linear, chk in [("eqpow_N6", False, 6), ("linear_N12", True, 12)]:
        res = fpga.mix_stream(
            directed_frames[:, 0:2],
            directed_frames[:, 2:4],
            np.tile(np.array([0x8001, 0x8001, 0x8001, 0x4001], dtype=np.uint16), (len(directed_frames), 1)),
            xfade_linear=is_linear,
            smoother_bypass=True,
            chunk_frames=chk,
        )
        ref_out, ref_stats = ref_cli.process_pcm(
            directed_frames[:, 0:2],
            directed_frames[:, 2:4],
            0x8001,
            0x8001,
            0x8001,
            0x4001,
            xfade_linear=is_linear,
            snap=True,
        )
        err = np.abs(res.audio_q15.astype(np.int32) - ref_out.astype(np.int32))
        max_err = int(err.max())
        tel = fpga.get_telemetry()
        assert max_err == 0, f"{curve_name} max_err={max_err}"
        assert tel.clip_count_l == ref_stats["clip_l"]
        assert tel.clip_count_r == ref_stats["clip_r"]
        assert tel.crc_err_cnt == 0
        assert tel.uart_framing_err_cnt == 0
        assert tel.fifo_overflow_cnt == 0
        print(
            f"[MEASURED] Directed {curve_name}: frames={len(directed_frames)} "
            f"max_abs_err={max_err} LSB clips=({tel.clip_count_l},{tel.clip_count_r}) "
            f"p50_rtt={res.p50_rtt_ms:.2f}ms"
        )

    # Subtest B: Deliberate overdrive clipping telemetry verification
    ovd_frames = np.array(
        [
            [32767, -32768, 32767, -32768],
            [25000, -25000, 25000, -25000],
            [18000, 18000, 18000, 18000],
            [-20000, -20000, -20000, -20000],
            [1000, -1000, 1000, -1000],
            [0, 0, 0, 0],
        ],
        dtype="<i2",
    )
    res_ovd = fpga.mix_stream(
        ovd_frames[:, 0:2],
        ovd_frames[:, 2:4],
        np.tile(np.array([0xFFFF, 0xFFFF, 0xFFFF, 0x8000], dtype=np.uint16), (len(ovd_frames), 1)),
        xfade_linear=False,
        smoother_bypass=True,
        chunk_frames=6,
    )
    ref_ovd, ref_ovd_stats = ref_cli.process_pcm(
        ovd_frames[:, 0:2],
        ovd_frames[:, 2:4],
        0xFFFF,
        0xFFFF,
        0xFFFF,
        0x8000,
        xfade_linear=False,
        snap=True,
    )
    assert int(np.abs(res_ovd.audio_q15.astype(np.int32) - ref_ovd.astype(np.int32)).max()) == 0
    tel_ovd = fpga.get_telemetry()
    assert tel_ovd.clip_count_l == ref_ovd_stats["clip_l"] and tel_ovd.clip_count_l > 0
    assert tel_ovd.clip_count_r == ref_ovd_stats["clip_r"] and tel_ovd.clip_count_r > 0
    assert tel_ovd.frames_mixed == len(ovd_frames)


def test_real_dual_deck_stereo_audio_mix_wav(
    fpga: SerialFpgaBackend, ref_cli: RefCliBackend
) -> None:
    fs = 48_000
    duration_sec = 2.0
    n_frames = int(fs * duration_sec)  # 96,000 stereo frames
    t = np.arange(n_frames, dtype=np.float64) / fs

    # Deck A: warm harmonic chord + bass pulse (stereo panned)
    bass_env = 0.55 + 0.45 * np.maximum(0.0, np.sin(2.0 * np.pi * 2.0 * t))
    a_base = bass_env * (
        0.42 * np.sin(2.0 * np.pi * 110.0 * t)
        + 0.25 * np.sin(2.0 * np.pi * 220.0 * t + 0.4)
        + 0.16 * np.sin(2.0 * np.pi * 329.63 * t)
    )
    a_shimmer = 0.12 * np.sin(2.0 * np.pi * 659.25 * t)
    deck_a_l = np.clip(np.rint(32767.0 * (0.95 * a_base + a_shimmer)), -32768, 32767).astype("<i2")
    deck_a_r = np.clip(np.rint(32767.0 * (0.85 * a_base - 0.8 * a_shimmer)), -32768, 32767).astype("<i2")
    deck_a = np.column_stack((deck_a_l, deck_a_r))

    # Deck B: contrasting melodic fifth + rhythmic pulse (opposite stereo shimmer)
    beat_env = np.exp(-((t * 4.0) % 1.0) * 5.0)
    b_lead = (0.35 + 0.55 * beat_env) * (
        0.40 * np.sin(2.0 * np.pi * 261.63 * t)
        + 0.28 * np.sin(2.0 * np.pi * 392.00 * t + 0.2)
        + 0.18 * np.sin(2.0 * np.pi * 523.25 * t)
    )
    b_air = 0.14 * np.cos(2.0 * np.pi * 783.99 * t)
    deck_b_l = np.clip(np.rint(32767.0 * (0.85 * b_lead - b_air)), -32768, 32767).astype("<i2")
    deck_b_r = np.clip(np.rint(32767.0 * (0.95 * b_lead + 0.9 * b_air)), -32768, 32767).astype("<i2")
    deck_b = np.column_stack((deck_b_l, deck_b_r))

    # Dynamic DJ crossfader & gain automation updated every 480 frames (10 ms)
    block = 480
    n_blocks = n_frames // block
    ctrl = np.zeros((n_frames, 4), dtype=np.uint16)
    for blk in range(n_blocks):
        u = blk / max(1, n_blocks - 1)
        gain_a = int(round(0x8000 * (1.0 - 0.15 * u)))
        gain_b = int(round(0x8000 * (0.85 + 0.15 * u)))
        master = int(round(0x6000 + 0x3000 * np.sin(np.pi * u)))  # 0.75 -> 1.125 -> 0.75
        xfade = int(round(65535.0 * u))
        ctrl[blk * block : (blk + 1) * block, :] = (gain_a, gain_b, master, xfade)

    res = fpga.mix_stream(
        deck_a,
        deck_b,
        ctrl,
        xfade_linear=False,
        smoother_bypass=False,
        chunk_frames=12,
    )
    tel = fpga.get_telemetry()
    ref_out, ref_stats = ref_cli.process_sweep(
        deck_a,
        deck_b,
        ctrl,
        xfade_linear=False,
        snap=False,
    )

    err = np.abs(res.audio_q15.astype(np.int32) - ref_out.astype(np.int32))
    max_abs_err = int(err.max())

    fpga_wav = AUDIO_DIR / "phase2_fpga_mix.wav"
    ref_wav = AUDIO_DIR / "phase2_ref_mix.wav"
    write_stereo_wav(fpga_wav, res.audio_q15, fs)
    write_stereo_wav(ref_wav, ref_out, fs)

    assert max_abs_err == 0, f"Expected 0-LSB error across all {n_frames*2} samples, got {max_abs_err}"
    assert tel.frames_mixed == n_frames
    assert tel.clip_count_l == ref_stats["clip_l"]
    assert tel.clip_count_r == ref_stats["clip_r"]
    assert tel.crc_err_cnt == 0
    assert tel.uart_framing_err_cnt == 0
    assert tel.fifo_overflow_cnt == 0

    # Generate verification plot
    PLOT_PATH.parent.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(4, 1, figsize=(11, 10), sharex=False)
    ds = 24  # downsample 2000 points for clean overview

    axes[0].plot(t[::ds], deck_a[::ds, 0] / 32768.0, label="Deck A (L)", alpha=0.7, linewidth=0.9)
    axes[0].plot(t[::ds], deck_b[::ds, 0] / 32768.0, label="Deck B (L)", alpha=0.7, linewidth=0.9)
    axes[0].set_title("Phase 2 Physical FPGA Stereo Audio Mix Verification (48 kHz, 96,000 Frames on Tang Nano 20K)")
    axes[0].set_ylabel("Input (Q1.15)")
    axes[0].legend(loc="upper right")
    axes[0].grid(True, alpha=0.3)

    axes[1].plot(t[::ds], ctrl[::ds, 3] / 65535.0, label="Crossfader (0=A -> 1=B)")
    axes[1].plot(t[::ds], ctrl[::ds, 2] / 32768.0, label="Master Gain (UQ1.15)")
    axes[1].set_ylabel("Controls")
    axes[1].legend(loc="upper right")
    axes[1].grid(True, alpha=0.3)

    axes[2].plot(t[::ds], ref_out[::ds, 0] / 32768.0, label="C++20 Ref Mix (L)", linewidth=1.3, alpha=0.85)
    axes[2].plot(t[::ds], res.audio_q15[::ds, 0] / 32768.0, "--", label="Tang Nano 20K FPGA (L)", linewidth=0.9)
    axes[2].set_ylabel("Mixed (Q1.15)")
    axes[2].legend(loc="upper right")
    axes[2].grid(True, alpha=0.3)

    # Bottom plot: residual LSB error (left) + FFT magnitude spectrum (right? keep simple 4th panel: error over entire 96k frames)
    err_l = np.abs(res.audio_q15[:, 0].astype(np.int32) - ref_out[:, 0].astype(np.int32))
    err_r = np.abs(res.audio_q15[:, 1].astype(np.int32) - ref_out[:, 1].astype(np.int32))
    axes[3].plot(t[::ds], err_l[::ds], label=f"|FPGA - Ref| L (max={err_l.max()} LSB)")
    axes[3].plot(t[::ds], err_r[::ds], "--", label=f"|FPGA - Ref| R (max={err_r.max()} LSB)")
    axes[3].set_ylim(-0.5, 1.5)
    axes[3].set_xlabel("Time (s)")
    axes[3].set_ylabel("Error (LSB)")
    axes[3].legend(loc="upper right")
    axes[3].grid(True, alpha=0.3)

    fig.tight_layout()
    fig.savefig(PLOT_PATH, dpi=150)
    plt.close(fig)

    metrics = {
        "com_port": COM_PORT,
        "baud_rate": BAUD_RATE,
        "sample_rate_hz": fs,
        "frames_mixed": int(tel.frames_mixed),
        "total_samples": int(tel.frames_mixed * 2),
        "max_abs_err_lsb": max_abs_err,
        "clip_count_l": int(tel.clip_count_l),
        "clip_count_r": int(tel.clip_count_r),
        "crc_err_cnt": int(tel.crc_err_cnt),
        "uart_framing_err_cnt": int(tel.uart_framing_err_cnt),
        "fifo_overflow_cnt": int(tel.fifo_overflow_cnt),
        "elapsed_sec": round(res.elapsed_sec, 3),
        "frames_per_sec": round(res.frames_per_sec, 2),
        "wire_kbps": round(res.wire_kbps, 2),
        "p50_rtt_ms": round(res.p50_rtt_ms, 3),
        "p95_rtt_ms": round(res.p95_rtt_ms, 3),
        "fpga_wav": str(fpga_wav),
        "ref_wav": str(ref_wav),
        "plot_path": str(PLOT_PATH),
    }
    (AUDIO_DIR / "phase2_hw_metrics.json").write_text(json.dumps(metrics, indent=2), encoding="utf-8")

    print(
        f"\n[MEASURED] Physical FPGA 48 kHz Stereo Mix: frames={tel.frames_mixed} "
        f"({tel.frames_mixed*2} samples), max_abs_err={max_abs_err} LSB, "
        f"clips=({tel.clip_count_l},{tel.clip_count_r}), "
        f"rate={res.frames_per_sec:.1f} frames/s ({res.wire_kbps:.2f} KB/s), "
        f"p50_rtt={res.p50_rtt_ms:.2f}ms, p95_rtt={res.p95_rtt_ms:.2f}ms, "
        f"elapsed={res.elapsed_sec:.2f}s"
    )
