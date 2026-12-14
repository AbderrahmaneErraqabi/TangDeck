# Phase 4 Engineering Report: Autonomous Dual-Deck Varispeed DJ Engine, 8 MiB SDRAM Recorder & Physical Silicon Validation

**Target Hardware:** Sipeed Tang Nano 20K (`Gowin GW2AR-LV18QN88C8/I7`, JTAG `cable-index 5`, `COM9 @ 3,000,000 baud`)  
**Toolchain:** Official Gowin EDA Education V1.9.11.03 CLI (`gw_sh.exe`, `programmer_cli.exe --operation_index 2` volatile SRAM ONLY) + MSYS2 UCRT64 Verilator 5.054 + C++20 `tangdeck_ref`  
**Clocking Domain:** `rPLL #1` (`27.000 MHz -> 72.000 MHz` `clk_sys` on `CLKOUT`; `72.000 MHz` phase-shifted `O_sdram_clk` on `CLKOUTP` calibrated to `135.0°`). **`rPLL #2` remains FREE.**

---

## 1. System Architecture & Pin-Lock Compliance

- **Top-Level Integration ([tangdeck_phase4_top.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/top/tangdeck_phase4_top.sv)):** Integrates the 48.000 kHz autonomous real-time DJ audio pipeline (`1,500` clock cycles per frame @ `72.000 MHz`) with the GW2AR-18 8 MiB embedded SDRAM:
  - **Dual-Deck Varispeed Engine ([deck_engine_dual.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/dsp/deck_engine_dual.sv)):** Two independent stereo decks (`A`, `B`) reading 32-bit packed `Q1.15` stereo frames (`{R[15:0], L[15:0]}`) from SDRAM Ports 1 & 2, supporting `0.84x..1.16x` (`±16%`, `UQ8.24`) varispeed with `SHIFT_K = 6` 26-bit speed smoothers ([param_smoother.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/dsp/param_smoother.sv)), time-multiplexed 4-point Cubic Hermite interpolation (`1` shared `MULTALU36X18` DSP slice), seamless hardware loop points (`SET_LOOP`), cue points (`SET_CUE` / `JUMP_CUE`), and frame-exact seek (`SEEK`).
  - **3-Band Isolator EQ & Resonant Filter (`dj_eq_filter_core.sv`):** Per-deck 3-band LR2 isolator EQ (`250 Hz` / `2,500 Hz`), Bass Kill, and 64-position resonant LPF/HPF (`4` Q levels) sharing `2` DSP slices (`1 × MULT36X36`) and `8` BSRAM blocks.
  - **Equal-Power Stereo Mixer (`mixer_core.sv`):** `SHIFT_K = 6` smoothers for Deck A/B gains, master gain, and crossfader (`256`-entry `pROM` equal-power LUT + linear mode) using `8` DSP slices (`2 × PADD18`, `4 × MULT18X18`, `6 × MULTALU36X18`).
  - **Autonomous Mix Recorder & Event Logger ([mix_recorder.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/mem/mix_recorder.sv), [hw_event_logger.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/proto/hw_event_logger.sv)):** Streams master stereo `Q1.15` output into SDRAM Port 3 with running hardware IEEE 802.3 CRC-32 (`rec_crc32`), clean 32-word partial-burst flush on `REC_STOP`, and cycle-exact `128`-bit event logging (`1024 × 128` in `8` BSRAMs) for `0-LSB` deterministic offline replay in C++20 `tangdeck_ref_cli`.
  - **4-Port SDRAM Arbiter & UART Protocol v3 ([sdram_arbiter.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/mem/sdram_arbiter.sv), [uart_proto_v3.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/proto/uart_proto_v3.sv)):** Bulk PC-to-FPGA sector writes (up to `4,096 B` / sector with CRC-16 CCITT-FALSE NACK retry), hardware SDRAM `CRC32`, `<= 57 B` wire-capped streaming SDRAM readback and event-log download, and frame-synchronous control staging.
