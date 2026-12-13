from __future__ import annotations

import json
import statistics
import struct
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

import numpy as np
import serial

SYNC0 = 0xAA
SYNC1 = 0x55
PROTO_VER = 0x01

CMD_PING = 0x01
CMD_SET_CTRL = 0x02
CMD_MIX_CHUNK = 0x03
CMD_GET_TELEMETRY = 0x04

RESP_PING = 0x81
RESP_SET_CTRL = 0x82
RESP_MIX_CHUNK = 0x83
RESP_GET_TELEMETRY = 0x84
RESP_NACK = 0xFE

MAX_WIRE_RESP_BYTES = 64


def crc16_ccitt_false(data: bytes) -> int:
    """Compute CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF)."""
    crc = 0xFFFF
    for byte in data:
        crc ^= (byte << 8)
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


def build_packet(cmd: int, seq: int, payload: bytes = b"", corrupt_crc: bool = False) -> bytes:
    """Build UART protocol v1 binary packet."""
    if len(payload) > 96:
        raise ValueError(f"Payload length {len(payload)} exceeds protocol max 96 bytes")
    body = bytes([PROTO_VER, cmd & 0xFF, seq & 0xFF, len(payload)]) + payload
    crc = crc16_ccitt_false(body)
    if corrupt_crc:
        crc ^= 0x0001
    return bytes([SYNC0, SYNC1]) + body + struct.pack(">H", crc)


def unpack_packet(raw: bytes) -> tuple[int, int, bytes]:
    """Validate and unpack response packet -> (cmd, seq, payload)."""
    if len(raw) < 8:
        raise ValueError(f"Truncated response frame ({len(raw)} bytes)")
    if len(raw) > MAX_WIRE_RESP_BYTES:
        raise ValueError(f"Response {len(raw)} bytes exceeds 64B BL616 limit")
    if raw[0] != SYNC0 or raw[1] != SYNC1 or raw[2] != PROTO_VER:
        raise ValueError(f"Invalid header bytes: {raw[:6].hex()}")
    cmd = raw[3]
    seq = raw[4]
    length = raw[5]
    expected_len = 8 + length
    if len(raw) != expected_len:
        raise ValueError(f"Length mismatch: expected {expected_len}, got {len(raw)}")
    exp_crc = crc16_ccitt_false(raw[2 : 6 + length])
    got_crc = struct.unpack(">H", raw[6 + length : 8 + length])[0]
    if exp_crc != got_crc:
        raise ValueError(f"Response CRC mismatch: got 0x{got_crc:04X}, expected 0x{exp_crc:04X}")
    return cmd, seq, raw[6 : 6 + length]


@dataclass(frozen=True)
class PingInfo:
    hw_id: int
    proto_ver: int
    clk_mhz: int
    max_chunk_frames: int
    smoother_shift_k: int
    uptime_sec: int


@dataclass(frozen=True)
class Telemetry:
    clip_count_l: int
    clip_count_r: int
    frames_mixed: int
    crc_err_cnt: int
    uart_framing_err_cnt: int
    fifo_overflow_cnt: int


@dataclass
class MixStreamResult:
    audio_q15: np.ndarray
    frames_mixed: int
    elapsed_sec: float
    frames_per_sec: float
    wire_kbps: float
    p50_rtt_ms: float
    p95_rtt_ms: float
    chunk_frames_used: int


class ProtocolNackError(RuntimeError):
    def __init__(self, err_code: int, orig_cmd: int) -> None:
        self.err_code = err_code
        self.orig_cmd = orig_cmd
        super().__init__(f"FPGA returned NACK err=0x{err_code:02X} for cmd=0x{orig_cmd:02X}")


