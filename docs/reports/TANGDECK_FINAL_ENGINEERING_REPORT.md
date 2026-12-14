# TangDeck Final Engineering Report — Autonomous FPGA Dual-Deck Digital DJ & Real-Time Audio DSP System

**Target Platform:** Sipeed Tang Nano 20K (`Gowin GW2AR-LV18QN88C8/I7`, embedded 64 Mbit / 8 MiB SDR SDRAM SiP)  
**Primary Interface:** `COM9 @ 3,000,000 baud` (BL616 USB-UART bridge) + JTAG (`--cable-index 5 --operation_index 2`, volatile SRAM ONLY, `FlashWrites = 0`)  
**Frozen Production Bitstream:** `artifacts/gowin_phase5_6_72m/impl/pnr/tangdeck_phase5_6_72m.fs` (`WNS = +1.576 ns`, `Fmax = 81.219 MHz`)  
**Audio Hardware Status:** RTL, SDRAM, DSP, VU metering, 256-pt FFT, and I2S digital logic are verified in simulation and over `COM9` (`[MEASURED]`); external `PCM5102MK 2.0` stereo DAC hookup and analog speaker validation are pending (see [DAY1_PCM5102_SPEAKER_BRINGUP.md](../guides/DAY1_PCM5102_SPEAKER_BRINGUP.md)).

---

## 1. Executive Summary

TangDeck is a bit-exact (`0-LSB`), deterministic **autonomous dual-deck digital DJ console** implemented in synthesizable SystemVerilog on a single **Gowin GW2AR-18C FPGA** (`20,736` LUT4/ALU, `46` BSRAM, `24` DSP, `2` rPLLs) and paired with a **C++20 golden reference engine (`tangdeck_ref`)** and a **FastAPI + Vanilla ES6 Web View DJ Studio**.

Key architectural and measured achievements:
- **Autonomous Dual-Deck Audio Engine (`72.000 MHz`, `1,500` cyc/frame @ `48 kHz`):** Streams two stereo `Q1.15` tracks simultaneously from 8 MiB embedded SDRAM (`245.00 MB/s` burst write, `241.79 MB/s` burst read `[MEASURED]`), executes `±16%` 4-point Cubic Hermite varispeed, per-deck 3-band LR2 Isolator EQ + Bass Kill + 4-Q resonant LPF/HPF, equal-power `Q1.23` mixing, and a `Q1.23` Master Soft-Limiter in **`347 / 1,500` cycles/frame (`23.1%` DSP budget `[MEASURED]`)**.
- **Deterministic `0-LSB` Digital Recording Verification Across Interactive Live Sessions:** A `1024 × 128-bit` BSRAM `hw_event_logger` records every host control mutation at its exact 48 kHz sample frame index, decoupling `±17 ms` Windows USB polling jitter from offline replay and delivering **`0-LSB` (`max_abs_err = 0`) bit-exact CRC-32 equality** on the **16-bit `Q1.15` SDRAM recording path** against `tangdeck_ref_cli` across synthetic (`88,527` frames), musical (`564,107` frames), Soft-Limiter (`80,763` frames), and Web Studio (`103,703` frames) captures `[MEASURED]`.
- **Real-Time Telemetry, Spectrum & Synchronized 24-Bit I2S Transmission:** Dual-rPLL clocking (`clk_sys = 72.000 MHz`, `clk_i2s = 12.295 MHz` → `LRCK = 48.026 kHz`) feeds a Gray-coded async CDC FIFO and 24-bit `Q1.23` Philips I2S transmitter (`0` FIFO underruns / `0` overflows in `audio_pace_mode=1` across `3.0 s` continuous hardware runs `[MEASURED]`; `0-LSB` `Q1.23` I2S serial frame match in Verilator `[SIMULATED]`; analog DAC output pending), while a 4-channel VU bank and 256-pt Radix-2 DIT FFT (`32` log bands) stream live to the Web Studio at **`27.88–29.41 Hz` `[MEASURED]`**.

---

## 2. System Architecture

