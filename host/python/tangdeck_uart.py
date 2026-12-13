"""TangDeck Phase 0 UART host library, CRC-16/CCITT-FALSE, PRBS-31, and benchmark helpers."""

from __future__ import annotations

import math
import struct
import threading
import time
from dataclasses import dataclass
from typing import Protocol, runtime_checkable

import numpy as np
import serial

CMD_PING = 0x01
CMD_SET_BAUD = 0x02
CMD_CLEAR_ERR = 0x03
CMD_SET_MODE = 0x04

REQ_MAGIC = b"TDCM"
RESP_MAGIC = b"TDRP"


@runtime_checkable
class SerialLike(Protocol):
    baudrate: int
    timeout: float | None

    def write(self, data: bytes) -> int: ...
    def read(self, size: int = 1) -> bytes: ...
    def reset_input_buffer(self) -> None: ...
    def flush(self) -> None: ...


def crc16_ccitt(data: bytes, init: int = 0xFFFF) -> int:
    """Compute CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, no reflection/xorout)."""
    crc = init & 0xFFFF
    for byte in data:
        crc ^= (byte & 0xFF) << 8
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


def prbs31_bytes(nbytes: int, seed: int = 0x13579BDF) -> bytes:
    """Generate deterministic PRBS-31 byte stream."""
    state = seed & 0x7FFFFFFF
    if state == 0:
        state = 1
    out = bytearray(nbytes)
    for i in range(nbytes):
        byte_val = 0
        for b in range(8):
            bit = ((state >> 30) ^ (state >> 27)) & 1
            state = ((state << 1) | bit) & 0x7FFFFFFF
            byte_val = (byte_val << 1) | bit
        out[i] = byte_val
    return bytes(out)


def calc_bit_ticks(clk_hz: int, baud: int) -> tuple[int, float]:
    """Return (bit_ticks, relative_baud_error_pct) for direct-counted UART."""
    ticks = max(8, int(round(clk_hz / baud)))
    actual_baud = clk_hz / ticks
    err_pct = ((actual_baud - baud) / baud) * 100.0
    return ticks, err_pct


@dataclass
class PingTelemetry:
    hw_id: bytes
    clk_mhz: int
    bit_ticks: int
    uptime_sec: int
    framing_err_cnt: int
    rx_byte_cnt: int
    mode_cmd_only: bool
    framing_err_sticky: bool
    fifo_ovf_cnt: int


class TangDeckProtocolError(RuntimeError):
    """Raised on protocol framing, CRC, or timeout failure."""


