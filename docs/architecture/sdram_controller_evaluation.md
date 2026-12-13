# GW2AR-18 Embedded SDRAM Controller Evaluation

**Target Device:** Gowin `GW2AR-LV18QN88C8/I7` (Sipeed Tang Nano 20K)  
**Embedded Memory Geometry:** 64 Mbit (8 MiB) internal SDR SDRAM — 4 banks × 2,048 rows (11-bit `A[10:0]`) × 256 columns (8-bit `A[7:0]`) × 32-bit `IO_sdram_dq[31:0]` = `2,097,152` 32-bit words (`8,388,608` bytes).  
**Inspected Toolchain Version:** Gowin EDA Education V1.9.11.03 (`C:\Gowin\Gowin_V1.9.11.03_Education_x64\IDE\ipcore\`).

---

## 1. Read-Only Inspection of Official Gowin SDRAM IP Cores

Inspection of the local Gowin V1.9.11.03 `ipcore/` installation revealed two SDRAM controller packages:

1. **`SDRC_EXT` (`C:\Gowin\Gowin_V1.9.11.03_Education_x64\IDE\ipcore\SDRC_EXT\`)**
   - Top wrapper: `data/SDRAM_controller_top_SIP.v` (unencrypted port shim delegating to macro-named `sdrc_top`).
   - Core RTL (`data/sdrc_top.v`, `data/sdrc_control_fsm.v`, `data/sdrc_autorefresh.v`, `data/sdrc_user_interface.v`, `data/top_defines.v`): **IEEE 1735 encrypted** (`pragma protect begin_protected`, `encrypt_agent="GOWIN"`, RSA key `GWK2021-01` + `aes128-cbc`).
   - Configuration relies on GUI IP Core Generator (`SDRC_EXT.dll` + `sdrcexternal.ipspec`) to materialize `top_defines.v` / `sdrc_defines.v` and instance wrappers.

2. **`SDRC_HS` (`C:\Gowin\Gowin_V1.9.11.03_Education_x64\IDE\ipcore\SDRC_HS\`)**
   - Top wrapper: `data/SDRAM_Controller_HS_Top.v`.
   - Core RTL (`data/sdrc_hs_top.vp`): **IEEE 1735 encrypted** (`GOWIN Encrypt Version 2.0`, RSA + AES-128-CBC).
   - Generated via GUI IP Core Generator (`SDRC_HS.dll` + `sdrc_hs.ipspec`).

Neither core provides cleartext RTL for independent lint, formal/timing verification, or open-source Verilator simulation.

---

## 2. Architectural Trade-Off Matrix

| Criterion | Gowin Vendor IP (`SDRC_EXT` / `SDRC_HS`) | Custom Open-Source SV (`gw2ar_sdram_ctrl.sv`) |
| :--- | :--- | :--- |
| **Source Visibility & Licensing** | Encrypted IEEE 1735 (`aes128-cbc`), Gowin-proprietary only | 100% cleartext SystemVerilog (IEEE 1800-2017 subset), zero vendor lock-in |
| **Verilator 5.054 Simulation** | **Blocked** (Verilator cannot parse Gowin RSA-encrypted `.v`/`.vp`) | **Full `--lint-only -Wall` clean** + strict JEDEC behavioral co-sim |
| **Headless CLI Reproducibility (`gw_sh.exe`)** | Requires pre-generated GUI `.ipc`/wrapper files (`SDRC_*.dll`) | Pure parameterized SV + Tcl; zero GUI artifacts |
| **Clocking & CDC Complexity** | Fixed user/SDRAM interface assumptions | Single canonical `72.000 MHz` `clk_sys` domain + `rPLL #1 clkoutp` phase-shifted `O_sdram_clk` (0 CDC FIFOs) |
| **Page / Row Boundary Splitting** | User must manually avoid crossing 256-word column boundaries | Automatic in-controller split (`col 255 -> PRE -> next row col 0 -> ACT`), safe `1..64` word bursts anywhere |
| **4-Port DJ Audio Integration** | External arbiter wrapper needed around Gowin handshakes | Purpose-built `sdram_arbiter.sv` + BSRAM `sdram_stream_fifo.sv` (Host + Deck A + Deck B + Mix Record) |
| **Silicon Phase/CL Margin Tuning** | Fixed IP assumptions | Parameterized `CAS_LATENCY` (`2`/`3`), `RD_PIPE_EXTRA`, and `rPLL PSDA_SEL` phase sweep |

---

## 3. Decision & Justification

**Selected Architecture:** Custom open-source SystemVerilog controller (`rtl/mem/gw2ar_sdram_ctrl.sv`) paired with 256-word BSRAM stream FIFOs (`rtl/mem/sdram_stream_fifo.sv`) and a watermark-aware 4-port round-robin arbiter (`rtl/mem/sdram_arbiter.sv`).

### Key Design Choices
1. **72.000 MHz Single-Clock Domain (`0` CDC):** Both controller state machine and 4-port audio/host clients run on `rPLL #1 CLKOUT` (`72.000 MHz`, `T = 13.889 ns`). `O_sdram_clk` is driven from `rPLL #1 CLKOUTP` at the verified silicon phase shift (`180°` / `225°` / `270°` / `135°` empirically locked on hardware), preserving `rPLL #2` completely free for future Phase 4+ I2S audio clocking.
2. **Magic SiP Port Binding:** Top-level uses Gowin's exact internal package port names (`O_sdram_clk`, `O_sdram_cke`, `O_sdram_cs_n`, `O_sdram_cas_n`, `O_sdram_ras_n`, `O_sdram_wen_n`, `IO_sdram_dq[31:0]`, `O_sdram_addr[10:0]`, `O_sdram_ba[1:0]`, `O_sdram_dqm[3:0]`) with **zero entries** in `.cst`, binding cleanly to the GW2AR-18 SiP die.
3. **Closed-Page Burst Policy (`BL = 1`, Sequential Pipelined `READ`/`WRITE`):** Issuing back-to-back single-beat column commands (`tCCD = 1` clk) under an active row streams at full `1 word/clk` (`288 MB/s` peak) for arbitrary `1..64`-word bursts, supports per-word `dqm[3:0]` byte enables, avoids burst-terminate edge cases, and closes the active bank immediately after each burst so `AUTO REFRESH` (`<= 14.44 µs < 15.0 µs`) is never blocked or complex.
4. **Address Map `{bank[1:0], row[10:0], col[7:0]}`:** Keeps 256-word (`1 KiB`) sequential audio chunks contiguous within a single row/page and monotonically advances `(bank, row)` across `256`-word boundaries with transparent `PRE -> ACT` splitting.
