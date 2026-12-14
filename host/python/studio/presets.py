"""Preset musical stem generator, waveform envelope, filter LUT info, and event helpers."""

from __future__ import annotations

import math
import struct
from pathlib import Path
from typing import Any, Dict, List, Sequence, Tuple

import numpy as np

from tangdeck_v3 import (
    DECK_CFG_SLOT,
    DECK_JUMP_CUE,
    DECK_PAUSE,
    DECK_PLAY,
    DECK_SEEK,
    DECK_SET_CUE,
    DECK_SET_LOOP,
    DECK_SET_SPEED,
    EV_AUDIO_CFG,
    EV_DECK_CMD,
    EV_DECK_DSP,
    EV_MIXER_CTRL,
    FFT_BAND_EDGES,
    HwEvent128,
)
from tangdeck_wav_tool import (
    SAMPLE_RATE_HZ,
    pack_stereo_words,
    save_stereo_wav,
    unpack_stereo_words,
)

Q_LEVELS: Tuple[float, ...] = (math.sqrt(0.5), math.sqrt(2.0), 2.5, 4.0)


def synthesize_demo_stems(
    path_a: Path,
    path_b: Path,
    duration_s: float = 10.0,
) -> Tuple[np.ndarray, np.ndarray]:
    """Generate Deck A (125 BPM bass/kick/hat groove) and Deck B (128 BPM chords/arp) stems."""
    n = int(round(duration_s * SAMPLE_RATE_HZ))
    t = np.arange(n, dtype=np.float64) / SAMPLE_RATE_HZ

    # --- Deck A: 125 BPM Punchy Kick + Snare + Hats + Driving Saw Bassline (A minor) ---
    bpm_a = 125.0
    beat_dur_a = 60.0 / bpm_a
    beat_phase = (t % beat_dur_a) / beat_dur_a
    beat_idx = np.floor(t / beat_dur_a).astype(np.int64)

    kick_env = np.exp(-beat_phase * 9.5)
    kick_ph = 2.0 * np.pi * (
        46.0 * (beat_phase * beat_dur_a)
        + (95.0 * beat_dur_a / 28.0) * (1.0 - np.exp(-beat_phase * 28.0))
    )
    kick = 0.58 * kick_env * np.sin(kick_ph)

    rng = np.random.default_rng(12345)
    noise = rng.standard_normal(n)
    snare_gate = ((beat_idx % 2) == 1).astype(np.float64)
    snare_env = snare_gate * np.exp(-beat_phase * 14.0)
    snare = 0.24 * snare_env * (0.65 * noise + 0.35 * np.sin(2.0 * np.pi * 195.0 * t))

    eighth_dur = beat_dur_a / 2.0
    eighth_phase = (t % eighth_dur) / eighth_dur
    eighth_idx = np.floor(t / eighth_dur).astype(np.int64)
    hat_gate = ((eighth_idx % 2) == 1).astype(np.float64)
    hp_noise = np.concatenate([[0.0], np.diff(noise)]) * 0.5
    hat = 0.14 * hat_gate * np.exp(-eighth_phase * 16.0) * hp_noise

    bass_notes = np.array([55.0, 55.0, 43.654, 49.0], dtype=np.float64)
    bar_idx = np.floor(t / (4.0 * beat_dur_a)).astype(np.int64) % len(bass_notes)
    bass_freq = bass_notes[bar_idx]
    sub_dur = beat_dur_a / 4.0
    sub_ph = (t % sub_dur) / sub_dur
    bass_env = np.exp(-sub_ph * 4.0)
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
            pad_l += mask * 0.12 * (
                np.sin(2.0 * np.pi * freq * t)
                + 0.5 * np.sin(2.0 * np.pi * (freq * 1.003) * t + 0.4)
            )
            pad_r += mask * 0.12 * (
                np.sin(2.0 * np.pi * (freq * 0.997) * t + 0.9)
                + 0.5 * np.sin(2.0 * np.pi * (freq * 2.0) * t) * 0.3
            )

    arp_dur = beat_dur_b / 4.0
    arp_step = np.floor(t / arp_dur).astype(np.int64) % 4
    arp_ph = (t % arp_dur) / arp_dur
    arp_env = np.exp(-arp_ph * 7.5)
    chord_arr = np.array(chords, dtype=np.float64)
    arp_freqs = chord_arr[bar_b, arp_step % 3] * np.where(arp_step == 3, 2.0, 1.0)
    arp_phase = np.cumsum(2.0 * np.pi * arp_freqs / SAMPLE_RATE_HZ)
    arp_sig = 0.28 * arp_env * (
        np.sin(arp_phase) + 0.4 * np.sin(2.0 * arp_phase) + 0.15 * np.sin(3.0 * arp_phase)
    )
    pan = 0.5 + 0.38 * np.sin(2.0 * np.pi * 0.5 * t)

    b_l = np.clip(pad_l + arp_sig * np.sqrt(1.0 - pan), -0.92, 0.92)
    b_r = np.clip(pad_r + arp_sig * np.sqrt(pan), -0.92, 0.92)
    wb = pack_stereo_words(
        np.rint(b_l * 32767.0).astype("<i2"),
        np.rint(b_r * 32767.0).astype("<i2"),
    )
    save_stereo_wav(str(path_b), wb, SAMPLE_RATE_HZ)
    return wa, wb


