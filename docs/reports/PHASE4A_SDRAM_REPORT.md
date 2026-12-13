# Phase 4A Engineering Report: GW2AR-18 8 MiB Embedded SDRAM Controller, 4-Port Arbiter & Silicon Validation

**Target Hardware:** Sipeed Tang Nano 20K (`Gowin GW2AR-LV18QN88C8/I7`, JTAG `cable-index 5`, `COM9 @ 3,000,000 baud`)  
**Toolchain:** Official Gowin EDA Education V1.9.11.03 CLI (`gw_sh.exe`, `programmer_cli.exe --operation_index 2` volatile SRAM ONLY) + MSYS2 UCRT64 Verilator 5.054 + C++20 `tangdeck_ref`  
**Clocking Domain:** `rPLL #1` (`27.000 MHz -> 72.000 MHz` `clk_sys` on `CLKOUT`; `72.000 MHz` phase-shifted `O_sdram_clk` on `CLKOUTP`, calibrated to `135.0°`). **`rPLL #2` remains FREE.**

---

## 1. Architecture & Pin-Lock Compliance

- **Embedded 64 Mbit (8 MiB) SDR SDRAM Geometry:** `4 banks × 2,048 rows × 256 columns × 32 bits = 2,097,152` 32-bit words (`8,388,608` bytes), addressed via `{bank[1:0], row[10:0], col[7:0]}`.
- **SiP Magic Port Binding:** [tangdeck_phase4a_sdram_top.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/top/tangdeck_phase4a_sdram_top.sv) exposes `O_sdram_clk`, `O_sdram_cke`, `O_sdram_cs_n`, `O_sdram_cas_n`, `O_sdram_ras_n`, `O_sdram_wen_n`, `O_sdram_dqm[3:0]`, `O_sdram_addr[10:0]`, `O_sdram_ba[1:0]`, and `IO_sdram_dq[31:0]` with **zero entries** in [tang_nano_20k_phase4a.cst](file:///c:/Users/abder/Personal%20projects/TangDeck/constraints/tang_nano_20k_phase4a.cst). Gowin PnR automatically bound all embedded SDRAM SiP die pads and packed `83/363` I/O flip-flops.
- **Controller ([gw2ar_sdram_ctrl.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/mem/gw2ar_sdram_ctrl.sv)):** JEDEC power-up initialization (`15,000` cycles = `208.3 µs @ 72 MHz`, `PRECHARGE ALL`, `2× AUTO REFRESH`, `LMR BL=1 CL=3`), starvation-free periodic `AUTO REFRESH` (`REF_INTERVAL = 1,040` cycles = `14.44 µs < 15.625 µs`), closed-page pipelined `BL=1` burst streaming (`1–64` words/req) with transparent 256-word row/bank boundary splitting and `dqm[3:0]` byte masking.
- **4-Port Arbiter & Stream FIFOs ([sdram_arbiter.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/mem/sdram_arbiter.sv), [sdram_stream_fifo.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/mem/sdram_stream_fifo.sv)):**
  - **Port 0:** Host / BIST / DMA arbitrary R/W (`1–64` words, byte-masked).
  - **Port 1:** Deck A burst-read prefetch (`256`-word BSRAM FWFT FIFO, `LOW_WM=128`, `URGENT_LOW=64`).
  - **Port 2:** Deck B burst-read prefetch (`256`-word BSRAM FWFT FIFO, `LOW_WM=128`, `URGENT_LOW=64`).
  - **Port 3:** Stereo mix-record burst-write (`256`-word BSRAM FWFT FIFO, `HIGH_WM=32`, `URGENT_HIGH=192`).
- **Reserved Hardware Pins Untouched:** `MAX98357A` pins (`51, 54, 55, 56`) and `MS5351` pins (`10, 11, 13`) remain unassigned in `tang_nano_20k_phase4a.cst` and unused in PnR.

---

## 2. 72.000 MHz Timing Closure & Resource Utilization (`[MEASURED]`)

Baseline Phase 4A PnR had `WNS = +0.822 ns` (`76.529 MHz`) due to cross-chip BIST comparator fanout, combinational `op_limit` / `timer_cnt` compares, and combinational `tx_buf` muxing into `u_crc16`. Minimal pipelining in [tangdeck_phase4a_sdram_top.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/top/tangdeck_phase4a_sdram_top.sv) (`chk2_err` 1-cycle comparator stage, pre-decoded test-mode flags, `op_is_last` counter, pre-registered `timer_cnt` thresholds, decoupled `b_cycles_a`/`b_cycles_b` latch block, and `ST_TX_PREP -> ST_TX` 1-cycle staging) closed `clk_sys` well past `+1.500 ns`:

| Build Variant | Logic (`LUT + ALU`) | FFs | BSRAM | DSP | `rPLL` | `clk_sys` `Fmax` | `WNS` | `WHS` | `TNS` | Tag |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Phase 4A (Baseline)** | `4571 / 20736` (`4139 LUT, 432 ALU`) | `2152 / 15915` | `5 / 46` | `0` | `1 / 2` | `76.529 MHz` | `+0.822 ns` | `+0.198 ns` | `0.000 ns` | `[MEASURED]` |
| **Phase 4A (Final Calibrated Default, `135.0°`)** | `4479 / 20736` (`4047 LUT, 432 ALU`) | `2379 / 15915` (`83` IOB FF) | `5 / 46` | `0` | `1 / 2` | **`88.523 MHz`** | **`+2.592 ns`** | **`+0.198 ns`** | **`0.000 ns`** | `[MEASURED]` |

Zero setup, hold, recovery, or removal violations (`0` violated endpoints across `clk_27m`, `clk_sys`, `clk_sdram_out`, and unused PLL outputs).

---

## 3. Verilator 5.054 JEDEC Co-Simulation Gate (`[SIMULATED]`)

Executed via [run_phase4a_verilator.ps1](file:///c:/Users/abder/Personal%20projects/TangDeck/scripts/run_phase4a_verilator.ps1) against the cycle-accurate 8 MiB JEDEC behavioral model ([sdram_model_gw2ar18.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/sim/verilator/sdram_model_gw2ar18.sv)) and [tb_phase4a_sdram.cpp](file:///c:/Users/abder/Personal%20projects/TangDeck/sim/verilator/tb_phase4a_sdram.cpp):

- **Lint (`--lint-only -Wall`):** `0` warnings on `phase4a_sim_wrap` and `0` warnings on `tangdeck_phase4a_sdram_top`.
- **Test 1 (JEDEC Power-Up Init):** `init_done` and `init_verified` asserted in `15,016` cycles (`0` JEDEC violations).
- **Test 2 (Boundary & Byte-Mask Integrity):** 256-word page splits, bank-to-bank rollovers, `dqm` partial-byte masking (`0x11BB33DD`), and 21-bit address uniqueness passed (`0` violations).
- **Test 3 (`65,000`-Cycle 4-Port Audio Concurrent Stress):** `A_frames = 1,625`, `B_frames = 1,625`, `rec_written = 1,600`, `refreshes = 76`, `0` FIFO errors, `0` JEDEC violations.

---

## 4. Physical Silicon `CLKOUTP` Phase Window Calibration (`[MEASURED]`)

Swept `rPLL #1 CLKOUTP` phase (`PSDA_SEL` in `22.5°` steps = `0.868 ns @ 72.000 MHz`) and read-capture pipeline `RD_PIPE_EXTRA` on physical `GW2AR-LV18QN88C8/I7` via [test_phase4a_hw_sdram.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tests/test_phase4a_hw_sdram.py):

| `CL` | `CLKOUTP` Phase | `rd_extra` | `clk_sys` `Fmax` / `WNS` | Silicon Hardware Suite Result | Notes | Tag |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `3` | `180.0°` (`1000`) | `0` | `83.912 MHz` / `+1.972 ns` | FAIL (Tests 1–5) | `0xFFFFFFFF` Hi-Z / edge sampling | `[MEASURED]` |
| `3` | `180.0°` (`1000`) | `1` | `94.998 MHz` / `+3.362 ns` | FAIL (Tests 1–5) | `0xF7FFFBFF` on Test 1, `0xDADA0001` on Test 5 | `[MEASURED]` |
| `3` | `90.0°` (`0100`) | `0` | `89.209 MHz` / `+2.679 ns` | FAIL (Tests 1/2/3) | Test 1: `2` errs (`0x00F600`), Test 2: `126` errs, Test 3: `16,405` errs | `[MEASURED]` |
| `3` | **`112.5°` (`0101`)** | `0` | `86.455 MHz` / `+2.322 ns` | **PASS (`7 / 7`)** | `0` bit errors across full 8 MiB + 5 s 4-port stress | `[MEASURED]` |
| `3` | **`135.0°` (`0110`)** | `0` | **`88.523 MHz` / `+2.592 ns`** | **PASS (`7 / 7`)** | **Exact center of `[112.5° .. 157.5°]` passing eye (`±22.5°` / `±0.868 ns` verified margin)** | `[MEASURED]` |
| `3` | **`157.5°` (`0111`)** | `0` | `83.628 MHz` / `+1.931 ns` | **PASS (`7 / 7`)** | `0` bit errors across full 8 MiB + 5 s 4-port stress | `[MEASURED]` |

---

## 5. Physical 8 MiB Silicon Validation on `COM9` (`[MEASURED]`)

**SRAM Programming:** `scripts/program_sram_gowin.ps1` -> `--device GW2AR-18C --cable-index 5 --operation_index 2` (`ExitCode = 0`, `Elapsed = 4.75 s`, `FlashWrites = 0`).  
**Telemetry Output:** [phase4a_sdram_hw.json](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/phase4a_sdram_hw.json) (`CL = 3`, `CLKOUTP = 135.0°`, `rd_extra = 0`, `COM9 @ 3,000,000 baud`, `7 passed in 8.59 s`):

| Hardware Test | Scope / Workload | Words Transferred | Bit Errors | FIFO / UART Errors | Key Cycles / Telemetry | Tag |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Test 0 (`PING` & Init)** | Control + JEDEC status | — | `0` | `0` | `TD4A`, `72 MHz`, `init_done=1`, `pll_lock=1`, `ref=1,274,058` | `[MEASURED]` |
| **Test 1 (Full 8 MiB PRBS-32)** | `2,097,152` W + `2,097,152` R (`64W` bursts) | `4,194,304` | **`0`** | `0` / `0` | Write: `2,465,268` cyc, Read: `2,497,914` cyc | `[MEASURED]` |
| **Test 2 (Patterns & `dqm`)** | Checkerboard (4 banks), walking-1s/0s, `dqm` byte masks | `32,945` | **`0`** | `0` / `0` | `39,538` cyc | `[MEASURED]` |
| **Test 3 (Random Page/Bank Crossings)** | `32,768` random W/R bursts (`cols 240–255`, `len 1–16`) | `558,032` | **`0`** | `0` / `0` | Write: `740,324` cyc, Read: `758,788` cyc | `[MEASURED]` |
| **Test 4 (`2.0 s` Retention Soak)** | Full 8 MiB write + `144,000,000`-cyc wait + full read | `4,194,304` | **`0`** | `0` / `0` | `147,087` auto-refreshes during soak; `0` bit flips | `[MEASURED]` |
| **Test 5 (`5.0 s` 4-Port Audio Stress)** | Concurrent P1/P2 `48 kHz` read + P3 record + P0 random R/W | `106,909,437` | **`0`** | **`0`** / `0` | `360,000,000` cyc (`240,001` audio ticks, `348,299` refreshes) | `[MEASURED]` |

---

## 6. Sustained Hardware Bandwidth & Audio Headroom (`[MEASURED]`)

Measured via Test 6 on physical silicon at `clk_sys = 72.000 MHz` (`288.00 MB/s` theoretical 32-bit bus peak) against the TangDeck Phase 4 dual-deck 48 kHz playback + mix-record + control target (`638 KB/s = 0.638 MB/s`):

| Access Pattern | Workload | Measured Cycles | Sustained Throughput (`MB/s`) | Headroom vs. `0.638 MB/s` Audio Demand | Tag |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Burst Write (`64W`)** | Full `8 MiB` (`2,097,152` words) | `2,465,268` | **`245.00 MB/s`** (`244.9956`) | **`384.0×`** | `[MEASURED]` |
| **Burst Read (`64W`)** | Full `8 MiB` (`2,097,152` words) | `2,497,916` | **`241.79 MB/s`** (`241.7935`) | **`379.0×`** | `[MEASURED]` |
| **Mixed 50/50 (`32W` R/W)** | `4 MiB` (`1,048,576` words) | `1,429,872` | **`211.20 MB/s`** (`211.2006`) | **`331.0×`** | `[MEASURED]` |
| **Random Single-Word (`1W` R/W)** | `262,144` random R/W | `3,288,890` | **`22.96 MB/s`** (`22.9553`) | **`36.0×`** | `[MEASURED]` |

![Phase 4A GW2AR-18 SDRAM Sustained Bandwidth](file:///c:/Users/abder/Personal%20projects/TangDeck/docs/reports/plots/phase4a_sdram_bandwidth.png)

---

## 7. Cross-Phase Regression Status

All prior Milestone 1 components were re-verified after final Phase 4A edits (`0` regressions):
- **C++20 Reference Model (`scripts/build_ref_model.ps1`):** `tangdeck_ref_unit_tests` (`1/1`) and `tangdeck_ref_cli selftest` passed (`PASS`).
- **Phase 1 Verilator (`scripts/run_phase1_verilator.ps1`):** Suites A–D (`84,813` frames total) passed (`0 LSB` error, `0` lint warnings).
- **Phase 2 Verilator (`scripts/run_phase2_verilator.ps1`):** Full-top tests 1–4 passed (`0 LSB` error, `0` lint warnings).
- **Phase 3B Verilator (`scripts/run_phase3b_verilator.ps1`):** `tb_phase3b_eq_filter` (`20,000` frames, `0 LSB` error) and `tb_phase3b_top` tests 1–3 passed (`0` lint warnings).
- **Phase 3C Timing & 10-Min Stress:** Completed prior to Phase 4A (`WNS = +1.715 ns`, `28,800,000` frames, `0` missed deadlines; see [PHASE3C_TIMING_AND_STRESS_REPORT.md](file:///c:/Users/abder/Personal%20projects/TangDeck/docs/reports/PHASE3C_TIMING_AND_STRESS_REPORT.md)).
