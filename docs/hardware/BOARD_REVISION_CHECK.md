# Sipeed Tang Nano 20K — Board Revision & MAX98357A I2S Safety Check

## 1. Purpose
The onboard **MAX98357A** I2S Class-D mono/speaker amplifier on the Sipeed Tang Nano 20K has known **hardware revision differences** across PCB batches (`3850` vs. `3920` / `3921`). Driving the amplifier pins without verifying the exact board revision and resistor population risks bus contention, unintended continuous speaker activation, or improper shutdown/channel selection.

Accordingly, **all Phase 3 configurations leave MAX98357A pins (`51`, `54`, `55`, `56`) completely unassigned, unconstrained, and undriven** (hi-Z at FPGA default I/O configuration).

---

## 2. Documented Pin Mapping (Reference Only — UNUSED in Phase 3)

| Signal | FPGA Pin | Bank Site | Functional Role |
| :--- | :---: | :--- | :--- |
| `pa_en` / `SD_MODE#` | **51** | `IOR45A` | MAX98357A shutdown / channel selection control |
| `i2s_din` | **54** | `IOR38A` | I2S serial audio data (`SDIN`) |
| `i2s_lrck` | **55** | `IOR36B` | I2S word select / frame clock (`LRCLK`) |
| `i2s_bclk` | **56** | `IOR36A` | I2S bit clock (`BCLK`) |

---

## 3. Why Tang Nano 20K Revisions (`3850` vs. `3920`/`3921`) Differ

On the MAX98357A, `SD_MODE` is a **tri-level / analog voltage-threshold pin** (not a simple digital GPIO):
- `V(SD_MODE) < 0.16 V`: Amplifier **Shutdown** (Hi-Z / off)
- `0.16 V < V(SD_MODE) < 0.77 V` or `0.77 V..1.4 V` / `> 1.4 V`: Selects Left, Right, or `(L+R)/2` output depending on pull-up resistor value to `VDD` (`5 V` or `3.3 V`).

Across Sipeed Tang Nano 20K PCB revisions:
1. **`3850` (Early Revision):** Uses a different resistor strapping / pull-down/pull-up network on `SD_MODE` (Pin `51`), where `PA_EN` polarity/drive behavior (`3.3 V` push-pull vs. open-drain / pull-down shutdown) differs from later schematics.
2. **`3920` / `3921` (Updated Revisions):** Revised the `SD_MODE` / `PA_EN` resistor divider and `VDD` strapping around Pin `51` so standard `3.3 V` LVCMOS logic high enables `(L+R)/2` or Left channel while logic low puts the amplifier cleanly into shutdown (`SD_MODE = 0 V`).

Driving Pin `51` high against a `5 V` pull-up or wrong divider without checking the board revision can either stress the `3.3 V` FPGA bank `IOR45A` or leave the amp stuck in the wrong channel / shutdown state.

---

## 4. Mandatory Physical Verification Checklist Before Any Future I2S Bring-Up

Before constraining or driving Pins `51`, `54`, `55`, or `56` in a future phase:
1. **Inspect PCB Silkscreen:** Locate the Sipeed Tang Nano 20K revision code printed on the PCB underside/edge (`3850`, `3920`, `3921`, or newer) and record it in `docs/hardware/`.
2. **Verify Exact Schematic Revision:** Cross-reference the matching Sipeed Tang Nano 20K schematic PDF (`Tang_Nano_20K_3850_Schematic.pdf` vs. `Tang_Nano_20K_3921_Schematic.pdf`) for the MAX98357A `SD_MODE` resistor divider (`R` values connected to `VDD` / `GND` / `PIN51`).
3. **Multimeter Power-Off / Power-On Check:**
   - Measure Pin `51` idle voltage with FPGA unconfigured (or tristated) to confirm whether `SD_MODE` sits near `0 V` (pulled down) or `> 0.16 V` (pulled up toward `5 V` or `3.3 V`).
   - Confirm Pin `51` never exceeds `3.3 V` (`LVCMOS33` safe) if pulled up.
4. **Speaker Attachment Check:** Confirm an `8 Ω` / `4 Ω` speaker is safely connected to the `J1` speaker header only after software mute / ramp-in (`0`-PCM idle frames) is verified on I2S `BCLK`/`LRCK`/`DIN` pins.