def compute_waveform_envelope(words: np.ndarray, num_bins: int = 400) -> List[Dict[str, float]]:
    """Compute a downsampled peak/RMS mono envelope for the HTML5 canvas waveform."""
    n = len(words)
    if n == 0:
        return [{"pk": 0.0, "rms": 0.0} for _ in range(num_bins)]
    l_q15, r_q15 = unpack_stereo_words(words)
    mono = (l_q15.astype(np.float64) + r_q15.astype(np.float64)) * (0.5 / 32768.0)

    usable = (n // num_bins) * num_bins
    if usable > 0 and n >= num_bins:
        trimmed = mono[:usable].reshape(num_bins, -1)
        pks = np.max(np.abs(trimmed), axis=1)
        rmss = np.sqrt(np.mean(trimmed * trimmed, axis=1))
        return [
            {"pk": round(float(pks[i]), 4), "rms": round(float(rmss[i]), 4)}
            for i in range(num_bins)
        ]

    # Short track fallback (< num_bins samples)
    chunks = np.array_split(mono, num_bins)
    out: List[Dict[str, float]] = []
    for ch in chunks:
        if len(ch) == 0:
            out.append({"pk": 0.0, "rms": 0.0})
        else:
            out.append(
                {
                    "pk": round(float(np.max(np.abs(ch))), 4),
                    "rms": round(float(np.sqrt(np.mean(ch * ch))), 4),
                }
            )
    return out


def filter_pos_to_info(pos: int, res: int = 0) -> Dict[str, Any]:
    """Map hardware filter_pos (0..63) and filter_res (0..3) to mode, cutoff Hz, and Q."""
    p = max(0, min(63, int(pos)))
    r = max(0, min(3, int(res)))
    q = round(Q_LEVELS[r], 2)
    if p <= 30:
        fc = 80.0 * ((18000.0 / 80.0) ** (p / 30.0))
        return {"mode": "LPF", "fc_hz": round(fc, 1), "q": q}
    if p in (31, 32):
        return {"mode": "OFF", "fc_hz": None, "q": q}
    fc = 40.0 * ((12000.0 / 40.0) ** ((p - 33) / 30.0))
    return {"mode": "HPF", "fc_hz": round(fc, 1), "q": q}


def numpy_fft256_bands(mono_q15: np.ndarray) -> List[int]:
    """Reference 256-pt Hann FFT matching fft256_spectrum.sv (-72..0 dBFS -> 0..255)."""
    n_fft = 256
    if len(mono_q15) < n_fft:
        padded = np.zeros(n_fft, dtype=np.int16)
        padded[: len(mono_q15)] = mono_q15
        mono_q15 = padded
    else:
        mono_q15 = mono_q15[:n_fft]
    w = 0.5 * (1.0 - np.cos(2.0 * np.pi * np.arange(n_fft) / float(n_fft)))
    x = (mono_q15.astype(np.float64) / 32768.0) * w
    spec = np.fft.rfft(x) / (n_fft / 4.0)
    db = 20.0 * np.log10(np.maximum(np.abs(spec), 1e-12))
    bands: List[int] = []
    for lo, hi in FFT_BAND_EDGES:
        pk_db = float(np.max(db[lo : hi + 1]))
        val = int(round((pk_db + 72.0) / 72.0 * 255.0))
        bands.append(max(0, min(255, val)))
    return bands


def write_events_bin(events: Sequence[HwEvent128], path: Path) -> None:
    """Serialize HwEvent128 sequence into 16-byte little-endian records for tangdeck_ref_cli."""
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


def decode_hw_event(ev: HwEvent128) -> Dict[str, Any]:
    """Decode a 128-bit hardware event log record into a UI-friendly dictionary."""
    t_s = round(ev.frame_idx / float(SAMPLE_RATE_HZ), 4)
    deck_lbl = "A" if ev.deck_id == 0 else ("B" if ev.deck_id == 1 else "-")

    if ev.ev_type == EV_MIXER_CTRL:
        ga = ev.word2 & 0xFFFF
        gb = (ev.word2 >> 16) & 0xFFFF
        mg = ev.word3 & 0xFFFF
        xf = (ev.word3 >> 16) & 0xFFFF
        lin = bool(ev.sub_id & 0x01)
        snap = bool(ev.sub_id & 0x02)
        summary = (
            f"XF={xf/65535.0*100:.0f}% GA=0x{ga:04X} GB=0x{gb:04X} "
            f"M=0x{mg:04X}{' LIN' if lin else ''}{' SNAP' if snap else ''}"
        )
        type_name = "MIXER_CTRL"
        deck_lbl = "M"
    elif ev.ev_type == EV_DECK_DSP:
        deck_lbl = "A" if (ev.sub_id & 0x01) == 0 else "B"
        bk = bool(ev.sub_id & 0x02)
        byp = bool(ev.sub_id & 0x04)
        fpos = ev.arg0 & 0x3F
        fres = (ev.arg0 >> 6) & 0x03
        eq_l = ev.word2 & 0xFFFF
        eq_m = (ev.word2 >> 16) & 0xFFFF
        eq_h = ev.word3 & 0xFFFF
        finfo = filter_pos_to_info(fpos, fres)
        fdesc = finfo["mode"] if finfo["fc_hz"] is None else f"{finfo['mode']} {int(round(finfo['fc_hz']))}Hz"
        summary = (
            f"EQ=({eq_l/32768:.2f},{eq_m/32768:.2f},{eq_h/32768:.2f}) "
            f"FLT={fdesc} Q={finfo['q']:.2f}"
            + (" BK" if bk else "")
            + (" BYP" if byp else "")
        )
        type_name = "DECK_DSP"
    elif ev.ev_type == EV_DECK_CMD:
        op_names = {
            DECK_PLAY: "PLAY",
            DECK_PAUSE: "PAUSE",
            DECK_SEEK: "SEEK",
            DECK_SET_CUE: "SET_CUE",
            DECK_JUMP_CUE: "JUMP_CUE",
            DECK_SET_LOOP: "SET_LOOP",
            DECK_SET_SPEED: "SET_SPEED",
            DECK_CFG_SLOT: "CFG_SLOT",
        }
        op = op_names.get(ev.sub_id, f"OP_0x{ev.sub_id:02X}")
        if ev.sub_id == DECK_SET_SPEED:
            ratio = ev.word2 / float(0x01000000)
            summary = f"{op} {ratio:.4f}x ({(ratio - 1.0)*100:+.1f}%)"
        elif ev.sub_id == DECK_SET_LOOP:
            summary = f"{op} {'ON' if (ev.arg0 & 1) else 'OFF'} [{ev.word2}..{ev.word3}]"
        elif ev.sub_id == DECK_CFG_SLOT:
            summary = f"{op} base={ev.word2} len={ev.word3}"
        elif ev.sub_id in (DECK_SEEK, DECK_SET_CUE):
            summary = f"{op} pos={ev.word2}"
        else:
            summary = op
        type_name = "DECK_CMD"
    elif ev.ev_type == EV_AUDIO_CFG:
        flags = ev.sub_id
        mask = ev.deck_id if ev.deck_id != 0 else 0xFF
        parts = []
        if mask & 0x01:
            parts.append(f"I2S={'ON' if (flags & 0x01) else 'OFF'}")
        if mask & 0x02:
            parts.append(f"MUTE={'ON' if (flags & 0x02) else 'OFF'}")
        if mask & 0x04:
            parts.append(f"SWAP={'ON' if (flags & 0x04) else 'OFF'}")
        if mask & 0x08:
            parts.append(f"TONE={'ON' if (flags & 0x08) else 'OFF'}")
        if mask & 0x10:
            parts.append(f"PACE={'DAC' if (flags & 0x10) else '72M'}")
        if mask & 0x20:
            parts.append(f"LIM={'ON' if (flags & 0x20) else 'OFF'}")
        summary = " ".join(parts) if parts else f"flags=0x{flags:02X}"
        type_name = "AUDIO_CFG"
        deck_lbl = "SYS"
    else:
        type_name = f"EV_0x{ev.ev_type:02X}"
        summary = f"sub=0x{ev.sub_id:02X} w2=0x{ev.word2:08X} w3=0x{ev.word3:08X}"

    return {
        "frame_idx": ev.frame_idx,
        "time_s": t_s,
        "type": type_name,
        "deck": deck_lbl,
        "summary": summary,
    }
