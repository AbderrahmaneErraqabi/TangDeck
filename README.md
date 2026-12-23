# TangDeck — FPGA-Based Real-Time DJ Console

TangDeck is a real-time, dual-deck DJ console built on a single **Sipeed Tang Nano 20K FPGA**. The FPGA independently handles stereo playback, audio processing, mixing, and spectrum analysis, while a web-based interface provides interactive control and live monitoring.

<p align="center">
  <img src="https://img.shields.io/badge/FPGA-Tang%20Nano%2020K-1f2937?style=flat-square" />
  <img src="https://img.shields.io/badge/HDL-SystemVerilog-2563eb?style=flat-square" />
  <img src="https://img.shields.io/badge/Clock-72%20MHz-059669?style=flat-square" />
  <img src="https://img.shields.io/badge/Audio-24--bit%20I2S-6366f1?style=flat-square" />
  <img src="https://img.shields.io/badge/Verification-0%20LSB-10b981?style=flat-square" />
  <img src="https://img.shields.io/badge/License-MIT-4b5563?style=flat-square" />
</p>

## Live Hardware Demo

<p align="center">
  <a href="https://drive.google.com/file/d/14LMm_8F2uDNH51M7WsPcP0tNUf6b4cWG/view?usp=sharing">
    <img src="docs/assets/tangdeck_studio_ui.png" alt="TangDeck Studio — Live FPGA Hardware Demonstration" width="960" />
  </a>
</p>

<p align="center">
  <a href="https://drive.google.com/file/d/14LMm_8F2uDNH51M7WsPcP0tNUf6b4cWG/view?usp=sharing">
    <img src="https://img.shields.io/badge/▶%20Watch%20Live%20Demo-2563eb?style=for-the-badge" alt="Watch Live Demo" />
  </a>
</p>

<p align="center">
  <strong>Feel So Close → Summer</strong><br>
  <em>Live transition processed entirely on the FPGA.</em>
</p>

**Hardware:** Tang Nano 20K · PCM5102MK 2.0 Stereo DAC · Lenovo A200 Speakers

---

## Key Features

| Subsystem | Implemented Capabilities |
| :--- | :--- |
| Audio Engine | Autonomous dual-deck stereo playback from SDRAM, ±16% varispeed (`0.84x–1.16x`) with 4-point Cubic Hermite interpolation, cue points, seamless looping, equal-power and linear crossfading |
| Audio DSP | 3-band Linkwitz-Riley (LR2) isolator EQ (`250 Hz` / `2.5 kHz`), low-band Bass Kill, 64-position resonant LPF/HPF with 4 Q settings, stereo-linked Master Soft-Limiter, fixed-point Q1.15/Q1.23 RNE math |
| FPGA Architecture | 8 MiB embedded SDRAM, 4-port round-robin arbiter with urgency preemption, time-multiplexed DSP pipeline, Gray-coded async CDC FIFO, 24-bit Philips I2S transmitter (`rPLL #2`) |
| Control & Monitoring | Self-contained HTML5/ES6 web DJ console, dual-layer waveforms with click-to-seek and jog scrubbing, 256-point Radix-2 DIT FFT (32 log bands), 4-channel Peak/RMS VU metering, ~28 Hz UART/WebSocket telemetry |
| Verification | C++20 golden reference model (`tangdeck_ref`), Verilator 5.054 co-simulation (0 lint warnings), COM9 hardware-in-the-loop tests, 128-bit hardware event logger, deterministic session replay |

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
| Operating system clock (`clk_sys`) | **72.000 MHz** (13.889 ns period) | Hardware measurement & Gowin SDC (`rPLL #1`) |
| Post-route STA maximum frequency | **81.219 MHz** (`clk_sys`), 109.029 MHz (`clk_i2s`) | Static timing analysis (Milestone 3 final route) |
| Worst setup / hold slack (`clk_sys`) | **+1.576 ns** WNS / +0.060 ns WHS (0.000 ns TNS) | Static timing analysis (Milestone 3 final route) |
| DSP compute latency & cycle budget | **347 / 1,500 cycles** (4.82 µs, **23.1%**) | Hardware measurement (`dsp_perf_counters`, Milestone 3) |
| SDRAM burst bandwidth (64-word burst) | **245.00 MB/s** write / **241.79 MB/s** read | Hardware measurement (Phase 4A BIST, `CLKOUTP = 135.0°`) |
| Digital recording error (`16-bit Q1.15`) | **0 LSB** max error (`hw_crc32 == ref_crc32`) | Hardware measurement (80,763 & 103,703 frames, Milestone 3) |
| Continuous DSP stress duration (Phase 3C top) | **600.143 s** (28,800,000 frames, 0 missed ticks) | Hardware measurement (Phase 3C autonomous stress bitstream) |
| Master regression suite (`run_all_regressions.ps1`) | **13 / 13 gates passed** (225.46 s total) | RTL simulation (10/10) + Hardware HIL (3/3) |

