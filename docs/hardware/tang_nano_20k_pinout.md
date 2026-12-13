# Sipeed Tang Nano 20K Pinout & Clocking Reference

**Board:** Sipeed Tang Nano 20K  
**FPGA:** Gowin `GW2AR-LV18QN88C8/I7` (QN88 package, 20,736 LUT4, 15,552 FFs, 46x 18Kbit BSRAM, 48x 18x18 multipliers, embedded 64Mbit SDR SDRAM)  
**USB Bridge:** Onboard Bouffalo Lab BL616 (USB-JTAG + USB-UART + MS5351 I2C controller)

---

## 1. Phase 0 Verified Pinout (USB-Only Bring-Up)

| Signal | FPGA Pin | Bank / Site | Direction (FPGA) | Polarity / Electrical | Constraints (`IO_TYPE` / `PULL_MODE`) | Notes |
| :--- | :---: | :--- | :--- | :--- | :--- | :--- |
| `clk_27m` | **4** | `LPLL1_T_in` | Input | 27.000 MHz oscillator | `LVCMOS33` / `PULL_MODE=NONE` | Dedicated PLL clock input |
| `uart_tx` | **69** | `IOT50A` | Output | Idle High (8N1) | `LVCMOS33` / `PULL_MODE=NONE DRIVE=8` | FPGA TX -> BL616 UART RX |
| `uart_rx` | **70** | `IOT44B` | Input | Idle High (8N1) | `LVCMOS33` / `PULL_MODE=UP` | BL616 UART TX -> FPGA RX |
| `led_n[0]` | **15** | `IOL47A` | Output | **Active-Low** (0 = ON) | `LVCMOS33` / `PULL_MODE=NONE DRIVE=8` | Heartbeat (1 Hz) |
| `led_n[1]` | **16** | `IOL47B` | Output | **Active-Low** (0 = ON) | `LVCMOS33` / `PULL_MODE=NONE DRIVE=8` | UART RX activity |
| `led_n[2]` | **17** | `IOL49A` | Output | **Active-Low** (0 = ON) | `LVCMOS33` / `PULL_MODE=NONE DRIVE=8` | UART TX activity |
| `led_n[3]` | **18** | `IOL49B` | Output | **Active-Low** (0 = ON) | `LVCMOS33` / `PULL_MODE=NONE DRIVE=8` | Sticky framing error |
| `led_n[4]` | **19** | `IOL51A` | Output | **Active-Low** (0 = ON) | `LVCMOS33` / `PULL_MODE=NONE DRIVE=8` | Mode bit 0 (`RAW_LOOPBACK`) |
| `led_n[5]` | **20** | `IOL51B` | Output | **Active-Low** (0 = ON) | `LVCMOS33` / `PULL_MODE=NONE DRIVE=8` | Mode bit 1 (`CMD_ONLY`) |
| `btn_s1` | **88** | `IOR30A` | Input | **Active-High** (press = 1) | `LVCMOS33` / `PULL_MODE=DOWN` | Clear sticky framing error |
| `btn_s2` | **87** | `IOR30B` | Input | **Active-High** (press = 1) | `LVCMOS33` / `PULL_MODE=DOWN` | Soft reset (hold ~20 ms) |

### Board-Revision & Physical Verification Caveats
1. **UART TX/RX Direction (Pins 69 & 70):** Standard Tang Nano 20K schematics wire FPGA Pin 69 (`UART_TX`) to BL616 RX and FPGA Pin 70 (`UART_RX`) to BL616 TX. Verify with Config A (27 MHz @ 115,200 baud) 1 KB echo sanity test before running high-speed Config B benchmarks.
2. **User Buttons S1 & S2 (Pins 88 & 87):** Tang Nano 20K schematics typically wire S1/S2 active-high (button connects pin to 3.3 V with external/internal pull-down, hence `PULL_MODE=DOWN`). However, some third-party examples assume active-low depending on revision/resistor population. Physically verify during Config A bring-up: if `btn_s2` triggers continuous soft reset at idle, invert `btn_s1`/`btn_s2` polarity or update `PULL_MODE`.
3. **LEDs 0..5 (Pins 15..20):** Wired active-low (anode tied to +3.3 V through resistor, cathode driven by FPGA).

---

## 2. Future-Phase Peripherals (Documented for Phase 1–3)

### Onboard WS2812 Addressable RGB LED
| Signal | FPGA Pin | Notes |
| :--- | :---: | :--- |
| `ws2812_din` | **79** | Single-wire 800 kHz NRZ RGB data |

