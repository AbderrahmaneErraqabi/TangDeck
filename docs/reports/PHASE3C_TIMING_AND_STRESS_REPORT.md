# Phase 3C Engineering Report: 72.000 MHz Timing Hardening & 10-Minute (28.8M-Frame) Autonomous Stress Test

**Target Hardware:** Sipeed Tang Nano 20K (`Gowin GW2AR-LV18QN88C8/I7`, JTAG `cable-index 5`, `COM9 @ 3,000,000 baud`)  
**Toolchain:** Official Gowin EDA Education V1.9.11.03 CLI (`gw_sh.exe`, `programmer_cli.exe --operation_index 2` volatile SRAM ONLY) + MSYS2 UCRT64 Verilator 5.054 + C++20 `tangdeck_ref`  
**Clocking Domain:** Single `clk_sys = 72.000 MHz` (`13.889 ns` period, `rPLL #1 CLKOUT`, `rPLL #2` unused)

---

## 1. Critical Path Optimization & Timing Hardening (`[MEASURED]`)

Inspection of `tangdeck_phase3b_72m.tr` identified two bottlenecks limiting Phase 3B to `WNS = +0.224 ns` (`73.179 MHz`):
1. **`param_smoother.sv` (14 LUT levels, `+0.224 ns`):** Sequential `target - cur -> abs -> shift -> +/- cur` combinational chain feeding directly into downstream latch registers (`st0_*`, `lat_*`).
   - **Fix (0-latency, 0-LSB bit-exact):** Computed `diff_up = target - cur` and `diff_dn = cur - target`, `step_up`/`step_dn`, and `val_up`/`val_dn` in parallel, selecting the final step with a single mux.
2. **`dj_eq_filter_core.sv` (`+0.315 ns`):** `step_cnt` decode feeding unpipelined DSP multiplier inputs (`tSu = 4.019 ns`).
   - **Fix (bit-exact):** Inserted 1-cycle multiplier input registers `mul_a_reg` and `mul_b_reg` ahead of `mul_p` (allowing Gowin to pack internal DSP input registers) and shifted `ST_BQ` (`step 0..8`) and `ST_EQ` (`step 0..5`) schedules accordingly.
3. **`phase3c_stim_gen.sv`:** Registered all deterministic DJ control outputs on frame step (`next_idx = frame_idx[10:0] + 11'd1`) so stimulus automation adds zero combinational levels before `param_smoother`.

| Build Variant | Logic (LUT / ALU) | FFs | BSRAM | DSP | `clk_sys` `Fmax` | `WNS` | `WHS` | `TNS` | Tag |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Phase 3B (Baseline)** | `6265 / 20736` (`-`) | `3677 / 15750` | `11 / 46` | `10 / 24` | `73.179 MHz` | `+0.224 ns` | `+0.208 ns` | `0.000 ns` | `[MEASURED]` |
| **Phase 3B (Hardened)** | `6391 / 20736` (`4945 LUT, 1446 ALU`) | `3677 / 15750` | `11 / 46` | `10 / 24` | **`81.211 MHz`** | **`+1.575 ns`** | `+0.321 ns` | `0.000 ns` | `[MEASURED]` |
| **Phase 3C Stress Top** | `5777 / 20736` (`4512 LUT, 1265 ALU`) | `3208 / 15750` | `11 / 46` | `10 / 24` | **`82.145 MHz`** | **`+1.715 ns`** | `+0.225 ns` | `0.000 ns` | `[MEASURED]` |

Both hardened Phase 3B (`+1.575 ns`) and Phase 3C (`+1.715 ns`) exceed the `>= +1.500 ns` setup slack target cleanly with zero hold or setup violations (`TNS = 0.000 ns`), zero regression across Phase 1/2/3B Verilator/C++20 suites, and `rPLL #2` left free.

---

## 2. Verilator 5.054 Bit-Exact Digest Gate (`[SIMULATED]`)

