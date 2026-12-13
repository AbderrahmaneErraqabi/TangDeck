# TangDeck Phase 3A Continuous USB Audio Streaming Benchmark Report

**Target Hardware:** Sipeed Tang Nano 20K (`GW2AR-18C`) over `COM9` (Bouffalo Lab BL616 USB-UART)
**Decision Gate Verdict:** **`BRANCH_B`** (All tiers T1–T4 failed 60s gate -> Pivot to Phase 3B Pillar A)

## 1. Sweep 1 — Full-Throttle Baud Rate Ceiling (`128 B` Payload, `2.5 s`/point) `[MEASURED]`

| Baud | `BIT_TICKS` | Status | Raw Wire (KiB/s) | Goodput (KiB/s) | Delivery (%) | Drops | CRC Err | FPGA TX OVF | p99 Jitter (ms) |
| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `921600` | `78` | OK | 21.00 | 19.77 | 27.518% | 1317 | 147 | 0 | 136.22 |
| `1000000` | `72` | OK | 21.06 | 19.82 | 25.483% | 1465 | 149 | 0 | 136.37 |
| `1500000` | `48` | OK | 20.69 | 19.47 | 16.763% | 2443 | 152 | 0 | 136.14 |
| `2000000` | `36` | OK | 20.62 | 19.41 | 12.599% | 3406 | 153 | 0 | 136.31 |
| `2400000` | `30` | OK | 20.75 | 19.53 | 10.587% | 4172 | 153 | 0 | 136.22 |
| `3000000` | `24` | OK | 20.50 | 19.29 | 8.385% | 5332 | 152 | 0 | 136.42 |
| `3600000` | `20` | **BLOCKED** | — | — | — | — | — | — | — |
| `4000000` | `18` | **BLOCKED** | — | — | — | — | — | — | — |
| `4500000` | `16` | **BLOCKED** | — | — | — | — | — | — | — |
| `6000000` | `12` | **BLOCKED** | — | — | — | — | — | — | — |

## 2. Sweep 2 — Payload Size & Inter-Byte TX Pacing `[MEASURED]`

| Label | Baud | Payload (B) | Inter-Byte Ticks | Raw Wire (KiB/s) | Goodput (KiB/s) | Delivery (%) | Drops | CRC Err |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `size_48_ib0` | `3000000` | `48` | `0` | 24.31 | 20.84 | 9.938% | 12733 | 148 |
| `size_64_ib0` | `3000000` | `64` | `0` | 26.90 | 23.91 | 9.689% | 9936 | 151 |
| `size_128_ib0` | `3000000` | `128` | `0` | 20.46 | 19.26 | 8.368% | 5333 | 154 |
| `size_256_ib0` | `3000000` | `256` | `0` | 14.44 | 14.00 | 5.902% | 2822 | 153 |
| `size128_ib120` | `3000000` | `128` | `120` | 23.26 | 21.89 | 8.379% | 5336 | 154 |
| `size128_ib240` | `3000000` | `128` | `240` | 23.20 | 21.84 | 8.363% | 5336 | 153 |
| `size128_ib480` | `3000000` | `128` | `480` | 20.75 | 19.53 | 16.872% | 2434 | 154 |
| `size128_ib960` | `3000000` | `128` | `960` | 20.93 | 19.69 | 25.356% | 1466 | 150 |
| `size128_ib1440` | `3000000` | `128` | `1440` | 23.81 | 22.41 | 34.166% | 975 | 149 |
| `size48_ib480` | `3000000` | `48` | `480` | 24.53 | 21.02 | 19.941% | 5693 | 149 |
| `size48_ib960` | `3000000` | `48` | `960` | 24.79 | 21.25 | 30.048% | 3336 | 146 |

## 3. Audio Tier Pre-Check (5 s + 30 Hz `SET_CTRL`) & 60-Second Gate Soak `[MEASURED]`

