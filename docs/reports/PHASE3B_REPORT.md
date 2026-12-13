# TangDeck Phase 3B Report — Pillar A: 3-Band DJ Isolator EQ + Bass Kill + Resonant Filter

## 1. Decision Gate Context (`BRANCH_A` -> `BRANCH_B`)
Stage 1 (`docs/reports/PHASE3A_USB_STREAMING_REPORT.md`) empirically measured the unidirectional FPGA-to-PC streaming ceiling of the Tang Nano 20K BL616 USB-UART bridge (`COM9`) across `921.6k..6.0M` baud, `48..256 B` packet sizes, and `0..1560` inter-byte pacing ticks. The BL616 bridge + `FTDIBUS` capped sustained throughput at **`20.5–29.0 KiB/s` wire (`19.3–24.9 KiB/s` goodput)** with `~136 ms` periodic delivery stalls and `0` FPGA TX FIFO overflows, failing even Tier 4 (`16 kHz mono` -> `71.0411%` delivery over the 60 s concurrent-control soak). Per the Stage 1 Decision Gate, TangDeck automatically pivoted to **Branch B: Phase 3B (Pillar A)**.

---

## 2. Board Revision Safety (`MAX98357A` Untouched)
- Created [`docs/hardware/BOARD_REVISION_CHECK.md`](../hardware/BOARD_REVISION_CHECK.md) documenting the Sipeed Tang Nano 20K `3850` vs. `3920/3921` `PA_EN`/`SD_MODE` hardware differences.
- **Pins `51, 54, 55, 56` (`MAX98357A`) remain completely unassigned, unconstrained, and undriven** across all Phase 3 RTL and constraints.

---

## 3. C++20 Golden Reference Model & Acoustic Verification

- **Specification:** [`docs/architecture/fixed_point_spec.md`](../architecture/fixed_point_spec.md) Section 7 (`fs = 48,000 Hz`, `Q1.23` audio, `Q2.30` bilinear RBJ/LR2 coefficients, 31-bit 1st-order error-feedback noise shaping, `SHIFT_K = 6` smoothers).
- **LUT Generation (`scripts/gen_phase3b_luts.py`):**
  - 5 fixed LR2 crossover biquads (`250 Hz` / `2500 Hz`, $Q = 0.5$ + 1st-order `AP_2500`) -> quantized `Q2.30` unity sum max ripple = **`0.000002 dB`**.
  - 256 resonant filter coefficient entries (`4` Q levels `{0.7071, 1.4142, 2.5, 4.0}` x `64` positions: `0..30` LPF `80 Hz..18 kHz`, `31..32` unity bypass, `33..63` HPF `40 Hz..12 kHz`).
- **Measured Reference Acoustic Metrics (`scripts/verify_phase3b_ref.py`):**
  - Flat Unity Max Ripple (`25 Hz .. 20 kHz`): **`0.00021 dB`**
  - Two-Tone Bass Kill (`80 Hz + 2 kHz`): **`-20.642 dB`** @ `80 Hz`, **`-0.1332 dB`** shift @ `2 kHz`
  - Coherent `937.5 Hz` SNR / THD+N (Flat): **`93.587 dB` / `-93.347 dB`**
  - Coherent `937.5 Hz` SNR / THD+N (Bass Kill): **`93.810 dB` / `-93.759 dB`**
  - Resonant LPF (`pos=15, Q=4.0`) Peak: **`+12.049 dB`**
  - Zero-Input Impulse Tail (Limit-Cycle Check): **`0 LSB`** steady-state
  - `ctest` (`tangdeck_ref_unit_tests`): **1/1 PASSED** (Clang 22.1.8 `-Wall -Wextra -Wpedantic -Werror`).
- **Response Plot:** [`docs/reports/plots/phase3b_eq_filter_response.png`](plots/phase3b_eq_filter_response.png)

---

## 4. Verilator 5.054 Lint & Bit-Exact Co-Simulation (`[SIMULATED]`)

Executed via `scripts/run_phase3b_verilator.ps1`:
- `--lint-only -Wall` across all 14 Phase 3B modules: **`0` warnings / `0` errors** `[SIMULATED]`.
- `tb_phase3b_eq_filter` (`dj_eq_filter_core -> mixer_core` vs. `Phase3bPipeline`):
  - **`20,000` frames** (flat unity, smooth Bass Kill & EQ sweeps, resonant Q=0..3 sweeps, overdrive clipping, 50% `out_ready` backpressure): **`max_abs_err = 0 LSB`**, exact `clips = (14200, 14037)` `[SIMULATED]`.