Executed via `scripts/run_phase3c_verilator.ps1` (`--lint-only -Wall`: `0` warnings) comparing [tangdeck_phase3c_stress_top.sv](file:///c:/Users/abder/Personal%20projects/TangDeck/rtl/top/tangdeck_phase3c_stress_top.sv) against C++20 `Phase3bPipeline` (`tangdeck_ref`):

| Test Gate | Mode | Frames | Latency (`[min,max]` cyc) | Initiation Interval (`[min,max]` cyc) | Busy % | Clip Count `(L, R)` | Output IEEE CRC-32 | Missed Deadlines | Tag |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **PING** | Control | — | — | — | — | — | `TD3C ver=3 72MHz budget=1500` | — | `[SIMULATED]` |
| **Paced 48 kHz Digest** | `burst=0` | `4,800` | `[242, 254]` | `[1500, 1500]` | `16.9176%` | `(3314, 3297)` | **`0xACCD1326`** (Exact Match) | **`0`** | `[SIMULATED]` |
| **Continuous Burst** | `burst=1` | `128` | `—` (overlapped) | `[245, 245]` | — | exact match | **`0x95793998`** (Exact Match) | **`0`** | `[SIMULATED]` |

---

## 3. Physical Silicon Execution & 10-Minute Stress Soak (`[MEASURED]`)

**SRAM Programming:** `scripts/program_sram_gowin.ps1` -> `--device GW2AR-18C --cable-index 5 --operation_index 2` (`ExitCode = 0`, `Elapsed = 5.35 s`, `FlashWrites = 0`).  
**Verification Script:** `host/python/scripts/run_phase3c_stress_hw.py` against physical `COM9 @ 3,000,000 baud` ([phase3c_stress_hw.json](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/phase3c_stress_hw.json)).

### 3.1 Short Deterministic Silicon Gates (`[MEASURED]`)
1. **`4,800`-frame (`0.1 s @ 48 kHz`) Paced Silicon Run:**
   - `frame_count = 4,800`, `missed_deadlines = 0`, `uart_err_cnt = 0`
   - `min_lat = 242` cyc (`EQ bypass` regimes 7 & 9), `max_lat = 254` cyc (`full 3-band EQ + Filter + Mixer`), `ii = [1500, 1500]` cyc
   - `clips = (3314, 3297)`, `out_crc32 = 0xACCD1326` — **100% bit-exact (`0 LSB`) match** to Verilator & C++20 `tangdeck_ref`.
2. **`10,000`-frame Continuous Back-to-Back Burst Run:**
   - `frame_count = 10,000`, `missed_deadlines = 0`, `ii = [233, 245]` cycles
   - Peak sustained throughput: `72.000 MHz / 245 = 293.88 kHz` (`6.12×` 48 kHz real-time budget), `clips = (6906, 6868)`, `out_crc32 = 0x36E591F8` (exact match to `tangdeck_ref`).

### 3.2 Autonomous 10-Minute (`28,800,000`-Frame) Stress Soak (`[MEASURED]`)

| Metric | Value | Notes |
| :--- | :--- | :--- |
| **Target / Processed Frames** | **`28,800,000`** | Continuous `48.000 kHz` pacing (`1,500` cyc/frame) |
| **Missed Deadlines** | **`0`** | Zero missed 48 kHz audio ticks across 600.143 s |
| **UART Framing / CRC Errors** | **`0`** | Continuous 10 s `POLL_STATUS` telemetry on `COM9` |
| **Latency `[min, max]`** | **`[242, 254]` cycles** | `3.36 µs – 3.53 µs` @ `72.000 MHz` |
| **Initiation Interval `[min, max]`** | **`[1500, 1500]` cycles** | Zero jitter at `48.000 kHz` sample boundary |
| **Total Busy Cycles** | `7,300,800,000` | `253.50` avg cycles / frame |
| **Total Idle Cycles** | `35,899,198,743` | **`1,246.50` avg free headroom cycles / frame (`83.100%` idle)** |
| **DSP Pipeline Utilization** | **`16.900%`** | `~5.92×` real-time headroom for future Phase 4 FX / FFT / I2S |
| **Wall-Clock Elapsed / Crystal Drift** | `600.143 s` (`-238.8 ppm` vs host) | Nominal `27.000 MHz` oscillator stability including serial polling RTT |
| **Cumulative Clip Counts `(L, R)`** | `(19,582,480, 19,569,231)` | Exercises full saturation + noise-shaping paths across all 16 regimes |
| **Final Output IEEE CRC-32** | **`0xE75923C3`** | Deterministic hardware signature |

![Phase 3C 10-Min Stress Telemetry](file:///c:/Users/abder/Personal%20projects/TangDeck/docs/reports/plots/phase3c_stress_telemetry.png)

**Verdict:** Phase 3C closes all timing, cycle-budget, and endurance gates with **`0` missed deadlines across 28.8M stereo frames** and **`83.100%` cycle headroom** remaining inside the `72.000 MHz` `clk_sys` budget.
