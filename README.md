# TangDeck — Autonomous FPGA Dual-Deck Digital DJ & Real-Time Audio DSP Console

**A bit-exact (`0-LSB`), deterministic dual-deck digital DJ controller and DSP engine running autonomously on a Sipeed Tang Nano 20K (`Gowin GW2AR-18C`) FPGA, paired with a C++20 golden reference model and a live Web View hardware console.**

![GW2AR-18C @ 72 MHz](https://img.shields.io/badge/FPGA-GW2AR--18C%20%40%2072%20MHz-1f2937?style=flat-square)
![STA Fmax 81.2 MHz](https://img.shields.io/badge/STA%20Fmax-81.2%20MHz%20(%2B1.576%20ns%20WNS)-059669?style=flat-square)
![0-LSB Silicon Verified](https://img.shields.io/badge/Silicon%20Proof-0--LSB%20Bit--Exact-10b981?style=flat-square)
![SDRAM 245 MB/s](https://img.shields.io/badge/SDRAM-245.00%20MB%2Fs%20Burst-2563eb?style=flat-square)
![256-pt HW FFT](https://img.shields.io/badge/Spectrum-256--pt%20HW%20FFT%20(32%20Bands)-8b5cf6?style=flat-square)

![TangDeck Studio Live COM9 Hardware Console](docs/assets/tangdeck_studio_ui.png)
*Captured live against physical Tang Nano 20K silicon over `COM9 @ 3 Mbaud` (`LIVE · COM9`, `SDRAM 8MiB`, `rPLL2`, `DSP 23%`, `28 Hz` telemetry).*

---

## System Architecture

```mermaid
flowchart LR
    subgraph Host["Host PC (FastAPI + Vanilla ES6 Studio | C++20 Reference)"]
        UI["Hardware Console UI\n(Dual OLED Waveforms, 32-Band FFT,\nMachined Jog Platters, Mixer)"]
        SRV["FastAPI + WS Bridge\n(COM9 @ 3,000,000 baud)"]
        REF["C++20 Golden Reference\n(tangdeck_ref_cli replay-session)"]
    end

    subgraph FPGA["Sipeed Tang Nano 20K (GW2AR-LV18QN88C8/I7 @ 72.000 MHz)"]
        UART["uart_rx / uart_tx\n+ uart_proto_v3"]
        EVLOG["hw_event_logger\n(1024 x 128b BSRAM)"]
        ARB["sdram_arbiter\n(4-Port RR + Urgency)"]
        SDRAM[("8 MiB Embedded SDRAM\nCLKOUTP = 135 deg, CL = 3")]
        DECKS["deck_engine_dual\n(±16% 4-pt Cubic Hermite,\nLoop / Cue / Seek)"]
        EQ["dj_eq_filter_core\n(3-Band LR2 + Bass Kill\n+ 64-pos 4-Q LPF/HPF)"]
        MIX["mixer_core\n(Q1.23 Equal-Power + RNE)"]
        LIM["master_soft_limiter\n(Q1.23 Soft-Knee)"]
        REC["mix_recorder\n(20s SDRAM + CRC-32)"]
        VU["vu_meter_bank\n(4-ch Peak/RMS/Clip)"]
        FFT["fft256_spectrum\n(Hann + Radix-2 DIT)"]
        CDC["async_fifo_gray\n(16 x 48b Dual-Clock)"]
    end

    subgraph Audio["rPLL #2 (12.295 MHz clk_i2s)"]
        I2S["i2s_tx_24bit\n(BCK 3.074M / LRCK 48.026k)"]
        DAC["PCM5102MK 2.0 DAC\n-> Lenovo A200 Speakers"]
    end

    UI <-->|WS 28 Hz + REST| SRV
    SRV <-->|CRC-16 Frames| UART
    SRV -->|0-LSB Verify| REF
    UART --> EVLOG
    UART <-->|Port 0 DMA| ARB
    ARB <--> SDRAM
    SDRAM -->|Ports 1 & 2| DECKS
    DECKS --> EQ --> MIX --> LIM
    LIM -->|Q1.15| REC -->|Port 3| ARB
    LIM -->|Q1.23| CDC --> I2S --> DAC
    LIM --> VU --> UART
    LIM --> FFT --> UART
    I2S -.->|2-FF pace toggle| DECKS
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

### 1. Launch TangDeck Studio (Live FPGA on `COM9`, Volatile SRAM Programming)
```powershell
powershell -ExecutionPolicy Bypass -File scripts\launch_tangdeck_studio.ps1 -ProgramSram
```
Opens **`http://127.0.0.1:8765`** after loading `tangdeck_phase5_6_72m.fs` into **volatile SRAM only** (`--cable-index 5 --operation_index 2`, `FlashWrites = 0`). Omit `-ProgramSram` if the FPGA is already loaded.

### 2. Launch Studio in Hardware-Free Preview Mode (`--mock`)
```powershell
powershell -ExecutionPolicy Bypass -File scripts\launch_tangdeck_studio.ps1 -Mock
```
Runs the full FastAPI + WebSocket console with real audio synthesis, live FFT/VU telemetry, and `tangdeck_ref_cli` `0-LSB` replay verification without an attached Tang Nano 20K (`MOCK` indicator shown in header).

### 3. Run the Unified Regression Suite (Offline & Live Hardware)
```powershell
# All 10 offline gates (C++20 golden model, 6 Verilator 5.054 RTL suites, Studio pytest + JS check)
powershell -ExecutionPolicy Bypass -File scripts\run_all_regressions.ps1

# Full 13-gate sweep including Volatile SRAM programming + physical COM9 silicon tests
powershell -ExecutionPolicy Bypass -File scripts\run_all_regressions.ps1 -IncludeHardware
```

### 4. Rebuild Bitstream & Program Volatile SRAM (Optional)
```powershell
powershell -ExecutionPolicy Bypass -File scripts\build_gowin.ps1 -Phase 5_6
powershell -ExecutionPolicy Bypass -File scripts\program_sram_gowin.ps1 -Bitstream artifacts\gowin_phase5_6_72m\impl\pnr\tangdeck_phase5_6_72m.fs
```
> **Safety Notice:** TangDeck strictly uses **volatile SRAM programming (`--operation_index 2`)** and never writes to onboard SPI Flash.

---

## Live Speaker Demo (Hardware In Transit)

All FPGA I2S clocking (`rPLL #2 = 12.295 MHz`), Gray Async CDC FIFO, `24-bit` Philips I2S transmitter (`BCK = 3.074 MHz`, `LRCK = 48.026 kHz`), `audio_pace_mode=1` zero-drift pacing, and built-in `1 kHz / 500 Hz` stereo Test Tone are verified on physical silicon (`[MEASURED]`). Physical speaker playback has **not** been tested yet because the external **`PCM5102MK 2.0` I2S DAC** and **`Lenovo A200` stereo speakers** are currently in transit.

- **Day-1 Plug-and-Play Wiring & 5-Minute Bring-Up Guide:** [docs/guides/DAY1_PCM5102_SPEAKER_BRINGUP.md](docs/guides/DAY1_PCM5102_SPEAKER_BRINGUP.md)
- **Live Speaker Demo Video:** *Placeholder — link will be added here after Day-1 DAC & speaker bring-up.*

---

## Repository Structure

```text
rtl/
  audio/          - Gray-coded async CDC FIFO & 24-bit Philips I2S transmitter
  common/         - Reset sync, UART RX/TX, sync FIFO, CRC-16/CCITT-FALSE
  dsp/            - Dual-deck Cubic Hermite varispeed, LR2 EQ + filter, mixer, soft-limiter, VU, 256-pt FFT
  mem/            - GW2AR-18 8 MiB SDRAM controller, stream FIFOs, 4-port arbiter, mix recorder
  proto/          - UART protocol v3 & 128-bit BSRAM hw_event_logger
  top/            - Tang Nano 20K top-level integrations
constraints/      - Physical (.cst) and Gowin timing (.sdc) constraints (onboard MAX98357A/MS5351 kept untouched)
ref_model/        - C++20 bit-exact golden reference library, unit tests, and tangdeck_ref_cli
sim/              - Verilator 5.054 C++ testbenches, JEDEC SDRAM behavioral model, SV wrappers
host/python/
  studio/         - FastAPI + WebSocket bridge (server.py, fpga_bridge.py) & hardware console UI (static/)
  tests/          - Pytest offline & COM9 hardware-in-the-loop verification suites
scripts/          - Gowin build, volatile SRAM programming, Verilator runners, and run_all_regressions.ps1
docs/             - Architecture specs, hardware pinout, Day-1 DAC bring-up guide, and engineering reports
```

---

## Engineering Documentation Index

- **Consolidated Final Report:** [TangDeck Final Engineering Report (Phases 0–7)](docs/reports/TANGDECK_FINAL_ENGINEERING_REPORT.md)
- **Day-1 Hardware Bring-Up:** [PCM5102MK 2.0 I2S DAC & Lenovo A200 Bring-Up Guide](docs/guides/DAY1_PCM5102_SPEAKER_BRINGUP.md)
- **Architecture Specs:** [Fixed-Point Spec](docs/architecture/fixed_point_spec.md) · [UART Protocol v1](docs/architecture/uart_protocol_v1.md) · [SDRAM Evaluation](docs/architecture/sdram_controller_evaluation.md) · [Varispeed Interpolation Analysis](docs/architecture/varispeed_interpolation_analysis.md)
- **Hardware Notes:** [Tang Nano 20K Pinout](docs/hardware/tang_nano_20k_pinout.md) · [Board Revision Check](docs/hardware/BOARD_REVISION_CHECK.md) · [Clocking & Extensibility](docs/hardware/CLOCKING_AND_EXTENSIBILITY.md)
- **Phase Reports:**
  - [Phase 0 — Clocking, UART & Virtual Loopback](docs/reports/PHASE0_REPORT.md)
  - [Phase 2 — Physical FPGA Stereo Mixing (`0-LSB`)](docs/reports/PHASE2_REPORT.md)
  - [Phase 3A — BL616 USB-UART Streaming Ceiling Investigation](docs/reports/PHASE3A_USB_STREAMING_REPORT.md)
  - [Phase 3B — 3-Band Isolator EQ & Resonant Filter](docs/reports/PHASE3B_REPORT.md)
  - [Phase 3C — 72 MHz Timing Hardening & 28.8M-Frame Stress Soak](docs/reports/PHASE3C_TIMING_AND_STRESS_REPORT.md)
  - [Phase 4A — 8 MiB Embedded SDRAM & `CLKOUTP` Calibration](docs/reports/PHASE4A_SDRAM_REPORT.md)
  - [Phase 4 — Dual-Deck Varispeed DJ Engine & Live `0-LSB` Proof](docs/reports/PHASE4_DUAL_DECK_DJ_REPORT.md)
  - [Phase 5 & 6 — 24-Bit I2S DAC, Soft-Limiter, VU & 256-pt FFT](docs/reports/PHASE5_6_I2S_DSP_FFT_REPORT.md)
  - [Phase 7 — TangDeck Web View DJ Studio](docs/reports/PHASE7_WEB_STUDIO_REPORT.md)
