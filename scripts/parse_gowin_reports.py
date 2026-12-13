"""Parse Gowin EDA PnR resource (*.rpt.txt) and STA timing (*.tr) reports."""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path


def parse_impl(impl_dir: Path) -> dict:
    pnr_dir = impl_dir / "pnr"
    rpt_files = sorted(pnr_dir.glob("*.rpt.txt")) if pnr_dir.exists() else []
    tr_files = sorted(pnr_dir.glob("*.tr")) if pnr_dir.exists() else []
    fs_files = sorted(str(p) for p in pnr_dir.glob("*.fs")) if pnr_dir.exists() else []

    rpt_txt = "\n".join(p.read_text(encoding="utf-8", errors="replace") for p in rpt_files)
    tr_txt = "\n".join(p.read_text(encoding="utf-8", errors="replace") for p in tr_files)
    if "Note:Core Timing Report" in tr_txt:
        tr_txt = tr_txt.split("Note:Core Timing Report", 1)[1]

    # Utilization from *.rpt.txt
    util: dict[str, str | None] = {
        "logic_total": None,
        "lut": None,
        "alu": None,
        "reg_total": None,
        "bsram": None,
        "dsp": None,
        "rpll": None,
    }

    m_logic = re.search(r"^\s*Logic\s*\|\s*([0-9]+/[0-9]+)", rpt_txt, re.M)
    if m_logic:
        util["logic_total"] = m_logic.group(1)

    m_lut_alu = re.search(r"--LUT,ALU,ROM16\s*\|\s*[0-9]+\(([0-9]+)\s*LUT,\s*([0-9]+)\s*ALU", rpt_txt)
    if m_lut_alu:
        util["lut"] = m_lut_alu.group(1)
        util["alu"] = m_lut_alu.group(2)

    m_reg = re.search(r"^\s*Register\s*\|\s*([0-9]+/[0-9]+)", rpt_txt, re.M)
    if m_reg:
        util["reg_total"] = m_reg.group(1)

    m_bsram = re.search(r"^\s*BSRAM\s*\|\s*([0-9]+/[0-9]+)", rpt_txt, re.M)
    if m_bsram:
        util["bsram"] = m_bsram.group(1)

    m_dsp = re.search(r"^\s*DSP\s*\|\s*([0-9]+/[0-9]+)", rpt_txt, re.M)
    if m_dsp:
        util["dsp"] = m_dsp.group(1)
    else:
        dsp_rows = re.findall(r"--(MULT\w+|ALU54\w+)\s*\|\s*([0-9]+)", rpt_txt)
        if dsp_rows:
            util["dsp"] = ", ".join(f"{name}={cnt}" for name, cnt in dsp_rows)

    m_pll = re.search(r"^\s*rPLL\s*\|\s*([0-9]+/[0-9]+)", rpt_txt, re.M)
    if m_pll:
        util["rpll"] = m_pll.group(1)

    # Max Frequency Summary from *.tr
    fmax_list = []
    sec_fmax = re.search(r"2\.3 Max Frequency Summary(.*?)2\.4 Total Negative Slack Summary", tr_txt, re.S)
    if sec_fmax:
        for m in re.finditer(
            r"^\s*\d+\s+(\S+)\s+([0-9.]+)\(MHz\)\s+([0-9.]+)\(MHz\)\s+(\d+)",
            sec_fmax.group(1),
            re.M,
        ):
            fmax_list.append(
                {
                    "clock": m.group(1),
                    "constraint_mhz": float(m.group(2)),
                    "actual_fmax_mhz": float(m.group(3)),
                    "levels": int(m.group(4)),
                }
            )

    # TNS Summary from *.tr
    tns_list = []
    sec_tns = re.search(r"2\.4 Total Negative Slack Summary(.*?)3\. Timing Details", tr_txt, re.S)
    if sec_tns:
        for m in re.finditer(
            r"^\s*(\S+)\s+(setup|hold|recovery|removal)\s+(-?[0-9.]+)\s+(\d+)",
            sec_tns.group(1),
            re.M,
        ):
            tns_list.append(
                {
                    "clock": m.group(1),
                    "type": m.group(2),
                    "tns_ns": float(m.group(3)),
                    "violated_endpoints": int(m.group(4)),
                }
            )

    # Worst Setup Slack (WNS) from 3.1.1 Setup Paths Table
    wns_ns = None
    sec_setup = re.search(r"3\.1\.1 Setup Paths Table(.*?)(?:3\.1\.2|3\.2)", tr_txt, re.S)
    if sec_setup:
        m_wns = re.search(r"^\s*1\s+(-?[0-9.]+)\s+\S+", sec_setup.group(1), re.M)
        if m_wns:
            wns_ns = float(m_wns.group(1))

    # Worst Hold Slack (WHS) from 3.1.2 Hold Paths Table
    whs_ns = None
    sec_hold = re.search(r"3\.1\.2 Hold Paths Table(.*?)(?:3\.1\.3|3\.2)", tr_txt, re.S)
    if sec_hold:
        m_whs = re.search(r"^\s*1\s+(-?[0-9.]+)\s+\S+", sec_hold.group(1), re.M)
        if m_whs:
            whs_ns = float(m_whs.group(1))

    return {
        "impl_dir": str(impl_dir),
        "bitstreams": fs_files,
        "utilization": util,
        "fmax_summary": fmax_list,
        "wns_ns": wns_ns,
        "whs_ns": whs_ns,
        "tns_summary": tns_list,
    }


def main() -> None:
    if len(sys.argv) < 2:
        print("Usage: parse_gowin_reports.py <impl_dir>", file=sys.stderr)
        sys.exit(2)
    impl_dir = Path(sys.argv[1]).resolve()
    print(json.dumps(parse_impl(impl_dir), indent=2))


if __name__ == "__main__":
    main()