<details>
<summary>FPGA Resource Utilization (GW2AR-LV18QN88C8/I7)</summary>

Post-place-and-route utilization from the Milestone 3 Gowin implementation report (`tangdeck_phase5_6_72m.rpt.txt`):

| Resource | Used | Available | Utilization |
| :--- | :---: | :---: | :---: |
| Logic (11,529 LUT + 3,881 ALU + 43 SSRAM) | 15,668 | 20,736 | **76%** |
| Flip-flops (8,097 logic FF + 82 I/O FF, 0 latches) | 8,179 | 15,915 | **52%** |
| Block SRAM (4 SP, 1 SPX9, 15 SDPB, 7 pROM) | 27 | 46 | **59%** |
| DSP resources (2 PADD18, 7 MULT18, 1 MULT36, 9 MULTALU36) | 14.5 | 24 | **61%** |
| PLLs (`rPLL #1` sys/SDRAM, `rPLL #2` I2S) | 2 | 2 | **100%** |

Configurable Logic Slices (CLS) sit at 9,105 / 10,368 (88%), and 14 / 66 I/O ports (22%) are used. Although the DSP pipeline uses 23.1% of its 1,500-cycle compute budget per frame, physical utilization (76% logic, 88% CLS, 100% rPLLs) limits placement, routing, and clocking headroom for arbitrary new blocks.

</details>

<details>
<summary>Verification Strategy &amp; Exactness Scope</summary>

1. **C++20 Golden Reference (`tangdeck_ref`):** Exact fixed-point `Q1.15` / `Q1.23` / `Q10.38` arithmetic, Round-to-Nearest-Even (RNE), error-feedback noise shaping, and saturation (`-Wall -Wextra -Wpedantic -Werror`).
2. **SystemVerilog RTL & Co-Simulation:** 27 RTL modules (`0` Verilator `-Wall` warnings) verified against `tangdeck_ref` across six automated Verilator 5.054 testbenches.
3. **STA & Hardware-in-the-Loop (`COM9`):** Gowin timing closure (`0.000 ns` TNS) followed by Python `pytest` HIL suites over UART.
4. **Event Logging & Deterministic Replay:** `hw_event_logger` (1024 × 128-bit BSRAM) timestamps every live control change by sample frame index inside `clk_sys`; `mix_recorder` captures the 16-bit output in SDRAM, and `tangdeck_ref_cli replay-session` reproduces the mix for sample-by-sample and CRC-32 comparison.