class SerialFpgaBackend:
    """Host UART protocol v1 driver for physical Tang Nano 20K Phase 2 mixer."""

    def __init__(self, port: str = "COM9", baud: int = 3_000_000, timeout: float = 1.0) -> None:
        self.port = port
        self.baud = baud
        self.timeout = timeout
        self._seq = 0
        self._ser: Optional[serial.Serial] = None
        self.max_chunk_frames = 12

    def __enter__(self) -> "SerialFpgaBackend":
        self.open()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def open(self) -> None:
        if self._ser is not None and self._ser.is_open:
            return
        self._ser = serial.Serial(
            port=self.port,
            baudrate=self.baud,
            bytesize=serial.EIGHTBITS,
            parity=serial.PARITY_NONE,
            stopbits=serial.STOPBITS_ONE,
            timeout=self.timeout,
            write_timeout=self.timeout,
        )
        self._ser.reset_input_buffer()
        self._ser.reset_output_buffer()
        time.sleep(0.02)

    def close(self) -> None:
        if self._ser is not None:
            try:
                self._ser.close()
            finally:
                self._ser = None

    def _next_seq(self) -> int:
        self._seq = (self._seq + 1) & 0xFF
        return self._seq

    def _read_exact(self, n: int) -> bytes:
        assert self._ser is not None
        buf = bytearray()
        deadline = time.perf_counter() + self.timeout
        while len(buf) < n:
            chunk = self._ser.read(n - len(buf))
            if chunk:
                buf.extend(chunk)
            elif time.perf_counter() >= deadline:
                raise TimeoutError(
                    f"UART timeout waiting for {n} bytes on {self.port} (got {len(buf)} bytes)"
                )
        return bytes(buf)

    def _transact(self, req: bytes, expected_resp_cmd: int) -> tuple[int, int, bytes]:
        assert self._ser is not None
        self._ser.write(req)
        self._ser.flush()

        hdr = self._read_exact(6)
        if hdr[0] != SYNC0 or hdr[1] != SYNC1 or hdr[2] != PROTO_VER:
            raise ValueError(f"Bad response header: {hdr.hex()}")
        length = hdr[5]
        if 8 + length > MAX_WIRE_RESP_BYTES:
            raise ValueError(f"Response length {8 + length} exceeds 64B wire limit")
        tail = self._read_exact(length + 2)
        cmd, seq, payload = unpack_packet(hdr + tail)
        if cmd == RESP_NACK:
            err_code, orig_cmd = struct.unpack("<BB", payload)
            raise ProtocolNackError(err_code, orig_cmd)
        if cmd != expected_resp_cmd:
            raise ValueError(f"Expected cmd 0x{expected_resp_cmd:02X}, got 0x{cmd:02X}")
        return cmd, seq, payload

    def ping(self) -> PingInfo:
        seq = self._next_seq()
        _, resp_seq, pay = self._transact(build_packet(CMD_PING, seq), RESP_PING)
        if resp_seq != seq or len(pay) != 12:
            raise ValueError("PING response malformed")
        hw_id, pver, clk_mhz, max_chk, shift_k, uptime = struct.unpack("<IBBBBI", pay)
        self.max_chunk_frames = max_chk
        return PingInfo(
            hw_id=hw_id,
            proto_ver=pver,
            clk_mhz=clk_mhz,
            max_chunk_frames=max_chk,
            smoother_shift_k=shift_k,
            uptime_sec=uptime,
        )

    def set_ctrl(
        self,
        gain_a: int,
        gain_b: int,
        master_gain: int,
        xfade_pos: int,
        *,
        xfade_linear: bool = False,
        smoother_bypass: bool = False,
        reset_state: bool = False,
        clear_clips: bool = False,
        clear_err_cnts: bool = False,
    ) -> int:
        flags = (
            (0x01 if xfade_linear else 0x00)
            | (0x02 if smoother_bypass else 0x00)
            | (0x04 if reset_state else 0x00)
            | (0x08 if clear_clips else 0x00)
            | (0x10 if clear_err_cnts else 0x00)
        )
        pay = struct.pack(
            "<HHHHB",
            gain_a & 0xFFFF,
            gain_b & 0xFFFF,
            master_gain & 0xFFFF,
            xfade_pos & 0xFFFF,
            flags,
        )
        seq = self._next_seq()
        _, resp_seq, rpay = self._transact(build_packet(CMD_SET_CTRL, seq, pay), RESP_SET_CTRL)
        if resp_seq != seq or len(rpay) != 2 or rpay[0] != 0x00:
            raise ValueError(f"SET_CTRL bad response: {rpay.hex()}")
        return rpay[1]

    def mix_chunk(self, frames_i16: np.ndarray) -> np.ndarray:
        arr = np.asarray(frames_i16, dtype="<i2")
        if arr.ndim != 2 or arr.shape[1] != 4:
            raise ValueError(f"Expected (N, 4) int16 array, got {arr.shape}")
        n = arr.shape[0]
        if n < 1 or n > self.max_chunk_frames:
            raise ValueError(f"Chunk size {n} out of [1, {self.max_chunk_frames}]")
        seq = self._next_seq()
        req = build_packet(CMD_MIX_CHUNK, seq, arr.tobytes(order="C"))
        _, resp_seq, rpay = self._transact(req, RESP_MIX_CHUNK)
        if resp_seq != seq or len(rpay) != n * 4:
            raise ValueError(f"MIX_CHUNK response size mismatch: {len(rpay)} vs {n * 4}")
        return np.frombuffer(rpay, dtype="<i2").reshape((n, 2)).copy()

    def get_telemetry(self) -> Telemetry:
        seq = self._next_seq()
        _, resp_seq, rpay = self._transact(build_packet(CMD_GET_TELEMETRY, seq), RESP_GET_TELEMETRY)
        if resp_seq != seq or len(rpay) != 24:
            raise ValueError("GET_TELEMETRY response malformed")
        vals = struct.unpack("<6I", rpay)
        return Telemetry(*vals)

    def send_corrupt_packet(self, cmd: int, payload: bytes) -> tuple[int, int]:
        """Send a deliberately CRC-corrupted packet and verify RESP_NACK."""
        seq = self._next_seq()
        req = build_packet(cmd, seq, payload, corrupt_crc=True)
        try:
            self._transact(req, 0x00)
        except ProtocolNackError as exc:
            return exc.err_code, exc.orig_cmd
        raise AssertionError("Expected ProtocolNackError on corrupted packet")

    def mix_stream(
        self,
        deck_a_lr: np.ndarray,
        deck_b_lr: np.ndarray,
        ctrl_u16: np.ndarray,
        *,
        xfade_linear: bool = False,
        smoother_bypass: bool = False,
        chunk_frames: int = 12,
    ) -> MixStreamResult:
        """Stream stereo audio and dynamic control updates through physical FPGA."""
        a = np.asarray(deck_a_lr, dtype="<i2")
        b = np.asarray(deck_b_lr, dtype="<i2")
        ctrl = np.asarray(ctrl_u16, dtype=np.uint16)
        n_total = a.shape[0]
        if b.shape != (n_total, 2) or a.shape != (n_total, 2) or ctrl.shape != (n_total, 4):
            raise ValueError("Input audio and control schedule shapes must match N")
        if chunk_frames < 1 or chunk_frames > self.max_chunk_frames:
            raise ValueError(f"Invalid chunk_frames={chunk_frames}")

        stacked = np.empty((n_total, 4), dtype="<i2")
        stacked[:, 0:2] = a
        stacked[:, 2:4] = b
        out = np.empty((n_total, 2), dtype="<i2")

        # Initialize hardware state deterministically at sample 0 controls
        c0 = tuple(int(x) for x in ctrl[0])
        self.set_ctrl(
            *c0,
            xfade_linear=xfade_linear,
            smoother_bypass=smoother_bypass,
            reset_state=True,
            clear_clips=True,
            clear_err_cnts=True,
        )
        cur_ctrl = c0

        rtts_ms: list[float] = []
        wire_bytes = 0
        t_start = time.perf_counter()

        idx = 0
        while idx < n_total:
            c_idx = tuple(int(x) for x in ctrl[idx])
            if c_idx != cur_ctrl:
                self.set_ctrl(
                    *c_idx,
                    xfade_linear=xfade_linear,
                    smoother_bypass=smoother_bypass,
                )
                cur_ctrl = c_idx
                wire_bytes += 17 + 10

            # Stop chunk before next control change so every sample uses exact scheduled control
            end = min(n_total, idx + chunk_frames)
            for j in range(idx + 1, end):
                if (
                    int(ctrl[j, 0]) != c_idx[0]
                    or int(ctrl[j, 1]) != c_idx[1]
                    or int(ctrl[j, 2]) != c_idx[2]
                    or int(ctrl[j, 3]) != c_idx[3]
                ):
                    end = j
                    break

            t0 = time.perf_counter()
            out[idx:end] = self.mix_chunk(stacked[idx:end])
            t1 = time.perf_counter()
            rtts_ms.append((t1 - t0) * 1000.0)

            cnt = end - idx
            wire_bytes += (8 + cnt * 8) + (8 + cnt * 4)
            idx = end

        elapsed = time.perf_counter() - t_start
        sorted_rtt = sorted(rtts_ms)
        p50 = statistics.median(sorted_rtt) if sorted_rtt else 0.0
        p95_idx = min(len(sorted_rtt) - 1, int(0.95 * len(sorted_rtt))) if sorted_rtt else 0
        p95 = sorted_rtt[p95_idx] if sorted_rtt else 0.0

        return MixStreamResult(
            audio_q15=out,
            frames_mixed=n_total,
            elapsed_sec=elapsed,
            frames_per_sec=n_total / elapsed if elapsed > 0 else 0.0,
            wire_kbps=(wire_bytes / 1024.0) / elapsed if elapsed > 0 else 0.0,
            p50_rtt_ms=p50,
            p95_rtt_ms=p95,
            chunk_frames_used=chunk_frames,
        )


