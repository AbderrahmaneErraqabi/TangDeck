"""Protocol-faithful virtual TangDeck Phase 0 serial loopback simulator for host harness verification."""

from __future__ import annotations

import struct
from collections import deque

from tangdeck_uart import (
    CMD_CLEAR_ERR,
    CMD_PING,
    CMD_SET_BAUD,
    CMD_SET_MODE,
    REQ_MAGIC,
    RESP_MAGIC,
    crc16_ccitt,
)


class VirtualTangDeckSerial:
    """In-memory serial-compatible device matching rtl/common/phase0_diag_engine.sv."""

    def __init__(
        self,
        clk_mhz: int = 72,
        default_bit_ticks: int = 625,
        baudrate: int = 115200,
        timeout: float = 1.0,
        inject_corrupt_every_n: int = 0,
    ) -> None:
        self.clk_mhz = clk_mhz
        self.bit_ticks = default_bit_ticks
        self.baudrate = baudrate
        self.timeout = timeout
        self.inject_corrupt_every_n = inject_corrupt_every_n

        self.mode_cmd_only = False
        self.framing_err_sticky = False
        self.framing_err_cnt = 0
        self.rx_byte_cnt = 0
        self.fifo_ovf_cnt = 0
        self.uptime_sec = 1

        self._tx_to_host: deque[int] = deque()
        self._byte_counter = 0

    def reset_input_buffer(self) -> None:
        self._tx_to_host.clear()

    def flush(self) -> None:
        return None

    def _emit(self, data: bytes) -> None:
        for b in data:
            self._tx_to_host.append(b)

    def _handle_command(self, cmd: int, arg0: int, arg1: int) -> None:
        if cmd == CMD_PING:
            body = (
                RESP_MAGIC
                + bytes([CMD_PING, 0x00])
                + b"TD \x00"
                + bytes([self.clk_mhz])
                + struct.pack(
                    "<HIIIBH",
                    self.bit_ticks,
                    self.uptime_sec,
                    self.framing_err_cnt,
                    self.rx_byte_cnt,
                    (int(self.framing_err_sticky) << 1) | int(self.mode_cmd_only),
                    self.fifo_ovf_cnt,
                )
            )
            crc = crc16_ccitt(body)
            self._emit(body + struct.pack(">H", crc))
        elif cmd == CMD_SET_BAUD:
            ticks = arg0 | (arg1 << 8)
            status = 0x00 if ticks >= 8 else 0xEE
            body = RESP_MAGIC + bytes([CMD_SET_BAUD, status, arg0, arg1])
            crc = crc16_ccitt(body)
            self._emit(body + struct.pack(">H", crc))
            if status == 0x00:
                self.bit_ticks = ticks
        elif cmd == CMD_CLEAR_ERR:
            self.framing_err_sticky = False
            self.framing_err_cnt = 0
            self.fifo_ovf_cnt = 0
            body = RESP_MAGIC + bytes([CMD_CLEAR_ERR, 0x00])
            crc = crc16_ccitt(body)
            self._emit(body + struct.pack(">H", crc))
        elif cmd == CMD_SET_MODE:
            self.mode_cmd_only = bool(arg0 & 1)
            body = RESP_MAGIC + bytes([CMD_SET_MODE, 0x00, int(self.mode_cmd_only)])
            crc = crc16_ccitt(body)
            self._emit(body + struct.pack(">H", crc))
        else:
            body = RESP_MAGIC + bytes([cmd, 0xFF])
            crc = crc16_ccitt(body)
            self._emit(body + struct.pack(">H", crc))

    def write(self, data: bytes) -> int:
        self.rx_byte_cnt += len(data)
        if not self.mode_cmd_only:
            for b in data:
                self._byte_counter += 1
                if self.inject_corrupt_every_n > 0 and (self._byte_counter % self.inject_corrupt_every_n) == 0:
                    self._tx_to_host.append(b ^ 0xFF)
                else:
                    self._tx_to_host.append(b)

        # Match RTL idle-gap framed command at start of an isolated write
        if len(data) == 9 and data[:4] == REQ_MAGIC:
            crc_calc = crc16_ccitt(data[:7])
            crc_rx = struct.unpack(">H", data[7:9])[0]
            if crc_calc == crc_rx:
                self._handle_command(data[4], data[5], data[6])

        return len(data)

    def read(self, size: int = 1) -> bytes:
        out = bytearray()
        for _ in range(size):
            if not self._tx_to_host:
                break
            out.append(self._tx_to_host.popleft())
        return bytes(out)
