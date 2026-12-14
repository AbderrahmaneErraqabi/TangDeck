# Milestone 3 Engineering Report: 24-Bit Stereo I2S Output (`PCM5102A`), Master Soft-Limiter, Hardware VU Meters & 256-Point Streaming FFT

**Target Hardware:** Sipeed Tang Nano 20K (`Gowin GW2AR-LV18QN88C8/I7`, JTAG `--cable-index 5`, `COM9 @ 3,000,000 baud`)  
**Toolchain:** Official Gowin EDA Education V1.9.11.03 CLI (`gw_sh.exe`, `programmer_cli.exe --operation_index 2` volatile SRAM ONLY) + MSYS2 UCRT64 Verilator 5.054 + C++20 `tangdeck_ref`  
**Clocking Domains:**
- **`rPLL #1` (`u_rpll`):** `27.000 MHz` -> `clk_sys = 72.000 MHz` (`CLKOUT`: `IDIV_SEL=2`, `FBDIV_SEL=7`, `ODIV_SEL=8`) and `clk_sdram_out = 72.000 MHz` @ `135.0°` (`CLKOUTP`: `PSDA_SEL="0110"`).
- **`rPLL #2` (`u_rpll_i2s`):** `27.000 MHz` -> `CLKOUT = 172.125 MHz` (`IDIV_SEL=7` -> `PFD = 3.375 MHz`, `FBDIV_SEL=50` -> `FBDIV = 51`, `ODIV_SEL=4` -> `VCO = 688.500 MHz`), `DYN_SDIV_SEL=14` -> **`clk_i2s = 12.294643 MHz` (`CLKOUTD`)**.

---

## 1. Architecture Summary

- **Top-Level Integration ([tangdeck_phase5_6_top.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/top/tangdeck_phase5_6_top.sv)):** Extends the Milestone 2 autonomous dual-deck DSP + SDRAM engine while preserving `gw2ar_sdram_ctrl`, `sdram_arbiter`, `deck_engine_dual`, `dj_eq_filter_core`, `mixer_core`, `mix_recorder`, and `hw_event_logger` intact with `0-LSB` Phase 1–4 backward compatibility (`limiter_enable = 0`, `audio_pace_mode = 0` at reset).
- **Phase 5A — 24-Bit Stereo I2S Output & Zero-Drift Pacing:**
  - **Gray-Coded Async CDC FIFO ([async_fifo_gray.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/audio/async_fifo_gray.sv)):** `16 × 48-bit` (`{R_q23[23:0], L_q23[23:0]}`) FWFT dual-clock FIFO bridging `clk_sys` (`72.000 MHz`) -> `clk_i2s` (`12.294643 MHz`).
  - **24-Bit Philips I2S Transmitter ([i2s_tx_24bit.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/audio/i2s_tx_24bit.sv)):** `BCK_HALF_DIV = 2` -> `BCK = clk_i2s / 4 = 3.073661 MHz` (`50%` duty cycle), `64 BCK / frame` -> `LRCK = 48.026 kHz` (`+0.054%` vs `48.000 kHz`), 1-`BCK` Philips delay, MSB-first 24-bit `Q1.23` + 8-bit zero pad changing on `BCK` falling edge.
  - **Dual Pacing Mode:** `audio_pace_mode = 0` uses exact `72 MHz / 1500` cycles/frame; `audio_pace_mode = 1` (Live DAC Mode) synchronizes `frame_consumed_tog` via 2-FF CDC into `clk_sys` to lock DSP frame generation to `LRCK` (`0` clock drift, `0` underruns, `0` overflows).
  - **Day-1 Bring-Up Controls (`CMD_SET_AUDIO_CFG = 0x16`):** `i2s_enable`, `i2s_mute`, `i2s_swap_bck_data`, `i2s_test_tone` (built-in 96-step `-6 dBFS` `~1 kHz` Left / `~500 Hz` Right LUT sine), `audio_pace_mode`, `limiter_enable`, `clear_i2s_err`.
