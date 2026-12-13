# TangDeck Phase 2 Report — Physical FPGA Dual-Deck Stereo Audio Mixing

## 1. Executive Summary
Phase 2 is **fully verified** end-to-end on physical **Sipeed Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, `ID: 0x0000081B`)** silicon programmed via **volatile SRAM ONLY** (`--cable-index 5 --operation_index 2`) and exercised over `COM9` at **`3,000,000` baud**. Across **`96,000` stereo frames (`192,000` PCM `Q1.15` samples = `2.0 s @ 48 kHz`)** of dynamically automated dual-deck audio (harmonic stems + bass/transient modulation + crossfader & master gain sweep), the FPGA hardware mixer matched the C++20 `tangdeck_ref_cli` golden model with **`0` LSB maximum error** across every single sample, `0` CRC errors, `0` UART framing errors, and `0` FIFO overflows.

---

## 2. Phase 1 `mixer_core` 72 MHz Timing Hardening

### Root Cause Removed
Inspection of `artifacts/gowin_phase1_72m/impl/pnr/tangdeck_phase1_72m.tr` showed the prior `+0.116 ns` critical path chained:
1. Gowin `SSRAM (RAM16)` shift-register inference on ungated delay stages `st1a_* -> st1_*` (`~3.35 ns` read latency), plus
2. Stage 1->2 `gain * lut_gain` multiplication (`3.63 ns`) + `rne_shift_u32_15` + clamp (`~4.1 ns`) directly into Stage 3's DSP input register.

### Fix Applied ([`rtl/dsp/mixer_core.sv`](../../rtl/dsp/mixer_core.sv))
- Valid-gated `st1a_*` (`if (st0_valid)`) and `st1_*` (`if (st1a_valid)`) with `(* syn_srlstyle = "registers" *)`, eliminating all SSRAM inference.
- Split Stage 2 into Stage 2a (registered 32-bit unsigned products `st2a_eff_{a,b}_prod`) and Stage 2b (`rne_shift_u32_15` + saturation clamp).
- Split Stage 3 into Stage 3a (registered 48-bit channel MAC sums) and Stage 3b (`rne_shift_s48_15`).
- Added `ctrl_snap_now` port so `SET_CTRL reset_state` snaps smoothers deterministically in 1 clock cycle.

### Before vs. After Comparison
| Metric | Prior Phase 1 | Hardened Phase 1 (Current) | Status |
| --- | --- | --- | --- |
| Gowin STA `Fmax` (`72.000 MHz` target) | `72.607 MHz` `[MEASURED]` | **`84.282 MHz` `[MEASURED]`** | +11.675 MHz |
| `WNS` (Setup Slack) | `+0.116 ns` `[MEASURED]` | **`+2.024 ns` `[MEASURED]`** | >= +2.0 ns target met |
| `WHS` (Hold Slack) | `+0.323 ns` `[MEASURED]` | **`+0.425 ns` `[MEASURED]`** | Clean |
| `TNS` (Setup & Hold) | `0.000 ns` `[MEASURED]` | **`0.000 ns` `[MEASURED]`** | 0 violations |
| Logic / SSRAM | `1746/20736` (`12 SSRAM`) | **`1617/20736` (`0 SSRAM`)** `[MEASURED]` | -129 logic, 0 SSRAM |
| Registers / DSP / BSRAM | `695` FF, `8` DSP, `1` BSRAM | `970` FF, `8` DSP, `1` BSRAM `[MEASURED]` | Healthy |
| Verilator 5.054 (`-Wall`, Suites A–D) | `84,813` frames, `0` LSB err | **`84,813` frames, `0` LSB err** `[SIMULATED]` | `clips=(7479,7407)` |

---

## 3. Phase 2 Architecture & Full-Top Verilator Simulation

- **Protocol Specification:** [`docs/architecture/uart_protocol_v1.md`](../architecture/uart_protocol_v1.md) (`0xAA 0x55 VER CMD SEQ LEN PAYLOAD CRC16_HI CRC16_LO`). Respects the empirical BL616 `<= 64 B` response wire cap (`MAX_CHUNK_FRAMES = 12` -> `56 B` max response wire length).
- **RTL Modules:**
  - [`rtl/proto/uart_proto_v1.sv`](../../rtl/proto/uart_proto_v1.sv): atomic CRC-16/CCITT-FALSE verification prior to state mutation, `PING` (`0x01`), `SET_CTRL` (`0x02`), `MIX_CHUNK` (`0x03`), `GET_TELEMETRY` (`0x04`), `RESP_NACK` (`0xFE`), inter-byte RX timeout watchdog.
  - [`rtl/top/tangdeck_phase2_top.sv`](../../rtl/top/tangdeck_phase2_top.sv): `rPLL` (`72.000 MHz`), `reset_sync`, `uart_rx`/`uart_tx` (`BIT_TICKS = 24` -> `3,000,000` baud, `0.00%` error), `sync_fifo` (`512 B` RX + `256 B` TX in BSRAM), active-low LED indicators (`LED0` 1 Hz heartbeat, `LED1` UART activity, `LED2` clip latch, `LED3` CRC/framing/FIFO error latch, `LED4` mixer activity, `LED5` `pll_lock`).