```mermaid
flowchart LR
    subgraph PC["Host PC (Python / FastAPI / Browser Studio)"]
        UI["Hardware Console UI\n(HTML5 Canvas + SVG Controls)"]
        SRV["FastAPI + WS Bridge\n(COM9 @ 3 Mbaud)"]
        REF["C++20 Reference\n(tangdeck_ref_cli)"]
    end

    subgraph FPGA["GW2AR-LV18QN88C8/I7 (72.000 MHz clk_sys | rPLL #1)"]
        UART["uart_rx / uart_tx\n+ uart_proto_v3"]
        EVLOG["hw_event_logger\n(1024 x 128b BSRAM)"]
        ARB["sdram_arbiter\n(4-Port RR + Urgency)"]
        SDRAM[("8 MiB Embedded SDRAM\nCLKOUTP=135 deg CL=3")]
        DECKS["deck_engine_dual\n(±16% Cubic Hermite\nLoop / Cue / Seek)"]
        EQ["dj_eq_filter_core\n(3-Band LR2 + Bass Kill\n+ 64-pos 4-Q LPF/HPF)"]
        MIX["mixer_core\n(Q1.23 Equal-Power\n+ RNE)"]
        LIM["master_soft_limiter\n(Q1.23 Soft-Knee\n-3.01 dBFS)"]
        REC["mix_recorder\n(20s SDRAM + CRC-32)"]
        VU["vu_meter_bank\n(4-ch Peak/RMS/Clip)"]
        FFT["fft256_spectrum\n(Hann + Radix-2 DIT\n32 Log Bands)"]
        CDC["async_fifo_gray\n(16 x 48b CDC)"]
    end

    subgraph DAC["12.295 MHz clk_i2s (rPLL #2)"]
        I2S["i2s_tx_24bit\n(BCK 3.07M / LRCK 48.03k)"]
        EXT["PCM5102MK 2.0 DAC\n-> Lenovo A200"]
    end

    UI <-->|WS + REST| SRV
    SRV <-->|Binary CRC-16 Frames| UART
    SRV -->|0-LSB Replay| REF
    UART --> EVLOG
    UART <-->|Port 0 DMA| ARB
    ARB <--> SDRAM
    SDRAM -->|Ports 1 & 2| DECKS
    DECKS --> EQ --> MIX --> LIM
    LIM -->|Q1.15 RNE| REC -->|Port 3| ARB
    LIM -->|Q1.23| CDC --> I2S --> EXT
    LIM --> VU --> UART
    LIM --> FFT --> UART
    I2S -.->|2-FF pace toggle| DECKS
```

---

## 3. Fixed-Point & Clock-Domain Specification

| Parameter | Specification | Verification / Notes |
| :--- | :--- | :--- |
| **`clk_sys` (`rPLL #1 CLKOUT`)** | `27.000 MHz → 72.000 MHz` (`IDIV=2, FBDIV=7, ODIV=8`) | `1,500` cycles per `48.000 kHz` frame; STA `Fmax = 81.219 MHz` `[MEASURED]` |
| **`clk_sdram_out` (`rPLL #1 CLKOUTP`)** | `72.000 MHz` @ **`135.0°`** (`PSDA_SEL="0110"`) | Center of `[112.5°, 157.5°]` passing silicon eye (`±22.5°` / `±0.868 ns`) `[MEASURED]` |
| **`clk_i2s` (`rPLL #2 CLKOUTD`)** | `27.000 MHz → 172.125 MHz / 14 = 12.294643 MHz` | `BCK = 3.073661 MHz` (`64× LRCK`), `LRCK = 48.026 kHz` (`+0.054%`) `[MEASURED]` |
| **CDC & Synchronized Audio Pacing** | `16 × 48-bit` Gray-coded async FIFO (`async_fifo_gray`) | `audio_pace_mode=0` uses nominal `48.000 kHz` (`72 MHz / 1500`); `audio_pace_mode=1` locks frame generation to `LRCK` (`~48.026 kHz`) via 2-FF toggle (`0` underrun / `0` overflow over `3.0 s` HW run) `[MEASURED]` |
| **Audio Sample Formats** | SDRAM PCM: `Q1.15`; Internal DSP / I2S: `Q1.23`; Biquad accum: `Q10.38` | Round-to-Nearest-Even (RNE) + 1st-order error-feedback noise shaping; `Q2.30` RBJ/LR2 biquads |
| **Varispeed Resampler** | `0.84x..1.16x` (`±16%`, `UQ8.24`) 4-pt Cubic Hermite (`hermite4_q15`) | `97.49 dB` SFDR @ `1 kHz` (`1.16x`), `0-LSB` passthrough @ `1.00x` `[SIMULATED]`; optional 127-tap `20 kHz` Kaiser host pre-filter |
| **Isolator EQ & Filter** | 3-band LR2 (`250 Hz` / `2.5 kHz`), Bass Kill, 64-pos 4-Q LPF/HPF | Flat ripple `0.00021 dB`, SNR `93.587 dB` `[SIMULATED]`; Bass Kill `-20.6 dB` (`ref`) / `-22.87 dB` @ `80 Hz` (`[MEASURED]`) |
| **Master Soft-Limiter** | Soft-knee `T = 181/256` (`-3.011 dBFS`), `M = 0.250` (`-0.38 dBFS` ceil) | 76-entry LUT; `0-LSB` `Q1.15` & `Q1.23` match vs `tangdeck_ref` `[MEASURED]` |
| **Streaming 256-pt FFT** | Hann window, 8-stage Radix-2 DIT, 32 log bands (`0..255 = -72..0 dBFS`) | `1 × MULT18X18`, `3` BSRAMs; `<= 1 LSB` vs `numpy.fft` `[SIMULATED]` / `[MEASURED]` |

