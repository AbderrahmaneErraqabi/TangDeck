"""Hardware-in-the-loop pytest suite for Tang Nano 20K Phase 0 validation & BL616 baud ceiling discovery."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest
import serial.tools.list_ports

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from tangdeck_uart import TangDeckClient

ARTIFACT_BENCH_JSON = Path(__file__).resolve().parents[3] / "artifacts" / "phase0_hw_benchmark.json"


def _detect_tang_port() -> str | None:
    env_port = os.environ.get("TANGDECK_PORT")
    if env_port:
        return env_port
    ports = list(serial.tools.list_ports.comports())
    if not ports:
        return None
    for p in ports:
        desc = f"{p.description} {p.manufacturer} {p.hwid}".lower()
        if any(k in desc for k in ("sipeed", "bl616", "jtag", "usb-serial", "bouffalo", "cdc")):
            return p.device
    return ports[0].device


@pytest.fixture(scope="module")
def hw_client() -> TangDeckClient:
    port = _detect_tang_port()
    if not port:
        pytest.skip("No Tang Nano 20K COM port detected. Set TANGDECK_PORT=COMx or connect USB-C data cable.")
    client = TangDeckClient.open(port, baudrate=115200, timeout=0.8)
    # Resync if a prior test left the FPGA at another baud rate
    synced = False
    for probe_baud in (115200, 3000000, 2000000, 1500000, 921600):
        client.ser.baudrate = probe_baud
        try:
            client.ping()
            synced = True
            break
        except Exception:
            continue
    if synced and client.ser.baudrate != 115200:
        client.set_baud(115200, clk_hz=72_000_000)
    yield client
    try:
        client.set_baud(115200, clk_hz=72_000_000)
    except Exception:
        pass
    client.close()


def test_hw_byte_sweep_and_ping(hw_client: TangDeckClient) -> None:
    hw_client.set_baud(115200, clk_hz=72_000_000)
    hw_client.set_mode(False)
    hw_client.clear_errors()

    info = hw_client.ping()
    assert info.hw_id == b"TD \x00"
    assert info.clk_mhz in (27, 72, 96)
    assert info.framing_err_cnt == 0

    sweep = bytes(range(256))
    rx, _ = hw_client.echo_roundtrip(sweep, chunk_size=64)
    assert rx == sweep

    info_after = hw_client.ping()
    assert info_after.framing_err_cnt == 0
    assert info_after.fifo_ovf_cnt == 0


def test_hw_bl616_baud_ceiling_discovery(hw_client: TangDeckClient) -> None:
    info = hw_client.ping()
    clk_hz = info.clk_mhz * 1_000_000
    if info.clk_mhz < 72:
        pytest.skip("Config A (27 MHz) loaded; flash Config B (72 MHz) for multi-Mbps baud ceiling test.")

    hw_client.set_mode(False)
    bauds = [115200, 921600, 1500000, 2000000, 3000000, 4000000]
    results = []
    highest_passing_baud = None

    for baud in bauds:
        total_bytes = 51200 if baud <= 921600 else 131072
        try:
            res = hw_client.benchmark_baud(
                baud=baud,
                total_bytes=total_bytes,
                chunk_size=64,
                clk_hz=clk_hz,
            )
        except Exception as exc:
            results.append({"baud": baud, "passed": False, "error": str(exc)})
            # Restore FPGA to highest passing baud if possible (note: if 4M switched FPGA, caller re-flashes)
            break

        results.append(res)
        if not res["passed"]:
            break
        highest_passing_baud = baud

    soak_result = None
    if highest_passing_baud is not None:
        try:
            hw_client.ser.baudrate = highest_passing_baud
            hw_client.ping()
        except Exception:
            # Failed upper-baud candidate left FPGA at unreachable rate; reload volatile SRAM to reset to 115200
            prog_ps1 = Path(__file__).resolve().parents[3] / "scripts" / "program_sram_gowin.ps1"
            fs_path = (
                Path(__file__).resolve().parents[3]
                / "artifacts"
                / "gowin_phase0_72m"
                / "impl"
                / "pnr"
                / "tangdeck_phase0_72m.fs"
            )
            if prog_ps1.exists() and fs_path.exists():
                hw_client.close()
                subprocess.run(
                    ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(prog_ps1), "-Bitstream", str(fs_path)],
                    check=True,
                )
                hw_client.ser = type(hw_client.ser)(
                    port=hw_client.ser.port,
                    baudrate=115200,
                    timeout=hw_client.ser.timeout,
                    write_timeout=hw_client.ser.write_timeout,
                )
        soak_result = hw_client.benchmark_baud(
            baud=highest_passing_baud,
            total_bytes=262144,
            chunk_size=64,
            clk_hz=clk_hz,
        )

    ARTIFACT_BENCH_JSON.parent.mkdir(parents=True, exist_ok=True)
    ARTIFACT_BENCH_JSON.write_text(
        json.dumps(
            {
                "clk_mhz": info.clk_mhz,
                "sweep_results": results,
                "highest_passing_baud": highest_passing_baud,
                "soak_256kb": soak_result,
            },
            indent=2,
        ),
        encoding="utf-8",
    )

    assert highest_passing_baud is not None, f"All baud rates failed: {results}"
    assert soak_result is not None and soak_result["passed"], f"256 KB soak failed: {soak_result}"
