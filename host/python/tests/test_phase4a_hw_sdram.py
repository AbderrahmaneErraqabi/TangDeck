from __future__ import annotations

import json
import os
import struct
import time
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import pytest
import serial

ROOT = Path(__file__).resolve().parents[3]
OUT_JSON = ROOT / "artifacts" / "phase4a_sdram_hw.json"
PLOT_PATH = ROOT / "docs" / "reports" / "plots" / "phase4a_sdram_bandwidth.png"
COM_PORT = os.environ.get("TANGDECK_COM_PORT", "COM9")
BAUD_RATE = 3_000_000
PROTO_VER = 0x04

CMD_PING = 0x01
CMD_RUN_TEST = 0x02
CMD_POLL_TEST = 0x03

HW_RESULTS: dict = {}


def crc16_ccitt(data: bytes) -> int:
    crc = 0xFFFF
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if (crc & 0x8000) else (crc << 1) & 0xFFFF
    return crc


def build_packet(cmd: int, seq: int, payload: bytes = b"") -> bytes:
    hdr = bytes([0xAA, 0x55, PROTO_VER, cmd & 0xFF, seq & 0xFF, len(payload) & 0xFF])
    crc = crc16_ccitt(hdr[2:] + payload)
    return hdr + payload + struct.pack(">H", crc)


def read_exact(ser: serial.Serial, n: int, deadline: float) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        avail = ser.in_waiting
        chunk = ser.read(min(n - len(buf), max(1, avail)))
        if chunk:
            buf.extend(chunk)
        elif time.perf_counter() > deadline:
            raise TimeoutError(f"Timeout waiting for {n} bytes (got {len(buf)})")
        else:
            time.sleep(0.0005)
    return bytes(buf)


def transact(ser: serial.Serial, cmd: int, seq: int, payload: bytes = b"", timeout: float = 1.5) -> tuple[int, int, bytes]:
    ser.reset_input_buffer()
    ser.write(build_packet(cmd, seq, payload))
    ser.flush()
    deadline = time.perf_counter() + timeout

    prev = 0
    while True:
        b = read_exact(ser, 1, deadline)[0]
        if prev == 0xAA and b == 0x55:
            break
        prev = b

    meta = read_exact(ser, 4, deadline)
    ver, rcmd, rseq, rlen = meta[0], meta[1], meta[2], meta[3]
    assert ver == PROTO_VER, f"Unexpected proto ver 0x{ver:02X}"
    assert 8 + rlen <= 64, f"Wire frame {8 + rlen} exceeds 64B limit"
    rpay = read_exact(ser, rlen, deadline)
    rcrc = struct.unpack(">H", read_exact(ser, 2, deadline))[0]
    exp_crc = crc16_ccitt(meta + rpay)
    assert rcrc == exp_crc, f"CRC mismatch got=0x{rcrc:04X} exp=0x{exp_crc:04X}"
    return rcmd, rseq, rpay


def poll_test(ser: serial.Serial, seq: int) -> dict:
    rcmd, _, pay = transact(ser, CMD_POLL_TEST, seq)
    assert rcmd == 0x83 and len(pay) == 40
    (
        flags,
        test_id,
        uart_err_cnt,
        psda_idx,
        err_cnt,
        words_done,
        cycles_a,
        cycles_b,
        first_err_addr,
        first_err_exp,
        first_err_got,
        fifo_err_cnt,
        refresh_cnt,
    ) = struct.unpack("<BBBBIIIIIIIII", pay)
    return {
        "flags": flags,
        "running": bool(flags & 0x01),
        "done": bool(flags & 0x02),
        "init_done": bool(flags & 0x04),
        "pll_lock": bool(flags & 0x08),
        "cas_latency": (flags >> 4) & 0x03,
        "rd_extra": (flags >> 6) & 0x03,
        "test_id": test_id,
        "uart_err_cnt": uart_err_cnt,
        "psda_idx": psda_idx,
        "psda_deg": psda_idx * 22.5,
        "err_cnt": err_cnt,
        "words_done": words_done,
        "cycles_a": cycles_a,
        "cycles_b": cycles_b,
        "first_err_addr": first_err_addr,
        "first_err_exp": first_err_exp,
        "first_err_got": first_err_got,
        "fifo_err_cnt": fifo_err_cnt,
        "refresh_cnt": refresh_cnt,
    }