- **Full-Top Verilator 5.054 Co-Simulation (`scripts/run_phase2_verilator.ps1` -> `sim/verilator/tb_phase2_top.cpp`):**
  - `--lint-only -Wall`: **0 warnings / 0 errors** `[SIMULATED]`.
  - Test 1 (`PING` + `LED5` lock check): **PASSED** `[SIMULATED]`.
  - Test 2 (Corrupted-CRC rejection on `SET_CTRL` & `MIX_CHUNK` -> `RESP_NACK(0x01)`, `crc_err=2`, `frames_mixed=0`, state isolated): **PASSED** `[SIMULATED]`.
  - Test 3 (Directed boundaries, RNE ties, saturation clip telemetry `clips=(2,2)`): **PASSED (`0` LSB err)** `[SIMULATED]`.
  - Test 4 (`240`-frame dynamic crossfade sweep across `N=12` chunks, smoothers ON, equal-power & linear curves): **PASSED (`0` LSB err, `clips=(1,0)`, `0` UART/CRC/FIFO errs)** `[SIMULATED]`.

---

## 4. Official Gowin EDA V1.9.11.03 Phase 2 Build, STA & SRAM Programming

- **Tool:** `C:\Gowin\Gowin_V1.9.11.03_Education_x64\IDE\bin\gw_sh.exe` via `scripts/build_gowin.ps1 -Phase 2` (`scripts/build_phase2_gowin.tcl`, `tang_nano_20k_phase2.cst`, `tang_nano_20k_phase2_72m.sdc`).
- **Resource Utilization (`[MEASURED]`):**
  - Logic: **`4,018 / 20,736`** (`19.4%`: `3,515` LUT + `503` ALU)
  - Registers: **`2,676 / 15,750`** (`17.0%`)
  - BSRAM: **`3 / 46`** (`1` `pROM` for `xfade_lut`, `2` `SDPB` for RX/TX `sync_fifo`)
  - DSP: **`8 / 24`**
  - rPLL: **`1 / 2`**
- **Static Timing Analysis (`[MEASURED]`):**
  - `clk_sys` (`72.000 MHz` constraint): **`Fmax = 80.324 MHz`**, **`WNS = +1.439 ns`**, **`WHS = +0.225 ns`**, **`TNS = 0.000 ns`** (`0` violated endpoints across all clocks).
  - `clk_27m` (`27.000 MHz` constraint): `Fmax = 337.927 MHz`, `TNS = 0.000 ns`.
- **Volatile SRAM Flash (`[MEASURED]`):**
  - Command: `scripts/program_sram_gowin.ps1 -Bitstream artifacts\gowin_phase2_72m\impl\pnr\tangdeck_phase2_72m.fs` (`--device GW2AR-18C --cable-index 5 --operation_index 2`).
  - Result: **`ExitCode = 0`**, **`Elapsed = 5.35 s`**, **`FlashWrites = 0`** (`User Code = 0x000055EA`, `Status Code = 0x00006020`).

---

## 5. Physical FPGA Audio Mixing Verification (`COM9` @ `3,000,000` baud)

Executed `host/python/tests/test_phase2_hw_mixer.py` via `host/python/.venv` (`tangdeck_ref_cli.exe` reference comparison):

| Test | Scope / Samples | Result | Telemetry / Error | Latency / Rate |
| --- | --- | --- | --- | --- |
| `test_ping_telemetry_and_bad_crc` | `PING`, `SET_CTRL`, 2 corrupted CRCs, `GET_TELEMETRY` | **PASSED** `[MEASURED]` | `hw_id=0x54443230`, `crc_err_cnt=2`, `frames_mixed=0` | `—` |
| `test_directed_boundaries_rne_and_clips` | Boundaries, RNE ties (`N=6` eq-pow, `N=12` linear), overdrive clip | **PASSED** `[MEASURED]` | `max_abs_err = 0 LSB`, exact `clips=(2,2)` | `p50_rtt = 17.09–17.21 ms` |
| `test_real_dual_deck_stereo_audio_mix_wav` | **`96,000` frames (`192,000` samples, `2.0 s @ 48 kHz`)**, smoothers ON, xfade + master sweep | **PASSED** `[MEASURED]` | **`max_abs_err = 0 LSB`**, `clips=(0,0)`, `0` CRC/framing/FIFO errs | **`688.83 frames/s`** (`9.01 KB/s`), `p50=16.97 ms`, `p95=17.28 ms`, `139.37 s` |

- **Generated WAV Artifacts (gitignored under `artifacts/audio/`):**
  - FPGA Hardware Capture: [`artifacts/audio/phase2_fpga_mix.wav`](../../artifacts/audio/phase2_fpga_mix.wav)
  - C++20 Reference Capture: [`artifacts/audio/phase2_ref_mix.wav`](../../artifacts/audio/phase2_ref_mix.wav)
- **Verification Plot:**
  - [`docs/reports/plots/phase2_hw_mix_verification.png`](plots/phase2_hw_mix_verification.png)

> [!NOTE]
> The `~17.0 ms` stop-and-wait chunk RTT is bounded by the Windows `FTDIBUS` USB latency timer (identical to Phase 0), confirming why Phase 3 live `48 kHz` real-time playback will use dedicated I2S (`MAX98357A`) / batched DMA-like streaming rather than per-packet stop-and-wait UART polling. Over `3,000,000` baud with `<= 64 B` responses, physical bit integrity across `1,285,373` wire bytes was `100.00%` error-free.

---

## 6. Readiness Status
- **Phase 0, Phase 1, and Phase 2 gates are 100% verified and closed.**
- Ready for Phase 3 (live audio output / I2S + DDR/SDRAM/control expansion).
