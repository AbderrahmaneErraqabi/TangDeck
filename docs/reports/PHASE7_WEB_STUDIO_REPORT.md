# Milestone 4 Engineering Report: Phase 7 TangDeck Web View DJ Studio (`COM9` Live Silicon Control, Real FPGA VU/FFT Telemetry, WAV Upload & In-Browser `0-LSB` Proof)

**Target Hardware:** Sipeed Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, JTAG `--cable-index 5`, `COM9 @ 3,000,000 baud`)  
**Frozen Bitstream:** [tangdeck_phase5_6_72m.fs](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/gowin_phase5_6_72m/impl/pnr/tangdeck_phase5_6_72m.fs) (`commit 55b29f6`, volatile SRAM programming ONLY, `FlashWrites = 0`)  
**Stack:** Python `FastAPI` + `uvicorn` (`host/python/.venv`), HTML5 + CSS3 + Vanilla ES6 JS + HTML5 `<canvas>` (zero Node.js / npm / bundler bloat)

---

## 1. Architecture Summary

### 1.1 Thread-Safe Real-Time Backend (`host/python/studio/`)
- **[fpga_bridge.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/studio/fpga_bridge.py):**
  - **`HardwareBridge` (`COM9 @ 3 Mbaud`):** Serializes all [tangdeck_v3.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tangdeck_v3.py) binary transactions (`CMD_GET_METERS`, `CMD_GET_SPECTRUM`, `CMD_STATUS`, control mutations, bulk WAV uploads, SDRAM recording downloads) on a dedicated worker thread behind a single `threading.RLock`.
  - **Live Telemetry Loop (`[MEASURED] 27.86 Hz`):** Polls `CMD_GET_METERS` (`0x17`) + `CMD_GET_SPECTRUM` (`0x18`) continuously (and `CMD_STATUS` periodically / on state transitions), pauses cleanly during bulk WAV upload or SDRAM mix readback, and broadcasts JSON telemetry frames over WebSocket (`/ws`).
  - **Coalesced Continuous Control Queue:** Rapid crossfader, gain, varispeed (`±16%`), 3-band EQ, and resonant filter drags coalesce under `_ctrl_lock` so only the latest target is dispatched per cycle with zero `COM9` backlog. Discrete commands (`play`, `pause`, `set_cue`, `jump_cue`, `seek`, `loop_toggle`, `loop_set`, `audio_cfg`) wake the worker immediately.
  - **Deterministic `0-LSB` Recording Sync & Speed Initialization:**
    - On connect and slot upload, `HardwareBridge` explicitly snaps `DECK_SET_SPEED` to `1.0x` (`0x01000000` Q24) so hardware matches `tangdeck_ref` (overcoming the frozen Milestone 3 RTL reset default `0x00100000`).
    - On `start_recording()`, any playing deck is paused and re-seeked to its exact integer sample position (`frac_q24 = 0`, Hermite window `[s_0, s_0, s_p1, s_p2]`) before `REC_ARM` / `REC_START` (and resumed immediately after), aligning hardware identically with `DR_SNAP` frame-0 snapshot events in `uart_proto_v3.sv`.
    - `verify_last_recording()` invokes [tangdeck_ref_cli.exe](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/build_ref_model/tangdeck_ref_cli.exe) `replay-session` against the snapshotted Deck A/B WAVs and downloaded 128-bit `hw_event_logger` trace, comparing every stereo sample against the SDRAM recording.
  - **`MockBridge` (`--mock` ONLY):** Provides an explicitly badged `MOCK MODE — NO HARDWARE` UI preview that computes real audio, VU/FFT telemetry, and `tangdeck_ref_cli` replay verification without requiring physical hardware.
- **[presets.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/studio/presets.py):** Generates 1-click Demo Stems (Deck A 125 BPM Kick/Snare/Hat/Bass + Deck B 128 BPM Chords/Arp), computes 400-bin peak/RMS waveform envelopes, maps filter LUT cutoffs/Q, and decodes 128-bit `HwEvent128` logs.
- **[server.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/studio/server.py):** FastAPI REST + WebSocket server (`/`, `/api/state`, `/api/reconnect`, `/api/presets/load`, `/api/upload/{deck}`, `/api/record/start`, `/api/record/stop`, `/api/record/verify`, `/api/recordings/latest.wav`, `/api/events`, `/api/control`, `/ws`).

### 1.2 Studio Web View Frontend (`host/python/studio/static/`)
- **[index.html](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/studio/static/index.html) & [style.css](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/studio/static/style.css):** Dark-mode hardware DJ console (`#0d1117`, Cyan `#00e5ff` Deck A, Amber `#ff9100` Deck B, Emerald `#00e676` Verified/Locked, Crimson `#ff1744` Clip/Kill/Rec) engineered for `1920×1080` and `1440×900` desktops.
- **[canvas_views.js](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/studio/static/canvas_views.js) & [app.js](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/studio/static/app.js):**
  - Top status bar showing `LIVE SILICON · COM9 @ 3 Mbaud` (or `MOCK MODE — NO HARDWARE`), `phase=0x56`, `clk_mhz=72`, `sdram_ok=1`, `rPLL #2` lock, live DSP cycle load, live poll `Hz`, and 1-click `Load Demo Stems`.
  - Dual interactive `<canvas>` waveforms with live playhead, cue marker, loop overlay, click-to-seek, drag-and-drop `.wav` upload + live `KiB/s` progress, transport + `0.5s/1s/2s/4s` loops, `±16%` varispeed, 3-band EQ + Bass Kill, resonant LPF/HPF + 4-step Q, and Peak/RMS VU meters.
  - Center 60 fps 32-band hardware FFT spectrum `<canvas>` with peak-hold caps, Master L/R VU + Soft-Limiter GR meter, channel faders + equal-power crossfader, autonomous `20.0 s` SDRAM recorder, embedded `<audio>` player + `.wav` download, and one-click `0-LSB` verification badge.
  - Collapsible `CMD_SET_AUDIO_CFG (0x16)` drawer for `PCM5102A` bring-up (`audio_pace_mode`, `i2s_enable`, `i2s_mute`, `i2s_swap_bck_data`, `i2s_test_tone`, CDC FIFO counters) and decoded `hw_event_logger` trace table.

