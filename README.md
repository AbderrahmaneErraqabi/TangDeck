# TangDeck — Autonomous FPGA Dual-Deck Digital DJ & Real-Time Audio DSP Console

**A bit-exact (`0-LSB`), deterministic dual-deck digital DJ controller and DSP engine running autonomously on a Sipeed Tang Nano 20K (`Gowin GW2AR-18C`) FPGA, paired with a C++20 golden reference model and a live Web View hardware console.**

[![FPGA](https://img.shields.io/badge/FPGA-GW2AR--18C%20%40%2072%20MHz-1f2937?style=flat-square)](#system-architecture) [![STA](https://img.shields.io/badge/STA%20Fmax-81.2%20MHz%20(%2B1.576%20ns)-059669?style=flat-square)](#measured-hardware-performance--silicon-verification) [![Silicon](https://img.shields.io/badge/Silicon-0--LSB%20Bit--Exact-10b981?style=flat-square)](#measured-hardware-performance--silicon-verification) [![SDRAM](https://img.shields.io/badge/SDRAM-245%20MB%2Fs%20Burst-2563eb?style=flat-square)](#measured-hardware-performance--silicon-verification) [![FFT](https://img.shields.io/badge/FFT-256--pt%20HW%20(32%20Bands)-8b5cf6?style=flat-square)](#measured-hardware-performance--silicon-verification)

![TangDeck Studio Live COM9 Hardware Console](docs/assets/tangdeck_studio_ui.png)
*Captured live against physical Tang Nano 20K silicon over `COM9 @ 3 Mbaud` (`LIVE · COM9`, `SDRAM 8MiB`, `rPLL2`, `DSP 23%`, `28 Hz` telemetry).*

---

## System Architecture

```mermaid
flowchart TB
    subgraph Host["Host PC"]
        direction LR
        UI["TangDeck Studio UI\n(Dual OLEDs, 32-Band FFT, Jog Platters)"]
        SRV["FastAPI + WebSocket Bridge\n(COM9 @ 3,000,000 baud)"]
        REF["C++20 Golden Reference\n(tangdeck_ref_cli replay-session)"]
        UI <-->|"WS 28 Hz + REST"| SRV
        SRV -->|"0-LSB Replay"| REF
    end

    subgraph FPGA["Tang Nano 20K FPGA (72.000 MHz clk_sys)"]
        direction LR
        UART["uart_rx / tx +\nuart_proto_v3"]
        EVLOG["hw_event_logger\n(1024 x 128b BSRAM)"]
        ARB["sdram_arbiter\n(4-Port RR)"]
        SDRAM[("8 MiB SDRAM\nCLKOUTP 135 deg")]
        DECKS["deck_engine_dual\n(±16% Cubic Hermite)"]
        DSP["dj_eq_filter_core ->\nmixer_core -> soft_limiter"]
        REC["mix_recorder\n(20s + CRC-32)"]
        MON["vu_meter_bank +\nfft256_spectrum"]
        CDC["async_fifo_gray\n(16 x 48b CDC)"]

        UART --> EVLOG
        UART <-->|"Port 0 DMA"| ARB
        ARB <--> SDRAM
        SDRAM -->|"Ports 1 & 2"| DECKS
        DECKS --> DSP
        DSP -->|"Q1.15"| REC -->|"Port 3"| ARB
        DSP --> MON --> UART
        DSP -->|"Q1.23"| CDC
    end

    subgraph Audio["External 24-bit I2S Audio (12.295 MHz rPLL #2)"]
        direction LR
        I2S["i2s_tx_24bit\n(BCK 3.074 MHz / LRCK 48.026 kHz)"]
        DAC["PCM5102MK 2.0 Stereo DAC\n-> Lenovo A200 Line In"]
        I2S --> DAC
    end

    SRV <-->|"CRC-16 Binary Frames"| UART
    CDC --> I2S
    I2S -.->|"2-FF pace toggle"| DECKS
```

---

## Measured Hardware Performance & Silicon Verification

Every metric below comes directly from Gowin STA reports, Verilator 5.054 co-simulation, or live `COM9` runs against physical `GW2AR-18C` silicon:

| Metric / Gate | Result | Verification Scope | Tag |
| :--- | :--- | :--- | :---: |
| **Gowin STA (`clk_sys = 72.000 MHz`)** | **`Fmax = 81.219 MHz`**, **`WNS = +1.576 ns`**, **`TNS = 0.000 ns`** | Final Milestone 3 bitstream (`76%` Logic, `52%` FF, `59%` BSRAM, `61%` DSP, `2/2` rPLL) | `[MEASURED]` |
| **DSP Real-Time Cycle Budget** | **`347 / 1,500` cycles/frame (`23.1%`)** | Dual-deck Cubic Hermite + 3-band EQ + Filter + Mixer + Limiter + VU/FFT @ `48 kHz` | `[MEASURED]` |
| **Embedded 8 MiB SDRAM Bandwidth** | **`245.00 MB/s`** Write / **`241.79 MB/s`** Read | `CLKOUTP = 135.0°` (`±22.5°` passing eye); `0` errs across `106.9M` 4-port stress words | `[MEASURED]` |
| **Autonomous 10-Min Stress Soak** | **`28,800,000` frames (`600.14 s`)**, **`0` missed deadlines** | Continuous `48.000 kHz` DSP pacing, `0` UART/CRC errors (`Phase 3C`) | `[MEASURED]` |
| **Live DJ Session `0-LSB` Silicon Proof** | **`max_abs_err = 0 LSB`**, `hw_crc32 == ref_crc32` | Verified across `564,107` musical frames, `80,763` Limiter frames, and `103,703` Studio frames | `[MEASURED]` |
| **24-bit I2S Zero-Drift DAC Pacing** | **`i2s_underrun = 0`**, **`i2s_overflow = 0`** (`pll2_lock = True`) | `rPLL #2` (`12.295 MHz` → `48.026 kHz LRCK`), `3.0 s` `audio_pace_mode=1` continuous run | `[MEASURED]` |
| **256-pt HW FFT & Live Telemetry** | `80 Hz` Bass Kill **`-22.87 dB`**, `4 kHz` ref **`0 LSB`**, **`27.88–58.83 Hz`** | `32` log bands (`0..255`) + 4-ch Peak/RMS VU streamed live over `COM9` / WebSocket | `[MEASURED]` |
| **Master Regression Suite (`13/13`)** | **13/13 PASSED (`225.46 s`)**, `0` Verilator `-Wall` warnings | C++20 CTest, 6 Verilator 5.054 suites, Studio Mock + JS, SRAM (`FlashWrites=0`), `COM9` HIL | `[SIMULATED]` + `[MEASURED]` |

### Key Silicon Validation Plots

| Embedded 8 MiB SDRAM Bandwidth | 256-pt Hardware FFT vs NumPy | Live Dual-Deck DJ Session (`0-LSB`) |
| :---: | :---: | :---: |
| ![SDRAM Bandwidth](docs/reports/plots/phase4a_sdram_bandwidth.png) | ![HW FFT Validation](docs/reports/plots/phase5_6_hw_fft_validation.png) | ![Live DJ Session](docs/reports/plots/phase4_hw_dj_session.png) |

---

## Quick Start

```powershell
# 1. Hardware-free Studio UI preview (--mock) -> http://127.0.0.1:8765
powershell -EP Bypass -File scripts\launch_tangdeck_studio.ps1 -Mock

# 2. Offline regression suite (C++20 model, 6 Verilator suites, Studio + JS)
powershell -EP Bypass -File scripts\run_all_regressions.ps1

# 3. Program volatile SRAM + launch Live Studio on COM9
powershell -EP Bypass -File scripts\launch_tangdeck_studio.ps1 -ProgramSram
```

<details>
<summary>Build Bitstream &amp; Hardware Flashing</summary>

Rebuild the Milestone 3 (`Phase 5_6`) bitstream with Gowin EDA V1.9.11.03 CLI, program volatile SRAM only, or run the full 13-gate offline + physical `COM9` regression suite:

```powershell
# Synthesize & Place-and-Route (Gowin gw_sh.exe)
powershell -ExecutionPolicy Bypass -File scripts\build_gowin.ps1 -Phase 5_6

# Volatile SRAM programming ONLY (--cable-index 5 --operation_index 2, FlashWrites=0)
powershell -ExecutionPolicy Bypass -File scripts\program_sram_gowin.ps1 `
  -Bitstream artifacts\gowin_phase5_6_72m\impl\pnr\tangdeck_phase5_6_72m.fs

# Full 13-gate regression sweep including SRAM load + live COM9 silicon HIL tests
powershell -ExecutionPolicy Bypass -File scripts\run_all_regressions.ps1 -IncludeHardware
```

> **Safety Notice:** TangDeck strictly uses **volatile SRAM programming (`--operation_index 2`)** and never writes to onboard SPI Flash.

</details>

---

## Repository Structure

```text
rtl/          - SystemVerilog RTL (I2S, UART/proto, DSP, 8 MiB SDRAM, top-level)
constraints/  - Gowin physical (.cst) & timing (.sdc) constraints
ref_model/    - C++20 bit-exact golden reference library, tests, and CLI
sim/          - Verilator 5.054 C++ testbenches, JEDEC SDRAM model, SV wrappers
host/python/  - FastAPI/WS Studio backend & UI (studio/) + pytest HIL suites
scripts/      - Gowin build, SRAM programming, Verilator, & regression runners
docs/         - Specs, hardware pinouts, Day-1 DAC guide, and phase reports
```

---

## Documentation

- **[TangDeck Final Engineering Report (Phases 0–7)](docs/reports/TANGDECK_FINAL_ENGINEERING_REPORT.md)** — Consolidated architecture, fixed-point spec, STA/resource progression, and `[MEASURED]` / `[SIMULATED]` verification matrix.
- **[PCM5102MK 2.0 I2S Hardware Wiring Guide](docs/guides/DAY1_PCM5102_SPEAKER_BRINGUP.md)** — Pin-by-pin wiring table, ground-loop isolation, 5-minute `TEST TONE` bring-up, and demo shot list.

<details>
<summary>All Phase Reports &amp; Architecture Specs</summary>

**Architecture & Hardware Specs**
- [Fixed-Point Specification](docs/architecture/fixed_point_spec.md)
- [UART Protocol v1](docs/architecture/uart_protocol_v1.md)
- [SDRAM Controller Evaluation](docs/architecture/sdram_controller_evaluation.md)
- [Varispeed Interpolation Analysis](docs/architecture/varispeed_interpolation_analysis.md)
- [Tang Nano 20K Pinout](docs/hardware/tang_nano_20k_pinout.md)
- [Board Revision Check](docs/hardware/BOARD_REVISION_CHECK.md)
- [Clocking & Extensibility](docs/hardware/CLOCKING_AND_EXTENSIBILITY.md)

**Phase Engineering Reports**
- [Phase 0 — Clocking, UART & Virtual Loopback](docs/reports/PHASE0_REPORT.md)
- [Phase 2 — Physical FPGA Stereo Mixing (`0-LSB`)](docs/reports/PHASE2_REPORT.md)
- [Phase 3A — BL616 USB-UART Streaming Ceiling Investigation](docs/reports/PHASE3A_USB_STREAMING_REPORT.md)
- [Phase 3B — 3-Band Isolator EQ & Resonant Filter](docs/reports/PHASE3B_REPORT.md)
- [Phase 3C — 72 MHz Timing Hardening & 28.8M-Frame Stress Soak](docs/reports/PHASE3C_TIMING_AND_STRESS_REPORT.md)
- [Phase 4A — 8 MiB Embedded SDRAM & `CLKOUTP` Calibration](docs/reports/PHASE4A_SDRAM_REPORT.md)
- [Phase 4 — Dual-Deck Varispeed DJ Engine & Live `0-LSB` Proof](docs/reports/PHASE4_DUAL_DECK_DJ_REPORT.md)
- [Phase 5 & 6 — 24-Bit I2S DAC, Soft-Limiter, VU & 256-pt FFT](docs/reports/PHASE5_6_I2S_DSP_FFT_REPORT.md)
- [Phase 7 — TangDeck Web View DJ Studio](docs/reports/PHASE7_WEB_STUDIO_REPORT.md)

</details>
