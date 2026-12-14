"""Physical Tang Nano 20K (COM9 @ 3 Mbaud) End-to-End Phase 4B/4C/4D Validation Suite.

Executes:
  1. Benchmark 1: PC-to-FPGA bulk upload sector sweep (64..4096 B), streaming readback benchmark,
                  and intentional CRC fault-injection NACK retry recovery verification.
  2. Test 2: Deterministic synthetic dual-deck varispeed/loop/cue/EQ/Filter/crossfade 0-LSB proof.
  3. Test 3: Real 10s+10s musical stems live ~13s DJ transition mix + WAV export + 0-LSB proof + plots.
"""

from __future__ import annotations

import argparse
import json
import os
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
    CMD_SDRAM_WRITE_SECTOR,
    DECK_CFG_SLOT,
    DECK_JUMP_CUE,
    DECK_PAUSE,
    DECK_PLAY,
    DECK_SEEK,
    DECK_SET_CUE,
    DECK_SET_LOOP,
    DECK_SET_SPEED,
    REC_ARM,
    REC_START,
    REC_STOP,
    TangDeckV3,
    save_events_json,
    speed_ratio_to_q24,
    stereo_crc32,
)
from tangdeck_wav_tool import (
    SAMPLE_RATE_HZ,
    compute_sdram_layout,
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


def compare_hw_vs_ref(hw_words: np.ndarray, ref_wav: Path) -> Dict[str, int]:
    ref_words = prepare_wav_words(str(ref_wav), max_words=len(hw_words), prefilter_20k=False)
    if len(ref_words) != len(hw_words):
        raise AssertionError(f"Frame count mismatch: hw={len(hw_words)} ref={len(ref_words)}")
    hl, hr = unpack_stereo_words(hw_words)
    rl, rr = unpack_stereo_words(ref_words)
    dl = np.abs(hl.astype(np.int32) - rl.astype(np.int32))
    dr = np.abs(hr.astype(np.int32) - rr.astype(np.int32))
    max_err = int(max(int(np.max(dl)), int(np.max(dr))))
    mismatches = int(np.sum((dl != 0) | (dr != 0)))
    hw_crc = stereo_crc32(hw_words)
    ref_crc = stereo_crc32(ref_words)
    return {
        "frames": int(len(hw_words)),
        "max_abs_err_lsb": max_err,
        "mismatched_frames": mismatches,
        "hw_crc32": hw_crc,
        "ref_crc32": ref_crc,
    }


def synthesize_musical_stems(path_a: Path, path_b: Path, duration_s: float = 10.0) -> None:
    """Create two distinct, rich 48 kHz stereo stems (~125 BPM beat/bass + ~128 BPM chords/arp)."""
    n = int(round(duration_s * SAMPLE_RATE_HZ))
    t = np.arange(n, dtype=np.float64) / SAMPLE_RATE_HZ

    # --- Deck A: 125 BPM Punchy Kick + Snare + Hats + Driving Saw Bassline (A minor) ---
    bpm_a = 125.0
    beat_dur_a = 60.0 / bpm_a
    beat_phase = (t % beat_dur_a) / beat_dur_a
    beat_idx = np.floor(t / beat_dur_a).astype(np.int64)

    # Kick pitch drop 135 Hz -> 46 Hz
    kick_env = np.exp(-beat_phase * 9.5)
    kick_f = 46.0 + 95.0 * np.exp(-beat_phase * 28.0)
    kick_ph = 2.0 * np.pi * (46.0 * (beat_phase * beat_dur_a) + (95.0 * beat_dur_a / 28.0) * (1.0 - np.exp(-beat_phase * 28.0)))
    kick = 0.58 * kick_env * np.sin(kick_ph)

    # Snare on beats 2 & 4
    rng = np.random.default_rng(12345)
    noise = rng.standard_normal(n)
    snare_gate = ((beat_idx % 2) == 1).astype(np.float64)
    snare_env = snare_gate * np.exp(-beat_phase * 14.0)
    snare = 0.24 * snare_env * (0.65 * noise + 0.35 * np.sin(2.0 * np.pi * 195.0 * t))

    # 8th-note off-beat open hi-hat
    eighth_dur = beat_dur_a / 2.0
    eighth_phase = (t % eighth_dur) / eighth_dur
    eighth_idx = np.floor(t / eighth_dur).astype(np.int64)
    hat_gate = ((eighth_idx % 2) == 1).astype(np.float64)
    # High-passed noise approximation via 1st difference
    hp_noise = np.concatenate([[0.0], np.diff(noise)]) * 0.5
    hat = 0.14 * hat_gate * np.exp(-eighth_phase * 16.0) * hp_noise

    # Driving 16th bassline: A1(55Hz), F1(43.65Hz), G1(49Hz), E1(41.2Hz) per bar
    bass_notes = [55.0, 55.0, 43.654, 49.0]
    bar_idx = np.floor(t / (4.0 * beat_dur_a)).astype(np.int64) % len(bass_notes)
    bass_freq = np.array([bass_notes[i] for i in bar_idx])
    sub_dur = beat_dur_a / 4.0
    sub_ph = (t % sub_dur) / sub_dur
    bass_env = np.exp(-sub_ph * 4.0)
    # Bandlimited additive sawtooth (harmonics 1..6) for rich bass
    b_phase = np.cumsum(2.0 * np.pi * bass_freq / SAMPLE_RATE_HZ)
    bass = np.zeros(n, dtype=np.float64)
    for k in range(1, 7):
        bass += ((-1.0) ** (k + 1)) * np.sin(k * b_phase) / k
    bass = 0.26 * bass_env * bass

    a_mono = kick + snare + bass
    a_l = np.clip(a_mono + 1.10 * hat, -0.92, 0.92)
    a_r = np.clip(a_mono + 0.85 * hat + 0.04 * bass_env * np.sin(b_phase + 0.5), -0.92, 0.92)
    wa = pack_stereo_words(
        np.rint(a_l * 32767.0).astype("<i2"),
        np.rint(a_r * 32767.0).astype("<i2"),
    )
    save_stereo_wav(str(path_a), wa, SAMPLE_RATE_HZ)

    # --- Deck B: 128 BPM Lush Detuned Pad Chords + 16th Stereo Arpeggio (A minor) ---
    bpm_b = 128.0
    beat_dur_b = 60.0 / bpm_b
    bar_dur_b = 4.0 * beat_dur_b
    bar_b = np.floor(t / bar_dur_b).astype(np.int64) % 4
    chords = [
        (220.00, 261.63, 329.63),  # Am
        (174.61, 220.00, 261.63),  # Fmaj
        (196.00, 246.94, 293.66),  # Gmaj
        (164.81, 196.00, 246.94),  # Em
    ]
    pad_l = np.zeros(n, dtype=np.float64)
    pad_r = np.zeros(n, dtype=np.float64)
    for idx_c, (f1, f2, f3) in enumerate(chords):
        mask = (bar_b == idx_c).astype(np.float64)
        for freq in (f1, f2, f3):
            pad_l += mask * 0.12 * (np.sin(2.0 * np.pi * freq * t) + 0.5 * np.sin(2.0 * np.pi * (freq * 1.003) * t + 0.4))
            pad_r += mask * 0.12 * (np.sin(2.0 * np.pi * (freq * 0.997) * t + 0.9) + 0.5 * np.sin(2.0 * np.pi * (freq * 2.0) * t) * 0.3)

    # 16th-note plucky arpeggio riding on top
    arp_dur = beat_dur_b / 4.0
    arp_step = np.floor(t / arp_dur).astype(np.int64) % 4
    arp_ph = (t % arp_dur) / arp_dur
    arp_env = np.exp(-arp_ph * 7.5)
    chord_arr = np.array(chords, dtype=np.float64)
    arp_freqs = chord_arr[bar_b, arp_step % 3] * np.where(arp_step == 3, 2.0, 1.0)
    arp_phase = np.cumsum(2.0 * np.pi * arp_freqs / SAMPLE_RATE_HZ)
    arp_sig = 0.28 * arp_env * (np.sin(arp_phase) + 0.4 * np.sin(2.0 * arp_phase) + 0.15 * np.sin(3.0 * arp_phase))
    pan = 0.5 + 0.38 * np.sin(2.0 * np.pi * 0.5 * t)

    b_l = np.clip(pad_l + arp_sig * np.sqrt(1.0 - pan), -0.92, 0.92)
    b_r = np.clip(pad_r + arp_sig * np.sqrt(pan), -0.92, 0.92)
    wb = pack_stereo_words(
        np.rint(b_l * 32767.0).astype("<i2"),
        np.rint(b_r * 32767.0).astype("<i2"),
    )
    save_stereo_wav(str(path_b), wb, SAMPLE_RATE_HZ)


def run_benchmark_1(td: TangDeckV3, out_plot: Path) -> Dict[str, object]:
    print("\n=== BENCHMARK 1: PC-TO-FPGA BULK UPLOAD & FAULT-INJECTION RETRY ===")
    rng = np.random.default_rng(2026)

    # 1. Explicit CRC fault-injection retry verification
    known = np.array([0xCAFEBABE, 0x11223344, 0x55667788, 0x99AABBCC], dtype="<u4")
    td.write_sector(100, known.tobytes())
    corrupt_val = np.array([0xDEADBEEF], dtype="<u4")
    bad_hdr = struct.pack("<IHH", 100, 4, 0)
    bad_pkt = td.build_frame(td._next_seq(), CMD_SDRAM_WRITE_SECTOR, bad_hdr + corrupt_val.tobytes(), corrupt_crc=True)
    td.ser.write(bad_pkt)
    td.ser.flush()
    pkt = td._read_packet(time.perf_counter() + 0.5)
    if pkt is None or pkt[1] != 0xFF or pkt[2][1] != 0x01:
        raise AssertionError(f"Expected RSP_NACK BAD_CRC, got {pkt}")
    rb_after_nack = td.read_words(100, 4, window_words=64, inter_pkt_us=0)
    if not np.array_equal(rb_after_nack, known):
        raise AssertionError("Corrupted packet mutated SDRAM contents!")
    # Valid retry overwrite
    new_first = np.array([0x13572468], dtype="<u4")
    td.write_sector(100, new_first.tobytes())
    rb_after_retry = td.read_words(100, 1, window_words=64, inter_pkt_us=0)
    if rb_after_retry[0] != 0x13572468:
        raise AssertionError("Valid retry failed to update SDRAM!")
    print("  [PASS] Fault-injection CRC-16 NACK rejected corrupt write & retry restored data cleanly")

    # 2. Sector size upload sweep
    sector_sizes = [64, 256, 512, 1024, 2048, 4096]
    sweep_results = []
    for sec_b in sector_sizes:
        n_words = 32768 if sec_b == 64 else 65536  # 128 KiB for 64B, 256 KiB for 256..4096B
        payload = rng.integers(0, 0xFFFFFFFF, size=n_words, dtype="<u4")
        stats = td.upload_words(0, payload, sector_bytes=sec_b)
        crc_host = stereo_crc32(payload)
        crc_hw = td.sdram_crc32(0, n_words)
        if crc_host != crc_hw:
            raise AssertionError(f"Upload CRC32 mismatch at sector={sec_b} B")
        sweep_results.append(
            {
                "sector_bytes": sec_b,
                "payload_kib": round(n_words * 4 / 1024.0, 1),
                "elapsed_s": round(stats["elapsed_s"], 4),
                "goodput_kib_s": round(stats["goodput_kib_s"], 2),
                "wire_kib_s": round(stats["wire_kib_s"], 2),
                "retries": int(stats["retries"]),
                "crc32_hex": f"0x{crc_hw:08X}",
            }
        )
        print(
            f"  Sector {sec_b:4d} B: {stats['payload_kib'] if 'payload_kib' in stats else n_words*4/1024:.0f} KiB "
            f"-> goodput={stats['goodput_kib_s']:6.2f} KiB/s, wire={stats['wire_kib_s']:6.2f} KiB/s, retries={int(stats['retries'])}"
        )

    # 3. Streaming readback throughput benchmark (65,536 words = 256 KiB)
    ref_dl = rng.integers(0, 0xFFFFFFFF, size=65536, dtype="<u4")
    td.upload_words(0, ref_dl, sector_bytes=4096)
    t0 = time.perf_counter()
    dl_words = td.read_words(0, 65536, window_words=512, inter_pkt_us=60)
    dl_elapsed = max(1e-6, time.perf_counter() - t0)
    if not np.array_equal(dl_words, ref_dl):
        raise AssertionError("256 KiB streaming readback mismatch!")
    dl_kib_s = (65536 * 4 / 1024.0) / dl_elapsed
    print(f"  [PASS] 256 KiB streaming SDRAM readback: {dl_kib_s:.2f} KiB/s (0 bit errors)")

    # Plot benchmark
    fig, ax = plt.subplots(figsize=(8.2, 4.6), dpi=140)
    x = np.arange(len(sweep_results))
    secs = [f"{r['sector_bytes']} B" for r in sweep_results]
    gp = [r["goodput_kib_s"] for r in sweep_results]
    wp = [r["wire_kib_s"] for r in sweep_results]
    w = 0.36
    b1 = ax.bar(x - w / 2, wp, w, label="Raw Wire Rate (KiB/s)", color="#607d8b")
    b2 = ax.bar(x + w / 2, gp, w, label="Effective Audio Goodput (KiB/s)", color="#1e88e5")
    ax.axhline(dl_kib_s, color="#2e7d32", linestyle="--", linewidth=1.4, label=f"Streaming Readback ({dl_kib_s:.1f} KiB/s)")
    ax.set_xticks(x)
    ax.set_xticklabels(secs)
    ax.set_ylabel("Throughput (KiB/s)")
    ax.set_title("TangDeck Phase 4B: Measured PC-to-FPGA (COM9 @ 3 Mbaud) Upload & Readback")
    ax.grid(axis="y", linestyle=":", alpha=0.5)
    ax.legend()
    for rect in b2:
        h = rect.get_height()
        ax.text(rect.get_x() + rect.get_width() / 2, h + 3, f"{h:.1f}", ha="center", va="bottom", fontsize=8)
    out_plot.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_plot)
    plt.close(fig)

    return {
        "fault_injection_nack_retry_pass": True,
        "sector_sweep": sweep_results,
        "streaming_readback_256kib_kib_s": round(dl_kib_s, 2),
    }