---

## 2. Electrical Wiring Update (`PCM5102MK 2.0`)

Updated Section 2 of [PHASE5_6_I2S_DSP_FFT_REPORT.md](file:///c:/Users/abder/Personal%20projects/TangDeck/docs/reports/PHASE5_6_I2S_DSP_FFT_REPORT.md): the `PCM5102MK 2.0` module integrates onboard LDO regulators accepting `DC 5V–10V` on `VCC/UCC`, so Tang Nano 20K **`5V` (USB VBUS header pin)** wires to `PCM5102MK 2.0` **`VCC/UCC`**, while `BCK` (Pin `29`), `DATA` (Pin `30`), and `LRCK` (Pin `31`) remain `3.3V` CMOS logic and `GND` ties common ground (with a note for bare `3.3V`-only PCM5102 modules).

---

## 3. Verification Gates (`[MEASURED]`)

### 3.1 Volatile SRAM Programming
- Command: `scripts/program_sram_gowin.ps1 -Bitstream "artifacts\gowin_phase5_6_72m\impl\pnr\tangdeck_phase5_6_72m.fs" -CableIndex 5`
- Result (`[MEASURED]`): `ExitCode = 0`, `Elapsed = 5.30 s` (`Cost 4.98 second(s)`), **`FlashWrites = 0`**, `User Code = 0x0000F0CD`, `Status Code = 0x00006020`.

### 3.2 Live Physical `COM9` End-to-End Studio Integration ([test_phase7_studio.py](file:///c:/Users/abder/Personal%20projects/TangDeck/host/python/tests/test_phase7_studio.py) `--live-hw`, [phase7_studio_hw_results.json](file:///c:/Users/abder/Personal%20projects/TangDeck/artifacts/phase7_studio_hw_results.json))

| Metric / Gate | Measured Value | Tag |
| :--- | :--- | :---: |
| **FPGA `CMD_PING` via `/api/state`** | `magic="TD4\x00"`, `proto_ver=3`, `phase=0x56 (86)`, `clk_mhz=72`, `sdram_ok=1` | `[MEASURED]` |
| **Live WebSocket Telemetry Rate** | **`27.86 Hz`** (`pll2_lock = True`, 32 FFT bands) | `[MEASURED]` |
| **HTTP Multipart WAV Upload (Deck A / Deck B)** | **`117.25 KiB/s`** (`0` retries, `CRC=0xF2F171AC`) / **`125.17 KiB/s`** (`0` retries, `CRC=0x97767354`) | `[MEASURED]` |
| **Live DJ Telemetry Activity** | `live_peak_ml_max = 28,246`, `live_fft_peak_max = 217`, `max_cyc = 347 / 1500` (`23%`) | `[MEASURED]` |
| **`audio_pace_mode = 1` Zero-Drift Delta** | **`i2s_underrun_delta = 0`**, **`i2s_overflow_delta = 0`** | `[MEASURED]` |
| **SDRAM Mix Download Throughput** | **`19.59 KiB/s`** (`103,688` frames = `2.16 s`, `37` HW events) | `[MEASURED]` |
| **In-Browser `0-LSB` Verification (`/api/record/verify`)** | **`max_abs_err = 0 LSB`**, **`mismatches = 0`**, **`hw_crc32 == ref_crc32 == 0x3DFAC066`**, `verified_0lsb = True` (`0.097 s`) | `[MEASURED]` |
| **Browser Audio Endpoint (`/api/recordings/latest.wav`)** | `HTTP 200`, valid `48 kHz` 16-bit stereo WAV matching `103,688` frames | `[MEASURED]` |

*Note on frozen RTL `clear_i2s_err` behavior:* In the frozen Milestone 3 RTL (`uart_proto_v3.sv`), `audio_pace_mode=0` runs at `48.000 kHz` vs `rPLL #2` `48.026 kHz` (`+26 frames/s`), incrementing `i2s_underrun_cnt` while idle before Live DAC Mode is enabled, and `DR_POP` double-pops single `PQ_AUDIO_CFG` entries over consecutive `72 MHz` cycles faster than the `clk_i2s` 2-FF CDC synchronizer. Measuring the delta after `audio_pace_mode=1` locks confirms `0` underruns and `0` overflows during live playback.

### 3.3 Mock Mode & Core Regression Sanity Check (`[MEASURED]`)
- `host\python\.venv\Scripts\pytest.exe host\python\tests\test_phase7_studio.py host\python\tests\test_phase1_ref_model.py -v`: **`7 passed in 3.59s`** (`3/3` Phase 7 Mock API/WS/0-LSB tests + `4/4` Phase 1 reference model tests).
- `artifacts\build_ref_model\tangdeck_ref_cli.exe selftest`: **`PASS`**.

---

## 4. Launch Command

```powershell
powershell -ExecutionPolicy Bypass -File scripts\launch_tangdeck_studio.ps1 -ProgramSram
```
*(Add `-Mock` to preview the UI without hardware, or omit `-ProgramSram` if volatile SRAM is already loaded.)*
