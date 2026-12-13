"""Phase 3C Physical Silicon Stress Test Runner (COM9 @ 3,000,000 baud).

Executes:
  1. PING verification ("TD3C", 72 MHz, 1500-cycle budget).
  2. 4,800-frame (0.1 s) paced 48 kHz bit-exact CRC-32 digest & clip check vs C++20 tangdeck_ref.
  3. 10,000-frame continuous full-rate burst check (initiation interval & latency bounds + CRC-32).
  4. Full 10-minute (28,800,000 frames @ 48.000 kHz = 600.0 s) autonomous hardware stress soak.
Generates artifacts/phase3c_stress_hw.json and docs/reports/plots/phase3c_stress_telemetry.png.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import struct
import subprocess
import sys
import time
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import serial

ROOT = Path(__file__).resolve().parents[3]
TB_EXE = ROOT / "artifacts" / "verilator_phase3c" / "tb_phase3c_stress.exe"
OUT_JSON = ROOT / "artifacts" / "phase3c_stress_hw.json"
PLOT_PATH = ROOT / "docs" / "reports" / "plots" / "phase3c_stress_telemetry.png"
COM_PORT = os.environ.get("TANGDECK_COM_PORT", "COM9")
BAUD_RATE = 3_000_000
PROTO_VER = 0x03

CMD_PING = 0x01
CMD_START_RUN = 0x02
CMD_STOP_RUN = 0x03
CMD_POLL_STATUS = 0x04


def crc16_ccitt(data: bytes) -> int:
    crc = 0xFFFF
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if (crc & 0x8000) else (crc << 1) & 0xFFFF
    return crc


def build_packet(cmd: int, seq: int, payload: bytes = b"") -> bytes:
    hdr = bytes([0xAA, 0x55, PROTO_VER, cmd & 0xFF, seq & 0xFF, len(payload) & 0xFF])
    body = hdr[2:] + payload
    crc = crc16_ccitt(body)
    return hdr + payload + struct.pack(">H", crc)


def read_exact(ser: serial.Serial, n: int, deadline: float) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        rem = n - len(buf)
        avail = ser.in_waiting
        chunk = ser.read(min(rem, max(1, avail)))
        if chunk:
            buf.extend(chunk)
        elif time.perf_counter() > deadline:
            raise TimeoutError(f"Timed out waiting for {n} bytes (got {len(buf)})")
        else:
            time.sleep(0.0005)
    return bytes(buf)


def transact(ser: serial.Serial, cmd: int, seq: int, payload: bytes = b"", timeout: float = 1.5) -> tuple[int, int, bytes]:
    pkt = build_packet(cmd, seq, payload)
    ser.reset_input_buffer()
    ser.write(pkt)
    ser.flush()
    deadline = time.perf_counter() + timeout

    # Sync on 0xAA 0x55
    prev = 0
    while True:
        b = read_exact(ser, 1, deadline)[0]
        if prev == 0xAA and b == 0x55:
            break
        prev = b

    meta = read_exact(ser, 4, deadline)
    ver, rcmd, rseq, rlen = meta[0], meta[1], meta[2], meta[3]
    if ver != PROTO_VER:
        raise RuntimeError(f"Unexpected protocol version 0x{ver:02X}")
    if 8 + rlen > 64:
        raise RuntimeError(f"Wire frame length {8 + rlen} exceeds 64B BL616 limit")
    rpay = read_exact(ser, rlen, deadline)
    rcrc = struct.unpack(">H", read_exact(ser, 2, deadline))[0]
    exp_crc = crc16_ccitt(meta + rpay)
    if rcrc != exp_crc:
        raise RuntimeError(f"RX CRC mismatch: got=0x{rcrc:04X}, exp=0x{exp_crc:04X}")
    return rcmd, rseq, rpay


def poll_status(ser: serial.Serial, seq: int) -> dict:
    rcmd, _, pay = transact(ser, CMD_POLL_STATUS, seq)
    if rcmd != 0x84 or len(pay) != 48:
        raise RuntimeError(f"Bad POLL_STATUS reply cmd=0x{rcmd:02X} len={len(pay)}")
    (
        flags,
        uart_err_cnt,
        cur_lat,
        frame_count,
        missed_deadlines,
        min_lat,
        max_lat,
        min_ii,
        max_ii,
        total_busy,
        total_idle,
        clip_l,
        clip_r,
        out_crc32,
    ) = struct.unpack("<BBHI I HHHH QQ III", pay)
    total_cycles = total_busy + total_idle
    busy_pct = (100.0 * total_busy / total_cycles) if total_cycles > 0 else 0.0
    return {
        "flags": flags,
        "run_active": bool(flags & 0x01),
        "run_done": bool(flags & 0x02),
        "burst_mode": bool(flags & 0x04),
        "pll_lock": bool(flags & 0x08),
        "crc_busy": bool(flags & 0x10),
        "uart_err_cnt": uart_err_cnt,
        "cur_lat_cycles": cur_lat,
        "frame_count": frame_count,
        "missed_deadlines": missed_deadlines,
        "min_lat_cycles": min_lat,
        "max_lat_cycles": max_lat,
        "min_ii_cycles": min_ii,
        "max_ii_cycles": max_ii,
        "total_busy_cycles": total_busy,
        "total_idle_cycles": total_idle,
        "busy_pct": busy_pct,
        "clip_count_l": clip_l,
        "clip_count_r": clip_r,
        "out_crc32": out_crc32,
        "out_crc32_hex": f"0x{out_crc32:08X}",
    }


def get_golden_digest(n_frames: int) -> dict:
    res = subprocess.run(
        [str(TB_EXE), "--golden-frames", str(n_frames)],
        capture_output=True,
        text=True,
        check=True,
    )
    out = res.stdout.strip()
    m = re.search(r"GOLDEN_CRC32=0x([0-9A-Fa-f]+)\s+GOLDEN_CLIP_L=(\d+)\s+GOLDEN_CLIP_R=(\d+)", out)
    if not m:
        raise RuntimeError(f"Could not parse golden output: {out!r}")
    return {
        "frames": n_frames,
        "crc32": int(m.group(1), 16),
        "crc32_hex": f"0x{int(m.group(1), 16):08X}",
        "clip_l": int(m.group(2)),
        "clip_r": int(m.group(3)),
    }


def generate_plot(summary: dict) -> None:
    PLOT_PATH.parent.mkdir(parents=True, exist_ok=True)
    timeline = summary["soak_10min"]["timeline"]
    t_min = [pt["elapsed_s"] / 60.0 for pt in timeline]
    mframes = [pt["frame_count"] / 1e6 for pt in timeline]
    busy_pct = [pt["busy_pct"] for pt in timeline]

    final = summary["soak_10min"]["final"]
    avg_busy = final["total_busy_cycles"] / max(1, final["frame_count"])
    budget = 1500.0
    headroom = budget - avg_busy

    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(12.0, 4.6), gridspec_kw={"width_ratios": [1.5, 1.0]})

    ax1.plot(t_min, mframes, color="#0B6E4F", linewidth=2.0, label="Processed Frames (M)")
    ax1.set_xlabel("Wall-Clock Elapsed Time (minutes)")
    ax1.set_ylabel("Frames Processed (millions)", color="#0B6E4F")
    ax1.tick_params(axis="y", labelcolor="#0B6E4F")
    ax1.grid(True, linestyle="--", alpha=0.35)

    ax1b = ax1.twinx()
    ax1b.plot(t_min, busy_pct, color="#D95D39", linewidth=1.6, linestyle="-.", label="DSP Busy (%)")
    ax1b.set_ylabel("72 MHz DSP Utilization (%)", color="#D95D39")
    ax1b.tick_params(axis="y", labelcolor="#D95D39")
    ax1b.set_ylim(0.0, 35.0)
    ax1.set_title("Phase 3C 10-Min (28.8M Frames @ 48 kHz) Hardware Stress Soak")

    labels = ["Busy (Dual EQ+Filter+Mix)", "Idle Headroom"]
    values = [avg_busy, headroom]
    colors = ["#2A6F97", "#89C2D9"]
    bars = ax2.bar(labels, values, color=colors, width=0.52, edgecolor="#1D3557")
    ax2.axhline(budget, color="#B22222", linestyle="--", linewidth=1.3, label="48 kHz Budget (1500 cyc)")
    for bar, val in zip(bars, values):
        ax2.text(
            bar.get_x() + bar.get_width() / 2.0,
            val + 30.0,
            f"{val:.1f} cyc\n({100.0 * val / budget:.2f}%)",
            ha="center",
            va="bottom",
            fontsize=9,
            fontweight="bold",
        )
    ax2.set_ylim(0.0, 1720.0)
    ax2.set_ylabel("Cycles @ 72.000 MHz per 48 kHz Frame")
    ax2.set_title("Per-Frame Cycle Budget & Timing Headroom")
    ax2.legend(loc="upper right", fontsize=8)
    ax2.grid(True, axis="y", linestyle="--", alpha=0.35)

    fig.tight_layout()
    fig.savefig(PLOT_PATH, dpi=150)
    plt.close(fig)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", default=COM_PORT)
    parser.add_argument("--frames", type=int, default=28_800_000, help="Long soak frame count (28,800,000 = 10 min)")
    parser.add_argument("--poll-interval", type=float, default=10.0)
    args = parser.parse_args()

    if not TB_EXE.exists():
        raise FileNotFoundError(f"Missing Verilator binary {TB_EXE}; run scripts/run_phase3c_verilator.ps1 first.")

    golden_4800 = get_golden_digest(4800)
    golden_10k = get_golden_digest(10_000)

    ser = serial.Serial(args.port, BAUD_RATE, timeout=0.1, write_timeout=1.0)
    ser.set_buffer_size(rx_size=65536, tx_size=16384)
    seq = 1

    try:
        # 1. PING
        rcmd, _, rpay = transact(ser, CMD_PING, seq)
        seq = (seq + 1) & 0xFF
        if rcmd != 0x81 or len(rpay) != 8 or rpay[:4] != b"TD3C":
            raise RuntimeError(f"Unexpected PING reply: cmd=0x{rcmd:02X}, pay={rpay!r}")
        proto_ver, clk_mhz, budget = struct.unpack("<BBH", rpay[4:8])
        print(f"[PING] hw_id=TD3C proto={proto_ver} clk={clk_mhz}MHz budget={budget} cycles", flush=True)

        # 2. 4,800-frame paced bit-exact digest check
        transact(ser, CMD_START_RUN, seq, struct.pack("<IB", 4800, 0x00))
        seq = (seq + 1) & 0xFF
        time.sleep(0.15)
        st_4800 = poll_status(ser, seq)
        seq = (seq + 1) & 0xFF
        while not st_4800["run_done"]:
            time.sleep(0.02)
            st_4800 = poll_status(ser, seq)
            seq = (seq + 1) & 0xFF

        assert st_4800["frame_count"] == 4800
        assert st_4800["missed_deadlines"] == 0
        assert st_4800["uart_err_cnt"] == 0
        assert st_4800["min_ii_cycles"] == 1500 and st_4800["max_ii_cycles"] == 1500
        assert st_4800["out_crc32"] == golden_4800["crc32"], (
            f"CRC32 mismatch: hw={st_4800['out_crc32_hex']} ref={golden_4800['crc32_hex']}"
        )
        assert st_4800["clip_count_l"] == golden_4800["clip_l"]
        assert st_4800["clip_count_r"] == golden_4800["clip_r"]
        print(
            f"[PASS] 4,800-frame paced digest MATCH: crc32={st_4800['out_crc32_hex']} "
            f"clips=({st_4800['clip_count_l']},{st_4800['clip_count_r']}) "
            f"lat=[{st_4800['min_lat_cycles']},{st_4800['max_lat_cycles']}] "
            f"ii=[{st_4800['min_ii_cycles']},{st_4800['max_ii_cycles']}] missed=0",
            flush=True,
        )

        # 3. 10,000-frame continuous burst rate characterization
        transact(ser, CMD_START_RUN, seq, struct.pack("<IB", 10_000, 0x01))
        seq = (seq + 1) & 0xFF
        time.sleep(0.06)
        st_burst = poll_status(ser, seq)
        seq = (seq + 1) & 0xFF
        while not st_burst["run_done"]:
            time.sleep(0.01)
            st_burst = poll_status(ser, seq)
            seq = (seq + 1) & 0xFF

        assert st_burst["frame_count"] == 10_000
        assert st_burst["missed_deadlines"] == 0
        assert st_burst["out_crc32"] == golden_10k["crc32"]
        assert st_burst["clip_count_l"] == golden_10k["clip_l"]
        assert st_burst["clip_count_r"] == golden_10k["clip_r"]
        max_sustainable_khz = 72_000.0 / st_burst["max_ii_cycles"]
        print(
            f"[PASS] 10,000-frame continuous burst MATCH: crc32={st_burst['out_crc32_hex']} "
            f"ii=[{st_burst['min_ii_cycles']},{st_burst['max_ii_cycles']}] cycles "
            f"(~{max_sustainable_khz:.1f} kHz max rate, {max_sustainable_khz / 48.0:.2f}x real-time)",
            flush=True,
        )

        # 4. Full 10-minute (28,800,000 frames @ 48 kHz) autonomous hardware soak
        expected_sec = args.frames / 48_000.0
        print(f"[SOAK] Starting {args.frames:,} frames ({expected_sec:.1f}s @ 48.000 kHz)...", flush=True)
        t0 = time.perf_counter()
        transact(ser, CMD_START_RUN, seq, struct.pack("<IB", args.frames, 0x00))
        seq = (seq + 1) & 0xFF

        timeline = []
        while True:
            elapsed = time.perf_counter() - t0
            sleep_dt = args.poll_interval if (expected_sec - elapsed) > (args.poll_interval + 1.5) else 0.25
            time.sleep(sleep_dt)
            snap = poll_status(ser, seq)
            seq = (seq + 1) & 0xFF
            now_s = time.perf_counter() - t0
            snap["elapsed_s"] = now_s
            timeline.append(snap)
            print(
                f"  t={now_s:6.2f}s | frames={snap['frame_count']:10,}/{args.frames:,} | "
                f"missed={snap['missed_deadlines']} | lat=[{snap['min_lat_cycles']},{snap['max_lat_cycles']}] | "
                f"busy={snap['busy_pct']:.3f}% | crc32={snap['out_crc32_hex']}",
                flush=True,
            )
            if snap["run_done"]:
                break

        wall_s = timeline[-1]["elapsed_s"]
        final = timeline[-1]
        assert final["frame_count"] == args.frames
        assert final["missed_deadlines"] == 0
        assert final["uart_err_cnt"] == 0
        assert final["min_ii_cycles"] == 1500 and final["max_ii_cycles"] == 1500

        avg_busy = final["total_busy_cycles"] / final["frame_count"]
        headroom = 1500.0 - avg_busy
        ppm = ((expected_sec / wall_s) - 1.0) * 1e6

        summary = {
            "port": args.port,
            "baud": BAUD_RATE,
            "clk_sys_hz": 72_000_000,
            "golden_4800": golden_4800,
            "hw_4800": st_4800,
            "golden_10k": golden_10k,
            "hw_10k_burst": st_burst,
            "soak_10min": {
                "target_frames": args.frames,
                "expected_duration_s": expected_sec,
                "wall_elapsed_s": wall_s,
                "crystal_ppm_est": ppm,
                "avg_busy_cycles_per_frame": avg_busy,
                "idle_headroom_cycles_per_frame": headroom,
                "final": final,
                "timeline": timeline,
            },
        }
        OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
        OUT_JSON.write_text(json.dumps(summary, indent=2), encoding="utf-8")
        generate_plot(summary)
        print(
            f"[PASS] 10-MIN SOAK COMPLETE: frames={final['frame_count']:,} missed=0 "
            f"busy={final['busy_pct']:.3f}% ({avg_busy:.2f}/1500 cyc, headroom={headroom:.2f} cyc) "
            f"wall={wall_s:.3f}s ({ppm:+.1f} ppm) crc32={final['out_crc32_hex']}",
            flush=True,
        )
    finally:
        ser.close()


if __name__ == "__main__":
    main()
