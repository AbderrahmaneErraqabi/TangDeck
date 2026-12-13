# TangDeck UART Protocol v1 Specification

## 1. Transport Layer
- **Physical Port:** Tang Nano 20K BL616 USB-UART bridge (`COM9` on Windows host, `MI_01`, `FTDIBUS`), FPGA Pin 69 (`uart_tx` -> BL616 RX) and Pin 70 (`uart_rx` <- BL616 TX).
- **Framing & Baud Rate:** `8N1`, **`3,000,000` baud** (`BIT_TICKS = 24` @ `72.000 MHz`, `0.00%` baud error).
- **BL616 Hardware Buffer Constraint:** Empirical Phase 0 testing showed single BL616 return bursts exceeding `65` bytes can truncate in the bridge TX path. Therefore, **every FPGA-to-host response frame is strictly capped at `<= 64` bytes on the wire**.

## 2. Packet Envelope
All multi-byte integers inside `PAYLOAD` are **little-endian**. `CRC16` is big-endian (`CRC16_HI`, `CRC16_LO`) for wire readability.

| Offset | Field | Size (B) | Description |
| --- | --- | --- | --- |
| `0` | `SYNC0` | 1 | `0xAA` |
| `1` | `SYNC1` | 1 | `0x55` |
| `2` | `VER` | 1 | Protocol version = `0x01` |
| `3` | `CMD` | 1 | Command ID (request `0x01..0x04`, response `CMD \| 0x80`, NACK `0xFE`) |
| `4` | `SEQ` | 1 | Host sequence byte (echoed verbatim in response) |
| `5` | `LEN` | 1 | Payload byte count (`0..96` for requests, `0..56` for responses) |
| `6..6+LEN-1` | `PAYLOAD` | `LEN` | Command-specific binary payload |
| `6+LEN` | `CRC16_HI` | 1 | High byte of CRC-16/CCITT-FALSE |
| `7+LEN` | `CRC16_LO` | 1 | Low byte of CRC-16/CCITT-FALSE |

- **CRC Coverage:** Bytes `[2 .. 5+LEN]` (`VER`, `CMD`, `SEQ`, `LEN`, and all `LEN` payload bytes).
- **CRC Algorithm:** CRC-16/CCITT-FALSE (`poly = 0x1021`, `init = 0xFFFF`, `xorout = 0x0000`, no reflection; `"123456789"` -> `0x29B1`).
- **Atomicity:** Incoming packets are buffered and CRC-verified **before** mutating mixer controls, telemetry counters, or `mixer_core` pipeline state. Bad CRC frames increment `crc_err_cnt`, latch the error LED, emit `RESP_NACK`, and leave mixer state untouched.
- **Parser Watchdog:** Inter-byte idle timeout inside a partial frame (`720,000` cycles = `10 ms` @ `72 MHz`) resets the parser cleanly to `SYNC0`.

## 3. Commands

### `0x01` — `CMD_PING`
- **Request:** `LEN = 0` (`8` bytes on wire).
- **Response (`0x81`):** `LEN = 12` (`20` bytes on wire):

| Offset | Field | Type | Value / Meaning |
| --- | --- | --- | --- |
| `0..3` | `hw_id` | `u32` LE | `0x54443230` (`"TD20"`) |
| `4` | `proto_ver` | `u8` | `1` |
| `5` | `clk_mhz` | `u8` | `72` |
| `6` | `max_chunk_frames` | `u8` | `12` |
| `7` | `smoother_shift_k` | `u8` | `6` |
| `8..11` | `uptime_sec` | `u32` LE | Monotonic seconds since FPGA reset |

### `0x02` — `CMD_SET_CTRL`
- **Request:** `LEN = 9` (`17` bytes on wire):

| Offset | Field | Type | Range / Format |
| --- | --- | --- | --- |
| `0..1` | `gain_a` | `u16` LE | `UQ1.15` (`0x8000` = 1.0, `0xFFFF` ~= 2.0) |
| `2..3` | `gain_b` | `u16` LE | `UQ1.15` |
| `4..5` | `master_gain` | `u16` LE | `UQ1.15` |
| `6..7` | `xfade_pos` | `u16` LE | `UQ0.16` (`0x0000` = A, `0x8000` = center, `0xFFFF` = B) |
| `8` | `flags` | `u8` | Control flags bitfield |

`flags` bitfield:
- Bit `0`: `xfade_linear` (`0` = equal-power LUT, `1` = linear curve)
- Bit `1`: `smoother_bypass` (`1` = snap smoothers per sample during `MIX_CHUNK`)
- Bit `2`: `reset_state` (`1` = immediately snap all 4 smoothers to the new targets in 1 cycle and zero `frames_mixed`)
- Bit `3`: `clear_clips` (`1` = zero `clip_count_l` and `clip_count_r`, clear clip LED latch)
- Bit `4`: `clear_err_cnts` (`1` = zero `crc_err_cnt`, `uart_framing_err_cnt`, `fifo_overflow_cnt`, clear error LED latch)

- **Response (`0x82`):** `LEN = 2` (`10` bytes on wire): `[status=0x00, applied_flags]`.

### `0x03` — `CMD_MIX_CHUNK`
- **Request:** `LEN = N * 8` bytes, where `1 <= N <= 12` (`LEN` in `{8, 16, ..., 96}`, max `104` bytes on wire).
  Each frame `i` contains 4 signed `int16` (`Q1.15`, little-endian) samples:
  `[deck_a_l(i16), deck_a_r(i16), deck_b_l(i16), deck_b_r(i16)]`.
- **Response (`0x83`):** `LEN = N * 4` bytes, max `48` payload bytes (`56` bytes on wire `<= 64` bytes!).
  Each frame `i` contains 2 signed `int16` (`Q1.15`, little-endian) samples:
  `[master_l_q15(i16), master_r_q15(i16)]`.

### `0x04` — `CMD_GET_TELEMETRY`
- **Request:** `LEN = 0` (`8` bytes on wire).
- **Response (`0x84`):** `LEN = 24` (`32` bytes on wire):

| Offset | Field | Type | Description |
| --- | --- | --- | --- |
| `0..3` | `clip_count_l` | `u32` LE | Cumulative left-channel clip events |
| `4..7` | `clip_count_r` | `u32` LE | Cumulative right-channel clip events |
| `8..11` | `frames_mixed` | `u32` LE | Cumulative stereo frames processed |
| `12..15` | `crc_err_cnt` | `u32` LE | Packets rejected due to CRC-16 mismatch |
| `16..19` | `uart_framing_err_cnt` | `u32` LE | UART stop-bit framing errors detected by `uart_rx` |
| `20..23` | `fifo_overflow_cnt` | `u32` LE | RX/TX `sync_fifo` overflow events |

### `0xFE` — `RESP_NACK`
- **Response (`0xFE`):** `LEN = 2` (`10` bytes on wire): `[err_code, orig_cmd]`.
  - `0x01`: Bad CRC-16
  - `0x02`: Invalid payload length (`LEN > 96` or invalid length for `CMD`)
  - `0x03`: Unsupported `VER` or unknown `CMD`