---

## 4. Master Resource Utilization & STA Progression (`[MEASURED]`)

All builds synthesized and placed via official **Gowin EDA Education V1.9.11.03 CLI (`gw_sh.exe`)**:

| Phase / Build | Logic (`LUT+ALU+SSRAM`) | Registers (`FF`) | BSRAM | DSP | `rPLL` | `clk_sys` `Fmax` | `WNS` | `WHS` | `TNS` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Phase 1 (Hardened Mixer)** | `1,617 / 20,736` (`0` SSRAM) | `970` | `1 / 46` | `8 / 24` | `1 / 2` | `84.282 MHz` | `+2.024 ns` | `+0.425 ns` | `0.000 ns` |
| **Phase 2 (UART Mixer Top)** | `4,018 / 20,736` (`19.4%`) | `2,676` | `3 / 46` | `8 / 24` | `1 / 2` | `80.324 MHz` | `+1.439 ns` | `+0.225 ns` | `0.000 ns` |
| **Phase 3B (Hardened EQ/Filter)** | `6,391 / 20,736` (`30.8%`) | `3,677` | `11 / 46` | `10 / 24` | `1 / 2` | `81.211 MHz` | `+1.575 ns` | `+0.321 ns` | `0.000 ns` |
| **Phase 3C (28.8M Stress Top)** | `5,777 / 20,736` (`27.9%`) | `3,208` | `11 / 46` | `10 / 24` | `1 / 2` | `82.145 MHz` | `+1.715 ns` | `+0.225 ns` | `0.000 ns` |
| **Phase 4A (8 MiB SDRAM, `135°`)** | `4,479 / 20,736` (`21.6%`) | `2,379` | `5 / 46` | `0 / 24` | `1 / 2` | `88.523 MHz` | `+2.592 ns` | `+0.198 ns` | `0.000 ns` |
| **Phase 4 (Dual-Deck DJ Engine)** | `12,333 / 20,736` (`60%`) | `6,204` | `23 / 46` | `11 / 24` | `1 / 2` | `83.146 MHz` | `+1.862 ns` | `+0.210 ns` | `0.000 ns` |
| **Milestone 3 Final (`5_6_72m`)** | **`15,668 / 20,736` (`76%`)** | **`8,179` (`52%`)** | **`27 / 46` (`59%`)** | **`14.5 / 24` (`61%`)** | **`2 / 2`** | **`81.219 MHz`** | **`+1.576 ns`** | **`+0.060 ns`** | **`0.000 ns`** |

- **Reserved Pin Safety (`[MEASURED]`):** Onboard `MAX98357A` (`51, 54, 55, 56`) and `MS5351` (`10, 11, 13`) remain completely unassigned and undriven across all phases.
- **Frozen Milestone 3 Per-Module Breakdown:** `u_proto + UART` (`3,324 LUT`), `u_decks` (`1,591 LUT`, `1` DSP), `u_eq_filter` (`1,426 LUT`, `8` BSRAM, `1` DSP), `u_arbiter + u_sdram_ctrl` (`1,325 LUT`, `3` BSRAM), `u_mix` (`1,046 LUT`, `8` DSP), `u_fft256` (`694 LUT`, `3` BSRAM, `1` DSP), `u_limiter` (`588 LUT`, `1` BSRAM, `3` DSP), `u_recorder + u_ev_log` (`541 LUT`, `8` BSRAM), `u_vu_bank` (`492 LUT`, `1` DSP), `u_i2s_fifo + u_i2s_tx` (`319 LUT`, `12` SSRAM).

