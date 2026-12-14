"""WAV preparation, 48 kHz Q1.15 resampling/prefiltering, and SDRAM upload utility for TangDeck."""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import tempfile
import wave
from typing import Optional, Tuple

import numpy as np

from tangdeck_v3 import (
    DECK_CFG_SLOT,
    REC_CFG,
    TangDeckV3,
    stereo_crc32,
)

SDRAM_TOTAL_WORDS = 2 * 1024 * 1024  # 8 MiB = 2,097,152 32-bit words
SAMPLE_RATE_HZ = 48_000


def _read_wav_pcm_bytes(path: str) -> Tuple[int, np.ndarray]:
    """Read PCM 8/16/24/32 WAV via stdlib wave + numpy (or float/extensible via fallback)."""
    try:
        with wave.open(path, "rb") as wf:
            nch = wf.getnchannels()
            sw = wf.getsampwidth()
            sr = wf.getframerate()
            nframes = wf.getnframes()
            raw = wf.readframes(nframes)
        if sw == 1:
            arr = (np.frombuffer(raw, dtype=np.uint8).astype(np.float64) - 128.0) / 128.0
        elif sw == 2:
            arr = np.frombuffer(raw, dtype="<i2").astype(np.float64) / 32768.0
        elif sw == 3:
            b = np.frombuffer(raw, dtype=np.uint8).reshape(-1, 3)
            s = (b[:, 0].astype(np.int32)) | (b[:, 1].astype(np.int32) << 8) | (b[:, 2].astype(np.int32) << 16)
            s = (s ^ 0x800000) - 0x800000
            arr = s.astype(np.float64) / 8388608.0
        elif sw == 4:
            arr = np.frombuffer(raw, dtype="<i4").astype(np.float64) / 2147483648.0
        else:
            raise ValueError(f"Unsupported sample width {sw}")
        arr = arr.reshape(-1, nch)
        return sr, arr
    except Exception:
        # Optional scipy / soundfile / ffmpeg fallback (handles IEEE float WAVs or compressed containers)
        try:
            import soundfile as sf  # type: ignore

            data, sr = sf.read(path, dtype="float64", always_2d=True)
            return int(sr), data
        except Exception:
            pass
        try:
            from scipy.io import wavfile  # type: ignore

            sr, data = wavfile.read(path)
            if data.ndim == 1:
                data = data[:, None]
            if np.issubdtype(data.dtype, np.integer):
                info = np.iinfo(data.dtype)
                if info.min == 0:
                    data = (data.astype(np.float64) - 128.0) / 128.0
                else:
                    data = data.astype(np.float64) / float(-info.min)
            else:
                data = data.astype(np.float64)
            return int(sr), data
        except Exception:
            pass
        ffmpeg = shutil.which("ffmpeg")
        if ffmpeg:
            with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
                tmp_wav = tf.name
            try:
                subprocess.run(
                    [ffmpeg, "-y", "-i", path, "-ac", "2", "-ar", str(SAMPLE_RATE_HZ), "-sample_fmt", "s16", tmp_wav],
                    check=True,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                return _read_wav_pcm_bytes(tmp_wav)
            finally:
                if os.path.exists(tmp_wav):
                    os.remove(tmp_wav)
        raise


def to_stereo_float(data: np.ndarray) -> np.ndarray:
    if data.ndim == 1:
        return np.column_stack([data, data])
    if data.shape[1] == 1:
        return np.column_stack([data[:, 0], data[:, 0]])
    return data[:, :2]


def design_kaiser_lowpass(cutoff_hz: float, fs_hz: float, num_taps: int = 127, beta: float = 8.5) -> np.ndarray:
    """Linear-phase windowed-sinc low-pass FIR normalized to unity DC gain."""
    fc = cutoff_hz / fs_hz
    n = np.arange(num_taps, dtype=np.float64) - (num_taps - 1) / 2.0
    h = np.where(n == 0.0, 2.0 * fc, np.sin(2.0 * np.pi * fc * n) / (np.pi * n))
    win = np.kaiser(num_taps, beta)
    h *= win
    h /= np.sum(h)
    return h


def resample_linear_fft(audio: np.ndarray, src_sr: int, dst_sr: int = SAMPLE_RATE_HZ) -> np.ndarray:
    """High-quality bandlimited resample to dst_sr using FFT or numpy interpolation."""
    if src_sr == dst_sr:
        return audio
    n_in = audio.shape[0]
    n_out = max(1, int(round(n_in * float(dst_sr) / float(src_sr))))
    try:
        from scipy.signal import resample_poly  # type: ignore
        import math

        g = math.gcd(src_sr, dst_sr)
        up = dst_sr // g
        dn = src_sr // g
        return resample_poly(audio, up, dn, axis=0)
    except Exception:
        # Pure numpy windowed-sinc / FFT resampling
        if src_sr > dst_sr:
            # Anti-aliasing lowpass at 0.45 * dst_sr
            h = design_kaiser_lowpass(0.45 * dst_sr, float(src_sr), num_taps=127)
            audio = np.column_stack([np.convolve(audio[:, c], h, mode="same") for c in range(2)])
        x_old = np.linspace(0.0, 1.0, n_in, endpoint=False)
        x_new = np.linspace(0.0, 1.0, n_out, endpoint=False)
        out = np.column_stack([np.interp(x_new, x_old, audio[:, c]) for c in range(2)])
        return out


def prepare_wav_words(
    path: str,
    max_words: Optional[int] = None,
    prefilter_20k: bool = False,
) -> np.ndarray:
    """Load WAV, resample to 48 kHz stereo, optionally prefilter at 20 kHz, and pack Q1.15 uint32 words."""
    sr, raw = _read_wav_pcm_bytes(path)
    st = to_stereo_float(raw)
    if sr != SAMPLE_RATE_HZ:
        st = resample_linear_fft(st, sr, SAMPLE_RATE_HZ)
    if prefilter_20k:
        h = design_kaiser_lowpass(20_000.0, float(SAMPLE_RATE_HZ), num_taps=127, beta=8.6)
        st = np.column_stack([np.convolve(st[:, c], h, mode="same") for c in range(2)])
    if max_words is not None and st.shape[0] > max_words:
        st = st[:max_words]
    q15 = np.clip(np.rint(st * 32768.0), -32768, 32767).astype("<i2")
    return pack_stereo_words(q15[:, 0], q15[:, 1])


def pack_stereo_words(left_q15: np.ndarray, right_q15: np.ndarray) -> np.ndarray:
    l_u16 = np.asarray(left_q15, dtype="<i2").view("<u2").astype("<u4")
    r_u16 = np.asarray(right_q15, dtype="<i2").view("<u2").astype("<u4")
    return (l_u16 | (r_u16 << 16)).astype("<u4")


def unpack_stereo_words(words: np.ndarray) -> Tuple[np.ndarray, np.ndarray]:
    w = np.asarray(words, dtype="<u4")
    l_q15 = (w & 0xFFFF).astype("<u2").view("<i2")
    r_q15 = ((w >> 16) & 0xFFFF).astype("<u2").view("<i2")
    return l_q15, r_q15


def save_stereo_wav(path: str, words: np.ndarray, sample_rate: int = SAMPLE_RATE_HZ) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    l_q15, r_q15 = unpack_stereo_words(words)
    interleaved = np.column_stack([l_q15, r_q15]).astype("<i2")
    with wave.open(path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(interleaved.tobytes())


def compute_sdram_layout(deck_a_sec: float, deck_b_sec: float, rec_sec: float) -> dict:
    a_words = int(round(deck_a_sec * SAMPLE_RATE_HZ))
    b_words = int(round(deck_b_sec * SAMPLE_RATE_HZ))
    r_words = int(round(rec_sec * SAMPLE_RATE_HZ))
    # 32-word alignment for clean SDRAM burst boundaries
    a_base = 0
    b_base = (a_base + a_words + 31) & ~31
    r_base = (b_base + b_words + 31) & ~31
    total = r_base + r_words
    if total > SDRAM_TOTAL_WORDS:
        raise ValueError(
            f"Requested SDRAM layout {total} words ({total * 4 / (1024*1024):.2f} MiB) exceeds 8 MiB ({SDRAM_TOTAL_WORDS} words)"
        )
    return {
        "a_base": a_base,
        "a_max_words": a_words,
        "b_base": b_base,
        "b_max_words": b_words,
        "rec_base": r_base,
        "rec_max_words": r_words,
        "total_words": total,
    }


def _print_progress(label: str, done: int, total: int, retries: int, rate: float) -> None:
    pct = 100.0 * done / max(1, total)
    eta = (total - done) / max(1.0, rate * 1024.0)
    print(f"\r[{label}] {done}/{total} B ({pct:5.1f}%) | {rate:6.1f} KiB/s | retries={retries} | ETA={eta:4.1f}s", end="", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="TangDeck WAV 48 kHz Q1.15 uploader & verifier")
    ap.add_argument("--port", default="COM9")
    ap.add_argument("--baud", type=int, default=3_000_000)
    ap.add_argument("--deck-a", help="Path to Deck A WAV file")
    ap.add_argument("--deck-b", help="Path to Deck B WAV file")
    ap.add_argument("--deck-a-sec", type=float, default=10.0)
    ap.add_argument("--deck-b-sec", type=float, default=10.0)
    ap.add_argument("--rec-sec", type=float, default=20.0)
    ap.add_argument("--sector-bytes", type=int, default=2048, choices=[64, 256, 512, 1024, 2048, 4096])
    ap.add_argument("--prefilter-20k", action="store_true")
    ap.add_argument("--verify-readback", action="store_true")
    args = ap.parse_args()

    layout = compute_sdram_layout(args.deck_a_sec, args.deck_b_sec, args.rec_sec)
    print(
        f"SDRAM Slot Layout: A={layout['a_base']}..+{layout['a_max_words']}, "
        f"B={layout['b_base']}..+{layout['b_max_words']}, "
        f"REC={layout['rec_base']}..+{layout['rec_max_words']} "
        f"({layout['total_words']}/{SDRAM_TOTAL_WORDS} words)"
    )

    with TangDeckV3(port=args.port, baud=args.baud) as td:
        info = td.ping()
        print(f"Connected: {info}")
        if args.deck_a:
            wa = prepare_wav_words(args.deck_a, layout["a_max_words"], prefilter_20k=args.prefilter_20k)
            st_a = td.upload_words(
                layout["a_base"], wa, sector_bytes=args.sector_bytes,
                progress_cb=lambda d, t, r, sp: _print_progress("DECK A", d, t, r, sp),
            )
            print()
            crc_host = stereo_crc32(wa)
            crc_hw = td.sdram_crc32(layout["a_base"], len(wa))
            if crc_host != crc_hw:
                raise RuntimeError(f"Deck A CRC32 mismatch: host=0x{crc_host:08X} hw=0x{crc_hw:08X}")
            td.deck_cmd(0, DECK_CFG_SLOT, 0, layout["a_base"], len(wa))
            print(f"Deck A uploaded: {len(wa)} frames ({st_a['goodput_kib_s']:.1f} KiB/s, retries={int(st_a['retries'])}, CRC32=0x{crc_hw:08X})")
            if args.verify_readback:
                rb = td.read_words(layout["a_base"], len(wa))
                if not np.array_equal(rb, wa):
                    raise RuntimeError("Deck A full readback verification failed!")
                print("Deck A full readback PASS (0 errors)")

        if args.deck_b:
            wb = prepare_wav_words(args.deck_b, layout["b_max_words"], prefilter_20k=args.prefilter_20k)
            st_b = td.upload_words(
                layout["b_base"], wb, sector_bytes=args.sector_bytes,
                progress_cb=lambda d, t, r, sp: _print_progress("DECK B", d, t, r, sp),
            )
            print()
            crc_host = stereo_crc32(wb)
            crc_hw = td.sdram_crc32(layout["b_base"], len(wb))
            if crc_host != crc_hw:
                raise RuntimeError(f"Deck B CRC32 mismatch: host=0x{crc_host:08X} hw=0x{crc_hw:08X}")
            td.deck_cmd(1, DECK_CFG_SLOT, 0, layout["b_base"], len(wb))
            print(f"Deck B uploaded: {len(wb)} frames ({st_b['goodput_kib_s']:.1f} KiB/s, retries={int(st_b['retries'])}, CRC32=0x{crc_hw:08X})")
            if args.verify_readback:
                rb = td.read_words(layout["b_base"], len(wb))
                if not np.array_equal(rb, wb):
                    raise RuntimeError("Deck B full readback verification failed!")
                print("Deck B full readback PASS (0 errors)")

        td.rec_cmd(REC_CFG, layout["rec_base"], layout["rec_max_words"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
