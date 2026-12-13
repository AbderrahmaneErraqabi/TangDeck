from __future__ import annotations

import json
import os
import queue
import struct
import sys
import threading
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Optional

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import serial

ROOT = Path(__file__).resolve().parents[3]
OUT_JSON = ROOT / "artifacts" / "bench" / "phase3a_stream_results.json"
OUT_PLOT = ROOT / "docs" / "reports" / "plots" / "phase3a_usb_streaming_benchmark.png"
OUT_REPORT = ROOT / "docs" / "reports" / "PHASE3A_USB_STREAMING_REPORT.md"

COM_PORT = os.environ.get("TANGDECK_COM_PORT", "COM9")
DEFAULT_BAUD = 3_000_000
CLK_HZ = 72_000_000

CMD_PING = 0x01
CMD_SET_BAUD = 0x02
CMD_SET_STREAM_CFG = 0x03
CMD_SET_CTRL = 0x04
CMD_GET_STATS = 0x05

BAUD_CANDIDATES: list[tuple[int, int]] = [
    (921_600, 78),
    (1_000_000, 72),
    (1_500_000, 48),
    (2_000_000, 36),
    (2_400_000, 30),
    (3_000_000, 24),
    (3_600_000, 20),
    (4_000_000, 18),
    (4_500_000, 16),
    (6_000_000, 12),
]

TIERS = [
    ("T1_48k_stereo", 192_000, 128),
    ("T2_48k_mono",    96_000, 128),
    ("T3_24k_mono",    48_000, 128),
    ("T4_16k_mono",    32_000, 128),
]


def _make_crc_table() -> list[int]:
    tbl: list[int] = []
    for i in range(256):
        c = i << 8
        for _ in range(8):
            c = ((c << 1) ^ 0x1021) & 0xFFFF if (c & 0x8000) else (c << 1) & 0xFFFF
        tbl.append(c)
    return tbl


_CRC_TBL = _make_crc_table()


def crc16_fast(data: bytes | bytearray | memoryview) -> int:
    crc = 0xFFFF
    for b in data:
        crc = ((crc << 8) ^ _CRC_TBL[((crc >> 8) ^ b) & 0xFF]) & 0xFFFF
    return crc


def build_cmd(cmd: int, seq: int, payload: bytes = b"") -> bytes:
    body = bytes([0x01, cmd & 0xFF, seq & 0xFF, len(payload)]) + payload
    crc = crc16_fast(body)
    return bytes([0xAA, 0x55]) + body + struct.pack(">H", crc)


@dataclass
class RunMetrics:
    label: str
    baud: int
    bit_ticks: int
    payload_len: int
    pkt_period_cycles: int
    inter_byte_ticks: int
    duration_sec: float
    rx_pkts: int
    tx_pkts_fpga: int
    dropped_pkts: int
    delivery_pct: float
    stream_crc_errs: int
    tx_fifo_ovf: int
    rx_fifo_ovf: int
    uart_framing_err: int
    ctrl_sent: int
    ctrl_rx_fpga: int
    ctrl_crc_err_fpga: int
    raw_wire_kbps: float
    goodput_kbps: float
    jitter_p50_ms: float
    jitter_p95_ms: float
    jitter_p99_ms: float
    jitter_max_ms: float


