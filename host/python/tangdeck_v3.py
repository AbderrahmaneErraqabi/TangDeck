"""Host UART Protocol v3 driver for TangDeck Phase 4 (COM9 @ 3,000,000 baud)."""

from __future__ import annotations

import dataclasses
import json
import struct
import time
import zlib
from typing import Callable, Dict, List, Optional, Sequence, Tuple

import numpy as np
import serial

CMD_PING = 0x01
CMD_SDRAM_WRITE_SECTOR = 0x03
CMD_SDRAM_CRC32 = 0x04
CMD_SDRAM_READ_WINDOW = 0x05
CMD_SET_CTRL = 0x10
CMD_SET_DECK_DSP = 0x11
CMD_DECK_CMD = 0x12
CMD_REC_CMD = 0x13
CMD_READ_EVENT_LOG = 0x14
CMD_STATUS = 0x15
CMD_SET_AUDIO_CFG = 0x16
CMD_GET_METERS = 0x17
CMD_GET_SPECTRUM = 0x18
RSP_NACK = 0xFF

EV_MIXER_CTRL = 0x01
EV_DECK_DSP = 0x02
EV_DECK_CMD = 0x03
EV_AUDIO_CFG = 0x04

FFT_BAND_EDGES: Tuple[Tuple[int, int], ...] = (
    (1, 1), (2, 2), (3, 3), (4, 4), (5, 5), (6, 6), (7, 7),
    (8, 8), (9, 9), (10, 10), (11, 11), (12, 12), (13, 13), (14, 14),
    (15, 16), (17, 18), (19, 20), (21, 22), (23, 24), (25, 26),
    (27, 30), (31, 34), (35, 38), (39, 42),
    (43, 50), (51, 58), (59, 66), (67, 74),
    (75, 87), (88, 100), (101, 113), (114, 127),
)
FFT_BAND_CENTERS_HZ: Tuple[float, ...] = tuple(
    0.5 * (lo + hi) * (48000.0 / 256.0) for lo, hi in FFT_BAND_EDGES
)

# Deck commands (EV_DECK_CMD sub_id)
DECK_PLAY = 0x01
DECK_PAUSE = 0x02
DECK_SEEK = 0x03
DECK_SET_CUE = 0x04
DECK_JUMP_CUE = 0x05
DECK_SET_LOOP = 0x06
DECK_SET_SPEED = 0x07
DECK_CFG_SLOT = 0x08

# Recorder sub-commands
REC_ARM = 0x01
REC_START = 0x02
REC_STOP = 0x03
REC_CFG = 0x04

SPEED_UNITY_Q24 = 0x01000000
SPEED_MIN_Q24 = 0x00D70A3D
SPEED_MAX_Q24 = 0x0128F5C3


def speed_ratio_to_q24(ratio: float) -> int:
    val = int(round(ratio * float(SPEED_UNITY_Q24)))
    return max(SPEED_MIN_Q24, min(SPEED_MAX_Q24, val))


def crc16_ccitt(data: bytes) -> int:
    crc = 0xFFFF
    for b in data:
        crc ^= (b << 8)
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


def stereo_words_to_bytes(words: np.ndarray) -> bytes:
    """Pack uint32 stereo words ({R[15:0], L[15:0]}) as little-endian byte stream."""
    arr = np.asarray(words, dtype="<u4")
    return arr.tobytes()


def stereo_crc32(words: np.ndarray) -> int:
    """IEEE 802.3 CRC-32 matching mix_recorder.sv and tangdeck_ref::compute_stereo_crc32."""
    return zlib.crc32(stereo_words_to_bytes(words)) & 0xFFFFFFFF


