from __future__ import annotations

import json
import math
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
    CMD_SET_DECK_DSP,
    RefCliBackend,
    SerialFpgaPhase3bBackend,
)

ROOT = Path(__file__).resolve().parents[3]
CLI_EXE = ROOT / "artifacts" / "build_ref_model" / "tangdeck_ref_cli.exe"
AUDIO_DIR = ROOT / "artifacts" / "audio"
PLOT_PATH = ROOT / "docs" / "reports" / "plots" / "phase3b_hw_verification.png"
COM_PORT = os.environ.get("TANGDECK_COM_PORT", "COM9")
BAUD_RATE = 3_000_000


def write_stereo_wav(path: Path, samples_q15: np.ndarray, sample_rate: int = 48_000) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(np.asarray(samples_q15, dtype="<i2").tobytes(order="C"))


def make_sched_rows(
    n: int,
    *,
    gain_a: int = 0x8000,
    gain_b: int = 0x8000,
    master: int = 0x8000,
    xfade: int = 0x8000,
    xfade_lin: bool = False,
    a_low: int = 0x8000,
    a_mid: int = 0x8000,
    a_high: int = 0x8000,
    a_fpos: int = 32,
    a_fres: int = 0,
    a_bk: bool = False,
    a_byp: bool = False,
    b_low: int = 0x8000,
    b_mid: int = 0x8000,
    b_high: int = 0x8000,
    b_fpos: int = 32,
    b_fres: int = 0,
    b_bk: bool = False,
    b_byp: bool = False,
) -> np.ndarray:
    row = np.array(
        [
            gain_a,
            gain_b,
            master,
            xfade,
            1 if xfade_lin else 0,
            a_low,
            a_mid,
            a_high,
            ((a_fres & 3) << 8) | (a_fpos & 0x3F),
            (1 if a_bk else 0) | (2 if a_byp else 0),
            b_low,
            b_mid,
            b_high,
            ((b_fres & 3) << 8) | (b_fpos & 0x3F),
            (1 if b_bk else 0) | (2 if b_byp else 0),
        ],
        dtype=np.uint16,
    )
    return np.tile(row, (n, 1))


@pytest.fixture(scope="module")
def fpga() -> SerialFpgaPhase3bBackend:
    b = SerialFpgaPhase3bBackend(port=COM_PORT, baud=BAUD_RATE, timeout=1.5)
    b.open()
    try:
        yield b
    finally:
        b.close()


@pytest.fixture(scope="module")
def ref_cli() -> RefCliBackend:
    return RefCliBackend(CLI_EXE)


def test_phase3b_ping_dsp_and_bad_crc(fpga: SerialFpgaPhase3bBackend) -> None:
    info = fpga.ping()
    assert info.hw_id == 0x54443345  # "TD3E"
    assert info.proto_ver == 2
    assert info.clk_mhz == 72
    assert info.max_chunk_frames == 12
    assert info.smoother_shift_k == 6

    fpga.set_deck_dsp(
        0x03, 0x8000, 0x8000, 0x8000, 32, 0,
        smoother_bypass=True, snap_now=True, clear_states=True,
    )
    fpga.set_ctrl(
        0x8000, 0x8000, 0x8000, 0x8000,
        smoother_bypass=True, reset_state=True, clear_clips=True, clear_err_cnts=True,
    )

    err1, cmd1 = fpga.send_corrupt_packet(CMD_SET_DECK_DSP, bytes(10))
    assert (err1, cmd1) == (0x01, CMD_SET_DECK_DSP)
    err2, cmd2 = fpga.send_corrupt_packet(CMD_MIX_CHUNK, bytes(8))
    assert (err2, cmd2) == (0x01, CMD_MIX_CHUNK)

    tel = fpga.get_telemetry()
    assert tel.crc_err_cnt == 2
    assert tel.frames_mixed == 0
    assert tel.uart_framing_err_cnt == 0
    assert tel.fifo_overflow_cnt == 0
    print(f"\n[MEASURED] Phase 3B PING hw_id=0x{info.hw_id:08X} v{info.proto_ver}; bad-CRC NACK & isolation OK")


