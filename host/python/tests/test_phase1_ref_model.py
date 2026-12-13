"""Pytest wrapper executing the Phase 1 C++20 reference model verification suite."""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))

import verify_phase1_ref as vref


def test_phase1_smoother_exact_convergence() -> None:
    res = vref.verify_smoother()
    for case in ("1_lsb", "5_lsb", "1000_lsb", "full_scale"):
        assert res[case]["final_error_lsb"] == 0


def test_phase1_boundaries_and_rne() -> None:
    res = vref.verify_boundaries_and_rne()
    assert res["selftest"] == "PASS"


def test_phase1_48khz_snr_and_thdn() -> None:
    res = vref.verify_snr_and_thdn()
    assert res["snr_db"] >= 93.0
    assert res["thdn_db"] <= -92.0


def test_phase1_crossfader_3case() -> None:
    res = vref.verify_crossfader_3case()
    assert res["uncorrelated_max_flatness_err_db"] < 0.10
    assert abs(res["inphase_center_boost_db"] - 3.0103) < 0.05
    assert res["phase_opposed_center_max_lsb"] == 0
    for name in (
        "phase1_ref_smoother.png",
        "phase1_ref_spectrum_snr_thdn.png",
        "phase1_ref_crossfader_3case.png",
    ):
        p = vref.PLOTS_DIR / name
        assert p.exists() and p.stat().st_size > 5000
