# Day-1 Hardware Bring-Up Guide: `PCM5102MK 2.0` I2S DAC & `Lenovo A200` Stereo Speakers

> **Status:** FPGA I2S clocking (`rPLL #2 = 12.295 MHz`), Gray Async CDC FIFO, `24-bit` Philips I2S transmitter (`BCK = 3.074 MHz`, `LRCK = 48.026 kHz`), `audio_pace_mode=1` synchronized pacing, and the built-in `1 kHz / 500 Hz` stereo Test Tone are verified in RTL simulation and over `COM9` (`[MEASURED]`). Physical `PCM5102MK 2.0` analog output and `Lenovo A200` speaker playback await Day-1 hookup.

---

## 1. Exact Pin-by-Pin Wiring Table

Verify against [constraints/tang_nano_20k_phase5_6.cst](../../constraints/tang_nano_20k_phase5_6.cst) before powering on:

| Tang Nano 20K Header / Pin | FPGA Ball | Signal / Level | `PCM5102MK 2.0` Pin | Notes |
| :---: | :---: | :---: | :---: | :--- |
| **`5V` (USB VBUS header pin)** | — | `5.0 V` Supply | **`VCC` / `UCC`** | `PCM5102MK 2.0` has onboard `5V–10V` LDOs (`VCC/UCC`). *(If using a bare `3.3V`-only PCM5102 breakout without onboard LDOs, wire to `3V3` instead.)* |
| **Header J5 Pin 16 (`GND`)** | `GND` | Ground | **`GND`** + **`SCK`** | **Tie `SCK` to `GND`** on the DAC board to engage the PCM5102A internal PLL from `BCK`. |
| **Header J5 Pin 12** | **Pin `29`** | `i2s_bck` (`3.3 V` CMOS) | **`BCK`** | Bit Clock (`3.073661 MHz`, `64 × LRCK`). |
| **Header J5 Pin 13** | **Pin `30`** | `i2s_data` (`3.3 V` CMOS) | **`DIN`** (`DATA`) | 24-bit Philips I2S serial audio (`1`-BCK delay). |
| **Header J5 Pin 14** | **Pin `31`** | `i2s_lrck` (`3.3 V` CMOS) | **`LCK`** (`LRCK`) | Word Select (`48.026 kHz`; `0 = Left`, `1 = Right`). |
| **Analog Output** | — | `3.5 mm` TRS Line Out | **`Lenovo A200` Aux In** | Connect `PCM5102MK 2.0` `3.5 mm` Line Out jack to `Lenovo A200` `3.5 mm` Aux cable. |

### Ground-Loop Prevention (Important!)
- Power the `Lenovo A200` USB power plug from a **separate `5V` USB wall adapter or battery power bank** rather than the same PC USB hub/port powering the Tang Nano 20K. Sharing PC USB ground across digital USB-JTAG/UART and analog speakers commonly introduces high-frequency USB ground-loop hum.

---

## 2. 5-Minute Day-1 Audio Test Procedure

1. **Pre-Flight Check:** Double-check `5V`/`GND` polarity and `SCK -> GND` jumper with power unplugged. Turn the `Lenovo A200` volume dial low (`~20%`).
2. **Program Volatile SRAM & Launch TangDeck Studio:**
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\launch_tangdeck_studio.ps1 -ProgramSram
   ```
   *(Uses volatile SRAM ONLY: `--device GW2AR-18C --cable-index 5 --operation_index 2`, `FlashWrites = 0`.)*
3. **Confirm Stereo Channel Separation (`TEST TONE`):**
   - In the Center OLED, click the **`HARDWARE`** tab.
   - Verify `I2S: ON`, `MUTE: OFF`, and click **`TONE: OFF` → `TONE: ON`**.
   - You should immediately hear a clean **`1 kHz` sine on the Left speaker** and **`500 Hz` sine on the Right speaker** (`-6 dBFS`).
4. **Software Failsafe for Swapped AliExpress Silkscreens (`SWAP BCK/DATA`):**
   - If the output is silent or loud white-noise static, some `PCM5102MK 2.0` batches label `BCK`/`DIN` swapped.
   - Click **`SWAP: OFF` → `SWAP: ON`** directly inside the **`HARDWARE`** tab — this dynamically swaps FPGA Pins `29` and `30` in hardware with **zero rewiring and zero bitstream rebuild**.
5. **Switch to Synchronized Live DJ Playback:**
   - Click **`TONE: ON` → `TONE: OFF`**.
   - Set **`DAC PACE`** to **`rPLL #2`** (or click **`I2S` / `72M`** pill in the mixer bay so it lights **`I2S`** emerald — `audio_pace_mode = 1`, synchronized `48.026 kHz` pacing).
   - Open the **`LIBRARY`** tab and click **`LOAD DEMO`** (or drag-and-drop personal `.wav` files onto Deck A / Deck B).
   - Engage **`LIMITER`** in the center mixer bay, press **`PLAY`** on Deck A and Deck B, and gradually raise the `Lenovo A200` volume dial.

---

## 3. 60–90 Second Portfolio Demo Video Shot List

1. **0:00–0:15 — Hardware & Studio Overview:** Wide shot showing the Tang Nano 20K wired to `PCM5102MK 2.0` → `Lenovo A200` speakers alongside the TangDeck Studio web UI (`LIVE · COM9` emerald status, `28 Hz` telemetry).
2. **0:15–0:30 — Live Dual-Deck Beatmatch:** Play Deck A (`125 BPM`) and Deck B (`128 BPM`), slide Deck B's `±16%` outer Tempo Fader down `-2.3%` (`0.977x`) to lock tempo, and blend with Channel `1`/`2` faders and Crossfader.
3. **0:30–0:50 — Real-Time DSP & 32-Band FFT:** Engage `BASS KILL` on Deck A (show the lower FFT bands drop `~20 dB` while audible sub-bass cuts out cleanly), then sweep the bipolar `FILTER` knob (`LPF ↔ HPF`) with `Q3` resonance.
4. **0:50–1:10 — Autonomous `1.0s` Loop & Limiter:** Trigger a `1.0s` Auto Loop pad, push EQ/gain into `LIMITER` (`GR` meter lighting cleanly without harsh clipping).
5. **1:10–1:30 — Hardware `0-LSB` Recording Verification:** Press `REC`, perform a few crossfader/filter moves, stop recording, switch Center OLED to **`RECORD`**, and click **`VERIFY 0-LSB`** to show the emerald **`0-LSB BIT-EXACT`** CRC-32 match against the C++20 reference model live on camera.