---

## 5. Master Verification Matrix (`[MEASURED]` vs `[SIMULATED]`)

### 5.1 Milestone 5 Full Regression Sweep (`scripts/run_all_regressions.ps1 -IncludeHardware`)

Executed end-to-end on the frozen Milestone 3 bitstream (`tangdeck_phase5_6_72m.fs`) and `COM9`:

| Gate | Verification Scope | Outcome | Elapsed | Tag |
| :--- | :--- | :---: | :---: | :---: |
| `01` | C++20 `tangdeck_ref` Release Build + CTest (`1/1`) + `selftest` | **PASS** | `6.07 s` | `[SIMULATED]` |
| `02` | Phase 1 Ref Model Pytest (`4/4`: smoother, RNE, SNR/THD+N, crossfader) | **PASS** | `2.11 s` | `[SIMULATED]` |
| `03` | Phase 1 Verilator 5.054 (`mixer_core` lint `0` warn + `84,813` frames `0-LSB`) | **PASS** | `15.91 s` | `[SIMULATED]` |
| `04` | Phase 2 Verilator 5.054 (`uart_proto_v1` + `tangdeck_phase2_top` Tests 1–4 `0-LSB`) | **PASS** | `15.83 s` | `[SIMULATED]` |
| `05` | Phase 3B Verilator 5.054 (`dj_eq_filter_core` `20,000` frames `0-LSB` + UART top) | **PASS** | `30.45 s` | `[SIMULATED]` |
| `06` | Phase 4A Verilator 5.054 (`gw2ar_sdram_ctrl` + `sdram_arbiter` JEDEC 4-port stress) | **PASS** | `14.83 s` | `[SIMULATED]` |
| `07` | Phase 4 Verilator 5.054 (Full dual-deck DJ engine + SDRAM + recorder `0-LSB`) | **PASS** | `20.96 s` | `[SIMULATED]` |
| `08` | Phase 5_6 Verilator 5.054 (`27` modules `0` warn, 24b I2S + Limiter + VU + FFT `0-LSB`) | **PASS** | `28.09 s` | `[SIMULATED]` |
| `09` | Phase 7 Studio Pytest (`3/3` Mock API, WebSocket telemetry, upload, `0-LSB` verify) | **PASS** | `2.09 s` | `[SIMULATED]` |
| `10` | Phase 7 Frontend ES6 JS Syntax (`node --check` on `controls.js`, `canvas_views.js`, `app.js`) | **PASS** | `0.24 s` | `[SIMULATED]` |
| `11` | Volatile SRAM Programming (`GW2AR-18C --cable-index 5 --operation_index 2`, `FlashWrites=0`) | **PASS** | `6.21 s` | `[MEASURED]` |
| `12` | Phase 5_6 Physical Silicon `COM9` (`rPLL #2` `0` underrun/ovf, `80,763`-fr Limiter `0-LSB`, VU/FFT) | **PASS** | `42.50 s` | `[MEASURED]` |
| `13` | Phase 7 Studio Live `COM9` (`27.88 Hz` WS, `118.8/116.4 KiB/s` upload, `103,703`-fr `0-LSB` verify) | **PASS** | `40.07 s` | `[MEASURED]` |

### 5.2 Historical Milestone Silicon Highlights (`[MEASURED]`)