def run_test_2_synthetic_0lsb(td: TangDeckV3) -> Dict[str, object]:
    print("\n=== TEST 2: DETERMINISTIC SYNTHETIC DUAL-DECK MIX (COM9 -> 0-LSB CHECK) ===")
    n_frames = 48000  # 1.0 s stems
    t = np.arange(n_frames, dtype=np.float64) / SAMPLE_RATE_HZ
    a_l = np.rint((0.45 * np.sin(2.0 * np.pi * 110.0 * t) + 0.30 * np.sin(2.0 * np.pi * 2200.0 * t)) * 32000.0).astype("<i2")
    a_r = np.rint((0.40 * np.cos(2.0 * np.pi * 165.0 * t) + 0.28 * np.sin(2.0 * np.pi * 3500.0 * t)) * 32000.0).astype("<i2")
    b_l = np.rint((0.45 * np.sin(2.0 * np.pi * 277.18 * t) + 0.25 * np.sin(2.0 * np.pi * 4800.0 * t)) * 32000.0).astype("<i2")
    b_r = np.rint((0.40 * np.cos(2.0 * np.pi * 329.63 * t) + 0.25 * np.sin(2.0 * np.pi * 1400.0 * t)) * 32000.0).astype("<i2")
    wa = pack_stereo_words(a_l, a_r)
    wb = pack_stereo_words(b_l, b_r)

    wav_a = ROOT / "artifacts" / "audio" / "phase4_synth_a.wav"
    wav_b = ROOT / "artifacts" / "audio" / "phase4_synth_b.wav"
    save_stereo_wav(str(wav_a), wa, SAMPLE_RATE_HZ)
    save_stereo_wav(str(wav_b), wb, SAMPLE_RATE_HZ)

    base_a, base_b, base_rec = 0, 65536, 131072
    td.upload_words(base_a, wa, sector_bytes=4096)
    td.upload_words(base_b, wb, sector_bytes=4096)

    td.deck_cmd(0, DECK_CFG_SLOT, 0, base_a, n_frames)
    td.deck_cmd(1, DECK_CFG_SLOT, 0, base_b, n_frames)
    td.deck_cmd(0, DECK_SET_SPEED, 1, speed_ratio_to_q24(1.00), 0)
    td.deck_cmd(1, DECK_SET_SPEED, 1, speed_ratio_to_q24(0.95), 0)
    td.deck_cmd(1, DECK_SET_CUE, 0, 8000, 0)
    td.set_ctrl(0x8000, 0x8000, 0x8000, 0x2000, xfade_linear=False, snap=True)
    td.set_deck_dsp(0, 0x8000, 0x8000, 0x8000, filter_pos=32, filter_res=0, snap=True)
    td.set_deck_dsp(1, 0x8000, 0x8000, 0x8000, filter_pos=32, filter_res=0, snap=True)

    td.rec_cmd(REC_ARM, base_rec, 200000)
    td.rec_cmd(REC_START)
    td.deck_cmd(0, DECK_PLAY)
    td.deck_cmd(1, DECK_PLAY)

    time.sleep(0.35)
    td.deck_cmd(0, DECK_SET_SPEED, 0, speed_ratio_to_q24(1.16), 0)  # +16%
    td.deck_cmd(1, DECK_SET_SPEED, 0, speed_ratio_to_q24(0.84), 0)  # -16%
    td.set_deck_dsp(0, 0x7000, 0x8000, 0xA000, filter_pos=44, filter_res=2, bass_kill=True)

    time.sleep(0.45)
    td.deck_cmd(0, DECK_SET_LOOP, 1, 6000, 14000)
    td.set_ctrl(0x8000, 0x8000, 0x8000, 0xD000, xfade_linear=False, snap=False)

    time.sleep(0.45)
    td.deck_cmd(1, DECK_JUMP_CUE, 1, 0, 0)
    td.set_deck_dsp(0, 0x9000, 0x7800, 0x8000, filter_pos=26, filter_res=1, bass_kill=False)

    time.sleep(0.45)
    td.rec_cmd(REC_STOP)
    td.deck_cmd(0, DECK_PAUSE)
    td.deck_cmd(1, DECK_PAUSE)

    st = td.status()
    t_wait = time.perf_counter() + 2.0
    while (not st.rec_done or st.rec_flushing) and time.perf_counter() < t_wait:
        time.sleep(0.01)
        st = td.status()
    assert st.rec_done and st.rec_frames > 10000, f"Synthetic rec failed: {st}"
    assert st.err_flags == 0 and st.rec_ovf == 0 and st.ev_ovf == 0 and st.underrun_a == 0 and st.underrun_b == 0
    assert st.max_cyc < 1500

    hw_words = td.read_words(base_rec, st.rec_frames, window_words=512, inter_pkt_us=60)
    events = td.read_event_log(st.ev_count)

    ev_bin = ROOT / "artifacts" / "audio" / "phase4_synth_events.bin"
    hw_wav = ROOT / "artifacts" / "audio" / "phase4_hw_synth_mix.wav"
    ref_wav = ROOT / "artifacts" / "audio" / "phase4_ref_synth_mix.wav"
    save_stereo_wav(str(hw_wav), hw_words, SAMPLE_RATE_HZ)
    write_events_bin(events, ev_bin)
    run_ref_replay(wav_a, wav_b, ev_bin, st.rec_frames, ref_wav)

    cmp = compare_hw_vs_ref(hw_words, ref_wav)
    print(f"  [PASS] Synthetic Silicon Replay: frames={cmp['frames']}, events={st.ev_count}, max_err={cmp['max_abs_err_lsb']} LSB, hw_crc=0x{st.rec_crc32:08X}, ref_crc=0x{cmp['ref_crc32']:08X}, max_cyc={st.max_cyc}/1500")
    if cmp["max_abs_err_lsb"] != 0 or cmp["ref_crc32"] != st.rec_crc32:
        raise AssertionError(f"Synthetic 0-LSB failed: {cmp}")
    cmp["events"] = st.ev_count
    cmp["max_cyc"] = st.max_cyc
    return cmp