class AsyncStreamClient:
    def __init__(self, port: str = COM_PORT, baud: int = DEFAULT_BAUD) -> None:
        self.port = port
        self.ser = serial.Serial(
            port=port,
            baudrate=baud,
            bytesize=serial.EIGHTBITS,
            parity=serial.PARITY_NONE,
            stopbits=serial.STOPBITS_ONE,
            timeout=0.005,
            write_timeout=1.0,
        )
        if hasattr(self.ser, "set_buffer_size"):
            try:
                self.ser.set_buffer_size(rx_size=65536, tx_size=16384)
            except Exception:
                pass
        self.ser.reset_input_buffer()
        self.ser.reset_output_buffer()

        self._seq = 0
        self._stop_evt = threading.Event()
        self._pause_evt = threading.Event()
        self._reply_q: queue.Queue[tuple[int, int, bytes]] = queue.Queue()
        self._io_lock = threading.Lock()
        self._lock = threading.Lock()
        self._collecting = False
        self._rx_pkts = 0
        self._dropped_pkts = 0
        self._stream_crc_errs = 0
        self._exp_seq16: Optional[int] = None
        self._prev_ts: Optional[float] = None
        self._deltas_ms: list[float] = []
        self._rx_bytes_stream = 0
        self._rx_pay_bytes = 0

        self._thread = threading.Thread(target=self._reader_loop, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._stop_evt.set()
        self._thread.join(timeout=1.0)
        with self._io_lock:
            self.ser.close()

    def _next_seq(self) -> int:
        self._seq = (self._seq + 1) & 0xFF
        return self._seq

    def _ser_write(self, data: bytes) -> None:
        with self._io_lock:
            self.ser.write(data)
            self.ser.flush()

    def _reader_loop(self) -> None:
        buf = bytearray()
        while not self._stop_evt.is_set():
            if self._pause_evt.is_set():
                buf.clear()
                time.sleep(0.005)
                continue
            try:
                with self._io_lock:
                    n_wait = self.ser.in_waiting
                    chunk = self.ser.read(min(4096, n_wait)) if n_wait > 0 else b""
            except Exception:
                break
            if not chunk:
                time.sleep(0.0005)
                continue
            now = time.perf_counter()
            buf.extend(chunk)
            pos = 0
            blen = len(buf)
            with memoryview(buf) as mv:
                while pos + 2 <= blen:
                    if mv[pos] != 0xAA:
                        idx = buf.find(0xAA, pos + 1)
                        if idx < 0:
                            pos = blen
                            break
                        pos = idx
                        continue
                    if pos + 2 > blen:
                        break
                    stype = mv[pos + 1]
                    if stype == 0x56:
                        if pos + 6 > blen:
                            break
                        if mv[pos + 2] != 0x01:
                            pos += 1
                            continue
                        plen = mv[pos + 5]
                        total = 8 + plen
                        if pos + total > blen:
                            break
                        exp_crc = crc16_fast(mv[pos + 2 : pos + 6 + plen])
                        got_crc = (mv[pos + 6 + plen] << 8) | mv[pos + 7 + plen]
                        if exp_crc == got_crc:
                            self._reply_q.put((int(mv[pos + 3]), int(mv[pos + 4]), bytes(mv[pos + 6 : pos + 6 + plen])))
                            pos += total
                        else:
                            pos += 1
                    elif stype == 0x55:
                        if pos + 6 > blen:
                            break
                        pay_len = int(mv[pos + 5]) + 1
                        total = 8 + pay_len
                        if pos + total > blen:
                            break
                        exp_crc = crc16_fast(mv[pos + 2 : pos + 6 + pay_len])
                        got_crc = (mv[pos + 6 + pay_len] << 8) | mv[pos + 7 + pay_len]
                        if exp_crc == got_crc:
                            seq16 = int(mv[pos + 2]) | (int(mv[pos + 3]) << 8)
                            with self._lock:
                                if self._collecting:
                                    self._rx_pkts += 1
                                    self._rx_bytes_stream += total
                                    self._rx_pay_bytes += pay_len
                                    if self._exp_seq16 is None:
                                        self._exp_seq16 = (seq16 + 1) & 0xFFFF
                                    else:
                                        delta = (seq16 - self._exp_seq16) & 0xFFFF
                                        if 0 < delta < 32768:
                                            self._dropped_pkts += delta
                                        self._exp_seq16 = (seq16 + 1) & 0xFFFF
                                    if self._prev_ts is not None:
                                        self._deltas_ms.append((now - self._prev_ts) * 1000.0)
                                    self._prev_ts = now
                            pos += total
                        else:
                            with self._lock:
                                if self._collecting:
                                    self._stream_crc_errs += 1
                            pos += 1
                    else:
                        pos += 1
            if pos > 0:
                del buf[:pos]

    def _clear_replies(self) -> None:
        while not self._reply_q.empty():
            try:
                self._reply_q.get_nowait()
            except queue.Empty:
                break

    def _wait_reply(self, expected_cmd: int, seq: int, timeout: float = 1.0) -> bytes:
        deadline = time.perf_counter() + timeout
        while True:
            rem = deadline - time.perf_counter()
            if rem <= 0:
                raise TimeoutError(f"Timeout waiting for reply 0x{expected_cmd:02X}")
            try:
                rcmd, rseq, rpay = self._reply_q.get(timeout=min(0.05, rem))
                if rcmd == expected_cmd and rseq == seq:
                    return rpay
            except queue.Empty:
                continue

    def ping(self, timeout: float = 0.6) -> tuple[int, int, int]:
        self._clear_replies()
        s = self._next_seq()
        self._ser_write(build_cmd(CMD_PING, s))
        pay = self._wait_reply(0x81, s, timeout=timeout)
        hw_id, clk_mhz, bit_ticks, stream_en = struct.unpack("<IBHB", pay)
        return hw_id, bit_ticks, stream_en

    def set_baud(self, target_baud: int, target_bit_ticks: int) -> bool:
        self._clear_replies()
        s = self._next_seq()
        self._ser_write(build_cmd(CMD_SET_BAUD, s, struct.pack("<H", target_bit_ticks)))
        try:
            self._wait_reply(0x82, s, timeout=0.8)
        except TimeoutError:
            return False

        time.sleep(0.02)
        self._pause_evt.set()
        time.sleep(0.01)
        with self._io_lock:
            self.ser.baudrate = target_baud
            self.ser.reset_input_buffer()
            self.ser.reset_output_buffer()
        self._clear_replies()
        self._pause_evt.clear()
        time.sleep(0.01)

        # Wait for FPGA 2.0s auto-revert watchdog back to 3,000,000 baud
        try:
            _, bt, _ = self.ping(timeout=0.6)
            return bt == target_bit_ticks
        except TimeoutError:
            self._pause_evt.set()
            with self._io_lock:
                self.ser.baudrate = DEFAULT_BAUD
            time.sleep(2.4)
            with self._io_lock:
                self.ser.reset_input_buffer()
            self._clear_replies()
            self._pause_evt.clear()
            time.sleep(0.02)
            self.ping(timeout=1.0)
            return False

    def set_stream_cfg(
        self,
        enable: bool,
        payload_len: int = 128,
        pkt_period_cycles: int = 0,
        inter_byte_ticks: int = 0,
        ramp_mode: bool = False,
    ) -> None:
        pay = struct.pack(
            "<BBIHBB",
            1 if enable else 0,
            payload_len - 1,
            pkt_period_cycles,
            inter_byte_ticks,
            1 if ramp_mode else 0,
            0,
        )
        if enable:
            self._clear_replies()
            s = self._next_seq()
            self._ser_write(build_cmd(CMD_SET_STREAM_CFG, s, pay))
            self._wait_reply(0x83, s, timeout=0.8)
            return

        for attempt in range(4):
            self._clear_replies()
            s = self._next_seq()
            self._ser_write(build_cmd(CMD_SET_STREAM_CFG, s, pay))
            time.sleep(0.20)
            try:
                self._wait_reply(0x83, s, timeout=0.4)
                return
            except TimeoutError:
                self._pause_evt.set()
                time.sleep(0.02)
                with self._io_lock:
                    self.ser.reset_input_buffer()
                self._clear_replies()
                self._pause_evt.clear()
                time.sleep(0.02)
                try:
                    _, _, stream_en = self.ping(timeout=0.5)
                    if stream_en == 0:
                        return
                except TimeoutError:
                    pass
                if attempt == 3:
                    raise TimeoutError("Failed to stop stream after 4 attempts")

    def get_stats(self) -> tuple[int, int, int, int, int, int]:
        self._clear_replies()
        s = self._next_seq()
        self._ser_write(build_cmd(CMD_GET_STATS, s))
        pay = self._wait_reply(0x85, s, timeout=1.0)
        return struct.unpack("<6I", pay)

    def send_ctrl_fire_and_forget(self, seq: int, xfade: int) -> None:
        pay = struct.pack("<HHHH", 0x8000, 0x8000, 0x8000, xfade & 0xFFFF)
        with self._io_lock:
            self.ser.write(build_cmd(CMD_SET_CTRL, seq & 0xFF, pay))

    def run_measurement(
        self,
        label: str,
        baud: int,
        bit_ticks: int,
        payload_len: int,
        pkt_period_cycles: int,
        inter_byte_ticks: int,
        duration_sec: float,
        ctrl_hz: float = 0.0,
    ) -> RunMetrics:
        with self._lock:
            self._rx_pkts = 0
            self._dropped_pkts = 0
            self._stream_crc_errs = 0
            self._exp_seq16 = None
            self._prev_ts = None
            self._deltas_ms.clear()
            self._rx_bytes_stream = 0
            self._rx_pay_bytes = 0
            self._collecting = True

        self.set_stream_cfg(
            True,
            payload_len=payload_len,
            pkt_period_cycles=pkt_period_cycles,
            inter_byte_ticks=inter_byte_ticks,
            ramp_mode=False,
        )
        t0 = time.perf_counter()
        ctrl_sent = 0
        if ctrl_hz > 0.0:
            period_s = 1.0 / ctrl_hz
            next_ctrl = t0 + period_s
            while time.perf_counter() - t0 < duration_sec:
                now = time.perf_counter()
                if now >= next_ctrl:
                    xf = int(((now - t0) / duration_sec) * 65535.0) & 0xFFFF
                    self.send_ctrl_fire_and_forget(ctrl_sent, xf)
                    ctrl_sent += 1
                    next_ctrl += period_s
                time.sleep(0.002)
        else:
            time.sleep(duration_sec)

        self.set_stream_cfg(
            False,
            payload_len=payload_len,
            pkt_period_cycles=pkt_period_cycles,
            inter_byte_ticks=inter_byte_ticks,
            ramp_mode=False,
        )
        elapsed = time.perf_counter() - t0
        time.sleep(0.08)  # allow trailing FIFO bytes to drain cleanly

        with self._lock:
            self._collecting = False
            rx_pkts = self._rx_pkts
            dropped_pkts = self._dropped_pkts
            crc_errs = self._stream_crc_errs
            wire_bytes = self._rx_bytes_stream
            pay_bytes = self._rx_pay_bytes
            deltas = list(self._deltas_ms)

        tx_pkts_fpga, tx_ovf, ctrl_rx, ctrl_crc_err, fram_err, rx_ovf = self.get_stats()
        total_expected = max(tx_pkts_fpga, rx_pkts + dropped_pkts)
        # Recompute host-side drops against authoritative FPGA packet counter
        host_drops = max(dropped_pkts, max(0, tx_pkts_fpga - rx_pkts))
        delivery = (100.0 * rx_pkts / total_expected) if total_expected > 0 else 0.0

        if deltas:
            arr = np.array(deltas, dtype=np.float64)
            p50 = float(np.percentile(arr, 50))
            p95 = float(np.percentile(arr, 95))
            p99 = float(np.percentile(arr, 99))
            jmax = float(arr.max())
        else:
            p50 = p95 = p99 = jmax = 0.0

        m = RunMetrics(
            label=label,
            baud=baud,
            bit_ticks=bit_ticks,
            payload_len=payload_len,
            pkt_period_cycles=pkt_period_cycles,
            inter_byte_ticks=inter_byte_ticks,
            duration_sec=round(elapsed, 3),
            rx_pkts=rx_pkts,
            tx_pkts_fpga=tx_pkts_fpga,
            dropped_pkts=host_drops,
            delivery_pct=round(delivery, 4),
            stream_crc_errs=crc_errs,
            tx_fifo_ovf=tx_ovf,
            rx_fifo_ovf=rx_ovf,
            uart_framing_err=fram_err,
            ctrl_sent=ctrl_sent,
            ctrl_rx_fpga=ctrl_rx,
            ctrl_crc_err_fpga=ctrl_crc_err,
            raw_wire_kbps=round((wire_bytes / 1024.0) / elapsed, 2),
            goodput_kbps=round((pay_bytes / 1024.0) / elapsed, 2),
            jitter_p50_ms=round(p50, 3),
            jitter_p95_ms=round(p95, 3),
            jitter_p99_ms=round(p99, 3),
            jitter_max_ms=round(jmax, 3),
        )
        print(
            f"[MEASURED] {label:26s} | baud={baud:7d} pay={payload_len:3d} ib={inter_byte_ticks:2d} | "
            f"wire={m.raw_wire_kbps:7.2f} KiB/s good={m.goodput_kbps:7.2f} KiB/s | "
            f"rx={rx_pkts}/{tx_pkts_fpga} deliv={delivery:7.3f}% drops={host_drops} "
            f"crc={crc_errs} ovf={tx_ovf} j99={p99:.2f}ms jmax={jmax:.2f}ms"
        )
        return m


def period_for_tier(pcm_bps: int, payload_len: int) -> int:
    return int(round((CLK_HZ * payload_len) / pcm_bps))


def passes_gate(m: RunMetrics) -> bool:
    return m.delivery_pct >= 99.95 and m.tx_fifo_ovf == 0 and m.stream_crc_errs == 0 and m.rx_pkts > 0


def main() -> int:
    client = AsyncStreamClient(COM_PORT, DEFAULT_BAUD)
    results: dict = {
        "com_port": COM_PORT,
        "baud_sweep": [],
        "pacing_size_sweep": [],
        "tier_precheck": [],
        "soak_60s": [],
        "decision_gate": {},
    }

    try:
        hw_id, bt, _ = client.ping()
        print(f"[MEASURED] Connected {COM_PORT}: hw_id=0x{hw_id:08X} bit_ticks={bt}")

        # 1. Sweep 1: Baud sweep @ full throttle, 128B payload, 2.5s each
        print("\n=== SWEEP 1: BAUD RATE CEILING (128 B payload, full throttle, 2.5s/point) ===")
        working_bauds: list[tuple[int, int, RunMetrics]] = []
        for baud, ticks in BAUD_CANDIDATES:
            ok = client.set_baud(baud, ticks)
            if not ok:
                print(f"[BLOCKED]  baud={baud:7d} (ticks={ticks:2d}) PING failed / auto-reverted")
                results["baud_sweep"].append({"baud": baud, "bit_ticks": ticks, "supported": False})
                continue
            m = client.run_measurement(
                label=f"baud_{baud}",
                baud=baud,
                bit_ticks=ticks,
                payload_len=128,
                pkt_period_cycles=0,
                inter_byte_ticks=0,
                duration_sec=2.5,
            )
            d = asdict(m)
            d["supported"] = True
            results["baud_sweep"].append(d)
            working_bauds.append((baud, ticks, m))

        if not working_bauds:
            raise RuntimeError("No working baud rates found!")

        # Select fastest clean baud (prefer >= 99.95% delivery) and anchor Sweep 2 at 3.0M (or best clean)
        clean_bauds = [x for x in working_bauds if x[2].delivery_pct >= 99.95]
        best_baud, best_ticks, best_m = max(clean_bauds or working_bauds, key=lambda x: x[2].goodput_kbps)
        sweep2_baud, sweep2_ticks = (3_000_000, 24) if any(b == 3_000_000 for b, _, _ in working_bauds) else (best_baud, best_ticks)
        print(f"\n[SELECT] Sweep 1 best full-throttle baud: {best_baud} (ticks={best_ticks}, goodput={best_m.goodput_kbps} KiB/s); running Sweep 2 @ {sweep2_baud}")
        client.set_baud(sweep2_baud, sweep2_ticks)

        # 2. Sweep 2: Payload size (48, 64, 128, 256) & smooth inter-byte TX pacing @ sweep2_baud
        print(f"\n=== SWEEP 2: PAYLOAD SIZE & SMOOTH TX PACING @ {sweep2_baud} baud (2.5s/point) ===")
        for pay_sz in [48, 64, 128, 256]:
            m = client.run_measurement(
                label=f"size_{pay_sz}_ib0",
                baud=sweep2_baud,
                bit_ticks=sweep2_ticks,
                payload_len=pay_sz,
                pkt_period_cycles=0,
                inter_byte_ticks=0,
                duration_sec=2.5,
            )
            results["pacing_size_sweep"].append(asdict(m))

        for ib in [120, 240, 480, 960, 1440]:
            m = client.run_measurement(
                label=f"size128_ib{ib}",
                baud=sweep2_baud,
                bit_ticks=sweep2_ticks,
                payload_len=128,
                pkt_period_cycles=0,
                inter_byte_ticks=ib,
                duration_sec=2.5,
            )
            results["pacing_size_sweep"].append(asdict(m))

        for ib in [480, 960]:
            m = client.run_measurement(
                label=f"size48_ib{ib}",
                baud=sweep2_baud,
                bit_ticks=sweep2_ticks,
                payload_len=48,
                pkt_period_cycles=0,
                inter_byte_ticks=ib,
                duration_sec=2.5,
            )
            results["pacing_size_sweep"].append(asdict(m))

        # 3. Tier pre-check (4s each with 30 Hz concurrent SET_CTRL: unpaced + smooth-paced)
        # Pick the baud that achieved highest clean goodput in Sweep 1/2 (test sweep2_baud, or best_baud if higher)
        test_baud, test_ticks = sweep2_baud, sweep2_ticks
        if best_baud > sweep2_baud and best_m.delivery_pct >= 99.95:
            test_baud, test_ticks = best_baud, best_ticks
            client.set_baud(test_baud, test_ticks)

        print(f"\n=== TIER PRE-CHECK (T1 -> T4 @ {test_baud} baud, 4s + 30 Hz SET_CTRL) ===")
        candidate_tiers: list[tuple[str, int, int, int, int, RunMetrics]] = []
        for tname, pcm_bps, _ in TIERS:
            tier_variants: list[tuple[int, int, int, RunMetrics]] = []
            for pay_sz, smooth in [(128, False), (128, True), (48, True)]:
                period = period_for_tier(pcm_bps, pay_sz)
                ib_val = 0
                if smooth:
                    ib_val = max(0, int(0.85 * period / (pay_sz + 8)) - 10 * test_ticks)
                tag = "smooth" if smooth else "burst"
                m = client.run_measurement(
                    label=f"pre_{tname}_{pay_sz}_{tag}",
                    baud=test_baud,
                    bit_ticks=test_ticks,
                    payload_len=pay_sz,
                    pkt_period_cycles=period,
                    inter_byte_ticks=ib_val,
                    duration_sec=4.0,
                    ctrl_hz=30.0,
                )
                results["tier_precheck"].append(asdict(m))
                tier_variants.append((pay_sz, period, ib_val, m))
            # Pick best delivery% (tie-break: lower jitter p99, larger payload)
            best_pay, best_per, best_ib, best_pre = max(
                tier_variants,
                key=lambda x: (x[3].delivery_pct, 1 if x[3].tx_fifo_ovf == 0 else 0, -x[3].jitter_p99_ms, x[0]),
            )
            candidate_tiers.append((tname, pcm_bps, best_pay, best_per, best_ib, best_pre))

        # 4. Sweep 3: Decisive 60-second concurrent-control soak (priority T1 -> T2 -> T3 -> T4)
        print(f"\n=== SWEEP 3: 60-SECOND CONCURRENT-CONTROL SOAK (30 Hz SET_CTRL) @ {test_baud} baud ===")
        winning_tier = None
        winning_cfg: dict = {}
        for tname, pcm_bps, pay_sz, period, ib_val, pre_m in candidate_tiers:
            if pre_m.delivery_pct < 95.0 and tname != "T4_16k_mono":
                print(f"[SKIP-SOAK] {tname}: pre-check best delivery {pre_m.delivery_pct}% < 95%, stepping down...")
                continue
            m60 = client.run_measurement(
                label=f"soak60_{tname}",
                baud=test_baud,
                bit_ticks=test_ticks,
                payload_len=pay_sz,
                pkt_period_cycles=period,
                inter_byte_ticks=ib_val,
                duration_sec=60.0,
                ctrl_hz=30.0,
            )
            results["soak_60s"].append(asdict(m60))
            if passes_gate(m60):
                winning_tier = tname
                winning_cfg = {"baud": test_baud, "bit_ticks": test_ticks, "payload_len": pay_sz, "pkt_period_cycles": period, "inter_byte_ticks": ib_val}
                print(f"[GATE PASS] {tname} passed 60s concurrent-control soak!")
                break
            else:
                print(f"[GATE FAIL] {tname} failed 60s soak (deliv={m60.delivery_pct}%, ovf={m60.tx_fifo_ovf}, crc={m60.stream_crc_errs})")

        # Revert board back to default 3.0M cleanly
        if test_baud != 3_000_000:
            client.set_baud(3_000_000, 24)

        results["decision_gate"] = {
            "branch": "BRANCH_A" if winning_tier else "BRANCH_B",
            "winning_tier": winning_tier,
            "winning_cfg": winning_cfg,
            "best_sweep1_baud": best_baud,
            "best_sweep1_bit_ticks": best_ticks,
            "best_sweep1_goodput_kbps": best_m.goodput_kbps,
        }
        print(f"\n=== DECISION GATE: {results['decision_gate']} ===")

    finally:
        try:
            client.set_stream_cfg(False)
        except Exception:
            pass
        try:
            client.set_baud(DEFAULT_BAUD, 24)
        except Exception:
            pass
        client.close()

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(results, indent=2), encoding="utf-8")

    # Generate Benchmark Plots
    OUT_PLOT.parent.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(1, 3, figsize=(15, 4.8))

    bs = [x for x in results["baud_sweep"] if x.get("supported")]
    if bs:
        bauds_m = [x["baud"] / 1e6 for x in bs]
        goodputs = [x["goodput_kbps"] for x in bs]
        delivs = [x["delivery_pct"] for x in bs]
        axes[0].bar([f"{b:.2g}M" for b in bauds_m], goodputs, color="#2b6cb0")
        axes[0].axhline(192 * 1000 / 1024, color="r", linestyle="--", linewidth=1, label="T1 (48k St)")
        axes[0].axhline(96 * 1000 / 1024, color="orange", linestyle="--", linewidth=1, label="T2 (48k Mo)")
        axes[0].axhline(48 * 1000 / 1024, color="green", linestyle="--", linewidth=1, label="T3 (24k Mo)")
        axes[0].set_title("Full-Throttle Goodput vs. Baud (128B)")
        axes[0].set_ylabel("Payload Goodput (KiB/s)")
        axes[0].tick_params(axis="x", rotation=45)
        axes[0].legend(fontsize=8)
        axes[0].grid(True, axis="y", alpha=0.3)

        axes[1].plot([f"{b:.2g}M" for b in bauds_m], delivs, marker="o", color="#2f855a")
        axes[1].axhline(99.95, color="r", linestyle="--", linewidth=1, label="99.95% Gate")
        axes[1].set_title("Packet Delivery % vs. Baud")
        axes[1].set_ylabel("Delivery (%)")
        axes[1].tick_params(axis="x", rotation=45)
        axes[1].legend(fontsize=8)
        axes[1].grid(True, alpha=0.3)

    soaks = results["soak_60s"] or results["tier_precheck"]
    if soaks:
        labels = [x["label"].replace("soak60_", "").replace("pre_", "") for x in soaks]
        j95 = [x["jitter_p95_ms"] for x in soaks]
        jmax = [x["jitter_max_ms"] for x in soaks]
        x_idx = np.arange(len(labels))
        axes[2].bar(x_idx - 0.18, j95, width=0.35, label="p95 Jitter (ms)")
        axes[2].bar(x_idx + 0.18, jmax, width=0.35, label="Max Jitter (ms)")
        axes[2].set_xticks(x_idx)
        axes[2].set_xticklabels(labels, rotation=25)
        axes[2].set_title("Tier Jitter Under 30 Hz SET_CTRL")
        axes[2].set_ylabel("Inter-Packet Delta (ms)")
        axes[2].legend(fontsize=8)
        axes[2].grid(True, axis="y", alpha=0.3)

    fig.tight_layout()
    fig.savefig(OUT_PLOT, dpi=150)
    plt.close(fig)

    # Write Markdown Report
    lines = [
        "# TangDeck Phase 3A Continuous USB Audio Streaming Benchmark Report",
        "",
        f"**Target Hardware:** Sipeed Tang Nano 20K (`GW2AR-18C`) over `{COM_PORT}` (Bouffalo Lab BL616 USB-UART)",
        f"**Decision Gate Verdict:** **`{results['decision_gate'].get('branch')}`** "
        + (f"(Winning Tier: **`{results['decision_gate'].get('winning_tier')}`** @ `{results['decision_gate'].get('best_baud')}` baud)" if results['decision_gate'].get('winning_tier') else "(All tiers T1–T4 failed 60s gate -> Pivot to Phase 3B Pillar A)"),
        "",
        "## 1. Sweep 1 — Full-Throttle Baud Rate Ceiling (`128 B` Payload, `2.5 s`/point) `[MEASURED]`",
        "",
        "| Baud | `BIT_TICKS` | Status | Raw Wire (KiB/s) | Goodput (KiB/s) | Delivery (%) | Drops | CRC Err | FPGA TX OVF | p99 Jitter (ms) |",
        "| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |",
    ]
    for r in results["baud_sweep"]:
        if not r.get("supported"):
            lines.append(f"| `{r['baud']}` | `{r['bit_ticks']}` | **BLOCKED** | — | — | — | — | — | — | — |")
        else:
            lines.append(
                f"| `{r['baud']}` | `{r['bit_ticks']}` | OK | {r['raw_wire_kbps']:.2f} | {r['goodput_kbps']:.2f} | "
                f"{r['delivery_pct']:.3f}% | {r['dropped_pkts']} | {r['stream_crc_errs']} | {r['tx_fifo_ovf']} | {r['jitter_p99_ms']:.2f} |"
            )

    lines += [
        "",
        "## 2. Sweep 2 — Payload Size & Inter-Byte TX Pacing `[MEASURED]`",
        "",
        "| Label | Baud | Payload (B) | Inter-Byte Ticks | Raw Wire (KiB/s) | Goodput (KiB/s) | Delivery (%) | Drops | CRC Err |",
        "| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |",
    ]
    for r in results["pacing_size_sweep"]:
        lines.append(
            f"| `{r['label']}` | `{r['baud']}` | `{r['payload_len']}` | `{r['inter_byte_ticks']}` | "
            f"{r['raw_wire_kbps']:.2f} | {r['goodput_kbps']:.2f} | {r['delivery_pct']:.3f}% | {r['dropped_pkts']} | {r['stream_crc_errs']} |"
        )

    lines += [
        "",
        "## 3. Audio Tier Pre-Check (5 s + 30 Hz `SET_CTRL`) & 60-Second Gate Soak `[MEASURED]`",
        "",
        "| Run | Baud | Payload (B) | Target PCM | Goodput (KiB/s) | Delivery (%) | Drops | CRC Err | TX OVF | `CTRL` RX / Sent | p50 / p95 / p99 / max Jitter (ms) |",
        "| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |",
    ]
    for r in results["tier_precheck"] + results["soak_60s"]:
        lines.append(
            f"| `{r['label']}` | `{r['baud']}` | `{r['payload_len']}` | `{r['pkt_period_cycles']}` cyc | "
            f"{r['goodput_kbps']:.2f} | {r['delivery_pct']:.4f}% | {r['dropped_pkts']} | {r['stream_crc_errs']} | "
            f"{r['tx_fifo_ovf']} | {r['ctrl_rx_fpga']} / {r['ctrl_sent']} | "
            f"{r['jitter_p50_ms']:.2f} / {r['jitter_p95_ms']:.2f} / {r['jitter_p99_ms']:.2f} / {r['jitter_max_ms']:.2f} |"
        )

    lines += [
        "",
        "## 4. Visualization",
        "![Phase 3A USB Streaming Benchmark](plots/phase3a_usb_streaming_benchmark.png)",
        "",
    ]
    OUT_REPORT.write_text("\n".join(lines), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