- **Pin-Lock & Reserved Hardware Safety ([tang_nano_20k_phase4.cst](file:///c:/Users/abder/Personal%20projects/TangDeck/constraints/tang_nano_20k_phase4.cst)):**
  - Embedded SDRAM SiP ports (`O_sdram_*`, `IO_sdram_dq`) auto-bound by Gowin PnR with **zero** `.cst` entries (`83/363` I/O FFs).
  - **`MAX98357A` pins (`51, 54, 55, 56`) and `MS5351` pins (`10, 11, 13`) remain completely unassigned, unconstrained, and undriven.**

---

## 2. 72.000 MHz Static Timing & Resource Utilization (`[MEASURED]`)

Built via [scripts/build_gowin.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/build_gowin.ps1) (`-Phase 4`, [build_phase4_gowin.tcl](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/build_phase4_gowin.tcl), [tang_nano_20k_phase4_72m.sdc](file:///c:/Users/abder/Personal%20projects/TangDeck/constraints/tang_nano_20k_phase4_72m.sdc)).

### Static Timing Analysis Summary ([tangdeck_phase4_72m.tr](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase4_72m/impl/pnr/tangdeck_phase4_72m.tr))

| Clock Domain | Constraint | Actual `Fmax` | `WNS` (Setup) | `WHS` (Hold) | `TNS` (Setup / Hold) | Violated Endpoints | Tag |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`clk_sys` (`u_rpll/CLKOUT`)** | `72.000 MHz` (`13.889 ns`) | **`83.146 MHz`** | **`+1.862 ns`** | **`+0.210 ns`** | **`0.000 ns / 0.000 ns`** | `0 / 0` | `[MEASURED]` |
| **`clk_27m`** | `27.000 MHz` (`37.037 ns`) | `428.369 MHz` | — | — | `0.000 ns / 0.000 ns` | `0 / 0` | `[MEASURED]` |
| **`clk_sdram_out` / `CLKOUTD` / `CLKOUTD3`** | `72.0 / 36.0 / 24.0 MHz` | — | — | — | `0.000 ns / 0.000 ns` | `0 / 0` | `[MEASURED]` |

- Worst-case setup path: `+1.862 ns` (`u_eq_filter/acc_40_s0/Q -> u_eq_filter/mem_y1_mem_y1_0_0_s/DI[6]`, `9` logic levels). `0` falling endpoints, `0` setup/hold violations (`41,296` paths / `19,685` endpoints analyzed).

### Device & Per-Module Utilization ([tangdeck_phase4_72m.rpt.txt](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase4_72m/impl/pnr/tangdeck_phase4_72m.rpt.txt), [tangdeck_phase4_72m_syn_rsc.xml](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase4_72m/impl/gwsynthesis/tangdeck_phase4_72m_syn_rsc.xml))

| Resource / Module | Logic (`LUT + ALU` / `SSRAM`) | Registers (`FF`) | BSRAM | DSP Primitives | Tag |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Total Device (`GW2AR-18C`)** | **`12,333 / 20,736`** (`60%`: `9,028` LUT, `3,173` ALU, `22` SSRAM) | **`6,204 / 15,915`** (`39%`: `6,121` Logic, `83` IOB) | **`23 / 46`** (`50%`: `4` SP, `14` SDPB, `5` pROM) | **`11 / 24`** (`46%`: `2` PADD18, `4` MULT18X18, `1` MULT36X36, `7` MULTALU36X18) | `[MEASURED]` |
| `u_decks` (`deck_engine_dual`) | `1,626` LUT, `824` ALU | `1,405` | `0` | `1` (`MULTALU36X18`) | `[MEASURED]` |
| `u_eq_filter` (`dj_eq_filter_core`) | `1,430` LUT, `726` ALU | `827` | `8` | `2` (`1 × MULT36X36`) | `[MEASURED]` |
| `u_mix` (`mixer_core` + `xfade_lut`) | `1,076` LUT, `467` ALU | `764` | `1` | `8` (`2 × PADD18`, `4 × MULT18X18`, `6 × MULTALU36X18`) | `[MEASURED]` |
| `u_arbiter` + `u_sdram_ctrl` | `1,321` LUT, `556` ALU | `930` | `3` | `0` | `[MEASURED]` |
| `u_recorder` + `u_ev_log` + `u_perf` | `549` LUT, `31` ALU | `287` | `8` | `0` | `[MEASURED]` |
| `u_proto` + UART RX/TX + `u_tx_fifo` | `2,868` LUT, `252` ALU, `22` SSRAM | `1,749` | `3` | `0` | `[MEASURED]` |

- **rPLL Utilization:** `1 / 2` (`50%` — `rPLL #2` free). **I/O Ports:** `11 / 66` (`17%`).

---

## 3. Verilator 5.054 Full-System Co-Simulation Gate (`[SIMULATED]`)

Executed via [scripts/run_phase4_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase4_verilator.ps1) ([phase4_full_sim_wrap.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/sim/sv/phase4_full_sim_wrap.sv) + [tb_phase4_full.cpp](file:///c:/Users/abder/Personal%20projects/TangDeck/sim/verilator/tb_phase4_full.cpp) against the JEDEC 8 MiB SDRAM model and C++20 `Phase4Engine`):
- **Lint (`--lint-only -Wall`):** **`0` warnings / `0` errors** across all 22 modules `[SIMULATED]`.
- **Full UART + SDRAM + DJ Engine Co-Sim (`tb_phase4_full`):**
  - `CMD_PING`: `proto=v3, clk=72 MHz, sdram_ok=1, max_sector=4096 B` `[SIMULATED]`.
  - CRC fault-injection NACK retry + dual-track upload (`CRC32 A=0xF0E61E76, B=0x87685FD0`) + streaming readback: **PASS** `[SIMULATED]`.
  - Dynamic dual-deck varispeed (`1.08x -> +16%`, `0.92x -> -16%`), loop (`150..320`), cue jump, Bass Kill + resonant filter, crossfade, and partial-burst `REC_STOP` flush (`550` frames, `31` events): **`max_abs_err = 0 LSB`**, `mismatches = 0`, `ref_crc = 0x4C4FB674 == hw_crc = 0x4C4FB674`, `max_cyc = 336 / 1500`, `0` JEDEC violations, `0` FIFO errors `[SIMULATED]`.

---

## 4. Volatile SRAM Programming (`[MEASURED]`)

Executed via [scripts/program_sram_gowin.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/program_sram_gowin.ps1):
- **Command:** `programmer_cli.exe --device GW2AR-18C --cable-index 5 --operation_index 2 --fsFile "...\tangdeck_phase4_72m.fs"`
- **Result (`[MEASURED]`):** `ExitCode = 0`, `Elapsed = 5.26 s` (`Cost 4.94 second(s)`), **`FlashWrites = 0`**, `User Code = 0x0000E926`, `Status Code = 0x00006020`.

---

## 5. Physical `COM9` Validation — Benchmark 1: PC-to-FPGA Bulk Upload & Fault Recovery (`[MEASURED]`)

Executed via [test_phase4_hw_dj_engine.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tests/test_phase4_hw_dj_engine.py) (`COM9 @ 3,000,000 baud`; telemetry saved in [phase4_hw_results.json](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/phase4_hw_results.json)):
- **Hardware Ping:** `magic = "TD4\x00"`, `proto_ver = 3`, `phase = 64`, `clk_mhz = 72`, `sdram_ok = 1`, `max_sector_bytes = 4096`, `tx_max_payload = 48` `[MEASURED]`.
- **Intentional CRC-16 Fault-Injection Retry Recovery:** Corrupted `CMD_SDRAM_WRITE_SECTOR` rejected with `RSP_NACK (BAD_CRC = 0x01)` without mutating SDRAM; valid retry cleanly updated SDRAM `[MEASURED]`.
- **Sector Size Upload Sweep & Streaming Readback:**

| Sector Size | Payload | Elapsed | Effective Goodput | Wire Rate | Retries | HW SDRAM `CRC32` | Tag |
| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `64 B` | `128.0 KiB` | `34.8283 s` | `3.68 KiB/s` | `4.65 KiB/s` | `0` | `0xAA465AEA` | `[MEASURED]` |
| `256 B` | `256.0 KiB` | `17.4054 s` | `14.71 KiB/s` | `15.68 KiB/s` | `0` | `0xBE63C200` | `[MEASURED]` |
| `512 B` | `256.0 KiB` | `8.7017 s` | `29.42 KiB/s` | `30.40 KiB/s` | `0` | `0xD27D7667` | `[MEASURED]` |
| `1024 B` | `256.0 KiB` | `4.3504 s` | `58.84 KiB/s` | `59.82 KiB/s` | `0` | `0xC85FA23A` | `[MEASURED]` |
| `2048 B` | `256.0 KiB` | `2.1752 s` | `117.69 KiB/s` | `118.67 KiB/s` | `0` | `0x04D76D1E` | `[MEASURED]` |
| **`4096 B`** | **`256.0 KiB`** | **`2.1462 s`** | **`119.28 KiB/s`** | **`119.78 KiB/s`** | **`0`** | **`0x0564C196`** | `[MEASURED]` |
| **Streaming Readback (`512W` windows)** | **`256.0 KiB`** | — | **`19.60 KiB/s`** | — | `0` bit errs | Exact match | `[MEASURED]` |

![Phase 4 PC-to-FPGA Upload & Readback Benchmark](plots/phase4_pc_upload_benchmark.png)

---

## 6. Physical `COM9` Validation — Test 2: Deterministic Synthetic Dual-Deck `0-LSB` Proof (`[MEASURED]`)

- **Workload:** `1.0 s` (`48,000`-frame) stereo multi-tone stems uploaded to SDRAM, exercising `1.00x / 0.95x` initial rates, `+16%` / `-16%` smooth ramps, Deck A Bass Kill + resonant filter (`pos=44, Q=2`), `6,000..14,000` loop, Deck B cue jump (`8,000`), and equal-power crossfade `0x2000 -> 0xD000`.
- **Measured Silicon Result:**
  - Recorded Frames: **`88,527`** (`31` logged 128-bit hardware events) `[MEASURED]`
  - Max Error vs. C++20 `tangdeck_ref_cli replay-session`: **`0 LSB`** (`mismatched_frames = 0`) `[MEASURED]`
  - CRC-32 Match: `hw_crc32 = 0xB5FE3E9F == ref_crc32 = 0xB5FE3E9F` (`clip_l = 0, clip_r = 4`) `[MEASURED]`
  - Timing & Health: `max_cyc = 336 / 1500` (`22.4%` frame budget), `err_flags = 0`, `rec_ovf = 0`, `ev_ovf = 0`, `underrun_a = 0`, `underrun_b = 0` `[MEASURED]`

---

## 7. Physical `COM9` Validation — Test 3: Real Musical Stereo Dual-Deck Live DJ Session (`[MEASURED]`)

- **Stems & Upload:** Synthesized `10.0 s` (`480,000`-frame) `48 kHz` stereo stems — Deck A (`125 BPM` kick/snare/hi-hat/saw bass) uploaded at **`120.09 KiB/s`**, Deck B (`128 BPM` detuned pad chords + 16th stereo arpeggio, beatmatched down to `125 BPM` at `0.9765625x`) uploaded at **`122.63 KiB/s`** (both verified against SDRAM `CRC32` after `20.0 kHz` Kaiser pre-filter).
- **Live Choreography:** Deck A intro -> Deck B synced entry with Bass Kill + resonant HPF sweep (`48 -> 44 -> 40 -> 36`) -> center bass swap (B Bass Kill OFF, A Bass Kill ON) + `+4%` tempo push (`1.04x` & `0.9765625 * 1.04x`) -> Deck A `0.5 s` loop roll (`96,000..120,000`) -> full crossfade to Deck B + resonant LPF sweep (`22 -> 26 -> 32`).
- **Measured Silicon Result:**
  - Recorded Mix: **`564,107` frames (`11.752 s @ 48 kHz`)**, **`47` hardware events** `[MEASURED]`
  - Max Error vs. C++20 `tangdeck_ref_cli`: **`0 LSB`** (`mismatched_frames = 0`) `[MEASURED]`
  - CRC-32 Match: **`hw_crc32 = 0x919832D2 == ref_crc32 = 0x919832D2`** (`clip_l = 8, clip_r = 9`) `[MEASURED]`
  - Timing & Health: **`max_cyc = 336 / 1500`** (`0` errors, `0` overflows, `0` underruns) `[MEASURED]`
- **Generated Audio Artifacts (gitignored under `artifacts/audio/`):**
  - Hardware SDRAM Capture: [phase4_hw_dj_mix.wav](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/audio/phase4_hw_dj_mix.wav)
  - C++20 Reference Replay: [phase4_ref_dj_mix.wav](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/audio/phase4_ref_dj_mix.wav)

![Phase 4 Physical Silicon Live DJ Session](plots/phase4_hw_dj_session.png)

---

## 8. Varispeed Interpolation & Anti-Aliasing Analysis (`[SIMULATED]`)

Full quantitative analysis comparing ZOH, Linear, and fixed-point 4-point Cubic Hermite (`hermite4_q15`) across `0.84x`, `1.00x`, and `1.16x` is documented in [varispeed_interpolation_analysis.md](file:///c:/Users/abder/Personal%20projects/TangDeck/docs/architecture/varispeed_interpolation_analysis.md) (`4096`-point 4-term Blackman-Harris FFT via [analyze_varispeed_interp.py](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/analyze_varispeed_interp.py)):
- At `1 kHz` (`1.16x`), 4-pt Cubic Hermite achieves **`-0.000 dB` droop / `97.49 dB` SFDR** (vs. `70.32 dB` Linear, `36.95 dB` ZOH) `[SIMULATED]`.
- At `5 kHz` (`1.16x`), droop improves from `-0.311 dB` (Linear) to **`-0.019 dB`** with **`53.15 dB` SFDR** (`+12.2 dB` over Linear) `[SIMULATED]`.
- At `1.00x` (`0x01000000`), `hermite4_q15` evaluates `0-LSB` exact passthrough across `1–20 kHz` `[SIMULATED]`.
- Fold-over boundary at `1.16x` (`f_fold = 20,689.66 Hz`) is mitigated before upload by the optional `127`-tap Kaiser-windowed sinc low-pass FIR (`f_c = 20.0 kHz`, `beta = 8.6`) in [tangdeck_wav_tool.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tangdeck_wav_tool.py).

![Varispeed Interpolation Comparison](plots/phase4_varispeed_interpolation.png)

---

## 9. Cross-Phase Regression Status (`[SIMULATED]`)

All prior Milestone 1 and Phase 4A suites were re-executed after final RTL edits with **zero regressions**:

| Verification Suite | Scope / Outcome | Tag |
| :--- | :--- | :--- |
| **C++20 `ctest` (`tangdeck_ref_unit_tests`)** | `1/1` passed (`0.07 s`) + `tangdeck_ref_cli.exe selftest` (`PASS`) | `[SIMULATED]` |
| **Phase 1 Python ([test_phase1_ref_model.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tests/test_phase1_ref_model.py))** | `4/4` passed (`1.85 s`) | `[SIMULATED]` |
| **Phase 1 Verilator ([run_phase1_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase1_verilator.ps1))** | `0` lint warnings; Suites A–D (`84,813` frames, `0 LSB` error, `clips=(7479,7407)`) | `[SIMULATED]` |
| **Phase 2 Verilator ([run_phase2_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase2_verilator.ps1))** | `0` lint warnings; `tb_phase2_top` Tests 1–4 (`0 LSB` error, `crc_err=2`) | `[SIMULATED]` |
| **Phase 3B Verilator ([run_phase3b_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase3b_verilator.ps1))** | `0` lint warnings; `tb_phase3b_eq_filter` (`20,000` frames, `0 LSB`) + `tb_phase3b_top` Tests 1–3 | `[SIMULATED]` |
| **Phase 4A Verilator ([run_phase4a_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase4a_verilator.ps1))** | `0` lint warnings; Tests 1–3 (`15,016`-cyc init, `65,000`-cyc 4-port stress, `0` FIFO/JEDEC errors) | `[SIMULATED]` |
