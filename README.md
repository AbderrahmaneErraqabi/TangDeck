# TangDeck — FPGA-Based Real-Time DJ Console

TangDeck is a dual-deck digital DJ console implemented on a single Sipeed Tang Nano 20K FPGA. It combines autonomous stereo playback, real-time fixed-point audio processing, variable-speed interpolation, hardware spectrum analysis, and an interactive web-based control interface.

The FPGA handles audio playback, memory arbitration, and deterministic DSP processing, while the host computer provides WAV track management, real-time parameter control, live telemetry display, and bit-exact digital verification.

<p align="center">
  <a href="#system-architecture"><img src="https://img.shields.io/badge/Platform-Tang%20Nano%2020K-1f2937?style=flat-square" alt="Platform: Tang Nano 20K" /></a>
  <a href="#fpga-resource-utilization"><img src="https://img.shields.io/badge/HDL-SystemVerilog-2563eb?style=flat-square" alt="HDL: SystemVerilog" /></a>
  <a href="#performance-highlights"><img src="https://img.shields.io/badge/Clock-72%20MHz-059669?style=flat-square" alt="Clock: 72 MHz" /></a>
  <a href="#verification-strategy"><img src="https://img.shields.io/badge/Verification-Bit--Exact%20Recording-10b981?style=flat-square" alt="Verification: Bit-Exact Digital Recording" /></a>
  <a href="#system-architecture"><img src="https://img.shields.io/badge/Audio-24--bit%20I2S-6366f1?style=flat-square" alt="Audio: 24-bit I2S" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-4b5563?style=flat-square" alt="License: MIT" /></a>
</p>

<p align="center">
  <a href="#overview">Overview</a> &middot;
  <a href="#key-features">Features</a> &middot;
  <a href="#system-architecture">Architecture</a> &middot;
  <a href="#performance-highlights">Performance</a> &middot;
  <a href="#fpga-resource-utilization">Resources</a> &middot;
  <a href="#verification-strategy">Verification</a> &middot;
  <a href="#engineering-challenges-and-design-decisions">Challenges</a> &middot;
  <a href="#validation-plots">Plots</a> &middot;
  <a href="#quick-start">Quick Start</a> &middot;
  <a href="#documentation">Documentation</a> &middot;
  <a href="#project-status-and-roadmap">Status</a>
</p>

---

## Overview

<p align="center">
  <a href="docs/assets/tangdeck_studio_ui.png">
    <img src="docs/assets/tangdeck_studio_ui.png" alt="TangDeck Studio running against the Tang Nano 20K over COM9" width="940" />
  </a>
</p>

<p align="center">
  <em>TangDeck Studio captured live over <code>COM9</code> at 3,000,000 baud showing active dual-deck waveforms, 32-band FPGA FFT spectrum, channel VU metering, and mixer controls.</em>
</p>

### Demonstration Status

The planned physical demonstration setup consists of:
- Sipeed Tang Nano 20K FPGA (`GW2AR-LV18QN88C8/I7`)
- `PCM5102MK 2.0` external 24-bit stereo I2S DAC
- `Lenovo A200` powered stereo speakers
- TangDeck Studio running on Windows 11

All digital subsystems (SDRAM streaming, fixed-point DSP, FFT, VU metering, I2S timing/framing, and 16-bit digital mix recording) are implemented and verified. Physical analog DAC output validation and the live speaker demonstration video are pending external hardware hookup (see the [Hardware Wiring Guide](docs/guides/DAY1_PCM5102_SPEAKER_BRINGUP.md)).

<!-- FUTURE_DEMO_VIDEO: Insert demonstration video thumbnail and external playback link here once recorded. -->

---

## Key Features