@dataclasses.dataclass
class HwStatus:
    rec_flags: int
    deck_flags: int
    err_flags: int
    rec_frames: int
    rec_crc32: int
    ev_count: int
    ev_ovf: int
    rec_ovf: int
    underrun_a: int
    underrun_b: int
    a_pos: int
    b_pos: int
    a_speed_cur: int
    b_speed_cur: int
    clip_cnt: int
    max_cyc: int
    pq_count: int

    @property
    def rec_armed(self) -> bool:
        return bool(self.rec_flags & 0x01)

    @property
    def rec_active(self) -> bool:
        return bool(self.rec_flags & 0x02)

    @property
    def rec_flushing(self) -> bool:
        return bool(self.rec_flags & 0x04)

    @property
    def rec_done(self) -> bool:
        return bool(self.rec_flags & 0x08)

    @property
    def sdram_init_done(self) -> bool:
        return bool(self.deck_flags & 0x10)


@dataclasses.dataclass
class HwEvent128:
    frame_idx: int
    ev_type: int
    sub_id: int
    deck_id: int
    arg0: int
    word2: int
    word3: int

    def to_dict(self) -> Dict[str, int]:
        return dataclasses.asdict(self)


@dataclasses.dataclass
class AudioMeters:
    peak_a_q15: int
    peak_b_q15: int
    peak_ml_q15: int
    peak_mr_q15: int
    rms_a_q15: int
    rms_b_q15: int
    rms_ml_q15: int
    rms_mr_q15: int
    limiter_gr_cur_q15: int
    limiter_gr_min_q15: int
    clip_flags: int
    audio_cfg_byte: int
    i2s_underrun_cnt: int
    i2s_overflow_cnt: int
    fft_frame_cnt: int
    rec_frames: int
    a_pos: int
    b_pos: int

    @property
    def pll2_lock(self) -> bool:
        return bool(self.audio_cfg_byte & 0x40)

    @property
    def fft_valid_seen(self) -> bool:
        return bool(self.audio_cfg_byte & 0x80)


@dataclasses.dataclass
class SpectrumFrame:
    frame_cnt: int
    flags: int
    clip_flags: int
    limiter_gr_cur_q15: int
    bands: List[int]

    @property
    def pll2_lock(self) -> bool:
        return bool(self.flags & 0x10)

    @property
    def fft_busy(self) -> bool:
        return bool(self.flags & 0x08)

    @property
    def fft_valid_seen(self) -> bool:
        return bool(self.flags & 0x04)