def test_phase3b_silicon_eq_bass_kill_and_filter(
    fpga: SerialFpgaPhase3bBackend, ref_cli: RefCliBackend
) -> None:
    fs = 48_000.0
    n = 1200  # 25 ms (100 chunks) per scenario
    t = np.arange(n, dtype=np.float64) / fs
    two_tone = np.rint(12000.0 * (np.sin(2.0 * np.pi * 80.0 * t) + np.sin(2.0 * np.pi * 2000.0 * t))).astype("<i2")
    da = np.column_stack((two_tone, -two_tone))
    db = np.zeros_like(da)

    scenarios = [
        ("flat_unity", make_sched_rows(n, xfade=0)),
        ("bass_kill", make_sched_rows(n, xfade=0, a_bk=True)),
        ("eq_mid_cut_hi_boost", make_sched_rows(n, xfade=0, a_low=0x6000, a_mid=0x0000, a_high=0xC000)),
        ("res_lpf_q2", make_sched_rows(n, xfade=0, a_fpos=14, a_fres=2)),
        ("res_hpf_q3", make_sched_rows(n, xfade=0, a_fpos=48, a_fres=3)),
    ]

    for name, sched in scenarios:
        res = fpga.mix_dsp_stream(da, db, sched, smoother_bypass=True, chunk_frames=12)
        ref_out, ref_stats = ref_cli.process_dsp(da, db, sched, snap=True)
        tel = fpga.get_telemetry()
        max_err = int(np.max(np.abs(res.audio_q15.astype(np.int32) - ref_out.astype(np.int32))))
        assert max_err == 0, f"{name} max_err={max_err}"
        assert tel.clip_count_l == ref_stats["clip_l"]
        assert tel.clip_count_r == ref_stats["clip_r"]
        assert tel.crc_err_cnt == 0 and tel.uart_framing_err_cnt == 0 and tel.fifo_overflow_cnt == 0

        if name == "bass_kill":
            # Measure physical FPGA 80 Hz vs 2 kHz spectral attenuation directly from silicon output
            sp_in = np.abs(np.fft.rfft(two_tone[600:].astype(np.float64)))
            sp_out = np.abs(np.fft.rfft(res.audio_q15[600:, 0].astype(np.float64)))
            ff = np.fft.rfftfreq(600, 1.0 / fs)
            a80 = 20.0 * math.log10(max(1e-9, sp_out[int(np.argmin(np.abs(ff - 80.0)))] / sp_in[int(np.argmin(np.abs(ff - 80.0)))]))
            a2k = 20.0 * math.log10(max(1e-9, sp_out[int(np.argmin(np.abs(ff - 2000.0)))] / sp_in[int(np.argmin(np.abs(ff - 2000.0)))]))
            assert a80 < -19.0 and abs(a2k) < 0.25
            print(f"[MEASURED] Silicon Bass Kill: 80Hz={a80:.2f} dB, 2kHz={a2k:+.3f} dB, 0 LSB err")
        else:
            print(f"[MEASURED] Silicon {name}: {n} frames, 0 LSB err, clips=({tel.clip_count_l},{tel.clip_count_r})")


