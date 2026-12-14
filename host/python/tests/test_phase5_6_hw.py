"""Physical Tang Nano 20K (COM9 @ 3 Mbaud) Milestone 3 Validation Suite (Phase 5A + Phase 6).

Executes:
  1. Test 1: Phase 5A I2S Bring-Up (rPLL #2 lock, test tone, BCK/DATA swap, mute, 3.0s audio_pace_mode=1 stability).
  2. Test 2: Phase 6A Master Soft-Limiter 0-LSB silicon proof vs C++20 tangdeck_ref_cli + curve plot.
  3. Test 3: Phase 6A/6B Hardware VU Meters & 256-pt Streaming FFT validation (150 Hz + 4 kHz Bass Kill test
             vs numpy.fft + sustained COM9 telemetry polling rate benchmark + validation plot).
"""

from __future__ import annotations

import argparse
import io
import json
import math
import struct
import subprocess
import sys
import time
from pathlib import Path
from typing import Dict, List, Tuple

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

ROOT = Path(__file__).resolve().parents[3]
HOST_PY = ROOT / "host" / "python"
if str(HOST_PY) not in sys.path:
    sys.path.insert(0, str(HOST_PY))

from tangdeck_v3 import (
    DECK_CFG_SLOT,
    DECK_PAUSE,
    DECK_PLAY,
    DECK_SEEK,
    DECK_SET_LOOP,
    DECK_SET_SPEED,
    FFT_BAND_CENTERS_HZ,
    FFT_BAND_EDGES,
    REC_ARM,
    REC_START,
    REC_STOP,
    SPEED_UNITY_Q24,
    TangDeckV3,
    save_events_json,
    stereo_crc32,
)
from tangdeck_wav_tool import (
    SAMPLE_RATE_HZ,
    pack_stereo_words,
    prepare_wav_words,
    save_stereo_wav,
    unpack_stereo_words,
)

REF_CLI = ROOT / "artifacts" / "build_ref_model" / "tangdeck_ref_cli.exe"


