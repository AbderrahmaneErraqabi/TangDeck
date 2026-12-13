# TangDeck — FPGA Digital DJ & Real-Time Audio Processing Platform

Target FPGA Board: **Sipeed Tang Nano 20K** (`GW2AR-LV18QN88C8/I7`)

## Phase 0 Scope
Phase 0 establishes and verifies the hardware/software foundation using a **USB-only** Tang Nano 20K (no external speaker, microSD card, or external wiring required):
- Direct bit-period counter UART (`uart_rx`, `uart_tx`) with 3-sample midpoint majority voting and runtime-configurable `BIT_TICKS` (0.00% error at 72 MHz for 115.2k, 1M, 1.5M, 2M, 3M, and 4M baud).
- CRC-16/CCITT-FALSE (`0x1021`, init `0xFFFF`) hardware & Python verification.
- `phase0_diag_engine`: 512-byte loopback FIFO + idle-gap framed command parser (`CMD_PING`, `CMD_SET_BAUD`, `CMD_CLEAR_ERR`, `CMD_SET_MODE`) + onboard LED diagnostics.
- Two primary clock configurations:
  - **Config A (`CFG_27M`):** Direct 27 MHz oscillator @ 115,200 baud (`BIT_TICKS=234`) sanity bring-up.
  - **Config B (`CFG_72M`):** GW2AR-18 `rPLL` @ 72.000 MHz (`IDIV=3, FBDIV=8, ODIV=8`, `VCO=576 MHz`) with dynamic baud switching up to 4 Mbps.
  - **Config C96 (`CFG_96M`):** Optional 96.000 MHz STA feasibility experiment.

## Repository Layout
```text
rtl/common/       - Reset sync, direct-counted UART, CRC-16, sync FIFO, Phase 0 diag engine
rtl/top/          - Tang Nano 20K top-level (CFG_27M / CFG_72M / CFG_96M)
rtl/dsp/          - Placeholder for Phase 1 DSP cores
rtl/audio/        - Placeholder for Phase 1+ I2S/audio timing
rtl/memory/       - Placeholder for BSRAM/SDRAM controllers
constraints/      - Physical (.cst) and timing (.sdc) constraints
sim/sv/           - Self-checking SystemVerilog testbenches
sim/verilator/    - Placeholder for C++ Verilator testbenches
ref_model/        - Placeholder for Phase 1 C++20 golden model
host/python/      - Workspace-local .venv, UART client, virtual loopback, pytest suites
scripts/          - Build, simulation, and volatile SRAM-only programming scripts
docs/             - Hardware pinouts, architecture notes, and Phase 0 engineering report
```

## Volatile SRAM-Only Rule
> **NEVER** program onboard SPI Flash (`openFPGALoader -f` and Gowin Flash operations are forbidden).
> All Phase 0 programming uses volatile SRAM only:
> ```powershell
> .\scripts\program_sram.ps1 -Bitstream .\artifacts\build_configB_72m\tangdeck_phase0_72m.fs
> ```

## Quick Commands
```powershell
# 1. Run self-checking HDL simulation & lint
.\scripts\sim_phase0.ps1

# 2. Build Config A (27 MHz), Config B (72 MHz), and Config C96 (96 MHz STA) via OSS flow
.\scripts\build_phase0_oss.ps1

# 3. Run Python host virtual loopback test suite
.\host\python\.venv\Scripts\python.exe -m pytest .\host\python\tests\test_phase0_virtual.py -v

# 4. Run live hardware HIL & BL616 baud ceiling benchmark (when Tang Nano 20K is connected)
.\host\python\.venv\Scripts\python.exe -m pytest .\host\python\tests\test_phase0_hw.py -v
```