def test_phase3b_silicon_dj_sweep_wav(
    fpga: SerialFpgaPhase3bBackend, ref_cli: RefCliBackend
) -> None:
    fs = 48_000
    n_frames = 24_000  # 0.50 s @ 48 kHz (2,000 chunks, ~35s on COM9)
    t = np.arange(n_frames, dtype=np.float64) / fs

    # Musical stereo dual-deck stems
    a_sig = (
        0.48 * np.sin(2.0 * np.pi * 65.41 * t)    # sub bass C2
        + 0.25 * np.sin(2.0 * np.pi * 261.63 * t) # mid C4
        + 0.16 * np.sin(2.0 * np.pi * 4186.0 * t) # bright overtone
    )
    da_l = np.clip(np.rint(32767.0 * 0.90 * a_sig), -32768, 32767).astype("<i2")
    da_r = np.clip(np.rint(32767.0 * 0.85 * a_sig), -32768, 32767).astype("<i2")
    deck_a = np.column_stack((da_l, da_r))

    b_sig = (
        0.40 * np.sin(2.0 * np.pi * 196.0 * t)
        + 0.28 * np.sin(2.0 * np.pi * 784.0 * t)
        + 0.18 * np.cos(2.0 * np.pi * 3136.0 * t)
    )
    db_l = np.clip(np.rint(32767.0 * 0.88 * b_sig), -32768, 32767).astype("<i2")
    db_r = np.clip(np.rint(32767.0 * 0.92 * b_sig), -32768, 32767).astype("<i2")
    deck_b = np.column_stack((db_l, db_r))

    # Dynamic DJ performance automation updated every 480 frames (10 ms)
    block = 480
    n_blk = n_frames // block
    sched = np.zeros((n_frames, 15), dtype=np.uint16)
    for k in range(n_blk):
        u = k / max(1, n_blk - 1)
        xf = int(round(65535.0 * u))
        a_fpos = int(round(10 + 50 * u))   # LPF sweep -> Bypass -> HPF sweep
        b_fpos = int(round(52 - 38 * u))   # HPF -> LPF sweep
        a_bk = 1 if (0.15 <= u <= 0.45) else 0
        row = np.array(
            [
                0x8000, 0x8000, 0x8000, xf, 0,
                0x8000, 0x9000, 0x7000, (2 << 8) | a_fpos, a_bk,
                0xA000, 0x7000, 0x9000, (1 << 8) | b_fpos, 0,
            ],
            dtype=np.uint16,
        )
        sched[k * block : (k + 1) * block, :] = row

    res = fpga.mix_dsp_stream(deck_a, deck_b, sched, smoother_bypass=False, chunk_frames=12)
    tel = fpga.get_telemetry()
    ref_out, ref_stats = ref_cli.process_dsp(deck_a, deck_b, sched, snap=False)

    max_err = int(np.max(np.abs(res.audio_q15.astype(np.int32) - ref_out.astype(np.int32))))
    fpga_wav = AUDIO_DIR / "phase3b_fpga_dsp_mix.wav"
    ref_wav = AUDIO_DIR / "phase3b_ref_dsp_mix.wav"
    write_stereo_wav(fpga_wav, res.audio_q15, fs)
    write_stereo_wav(ref_wav, ref_out, fs)

    assert max_err == 0
    assert tel.frames_mixed == n_frames
    assert tel.clip_count_l == ref_stats["clip_l"]
    assert tel.clip_count_r == ref_stats["clip_r"]
    assert tel.crc_err_cnt == 0 and tel.uart_framing_err_cnt == 0 and tel.fifo_overflow_cnt == 0

    PLOT_PATH.parent.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(3, 1, figsize=(11, 8))
    ds = 8
    axes[0].plot(t[::ds], ref_out[::ds, 0] / 32768.0, label="C++20 Ref DSP (L)", linewidth=1.3)
    axes[0].plot(t[::ds], res.audio_q15[::ds, 0] / 32768.0, "--", label="Tang Nano 20K FPGA (L)", linewidth=0.9)
    axes[0].set_title("Phase 3B Physical Silicon 3-Band EQ + Bass Kill + Resonant Filter Verification")
    axes[0].set_ylabel("Amplitude (Q1.15)")
    axes[0].legend(loc="upper right")
    axes[0].grid(True, alpha=0.3)

    axes[1].plot(t[::ds], sched[::ds, 8] & 0x3F, label="Deck A Filter Pos (0..63)")
    axes[1].plot(t[::ds], sched[::ds, 13] & 0x3F, label="Deck B Filter Pos (0..63)")
    axes[1].plot(t[::ds], (sched[::ds, 9] & 1) * 60.0, "--", label="Deck A Bass Kill (x60)")
    axes[1].set_ylabel("Filter / Kill")
    axes[1].legend(loc="upper right")
    axes[1].grid(True, alpha=0.3)

    err_l = np.abs(res.audio_q15[:, 0].astype(np.int32) - ref_out[:, 0].astype(np.int32))
    err_r = np.abs(res.audio_q15[:, 1].astype(np.int32) - ref_out[:, 1].astype(np.int32))
    axes[2].plot(t[::ds], err_l[::ds], label=f"|FPGA - Ref| L (max={err_l.max()} LSB)")
    axes[2].plot(t[::ds], err_r[::ds], "--", label=f"|FPGA - Ref| R (max={err_r.max()} LSB)")
    axes[2].set_ylim(-0.5, 1.5)
    axes[2].set_xlabel("Time (s)")
    axes[2].set_ylabel("Error (LSB)")
    axes[2].legend(loc="upper right")
    axes[2].grid(True, alpha=0.3)

    fig.tight_layout()
    fig.savefig(PLOT_PATH, dpi=150)
    plt.close(fig)

    metrics = {
        "frames_mixed": int(tel.frames_mixed),
        "total_samples": int(tel.frames_mixed * 2),
        "max_abs_err_lsb": max_err,
        "clip_count_l": int(tel.clip_count_l),
        "clip_count_r": int(tel.clip_count_r),
        "crc_err_cnt": int(tel.crc_err_cnt),
        "uart_framing_err_cnt": int(tel.uart_framing_err_cnt),
        "fifo_overflow_cnt": int(tel.fifo_overflow_cnt),
        "frames_per_sec": round(res.frames_per_sec, 2),
        "wire_kbps": round(res.wire_kbps, 2),
        "p50_rtt_ms": round(res.p50_rtt_ms, 3),
        "elapsed_sec": round(res.elapsed_sec, 2),
    }
    (AUDIO_DIR / "phase3b_hw_metrics.json").write_text(json.dumps(metrics, indent=2), encoding="utf-8")
    print(f"\n[MEASURED] Physical Phase 3B DJ Sweep: {json.dumps(metrics)}")