| Subsystem | Implemented Capabilities |
| :--- | :--- |
| **Audio Engine** | Autonomous dual-deck stereo playback from SDRAM, variable-speed pitch control (`±16%`, `0.84x–1.16x`), 4-point Cubic Hermite interpolation, cue points and seamless looping, equal-power and linear crossfading |
| **Audio DSP** | Three-band Linkwitz-Riley (`LR2`) isolator EQ (`250 Hz` / `2.5 kHz`), low-band Bass Kill, 64-position resonant LPF/HPF with 4 Q settings, stereo-linked Master Soft-Limiter (`-3.011 dBFS` threshold), fixed-point `Q1.15`/`Q1.23` RNE arithmetic |
| **FPGA Architecture** | 8 MiB embedded SDRAM (`2,097,152 × 32-bit`), 4-port round-robin memory arbiter with FIFO urgency preemption, time-multiplexed DSP pipeline, Gray-coded async CDC FIFO, 24-bit Philips I2S transmitter (`rPLL #2`) |
| **Monitoring and Control** | Self-contained HTML5/ES6 web DJ console, dual-layer waveform views with click-to-seek and jog scrubbing, 256-point Radix-2 DIT FFT (`32` log bands), 4-channel Peak/RMS VU metering, real-time UART + WebSocket telemetry (`~28 Hz`) |
| **Verification** | C++20 fixed-point golden reference (`tangdeck_ref`), Verilator 5.054 cycle-accurate co-simulation (`0` lint warnings), `COM9` hardware-in-the-loop tests, `1024 × 128-bit` hardware event logger, deterministic session replay |

---

## System Architecture

<p align="center">
  <a href="docs/assets/tangdeck_architecture.svg">
    <img src="docs/assets/tangdeck_architecture.svg" alt="TangDeck System Architecture Overview" width="960" />
  </a>
</p>

<details>
<summary>Detailed FPGA Architecture and Data Flow</summary>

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
        ARB["sdram_arbiter\n(4-Port RR + Urgency)"]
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
        DSP -->|"Q1.15 RNE"| REC -->|"Port 3"| ARB
        DSP --> MON --> UART
        DSP -->|"Q1.23"| CDC
    end

    subgraph Audio["External 24-bit I2S Audio (12.295 MHz rPLL #2)"]
        direction LR
        I2S["i2s_tx_24bit\n(BCK 3.074 MHz / LRCK 48.026 kHz)"]
        DAC["PCM5102MK 2.0 Stereo DAC\n-> Lenovo A200 Speakers"]
        I2S --> DAC
    end

    SRV <-->|"CRC-16 Binary Frames"| UART
    CDC --> I2S
    I2S -.->|"2-FF pace toggle"| DECKS
```

</details>

---

## Performance Highlights

| Metric | Result | Verification Method |
| :--- | :--- | :--- |
| Operating system clock (`clk_sys`) | **72.000 MHz** (`13.889 ns` period) | Hardware measurement & Gowin SDC (`rPLL #1`) |
| Post-route STA maximum frequency | **81.219 MHz** (`clk_sys`), 109.029 MHz (`clk_i2s`) | Static timing analysis (Milestone 3 final route) |
| Worst setup / hold slack (`clk_sys`) | **+1.576 ns** WNS / +0.060 ns WHS (`0.000 ns` TNS) | Static timing analysis (Milestone 3 final route) |
| DSP processing cycles per frame | **347 / 1,500 cycles** (`4.82 µs` at 72 MHz) | Hardware measurement (`dsp_perf_counters`, Milestone 3) |
| DSP real-time cycle budget utilization | **23.1%** (`1,153` cycles idle per frame) | Hardware measurement (`dsp_perf_counters`, Milestone 3) |
| SDRAM burst bandwidth (`64`-word burst) | **245.00 MB/s** write / **241.79 MB/s** read | Hardware measurement (Phase 4A BIST, `CLKOUTP = 135.0°`) |
| Digital recording verification error (`Q1.15`) | **0 LSB** max error (`hw_crc32 == ref_crc32`) | Hardware measurement (`80,763` & `103,703` frames, Milestone 3) |
| Continuous DSP stress duration (Phase 3C top) | **600.143 s** (`28,800,000` frames, `0` missed deadlines) | Hardware measurement (Phase 3C autonomous stress bitstream) |
| Master regression suite (`run_all_regressions.ps1`) | **13 / 13 gates passed** (`225.46 s` total) | RTL simulation (`10/10`) + Hardware HIL (`3/3`) |