class TangDeckV3:
    """Reliable binary protocol v3 driver over 3 Mbaud UART."""

    def __init__(self, port: str = "COM9", baud: int = 3_000_000, timeout: float = 0.25):
        self.port = port
        self.baud = baud
        self.ser = serial.Serial(port=port, baudrate=baud, timeout=timeout, write_timeout=2.0)
        try:
            self.ser.set_buffer_size(rx_size=131072, tx_size=131072)
        except Exception:
            pass
        self.ser.reset_input_buffer()
        self.ser.reset_output_buffer()
        self._seq = 1
        self._rx_buf = bytearray()

    def close(self) -> None:
        if self.ser and self.ser.is_open:
            self.ser.close()

    def __enter__(self) -> "TangDeckV3":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def _next_seq(self) -> int:
        s = self._seq
        self._seq = (self._seq + 1) & 0xFFFF
        return s

    @staticmethod
    def build_frame(seq: int, cmd: int, payload: bytes = b"", corrupt_crc: bool = False) -> bytes:
        hdr = struct.pack("<HBH", seq & 0xFFFF, cmd & 0xFF, len(payload))
        body = hdr + payload
        crc = crc16_ccitt(body)
        if corrupt_crc:
            crc ^= 0x00FF
        return b"\xA5\x5A" + body + struct.pack("<H", crc)

    def _read_packet(self, deadline: float) -> Optional[Tuple[int, int, bytes]]:
        while time.perf_counter() < deadline:
            # Parse from existing buffer first
            while True:
                idx = self._rx_buf.find(b"\xA5\x5A")
                if idx < 0:
                    if len(self._rx_buf) >= 1 and self._rx_buf[-1] == 0xA5:
                        self._rx_buf = self._rx_buf[-1:]
                    else:
                        self._rx_buf.clear()
                    break
                if idx > 0:
                    del self._rx_buf[:idx]
                if len(self._rx_buf) < 7:
                    break
                seq, cmd, plen = struct.unpack_from("<HBH", self._rx_buf, 2)
                if plen > 64:
                    del self._rx_buf[:2]
                    continue
                total = 7 + plen + 2
                if len(self._rx_buf) < total:
                    break
                body = bytes(self._rx_buf[2 : 7 + plen])
                got_crc = struct.unpack_from("<H", self._rx_buf, 7 + plen)[0]
                del self._rx_buf[:total]
                if crc16_ccitt(body) != got_crc:
                    continue
                return seq, cmd, body[5:]

            avail = self.ser.in_waiting
            chunk = self.ser.read(avail if avail > 0 else 1)
            if chunk:
                self._rx_buf.extend(chunk)
        return None

    def request(
        self,
        cmd: int,
        payload: bytes = b"",
        timeout_s: float = 0.35,
        retries: int = 5,
    ) -> Tuple[int, int, bytes, int]:
        """Send one command packet and await matching response; returns (seq, cmd, payload, retry_cnt)."""
        attempt = 0
        while True:
            seq = self._next_seq()
            frame = self.build_frame(seq, cmd, payload, corrupt_crc=False)
            self.ser.write(frame)
            self.ser.flush()
            deadline = time.perf_counter() + timeout_s
            while time.perf_counter() < deadline:
                pkt = self._read_packet(deadline)
                if pkt is None:
                    break
                rseq, rcmd, rpay = pkt
                if rseq != seq:
                    continue
                if rcmd == RSP_NACK:
                    err = rpay[1] if len(rpay) >= 2 else 0xFF
                    if attempt < retries:
                        attempt += 1
                        break
                    raise RuntimeError(f"FPGA NACK cmd=0x{cmd:02X} seq={seq} err=0x{err:02X}")
                if rcmd == (cmd | 0x80):
                    return rseq, rcmd, rpay, attempt
            else:
                if attempt >= retries:
                    raise TimeoutError(f"Timeout waiting for cmd=0x{cmd:02X} seq={seq}")
                attempt += 1
                continue
            # broken from inner loop due to NACK or timeout -> retry
            if pkt is None and attempt < retries:
                attempt += 1
            elif pkt is None:
                raise TimeoutError(f"Timeout waiting for cmd=0x{cmd:02X} seq={seq}")

    def ping(self) -> Dict[str, int]:
        _, _, pay, _ = self.request(CMD_PING, b"")
        magic, ver, phase, clk_mhz, sdram_ok, sec_log2, tx_max, _, _ = struct.unpack("<4sBBBBBBBB", pay)
        return {
            "magic": magic.decode("ascii", errors="replace"),
            "proto_ver": ver,
            "phase": phase,
            "clk_mhz": clk_mhz,
            "sdram_ok": sdram_ok,
            "max_sector_bytes": 1 << sec_log2,
            "tx_max_payload": tx_max,
        }

    def write_sector(self, word_addr: int, data_bytes: bytes, retries: int = 6) -> int:
        if len(data_bytes) == 0 or len(data_bytes) > 4096 or (len(data_bytes) % 4) != 0:
            raise ValueError(f"Invalid sector byte length {len(data_bytes)}")
        hdr = struct.pack("<IHH", word_addr, len(data_bytes), 0)
        _, _, pay, rcnt = self.request(CMD_SDRAM_WRITE_SECTOR, hdr + data_bytes, timeout_s=0.6, retries=retries)
        status, _, written_words, ack_addr = struct.unpack("<BBHI", pay)
        if status != 0 or written_words != (len(data_bytes) // 4) or ack_addr != word_addr:
            raise RuntimeError(f"Write sector error status={status} words={written_words}")
        return rcnt

    def upload_words(
        self,
        base_word_addr: int,
        words: np.ndarray,
        sector_bytes: int = 2048,
        progress_cb: Optional[Callable[[int, int, int, float], None]] = None,
    ) -> Dict[str, float]:
        raw = stereo_words_to_bytes(words)
        total_bytes = len(raw)
        total_retries = 0
        sectors = 0
        t0 = time.perf_counter()
        wire_bytes = 0
        for off in range(0, total_bytes, sector_bytes):
            chunk = raw[off : off + sector_bytes]
            rcnt = self.write_sector(base_word_addr + (off // 4), chunk)
            total_retries += rcnt
            sectors += 1
            wire_bytes += (1 + rcnt) * (9 + 8 + len(chunk))
            if progress_cb is not None:
                done = off + len(chunk)
                elapsed = max(1e-6, time.perf_counter() - t0)
                progress_cb(done, total_bytes, total_retries, (done / 1024.0) / elapsed)
        elapsed = max(1e-6, time.perf_counter() - t0)
        return {
            "bytes": float(total_bytes),
            "words": float(total_bytes // 4),
            "sector_bytes": float(sector_bytes),
            "sectors": float(sectors),
            "retries": float(total_retries),
            "elapsed_s": elapsed,
            "goodput_kib_s": (total_bytes / 1024.0) / elapsed,
            "wire_kib_s": (wire_bytes / 1024.0) / elapsed,
        }

    def sdram_crc32(self, start_word: int, word_count: int) -> int:
        pay = struct.pack("<II", start_word, word_count)
        _, _, rpay, _ = self.request(CMD_SDRAM_CRC32, pay, timeout_s=max(1.0, word_count / 200000.0))
        status = rpay[0]
        if status != 0:
            raise RuntimeError(f"CMD_SDRAM_CRC32 error status={status}")
        return struct.unpack_from("<I", rpay, 4)[0]

    def read_words(
        self,
        start_word: int,
        word_count: int,
        window_words: int = 512,
        inter_pkt_us: int = 60,
    ) -> np.ndarray:
        """Windowed streaming SDRAM readback with automatic per-chunk missing/CRC retry."""
        out = np.zeros(word_count, dtype="<u4")
        pos = 0
        while pos < word_count:
            cnt = min(window_words, word_count - pos)
            received: Dict[int, np.ndarray] = {}
            base_seq = self._next_seq()
            # Reserve sequence space for streamed sub-packets
            n_expected_pkts = (cnt + 9) // 10
            self._seq = (base_seq + n_expected_pkts) & 0xFFFF

            req_pay = struct.pack("<IHH", start_word + pos, cnt, inter_pkt_us)
            self.ser.write(self.build_frame(base_seq, CMD_SDRAM_READ_WINDOW, req_pay))
            self.ser.flush()

            idle_deadline = time.perf_counter() + max(0.6, cnt * (inter_pkt_us * 1e-6 + 0.0004) + 0.3)
            got_words = 0
            while got_words < cnt and time.perf_counter() < idle_deadline:
                pkt = self._read_packet(min(idle_deadline, time.perf_counter() + 0.2))
                if pkt is None:
                    break
                _, rcmd, rpay = pkt
                if rcmd != (CMD_SDRAM_READ_WINDOW | 0x80) or len(rpay) < 8:
                    continue
                off = struct.unpack_from("<I", rpay, 0)[0]
                arr = np.frombuffer(rpay[4:], dtype="<u4")
                for i, w in enumerate(arr):
                    wi = off + i
                    if wi < cnt and wi not in received:
                        received[wi] = w
                        out[pos + wi] = w
                        got_words += 1

            # Retry any missing small slices individually
            missing = [i for i in range(cnt) if i not in received]
            idx = 0
            while idx < len(missing):
                run_s = missing[idx]
                run_n = 1
                while idx + run_n < len(missing) and missing[idx + run_n] == run_s + run_n and run_n < 10:
                    run_n += 1
                sseq = self._next_seq()
                self.ser.write(self.build_frame(sseq, CMD_SDRAM_READ_WINDOW, struct.pack("<IHH", start_word + pos + run_s, run_n, 0)))
                self.ser.flush()
                pkt = self._read_packet(time.perf_counter() + 0.5)
                if pkt is None or pkt[1] != (CMD_SDRAM_READ_WINDOW | 0x80):
                    raise TimeoutError(f"Retry read failed at word {start_word + pos + run_s}")
                arr = np.frombuffer(pkt[2][4:], dtype="<u4")
                for k, w in enumerate(arr[:run_n]):
                    out[pos + run_s + k] = w
                idx += run_n

            pos += cnt
        return out

    def set_ctrl(
        self,
        gain_a: int = 0x8000,
        gain_b: int = 0x8000,
        master_gain: int = 0x8000,
        xfade_pos: int = 0x8000,
        xfade_linear: bool = False,
        snap: bool = False,
    ) -> None:
        flags = (0x01 if xfade_linear else 0) | (0x02 if snap else 0)
        pay = struct.pack("<BBHHHH", flags, 0, gain_a, gain_b, master_gain, xfade_pos)
        self.request(CMD_SET_CTRL, pay)

    def set_deck_dsp(
        self,
        deck_id: int,
        eq_low: int = 0x8000,
        eq_mid: int = 0x8000,
        eq_high: int = 0x8000,
        filter_pos: int = 32,
        filter_res: int = 0,
        bass_kill: bool = False,
        eq_bypass: bool = False,
        snap: bool = False,
        clear_states: bool = False,
    ) -> None:
        flags = (
            (deck_id & 0x01)
            | (0x02 if bass_kill else 0)
            | (0x04 if eq_bypass else 0)
            | (0x08 if snap else 0)
            | (0x10 if clear_states else 0)
        )
        fbyte = ((filter_res & 0x03) << 6) | (filter_pos & 0x3F)
        pay = struct.pack("<BBHHHH", flags, fbyte, eq_low, eq_mid, eq_high, 0)
        self.request(CMD_SET_DECK_DSP, pay)

    def deck_cmd(self, deck_id: int, op: int, arg0: int = 0, w2: int = 0, w3: int = 0) -> None:
        pay = struct.pack("<BBBBII", deck_id & 0x01, op & 0xFF, arg0 & 0xFF, 0, w2 & 0xFFFFFFFF, w3 & 0xFFFFFFFF)
        self.request(CMD_DECK_CMD, pay)

    def rec_cmd(self, op: int, base_addr: int = 0, max_frames: int = 0) -> None:
        pay = struct.pack("<BBBBII", op & 0xFF, 0, 0, 0, base_addr & 0xFFFFFFFF, max_frames & 0xFFFFFFFF)
        self.request(CMD_REC_CMD, pay)

    def status(self) -> HwStatus:
        _, _, pay, _ = self.request(CMD_STATUS, b"")
        vals = struct.unpack("<BBHIIHHHBBIIIIII4B", pay)
        return HwStatus(
            rec_flags=vals[0],
            deck_flags=vals[1],
            err_flags=vals[2],
            rec_frames=vals[3],
            rec_crc32=vals[4],
            ev_count=vals[5],
            ev_ovf=vals[6],
            rec_ovf=vals[7],
            underrun_a=vals[8],
            underrun_b=vals[9],
            a_pos=vals[10],
            b_pos=vals[11],
            a_speed_cur=vals[12],
            b_speed_cur=vals[13],
            clip_cnt=vals[14],
            max_cyc=vals[15],
            pq_count=vals[16],
        )

    def read_event_log(self, total_count: Optional[int] = None) -> List[HwEvent128]:
        if total_count is None:
            total_count = self.status().ev_count
        if total_count == 0:
            return []
        events: List[HwEvent128] = []
        idx = 0
        while idx < total_count:
            chunk_n = min(40, total_count - idx)
            base_seq = self._next_seq()
            n_pkts = (chunk_n + 1) // 2
            self._seq = (base_seq + n_pkts) & 0xFFFF
            self.ser.write(self.build_frame(base_seq, CMD_READ_EVENT_LOG, struct.pack("<HH", idx, chunk_n)))
            self.ser.flush()
            got_here = 0
            deadline = time.perf_counter() + 1.0
            while got_here < chunk_n and time.perf_counter() < deadline:
                pkt = self._read_packet(deadline)
                if pkt is None:
                    break
                _, rcmd, rpay = pkt
                if rcmd != (CMD_READ_EVENT_LOG | 0x80) or len(rpay) < 4:
                    continue
                cnt, _ = struct.unpack_from("<HH", rpay, 0)
                for k in range(cnt):
                    fidx, ev_t, sub, did, a0, w2, w3 = struct.unpack_from("<IBBBBII", rpay, 4 + k * 16)
                    events.append(HwEvent128(fidx, ev_t, sub, did, a0, w2, w3))
                    got_here += 1
            if got_here < chunk_n:
                # fallback single-event fetch for remainder
                for k in range(idx + got_here, idx + chunk_n):
                    sseq = self._next_seq()
                    self.ser.write(self.build_frame(sseq, CMD_READ_EVENT_LOG, struct.pack("<HH", k, 1)))
                    self.ser.flush()
                    pkt = self._read_packet(time.perf_counter() + 0.5)
                    if pkt is None:
                        raise TimeoutError(f"Timeout reading event index {k}")
                    fidx, ev_t, sub, did, a0, w2, w3 = struct.unpack_from("<IBBBBII", pkt[2], 4)
                    events.append(HwEvent128(fidx, ev_t, sub, did, a0, w2, w3))
            idx += chunk_n
        return events

    def set_audio_cfg(
        self,
        i2s_enable: Optional[bool] = None,
        i2s_mute: Optional[bool] = None,
        i2s_swap_bck_data: Optional[bool] = None,
        i2s_test_tone: Optional[bool] = None,
        audio_pace_mode: Optional[bool] = None,
        limiter_enable: Optional[bool] = None,
        clear_i2s_err: bool = False,
    ) -> None:
        flags = 0
        mask = 0
        bits = [
            (0, i2s_enable),
            (1, i2s_mute),
            (2, i2s_swap_bck_data),
            (3, i2s_test_tone),
            (4, audio_pace_mode),
            (5, limiter_enable),
        ]
        for bit, val in bits:
            if val is not None:
                mask |= (1 << bit)
                if val:
                    flags |= (1 << bit)
        if clear_i2s_err:
            mask |= 0x40
            flags |= 0x40
        if mask == 0:
            return
        pay = struct.pack("<BBH", flags & 0xFF, mask & 0xFF, 0)
        self.request(CMD_SET_AUDIO_CFG, pay)

    def get_meters(self, no_clear: bool = False) -> AudioMeters:
        pay = struct.pack("<B", 1 if no_clear else 0)
        _, _, rpay, _ = self.request(CMD_GET_METERS, pay)
        if len(rpay) != 40:
            raise RuntimeError(f"Unexpected CMD_GET_METERS payload len={len(rpay)}")
        vals = struct.unpack("<10HBB3H3I", rpay)
        return AudioMeters(
            peak_a_q15=vals[0],
            peak_b_q15=vals[1],
            peak_ml_q15=vals[2],
            peak_mr_q15=vals[3],
            rms_a_q15=vals[4],
            rms_b_q15=vals[5],
            rms_ml_q15=vals[6],
            rms_mr_q15=vals[7],
            limiter_gr_cur_q15=vals[8],
            limiter_gr_min_q15=vals[9],
            clip_flags=vals[10],
            audio_cfg_byte=vals[11],
            i2s_underrun_cnt=vals[12],
            i2s_overflow_cnt=vals[13],
            fft_frame_cnt=vals[14],
            rec_frames=vals[15],
            a_pos=vals[16],
            b_pos=vals[17],
        )

    def get_spectrum(self) -> SpectrumFrame:
        _, _, rpay, _ = self.request(CMD_GET_SPECTRUM, b"")
        if len(rpay) != 38:
            raise RuntimeError(f"Unexpected CMD_GET_SPECTRUM payload len={len(rpay)}")
        fcnt, flags, clips, gr = struct.unpack_from("<HBBH", rpay, 0)
        return SpectrumFrame(
            frame_cnt=fcnt,
            flags=flags,
            clip_flags=clips,
            limiter_gr_cur_q15=gr,
            bands=list(rpay[6:38]),
        )


def save_events_json(events: Sequence[HwEvent128], path: str) -> None:
    with open(path, "w", encoding="utf-8") as f:
        json.dump([e.to_dict() for e in events], f, indent=2)
