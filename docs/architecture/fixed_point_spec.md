# TangDeck Phase 1 Fixed-Point & DSP Architecture Specification

**Scope:** 2-Deck Stereo Digital DJ Mixer (`fs = 48,000 Hz`, Deck A + Deck B -> Master L/R)  
**Bit-Exact Contract:** The C++20 golden reference model (`ref_model/`) and SystemVerilog RTL (`rtl/dsp/`) implement the exact integer operations defined below so every sample and clip flag matches bit-for-bit (`0 LSB` discrepancy).

---

## 1. Fixed-Point Number Formats

| Format | Bit Width | Signedness | C++20 Type | SystemVerilog Type | Numeric Range | Unity (`1.0`) | Purpose |
| :--- | :---: | :---: | :--- | :--- | :--- | :---: | :--- |
| **`Q1.15`** | 16 | Signed | `int16_t` | `logic signed [15:0]` | $[-1.0,\; 1 - 2^{-15}]$ | `32767` (`+0.99997`) | External PCM audio I/O |
| **`Q1.23`** | 24 | Signed | `int32_t` (24-bit domain) | `logic signed [23:0]` | $[-1.0,\; 1 - 2^{-23}]$ | `8388607` (`+1.0 - 2^-23`) | Internal audio datapath |
| **`UQ1.15`** | 16 | Unsigned | `uint16_t` | `logic [15:0]` | $[0,\; 2 - 2^{-15}]$ | `32768` (`0x8000`) | Channel/Master/Xfade gains (`0..+6.02 dB`) |
| **`UQ0.16`** | 16 | Unsigned | `uint16_t` | `logic [15:0]` | $[0,\; 1 - 2^{-16}]$ | `65535` = max B | Crossfader position (`0x8000` = center) |
| **`Q10.38`** | 48 | Signed | `int64_t` (48-bit domain) | `logic signed [47:0]` | $[-512.0,\; 512 - 2^{-38}]$ | $2^{38}$ | Mixer & master MAC accumulator |
| **`Q10.23`** | 33 | Signed | `int64_t` (33-bit domain) | `logic signed [32:0]` | $[-512.0,\; 512 - 2^{-23}]$ | $2^{23}$ | Intermediate post-sum headroom stage |

### Format Conversions
- **`Q1.15 -> Q1.23`:** Exact lossless left shift by `8` (`int32_t(x_q15) << 8`).
- **`Q1.23 -> Q1.15`:** Round-to-Nearest-Even (RNE) right shift by `8`, followed by symmetric `Q1.15` saturation `[-32768, +32767]`.

---

## 2. Round-to-Nearest-Even (RNE) Specification

For any signed two's-complement integer $x$ and shift amount $S \ge 1$ (treating the low $S$ bits via unsigned bitmask):
- `guard  = (x >> (S - 1)) & 1`
- `sticky = (S > 1) ? ((x & ((1 << (S - 1)) - 1)) != 0) : 0`
- `lsb    = (x >> S) & 1`
- `round_up = guard & (sticky | lsb)`
- `y = (x >>> S) + round_up` (arithmetic right shift + `round_up`)

For unsigned integers $u$ and shift $S \ge 1$, the identical formula applies with logical right shift `u >> S`.

### Verified RNE Tie Examples ($S = 1$)
| Raw `x` | Exact Value ($x / 2$) | `x >>> 1` | `guard` | `sticky` | `lsb` | `round_up` | RNE Result |
| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `+1` | `+0.5` | `0` | `1` | `0` | `0` | `0` | **`0`** |
| `+3` | `+1.5` | `+1` | `1` | `0` | `1` | `1` | **`+2`** |
| `-1` | `-0.5` | `-1` | `1` | `0` | `1` | `1` | **`0`** |
| `-3` | `-1.5` | `-2` | `1` | `0` | `0` | `0` | **`-2`** |
| `-5` | `-2.5` | `-3` | `1` | `0` | `1` | `1` | **`-2`** |

---

## 3. Saturation Rules

- **`sat_q23(v, clip)`:**
  - If `v > 8388607` (`+2^23 - 1`): return `8388607`, set `clip = true`.
  - If `v < -8388608` (`-2^23`): return `-8388608`, set `clip = true`.
  - Otherwise: return `int32_t(v)`, `clip = false`.
- **`sat_q15(v, clip)`:**
  - If `v > 32767`: return `32767`, set `clip = true`.
  - If `v < -32768`: return `-32768`, set `clip = true`.
  - Otherwise: return `int16_t(v)`, `clip = false`.

---

## 4. Exact-Converging Parameter Smoother