<details>
<summary>Detailed Phase-by-Phase Test Conditions and Timing History</summary>

- **Milestone 3 Final Bitstream (`tangdeck_phase5_6_72m.fs`):** Integrates dual-deck SDRAM playback, 3-band EQ + resonant filter, mixer, soft limiter, VU meters, 256-pt FFT, mix recorder, event logger, and 24-bit I2S TX. Verified via `test_phase5_6_hw.py` (`80,763` overdriven frames, `crc=0xAA59C843`, `0 LSB` error; `3.0 s` `audio_pace_mode=1` run with `0` CDC underruns/overflows) and `test_phase7_studio.py --live-hw` (`103,703` frames, `37` events, `crc=0x096A38E9`, `0 LSB` error, `27.88 Hz` WebSocket telemetry).
- **Phase 4A SDRAM Validation (`tangdeck_phase4a_sdram_top.sv`):** `8 MiB` (`2,097,152` 32-bit words) calibrated across `CLKOUTP` phases; `135.0°` sits at the center of the `[112.5°, 157.5°]` error-free window (`±22.5°` / `±0.868 ns` margin). Zero errors across `106,909,437` transferred words during `5.0 s` 4-port concurrent stress and `2.0 s` full-chip retention soak.
- **Phase 3C 10-Minute Stress Soak (`tangdeck_phase3c_stress_top.sv`):** Executed on the Phase 3C DSP stress top (`Fmax = 82.145 MHz`, `WNS = +1.715 ns`, `[242, 254]` cycles per frame, `16.900%` busy) before SDRAM and I2S integration; processed `28,800,000` consecutive 48 kHz ticks with `0` missed deadlines and `0` UART/CRC errors.
- **Phase 4 Live Musical DJ Session (`tangdeck_phase4_top.sv`):** `564,107` frames (`11.752 s`), `47` logged hardware events, `0 LSB` error (`crc=0x919832D2`), `119.28 KiB/s` `4096 B` sector upload (`0` retries), `19.60 KiB/s` SDRAM readback.

</details>

---

## FPGA Resource Utilization

Post-place-and-route utilization on the Gowin `GW2AR-LV18QN88C8/I7` (extracted from `tangdeck_phase5_6_72m.rpt.txt`):

| Resource | Used | Available | Utilization |
| :--- | :---: | :---: | :---: |
| Logic (`11,529 LUT + 3,881 ALU + 43 SSRAM`) | 15,668 | 20,736 | **76%** |
| Flip-flops (`8,097 logic FF + 82 I/O FF, 0 latches`) | 8,179 | 15,915 | **52%** |
| Block SRAM (`4 SP, 1 SPX9, 15 SDPB, 7 pROM`) | 27 | 46 | **59%** |
| DSP resources (`2 PADD18, 7 MULT18, 1 MULT36, 9 MULTALU36`) | 14.5 | 24 | **61%** |
| PLLs (`rPLL #1` sys/SDRAM, `rPLL #2` I2S) | 2 | 2 | **100%** |

Configurable Logic Slices (`CLS`) sit at `9,105 / 10,368` (`88%`), and `14 / 66` I/O ports (`22%`) are used with onboard `MAX98357A` and `MS5351` pins left unassigned. While the audio pipeline uses only `23.1%` of its `1,500`-cycle real-time compute budget per frame, physical utilization (`76%` logic, `88%` CLS, `100%` rPLLs) constrains routing and clock-resource headroom—unused compute cycles do not automatically guarantee physical placement or timing closure for arbitrary new hardware blocks.

---

## Verification Strategy

TangDeck treats bit-exact verification as a core architectural requirement rather than an afterthought:

