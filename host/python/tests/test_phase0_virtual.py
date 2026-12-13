"""Virtual loopback pytest suite verifying host UART library, CRC, protocol, and benchmark metrics."""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from tangdeck_uart import TangDeckClient, calc_bit_ticks, crc16_ccitt, prbs31_bytes
from virtual_tangdeck import VirtualTangDeckSerial


def test_crc16_standard_vector() -> None:
    assert crc16_ccitt(b"123456789") == 0x29B1


def test_bit_ticks_72mhz_accuracy() -> None:
    expected = {
        115200: (625, 0.0),
        921600: (78, 0.1603),
        1500000: (48, 0.0),
        2000000: (36, 0.0),
        3000000: (24, 0.0),
        4000000: (18, 0.0),
    }
    for baud, (exp_ticks, exp_err) in expected.items():
        ticks, err_pct = calc_bit_ticks(72_000_000, baud)
        assert ticks == exp_ticks
        assert abs(err_pct - exp_err) < 0.001


def test_virtual_ping_and_mode_switch() -> None:
    vser = VirtualTangDeckSerial(clk_mhz=72, default_bit_ticks=625)
    client = TangDeckClient(vser, idle_gap_s=0.0)

    info = client.ping()
    assert info.hw_id == b"TD \x00"
    assert info.clk_mhz == 72
    assert info.bit_ticks == 625
    assert info.mode_cmd_only is False

    client.set_mode(True)
    assert client.ping().mode_cmd_only is True

    client.set_mode(False)
    assert client.ping().mode_cmd_only is False


def test_virtual_dynamic_baud_and_prbs31_benchmark() -> None:
    vser = VirtualTangDeckSerial(clk_mhz=72, default_bit_ticks=625)
    client = TangDeckClient(vser, idle_gap_s=0.0)

    for baud in (115200, 921600, 1500000, 2000000, 3000000, 4000000):
        res = client.benchmark_baud(baud=baud, total_bytes=16384, chunk_size=256, clk_hz=72_000_000)
        assert res["passed"] is True
        assert res["byte_errors"] == 0
        assert res["bit_errors"] == 0
        assert res["dropped_bytes"] == 0


def test_virtual_error_detection() -> None:
    vser = VirtualTangDeckSerial(clk_mhz=72, default_bit_ticks=625, inject_corrupt_every_n=500)
    client = TangDeckClient(vser, idle_gap_s=0.0)

    res = client.benchmark_baud(baud=2000000, total_bytes=2000, chunk_size=256, clk_hz=72_000_000)
    assert res["passed"] is False
    assert res["byte_errors"] == 4
    assert res["bit_errors"] == 32


def test_prbs31_determinism() -> None:
    a = prbs31_bytes(4096)
    b = prbs31_bytes(4096)
    assert a == b
    assert len(set(a)) > 200