Applied once per `48,000 Hz` sample tick (`tick_48k`) to `gain_a`, `gain_b`, `master_gain` (`UQ1.15`, reset default `0x8000`) and `xfade_pos` (`UQ0.16`, reset default `0x8000`), parameterized by `SHIFT_K` (default `K = 6`, time constant $\tau \approx \frac{2^6}{48000} \approx 1.33\text{ ms}$):

1. `diff = int32_t(target) - int32_t(cur)`
2. If `diff == 0`: `step = 0`
3. Else if `diff > 0`:
   - `mag = diff >> K`
   - `step = (mag == 0) ? 1 : mag`
4. Else (`diff < 0`):
   - `mag = (-diff) >> K`
   - `step = (mag == 0) ? -1 : -mag`
5. `cur_next = uint16_t(int32_t(cur) + step)`

**Guarantees:**
- Zero overshoot and strictly monotonic approach.
- Symmetric step magnitudes for upward and downward transitions.
- Exact `0-LSB` steady-state convergence within bounded sample count (for $|diff| \le 65535$ and $K = 6$, worst-case full-scale convergence takes `< 500` samples = `~10.4 ms`).

---

## 5. Equal-Power & Linear Crossfader LUT & Interpolation

- **Table Size:** `257` entries (`k = 0..256`) stored in `UQ1.15`:
  $$\text{LUT\_A}[k] = \text{round}\!\left(32768 \cdot \cos\!\left(\frac{\pi k}{512}\right)\right), \quad \text{LUT\_B}[k] = \text{round}\!\left(32768 \cdot \sin\!\left(\frac{\pi k}{512}\right)\right)$$
  - Exact endpoints: `LUT_A[0] = 32768, LUT_B[0] = 0`; `LUT_A[256] = 0, LUT_B[256] = 32768`.
  - Exact center (`k = 128`, `pos = 0x8000`): `LUT_A[128] = LUT_B[128] = 23170` ($\approx 0.707092 \approx -3.01\text{ dB}$; $2 \times (23170/32768)^2 = 0.99996$).
- **Interpolation (`pos` in `UQ0.16`):**
  - If `pos == 0xFFFF`: snap cleanly to `(xfade_a = 0, xfade_b = 32768)`.
  - **Linear Curve (`linear = true`):** `xfade_b = rne_shift_u32(pos, 1)`, `xfade_a = 32768 - xfade_b` (exact center `0x8000 -> 16384 / 16384`).
  - **Equal-Power Curve (`linear = false`):**
    - `idx  = pos >> 8` (`0..255`), `frac = pos & 0xFF` (`0..255`)
    - `xfade_a = uint16_t(int32_t(LUT_A[idx]) + rne_shift_s32((int32_t(LUT_A[idx+1]) - int32_t(LUT_A[idx])) * int32_t(frac), 8))`
    - `xfade_b = uint16_t(int32_t(LUT_B[idx]) + rne_shift_s32((int32_t(LUT_B[idx+1]) - int32_t(LUT_B[idx])) * int32_t(frac), 8))`

---

## 6. 2-Deck Stereo Mixer Signal Chain (5-Stage Stallable Pipeline, `in_valid`/`in_ready`/`out_valid`/`out_ready`)

1. Smooth `(gain_a, gain_b, master_gain, xfade_pos)` -> `(s_gain_a, s_gain_b, s_master, s_xfade)` (or bypass smoothing in `snap` mode for instant test vectors).
2. Lookup `(xfade_a, xfade_b)` (`UQ1.15`) from `s_xfade`.
3. Compute effective deck gains (`UQ1.15`, clamped to `65535`):
   - `eff_a = min(65535, rne_shift_u32(uint32_t(s_gain_a) * uint32_t(xfade_a), 15))`
   - `eff_b = min(65535, rne_shift_u32(uint32_t(s_gain_b) * uint32_t(xfade_b), 15))`
4. Up-convert Deck A/B L & R inputs: `Q1.15 -> Q1.23` (`<< 8`).
5. Per channel (`ch in {L, R}`):
   - `sum_q10_38 = int64_t(a_q23) * int64_t(eff_a) + int64_t(b_q23) * int64_t(eff_b)`  (`Q10.38`)
   - `sum_q10_23 = rne_shift_s64(sum_q10_38, 15)`  (`Q10.23`, preserves full headroom before master!)
   - `master_q10_38 = sum_q10_23 * int64_t(s_master)`  (`Q10.38`)
   - `out_q23 = sat_q23(rne_shift_s64(master_q10_38, 15), clip_q23)`  (`Q1.23`)
   - `out_q15 = sat_q15(rne_shift_s32(out_q23, 8), clip_q15)`  (`Q1.15`)
6. `clip_out = clip_q23 | clip_q15` (sticky/latched or per-channel pulse as exposed by status).