def run_bist_and_wait(ser: serial.Serial, seq_box: list[int], test_id: int, arg0: int = 0, max_wait_s: float = 20.0) -> dict:
    seq = seq_box[0]
    rcmd, _, rpay = transact(ser, CMD_RUN_TEST, seq, bytes([test_id & 0xFF, arg0 & 0xFF]))
    seq_box[0] = (seq + 1) & 0xFF
    assert rcmd == 0x82 and rpay == bytes([test_id & 0xFF, arg0 & 0xFF])

    deadline = time.perf_counter() + max_wait_s
    while True:
        time.sleep(0.05)
        st = poll_test(ser, seq_box[0])
        seq_box[0] = (seq_box[0] + 1) & 0xFF
        if st["done"] and not st["running"]:
            return st
        if time.perf_counter() > deadline:
            raise TimeoutError(f"SDRAM test {test_id} (arg0={arg0}) timed out: {st}")


def save_results_and_plot() -> None:
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(HW_RESULTS, indent=2), encoding="utf-8")

    bw = HW_RESULTS.get("test6_bandwidth")
    if not bw:
        return

    PLOT_PATH.parent.mkdir(parents=True, exist_ok=True)
    labels = [
        "Burst Write\n(64W, 8 MiB)",
        "Burst Read\n(64W, 8 MiB)",
        "Mixed 50/50\n(32W R/W, 4 MiB)",
        "Random Single\n(1W R/W, 262k)",
    ]
    vals = [
        bw["burst_write_mbs"],
        bw["burst_read_mbs"],
        bw["mixed_32w_mbs"],
        bw["random_1w_mbs"],
    ]
    colors = ["#0B6E4F", "#2A6F97", "#E09F3E", "#9E2A2B"]

    fig, ax = plt.subplots(figsize=(8.6, 4.8))
    bars = ax.bar(labels, vals, color=colors, width=0.52, edgecolor="#1B263B")
    demand_mbs = 0.638  # 48 kHz dual-deck read + record write + control overhead target (~638 KB/s)
    ax.axhline(demand_mbs, color="#D90429", linestyle="--", linewidth=1.4, label="Dual-Deck + Record Demand (0.638 MB/s)")
    for b, v in zip(bars, vals):
        headroom_x = v / demand_mbs
        ax.text(
            b.get_x() + b.get_width() / 2.0,
            v + 3.0,
            f"{v:.2f} MB/s\n({headroom_x:.0f}x audio)",
            ha="center",
            va="bottom",
            fontsize=8.5,
            fontweight="bold",
        )
    ax.set_ylim(0.0, max(vals) * 1.18)
    ax.set_ylabel("Sustained Throughput (MB/s @ 72.000 MHz)")
    cfg = HW_RESULTS.get("ping", {})
    ax.set_title(
        f"GW2AR-18 8 MiB Embedded SDRAM Sustained Bandwidth (CL={cfg.get('cas_latency')}, "
        f"CLKOUTP={cfg.get('psda_deg')} deg, extra={cfg.get('rd_extra')})"
    )
    ax.legend(loc="upper right")
    ax.grid(True, axis="y", linestyle="--", alpha=0.35)
    fig.tight_layout()
    fig.savefig(PLOT_PATH, dpi=150)
    plt.close(fig)


@pytest.fixture(scope="module")
def sdram_hw():
    ser = serial.Serial(COM_PORT, BAUD_RATE, timeout=0.1, write_timeout=1.0)
    ser.set_buffer_size(rx_size=65536, tx_size=16384)
    seq_box = [1]
    try:
        yield ser, seq_box
    finally:
        save_results_and_plot()
        ser.close()


def test_sdram_0_ping_and_init(sdram_hw) -> None:
    ser, seq_box = sdram_hw
    rcmd, _, rpay = transact(ser, CMD_PING, seq_box[0])
    seq_box[0] = (seq_box[0] + 1) & 0xFF
    assert rcmd == 0x81 and len(rpay) == 8 and rpay[:4] == b"TD4A"
    proto, clk_mhz, cas_lat, phase_byte = struct.unpack("<BBBB", rpay[4:8])
    psda_idx = phase_byte & 0x0F
    rd_extra = (phase_byte >> 4) & 0x0F
    assert proto == PROTO_VER and clk_mhz == 72

    st = poll_test(ser, seq_box[0])
    seq_box[0] = (seq_box[0] + 1) & 0xFF
    assert st["init_done"] and st["pll_lock"], f"SDRAM init/PLL failed: {st}"
    HW_RESULTS["ping"] = {
        "hw_id": "TD4A",
        "clk_mhz": clk_mhz,
        "cas_latency": cas_lat,
        "psda_idx": psda_idx,
        "psda_deg": psda_idx * 22.5,
        "rd_extra": rd_extra,
        "refresh_cnt": st["refresh_cnt"],
    }
    print(f"\n[PING] TD4A clk={clk_mhz}MHz CL={cas_lat} CLKOUTP={psda_idx*22.5:.1f}deg rd_extra={rd_extra} init_done=1 ref={st['refresh_cnt']}")