class RefCliBackend:
    """Invokes the compiled C++20 tangdeck_ref_cli.exe golden reference model."""

    def __init__(self, cli_exe: str | Path) -> None:
        self.cli_exe = Path(cli_exe)
        if not self.cli_exe.exists():
            raise FileNotFoundError(f"tangdeck_ref_cli.exe not found at {self.cli_exe}")

    def process_pcm(
        self,
        deck_a_lr: np.ndarray,
        deck_b_lr: np.ndarray,
        gain_a: int,
        gain_b: int,
        master_gain: int,
        xfade_pos: int,
        *,
        xfade_linear: bool = False,
        snap: bool = False,
        shift_k: int = 6,
    ) -> tuple[np.ndarray, dict]:
        a = np.asarray(deck_a_lr, dtype="<i2")
        b = np.asarray(deck_b_lr, dtype="<i2")
        n = a.shape[0]
        stacked = np.empty((n, 4), dtype="<i2")
        stacked[:, 0:2] = a
        stacked[:, 2:4] = b

        with tempfile.TemporaryDirectory() as td:
            in_bin = Path(td) / "in.bin"
            out_bin = Path(td) / "out.bin"
            in_bin.write_bytes(stacked.tobytes(order="C"))
            cmd = [
                str(self.cli_exe),
                "process-pcm",
                "--in",
                str(in_bin),
                "--out",
                str(out_bin),
                "--gain-a",
                str(gain_a),
                "--gain-b",
                str(gain_b),
                "--master",
                str(master_gain),
                "--xfade",
                str(xfade_pos),
                "--shift",
                str(shift_k),
            ]
            if snap:
                cmd.append("--snap")
            if xfade_linear:
                cmd.append("--xfade-linear")
            proc = subprocess.run(cmd, check=True, capture_output=True, text=True)
            stats = json.loads(proc.stdout.strip().splitlines()[-1])
            out = np.frombuffer(out_bin.read_bytes(), dtype="<i2").reshape((n, 2)).copy()
            return out, stats

    def process_sweep(
        self,
        deck_a_lr: np.ndarray,
        deck_b_lr: np.ndarray,
        ctrl_u16: np.ndarray,
        *,
        xfade_linear: bool = False,
        snap: bool = False,
        shift_k: int = 6,
    ) -> tuple[np.ndarray, dict]:
        a = np.asarray(deck_a_lr, dtype="<i2")
        b = np.asarray(deck_b_lr, dtype="<i2")
        ctrl = np.asarray(ctrl_u16, dtype="<u2")
        n = a.shape[0]
        stacked = np.empty((n, 4), dtype="<i2")
        stacked[:, 0:2] = a
        stacked[:, 2:4] = b

        with tempfile.TemporaryDirectory() as td:
            in_bin = Path(td) / "in.bin"
            ctrl_bin = Path(td) / "ctrl.bin"
            out_bin = Path(td) / "out.bin"
            in_bin.write_bytes(stacked.tobytes(order="C"))
            ctrl_bin.write_bytes(ctrl.tobytes(order="C"))
            cmd = [
                str(self.cli_exe),
                "process-sweep",
                "--in",
                str(in_bin),
                "--ctrl",
                str(ctrl_bin),
                "--out",
                str(out_bin),
                "--shift",
                str(shift_k),
            ]
            if snap:
                cmd.append("--snap")
            if xfade_linear:
                cmd.append("--xfade-linear")
            proc = subprocess.run(cmd, check=True, capture_output=True, text=True)
            stats = json.loads(proc.stdout.strip().splitlines()[-1])
            out = np.frombuffer(out_bin.read_bytes(), dtype="<i2").reshape((n, 2)).copy()
            return out, stats