- `tb_phase3b_top` (full serialized `3,000,000` baud UART top `tangdeck_phase3b_top`):
  - Test 1 (`PING` `hw_id = 0x54443345` `"TD3E"`, `proto_ver = 2`, `clk = 72 MHz`): **PASSED** `[SIMULATED]`.
  - Test 2 (`CMD_SET_DECK_DSP` + corrupted-CRC `NACK` rejection): **PASSED** `[SIMULATED]`.
  - Test 3 (`120`-frame `CMD_MIX_CHUNK` sweep): **`0 LSB err`**, `clips = (71, 53)`, `crc_err = 1`, `framing_err = 0`, `fifo_ovf = 0` `[SIMULATED]`.

---

## 5. Official Gowin EDA V1.9.11.03 Build, 72 MHz STA & Volatile SRAM Flash (`[MEASURED]`)

- **Build (`scripts/build_gowin.ps1 -Phase 3b`):**
  - Logic: **`6,265 / 20,736`** (`30.2%`: `5,171` LUT + `1,094` ALU) `[MEASURED]`
  - Registers: **`3,677 / 15,750`** (`23.3%`) `[MEASURED]`
  - BSRAM: **`11 / 46`** (`23.9%` — state RAM, filter `pROM`, `xfade_lut` `pROM`, RX/TX FIFOs) `[MEASURED]`
  - DSP: **`10 / 24`** (`8` in `mixer_core` + `2` shared in time-multiplexed `dj_eq_filter_core`) `[MEASURED]`
  - rPLL: **`1 / 2`** `[MEASURED]`
- **Static Timing Analysis (`[MEASURED]`):**
  - `clk_sys` (`72.000 MHz` constraint): **`Fmax = 73.179 MHz`**, **`WNS = +0.224 ns`**, **`WHS = +0.208 ns`**, **`TNS = 0.000 ns`** (`0` violated endpoints across all clocks).
  - `clk_27m` (`27.000 MHz` constraint): `Fmax = 334.956 MHz`, `TNS = 0.000 ns`.
- **Volatile SRAM Programming (`[MEASURED]`):**
  - `scripts/program_sram_gowin.ps1 -Bitstream artifacts\gowin_phase3b_72m\impl\pnr\tangdeck_phase3b_72m.fs` (`--device GW2AR-18C --cable-index 5 --operation_index 2`): **`ExitCode = 0`**, **`Elapsed = 7.21 s`**, **`FlashWrites = 0`** (`User Code = 0x0000C178`).

---

## 6. Physical `COM9` Silicon Verification (`[MEASURED]`)

Executed `host/python/tests/test_phase3b_hw_eq_filter.py` against physical Tang Nano 20K (`COM9`, `3,000,000` baud):

| Test / Scenario | Frames / Samples | Max Error vs. `tangdeck_ref_cli` | Silicon Telemetry / Acoustic Result |
| :--- | :---: | :---: | :--- |
| `test_phase3b_ping_dsp_and_bad_crc` | Control / NACK | `—` | `hw_id=0x54443345 v2`, `crc_err_cnt=2`, `frames_mixed=0` `[MEASURED]` |
| `flat_unity` (80 Hz + 2 kHz) | `1,200` (`2,400`) | **`0 LSB`** | `clips=(0,0)`, `crc=0, fram=0, ovf=0` `[MEASURED]` |
| `bass_kill` (80 Hz + 2 kHz) | `1,200` (`2,400`) | **`0 LSB`** | **`80 Hz = -20.64 dB`**, **`2 kHz = -0.133 dB`** `[MEASURED]` |
| `eq_mid_cut_hi_boost` | `1,200` (`2,400`) | **`0 LSB`** | `clips=(0,0)` `[MEASURED]` |
| `res_lpf_q2` (`pos=14, Q=2.5`) | `1,200` (`2,400`) | **`0 LSB`** | `clips=(0,0)` `[MEASURED]` |
| `res_hpf_q3` (`pos=48, Q=4.0`) | `1,200` (`2,400`) | **`0 LSB`** | `clips=(0,0)` `[MEASURED]` |
| `test_phase3b_silicon_dj_sweep_wav` | **`24,000` (`48,000`)** | **`0 LSB`** | `clips=(392,53)`, `661.01 fps`, `8.71 KiB/s`, `p50=16.94 ms`, `0` errs `[MEASURED]` |

- **Generated WAVs (gitignored under `artifacts/audio/`):** [`phase3b_fpga_dsp_mix.wav`](../../artifacts/audio/phase3b_fpga_dsp_mix.wav), [`phase3b_ref_dsp_mix.wav`](../../artifacts/audio/phase3b_ref_dsp_mix.wav)
- **Hardware Verification Plot:** [`docs/reports/plots/phase3b_hw_verification.png`](plots/phase3b_hw_verification.png)
