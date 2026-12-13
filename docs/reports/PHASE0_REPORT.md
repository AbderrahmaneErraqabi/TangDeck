# TangDeck Phase 0 Engineering Report

**Target Platform:** Sipeed Tang Nano 20K (`GW2AR-LV18QN88C8/I7`)  
**Workspace Root:** `C:\Users\abder\Personal projects\TangDeck`  
**Host System (`[MEASURED]`):** Windows 11 Pro (`10.0.26300`, Build `26300`), 13th Gen Intel Core i5-13450HX (10C/16T, job cap `-j 4`), `16,373,720 KB` (~15.62 GiB) RAM.

---

## 1. Installed Toolchain, Versions, Paths & Verified SRAM-Only Command

| Tool / Component | Status | Version (`[MEASURED]`) | Exact Path |
| :--- | :---: | :--- | :--- |
| **Gowin EDA (`gw_sh.exe`)** | Installed | `V1.9.11.03 Education (x64)` | `C:\Gowin\Gowin_V1.9.11.03_Education_x64\IDE\bin\gw_sh.exe` |
| **Gowin Programmer (`programmer_cli.exe`)** | Installed | `V1.9.11.03 Education (64-bit) build(2536)` | `C:\Gowin\Gowin_V1.9.11.03_Education_x64\Programmer\bin\programmer_cli.exe` |
| **MSYS2 UCRT64 Verilator / GCC** | Installed | `Verilator 5.054`, `GCC 16.2.0`, `CMake 4.5.1`, `Ninja 1.13.2` | `C:\msys64\ucrt64\bin\` |
| **Python + Host `.venv`** | Installed (local) | `Python 3.14.7`, `pytest 9.2.0`, `pyserial 3.5`, `numpy 2.5.5`, `scipy 1.18.1`, `matplotlib 3.11.2` | `host\python\.venv\Scripts\python.exe` |

### Verified Volatile SRAM-Only Programming Command (`scripts/program_sram_gowin.ps1`)
Verified via `programmer_cli.exe --help` (`--operation_index 2`: `SRAM Program`, `--cable-index 5`: `Gowin USB Cable(WINUSB)`):
```powershell
.\scripts\program_sram_gowin.ps1 -ScanOnly
.\scripts\program_sram_gowin.ps1 -Bitstream .\artifacts\gowin_phase0_72m\impl\pnr\tangdeck_phase0_72m.fs
# Executes: programmer_cli.exe --device GW2AR-18C --cable-index 5 --operation_index 2 --fsFile <path.fs>
```
- **Physical JTAG Scan (`[MEASURED]`):** `GW2A-18C GW2AR-18C` (`ID: 0x0000081B`), `1 device(s) found!` in `0.6s` (`ExitCode=0`).
- **Volatile SRAM Load (`[MEASURED]`):** `Operation "SRAM Program" for device#1... Finished. Cost 4.94s`, `User Code: 0x000082E4`, `Status Code: 0x00006020`, `FlashWrites=0`.

---

## 2. Tang Nano 20K Hardware, COM Port & Pinout (`[MEASURED]`)