1. **C++20 Golden Reference (`tangdeck_ref`):** Implements exact fixed-point `Q1.15` / `Q1.23` / `Q10.38` arithmetic, Round-to-Nearest-Even (RNE) rounding, error-feedback noise shaping, and saturation behavior compiled under Clang `-Wall -Wextra -Wpedantic -Werror`.
2. **SystemVerilog RTL Implementation:** Mirrors every pipeline stage and parameter smoother schedule in hardware (`27` modules, `0` Verilator `-Wall` lint warnings).
3. **Verilator Co-Simulation:** Six automated Verilator 5.054 testbenches drive RTL and `tangdeck_ref` with identical inputs and assert `0 LSB` error across mixer, EQ/filter, SDRAM arbiter, full DJ engine, and I2S/limiter/VU/FFT suites.
4. **Gowin Synthesis & Static Timing Analysis:** Closes `clk_sys` (`72.000 MHz`) and `clk_i2s` (`12.295 MHz`) with positive setup/hold slack (`0.000 ns` TNS).
5. **Hardware-in-the-Loop Testing (`COM9`):** Python `pytest` suites upload deterministic WAV stimuli, verify SDRAM `CRC-32`, exercise DSP/limiter/FFT controls, and benchmark throughput.
6. **Hardware Event Logging & SDRAM Recording:** `hw_event_logger` timestamps every control change in `clk_sys` at its exact sample frame index (`1024 × 128-bit` BSRAM) while `mix_recorder` writes the processed stereo stream to SDRAM.
7. **Deterministic Session Replay:** After recording stops, the host downloads the recorded WAV, initial track snapshots, and hardware event trace, then invokes `tangdeck_ref_cli replay-session`.
8. **Sample-by-Sample & CRC-32 Comparison:** Every stereo sample in the FPGA recording is compared against the C++20 replay output (`max_abs_err == 0` and identical IEEE `CRC-32`).

| Verification Path / Scope | Sample Format | Exactness Verified | Scope & Notes |
| :--- | :---: | :---: | :--- |
| SDRAM mix recording (`mix_recorder`) | 16-bit `Q1.15` | **0 LSB** (`[MEASURED]` & `[SIMULATED]`) | Verified on hardware (`80,763` & `103,703` frames) and Verilator |
| Philips I2S serial frame (`i2s_tx_24bit`) | 24-bit `Q1.23` | **0 LSB** (`[SIMULATED]`) | Bit-exact `575`-frame capture in Verilator; physical analog DAC output pending |
| Hardware 256-pt FFT (`fft256_spectrum`) | `32` log bands | **0–1 LSB** (`[MEASURED]` & `[SIMULATED]`) | Validated against `numpy.fft`; `4 kHz` band matched `221 == 221` on hardware |
| Synchronized I2S pacing (`audio_pace_mode=1`) | `~48.026 kHz` | `0` FIFO underruns / overflows (`[MEASURED]`) | Measured across `3.0 s` hardware run & `2.0 s` live Studio session (vs `48.000 kHz` nominal `audio_pace_mode=0`) |

> **What "0 LSB error" means:** Every 16-bit PCM integer value (`-32768..+32767`) produced by the FPGA recording pipeline matches the C++20 reference output without a single bit of difference (`max_abs_err = 0`) across hundreds of thousands of live-controlled stereo frames.
>
> **Compute time vs. audio latency:** DSP pipeline compute time is `347` cycles (`4.82 µs` at `72 MHz`). Complete end-to-end audio latency additionally includes the 16-entry async CDC FIFO buffering, one `20.8 µs` I2S frame period, and the external `PCM5102A` interpolation filter delay (not yet measured acoustically).

---

## Engineering Challenges and Design Decisions