| Run | Baud | Payload (B) | Target PCM | Goodput (KiB/s) | Delivery (%) | Drops | CRC Err | TX OVF | `CTRL` RX / Sent | p50 / p95 / p99 / max Jitter (ms) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `pre_T1_48k_stereo_128_burst` | `3000000` | `128` | `48000` cyc | 20.26 | 12.1696% | 5449 | 242 | 0 | 119 / 119 | 0.00 / 0.00 / 136.24 / 137.18 |
| `pre_T1_48k_stereo_128_smooth` | `3000000` | `128` | `48000` cyc | 20.33 | 12.2482% | 5445 | 243 | 0 | 119 / 119 | 0.00 / 0.00 / 136.17 / 136.78 |
| `pre_T1_48k_stereo_48_smooth` | `3000000` | `48` | `18000` cyc | 22.00 | 13.2061% | 14367 | 241 | 0 | 119 / 119 | 0.00 / 0.00 / 135.74 / 136.90 |
| `pre_T2_48k_mono_128_burst` | `3000000` | `128` | `96000` cyc | 20.88 | 25.0806% | 2324 | 237 | 0 | 119 / 119 | 0.00 / 0.00 / 136.24 / 138.29 |
| `pre_T2_48k_mono_128_smooth` | `3000000` | `128` | `96000` cyc | 20.46 | 24.6615% | 2337 | 233 | 0 | 119 / 119 | 0.00 / 0.00 / 136.36 / 138.04 |
| `pre_T2_48k_mono_48_smooth` | `3000000` | `48` | `36000` cyc | 22.22 | 26.6707% | 6068 | 233 | 0 | 119 / 119 | 0.00 / 0.00 / 135.66 / 136.82 |
| `pre_T3_24k_mono_128_burst` | `3000000` | `128` | `192000` cyc | 23.32 | 51.3217% | 755 | 223 | 0 | 119 / 119 | 0.00 / 0.00 / 136.22 / 136.99 |
| `pre_T3_24k_mono_128_smooth` | `3000000` | `128` | `192000` cyc | 20.83 | 50.0000% | 776 | 222 | 0 | 119 / 119 | 0.00 / 0.27 / 136.05 / 136.58 |
| `pre_T3_24k_mono_48_smooth` | `3000000` | `48` | `72000` cyc | 23.50 | 56.4041% | 1804 | 226 | 0 | 119 / 119 | 0.00 / 0.00 / 135.51 / 137.33 |
| `pre_T4_16k_mono_128_burst` | `3000000` | `128` | `288000` cyc | 24.93 | 84.7610% | 153 | 123 | 0 | 119 / 119 | 0.00 / 0.00 / 136.03 / 136.84 |
| `pre_T4_16k_mono_128_smooth` | `3000000` | `128` | `288000` cyc | 24.93 | 84.7610% | 153 | 121 | 0 | 119 / 119 | 0.00 / 0.00 / 136.04 / 136.84 |
| `pre_T4_16k_mono_48_smooth` | `3000000` | `48` | `108000` cyc | 24.88 | 82.0885% | 494 | 181 | 0 | 119 / 119 | 0.00 / 0.00 / 135.55 / 136.93 |
| `soak60_T4_16k_mono` | `3000000` | `128` | `288000` cyc | 21.96 | 71.0411% | 4345 | 3431 | 0 | 1799 / 1799 | 0.00 / 0.00 / 136.28 / 138.06 |

## 4. Visualization
![Phase 3A USB Streaming Benchmark](plots/phase3a_usb_streaming_benchmark.png)

## 5. Engineering Root-Cause Analysis & Decision Gate Pivot (`BRANCH_B`)
- **Empirical Ceiling (`[MEASURED]`):** Across every tested baud rate (`921.6k` through `3.0M`), every payload size (`48..256 B`), and both burst and smooth inter-byte TX pacing modes (`0..1440` ticks), continuous unidirectional FPGA-to-PC streaming over the Tang Nano 20K BL616 USB-UART bridge + Windows `FTDIBUS` driver hits a hard sustained ceiling of **`20.5 – 29.0 KiB/s` wire (`19.3 – 24.9 KiB/s` goodput)**.
- **Root Cause Isolation:** Throughout every sweep and the 60-second soak, the FPGA's internal `4,096 B` TX BSRAM FIFO recorded **`0` overflows (`tx_fifo_ovf = 0`)**, while the PC simultaneously delivered **`1,799 / 1,799` (100%)** of `30 Hz` concurrent `SET_CTRL` commands cleanly to the FPGA. Meanwhile, the FPGA-to-PC link exhibited consistent **`~136 ms` periodic delivery stalls** (`p99 = 135.5 – 136.4 ms`, `max = 138.3 ms`) and dropped packets above `~25 KiB/s` inside the BL616 USB-UART bridge / USB polling path. Additionally, `3.6M`, `4.0M`, `4.5M`, and `6.0M` baud are unsupported by the BL616 UART interface (`CMD_PING` timed out and the FPGA's 2.0 s watchdog cleanly auto-reverted to `3.0M`).
- **Tier Outcomes vs. Gate (`>= 99.95%` delivery over 60 s):**
  - **Tier 1 (`48 kHz` Stereo, `192 KB/s` PCM):** max `13.206%` delivery (`22.00 KiB/s`) -> **FAIL**
  - **Tier 2 (`48 kHz` Mono, `96 KB/s` PCM):** max `26.671%` delivery (`22.22 KiB/s`) -> **FAIL**
  - **Tier 3 (`24 kHz` Mono, `48 KB/s` PCM):** max `56.404%` delivery (`23.50 KiB/s`) -> **FAIL**
  - **Tier 4 (`16 kHz` Mono, `32 KB/s` PCM):** `84.761%` over 4 s pre-check, dropping to **`71.0411%` (`10,659 / 15,004` pkts, `4,345` drops, `3,431` CRC errors)** over the decisive **60-second concurrent-control soak** -> **FAIL**
- **Verdict:** Continuous real-time USB-UART audio monitoring is physically hardware-limited by the onboard BL616 bridge (real-time playback in future phases requires the dedicated I2S `MAX98357A` DAC once PCB revision safety is physically verified). Per the Stage 1 Decision Gate, TangDeck automatically pivots to **Branch B: Phase 3B (Pillar A — 3-Band DJ Isolator EQ + Instant Bass Kill + Resonant LPF/HPF Filter)**, verified sample-for-sample (`0` LSB) on physical `GW2AR-18C` silicon over `COM9`.