def write_events_bin(events, path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        for ev in events:
            f.write(
                struct.pack(
                    "<IBBBBII",
                    ev.frame_idx,
                    ev.ev_type,
                    ev.sub_id,
                    ev.deck_id,
                    ev.arg0,
                    ev.word2,
                    ev.word3,
                )
            )


def run_ref_replay(deck_a_wav: Path, deck_b_wav: Path, events_bin: Path, frames: int, out_wav: Path) -> None:
    cmd = [
        str(REF_CLI),
        "replay-session",
        "--deck-a", str(deck_a_wav),
        "--deck-b", str(deck_b_wav),
        "--events", str(events_bin),
        "--frames", str(frames),
        "--out", str(out_wav),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, check=True)
    print(f"  [REF] {res.stdout.strip()}")


def numpy_fft256_bands(mono_q15: np.ndarray) -> np.ndarray:
    """Reference 256-pt Hann FFT matching fft256_spectrum.sv (-72..0 dBFS -> 0..255)."""
    N = 256
    assert len(mono_q15) == N
    w = 0.5 * (1.0 - np.cos(2.0 * np.pi * np.arange(N) / float(N)))
    x = (mono_q15.astype(np.float64) / 32768.0) * w
    spec = np.fft.rfft(x) / (N / 4.0)
    db = 20.0 * np.log10(np.maximum(np.abs(spec), 1e-12))
    bands = np.zeros(32, dtype=np.int32)
    for b, (lo, hi) in enumerate(FFT_BAND_EDGES):
        pk_db = float(np.max(db[lo : hi + 1]))
        val = int(round((pk_db + 72.0) / 72.0 * 255.0))
        bands[b] = max(0, min(255, val))
    return bands


def test_1_i2s_bringup(td: TangDeckV3) -> Dict[str, object]:
    print("\n=== TEST 1: Phase 5A I2S Bring-Up & 3.0s Zero-Drift Live DAC Mode ===")
    td.set_audio_cfg(
        i2s_enable=True,
        i2s_mute=False,
        i2s_swap_bck_data=False,
        i2s_test_tone=True,
        audio_pace_mode=False,
        limiter_enable=False,
        clear_i2s_err=True,
    )
    time.sleep(0.05)
    m_tone = td.get_meters()
    assert m_tone.pll2_lock, "rPLL #2 did not lock!"
    assert (m_tone.audio_cfg_byte & 0x0F) == 0x09, f"Unexpected audio_cfg_byte=0x{m_tone.audio_cfg_byte:02X}"

    # Exercise BCK/DATA pin swap & mute cleanly
    td.set_audio_cfg(i2s_swap_bck_data=True)
    time.sleep(0.02)
    assert (td.get_meters().audio_cfg_byte & 0x04) != 0
    td.set_audio_cfg(i2s_swap_bck_data=False, i2s_mute=True)
    time.sleep(0.02)
    assert (td.get_meters().audio_cfg_byte & 0x06) == 0x02

    # Upload 1.0 s stereo sine to Deck A & Deck B, run 3.0 s in audio_pace_mode=1
    n = 48000
    t = np.arange(n, dtype=np.float64) / SAMPLE_RATE_HZ
    la = np.round(18000.0 * np.sin(2.0 * np.pi * 440.0 * t)).astype(np.int16)
    ra = np.round(18000.0 * np.cos(2.0 * np.pi * 440.0 * t)).astype(np.int16)
    words = pack_stereo_words(la, ra)
    td.upload_words(0x00000, words, sector_bytes=4096)
    td.upload_words(0x10000, words, sector_bytes=4096)

    td.set_audio_cfg(
        i2s_enable=True,
        i2s_mute=False,
        i2s_swap_bck_data=False,
        i2s_test_tone=False,
        audio_pace_mode=True,
        limiter_enable=False,
        clear_i2s_err=True,
    )
    td.set_ctrl(gain_a=0x8000, gain_b=0x8000, master_gain=0x8000, xfade_pos=0x8000, snap=True)
    td.set_deck_dsp(0, snap=True, clear_states=True)
    td.set_deck_dsp(1, snap=True, clear_states=True)
    td.deck_cmd(0, DECK_CFG_SLOT, 0, 0x00000, n)
    td.deck_cmd(1, DECK_CFG_SLOT, 0, 0x10000, n)
    td.deck_cmd(0, DECK_SET_LOOP, 1, 0, n)
    td.deck_cmd(1, DECK_SET_LOOP, 1, 0, n)
    td.deck_cmd(0, DECK_SET_SPEED, 1, SPEED_UNITY_Q24, 0)
    td.deck_cmd(1, DECK_SET_SPEED, 1, SPEED_UNITY_Q24, 0)
    td.deck_cmd(0, DECK_SEEK, 0, 0, 0)
    td.deck_cmd(1, DECK_SEEK, 0, 0, 0)
    td.deck_cmd(0, DECK_PLAY)
    td.deck_cmd(1, DECK_PLAY)

    time.sleep(0.05)
    td.set_audio_cfg(clear_i2s_err=True)
    m_start = td.get_meters()
    time.sleep(3.0)
    m_end = td.get_meters()

    td.deck_cmd(0, DECK_PAUSE)
    td.deck_cmd(1, DECK_PAUSE)

    assert m_end.i2s_underrun_cnt == 0, f"I2S underruns={m_end.i2s_underrun_cnt}"
    assert m_end.i2s_overflow_cnt == 0, f"I2S overflows={m_end.i2s_overflow_cnt}"
    fft_adv = (m_end.fft_frame_cnt - m_start.fft_frame_cnt) & 0xFFFF
    print(
        f"  [PASS] pll2_lock={m_end.pll2_lock}, audio_pace_mode=1 3.0s run: "
        f"underruns={m_end.i2s_underrun_cnt}, overflows={m_end.i2s_overflow_cnt}, fft_frames_adv={fft_adv}"
    )
    return {
        "pll2_lock": m_end.pll2_lock,
        "duration_s": 3.0,
        "i2s_underrun_cnt": m_end.i2s_underrun_cnt,
        "i2s_overflow_cnt": m_end.i2s_overflow_cnt,
        "fft_frames_advanced": fft_adv,
    }


def test_2_soft_limiter_0lsb(td: TangDeckV3, out_plot: Path) -> Dict[str, object]:
    print("\n=== TEST 2: Phase 6A Master Soft-Limiter 0-LSB Silicon Proof ===")
    # 1.5 s stereo signal: quiet (-10 dBFS) -> overdrive sum (0 dBFS / +3 dB pre-limit sum) -> quiet release
    n = 72000
    t = np.arange(n, dtype=np.float64) / SAMPLE_RATE_HZ
    env = np.where(t < 0.4, 9000.0, np.where(t < 1.1, 24000.0, 8000.0))
    sig_l = np.round(env * np.sin(2.0 * np.pi * 600.0 * t)).astype(np.int16)
    sig_r = np.round(0.6 * env * np.cos(2.0 * np.pi * 900.0 * t)).astype(np.int16)

    tmp_dir = ROOT / "artifacts" / "audio"
    tmp_dir.mkdir(parents=True, exist_ok=True)
    da_wav = tmp_dir / "phase5_6_lim_a.wav"
    db_wav = tmp_dir / "phase5_6_lim_b.wav"
    ev_bin = tmp_dir / "phase5_6_lim_events.bin"
    ref_wav = tmp_dir / "phase5_6_lim_ref.wav"
    hw_wav = tmp_dir / "phase5_6_lim_hw.wav"
    words_a = pack_stereo_words(sig_l, sig_r)
    save_stereo_wav(str(da_wav), words_a)
    save_stereo_wav(str(db_wav), words_a)

    td.upload_words(0x00000, words_a, sector_bytes=4096)
    td.upload_words(0x20000, words_a, sector_bytes=4096)

    # First run with limiter=1 in audio_pace_mode=1
    td.set_audio_cfg(
        i2s_enable=True,
        i2s_mute=False,
        i2s_swap_bck_data=False,
        i2s_test_tone=False,
        audio_pace_mode=True,
        limiter_enable=True,
        clear_i2s_err=True,
    )
    td.set_ctrl(gain_a=0x8000, gain_b=0x8000, master_gain=0x8000, xfade_pos=0x8000, snap=True)
    td.set_deck_dsp(0, snap=True, clear_states=True)
    td.set_deck_dsp(1, snap=True, clear_states=True)
    td.deck_cmd(0, DECK_CFG_SLOT, 0, 0x00000, n)
    td.deck_cmd(1, DECK_CFG_SLOT, 0, 0x20000, n)
    td.deck_cmd(0, DECK_SET_LOOP, 0, 0, n)
    td.deck_cmd(1, DECK_SET_LOOP, 0, 0, n)
    td.deck_cmd(0, DECK_SET_SPEED, 1, SPEED_UNITY_Q24, 0)
    td.deck_cmd(1, DECK_SET_SPEED, 1, SPEED_UNITY_Q24, 0)
    td.deck_cmd(0, DECK_SEEK, 0, 0, 0)
    td.deck_cmd(1, DECK_SEEK, 0, 0, 0)

    rec_base = 0x100000
    td.rec_cmd(REC_ARM, rec_base, 200000)
    td.rec_cmd(REC_START)
    td.deck_cmd(0, DECK_PLAY)
    td.deck_cmd(1, DECK_PLAY)
    _ = td.get_meters() # clear latches
    time.sleep(0.65)
    m_over = td.get_meters() # captures overdrive GR min
    time.sleep(0.95)
    td.rec_cmd(REC_STOP)
    td.deck_cmd(0, DECK_PAUSE)
    td.deck_cmd(1, DECK_PAUSE)

    st = td.status()
    while not st.rec_done:
        time.sleep(0.02)
        st = td.status()

    hw_words = td.read_words(rec_base, st.rec_frames, window_words=512, inter_pkt_us=60)
    hw_crc = stereo_crc32(hw_words)
    assert hw_crc == st.rec_crc32, f"Readback CRC mismatch hw=0x{hw_crc:08X} rec=0x{st.rec_crc32:08X}"

    events = td.read_event_log(st.ev_count)
    save_events_json(events, str(tmp_dir / "phase5_6_lim_events.json"))
    write_events_bin(events, ev_bin)
    run_ref_replay(da_wav, db_wav, ev_bin, st.rec_frames, ref_wav)

    hl, hr = unpack_stereo_words(hw_words)
    save_stereo_wav(str(hw_wav), hw_words)
    ref_words = prepare_wav_words(str(ref_wav), max_words=len(hw_words), prefilter_20k=False)
    rl, rr = unpack_stereo_words(ref_words)
    dl = np.abs(hl.astype(np.int32) - rl.astype(np.int32))
    dr = np.abs(hr.astype(np.int32) - rr.astype(np.int32))
    max_err = int(max(int(np.max(dl)), int(np.max(dr))))
    mismatches = int(np.sum((dl != 0) | (dr != 0)))

    assert max_err == 0 and mismatches == 0, f"Soft-Limiter silicon mismatch: max_err={max_err}, mismatches={mismatches}"
    assert m_over.limiter_gr_min_q15 < 0x8000, f"Expected GR < 0x8000 during overdrive, got 0x{m_over.limiter_gr_min_q15:04X}"
    assert m_over.i2s_underrun_cnt == 0 and m_over.i2s_overflow_cnt == 0

    # Also capture static soft-limiter sweep from C++20 tangdeck_ref_cli for plotting
    sweep_csv = subprocess.run(
        [str(REF_CLI), "limiter-sweep", "--step", "16384"],
        capture_output=True, text=True, check=True,
    ).stdout
    sw_arr = np.genfromtxt(io.StringIO(sweep_csv), delimiter=",", names=True)
    in_norm = np.maximum(sw_arr["in_q23"] / 8388608.0, 1e-6)
    out_norm = np.maximum(sw_arr["out_q23"] / 8388608.0, 1e-6)
    in_db = 20.0 * np.log10(in_norm)
    out_db = 20.0 * np.log10(out_norm)
    gr_db = 20.0 * np.log10(np.maximum(sw_arr["gr_q15"] / 32768.0, 1e-6))

    # Plot soft-limiter static curve + silicon capture waveform
    fig, axes = plt.subplots(1, 2, figsize=(13, 4.8), dpi=130)
    mask = in_db >= -12.0
    axes[0].plot(in_db[mask], in_db[mask], "--", color="#90a4ae", linewidth=1.2, label="Linear 1:1 (No Limiter)")
    axes[0].plot(in_db[mask], out_db[mask], color="#1565c0", linewidth=2.2, label="Soft-Limiter Output (dBFS)")
    axes[0].axvline(-3.01, color="#ef6c00", linestyle=":", linewidth=1.3, label="Threshold (-3.01 dBFS)")
    ax0r = axes[0].twinx()
    ax0r.plot(in_db[mask], gr_db[mask], color="#c62828", linewidth=1.6, label="Gain Reduction (dB)")
    axes[0].set_title("Master Soft-Limiter Static Transfer & Gain Reduction")
    axes[0].set_xlabel("Input Peak Level (dBFS)")
    axes[0].set_ylabel("Output Level (dBFS)")
    ax0r.set_ylabel("Gain Reduction (dB)")
    axes[0].set_xlim(-12.0, 0.2)
    axes[0].set_ylim(-12.0, 0.5)
    ax0r.set_ylim(-1.2, 0.1)
    axes[0].grid(True, linestyle=":", alpha=0.5)
    axes[0].legend(loc="upper left", fontsize=8)
    ax0r.legend(loc="lower right", fontsize=8)

    t_ax = np.arange(len(hl)) / SAMPLE_RATE_HZ
    step = max(1, len(hl) // 2500)
    sig_wrap = np.take(sig_l, np.arange(len(hl)), mode="wrap").astype(np.float64)
    unlim_l = np.clip(np.round(sig_wrap * 2.0 * 23170.0 / 32768.0), -32768, 32767)
    axes[1].plot(t_ax[::step], unlim_l[::step] / 32768.0, color="#b0bec5", linewidth=0.9, label="Pre-Limiter Overdrive (Hard Clip)")
    axes[1].plot(t_ax[::step], hl[::step] / 32768.0, color="#2e7d32", linewidth=1.1, label="HW Silicon Soft-Limited L")
    axes[1].axhline(181.0 / 256.0, color="#ef6c00", linestyle=":", linewidth=1.1, label="Threshold (+/-0.707)")
    axes[1].axhline(-181.0 / 256.0, color="#ef6c00", linestyle=":", linewidth=1.1)
    axes[1].set_title(f"Physical Silicon Overdrive Capture ({st.rec_frames} frames, 0-LSB vs C++20)")
    axes[1].set_xlabel("Time (s)")
    axes[1].set_ylabel("Normalized Amplitude")
    axes[1].set_ylim(-1.08, 1.08)
    axes[1].grid(True, linestyle=":", alpha=0.5)
    axes[1].legend(loc="upper right", fontsize=8)

    out_plot.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_plot)
    plt.close(fig)

    print(
        f"  [PASS] Soft-Limiter silicon 0-LSB match: frames={st.rec_frames}, crc=0x{hw_crc:08X}, "
        f"max_err={max_err} LSB, gr_min=0x{m_over.limiter_gr_min_q15:04X}, max_cyc={st.max_cyc}/1500"
    )
    return {
        "frames": st.rec_frames,
        "hw_crc32": f"0x{hw_crc:08X}",
        "max_abs_err_lsb": max_err,
        "mismatches": mismatches,
        "gr_min_q15": f"0x{m_over.limiter_gr_min_q15:04X}",
        "max_cyc": st.max_cyc,
        "i2s_underrun_cnt": m_over.i2s_underrun_cnt,
        "i2s_overflow_cnt": m_over.i2s_overflow_cnt,
    }


def test_3_vu_fft_and_pollrate(td: TangDeckV3, out_plot: Path) -> Dict[str, object]:
    print("\n=== TEST 3: Hardware VU Meters, 256-pt Streaming FFT & COM9 Poll Benchmark ===")

    def run_dual_tone_case(f_low_hz: float, f_hi_hz: float) -> Tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray, object, object]:
        n_track = 48000
        t = np.arange(n_track, dtype=np.float64) / SAMPLE_RATE_HZ
        sig = np.round(
            16384.0 * np.sin(2.0 * np.pi * f_low_hz * t)
            + 11585.0 * np.sin(2.0 * np.pi * f_hi_hz * t)
        ).astype(np.int16)
        td.upload_words(0x00000, pack_stereo_words(sig, sig), sector_bytes=4096)

        td.set_audio_cfg(
            i2s_enable=True, i2s_mute=False, i2s_swap_bck_data=False,
            i2s_test_tone=False, audio_pace_mode=True, limiter_enable=False, clear_i2s_err=True,
        )
        td.set_ctrl(gain_a=0x8000, gain_b=0x0000, master_gain=0x8000, xfade_pos=0x0000, snap=True)
        td.set_deck_dsp(0, bass_kill=False, snap=True, clear_states=True)
        td.deck_cmd(0, DECK_CFG_SLOT, 0, 0x00000, n_track)
        td.deck_cmd(0, DECK_SET_LOOP, 1, 0, n_track)
        td.deck_cmd(0, DECK_SET_SPEED, 1, SPEED_UNITY_Q24, 0)
        td.deck_cmd(0, DECK_SEEK, 0, 0, 0)
        td.deck_cmd(0, DECK_PLAY)

        time.sleep(0.12)
        _ = td.get_meters()
        time.sleep(0.12)
        m_off = td.get_meters()
        f0 = td.get_spectrum().frame_cnt
        while True:
            sp_off = td.get_spectrum()
            if sp_off.frame_cnt != f0:
                break
            time.sleep(0.004)

        td.set_deck_dsp(0, bass_kill=True, snap=True)
        time.sleep(0.12)
        f1 = td.get_spectrum().frame_cnt
        while True:
            sp_on = td.get_spectrum()
            if ((sp_on.frame_cnt - f1) & 0xFFFF) >= 3:
                break
            time.sleep(0.004)
        m_on = td.get_meters()
        td.deck_cmd(0, DECK_PAUSE)

        # Reference via C++20 tangdeck_ref_cli process-dsp + numpy.fft
        tmp_dir = ROOT / "artifacts" / "audio"
        in_bin = tmp_dir / "phase5_6_fft_in.bin"
        out_off_bin = tmp_dir / "phase5_6_fft_off.bin"
        out_on_bin = tmp_dir / "phase5_6_fft_on.bin"
        in_arr = np.zeros((1024, 4), dtype=np.int16)
        in_arr[:, 0] = sig[:1024]
        in_arr[:, 1] = sig[:1024]
        in_arr.tofile(in_bin)
        subprocess.run(
            [str(REF_CLI), "process-dsp", "--in", str(in_bin), "--out", str(out_off_bin),
             "--gain-a", "32768", "--gain-b", "0", "--master", "32768", "--xfade", "0", "--snap"],
            capture_output=True, check=True,
        )
        subprocess.run(
            [str(REF_CLI), "process-dsp", "--in", str(in_bin), "--out", str(out_on_bin),
             "--gain-a", "32768", "--gain-b", "0", "--master", "32768", "--xfade", "0", "--a-bass-kill", "--snap"],
            capture_output=True, check=True,
        )
        ref_off_lr = np.fromfile(out_off_bin, dtype=np.int16).reshape(-1, 2)
        ref_on_lr = np.fromfile(out_on_bin, dtype=np.int16).reshape(-1, 2)
        mono_off = ((ref_off_lr[768:1024, 0].astype(np.int32) + ref_off_lr[768:1024, 1].astype(np.int32)) >> 1).astype(np.int16)
        mono_on = ((ref_on_lr[768:1024, 0].astype(np.int32) + ref_on_lr[768:1024, 1].astype(np.int32)) >> 1).astype(np.int16)
        return (
            np.array(sp_off.bands, dtype=np.int32),
            np.array(sp_on.bands, dtype=np.int32),
            numpy_fft256_bands(mono_off),
            numpy_fft256_bands(mono_on),
            m_off,
            m_on,
        )

    # 3a. Exact 150 Hz + 4 kHz dual-tone
    hw150_off, hw150_on, ref150_off, ref150_on, m_dual, _ = run_dual_tone_case(150.0, 4000.0)
    drop150_db = float(hw150_off[0] - hw150_on[0]) * (72.0 / 255.0)
    treb150_diff = int(abs(int(hw150_off[17]) - int(hw150_on[17])))
    assert m_dual.peak_a_q15 > 22000 and m_dual.rms_a_q15 > 12000, f"Unexpected VU meters: {m_dual}"
    assert drop150_db > 9.5, f"Expected >9.5 dB bass drop at 150 Hz, got {drop150_db:.2f} dB"
    assert treb150_diff <= 4, f"Expected 4 kHz band 17 intact, diff={treb150_diff}"
    assert abs(int(hw150_off[17]) - int(ref150_off[17])) <= 3

    # 3b. Deep bass 80 Hz + 4 kHz dual-tone (>18 dB Bass Kill attenuation)
    hw80_off, hw80_on, ref80_off, ref80_on, _, _ = run_dual_tone_case(80.0, 4000.0)
    drop80_db = float(hw80_off[0] - hw80_on[0]) * (72.0 / 255.0)
    treb80_diff = int(abs(int(hw80_off[17]) - int(hw80_on[17])))
    assert drop80_db > 18.0, f"Expected >18 dB bass drop at 80 Hz, got {drop80_db:.2f} dB"
    assert treb80_diff <= 4

    # 3c. Musical groove track (125 BPM kick + bass + synth) + live COM9 sustained poll rate benchmark
    n_mus = 96000  # 2.0 s
    tm = np.arange(n_mus, dtype=np.float64) / SAMPLE_RATE_HZ
    beat_t = tm % 0.48
    kick = np.exp(-beat_t * 24.0) * np.sin(2.0 * np.pi * (55.0 + 95.0 * np.exp(-beat_t * 35.0)) * beat_t)
    bass = 0.35 * np.sin(2.0 * np.pi * 110.0 * tm)
    synth = 0.25 * np.sin(2.0 * np.pi * 880.0 * tm) + 0.18 * np.sin(2.0 * np.pi * 3520.0 * tm)
    mus_l = np.clip(np.round(24000.0 * (0.65 * kick + bass + synth)), -32768, 32767).astype(np.int16)
    mus_r = np.clip(np.round(24000.0 * (0.65 * kick + bass + 0.85 * synth)), -32768, 32767).astype(np.int16)
    td.upload_words(0x00000, pack_stereo_words(mus_l, mus_r), sector_bytes=4096)
    td.set_deck_dsp(0, bass_kill=False, snap=True, clear_states=True)
    td.deck_cmd(0, DECK_CFG_SLOT, 0, 0x00000, n_mus)
    td.deck_cmd(0, DECK_SET_LOOP, 1, 0, n_mus)
    td.deck_cmd(0, DECK_SEEK, 0, 0, 0)
    td.deck_cmd(0, DECK_PLAY)

    # Sustained polling benchmark on COM9 while playing live musical track
    t_b0 = time.perf_counter()
    n_pair = 0
    mus_peak_max = 0
    mus_spec_max_b0 = 0
    while (time.perf_counter() - t_b0) < 1.5:
        mm = td.get_meters()
        sp = td.get_spectrum()
        mus_peak_max = max(mus_peak_max, mm.peak_ml_q15)
        mus_spec_max_b0 = max(mus_spec_max_b0, sp.bands[0])
        n_pair += 1
    dt_pair = time.perf_counter() - t_b0
    pair_hz = n_pair / dt_pair

    t_b1 = time.perf_counter()
    n_spec = 0
    while (time.perf_counter() - t_b1) < 1.5:
        _ = td.get_spectrum()
        n_spec += 1
    dt_spec = time.perf_counter() - t_b1
    spec_hz = n_spec / dt_spec

    td.deck_cmd(0, DECK_PAUSE)
    time.sleep(0.05)
    _ = td.get_meters() # read-and-clear while paused
    time.sleep(0.02)
    m_idle = td.get_meters()
    assert m_idle.peak_a_q15 == 0 and m_idle.peak_ml_q15 == 0, f"Read-and-clear did not zero peaks: {m_idle}"
    assert mus_peak_max > 15000 and mus_spec_max_b0 > 150

    # Plot FPGA live COM9 spectrum vs numpy.fft (150 Hz + 4 kHz & 80 Hz + 4 kHz Bass Kill)
    fig, axes = plt.subplots(2, 1, figsize=(12.5, 7.4), dpi=130)
    x_idx = np.arange(32)
    w = 0.36
    axes[0].bar(x_idx - w / 2, ref150_off * (72.0 / 255.0), width=w, bottom=-72.0, color="#90caf9", edgecolor="#1565c0", label="NumPy 256-pt Hann FFT (150 Hz + 4 kHz)")
    axes[0].bar(x_idx + w / 2, hw150_off * (72.0 / 255.0), width=w, bottom=-72.0, color="#1565c0", alpha=0.88, label="FPGA HW FFT via COM9 (Bass Kill OFF)")
    axes[0].bar(x_idx + w / 2, hw150_on * (72.0 / 255.0), width=w * 0.55, bottom=-72.0, color="#ff7043", alpha=0.92, label=f"FPGA HW FFT (Bass Kill ON: Band 0 -{drop150_db:.1f} dB)")
    axes[0].set_title(f"Physical Silicon 256-Point FFT vs NumPy (150 Hz + 4 kHz, Poll Rate = {spec_hz:.1f} Hz / Pair {pair_hz:.1f} Hz)")
    axes[0].set_ylabel("Magnitude (dBFS)")
    axes[0].set_ylim(-72.0, 2.0)
    axes[0].set_xticks(x_idx)
    axes[0].set_xticklabels([f"{int(round(c))}" for c in FFT_BAND_CENTERS_HZ], rotation=55, fontsize=7)
    axes[0].grid(True, axis="y", linestyle=":", alpha=0.5)
    axes[0].legend(loc="upper right", fontsize=8.2)

    axes[1].bar(x_idx - w / 2, ref80_on * (72.0 / 255.0), width=w, bottom=-72.0, color="#ffcc80", edgecolor="#ef6c00", label="NumPy 256-pt Hann FFT (80 Hz + 4 kHz, Bass Kill ON)")
    axes[1].bar(x_idx + w / 2, hw80_on * (72.0 / 255.0), width=w, bottom=-72.0, color="#ef6c00", alpha=0.88, label=f"FPGA HW FFT (80 Hz Bass Kill ON: Band 0 -{drop80_db:.1f} dB, Band 17 delta={treb80_diff} LSB)")
    axes[1].set_title("Deep Bass Kill Verification on Physical Silicon (80 Hz Attenuated > 18 dB, 4 kHz Preserved)")
    axes[1].set_xlabel("Band Center Frequency (Hz)")
    axes[1].set_ylabel("Magnitude (dBFS)")
    axes[1].set_ylim(-72.0, 2.0)
    axes[1].set_xticks(x_idx)
    axes[1].set_xticklabels([f"{int(round(c))}" for c in FFT_BAND_CENTERS_HZ], rotation=55, fontsize=7)
    axes[1].grid(True, axis="y", linestyle=":", alpha=0.5)
    axes[1].legend(loc="upper right", fontsize=8.2)

    out_plot.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_plot)
    plt.close(fig)

    print(
        f"  [PASS] VU PeakA={m_dual.peak_a_q15} RMSA={m_dual.rms_a_q15} | "
        f"150Hz+4kHz Band0={hw150_off[0]}->{hw150_on[0]} (-{drop150_db:.1f} dB), Band17={hw150_off[17]}->{hw150_on[17]} (ref={ref150_off[17]}) | "
        f"80Hz+4kHz Band0={hw80_off[0]}->{hw80_on[0]} (-{drop80_db:.1f} dB) | "
        f"Musical PeakML={mus_peak_max} | Poll: Spectrum={spec_hz:.1f} Hz, Meters+Spectrum={pair_hz:.1f} Hz"
    )
    return {
        "vu_dual_tone_peak_a": m_dual.peak_a_q15,
        "vu_dual_tone_rms_a": m_dual.rms_a_q15,
        "vu_dual_tone_peak_ml": m_dual.peak_ml_q15,
        "vu_dual_tone_rms_ml": m_dual.rms_ml_q15,
        "fft_150hz_band0_off": int(hw150_off[0]),
        "fft_150hz_band0_on": int(hw150_on[0]),
        "fft_150hz_drop_db": round(drop150_db, 2),
        "fft_150hz_band17_off": int(hw150_off[17]),
        "fft_150hz_band17_on": int(hw150_on[17]),
        "fft_150hz_band17_numpy_ref": int(ref150_off[17]),
        "fft_80hz_band0_off": int(hw80_off[0]),
        "fft_80hz_band0_on": int(hw80_on[0]),
        "fft_80hz_drop_db": round(drop80_db, 2),
        "musical_track_peak_ml": mus_peak_max,
        "musical_track_band0_peak": mus_spec_max_b0,
        "poll_rate_spectrum_hz": round(spec_hz, 2),
        "poll_rate_meters_plus_spectrum_hz": round(pair_hz, 2),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="COM9")
    ap.add_argument("--baud", type=int, default=3_000_000)
    args = ap.parse_args()

    plot_lim = ROOT / "docs" / "reports" / "plots" / "phase5_6_soft_limiter_curve.png"
    plot_fft = ROOT / "docs" / "reports" / "plots" / "phase5_6_hw_fft_validation.png"
    out_json = ROOT / "artifacts" / "phase5_6_hw_results.json"

    with TangDeckV3(port=args.port, baud=args.baud) as td:
        ping = td.ping()
        print(f"Hardware Ping: {ping}")
        assert ping["magic"].startswith("TD4") and ping["proto_ver"] == 3 and ping["sdram_ok"] == 1
        assert ping["phase"] == 0x56, f"Expected Milestone 3 phase=0x56, got 0x{ping['phase']:02X}"

        t1 = test_1_i2s_bringup(td)
        t2 = test_2_soft_limiter_0lsb(td, plot_lim)
        t3 = test_3_vu_fft_and_pollrate(td, plot_fft)

        # Restore clean Phase 4 backward-compatible defaults before exiting
        td.set_audio_cfg(
            i2s_enable=True,
            i2s_mute=False,
            i2s_swap_bck_data=False,
            i2s_test_tone=False,
            audio_pace_mode=False,
            limiter_enable=False,
            clear_i2s_err=True,
        )

    summary = {
        "device": "Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7)",
        "port": args.port,
        "baud": args.baud,
        "ping": ping,
        "test_1_i2s_bringup": t1,
        "test_2_soft_limiter_0lsb": t2,
        "test_3_vu_fft_pollrate": t3,
    }
    out_json.parent.mkdir(parents=True, exist_ok=True)
    with open(out_json, "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=2)
    print(f"\nALL MILESTONE 3 PHYSICAL SILICON TESTS PASSED! Results written to {out_json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
