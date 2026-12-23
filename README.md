# TangDeck — FPGA-Based Real-Time DJ Console

TangDeck is a dual-deck digital DJ console implemented on a single Sipeed Tang Nano 20K FPGA. It combines autonomous stereo playback, real-time fixed-point audio processing, variable-speed interpolation, hardware spectrum analysis, and an interactive web-based control interface.

<p align="center">
  <a href="#system-architecture"><img src="https://img.shields.io/badge/Platform-Tang%20Nano%2020K-1f2937?style=flat-square" alt="Platform: Tang Nano 20K" /></a>
  <a href="#key-features"><img src="https://img.shields.io/badge/HDL-SystemVerilog-2563eb?style=flat-square" alt="HDL: SystemVerilog" /></a>
  <a href="#performance-highlights"><img src="https://img.shields.io/badge/Clock-72%20MHz-059669?style=flat-square" alt="Clock: 72 MHz" /></a>
  <a href="#performance-highlights"><img src="https://img.shields.io/badge/Verification-Bit--Exact%20Recording-10b981?style=flat-square" alt="Verification: Bit-Exact Digital Recording" /></a>
  <a href="#system-architecture"><img src="https://img.shields.io/badge/Audio-24--bit%20I2S-6366f1?style=flat-square" alt="Audio: 24-bit I2S" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-4b5563?style=flat-square" alt="License: MIT" /></a>
</p>

<p align="center">
  <a href="https://drive.google.com/file/d/14LMm_8F2uDNH51M7WsPcP0tNUf6b4cWG/view?usp=sharing">
    <img src="docs/assets/tangdeck_demo_thumb.png" alt="TangDeck Hardware Demo — Click to watch on Google Drive" width="940" />
  </a>
</p>

<p align="center">
  <sub>Hardware Demo (01:37) · Tang Nano 20K + PCM5102MK 2.0 DAC · <em>Feel So Close</em> → <em>Summer</em> · <a href="https://drive.google.com/file/d/14LMm_8F2uDNH51M7WsPcP0tNUf6b4cWG/view?usp=sharing">Open video</a></sub>
</p>

<p align="center">
  <strong><a href="https://drive.google.com/file/d/14LMm_8F2uDNH51M7WsPcP0tNUf6b4cWG/view?usp=sharing"> Watch Hardware Demo (Google Drive)</a></strong><br />
  <em>Sipeed Tang Nano 20K + PCM5102MK 2.0 DAC + Lenovo A200 speakers — live Feel So Close → Summer transition.</em>
</p>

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

## License

Released under the [MIT License](LICENSE) &copy; 2026 **Abderrahmane Er-Raqabi** ([github.com/AbderrahmaneErraqabi/TangDeck](https://github.com/AbderrahmaneErraqabi/TangDeck)).