class TangDeckClient:
    """Host client for Phase 0 TangDeck diagnostic engine."""

    def __init__(self, port: SerialLike, idle_gap_s: float = 0.008) -> None:
        self.ser = port
        self.idle_gap_s = idle_gap_s

    @classmethod
    def open(
        cls,
        port_name: str,
        baudrate: int = 115200,
        timeout: float = 1.0,
        idle_gap_s: float = 0.008,
    ) -> "TangDeckClient":
        ser = serial.Serial(port=port_name, baudrate=baudrate, timeout=timeout, write_timeout=timeout)
        return cls(ser, idle_gap_s=idle_gap_s)

    def close(self) -> None:
        close_fn = getattr(self.ser, "close", None)
        if callable(close_fn):
            close_fn()

    def _read_exact(self, n: int) -> bytes:
        buf = bytearray()
        deadline = time.perf_counter() + (self.ser.timeout or 1.0) + 0.5
        while len(buf) < n:
            chunk = self.ser.read(n - len(buf))
            if chunk:
                buf.extend(chunk)
            elif time.perf_counter() > deadline:
                break
        if len(buf) != n:
            raise TangDeckProtocolError(f"Timeout reading {n} bytes (got {len(buf)}: {bytes(buf)!r})")
        return bytes(buf)

    def _sync_and_read_response(self, expected_len: int) -> bytes:
        """Skip any echoed TDCM bytes in raw loopback mode and read full TDRP response."""
        window = bytearray()
        deadline = time.perf_counter() + (self.ser.timeout or 1.0) + 0.5
        skipped = 0
        while True:
            b = self.ser.read(1)
            if not b:
                if time.perf_counter() > deadline:
                    raise TangDeckProtocolError(
                        f"Timed out waiting for TDRP header (window={bytes(window)!r}, skipped={skipped})"
                    )
                continue
            window.extend(b)
            if len(window) > 4:
                window.pop(0)
                skipped += 1
            if bytes(window) == RESP_MAGIC:
                break
            if skipped > 64:
                raise TangDeckProtocolError("Exceeded 64 bytes without finding TDRP magic header")

        rest = self._read_exact(expected_len - 4)
        frame = RESP_MAGIC + rest
        crc_calc = crc16_ccitt(frame[:-2])
        crc_rx = struct.unpack(">H", frame[-2:])[0]
        if crc_calc != crc_rx:
            raise TangDeckProtocolError(
                f"Response CRC mismatch: calc=0x{crc_calc:04X}, rx=0x{crc_rx:04X}, frame={frame.hex()}"
            )
        return frame

    def _send_cmd(self, cmd: int, arg0: int = 0, arg1: int = 0, expected_len: int = 8) -> bytes:
        if self.idle_gap_s > 0:
            time.sleep(self.idle_gap_s)
        self.ser.reset_input_buffer()
        body = REQ_MAGIC + bytes([cmd & 0xFF, arg0 & 0xFF, arg1 & 0xFF])
        crc = crc16_ccitt(body)
        req = body + struct.pack(">H", crc)
        self.ser.write(req)
        self.ser.flush()
        return self._sync_and_read_response(expected_len)

    def ping(self) -> PingTelemetry:
        frame = self._send_cmd(CMD_PING, 0, 0, expected_len=30)
        if frame[4] != CMD_PING or frame[5] != 0x00:
            raise TangDeckProtocolError(f"PING failed: cmd=0x{frame[4]:02X} status=0x{frame[5]:02X}")
        hw_id = frame[6:10]
        clk_mhz = frame[10]
        bit_ticks, uptime_sec, ferr_cnt, rx_cnt, flags, ovf_cnt = struct.unpack(
            "<HIIIBH", frame[11:28]
        )
        return PingTelemetry(
            hw_id=hw_id,
            clk_mhz=clk_mhz,
            bit_ticks=bit_ticks,
            uptime_sec=uptime_sec,
            framing_err_cnt=ferr_cnt,
            rx_byte_cnt=rx_cnt,
            mode_cmd_only=bool(flags & 0x01),
            framing_err_sticky=bool(flags & 0x02),
            fifo_ovf_cnt=ovf_cnt,
        )

    def set_baud(self, new_baud: int, clk_hz: int | None = None) -> tuple[int, float]:
        if clk_hz is None:
            info = self.ping()
            clk_hz = info.clk_mhz * 1_000_000
        ticks, err_pct = calc_bit_ticks(clk_hz, new_baud)
        arg0 = ticks & 0xFF
        arg1 = (ticks >> 8) & 0xFF
        frame = self._send_cmd(CMD_SET_BAUD, arg0, arg1, expected_len=10)
        if frame[4] != CMD_SET_BAUD or frame[5] != 0x00:
            raise TangDeckProtocolError(f"SET_BAUD failed: status=0x{frame[5]:02X}")
        echoed_ticks = frame[6] | (frame[7] << 8)
        if echoed_ticks != ticks:
            raise TangDeckProtocolError(f"SET_BAUD ticks mismatch: sent={ticks}, echoed={echoed_ticks}")
        # Wait 1ms for FPGA TX guard delay before switching host serial baudrate
        if self.idle_gap_s > 0:
            time.sleep(0.005)
        self.ser.baudrate = new_baud
        self.ser.reset_input_buffer()
        return ticks, err_pct

    def clear_errors(self) -> None:
        frame = self._send_cmd(CMD_CLEAR_ERR, 0, 0, expected_len=8)
        if frame[4] != CMD_CLEAR_ERR or frame[5] != 0x00:
            raise TangDeckProtocolError(f"CLEAR_ERR failed: status=0x{frame[5]:02X}")

    def set_mode(self, cmd_only: bool) -> None:
        arg0 = 1 if cmd_only else 0
        frame = self._send_cmd(CMD_SET_MODE, arg0, 0, expected_len=9)
        if frame[4] != CMD_SET_MODE or frame[5] != 0x00 or frame[6] != arg0:
            raise TangDeckProtocolError(f"SET_MODE failed: frame={frame.hex()}")

    def echo_roundtrip(self, payload: bytes, chunk_size: int = 64) -> tuple[bytes, list[float]]:
        """Send payload in bounded chunks (<=64B BL616 USB-UART buffer) and return (rx_bytes, chunk_rtts_ms)."""
        if self.idle_gap_s > 0:
            time.sleep(self.idle_gap_s)
        self.ser.reset_input_buffer()
        rx_out = bytearray()
        rtts_ms: list[float] = []
        for offset in range(0, len(payload), chunk_size):
            chunk = payload[offset : offset + chunk_size]
            t0 = time.perf_counter()
            self.ser.write(chunk)
            self.ser.flush()
            rx_chunk = self._read_exact(len(chunk))
            t1 = time.perf_counter()
            rx_out.extend(rx_chunk)
            rtts_ms.append((t1 - t0) * 1000.0)
        return bytes(rx_out), rtts_ms

    def benchmark_baud(
        self,
        baud: int,
        total_bytes: int = 65536,
        chunk_size: int = 64,
        clk_hz: int = 72_000_000,
        inter_chunk_s: float | None = None,
    ) -> dict[str, float | int | bool]:
        """Switch to baud, run PRBS-31 chunked echo test, and collect throughput/error/latency metrics."""
        ticks, err_pct = self.set_baud(baud, clk_hz=clk_hz)
        self.clear_errors()
        tx_data = prbs31_bytes(total_bytes)

        # Measure per-chunk round-trip latency on 32 chunks
        rtts_ms: list[float] = []
        if isinstance(self.ser, serial.Serial):
            probe = tx_data[: min(len(tx_data), chunk_size * 16)]
            rx_probe, rtts_ms = self.echo_roundtrip(probe, chunk_size=chunk_size)
            if rx_probe != probe:
                raise TangDeckProtocolError(f"RTT probe mismatch at {baud} baud")

        rx_out = bytearray()
        dropped_bytes = 0

        if self.idle_gap_s > 0:
            time.sleep(self.idle_gap_s)
        self.ser.reset_input_buffer()

        if isinstance(self.ser, serial.Serial):
            # Paced full-duplex streaming with concurrent reader thread to respect BL616 64B USB-UART buffer
            if inter_chunk_s is None:
                wire_s = (chunk_size * 10.0) / float(baud)
                inter_chunk_s = max(0.0022, wire_s * 1.2)

            stop_flag = False
            read_err: list[Exception] = []

            def _reader() -> None:
                try:
                    while not stop_flag or self.ser.in_waiting > 0:
                        avail = self.ser.in_waiting
                        data = self.ser.read(avail if avail > 0 else 1)
                        if data:
                            rx_out.extend(data)
                except Exception as exc:  # pragma: no cover
                    read_err.append(exc)

            old_timeout = self.ser.timeout
            self.ser.timeout = 0.05
            reader_thread = threading.Thread(target=_reader, daemon=True)
            reader_thread.start()

            t_start = time.perf_counter()
            for offset in range(0, total_bytes, chunk_size):
                chunk = tx_data[offset : offset + chunk_size]
                self.ser.write(chunk)
                deadline = time.perf_counter() + inter_chunk_s
                while time.perf_counter() < deadline:
                    pass
            self.ser.flush()

            drain_deadline = time.perf_counter() + 1.5
            while len(rx_out) < total_bytes and time.perf_counter() < drain_deadline:
                time.sleep(0.01)
            t_end = time.perf_counter()
            stop_flag = True
            reader_thread.join(timeout=1.0)
            self.ser.timeout = old_timeout
            if read_err:
                raise read_err[0]
        else:
            t_start = time.perf_counter()
            for offset in range(0, total_bytes, chunk_size):
                chunk = tx_data[offset : offset + chunk_size]
                t0 = time.perf_counter()
                self.ser.write(chunk)
                self.ser.flush()
                try:
                    rx_chunk = self._read_exact(len(chunk))
                    t1 = time.perf_counter()
                    rx_out.extend(rx_chunk)
                    rtts_ms.append((t1 - t0) * 1000.0)
                except TangDeckProtocolError:
                    dropped_bytes += len(chunk)
                    break
            t_end = time.perf_counter()

        byte_errors = 0
        bit_errors = 0
        cmp_len = min(len(tx_data), len(rx_out))
        for i in range(cmp_len):
            diff = tx_data[i] ^ rx_out[i]
            if diff:
                byte_errors += 1
                bit_errors += diff.bit_count()

        if len(rx_out) < total_bytes and dropped_bytes == 0:
            dropped_bytes = total_bytes - len(rx_out)

        elapsed = max(1e-9, t_end - t_start)
        throughput_kbps = (len(rx_out) / 1024.0) / elapsed
        p50_ms = float(np.percentile(rtts_ms, 50)) if rtts_ms else math.nan
        p95_ms = float(np.percentile(rtts_ms, 95)) if rtts_ms else math.nan

        ping_after = self.ping()

        return {
            "baud": baud,
            "bit_ticks": ticks,
            "baud_error_pct": round(err_pct, 4),
            "bytes_sent": total_bytes,
            "bytes_received": len(rx_out),
            "byte_errors": byte_errors,
            "bit_errors": bit_errors,
            "dropped_bytes": dropped_bytes,
            "fpga_framing_errors": ping_after.framing_err_cnt,
            "fpga_fifo_overflows": ping_after.fifo_ovf_cnt,
            "elapsed_s": round(elapsed, 4),
            "throughput_kbps": round(throughput_kbps, 2),
            "p50_rtt_ms": round(p50_ms, 3),
            "p95_rtt_ms": round(p95_ms, 3),
            "passed": (
                byte_errors == 0
                and dropped_bytes == 0
                and len(rx_out) == total_bytes
                and ping_after.framing_err_cnt == 0
                and ping_after.fifo_ovf_cnt == 0
            ),
        }