### MAX98357A I2S Class-D Audio Amplifier
| Signal | FPGA Pin | Bank Site | Notes |
| :--- | :---: | :--- | :--- |
| `i2s_din` | **54** | `IOR38A` | Serial audio data |
| `i2s_lrck` | **55** | `IOR36B` | Word select / frame clock |
| `i2s_bclk` | **56** | `IOR36A` | Bit clock |
| `pa_en` (`SD_MODE#`) | **51** | `IOR45A` | Amplifier enable / shutdown control |

### MS5351 Programmable Clock Generator (BL616-Controlled)
| Signal | FPGA Pin | Notes |
| :--- | :---: | :--- |
| `ms5351_clk0` | **10** | Configurable via BL616 `pll_clk` / I2C |
| `ms5351_clk1` | **11** | Configurable via BL616 `pll_clk` / I2C (useful for exact 48 kHz * 256 = 12.288 MHz audio MCLK in Phase 1+) |
| `ms5351_clk2` | **13** | Configurable via BL616 `pll_clk` / I2C |

### MicroSD (TF) Card Slot (SPI / SDIO)
| Signal | FPGA Pin | Schematic Net | Notes |
| :--- | :---: | :--- | :--- |
| `sd_clk` | **83** | `PIN83_SDIO_CLK` | 22 Ω series damping resistor |
| `sd_cmd` | **82** | `PIN82_SDIO_CMD` | 10 kΩ pull-up to +3.3 V |
| `sd_dat0` | **84** | `PIN84_SDIO_D0` | 10 kΩ pull-up to +3.3 V |
| `sd_dat1` | **85** | `PIN85_SDIO_D1` | 10 kΩ pull-up to +3.3 V |
| `sd_dat2` | **80** | `PIN80_SDIO_D2` | 10 kΩ pull-up to +3.3 V |
| `sd_dat3` | **81** | `PIN81_SDIO_D3` | 10 kΩ pull-up to +3.3 V |

---

## 3. GW2AR-18 `rPLL` Clocking Limits & Phase 0 Configurations

From Gowin **DS226** (*GW2AR Series of FPGA Products Data Sheet*) and **UG286** (*Gowin Clock User Guide*):
- $f_{\text{PFD}} = \frac{f_{\text{CLKIN}}}{\text{IDIV}}$ where $\text{IDIV} = \text{IDIV\_SEL} + 1 \in [1, 64]$; **valid range: $3\text{ MHz} \le f_{\text{PFD}} \le 400\text{ MHz}$**.
- $f_{\text{CLKOUT}} = f_{\text{PFD}} \times \text{FBDIV}$ where $\text{FBDIV} = \text{FBDIV\_SEL} + 1 \in [1, 64]$; **valid range: $3.125\text{ MHz} \le f_{\text{CLKOUT}} \le 500\text{ MHz}$**.
- $f_{\text{VCO}} = f_{\text{CLKOUT}} \times \text{ODIV\_SEL}$ where $\text{ODIV\_SEL} \in \{2, 4, 8, 16, 32, 48, 64, 80, 96, 112, 128\}$; **valid range: $400\text{ MHz} \le f_{\text{VCO}} \le 1000\text{ MHz}$**.

| Config | `f_CLKIN` | `IDIV_SEL` (`IDIV`) | `FBDIV_SEL` (`FBDIV`) | `ODIV_SEL` | `f_PFD` | `f_VCO` | `f_CLKOUT` | Notes |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Config A (`CFG_27M`)** | 27.0 MHz | Bypass | Bypass | Bypass | — | — | **27.000 MHz** | Bare-metal sanity @ 115,200 baud (`BIT_TICKS=234`, +0.16% err) |
| **Config B (`CFG_72M`)** | 27.0 MHz | `2` (`3`) | `7` (`8`) | `8` | 9.000 MHz | 576.0 MHz | **72.000 MHz** | Nominal Phase 0 target (0.00% err at 115.2k, 1M, 1.5M, 2M, 3M, 4M; +0.16% at 921.6k) |
| **Config C96 (`CFG_96M`)** | 27.0 MHz | `8` (`9`) | `31` (`32`) | `8` | 3.000 MHz | 768.0 MHz | **96.000 MHz** | STA feasibility check; hits exact DS226 $f_{\text{PFD,min}} = 3\text{ MHz}$ (higher PLL jitter) |