| Challenge | Engineering Decision | Verified Outcome |
| :--- | :--- | :--- |
| **USB-UART throughput ceiling (`~25 KiB/s`)** | Empirical sweeps showed the BL616 USB-UART path stalls for `~136 ms` periodically above `~25 KiB/s`, making live PC-to-FPGA 48 kHz streaming (`192 KiB/s`) infeasible. Moved track storage and playback autonomously onto the 8 MiB SDRAM with dedicated I2S output. | Offline WAV upload reaches `118.8 KiB/s` (`0` retries), UART carries only `~28 Hz` telemetry and controls, and SDRAM sustains `245.00 MB/s` burst writes. |
| **72 MHz FPGA timing closure** | Early builds failed or barely passed `72 MHz` (`+0.116 ns` mixer, `+0.224 ns` EQ/filter) due to SSRAM shift-register inference and unpipelined multiplier inputs. Replaced inferred SSRAM delays with registered stages, split MAC pipelines, and registered `param_smoother` deltas. | Closed Milestone 3 timing at `81.219 MHz` `Fmax` (`+1.576 ns` WNS, `+0.060 ns` WHS, `0.000 ns` TNS). |
| **Limited DSP slices (`24` available)** | Direct per-deck/per-band multipliers would exhaust `GW2AR-18C` DSP blocks. Time-multiplexed Cubic Hermite interpolation (`1` `MULTALU36X18` shared across A/B) and biquad EQ/filter states (`1` `MULT36X36` + BSRAM state RAM). | Entire dual-deck engine, EQ/filter, mixer, limiter, VU, and FFT fit in `14.5 / 24` DSPs (`61%`) and `347 / 1,500` cycles (`23.1%`). |
| **Independent audio clock domains** | `clk_sys` (`72.000 MHz`) divides evenly to `48.000 kHz`, whereas `rPLL #2` (`12.295 MHz`) produces `48.026 kHz` `LRCK` (`+26 frames/s` offset). Added a `16 × 48-bit` Gray-coded async CDC FIFO plus 2-FF `frame_consumed` pacing feedback (`audio_pace_mode=1`). | Measured `0` FIFO underruns and `0` overflows across `3.0 s` continuous hardware runs and `2.0 s` Studio sessions. |
| **Fixed-point rounding & limit cycles** | Truncation in recursive IIR filters causes DC bias and audible limit cycles. Standardized on `Q10.38` biquad accumulators with 1st-order error-feedback noise shaping and Round-to-Nearest-Even (RNE) down to `Q1.23` / `Q1.15`. | `0 LSB` zero-input impulse tail, `93.587 dB` flat SNR in reference checks, and `0 LSB` RTL/hardware agreement. |
| **Non-deterministic USB control jitter** | Host `±17 ms` USB polling jitter prevented reproducing live interactive sessions bit-for-bit from host timestamps alone. Added a `1024 × 128-bit` BSRAM `hw_event_logger` stamping every control mutation inside `clk_sys`. | Achieved `0 LSB` error and exact `CRC-32` equality across `564,107`-frame musical and `103,703`-frame Web Studio live sessions. |

---

## Validation Plots