- **Physical UART Port:** `COM9` (`MI_01`, `FTDIBUS`)
- **Physical JTAG Interface:** `MI_00`, `Gowin USB Cable(WINUSB)` (`--cable-index 5`)
- **Verified Pinout ([tang_nano_20k_pinout.md](file:///C:/Users/abder/Personal%20projects/TangDeck/docs/hardware/tang_nano_20k_pinout.md)):**
  - `clk_27m`: Pin `4` (`LPLL1_T_in`), `uart_tx`: Pin `69` (`IOT50A`), `uart_rx`: Pin `70` (`IOT44B`) — **physically confirmed polarity on `COM9`**
  - `led_n[0..5]` (active-low): Pins `15..20`
  - `btn_s1`: Pin `88` (`PULL_MODE=DOWN`), `btn_s2`: Pin `87` (`PULL_MODE=DOWN`, confirmed non-resetting at idle)

---

## 3. HDL Simulation & Host Virtual Verification (`[SIMULATED]` / `[MEASURED]`)

- **Icarus Verilog Self-Checking Testbench (`tb_phase0_uart.sv`):** `11,202` assertions, `0` errors (`0` compiler warnings) covering CRC-16 `"123456789"==0x29B1` + 256 random frames, UART TX->RX across `115.2k`–`4M` baud + `±1.8%` clock mismatch + bad stop bit, and `phase0_diag_engine` `CMD_PING`, runtime `CMD_SET_BAUD`, burst FIFO loopback, sticky error + S1 clear, and `CMD_SET_MODE`.
- **Host Virtual Pytest (`test_phase0_virtual.py`):** `6 / 6` PASSED in `0.44s`.

---

## 4. Official Gowin EDA V1.9.11.03 Synthesis & STA Report (`[MEASURED]`)

Built via `scripts/build_gowin.ps1 -Phase 0 -Config All` (`gw_sh.exe` + `parse_gowin_reports.py`):

| Configuration | Target Clock | Logic (`LUT + ALU`) | Register (`FF`) | BSRAM | rPLL | Achieved `Fmax` | Setup WNS | Hold WHS | Setup/Hold TNS | STA Status |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Config A (`CFG_27M`)** | `27.000 MHz` | `1,252/20,736` (`1,098 LUT, 154 ALU`) | `709/15,750` (5%) | `1/46` | `0/2` | **`124.880 MHz`** | `+29.029 ns` | `+0.233 ns` | `0.000 ns` | **PASS** |
| **Config B (`CFG_72M`)** | `72.000 MHz` | `1,275/20,736` (`1,121 LUT, 154 ALU`) | `713/15,750` (5%) | `1/46` | `1/2` | **`125.548 MHz`** (`clk_27m`: `308.153 MHz`) | **`+5.924 ns`** | `+0.207 ns` | **`0.000 ns`** | **PASS** |

---

## 5. Physical BL616 UART Benchmark on `COM9` (`[MEASURED]`)

Executed via `pytest host/python/tests/test_phase0_hw.py -v -s` against `COM9` (Config B `72.000 MHz` loaded in volatile SRAM):
- **`test_hw_byte_sweep_and_ping`:** **PASSED** (`hw_id=b'TD \x00'`, `clk_mhz=72`, full `0x00..0xFF` 256-byte sweep matched bit-for-bit, `0` framing errors, `0` FIFO overflows).
- **`test_hw_bl616_baud_ceiling_discovery`:** **PASSED** (`chunk_size=64` paced full-duplex streaming with concurrent reader thread, plus `64B` RTT probe):

| Baud Rate | `BIT_TICKS` @ 72 MHz | Baud Error % | Bytes Sent | Byte/Bit Errors | Dropped Bytes | FPGA Framing/OVF Errors | Sustained Echo (KB/s) | p50 / p95 RTT (ms) | Status |
| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| `115,200` | `625` | `0.0000%` | `51,200` | `0` / `0` | `0` | `0` / `0` | `8.99` | `17.011 / 17.877` | **PASS** |
| `921,600` | `78` | `+0.1603%` | `51,200` | `0` / `0` | `0` | `0` / `0` | `26.10` | `16.940 / 17.213` | **PASS** |
| `1,500,000` | `48` | `0.0000%` | `131,072` | `0` / `0` | `0` | `0` / `0` | `26.06` | `17.000 / 17.112` | **PASS** |
| `2,000,000` | `36` | `0.0000%` | `131,072` | `0` / `0` | `0` | `0` / `0` | `25.78` | `16.979 / 17.461` | **PASS** |
| `3,000,000` | `24` | `0.0000%` | `131,072` | `0` / `0` | `0` | `0` / `0` | `26.37` | `17.006 / 18.649` | **PASS** |
| **`3,000,000` (256 KB Soak)** | `24` | `0.0000%` | **`262,144`** | **`0` / `0`** | **`0`** | **`0` / `0`** | **`26.24`** | `16.982 / 17.212` | **PASS** |
| `4,000,000` | `18` | `0.0000%` | — | — | — | — | — | — | **FAIL** (`CMD_PING` timeout) |

### Empirical BL616 Bridge Findings & Phase 3 Audio Verdict (`[MEASURED]`)
1. **Zero-Error Wire Ceiling:** **`3,000,000 baud` (3.0 Mbps)** is empirically verified zero-error across `262,144` bytes (`0` byte/bit/framing errors). `4,000,000 baud` fails to respond on `COM9`.
2. **64-Byte BL616 Bridge Burst Limit & 16 ms Latency Timer:**
   - Single unpaced writes `> 65` bytes (e.g., `96`, `128`, `256` bytes) caused the FPGA `rx_byte_cnt` to increment by the full `256` bytes with `0` framing errors, while the BL616 USB-UART return path truncated to `66` bytes (`0x00..0x1f` + `0xde..0xff`). Chunking at `<= 64` bytes with `>= 2.0 ms` pacing yields **100% zero-error transfers** at `~26.2 KB/s` sustained bidirectional echo (`p50 RTT ~17.0 ms` due to the default Windows `FTDIBUS` 16 ms USB latency timer).
3. **Phase 3 Live USB Audio Verdict:**
   - **Full-duplex bidirectional chunked USB-UART echo (`~26.2 KB/s`):** Supports a **24 kHz 8-bit mono / 12 kHz 16-bit mono decimated monitor** without changing USB latency timer settings.
   - **48 kHz 16-bit mono (`96 KB/s`) or stereo (`192 KB/s`):** Exceeds the `~26.2 KB/s` paced 64-byte full-duplex echo ceiling of the BL616 bridge; Phase 2 onboard **MAX98357A I2S** hardware output avoids this USB-UART bottleneck completely, while any Phase 3 host USB audio streaming should either use unidirectional TX streaming without echo turnaround or a lower-latency transport/decimated monitor.

---

## 6. Issues Encountered, Fixes Applied & Phase 1 Readiness
- **Gowin `set_option` macro handling:** `gw_sh.exe` has no `-define` CLI flag; `scripts/build_phase0_gowin.tcl` generates a workspace-local `cfg_define.sv` inside `artifacts/` with `-multi_file_compilation_unit 1` and `-use_mode_as_gpio 1`.
- **BL616 64-byte burst limit:** Updated `tangdeck_uart.py` and `test_phase0_hw.py` to default `chunk_size=64` with concurrent reader thread and pacing, plus automatic baud resync / SRAM reload in `test_phase0_hw.py`.
- **Phase 0 Verdict:** **100% VERIFIED ON SILICON** — ready for Phase 1 DSP verification and synthesis.