def test_sdram_1_full_8mib_prbs(sdram_hw) -> None:
    ser, seq_box = sdram_hw
    st = run_bist_and_wait(ser, seq_box, 1, 0, max_wait_s=15.0)
    HW_RESULTS["test1_full_8mib"] = st
    assert st["err_cnt"] == 0, (
        f"Full 8 MiB PRBS error cnt={st['err_cnt']} first_addr=0x{st['first_err_addr']:06X} "
        f"exp=0x{st['first_err_exp']:08X} got=0x{st['first_err_got']:08X}"
    )
    assert st["words_done"] == 2 * 2_097_152
    assert st["uart_err_cnt"] == 0


def test_sdram_2_integrity_patterns(sdram_hw) -> None:
    ser, seq_box = sdram_hw
    st = run_bist_and_wait(ser, seq_box, 2, 0, max_wait_s=10.0)
    HW_RESULTS["test2_patterns"] = st
    assert st["err_cnt"] == 0, f"Pattern error: {st}"


def test_sdram_3_random_page_bank_crossings(sdram_hw) -> None:
    ser, seq_box = sdram_hw
    st = run_bist_and_wait(ser, seq_box, 3, 0, max_wait_s=15.0)
    HW_RESULTS["test3_random_page_cross"] = st
    assert st["err_cnt"] == 0, f"Random page/bank crossing error: {st}"
    assert st["words_done"] >= 500_000


def test_sdram_4_refresh_retention_2s(sdram_hw) -> None:
    ser, seq_box = sdram_hw
    st = run_bist_and_wait(ser, seq_box, 4, 0, max_wait_s=15.0)
    HW_RESULTS["test4_retention_2s"] = st
    assert st["err_cnt"] == 0, f"2.0s Refresh retention bit flip: {st}"
    assert st["words_done"] == 2 * 2_097_152


def test_sdram_5_concurrent_4port_audio_stress(sdram_hw) -> None:
    ser, seq_box = sdram_hw
    st = run_bist_and_wait(ser, seq_box, 5, 0, max_wait_s=20.0)
    HW_RESULTS["test5_concurrent_4port_5s"] = st
    assert st["err_cnt"] == 0, f"4-port concurrent error: {st}"
    assert st["fifo_err_cnt"] == 0, f"FIFO error: {st}"


def test_sdram_6_bandwidth_characterization(sdram_hw) -> None:
    ser, seq_box = sdram_hw
    clk = 72_000_000.0
    st_w = run_bist_and_wait(ser, seq_box, 6, 0, max_wait_s=10.0)
    st_r = run_bist_and_wait(ser, seq_box, 6, 1, max_wait_s=10.0)
    st_m = run_bist_and_wait(ser, seq_box, 6, 2, max_wait_s=10.0)
    st_rnd = run_bist_and_wait(ser, seq_box, 6, 3, max_wait_s=10.0)

    bw_w = (2_097_152 * 4.0) / (st_w["cycles_a"] / clk) / 1e6
    bw_r = (2_097_152 * 4.0) / (st_r["cycles_a"] / clk) / 1e6
    bw_m = (1_048_576 * 4.0) / (st_m["cycles_a"] / clk) / 1e6
    bw_rnd = (262_144 * 4.0) / (st_rnd["cycles_a"] / clk) / 1e6

    res = {
        "burst_write_cycles": st_w["cycles_a"],
        "burst_write_mbs": bw_w,
        "burst_read_cycles": st_r["cycles_a"],
        "burst_read_mbs": bw_r,
        "mixed_32w_cycles": st_m["cycles_a"],
        "mixed_32w_mbs": bw_m,
        "random_1w_cycles": st_rnd["cycles_a"],
        "random_1w_mbs": bw_rnd,
        "audio_demand_mbs": 0.638,
        "headroom_vs_audio_burst_w": bw_w / 0.638,
        "headroom_vs_audio_burst_r": bw_r / 0.638,
        "headroom_vs_audio_mixed": bw_m / 0.638,
        "headroom_vs_audio_random": bw_rnd / 0.638,
    }
    HW_RESULTS["test6_bandwidth"] = res
    print(
        f"\n[BW] BurstW={bw_w:.2f} MB/s ({bw_w/0.638:.1f}x) | BurstR={bw_r:.2f} MB/s ({bw_r/0.638:.1f}x) | "
        f"Mixed32W={bw_m:.2f} MB/s ({bw_m/0.638:.1f}x) | Random1W={bw_rnd:.2f} MB/s ({bw_rnd/0.638:.1f}x)"
    )
    assert bw_m > 50.0