<table>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/reports/plots/phase4a_sdram_bandwidth.png">
        <img src="docs/reports/plots/phase4a_sdram_bandwidth.png" alt="GW2AR-18 8 MiB SDRAM Sustained Bandwidth" />
      </a>
      <p><strong>1. Embedded SDRAM Bandwidth (Phase 4A, Hardware):</strong> Swept <code>64</code>-word bursts, mixed 50/50 R/W, and random single-word accesses across the 8 MiB SDRAM at 72 MHz (<code>CLKOUTP=135°</code>). Burst throughput reached <strong>245.00 MB/s write</strong> and <strong>241.79 MB/s read</strong>—over 375&times; the <code>0.638 MB/s</code> required for dual-deck playback plus stereo recording.</p>
    </td>
    <td width="50%" valign="top">
      <a href="docs/reports/plots/phase5_6_hw_fft_validation.png">
        <img src="docs/reports/plots/phase5_6_hw_fft_validation.png" alt="Hardware 256-Point FFT vs NumPy Validation" />
      </a>
      <p><strong>2. Hardware 256-Point FFT vs. NumPy (Milestone 3, Hardware):</strong> Compared the FPGA's 32-band Radix-2 FFT against host <code>numpy.fft</code> using dual-tone stimuli and live Bass Kill. Engaging Bass Kill attenuated the 80 Hz band by <strong>-22.87 dB</strong> while the 4 kHz band matched the NumPy reference (<code>221 == 221</code>), confirming accurate hardware spectral telemetry.</p>
    </td>
  </tr>
  <tr>
    <td colspan="2" valign="top">
      <a href="docs/reports/plots/phase4_hw_dj_session.png">
        <img src="docs/reports/plots/phase4_hw_dj_session.png" alt="Live Dual-Deck FPGA DJ Session 0-LSB Verification" />
      </a>
      <p><strong>3. Live Dual-Deck DJ Session Verification (Phase 4, Hardware):</strong> Recorded an <code>11.75 s</code> (<code>564,107</code>-frame) interactive mix exercising varispeed beatmatching, Bass Kill swaps, resonant LPF/HPF sweeps, a 0.5 s loop, and crossfading alongside <code>47</code> hardware-logged events. Offline C++20 replay matched the FPGA SDRAM capture with <strong>0 LSB maximum error</strong> and identical <code>CRC-32</code> (<code>0x919832D2</code>).</p>
    </td>
  </tr>
</table>

---

## Quick Start

> **Environment Note:** The commands below reflect the validated Windows 11 development setup (Python `3.14.7`, Node.js, MSYS2 UCRT64 Verilator `5.054`, LLVM Clang + Ninja, Gowin EDA `V1.9.11.03`). They have not yet been independently tested on a fresh OS install.

### Prerequisites (Clone & Python Environment)

```powershell
git clone https://github.com/AbderrahmaneErraqabi/TangDeck.git
cd TangDeck

python -m venv host\python\.venv
host\python\.venv\Scripts\python.exe -m pip install --upgrade pip
host\python\.venv\Scripts\pip.exe install -r host\python\requirements.txt
```

### A. Hardware-Free Studio Preview (Software Mock Mode)

No FPGA board or EDA tools required. Runs the FastAPI + WebSocket backend in `--mock` mode (software-synthesized stems, simulated telemetry, and `tangdeck_ref_cli` verification if built):

```powershell
powershell -EP Bypass -File scripts\launch_tangdeck_studio.ps1 -Mock
```
Open **`http://127.0.0.1:8765`** in Chromium/Edge/Firefox (`MOCK` status appears in the header).

### B. Offline Simulation and Verification

Requires **Visual Studio Build Tools + LLVM Clang + Ninja** (for `ref_model`), **MSYS2 UCRT64 (`verilator` 5.054 + `g++`)**, and **Node.js** (for frontend `--check`):

```powershell
# Runs all 10 offline gates: C++20 golden model, 6 Verilator suites, Studio pytest, JS syntax
powershell -EP Bypass -File scripts\run_all_regressions.ps1
```

### C. Physical FPGA Execution (Sipeed Tang Nano 20K)

Requires **Gowin EDA Education V1.9.11.03** (`gw_sh.exe`, `programmer_cli.exe`), Tang Nano 20K connected over USB (`COM9` UART bridge + JTAG `--cable-index 5`; adjust `-Port` if Windows assigns a different COM port):

```powershell
# 1. Build Milestone 3 bitstream (outputs to artifacts/gowin_phase5_6_72m/)
powershell -EP Bypass -File scripts\build_gowin.ps1 -Phase 5_6

# 2. Program volatile SRAM only (--operation_index 2, FlashWrites=0) and launch Live Studio
powershell -EP Bypass -File scripts\launch_tangdeck_studio.ps1 -ProgramSram -Port COM9

# 3. Optional: Run full 13-gate offline + physical COM9 hardware regression suite
powershell -EP Bypass -File scripts\run_all_regressions.ps1 -IncludeHardware -Port COM9
```