- **Phase 6A — Master Soft-Limiter & Hardware VU Meters:**
  - **Master Soft-Limiter ([master_soft_limiter.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/dsp/master_soft_limiter.sv), C++20 [soft_limiter.hpp](file:///c:/Users/abder/Personal%20projects/TangDeck/ref_model/include/tangdeck_ref/soft_limiter.hpp) / [soft_limiter.cpp](file:///c:/Users/abder/Personal%20projects/TangDeck/ref_model/src/soft_limiter.cpp)):** Stereo-linked soft-knee gain reduction (`-3.011 dBFS` threshold `T = 181/256`, `M = 0.250` asymptotic `-0.38 dBFS` ceiling via 76-entry LUT [soft_limiter_lut.svh](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/dsp/soft_limiter_lut.svh)), outputting `Q1.23` to I2S and RNE-rounded `Q1.15` to `mix_recorder` with `0-LSB` agreement against `tangdeck_ref`, plus `limiter_gr_q15` telemetry.
  - **4-Channel Hardware VU Meter Bank ([vu_meter_bank.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/dsp/vu_meter_bank.sv)):** Computes read-and-clear transient Peak latches, leaky RMS (`~5.3 ms` time constant via shared `16×16` squarer + restoring `sqrt`), sticky clip flags, and minimum `limiter_gr_min_q15` across Deck A mono, Deck B mono, Master L, and Master R, returned in one `40 B` payload (`49 B` wire) via `CMD_GET_METERS (0x17)`.
- **Phase 6B — Streaming 256-Point Radix-2 DIT FFT ([fft256_spectrum.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/dsp/fft256_spectrum.sv)):**
  - Captures `(L + R) >>> 1` (`Q1.15`) into a ping-pong `cap_mem` (`512×16` SDPB), applies 256-pt Hann window ([fft256_rom_data.svh](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/dsp/fft256_rom_data.svh)), executes an 8-stage in-place Radix-2 DIT FFT in `fft_mem` (`256×36` SP) using `1` shared `MULT18X18`, and compresses bins `1..127` into 32 perceptual log-spaced bands (`0..255 = -72..0 dBFS`) stored in ping-pong distributed SSRAM `bands_mem`, returned in one `38 B` payload (`47 B` wire) via `CMD_GET_SPECTRUM (0x18)`.

---

## 2. External DAC Wiring: Tang Nano 20K → `PCM5102MK 2.0` → `Lenovo A200`

Verified in [tang_nano_20k_phase5_6.cst](file:///c:/Users/abder/Personal%20projects/TangDeck/constraints/tang_nano_20k_phase5_6.cst) and [tangdeck_phase5_6_72m.rpt.txt](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase5_6_72m/impl/pnr/tangdeck_phase5_6_72m.rpt.txt):

| Tang Nano 20K Header / Pin | FPGA Ball / Site | I/O Standard / Drive | `TangDeck` Signal | `PCM5102MK 2.0` DAC Pin | Notes |
| :---: | :---: | :---: | :---: | :---: | :--- |
| **Header J5 Pin 12** | **Pin `29`** (`IOB14[A]`) | `LVCMOS33`, `DRIVE=8` | `i2s_bck` | **`BCK`** | Bit Clock (`3.073661 MHz`, `64 * LRCK`) |
| **Header J5 Pin 13** | **Pin `30`** (`IOB14[B]`) | `LVCMOS33`, `DRIVE=8` | `i2s_data` | **`DIN`** (`DATA`) | 24-bit Philips I2S PCM; set `i2s_swap_bck_data=1` via `CMD_SET_AUDIO_CFG` if DAC silkscreen swaps `BCK`/`DIN` |
| **Header J5 Pin 14** | **Pin `31`** (`IOB18[A]`) | `LVCMOS33`, `DRIVE=8` | `i2s_lrck` | **`LCK`** (`LRCK`) | Word Select (`48.026 kHz`, `L=0`, `R=1`) |
| **Header J5 Pin 15 / `5V` USB VBUS** | **`5V` (VBUS)** *(or `3V3`)* | `5.0 V` Power | `VCC` | **`VCC` / `UCC`** | **`PCM5102MK 2.0`** PCB includes onboard LDO regulators (`DC 5V–10V` input on `UCC/VCC`): wire **Tang Nano 20K `5V` (USB VBUS header pin)** → `PCM5102MK 2.0` **`VCC/UCC`**, while `BCK` (Pin 29), `DATA` (Pin 30), and `LRCK` (Pin 31) remain `3.3V` CMOS logic. *(Note: bare `3.3V`-only `PCM5102A` breakout modules without an onboard `5V` LDO should wire to `3V3` instead.)* |
| **Header J5 Pin 16** | `GND` | Ground | `GND` | **`GND`** (+ **`SCK`**) | Tie `PCM5102MK 2.0` **`SCK` (`BCK` PLL ref) to `GND`** for internal PLL lock from `BCK` |
| **Analog Output** | — | 3.5 mm TRS | Line Out (`L/R/GND`) | **3.5 mm Aux Out** | Connect via 3.5 mm TRS stereo cable to **`Lenovo A200` Line/Aux In** |

- **Reserved Pin Safety (`[MEASURED]` in `.rpt.txt`):** On-board `MAX98357A` (`51, 54, 55, 56`) and `MS5351` (`10, 11, 13`) remain completely unassigned (`-`) and undriven.

---

## 3. Gowin 72.000 MHz STA & Resource Utilization (`[MEASURED]`)

Built via [scripts/build_gowin.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/build_gowin.ps1) (`-Phase 5_6`, [build_phase5_6_gowin.tcl](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/build_phase5_6_gowin.tcl), [tang_nano_20k_phase5_6_72m.sdc](file:///c:/Users/abder/Personal%20projects/TangDeck/constraints/tang_nano_20k_phase5_6_72m.sdc)).

### Static Timing Analysis ([tangdeck_phase5_6_72m.tr](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase5_6_72m/impl/pnr/tangdeck_phase5_6_72m.tr))

| Clock Domain | Constraint | Actual `Fmax` | `WNS` (Setup) | `WHS` (Hold) | `TNS` (Setup / Hold) | Logic Levels | Tag |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`clk_sys` (`u_rpll/CLKOUT`)** | `72.000 MHz` (`13.889 ns`) | **`81.219 MHz`** | **`+1.576 ns`** | **`+0.060 ns`** | **`0.000 ns / 0.000 ns`** | `9` | `[MEASURED]` |
| **`clk_i2s` (`u_rpll_i2s/CLKOUTD`)** | `12.295 MHz` (`81.336 ns`) | **`109.029 MHz`** | — | — | **`0.000 ns / 0.000 ns`** | `10` | `[MEASURED]` |
| **`clk_27m`** | `27.000 MHz` (`37.037 ns`) | `358.542 MHz` | — | — | `0.000 ns / 0.000 ns` | `3` | `[MEASURED]` |
| **`clk_sdram_out` & all other PLL outputs** | Generated | — | — | — | `0.000 ns / 0.000 ns` | — | `[MEASURED]` |

- Worst setup path: `+1.576 ns` (`u_proto/tx_idx_0_s1/Q -> u_proto/ex_state_3_s5/D`, `12.277 ns` data delay). All 18 generated clock setup/hold TNS checks reported `0.0 ns` / `0` violated endpoints.

### Device & Per-Module Utilization ([tangdeck_phase5_6_72m.rpt.txt](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase5_6_72m/impl/pnr/tangdeck_phase5_6_72m.rpt.txt), [tangdeck_phase5_6_72m_syn_rsc.xml](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase5_6_72m/impl/gwsynthesis/tangdeck_phase5_6_72m_syn_rsc.xml))

| Resource / Module | Logic (`LUT` / `ALU` / `SSRAM`) | Registers (`FF`) | BSRAM | DSP Primitives | Tag |
| :--- | :--- | :--- | :--- | :--- | :---: |
| **Total Device (`GW2AR-18C`)** | **`15,668 / 20,736`** (`76%`: `11,529` LUT, `3,881` ALU, `43` SSRAM) | **`8,179 / 15,915`** (`52%`: `8,097` Logic, `82` IOB) | **`27 / 46`** (`59%`: `4` SP, `1` SPX9, `15` SDPB, `7` pROM) | **`14.5 / 24`** (`61%`: `2` PADD18, `7` MULT18X18, `1` MULT36X36, `9` MULTALU36X18) | `[MEASURED]` |
| `u_fft256` (`fft256_spectrum`) | `694` LUT, `375` ALU, `8` SSRAM | `582` | **`3`** (`<= 3`) | **`1`** `MULT18X18` (`<= 2`) | `[MEASURED]` |
| `u_limiter` (`master_soft_limiter`) | `588` LUT, `104` ALU | `295` | `1` | `1` `MULT18X18`, `2` `MULTALU36X18` | `[MEASURED]` |
| `u_vu_bank` (`vu_meter_bank`) | `492` LUT, `158` ALU | `443` | `0` | `1` `MULT18X18` | `[MEASURED]` |
| `u_i2s_fifo` + `u_i2s_tx` | `319` LUT (`28` + `291`), `5` ALU, `12` SSRAM | `132` (`39` + `93`) | `0` | `0` | `[MEASURED]` |
| `u_decks` (`deck_engine_dual`) | `1,591` LUT, `825` ALU | `1,405` | `0` | `1` `MULTALU36X18` | `[MEASURED]` |
| `u_eq_filter` (`dj_eq_filter_core`) | `1,426` LUT, `730` ALU | `827` | `8` | `1` `MULT36X36` | `[MEASURED]` |
| `u_mix` (`mixer_core` + `xfade_lut`) | `1,046` LUT, `467` ALU | `780` | `1` | `2` `PADD18`, `4` `MULT18X18`, `6` `MULTALU36X18` | `[MEASURED]` |
| `u_arbiter` + `u_sdram_ctrl` | `1,325` LUT, `556` ALU | `930` | `3` | `0` | `[MEASURED]` |
| `u_recorder` + `u_ev_log` + `u_perf` | `541` LUT, `31` ALU | `287` | `8` | `0` | `[MEASURED]` |
| `u_proto` + UART RX/TX + `u_tx_fifo` | `3,324` LUT, `252` ALU, `23` SSRAM | `2,163` | `3` | `0` | `[MEASURED]` |

- **rPLL Utilization:** **`2 / 2`** (`100%`). **I/O Ports:** `14 / 66` (`22%`).

---

## 4. Verilator 5.054 Co-Simulation Gate (`[SIMULATED]`)

Executed via [scripts/run_phase5_6_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase5_6_verilator.ps1) ([phase5_6_sim_wrap.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/sim/sv/phase5_6_sim_wrap.sv) + [tb_phase5_6_full.cpp](file:///c:/Users/abder/Personal%20projects/TangDeck/sim/verilator/tb_phase5_6_full.cpp)):

| Verification Gate | Result Summary | Tag |
| :--- | :--- | :---: |
| **`verilator --lint-only -Wall`** | **`0` warnings / `0` errors** across `27` RTL modules | `[SIMULATED]` |
| **`CMD_PING`** | `proto=v3, phase=0x56, clk=72 MHz, sdram_ok=1, cap=0x0F` | `[SIMULATED]` |
| **Test 1a — I2S Test Tone** | `123` stereo frames capture, `0` Philips 64-BCK protocol errors, `L_zc=2 (~1 kHz)`, `R_zc=1 (~500 Hz)`, `amp=4193575 Q1.23` | `[SIMULATED]` |
| **Test 1b — `i2s_swap_bck_data`** | `data_pin_edges=512 > bck_pin_edges=86` pin mux swap confirmed | `[SIMULATED]` |
| **Test 2 — Soft-Limiter + 24b I2S + VU** | `575` frames: **`Q1.15 err = 0 LSB`**, **`Q1.23 I2S (575 frames) err = 0 LSB`**, `gr_min = 0x7819`, `pk_ml = 29392`, `rms_ml = 13542`, `und = 0`, `ovf = 0` | `[SIMULATED]` |
| **Test 3 — 256-pt Streaming FFT** | `1 kHz` (`bin 5`): `pk_band=4` (`hw=246, ref=245, max_err=1 LSB`); `6 kHz` (`bin 32`): `pk_band=21` (`hw=234, ref=233, max_err=1 LSB`); `187.5 Hz + 8 kHz` Bass Kill: `band0 234 -> 202 (-9.0 dB)`, `band24 225 -> 225` | `[SIMULATED]` |
| **Test 3b — Deep Bass Kill (`80 Hz + 8 kHz`)** | `band0: 231 -> 160 (-20.05 dB)`, `band24: 222 -> 222` | `[SIMULATED]` |
| **Test 4 — End-to-End Phase 4+5A+6** | `481` frames, `24` events, **`max_err = 0 LSB`**, `crc = 0x5C10671B`, `max_cyc = 347 / 1500`, `jedec_viol = 0`, `i2s_und = 0`, `i2s_ovf = 0` | `[SIMULATED]` |

---

## 5. Volatile SRAM Programming & Physical `COM9` Validation (`[MEASURED]`)

- **Volatile SRAM Programming ([scripts/program_sram_gowin.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/program_sram_gowin.ps1)):**  
  `programmer_cli.exe --device GW2AR-18C --cable-index 5 --operation_index 2 --fsFile "...\tangdeck_phase5_6_72m.fs"`  
  Result (`[MEASURED]`): `ExitCode = 0`, `Elapsed = 7.04 s` (`Cost 4.92 second(s)`), **`FlashWrites = 0`**, `User Code = 0x0000F0CD`, `Status Code = 0x00006020`.

- **Physical Silicon `COM9` Tests ([test_phase5_6_hw.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tests/test_phase5_6_hw.py), [phase5_6_hw_results.json](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/phase5_6_hw_results.json)):**
  - **Ping (`[MEASURED]`):** `magic="TD4\x00"`, `proto_ver=3`, `phase=86 (0x56)`, `clk_mhz=72`, `sdram_ok=1`, `max_sector_bytes=4096`, `tx_max_payload=48`.
  - **Test 1 — `rPLL #2` & Zero-Drift Live DAC Pacing (`[MEASURED]`):** `pll2_lock = True`, `3.0 s` `audio_pace_mode = 1` continuous run -> **`i2s_underrun_cnt = 0`**, **`i2s_overflow_cnt = 0`**, `567` FFT frames advanced.
  - **Test 2 — Master Soft-Limiter `0-LSB` Silicon Proof (`[MEASURED]`):** Overdriven dual-deck mix recorded to SDRAM (`80,761` frames) -> **`max_abs_err = 0 LSB`**, `mismatches = 0`, `hw_crc32 = 0x95F9F589 == ref_crc32`, `gr_min_q15 = 0x7FF9`, `max_cyc = 347 / 1500`, `i2s_underrun_cnt = 0`, `i2s_overflow_cnt = 0`.
  - **Test 3 — Hardware VU Meters, 256-pt Streaming FFT & `COM9` Poll Rate (`[MEASURED]`):**
    - `150 Hz + 4 kHz` Dual-Tone: VU `PeakA = 27,784`, `RMSA = 14,529`; Bass Kill drops `Band 0: 232 -> 192` (**`-11.29 dB`**) while keeping `4 kHz` **`Band 17: 221 -> 221` (`numpy_ref = 221`)**.
    - `80 Hz + 4 kHz` Dual-Tone: Bass Kill drops `Band 0: 223 -> 151` (**`-20.33 dB`**) while keeping `Band 17` within `0 LSB` delta.
    - `125 BPM` Musical Groove Track & Read-and-Clear Latches: `PeakML = 32,767`, `band0_peak = 235`; paused read-and-clear zeroes transient latches to `0`.
    - **Sustained Live `COM9` Telemetry Poll Rate (`[MEASURED]`):** **`58.84 Hz`** (`CMD_GET_SPECTRUM`), **`29.41 Hz`** (`CMD_GET_METERS` + `CMD_GET_SPECTRUM` pair).

![Milestone 3 Master Soft-Limiter Static Curve & Physical Silicon Capture](plots/phase5_6_soft_limiter_curve.png)

![Milestone 3 Physical Silicon 256-Point Streaming FFT vs NumPy](plots/phase5_6_hw_fft_validation.png)

---

## 6. Cross-Phase Regression Suite (`0` Regressions)

| Suite / Script | Scope & Verification | Result | Tag |
| :--- | :--- | :--- | :---: |
| [scripts/build_ref_model.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/build_ref_model.ps1) | C++20 `tangdeck_ref` CMake + `tangdeck_ref_unit_tests` (`1/1`) + `tangdeck_ref_cli selftest` | **PASS** | `[MEASURED]` |
| [test_phase1_ref_model.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tests/test_phase1_ref_model.py) | Phase 1 Python vs C++20 `tangdeck_ref` pytest (`4` tests) | **4/4 PASS** | `[MEASURED]` |
| [scripts/run_phase1_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase1_verilator.ps1) | Mixer Core RTL vs C++20 Suites A–D (`9`, `4,804`, `20,000`, `60,000` frames) | **`0-LSB` PASS** | `[SIMULATED]` |
| [scripts/run_phase2_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase2_verilator.ps1) | Phase 2 Full-Top UART + Mixer (`Test 1..4`) | **`0-LSB` PASS** | `[SIMULATED]` |
| [scripts/run_phase3b_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase3b_verilator.ps1) | EQ & Filter (`20,000` core frames + `tb_phase3b_top` Test 1..3) | **`0-LSB` PASS** | `[SIMULATED]` |
| [scripts/run_phase4a_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase4a_verilator.ps1) | GW2AR-18 JEDEC SDRAM (`15,016`-cyc init + `65,000`-cyc 4-port stress) | **PASS (`0` viol)** | `[SIMULATED]` |
| [scripts/run_phase4_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase4_verilator.ps1) | Phase 4 Full DJ Engine co-sim (`550` frames, `31` events, `crc=0x4C4FB674`, `max_cyc=336/1500`) | **`0-LSB` PASS** | `[SIMULATED]` |
| [test_phase4_hw_dj_engine.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tests/test_phase4_hw_dj_engine.py) | Physical `COM9` on flashed Milestone 3 bitstream: `4096 B` upload (`127.79 KiB/s`), readback (`19.60 KiB/s`, `0` errs), `88,509`-fr synth (`crc=0x7643CE60`), `564,111`-fr / `11.75 s` musical DJ mix (`crc=0x1367673E`, `47` events) | **`0-LSB` PASS** | `[MEASURED]` |
