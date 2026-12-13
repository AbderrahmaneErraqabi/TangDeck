# TangDeck Clocking Architecture & Hardware Extensibility Contracts

**Target Board:** Sipeed Tang Nano 20K (`GW2AR-LV18QN88C8/I7`)

---

## 1. Clocking Plan & Pin Preservation

| Clock Resource | Source / Pin | Configuration | Consumers | Status |
| :--- | :--- | :--- | :--- | :--- |
| **Onboard 27 MHz XO** | Pin `4` (`clk_27m`) | `27.000 MHz` LVCMOS33 | `rPLL #1` `CLKIN`, POR & S2 reset debounce | **Active** |
| **`rPLL #1` (`CLKOUT`)** | Internal | `IDIV=3, FBDIV=8, ODIV=8` (`PFD=9 MHz, VCO=576 MHz`) -> `72.000 MHz` (`clk_sys`) | All DSP (`dj_eq_filter_core`, `mixer_core`), UART (`3.0 Mbaud`), SDRAM controller, arbiter, BIST | **Active** |
| **`rPLL #1` (`CLKOUTP`)** | Internal | Same `72.000 MHz` VCO tap, static `PSDA_SEL` phase shift (`DYN_DA_EN="false"`) | Embedded SDRAM clock `O_sdram_clk` (empirically locked phase window) | **Active (Phase 4A+)** |
| **`rPLL #2`** | — | Uninstantiated | Reserved for dedicated low-jitter I2S audio MCLK/BCLK domain (`48.000 kHz * 256 = 12.288 MHz` or fractional `24.576 MHz` deriv.) | **100% Free** |
| **`MS5351` (`pll_clk`)** | Pins `10, 11, 13` | Controlled **exclusively via BL616** I2C (no FPGA I2C access on Tang Nano 20K PCB) | Left **unassigned / undriven** unless explicitly configured by host USB-HID/BL616 command | **Reserved / Undriven** |
| **`MAX98357A` Class-D DAC** | Pins `51, 54, 55, 56` | Board-revision dependent `PA_EN` / `SD_MODE` wiring (`3850` vs `3920/3921`, see [BOARD_REVISION_CHECK.md](file:///c:/Users/abder/Personal%20projects/TangDeck/docs/hardware/BOARD_REVISION_CHECK.md)) | Left **completely unassigned and undriven** until physical silkscreen check + Phase 4+ I2S bring-up | **Reserved / Undriven** |

### Why `MS5351` Is Not Used as an FPGA Clock Source
On the Sipeed Tang Nano 20K schematic, the `MS5351` triple-PLL clock generator's I2C bus is connected only to the BL616 USB-UART/JTAG companion MCU, not to FPGA user GPIOs. Pins `10`, `11`, and `13` (if routed on a given revision) are therefore **never driven or assumed active** by TangDeck FPGA bitstreams, guaranteeing deterministic cold-boot behavior from the `27.000 MHz` onboard crystal alone.

---

## 2. GW2AR-18 Embedded SDRAM Contract (Phase 4A+)

- **Top-Level Magic Ports (NO `.cst` entries):**
  `O_sdram_clk`, `O_sdram_cke`, `O_sdram_cs_n`, `O_sdram_cas_n`, `O_sdram_ras_n`, `O_sdram_wen_n`, `IO_sdram_dq[31:0]`, `O_sdram_addr[10:0]`, `O_sdram_ba[1:0]`, `O_sdram_dqm[3:0]`.
- **Audio Word Format:** `1 × 32-bit SDRAM word = 1 × 48 kHz Q1.15 stereo frame {R[15:0], L[15:0]}` (capacity = `2,097,152` stereo frames = **`43.69 seconds`** of uncompressed 48 kHz stereo audio at 100% utilization, or `~21.84 s` per dual deck).
- **4-Port Arbiter Allocation (`sdram_arbiter.sv`):**
  - **Port 0:** Host / BIST / DMA read/write (`1..64`-word bursts, byte-masked via `dqm[3:0]`).
  - **Port 1:** Deck A Burst Read Streamer + 256-frame BSRAM prefetch FIFO (`sdram_stream_fifo`).
  - **Port 2:** Deck B Burst Read Streamer + 256-frame BSRAM prefetch FIFO (`sdram_stream_fifo`).
  - **Port 3:** Stereo Mix Record Burst Write Streamer + 256-frame BSRAM write-back FIFO (`sdram_stream_fifo`).

---

## 3. Future Phase Expansion Contracts (Phase 4B–4D)

1. **I2S DAC Output (MAX98357A via `rPLL #2`):**
   - Pull `48.000 kHz` stereo `Q1.15` output from `mixer_core` through a 2-FF/async-FIFO CDC into the `rPLL #2` `12.288 MHz` / `3.072 MHz` BCLK domain (`BCLK = 64 * 48 kHz`, left-justified / standard I2S 16/24-bit), only after physical silkscreen verification of `SD_MODE`/`PA_EN` on pins `51, 54, 55, 56`.
2. **Real-Time FFT / VU Metering:**
   - Tap `dj_eq_filter_core` post-EQ/filter `Q1.15` and `mixer_core` master `Q1.23` streams via non-blocking `valid`-only monitor ports (never backpressures real-time audio).
   - Time-multiplexed radix-2 DIT FFT or peak/RMS envelope detector fits comfortably inside remaining BSRAM (`>= 20` blocks free) and 1–2 DSP slices with zero impact on the `1,500`-cycle `48 kHz` audio budget.
3. **Send/Insert Beat-Synced FX (Delay / Reverb / Echo):**
   - Allocate a dedicated circular buffer slice in the 8 MiB SDRAM (or Port 0 / dedicated Port 4) holding multi-second stereo `Q1.15` delay lines (`48,000 words/s` = `192 KB/s` R + `192 KB/s` W = `< 0.5%` SDRAM bandwidth).
4. **microSD Stem Loader (SPI / SDIO -> SDRAM Port 0):**
   - Stream WAV/PCM stems into SDRAM Port 0 in `64`-word (`256 B`) bursts with `Host/DMA` priority yielded whenever audio FIFOs hit urgent watermarks (`<= 64` frames read or `>= 192` frames write), guaranteeing glitch-free simultaneous playback + track loading.
