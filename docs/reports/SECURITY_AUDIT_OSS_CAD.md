# Security Audit: OSS CAD Suite (`tools\oss-cad-suite`)

**Audit Date:** 2026-12-12  
**Status:** **SECURITY HOLD ACTIVE** — Quarantined file NOT restored; zero Defender exclusions added; zero binaries inside `tools\oss-cad-suite\` executed during/after audit.

---

## 1. Exact Download URL & Origin
- **URL:** `https://github.com/YosysHQ/oss-cad-suite-build/releases/download/2026-12-12/oss-cad-suite-windows-x64-20261212.tgz`
- **Method:** Downloaded via `C:\Windows\system32\curl.exe -L --create-dirs` into `artifacts\downloads\oss-cad-suite-windows-x64-20261212.tgz` (`562.1 MiB` / `589,423,211` bytes transferred over HTTPS) and extracted via `C:\Windows\system32\tar.exe -xzf` into `tools\`.

---

## 2. Installed Release Version & Archive Identity
- **`tools\oss-cad-suite\VERSION` (plain text):** `20261212`
- **GitHub Release Tag:** `2026-12-12` (`https://github.com/YosysHQ/oss-cad-suite-build/releases/tag/2026-12-12`)
- **Published Timestamp:** `2026-12-12T15:48:36Z` (Windows asset updated `2026-12-12T16:22:56Z`)
- **Asset Filename:** `oss-cad-suite-windows-x64-20261212.tgz` (`589,423,211` bytes)

---

## 3. Local Archive & Binary Presence / SHA-256 Check
- Checked `artifacts\downloads\`, `%TEMP%`, and `C:\Users\abder\Downloads\`: **no `.tgz`, `.exe`, or `.zip` OSS CAD Suite archive remains** (the `.tgz` was deleted immediately after `tar.exe` extraction in Phase 0).
- Local archive `SHA-256` therefore **cannot be computed locally** without re-downloading (not performed under the security hold).
- Checked target binary paths on disk:
  - `tools\oss-cad-suite\bin\openFPGALoader.exe`: **ABSENT** (quarantined by Windows Defender)
  - `tools\oss-cad-suite\openFPGALoader.exe`: **ABSENT**

---

## 4. Official GitHub Releases API Digest
Queried `https://api.github.com/repos/YosysHQ/oss-cad-suite-build/releases/tags/2026-12-12` (read-only `Invoke-RestMethod`):
- **Asset Name:** `oss-cad-suite-windows-x64-20261212.tgz`
- **Asset Size:** `589423211` bytes (matches the `562.1 MiB` curl transfer)
- **Official GitHub `digest`:** `sha256:8c01a9b3c3fd6b978ebfc29d7e6267afef8313524f2b5fd463ba3b70ff6ef012`
- **Comparison Verdict:** Local archive no longer exists on disk, so an exact local-vs-API SHA-256 match cannot be verified after the fact; size (`589,423,211 B` / `562.1 MiB`) and upstream release timestamp/tag match the official `YosysHQ/oss-cad-suite-build` `2026-12-12` release.

---

## 5. Windows Defender Threat & Detection Records (`Get-MpThreat` / `Get-MpThreatDetection`)
- **ThreatName:** `Trojan:Win32/Bearfoos.A!ml` (`!ml` denotes Defender cloud/local machine-learning heuristic classification)
- **ThreatID:** `2147731250`
- **SeverityID:** `5` (Severe) | **CategoryID:** `8` (Trojan)
- **IsActive:** `False` | **DidThreatExecute:** `False`
- **DetectionID:** `{AA62263C-9DB5-4749-8E67-3EE528CB98D6}`
- **CleaningActionID:** `2` (Quarantine) | **ActionSuccess:** `True`
- **InitialDetectionTime:** `2026-12-12 7:37:05 PM` (local)
- **LastThreatStatusChangeTime:** `2026-12-12 7:37:44 PM` (local)
- **ProcessName:** `C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`
- **Resources:** `{file:_C:\Users\abder\Personal projects\TangDeck\tools\oss-cad-suite\bin\openFPGALoader.exe}`

