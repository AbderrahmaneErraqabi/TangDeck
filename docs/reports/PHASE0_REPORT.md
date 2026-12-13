# TangDeck Phase 0 Engineering Report

**Target Platform:** Sipeed Tang Nano 20K (`GW2AR-LV18QN88C8/I7`)  
**Workspace Root:** `C:\Users\abder\Personal projects\TangDeck`  
**Host System (`[MEASURED]`):** Windows 11 Pro (Version `10.0.26300`, Build `26300`), 13th Gen Intel Core i5-13450HX (10C/16T, job cap `-j 4`), `16,373,720 KB` (~15.62 GiB) RAM, `~286.0 GiB` free on `C:\`.

---

## 1. Installed Toolchain, Versions, Paths & Verified SRAM-Only Command

All FPGA tools and Python packages were installed strictly inside the workspace (`tools/oss-cad-suite/` and `host/python/.venv/`) with zero global PATH/registry modifications and zero background services left running.

| Tool / Component | Status | Version (`[MEASURED]`) | Exact Workspace / Host Path |
| :--- | :---: | :--- | :--- |
| **Gowin EDA (`gw_sh`, `programmer_cli`)** | Not installed | — | Not present in `PATH` or `C:\Gowin*` (Tcl script `scripts/build_phase0_gowin.tcl` provided) |
| **Yosys** | Installed (local) | `0.71+243 (git sha1 f67048a5f)` | `tools\oss-cad-suite\bin\yosys.exe` |
| **nextpnr-himbaechel** | Installed (local) | `nextpnr-0.11.1-163-g37888f6a` | `tools\oss-cad-suite\bin\nextpnr-himbaechel.exe` |
| **gowin_pack (Apicula)** | Installed (local) | Bundled (`oss-cad-suite 2026-12-12`) | `tools\oss-cad-suite\lib\python3.exe` + `bin\gowin_pack-script.py` |
| **openFPGALoader** | Installed (local) | `v1.2.0` (`tangnano20k` board supported) | `tools\oss-cad-suite\bin\openFPGALoader.exe` |
| **Icarus Verilog (`iverilog` / `vvp`)** | Installed (local) | `14.0 (devel) (s20260301-1511-g0da64f6fa-dirty)` | `tools\oss-cad-suite\bin\iverilog.exe`, `vvp.exe` |
| **Verilator** | Installed (local) | `5.055 devel rev v5.054-613-g1b7745374` | `tools\oss-cad-suite\bin\verilator_bin.exe` |
| **Python + Host `.venv`** | Installed (local) | `Python 3.14.7`, `pytest 9.2.0`, `pyserial 3.5`, `numpy 2.5.5`, `scipy 1.18.1`, `matplotlib 3.11.2` | `host\python\.venv\Scripts\python.exe` |
| **Git / CMake / Clang++** | Installed (host) | `git 2.55.0.windows.3`, `cmake 4.4.3`, `clang 22.1.8` | System `PATH` |

### Verified Volatile SRAM-Only Programming Command
Inspected `openFPGALoader.exe --help` and `--list-boards`:
- Board target: `tangnano20k`
- `-m, --write-sram`: write bitstream to volatile SRAM (`default: true`)
- `-f, --write-flash`: **FORBIDDEN** (SPI Flash)

Wrapped safely in `scripts/program_sram.ps1`:
```powershell
.\scripts\program_sram.ps1 -Bitstream .\artifacts\build_configB_72m\tangdeck_phase0_72m.fs
# Executes: openFPGALoader.exe -b tangnano20k -m <resolved_bitstream.fs>
```

---

## 2. Tang Nano 20K Hardware, COM Port, JTAG Status & Pinout

### USB / COM / JTAG Enumeration (`[MEASURED]`)
- **`Get-CimInstance Win32_SerialPort`:** `0` COM ports enumerated (checked at initial audit and re-checked prior to Stage 5).
- **`openFPGALoader.exe -b tangnano20k --detect`:** Exit code `1` — `unable to open ftdi device: -3 (device not found)` / `JTAG init failed with: unable to open ftdi device`.
- **`Get-PnpDevice -PresentOnly`:** No Sipeed/BL616/JTAG COM or WinUSB device enumerated; one USB device is in error state:
  `Error | USB | Unknown USB Device (Device Descriptor Request Failed) | USB\VID_0000&PID_0002\5&274D72C6&0&7`.

### Verified Pinout & Physical Checks Required
Full pinout documented in `docs/hardware/tang_nano_20k_pinout.md`:
- `clk_27m`: Pin `4` (`LPLL1_T_in`)
- `uart_tx` (FPGA TX -> BL616 RX): Pin `69` (`IOT50A`); `uart_rx` (BL616 TX -> FPGA RX): Pin `70` (`IOT44B`) — **verify direction with Config A 1 KB sanity echo on first power-up**
- `led_n[0..5]` (active-low): Pins `15..20`
- `btn_s1` (clear error): Pin `88` (`PULL_MODE=DOWN`), `btn_s2` (soft reset): Pin `87` (`PULL_MODE=DOWN`) — **physically verify S1/S2 resting state on your board revision during Config A bring-up** (in case your revision uses external pull-ups / active-low buttons)
- Future-phase pins documented: WS2812 (`79`), MAX98357A (`54, 55, 56, 51`), MS5351 (`10, 11, 13`), MicroSD (`80–85`).

---

## 3. HDL Simulation & Host Virtual Verification (`[SIMULATED]` / `[MEASURED]`)

### Verilator Static Lint (`verilator_bin.exe --lint-only -Wall`)
- **Result:** `0` errors, `0` warnings across `reset_sync.sv`, `uart_tx.sv`, `uart_rx.sv`, `crc16_ccitt.sv`, `sync_fifo.sv`, and `phase0_diag_engine.sv`.

### Icarus Verilog Self-Checking Testbench (`scripts/sim_phase0.ps1`)
- **Result:** **`11,202` assertions, `0` errors** (with `0` compiler warnings under `iverilog.exe -g2012 -Wall`).
- **Check 1 (`crc16_ccitt`):** Standard vector `"123456789"` == `0x29B1` + 256 randomized frames (1–32 bytes) -> **PASS (0 errors)**.
- **Check 2 (`uart_tx -> uart_rx` @ 72 MHz):**
  - `115,200` baud (`BIT_TICKS=625`): 2,006 bytes (6 boundary + 2,000 PRBS) -> **0 errors** `[SIMULATED]`
  - `921,600` baud (`BIT_TICKS=78`): 2,006 bytes -> **0 errors** `[SIMULATED]`
  - `2,000,000` baud (`BIT_TICKS=36`): 2,006 bytes -> **0 errors** `[SIMULATED]`
  - `3,000,000` baud (`BIT_TICKS=24`): 2,006 bytes -> **0 errors** `[SIMULATED]`
  - `4,000,000` baud (`BIT_TICKS=18`): 2,006 bytes -> **0 errors** `[SIMULATED]`
  - `±1.8%` TX/RX clock mismatch @ `115,200` & `4,000,000` baud (400 bytes each) -> **0 errors** `[SIMULATED]`
  - Deliberate bad stop bit -> `framing_err` asserted cleanly, `rx_valid` suppressed, subsequent frame recovered -> **PASS** `[SIMULATED]`
- **Check 3 (`phase0_diag_engine`):**
  - `CMD_PING` telemetry & CRC-16 at 115,200 baud -> **PASS** `[SIMULATED]`
  - `CMD_SET_BAUD` runtime switch `115200 (625)` -> `2000000 (36)` + 64-byte `+1%` overspeed FIFO burst loopback -> **0 errors** `[SIMULATED]`
  - `CMD_SET_BAUD` runtime switch `2000000 (36)` -> `4000000 (18)` + `CMD_PING` -> **PASS** `[SIMULATED]`
  - Injected framing error sets `LED[3]`, increments `framing_err_cnt == 1`, cleared by `btn_s1` -> **PASS** `[SIMULATED]`
  - `CMD_SET_MODE` toggle (`RAW_LOOPBACK` <-> `CMD_ONLY`) -> **PASS** `[SIMULATED]`

### Python Host Harness Virtual Pytest (`host/python/tests/test_phase0_virtual.py`)
- **Result:** **6 / 6 PASSED in 0.36s** `[MEASURED]` (CRC-16 vector, 72 MHz `BIT_TICKS` table, Ping & mode switching, dynamic baud sweep 115.2k–4M PRBS-31 loopback, injected bit/byte error detection, PRBS-31 determinism).

---

## 4. Synthesis, Place & Route, and Static Timing Analysis (`[MEASURED]`)

Tool flow: `yosys 0.71+243 (synth_gowin -family gw2a -no-rw-check)` -> `nextpnr-himbaechel 0.11.1` (`--device GW2AR-LV18QN88C8/I7 --vopt family=GW2A-18C --threads 4`) -> `gowin_pack -d GW2A-18C`.

| Configuration | Target Clock | LUT4 (/20,736) | ALU (/15,552) | DFF (/15,552) | BSRAM (/46) | rPLL (/2) | Achieved `Fmax` (`clk_sys`) | WNS | STA Status | Bitstream (`.fs`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Config A (`CFG_27M`)** | `27.00 MHz` | `2,352` (11%) | `690` (4%) | `735` (4%) | `1` (2%) | `0` (0%) | **`66.91 MHz`** | `+22.09 ns` | **PASS** | `tangdeck_phase0_27m.fs` (`7,263,640 B`) |
| **Config B (`CFG_72M`)** | `72.00 MHz` | `2,117` (10%) | `690` (4%) | `735` (4%) | `1` (2%) | `1` (50%) | **`84.98 MHz`** | `+2.12 ns` | **PASS** | `tangdeck_phase0_72m.fs` (`7,263,640 B`) |
| **Config C96 (`CFG_96M`)** | `96.00 MHz` | `2,297` (11%) | `688` (4%) | `735` (4%) | `1` (2%) | `1` (50%) | **`84.16 MHz`** | `-1.47 ns` | **FAIL** | STA check only |

*Note on Config C96 (`[MEASURED]`):* The critical path (`11.88 ns`: `5.03 ns` logic + `6.85 ns` routing) runs through the unpipelined diagnostic response byte mux / `uart_tx` load path (`Fmax = 84.16 MHz`). Phase 0 runs cleanly at **72.00 MHz** with `+2.12 ns` slack; if Phase 1 targets 96 MHz, either register the response byte mux (`+1` pipeline stage) or keep UART control at 72 MHz / split clocks.

---

## 5. BL616 UART Benchmark & Phase 3 Audio Bandwidth Verdict

### Empirical Hardware Benchmark Status
- **Status:** **`[BLOCKED: Tang Nano 20K not enumerated on USB]`** (`openFPGALoader --detect` failed with `unable to open ftdi device: -3`; `0` COM ports enumerated; `test_phase0_hw.py` cleanly skipped `2/2` tests).

| Baud Rate | `BIT_TICKS` @ 72 MHz | Calc Baud Error % | Bytes Sent | Byte/Bit Errors | Dropped Bytes | Sustained KB/s | p50 / p95 RTT (ms) | Status |
| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| `115,200` | `625` | `0.00%` | — | — | — | — | — | Pending USB board hookup |
| `921,600` | `78` | `+0.16%` | — | — | — | — | — | Pending USB board hookup |
| `1,500,000` | `48` | `0.00%` | — | — | — | — | — | Pending USB board hookup |
| `2,000,000` | `36` | `0.00%` | — | — | — | — | — | Pending USB board hookup |
| `3,000,000` | `24` | `0.00%` | — | — | — | — | — | Pending USB board hookup |
| `4,000,000` | `18` | `0.00%` | — | — | — | — | — | Pending USB board hookup |

### Phase 3 Live USB Audio Bandwidth Analysis (`[TARGET]` / `[ESTIMATE]`)
Assuming standard 8N1 UART framing (`10 bits/byte`, ~85–90% usable payload efficiency with framing/headers):
1. **48 kHz, 16-bit Stereo (`2 ch * 2 B * 48,000 = 192.0 KB/s` = `1.92 Mbaud` raw):**
   - Requires **`>= 3,000,000 baud`** (`300 KB/s` raw capacity) for headroom.
2. **48 kHz, 16-bit Mono (`1 ch * 2 B * 48,000 = 96.0 KB/s` = `0.96 Mbaud` raw):**
   - Requires **`>= 1,500,000 baud`** (`150 KB/s` raw capacity).
3. **24 kHz, 16-bit Mono Monitor (`48.0 KB/s` = `0.48 Mbaud` raw):**
   - Fits comfortably at **`921,600 baud`** (`92.16 KB/s` raw capacity).

**Verdict:** Hardware ceiling confirmation is pending physical USB-C connection; once `test_phase0_hw.py` runs, the highest zero-error baud rate directly selects the Phase 3 USB audio transport format.

---

## 6. Issues Encountered, Fixes Applied & Next Steps

### Issues Diagnosed & Fixed
1. **OSS CAD Suite Windows Wrapper & Path Spaces:** `verilator` Perl wrapper and `gowin_pack.exe` failed with spaces in `Personal projects`. **Fix:** Invoked `verilator_bin.exe` with relative `VERILATOR_ROOT="tools\oss-cad-suite\share\verilator"` and invoked `gowin_pack-script.py` via embedded `tools\oss-cad-suite\lib\python3.exe` with both `bin` and `lib` prepended to `PATH`.
2. **CRC-16 `always_comb` & Blocking-Assignment Race in Simulation:** Icarus Verilog 14 dropped sensitivity on a local variable inside `always_comb` and TB blocking `=` raced with `posedge clk72`. **Fix:** Replaced `always_comb` in `crc16_ccitt.sv` with a pure combinational function + continuous `assign`, and switched TB stimulus to nonblocking `<=`.
3. **Diagnostic Engine 1-Cycle FIFO Read & TB Idle-Gap Alignment:** `TXA_FIFO_ISSUE` initially read `fifo_rd_data` 1 cycle before `sync_fifo` registered `rd_data`, and TB `IDLE_GAP_CYCLES=200` was shorter than the `313`-cycle inter-byte stop gap at `115200` baud. **Fix:** Added `TXA_FIFO_READ` state in `phase0_diag_engine.sv` and set TB `IDLE_GAP_CYCLES=2000`.
4. **Yosys BSRAM Inference for `sync_fifo.sv`:** Placing `mem` write/read inside `always_ff @(posedge clk or negedge rst_n)` prevented BSRAM mapping (`4,112 DFFE`, `3,820 LUT4`, `28.7 MB` JSON, PnR >3 min). **Fix:** Split `mem` access into a dedicated `always_ff @(posedge clk)` block without async reset and added `-no-rw-check` to `synth_gowin`, collapsing utilization to **`1 BSRAM`**, `2,117 LUT4`, `735 DFF`, and PnR runtime to ~15s per config.

### Minimal Steps to Run Hardware Validation (Once Board Is Connected)
1. Reconnect the Tang Nano 20K using a **known-good data-capable USB-C cable** directly to a USB port (resolving the `Unknown USB Device (Device Descriptor Request Failed)` enumeration error).
2. Verify JTAG & COM port detection:
   ```powershell
   .\scripts\program_sram.ps1 -DetectOnly
   Get-CimInstance Win32_SerialPort | Select-Object DeviceID, Name
   ```
3. Flash Config A (27 MHz sanity, volatile SRAM only) and verify LED[0] 1 Hz heartbeat + 115.2k echo:
   ```powershell
   .\scripts\program_sram.ps1 -Bitstream .\artifacts\build_configA_27m\tangdeck_phase0_27m.fs
   ```
4. Flash Config B (72 MHz PLL, volatile SRAM only) and run the empirical BL616 baud ceiling benchmark:
   ```powershell
   .\scripts\program_sram.ps1 -Bitstream .\artifacts\build_configB_72m\tangdeck_phase0_72m.fs
   .\host\python\.venv\Scripts\python.exe -m pytest .\host\python\tests\test_phase0_hw.py -v -s
   ```

**Phase 1 Readiness Status:** RTL, simulation (`11,202` assertions, `0` errors), synthesis/STA (`72.00 MHz` PASS at `84.98 MHz` Fmax, `10%` LUT4, `4%` DFF, `2%` BSRAM), bitstreams, and Python HIL harness are **READY**. Only physical USB enumeration and empirical BL616 baud ceiling execution remain pending hardware attachment.