> **Flash Safety Policy:** All TangDeck programming scripts enforce **volatile SRAM loading (`--operation_index 2`)** and block SPI Flash write/erase operations.

---

## Repository Structure

```text
rtl/          - SystemVerilog RTL (audio I2S/CDC, DSP pipeline, SDRAM arbiter, UART/proto, top)
constraints/  - Gowin physical (.cst) and timing (.sdc) constraints
ref_model/    - C++20 bit-exact golden reference library, Catch/CTest suite, and CLI
sim/          - Verilator 5.054 C++ testbenches, behavioral SDRAM model, SV wrappers
host/python/  - FastAPI/WS Studio backend & UI (studio/), requirements.txt, pytest HIL suites
scripts/      - Gowin build, volatile SRAM programming, Verilator, & regression runners
docs/         - Architecture specs, SVG/screenshot assets, wiring guide, and phase reports
```

---

## Documentation

- **[TangDeck Final Engineering Report (Phases 0–7)](docs/reports/TANGDECK_FINAL_ENGINEERING_REPORT.md)** — Consolidated architecture, fixed-point specification, timing/resource progression, and verification matrix.
- **[PCM5102MK 2.0 I2S Hardware Wiring Guide](docs/guides/DAY1_PCM5102_SPEAKER_BRINGUP.md)** — Pin-by-pin DAC wiring table, ground-loop isolation, 5-minute `TEST TONE` bring-up, and demo shot list.

<details>
<summary>All Phase Reports and Architecture Specifications</summary>

**Architecture & Hardware Notes**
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
- [Phase 4 — Dual-Deck Varispeed DJ Engine & Live `0-LSB` Verification](docs/reports/PHASE4_DUAL_DECK_DJ_REPORT.md)
- [Phase 5 & 6 — 24-Bit I2S DAC, Soft-Limiter, VU & 256-pt FFT](docs/reports/PHASE5_6_I2S_DSP_FFT_REPORT.md)
- [Phase 7 — TangDeck Web View DJ Studio](docs/reports/PHASE7_WEB_STUDIO_REPORT.md)
- [Security Audit — OSS CAD Suite Quarantine Record](docs/reports/SECURITY_AUDIT_OSS_CAD.md)

</details>

---

## Project Status and Roadmap

**Implemented (V1 Feature-Complete)**
- Autonomous dual-deck SDRAM playback (`±16%` Cubic Hermite varispeed, cue, loop)
- Fixed-point DSP pipeline (3-band LR2 isolator EQ, Bass Kill, 4-Q LPF/HPF, equal-power mixer, soft limiter)
- Embedded 8 MiB SDRAM controller and 4-port arbiter
- Hardware 256-point FFT (`32` bands) and 4-channel Peak/RMS VU metering
- Web-based hardware console (`TangDeck Studio`) over `COM9` UART and WebSockets
- Bit-exact digital verification pipeline (C++20 reference, Verilator co-simulation, 128-bit event logger, `0-LSB` recording replay)
- 24-bit Philips I2S transmitter (`rPLL #2` + Gray async CDC FIFO + synchronized `audio_pace_mode=1`)

**Pending Physical Validation**
- `PCM5102MK 2.0` DAC physical wiring and bring-up
- Analog stereo output verification on `Lenovo A200` speakers
- Extended end-to-end physical audio playback test
- Live demonstration video recording

**Potential Future Extensions (Optional)**
- Direct microSD WAV track loading on the Tang Nano 20K
- Additional time-domain DJ effects (delay / echo)
- Physical MIDI controller mapping in TangDeck Studio

---

## License and Author

Released under the [MIT License](LICENSE) &copy; 2026 **Abderrahmane Er-Raqabi** ([github.com/AbderrahmaneErraqabi/TangDeck](https://github.com/AbderrahmaneErraqabi/TangDeck)).