---

## 6. Phase 0 Execution History of `tools\oss-cad-suite\` Binaries
From Phase 0 execution records and logs (`artifacts\logs\sim_phase0.log`, `artifacts\build_config*\*.log`):
- **`openFPGALoader.exe` WAS previously executed 4 times** during Phase 0, all in read-only inspection/detection modes (before Defender quarantined it at `7:37:05 PM`):
  1. `openFPGALoader.exe --version` -> `openFPGALoader v1.2.0`
  2. `openFPGALoader.exe --list-boards` (filtered for `tangnano20k`)
  3. `openFPGALoader.exe --help`
  4. `scripts\program_sram.ps1 -DetectOnly` -> `openFPGALoader.exe -b tangnano20k --detect` (exited `1`: `unable to open ftdi device: -3 (device not found)`)
  - It was **never** executed with a bitstream or flash flag (`-f` / `--write-flash` / `-m`).
- **Other `tools\oss-cad-suite\` binaries executed during Phase 0:**
  - `bin\iverilog.exe` (`-g2012 -Wall`) and `bin\vvp.exe` (`artifacts\sim\tb_phase0_uart.vvp`)
  - `bin\verilator_bin.exe` (`--lint-only -Wall`)
  - `bin\yosys.exe` (`synth_gowin -family gw2a -no-rw-check`)
  - `bin\nextpnr-himbaechel.exe` (`--device GW2AR-LV18QN88C8/I7`)
  - `lib\python3.exe` (`bin\gowin_pack-script.py -d GW2A-18C`)
- **Post-Hold Compliance:** Zero binaries inside `tools\oss-cad-suite\` have been executed since the security hold began. Note that `Get-MpThreat` reported `DidThreatExecute : False` specifically for the quarantined `Bearfoos.A!ml` detection event.

---

## 7. Official Windows Alternatives & USB Driver Implications
1. **Recommended Official Toolchain (Signed Vendor Installers):**
   - **Gowin EDA Education Edition** (`gw_sh.exe` CLI synthesis/PnR/STA + GUI IDE, free license-free Education edition for GW2AR-18) paired with **Gowin Programmer** (`programmer_cli.exe` / GUI) for volatile SRAM programming (`Access Mode: SRAM Program`, never SPI Flash). Project build script `scripts/build_phase0_gowin.tcl` is already prepared.
   - **Standalone HDL Simulator (if OSS CAD Suite is removed):** Standalone Icarus Verilog for Windows or Gowin-compatible simulation (`Verilator` / `ModelSim` / `Questa` if installed separately) from signed/verified distributions rather than the nightly `oss-cad-suite` bundle.
2. **USB Driver Differences (`FTDIBUS` vs. `WinUSB`):**
   - **Gowin Programmer (`FTDIBUS` / `FTD2XX`):** Uses the standard signed FTDI `FTDIBUS` (`ftd2xx.dll`) driver on the Tang Nano 20K BL616 JTAG interface (Interface 0), while the BL616 USB-UART bridge enumerates as a standard Windows CDC/VCP COM port on Interface 1. Both interfaces work concurrently out of the box without Zadig driver replacement.
   - **`openFPGALoader` (`WinUSB` via `libusb`/`libftdi1`):** On Windows, `openFPGALoader` requires replacing the Interface 0 driver with `WinUSB` (e.g., via Zadig). Installing `WinUSB` on Interface 0 prevents Gowin Programmer (`ftd2xx.dll`) from seeing the JTAG interface until the driver is reverted back to `FTDIBUS` in Device Manager.
3. **Recommended Cleanup:** Remove `tools\oss-cad-suite\` entirely once Gowin EDA Education Edition is installed, and run a full Windows Defender scan as an extra precaution.