| Verification Path / Scope | Sample Format | Exactness Verified | Scope & Notes |
| :--- | :---: | :---: | :--- |
| SDRAM mix recording (`mix_recorder`) | 16-bit Q1.15 | **0 LSB** (`[MEASURED]` & `[SIMULATED]`) | Verified on hardware (80,763 & 103,703 frames) and Verilator |
| Philips I2S serial frame (`i2s_tx_24bit`) | 24-bit Q1.23 | **0 LSB** (`[SIMULATED]`) | Bit-exact 575-frame Verilator capture. See the [hardware demo](#live-hardware-demo) for analog playback. |
| Hardware 256-pt FFT (`fft256_spectrum`) | 32 log bands | **0–1 LSB** (`[MEASURED]` & `[SIMULATED]`) | Validated against `numpy.fft` (`221 == 221` at 4 kHz band) |
| Synchronized I2S pacing (`audio_pace_mode=1`) | ~48.026 kHz | 0 FIFO underruns / overflows (`[MEASURED]`) | 3.0 s hardware run & 2.0 s Studio session (vs 48.000 kHz `audio_pace_mode=0`) |

- **"0 LSB error"** means every 16-bit PCM integer (`-32768..+32767`) in the FPGA SDRAM recording matches the C++20 replay output with `max_abs_err = 0`.
- **Compute time vs. audio latency:** 347 cycles (4.82 µs) covers DSP computation only; full end-to-end audio latency also includes the 16-entry async CDC FIFO, one 20.8 µs I2S frame period, and external DAC filter delay (not yet measured acoustically).

</details>

<details>
<summary>Phase-by-Phase Test Conditions</summary>

- **Milestone 3 Final Bitstream (`tangdeck_phase5_6_72m.fs`):** Verified via `test_phase5_6_hw.py` (80,763 overdriven frames, `crc=0xAA59C843`, 0 LSB error; 3.0 s `audio_pace_mode=1` run with 0 CDC errors) and `test_phase7_studio.py --live-hw` (103,703 frames, 37 events, `crc=0x096A38E9`, 0 LSB error, 27.88 Hz WebSocket telemetry).
- **Phase 4A SDRAM (`tangdeck_phase4a_sdram_top.sv`):** Swept `rPLL #1 CLKOUTP` phases; `135.0°` centered the `[112.5°, 157.5°]` passing window (±22.5° margin) with 0 errors across 106,909,437 words during 5.0 s 4-port stress and 2.0 s full retention soak.
- **Phase 3C Stress Soak (`tangdeck_phase3c_stress_top.sv`):** Executed prior to SDRAM/I2S integration (`Fmax = 82.145 MHz`, `WNS = +1.715 ns`, `[242, 254]` cyc latency); processed 28,800,000 consecutive 48 kHz frames with 0 missed deadlines.
- **Phase 4 Musical Session (`tangdeck_phase4_top.sv`):** 564,107 frames (11.752 s), 47 logged events, 0 LSB error (`crc=0x919832D2`), 119.28 KiB/s WAV upload (0 retries).

</details>

---

## Engineering Challenges

| Challenge | Decision | Outcome |
| :--- | :--- | :--- |
| USB-UART throughput ceiling (~25 KiB/s) | Moved track storage onto embedded 8 MiB SDRAM with autonomous playback; UART carries offline DMA uploads and ~28 Hz telemetry | 118.8 KiB/s WAV uploads (0 retries) and 245.00 MB/s SDRAM burst writes |
| 72 MHz FPGA timing closure | Replaced inferred SSRAM shift delays with registered pipeline stages, split MAC stages, and registered `param_smoother` deltas | Closed Milestone 3 timing at 81.219 MHz `Fmax` (+1.576 ns WNS, 0.000 ns TNS) |
| Limited DSP slices (24 available) | Time-multiplexed Cubic Hermite interpolation (`1× MULTALU36X18`) and biquad EQ/filter states (`1× MULT36X36` + BSRAM) across channels | Full dual-deck DSP, limiter, VU, and FFT fit in 14.5 / 24 DSPs (61%) and 347 cycles/frame |
| Independent audio clock domains | Bridged `72.000 MHz` `clk_sys` (48.000 kHz nominal) to `12.295 MHz` `clk_i2s` (~48.026 kHz LRCK) via a 16×48-bit Gray CDC FIFO and 2-FF pace toggle | Measured 0 FIFO underruns and 0 overflows across 3.0 s hardware runs (`audio_pace_mode=1`) |
| Fixed-point limit cycles & DC bias | Standardized recursive biquads on Q10.38 accumulators with 1st-order error-feedback noise shaping and RNE down to Q1.23 / Q1.15 | 0 LSB zero-input tail, 93.587 dB flat SNR in reference checks, and 0 LSB RTL/hardware match |
| USB control jitter during live replay | Added `hw_event_logger` inside `clk_sys` to stamp every control change at its exact hardware sample frame index | 0 LSB error and identical CRC-32 across 564,107-frame and 103,703-frame live sessions |

---

## Validation Plots

<table>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/reports/plots/phase4a_sdram_bandwidth.png">
        <img src="docs/reports/plots/phase4a_sdram_bandwidth.png" alt="GW2AR-18 8 MiB SDRAM Sustained Bandwidth" />
      </a>
      <p><strong>1. SDRAM Bandwidth (Phase 4A):</strong> Burst reads/writes at 72 MHz reached 245.00 MB/s write and 241.79 MB/s read, exceeding dual-deck playback and recording demand (0.638 MB/s) by over 375&times;.</p>
    </td>
    <td width="50%" valign="top">
      <a href="docs/reports/plots/phase5_6_hw_fft_validation.png">
        <img src="docs/reports/plots/phase5_6_hw_fft_validation.png" alt="Hardware 256-Point FFT vs NumPy Validation" />
      </a>
      <p><strong>2. Hardware FFT vs. NumPy (Milestone 3):</strong> FPGA 32-band FFT telemetry matched <code>numpy.fft</code> on dual-tone stimuli and captured -22.87 dB attenuation at 80 Hz under Bass Kill.</p>
    </td>
  </tr>
  <tr>
    <td colspan="2" valign="top">
      <a href="docs/reports/plots/phase4_hw_dj_session.png">
        <img src="docs/reports/plots/phase4_hw_dj_session.png" alt="Live Dual-Deck FPGA DJ Session 0-LSB Verification" />
      </a>
      <p><strong>3. Live DJ Session Verification (Phase 4):</strong> An 11.75 s (564,107-frame) mix with varispeed, Bass Kill, filter sweeps, looping, and 47 logged hardware events matched C++20 replay with 0 LSB maximum error and identical CRC-32.</p>
    </td>
  </tr>
</table>

---

## Documentation

<details>
<summary>Engineering Reports &amp; Hardware Guides</summary>

**Primary Documents**
- [TangDeck Final Engineering Report (Phases 0–7)](docs/reports/TANGDECK_FINAL_ENGINEERING_REPORT.md)
- [PCM5102MK 2.0 I2S Hardware Wiring Guide](docs/guides/DAY1_PCM5102_SPEAKER_BRINGUP.md)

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

<details>
<summary>Repository Structure</summary>

```text
rtl/          - SystemVerilog RTL (audio I2S/CDC, DSP pipeline, SDRAM arbiter, UART/proto, top)
constraints/  - Gowin physical (.cst) and timing (.sdc) constraints
ref_model/    - C++20 bit-exact golden reference library, Catch/CTest suite, and CLI
sim/          - Verilator 5.054 C++ testbenches, behavioral SDRAM model, SV wrappers
host/python/  - FastAPI/WS Studio backend & UI (studio/), requirements.txt, pytest HIL suites
scripts/      - Gowin build, volatile SRAM programming, Verilator, & regression runners
docs/         - Architecture specs, SVG/screenshot assets, wiring guide, and phase reports
```

</details>

---

## License

Released under the [MIT License](LICENSE) &copy; 2026 **Abderrahmane Er-Raqabi** ([github.com/AbderrahmaneErraqabi/TangDeck](https://github.com/AbderrahmaneErraqabi/TangDeck)).