def run_test_3_musical_session(td: TangDeckV3, out_plot: Path) -> Dict[str, object]:
    print("\n=== TEST 3: MUSICAL LIVE DJ SESSION ON PHYSICAL SILICON (COM9 -> WAV + 0-LSB) ===")
    wav_a = ROOT / "artifacts" / "audio" / "deck_a_beats_bass.wav"
    wav_b = ROOT / "artifacts" / "audio" / "deck_b_chords_arp.wav"
    synthesize_musical_stems(wav_a, wav_b, duration_s=10.0)

    layout = compute_sdram_layout(10.0, 10.0, 20.0)
    wa = prepare_wav_words(str(wav_a), layout["a_max_words"], prefilter_20k=True)
    wb = prepare_wav_words(str(wav_b), layout["b_max_words"], prefilter_20k=True)
    wav_a_up = ROOT / "artifacts" / "audio" / "deck_a_beats_bass_48k_pf.wav"
    wav_b_up = ROOT / "artifacts" / "audio" / "deck_b_chords_arp_48k_pf.wav"
    save_stereo_wav(str(wav_a_up), wa, SAMPLE_RATE_HZ)
    save_stereo_wav(str(wav_b_up), wb, SAMPLE_RATE_HZ)

    st_up_a = td.upload_words(layout["a_base"], wa, sector_bytes=4096)
    st_up_b = td.upload_words(layout["b_base"], wb, sector_bytes=4096)
    assert td.sdram_crc32(layout["a_base"], len(wa)) == stereo_crc32(wa)
    assert td.sdram_crc32(layout["b_base"], len(wb)) == stereo_crc32(wb)
    print(f"  Uploaded 10s+10s stems: A={st_up_a['goodput_kib_s']:.1f} KiB/s, B={st_up_b['goodput_kib_s']:.1f} KiB/s")

    td.deck_cmd(0, DECK_CFG_SLOT, 0, layout["a_base"], len(wa))
    td.deck_cmd(1, DECK_CFG_SLOT, 0, layout["b_base"], len(wb))
    # Beatmatch 128 BPM Deck B down to 125 BPM (0.9765625x)
    td.deck_cmd(0, DECK_SET_SPEED, 1, speed_ratio_to_q24(1.0000), 0)
    td.deck_cmd(1, DECK_SET_SPEED, 1, speed_ratio_to_q24(125.0 / 128.0), 0)
    td.deck_cmd(1, DECK_SET_CUE, 0, 0, 0)

    td.set_ctrl(0x8000, 0x8000, 0x8000, 0x0000, xfade_linear=False, snap=True)
    td.set_deck_dsp(0, 0x8000, 0x8000, 0x8000, filter_pos=32, filter_res=0, bass_kill=False, snap=True)
    td.set_deck_dsp(1, 0x4000, 0x8000, 0x8800, filter_pos=48, filter_res=2, bass_kill=True, snap=True)

    td.rec_cmd(REC_ARM, layout["rec_base"], layout["rec_max_words"])
    td.rec_cmd(REC_START)
    td.deck_cmd(0, DECK_PLAY)

    # Live ~13.0s DJ Transition choreography
    time.sleep(2.4)
    # 2.4s: Drop Deck B synced with Bass Kill + HP resonant filter sweep, start xfade in
    td.deck_cmd(1, DECK_PLAY)
    td.set_ctrl(0x8000, 0x8000, 0x8000, 0x5800, xfade_linear=False, snap=False)
    for fpos in (44, 40, 36):
        time.sleep(0.55)
        td.set_deck_dsp(1, 0x6000, 0x8000, 0x9000, filter_pos=fpos, filter_res=2, bass_kill=True)

    # 4.6s: Center mix + Bass Swap (B Bass Kill OFF, A Bass Kill ON) + smooth tempo push +4%
    td.set_ctrl(0x8000, 0x8000, 0x8000, 0x8800, xfade_linear=False, snap=False)
    td.set_deck_dsp(1, 0x8800, 0x8000, 0x8000, filter_pos=32, filter_res=0, bass_kill=False)
    td.set_deck_dsp(0, 0x8000, 0x7000, 0x9000, filter_pos=38, filter_res=1, bass_kill=True)
    td.deck_cmd(0, DECK_SET_SPEED, 0, speed_ratio_to_q24(1.04), 0)
    td.deck_cmd(1, DECK_SET_SPEED, 0, speed_ratio_to_q24((125.0 / 128.0) * 1.04), 0)

    # 6.8s: Seamless 0.5s Loop Roll on Deck A while crossfading toward Deck B
    time.sleep(1.8)
    td.deck_cmd(0, DECK_SET_LOOP, 1, 96000, 120000)
    td.set_ctrl(0x8000, 0x8000, 0x8000, 0xD000, xfade_linear=False, snap=False)

    # 9.0s: Finish crossfade to Deck B solo + warm resonant LPF sweep
    time.sleep(2.0)
    td.set_ctrl(0x8000, 0x8000, 0x8000, 0xFFFF, xfade_linear=False, snap=False)
    for fpos in (22, 26, 32):
        time.sleep(0.75)
        td.set_deck_dsp(1, 0x8800, 0x8000, 0x8000, filter_pos=fpos, filter_res=2, bass_kill=False)

    time.sleep(1.4)
    td.rec_cmd(REC_STOP)
    td.deck_cmd(0, DECK_PAUSE)
    td.deck_cmd(1, DECK_PAUSE)

    st = td.status()
    t_wait = time.perf_counter() + 3.0
    while (not st.rec_done or st.rec_flushing) and time.perf_counter() < t_wait:
        time.sleep(0.02)
        st = td.status()

    assert st.rec_done and st.rec_frames >= 480000, f"Expected >= 10s recorded mix, got {st.rec_frames} ({st})"
    assert st.err_flags == 0 and st.rec_ovf == 0 and st.ev_ovf == 0 and st.underrun_a == 0 and st.underrun_b == 0
    assert st.max_cyc < 1500

    print(f"  Recorded {st.rec_frames} frames ({st.rec_frames / SAMPLE_RATE_HZ:.2f} s), events={st.ev_count}, hw_crc=0x{st.rec_crc32:08X}")
    hw_words = td.read_words(layout["rec_base"], st.rec_frames, window_words=512, inter_pkt_us=60)
    events = td.read_event_log(st.ev_count)

    hw_mix_wav = ROOT / "artifacts" / "audio" / "phase4_hw_dj_mix.wav"
    ref_mix_wav = ROOT / "artifacts" / "audio" / "phase4_ref_dj_mix.wav"
    ev_json = ROOT / "artifacts" / "audio" / "phase4_hw_dj_events.json"
    ev_bin = ROOT / "artifacts" / "audio" / "phase4_hw_dj_events.bin"

    save_stereo_wav(str(hw_mix_wav), hw_words, SAMPLE_RATE_HZ)
    save_events_json(events, str(ev_json))
    write_events_bin(events, ev_bin)
    run_ref_replay(wav_a_up, wav_b_up, ev_bin, st.rec_frames, ref_mix_wav)

    cmp = compare_hw_vs_ref(hw_words, ref_mix_wav)
    print(f"  [PASS] Musical DJ Mix 0-LSB Check: max_err={cmp['max_abs_err_lsb']} LSB, mismatches={cmp['mismatched_frames']}, hw_crc=0x{st.rec_crc32:08X}, ref_crc=0x{cmp['ref_crc32']:08X}")
    if cmp["max_abs_err_lsb"] != 0 or cmp["ref_crc32"] != st.rec_crc32:
        raise AssertionError(f"Musical mix 0-LSB failed: {cmp}")

    # Generate 4-panel session plot
    hl, hr = unpack_stereo_words(hw_words)
    ref_words = prepare_wav_words(str(ref_mix_wav), max_words=len(hw_words), prefilter_20k=False)
    rl, _ = unpack_stereo_words(ref_words)
    t_ax = np.arange(len(hl)) / SAMPLE_RATE_HZ
    res = hl.astype(np.int32) - rl.astype(np.int32)

    fig, axes = plt.subplots(3, 1, figsize=(10.0, 8.2), dpi=140, sharex=True)
    step = max(1, len(hl) // 6000)
    axes[0].plot(t_ax[::step], hl[::step] / 32768.0, color="#1565c0", linewidth=0.6, label="FPGA Hardware SDRAM Recording (L)")
    axes[0].set_ylabel("Amplitude (Q1.15)")
    axes[0].set_title(f"TangDeck Phase 4 Physical Silicon Live DJ Mix ({st.rec_frames / SAMPLE_RATE_HZ:.2f} s @ 48 kHz, CRC32=0x{st.rec_crc32:08X})")
    axes[0].grid(True, linestyle=":", alpha=0.5)
    axes[0].legend(loc="upper right")

    axes[1].specgram(hl.astype(np.float64) / 32768.0, NFFT=1024, Fs=SAMPLE_RATE_HZ, noverlap=512, cmap="magma", vmin=-110, vmax=-20)
    axes[1].set_ylabel("Freq (Hz)")
    axes[1].set_ylim(0, 16000)
    axes[1].set_title("Hardware Master Spectrogram (Beatmatch + Bass Kill Swap + Resonant Filter Sweep + Crossfade)")

    # Event timeline (xfade & speed)
    xf_t, xf_v = [0.0], [0.0]
    for e in events:
        if e.ev_type == 0x01:
            xf_t.append(e.frame_idx / SAMPLE_RATE_HZ)
            xf_v.append(((e.word3 >> 16) & 0xFFFF) / 65535.0)
    xf_t.append(t_ax[-1])
    xf_v.append(xf_v[-1])
    ax2_r = axes[2].twinx()
    axes[2].step(xf_t, xf_v, where="post", color="#ef6c00", linewidth=1.8, label="Crossfader (0=Deck A -> 1=Deck B)")
    ax2_r.plot(t_ax[::step], res[::step], color="#2e7d32", linewidth=0.9, label="HW - C++20 Residual (0 LSB)")
    axes[2].set_ylabel("Crossfader")
    axes[2].set_ylim(-0.05, 1.05)
    ax2_r.set_ylabel("Error (LSB)")
    ax2_r.set_ylim(-2.0, 2.0)
    axes[2].set_xlabel("Time (s)")
    axes[2].grid(True, linestyle=":", alpha=0.5)
    axes[2].legend(loc="upper left")
    ax2_r.legend(loc="lower right")

    out_plot.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_plot)
    plt.close(fig)

    cmp["duration_s"] = round(st.rec_frames / SAMPLE_RATE_HZ, 3)
    cmp["events"] = st.ev_count
    cmp["max_cyc"] = st.max_cyc
    cmp["upload_a_kib_s"] = round(st_up_a["goodput_kib_s"], 2)
    cmp["upload_b_kib_s"] = round(st_up_b["goodput_kib_s"], 2)
    return cmp


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="COM9")
    ap.add_argument("--baud", type=int, default=3_000_000)
    args = ap.parse_args()

    plot_bench = ROOT / "docs" / "reports" / "plots" / "phase4_pc_upload_benchmark.png"
    plot_session = ROOT / "docs" / "reports" / "plots" / "phase4_hw_dj_session.png"
    out_json = ROOT / "artifacts" / "phase4_hw_results.json"

    with TangDeckV3(port=args.port, baud=args.baud) as td:
        ping = td.ping()
        print(f"Hardware Ping: {ping}")
        assert ping["magic"].startswith("TD4") and ping["proto_ver"] == 3 and ping["sdram_ok"] == 1

        b1 = run_benchmark_1(td, plot_bench)
        t2 = run_test_2_synthetic_0lsb(td)
        t3 = run_test_3_musical_session(td, plot_session)

    summary = {
        "device": "Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7)",
        "port": args.port,
        "baud": args.baud,
        "ping": ping,
        "benchmark_1_pc_upload": b1,
        "test_2_synthetic_0lsb": t2,
        "test_3_musical_dj_session": t3,
    }
    out_json.parent.mkdir(parents=True, exist_ok=True)
    with open(out_json, "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=2)
    print(f"\nALL HARDWARE TESTS PASSED! Results written to {out_json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