| Test / Benchmark | Measured Silicon Metric | Tag |
| :--- | :--- | :---: |
| **Phase 4A SDRAM Bandwidth** | `245.00 MB/s` burst write (`64W`), `241.79 MB/s` burst read (`64W`), `211.20 MB/s` mixed 50/50 (`384×` / `379×` over `0.638 MB/s` audio demand) | `[MEASURED]` |
| **Phase 4A 4-Port Stress & Soak** | `106,909,437` words in `5.0 s` 4-port concurrent stress (`0` errors, `0` FIFO errors) + `2.0 s` full 8 MiB retention soak (`0` bit flips) | `[MEASURED]` |
| **Phase 3C 10-Min Autonomous Soak (Phase 3C DSP Top)** | **`28,800,000`** stereo frames (`600.143 s`), **`0` missed deadlines**, `0` UART/CRC errs, `[242, 254]` cyc latency (`83.100%` idle headroom on Phase 3C top) | `[MEASURED]` |
| **Phase 4 Live Musical DJ Session (16-bit Q1.15)** | `564,107` frames (`11.752 s`), `47` HW events, `max_abs_err = 0 LSB`, `hw_crc32 == ref_crc32 == 0x919832D2` | `[MEASURED]` |
| **Phase 5_6 Soft-Limiter Verification (16-bit Q1.15)** | `80,763` frames overdriven mix, `max_abs_err = 0 LSB`, `hw_crc32 == ref_crc32 == 0xAA59C843`, `gr_min = 0x7694`, `max_cyc = 347 / 1500` | `[MEASURED]` |
| **Phase 5_6 Bass Kill + FFT (`COM9`)** | `80 Hz + 4 kHz`: `Band 0: 234 -> 153` (**`-22.87 dB`**), `Band 17` (`4 kHz`) `221 == 221` (`numpy_ref = 221`); `58.83 Hz` FFT / `29.41 Hz` paired poll | `[MEASURED]` |
| **Phase 7 Live Web Studio (`COM9`)** | `27.88 Hz` live WS telemetry, `118.81 / 116.44 KiB/s` WAV upload (`0` retries), `103,703` frames (`37` events), `0-LSB` verified (`0x096A38E9`) | `[MEASURED]` |

---

## 6. Key Engineering Trade-offs & Root-Cause Debug Highlights

1. **BL616 USB-UART `~25 KiB/s` Streaming Ceiling → Autonomous SDRAM Architecture (`PHASE3A`):**  
   Empirical sweeps (`921.6k..6.0M` baud) proved the onboard BL616 USB-UART + Windows `FTDIBUS` path saturates at `19.3–24.9 KiB/s` FPGA-to-PC goodput with `~136 ms` periodic stalls (despite `0` FPGA TX FIFO overflows). Rather than lowering audio quality below 48 kHz stereo, TangDeck shifted audio storage and mixing onto the **on-package 8 MiB SDRAM** (`245 MB/s`), reserving UART solely for offline track upload (`~120 KiB/s` PC-to-FPGA), low-rate control (`30 Hz`), telemetry (`28–59 Hz`), and post-session mix readback.
2. **SDRAM `CLKOUTP = 135.0°` Phase-Eye Calibration (`PHASE4A`):**  
   `180.0°` failed read capture on physical `GW2AR-18` silicon (`0xFFFFFFFF` Hi-Z/edge sampling) and `90.0°` showed read bit errors. Sweeping `rPLL #1 CLKOUTP` in `22.5°` (`0.868 ns`) steps identified a clean `45°` passing window `[112.5°, 157.5°]` (`0` bit errors across full 8 MiB + 4-port stress) and centered the design at **`135.0°`** (`±22.5°` margin, `WNS = +2.592 ns`).
3. **Eliminating `±17 ms` USB Jitter from `0-LSB` Live Session Replay (`PHASE4`):**  
   Because Windows USB-UART latency jitters relative to the FPGA's deterministic `48.000 kHz` frame tick, host-side timestamps cannot reproduce live mixes bit-for-bit. Adding `hw_event_logger` (`1024 × 128-bit` BSRAM) inside `clk_sys` stamped every control mutation with its exact `frame_idx`, achieving `0-LSB` bit-exact replay across `100,000+` to `564,000+` live frames.
4. **Gray-Coded Async CDC & Synchronized I2S Pacing (`PHASE5_6`):**  
   Generating `12.294643 MHz` on `rPLL #2` produces `LRCK = 48.026 kHz` (`+26 frames/s` vs nominal `48.000 kHz` at `72 MHz / 1500`). Synchronizing a `frame_consumed_tog` signal from `clk_i2s` into `clk_sys` (`audio_pace_mode = 1`) locks sample generation to the I2S DAC clock (`0` FIFO underruns, `0` overflows measured over `3.0 s` continuous hardware runs).
5. **Web Studio HiDPI Canvas Feedback Loop (`Milestone 4.1`):**  
   Resizing unstyled `<canvas>` backing stores from `canvas.getBoundingClientRect()` inside `requestAnimationFrame` caused `dpr^N` growth on `125%–150%` Windows scaling, crashing Chromium canvas contexts. Isolating every `<canvas>` inside a strictly bounded `.canvas-frame` parent and measuring `parentElement` with `dpr <= 2` and `[1, 2048]` clamping completely eliminated the crash.
