# UART control over the Arty's USB port — design

Status: **built and in use** (version 10 on the board). Started as a design
2026-11-13, added to since. The user wrote the blocks; Claude the testbenches,
including a model of the PC's serial port.

Goal (spec Q5.1 / Q5.2, progress "Later"): commands from the PC switch
effects in and out and change their parameters while the pedal runs.

## 1. What a UART is

One wire each way, no clock wire. Both ends agree on the speed (**baud
rate**, bits per second) in advance, and each byte is wrapped in a **frame**:

```
 idle  start  b0  b1  b2  b3  b4  b5  b6  b7  stop  idle
 ‾‾‾‾‾‾\_____/‾‾‾\___/‾‾‾ ...                /‾‾‾‾‾‾‾‾‾‾‾
        0     LSB first ................ MSB  1
```

- The line **idles high**.
- **Start bit** = one bit time low: "a byte is coming".
- **8 data bits, least significant first.**
- **Stop bit** = one bit time high (back to idle).
- No parity. This format is called **8N1** (8 data, no parity, 1 stop):
  10 bit times per byte.

Because there is no clock wire, the receiver times each bit itself from the
falling edge of the start bit, and samples each bit in its **middle**, where
it is most stable. Small speed differences between the two ends are fine as
long as the error over 10 bits stays well under half a bit (in practice keep
the rate within about ±2 %).

## 2. On the Arty

The board's USB port is an FTDI FT2232 chip. One half is the JTAG
programmer, the other half is a serial port that appears on the PC as a
**COM port** (Device Manager → Ports). Same USB cable as programming.

| XDC port | FPGA pin | Direction (FPGA's view) |
|----------|----------|-------------------------|
| `uart_txd_in` | A9 | **in**: the FTDI's TXD → FPGA receives (`uart_rx`) |
| `uart_rxd_out` | D10 | **out**: FPGA transmits (`uart_tx`) → the FTDI's RXD |

Name = the FTDI chip's pin + the direction from the FPGA's side. One side's
transmit always wires to the other side's receive.

## 3. Baud rate and timing

Proposed **115 200 baud, 8N1** (a standard rate every terminal supports).
The design runs on s_clk = 98.305 MHz, so one bit lasts
s_clk / 115 200 clocks — not a whole number. The transmitter and
receiver count whole clocks, so the rate is slightly off:

| | Working | Value |
|---|---|---|
| Clocks per bit | 98 305 000 / 115 200 = 853.34 | **853** |
| Actual baud | 98 305 000 / 853 | 115 246 |
| Error | (115 246 − 115 200) / 115 200 | **+0.04 %** (limit ~±2 %) |
| Bit counter | 0 .. 852 | **10 bits** (max 1023) |
| One byte (10 bits) | 10 / 115 200 | **86.8 µs** |
| Max rate | 115 200 / 10 | **11 520 bytes/s** |
| Audio samples per byte | 86.8 µs / 20.8 µs | **≈ 4.2** |

The UART is far slower than the audio: a 3-byte command spans ~12 samples.
The effects simply pick up new register values whenever they change.

### Why `uart_txd_in` needs a synchroniser (Q3)

The PC's UART is timed by its own clock, unrelated to s_clk, so its edges
can land inside a flip-flop's setup/hold window and make it **metastable**
(stuck between 0 and 1 for a while). A second flip-flop samples it a clock
later, after it has settled. The I2S input needed none: the ADC changes
`ad_sdout` on SCLK falling, which the FPGA itself makes from s_clk, and it
is read ~16 clocks later at SCLK rising. Rule: synchronise **once**, then use
only the synchronised signal.

## 4. Blocks (user writes these)

```
 PC ─USB─ FT2232 ── uart_txd_in ──→ [2-FF sync] → [uart_rx] ──→ byte, valid ─→ [command decoder] ──→ registers ──→ effect parameters
                 ←─ uart_rxd_out ←─────────────── [uart_tx] ←── byte, valid ←─┘ (replies / echo)
```

| Block | Does | Key ideas |
|-------|------|-----------|
| `uart_tx` | sends one byte: start bit, 8 bits LSB first, stop bit; `busy` while sending | bit-time counter, shift register (like `i2s_tx`) |
| `uart_rx` | finds the start bit, samples each bit mid-way, outputs the byte with a one-clock `valid` | 2-FF synchroniser (asynchronous input), half-bit wait, state machine |
| command decoder | turns received bytes into register writes, sends a reply | protocol design, a small register file |
| top level | pins, wiring the registers to the effects instead of fixed generics | runtime parameters |

Interface style: a byte plus a one-clock valid pulse, like the audio
`sample` / `sample_valid` pairs.

### `uart_tx` design (agreed 2026-11-13)

| Port | Dir | Type | Meaning |
|------|-----|------|---------|
| `clk` | in | `std_logic` | s_clk, 98.305 MHz |
| `reset` | in | `std_logic` | sync, active high |
| `data_in` | in | `std_logic_vector(7 downto 0)` | byte to send |
| `data_in_valid` | in | `std_logic` | one-clock pulse: send it (ignored while busy) |
| `tx` | out | `std_logic` | serial line → `uart_rxd_out` (D10); idles '1' |
| `busy` | out | `std_logic` | '1' from load until the end of the stop bit |

Generic `g_clks_per_bit` (853; the testbench uses a small value).

- 10-bit shift register loaded with `'1' & data_in & '0'` (stop, data, start);
  `tx = s_shift(0)`; shift **right**, shifting in `'1'`, so it sends start,
  d0 … d7, stop, then stays high (idle) with no extra logic.
- `s_baud_count` 0 .. g_clks_per_bit − 1 (count-to-limit), `s_bit_count`
  0 .. 9; busy clears when bit 9's time ends. Reset: register all '1'.

### `uart_rx` design (agreed 2026-11-14)

| Port | Dir | Type | Meaning |
|------|-----|------|---------|
| `clk`, `reset` | in | `std_logic` | as always |
| `rx` | in | `std_logic` | raw pin `uart_txd_in` (A9), not yet synchronised |
| `data_out` | out | `std_logic_vector(7 downto 0)` | received byte |
| `data_out_valid` | out | `std_logic` | one-clock pulse: good byte |
| `frame_error` | out | `std_logic` | one-clock pulse: stop bit was '0', byte discarded |

Generic `g_clks_per_bit` (853).

- 2-FF synchroniser `s_rx_meta` → `s_rx_sync`, both starting **'1'** (idle;
  '0' would look like a start bit). Only `s_rx_sync` is used after it.
- Sample in the **middle** of each bit: half a bit (`g_clks_per_bit / 2` =
  426, integer division) after the start bit's falling edge, then every full
  bit. Margin ±½ bit; after 9.5 bits a 2 % rate error drifts ~0.19 bit.
- LSB first → shift **right**, new bit in at the top:
  `s_data <= s_rx_sync & s_data(7 downto 1)`; after 8 bits d0 is in bit 0.
- States: `st_idle` (wait for '0') → `st_start` (half bit; still '0'? else
  glitch → idle) → `st_data` (8 × full bit, shift) → `st_stop` (full bit;
  '1' → valid pulse, '0' → frame_error pulse) → idle.

### Echo test: can `uart_tx` be busy when a byte arrives? (yes)

Echo = uart_rx's byte + valid straight into uart_tx. uart_rx pulses valid
at the middle of each stop bit (9.5 bits after the start bit); uart_tx then
stays busy for exactly 10 of **our** bit times (853 clocks each). With
back-to-back input the next valid comes 10 of the **PC's** bit times later:

- PC at exactly 115 200 (853.3 clocks/bit) or slower: echo finishes ~2
  clocks before the next valid. Just in time.
- PC slightly fast (USB-UART chips often land a little above 115 200): the
  next valid arrives while uart_tx is busy and that byte is **dropped**.

Typing by hand never hits it (gaps between keys). **Pasting text** may drop
characters — worth trying on the board. Fix: a small FIFO between uart_rx
and uart_tx. A FIFO absorbs bursts, not a permanent rate difference; fine
for short commands (16 bytes is plenty).

### `uart` wrapper block (2026-11-15)

`top.vhd` is ~400 lines; the UART goes in as **one** structural block (like
`soft_start` containing `gain_stage`), built from the user's `uart_rx`,
`uart_fifo` (branch `uart-fifo`: count-based circular buffer, show-ahead
read, guarded write/read, overflow pulse) and `uart_tx`:

```
 rx ──→ [uart_rx] ──→ rx_data, rx_valid, rx_frame_error ──→ (out)

 (in) tx_data, tx_valid ──→ [uart_fifo] wr_data, wr_en
                                  │ rd_data ──→ [uart_tx] data_in ──→ tx
                                  │ rd_en ←── not empty and not busy ──→ data_in_valid
                            full ──→ tx_full (out),  overflow ──→ tx_overflow (out)
```

| Port | Dir | Goes to |
|------|-----|---------|
| `clk`, `reset` | in | all three blocks |
| `rx` | in | `uart_rx.rx` (pin `uart_txd_in`, A9) |
| `tx_data` (7..0), `tx_valid` | in | `uart_fifo.wr_data`, `wr_en` |
| `tx` | out | `uart_tx.tx` (pin `uart_rxd_out`, D10) |
| `rx_data` (7..0), `rx_valid`, `rx_frame_error` | out | from `uart_rx` |
| `tx_full`, `tx_overflow` | out | from `uart_fifo` |

Generics: `g_clks_per_bit` (853, to uart_rx and uart_tx), `g_fifo_addr_bits`
(4, to uart_fifo). The only logic: `rd_en = not empty and not busy`, which
drives both `uart_fifo.rd_en` and `uart_tx.data_in_valid` (uart_tx raises
busy on the edge it accepts a byte, so one byte leaves per send).
FIFO on the **transmit** side: uart_tx is the slow consumer (86.8 µs/byte).
Echo test in top = two wires (`rx_data -> tx_data`, `rx_valid -> tx_valid`);
the command decoder replaces them later.

## 5. Command protocol

**Decided 2026-11-16: option A, binary packets from a Python script.**

```
PC → FPGA:   [ register ] [ value high byte ] [ value low byte ]     3 bytes
FPGA → PC:   [ 0x06 ] ACK (done)     or     [ 0x15 ] NAK (unknown register)
```

Answered (user):
- **Q1 lost byte → timeout.** If a command has started and no byte arrives
  for ~1 ms (≈ 11 byte times; bytes inside a command are back-to-back),
  discard what was received and wait for a new register byte. The Python
  script waits for the ACK (~100 ms timeout) before sending the next
  command, so a broken command is always followed by a long enough gap.
- **Q2 switches vs PC → a register bit.** Register 0x00 bit 7 = PC control:
  '0' (reset) the board switches decide, '1' bits 0..2 decide. The pedal
  works as before until the PC takes over; easy to flip while testing.

Decoder states (proposed):

| State | On rx_valid | Timeout or rx_frame_error |
|-------|-------------|---------------------------|
| st_reg | byte = register number → st_hi | (nothing to discard) |
| st_hi | byte = value high → st_lo | → st_reg |
| st_lo | byte = value low; known register: write it, reply 0x06; else 0x15; → st_reg | → st_reg |

Timeout counter: cleared on every received byte, counts otherwise. Reply =
one clock of tx_valid with tx_data into the uart block (queued by its FIFO).

**Replies** (user asked for an error the PC can retry on, 2026-11-16):

| Reply | Meaning | Python |
|-------|---------|--------|
| 0x06 ACK | written | next command |
| 0x15 NAK | unknown register | don't resend (script bug), report |
| 0x18 CAN | command broken (timeout or frame error) | resend |

**st_discard** — after a timeout or `rx_frame_error`, ignore bytes (each one
restarts the timer) until the line has been quiet for the timeout, then send
**one** CAN and go to st_reg. Without it, the rest of a broken command would
start a new command and cause a second CAN, which the PC would take as the
reply to its resend. Rule: exactly one reply per command attempt.

**Python side:** send 3 bytes, wait ≤ 100 ms: ACK done; NAK stop + report;
CAN or nothing → resend (≤ 3 tries). "Nothing" covers a lost command and a
lost reply; a resend after a lost ACK writes the same value again, harmless
(writes are idempotent, so retries are safe).

Timeout: **1 ms = 98 305 clocks → 17-bit counter** (2^17 = 131 072); generic
`g_timeout_clks` (98305) so the testbench can shrink it. Frame error →
abandon the command at once (via st_discard).

### Proposed split: `cmd_decoder` + `ctrl_regs`

```
uart rx_* ──→ [ cmd_decoder ] ──→ reg_addr, reg_data, reg_write ──→ [ ctrl_regs ] ──→ effect settings
uart tx_* ←──          └──── reg_addr_valid (register exists?) ←─────────┘
```

- `cmd_decoder`: bytes, timeout, ACK / NAK / CAN; turns 3 bytes into one
  write (8-bit address, 16-bit value, one-clock `reg_write`).
- `ctrl_regs`: what each register means; stores values (reset = current
  defaults), converts to the effects' Q-formats, says which addresses exist.

**Agreed 2026-11-16.** reg_addr is driven all the time from s_reg_addr
(stored in st_reg); ctrl_regs answers reg_addr_valid combinationally, so
it is ready long before st_lo, where the decoder checks it (write + ACK, or
NAK). Reply codes as constants c_ack / c_nak / c_can. Signals: s_state
(st_reg, st_hi, st_lo, st_discard), s_reg_addr, s_data_hi, s_timer (0 ..
g_timeout_clks - 1), s_tx_data / s_tx_valid, s_reg_data, s_reg_write.

`cmd_decoder` ports: clk, reset; rx_data (7..0), rx_valid, rx_frame_error
in (from uart); tx_data (7..0), tx_valid out (reply to uart); reg_addr
(7..0), reg_data (15..0), reg_write out; reg_addr_valid in. Generic
g_timeout_clks.

Proposed registers (to refine): 0x00 effect on/off bits, 0x01 output gain,
0x02 drive gain, 0x03 clip threshold, 0x04 tremolo depth, 0x05 tremolo rate.
Several need a fixed-point mapping into 16 bits (Q3.15 is 18 bits, the
threshold 23, the tremolo phase step 32). The soft clip drive stays a
generic (its tanh table is built at elaboration).

### `ctrl_regs` v1 (proposed 2026-11-17)

Only settings that already reach an effect through a **port**; no effect
changes needed. Tremolo rate/depth are generics today (`tremolo_stage`
needs ports first: stage 2). Soft-clip drive stays a generic (table built
at elaboration).

| Reg | Setting | 16-bit value | Reset value |
|-----|---------|--------------|-------------|
| 0x00 | control | bit 0 distortion on, bit 1 soft clip, bit 2 tremolo on, bit 7 PC control (0 = switches decide) | bit 7 = 0 (switches) |
| 0x01 | output gain | Q3.13 → Q3.15 for gain_stage (open: how) | 1/32 (today's g_gain) |
| 0x02 | drive gain | Q3.13 → Q3.15 | ×2.0 (g_drive_gain) |
| 0x03 | clip threshold | top 16 bits of Q0.23 = Q0.16 → Q0.23 (open: how) | 0.125 (g_threshold) |

With no PC, the pedal behaves exactly as now.

Gain mapping (answered): Q3.13 → Q3.15 = `signed(v) & "00"` (2 zero fraction
bits at the bottom: same value, sign bit stays on top). PC side: gain × 2^13
(2.0 = 16 384 = 0x4000). Threshold Q0.16 → Q0.23 = `unsigned(v) & "0000000"`
(answered): step 2^-16 ≈ −96 dB; PC sends threshold × 2^16 (0.125 = 8 192 =
0x2000).

**Register map v1 (complete):**

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | bits 0..2 effects, bit 7 PC control | bits | bit 7 = 0 |
| 0x01 | R/W | output gain | Q3.13 | `& "00"` → Q3.15 | 256 (1/32) |
| 0x02 | R/W | drive gain | Q3.13 | `& "00"` → Q3.15 | 16 384 (×2.0) |
| 0x03 | R/W | clip threshold | Q0.16 | `& "0000000"` → Q0.23 | 8 192 (0.125) |
| 0x10 | R | live state | — | — | — |
| 0x7F | R | version | — | — | g_version |

**ctrl_regs chooses switches vs PC:** it takes the synchronised switches
(`sw_distortion`, `sw_soft`, `sw_tremolo`) and outputs the effective bits
(`fx_distortion`, `fx_soft`, `fx_tremolo`) from the switches (bit 7 = 0) or
register 0x00 (bit 7 = 1). So 0x10 is easy, and top only swaps the mux
selects. Other ports: reg_addr / reg_data / reg_write in; reg_addr_valid,
reg_addr_writable, reg_rdata out; out_gain (17..0), drive_gain (17..0),
threshold (22..0) out. Generics: defaults in register formats + g_version.

Register number = **reg_addr(6 downto 0)** (bit 7 is the read flag), as an
integer s_addr for a `case`. E.g. read output gain: PC sends 0x81 0x00 0x00,
FPGA replies 0x06 0x01 0x00 (0x0100 = 256 = 1/32 in Q3.13).

### `ctrl_regs` v2: stage 2 (2026-11-23)

The tremolo's rate and depth become registers, and the PC can switch the
tone filter. `tremolo_stage` loses its generics (real maths only exists at
build time) and gets two ports, `rate_step` (unsigned 32) and `depth`
(signed 18, Q.15); top works the power-up defaults out from its real
generics. `g_version` = 2.

**Register map v2** (v1 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | + bit 3 tone filter on | bits | bit 7 = 0 |
| 0x04 | R/W | tremolo depth | Q1.15 unsigned, 0 .. 1.0 (0x8000) | `"00" &` → Q.15 (18 bits) | 16 384 (0.5) |
| 0x05 | R/W | tremolo rate | phase step / 256 | `x"00" & v & x"00"` → 32-bit step | 1 748 (5.0011 Hz) |
| 0x10 | R | live state | — | + bit 3 tone on, bit 8 SW3 | — |

- **Depth, Q1.15:** 1.0 must fit exactly (dip to silence), so one integer
  bit. Convert as unsigned first: `signed("00" & v)`. `resize(signed(v), 18)`
  would read 0x8000 as −1.0 and sign-extend it (the tremolo would boost).
  Above 1.0 the gain goes negative: fx.py range-checks.
- **Rate:** step = Hz × 2^32 / 48 000 (5 Hz = 447 392, 19 bits). The
  register holds step / 256 (8 zeros at the bottom, 8 on top): step 0.00286
  Hz, max 187.5 Hz (a tremolo needs ~1..15). As a fraction of a turn per
  sample: register Q0.24, step Q0.32. A new step carries on from the
  current phase (no jump); a new depth moves the gain in one step.
- **Live state:** bits 0..3 effects on, 4..6 SW0..SW2, 7 PC control, 8 SW3
  (bit 7 was taken, so SW3 sits apart from the other switches).
- **Defaults in top:** `integer(round(g_tremolo_depth * 32768.0))` and
  `integer(round(g_tremolo_rate_hz * 2.0 ** 32 / 48000.0 / 256.0))`. A
  value over 16 bits is not caught at analysis: GHDL warns
  `TO_UNSIGNED: vector truncated` at reset and keeps the bottom 16 bits
  (447 392 → 54 176 = a 155 Hz tremolo).
- **Later:** the tone cutoff, which needs run-time coefficient maths
  (progress.md, Later).

Structure (walked through 2026-11-17): stored registers s_reg_* (16 bits,
start at the defaults); clocked write process (reset loads defaults,
reg_write stores into case s_addr, `when others => null`); combinational
read process `process (all)` with **defaults first** (rdata 0, valid '0',
writable '0') so every output is assigned on every path — otherwise
synthesis infers a latch; output wires: fx_* = register bit when PC control
else switch, gains `& "00"`, threshold `& "0000000"`, s_live aggregate.

### `ctrl_regs` v3: the delay (2026-11-27)

The delay (effect #5, `delay_stage`) gets three registers and an on/off bit.
`g_version` = 3. All four switches are taken, so **the delay has no switch:
it is on only under PC control** (bit 7 and bit 4 both set). With no PC it
stays off, so the pedal behaves exactly as before.

**Register map v3** (v2 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | + bit 4 delay on (PC only) | `fx_delay` = bit 4 when PC control, else '0' | bit 7 = 0 |
| 0x06 | R/W | delay time | samples, 1 .. 0x7FFF (682.6 ms) | bits 14..0 → `delay_samples` (15 bits); 0x8000 and above → 0x7FFF | 12 000 (250 ms) |
| 0x07 | R/W | delay feedback | Q1.15 unsigned, 0 .. below 1.0 | `"00" &` → Q.15 (18 bits) | 16 384 (0.5) |
| 0x08 | R/W | delay mix | Q1.15 unsigned, 0 dry .. 1.0 (0x8000) echo only | `"00" &` → Q.15 (18 bits) | 16 384 (0.5) |
| 0x10 | R | live state | — | + bit 9 delay on | — |

- **Delay time:** the register holds what the PC wrote (all 16 bits, so a
  read shows it), but the output is clamped: bit 15 set means 32 768 or
  more, so `delay_samples` gets the maximum (all ones) instead of dropping
  the bit and wrapping to a short delay (40 000 would become 7 232). fx.py
  refuses anything outside 1 .. 0x7FFF; 0 would read the oldest sample in
  the buffer, not a short delay.
- **Feedback:** 1.0 and above never fade (or grow until they clip), so
  `delay_stage` clamps to 0x7FFF and fx.py refuses ≥ 1.0 (including values
  like 0.99999 that round up to 0x8000). Both places on purpose: the
  hardware guards itself whoever drives the port, the PC gives a clear
  error.
- **Mix:** the same format as the tremolo depth (1.0 = echo only must
  fit), so fx.py reuses `depth_to_q1_15` / `q1_15_to_depth`.
- **Defaults in top:** `integer(round(g_delay_ms / 1000.0 * 48000.0))`,
  `integer(round(g_delay_feedback * 32768.0))`,
  `integer(round(g_delay_mix * 32768.0))`.
- **fx.py:** `write delay_time 300` (ms), `write delay_feedback 0.6`,
  `write delay_mix 0.4`, then `write control 0x90` to turn the delay on
  (PC control, the other effects off; add their bits to keep them on).
  `status` shows the delay line and the three settings.
- **Checked by** `ctrl_regs_tb` (defaults, the clamp, `fx_delay` under the
  switches and the PC, live bit 9) and `top_tb` mode 5 (the delay turned
  on over the UART, a bit-exact delay model checked in place and at the
  DAC, dry again after the button resets control).

### `ctrl_regs` v4: the mod delay, chorus / flanger (2026-12-04)

The mod delay (spec effect #6, `mod_delay_stage`) gets five registers and
an on/off bit. `g_version` = 4. Like the delay, **it has no switch: it is
on only under PC control** (bit 7 and bit 5 both set), so with no PC the
pedal behaves exactly as before. In top it sits between the tone mux and
the delay, so the echoes repeat the swept sound.

**Register map v4** (v3 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | + bit 5 mod delay on (PC only) | `fx_mod` = bit 5 when PC control, else '0' | bit 7 = 0 |
| 0x09 | R/W | mod rate | phase step / 256, as 0x05 | `8 zeros & value & 8 zeros` → `mod_step` (32 bits) | 87 (0.25 Hz) |
| 0x0A | R/W | mod base | UQ11.5 samples (samples x 32), 0 .. 0xFFFF (42.67 ms) | unchanged → `mod_base` | 1536 (48 samples, 1 ms) |
| 0x0B | R/W | mod depth | UQ11.5 samples, the sweep above the base | unchanged → `mod_depth` | 7680 (240 samples, 5 ms) |
| 0x0C | R/W | mod feedback | Q1.15 unsigned, 0 .. below 1.0, as 0x07 | `"00" &` → Q.15 (18 bits) | 16 384 (0.5) |
| 0x0D | R/W | mod mix | Q1.15 unsigned, 0 dry .. 1.0 (0x8000) wet only, as 0x08 | `"00" &` → Q.15 (18 bits) | 16 384 (0.5) |
| 0x10 | R | live state | — | + bit 10 mod delay on | — |

- **Base and depth are UQ11.5,** not whole samples: the delay is
  fractional (linear interpolation between two neighbours), so the 5
  fraction bits let a setting sit between samples. The sweep is
  `D = base + depth x u`, u the triangle LFO 0 .. 1.
- **No clamps in ctrl_regs.** `mod_delay_stage` clamps D to 1 ..
  2047 - 1/8192 samples (the buffer is 2048 samples, 42.7 ms), feedback
  to below 1.0 and mix to 0 .. 1.0 itself. So any 16-bit base / depth is
  safe; base + depth above 42.7 ms just flattens the top of the sweep.
- **Settings:** a flanger is a short sweep with feedback (the defaults:
  1 .. 6 ms, 0.25 Hz, feedback 0.5); a chorus is a longer delay with
  little or no feedback (e.g. base 15 ms, depth 5 ms, 0.5 .. 1 Hz,
  feedback 0, mix 0.5).
- **Defaults in top:** `g_mod_rate_hz` (the tremolo's formula),
  `g_mod_base_ms` and `g_mod_depth_ms` (`round(ms / 1000 x 48 000 x 32)`:
  rounded once, so the fraction survives), `g_mod_feedback` and
  `g_mod_mix` (`round(x x 32 768)`).
- **fx.py:** `write mod_base 15`, `write mod_depth 5` (ms; refuses
  outside 0 .. 42.666 ms), `write mod_rate 0.5` (Hz),
  `write mod_feedback 0` (refuses ≥ 1.0), `write mod_mix 0.5`, then
  `write control 0xA0` to turn the mod delay on (PC control, the other
  effects off; 0xB0 adds the delay). `status` shows the mod delay line
  and the five settings. Base and depth use `mod_ms_to_reg` /
  `reg_to_mod_ms`; rate, feedback and mix reuse the tremolo rate's, the
  delay feedback's and the depth's conversions.
- **Checked by** `ctrl_regs_tb` (defaults, readback of 0x09..0x0D at the
  top of every range, `fx_mod` under the switches and the PC, live bit
  10, version 4) and `top_tb` mode 6 (the mod delay turned on over the
  UART, a bit-exact model checked in place and at the DAC, the sweep
  crossing whole samples, dry again after the button).

### `ctrl_regs` v5: the reverb (2026-12-09)

The reverb (spec effect #7, `reverb_stage`, Freeverb) gets three
registers and an on/off bit. `g_version` = 5. Like the delay, **it has no
switch: it is on only under PC control** (bit 7 and bit 6 both set), so
with no PC the pedal behaves exactly as before. In top it goes **last,
after the delay**, so each echo gets the room.

**Register map v5** (v4 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | + bit 6 reverb on (PC only) | `fx_reverb` = bit 6 when PC control, else '0' | bit 7 = 0 |
| 0x11 | R/W | reverb feedback (room size) | Q1.15 unsigned | `"00" &` → Q.15 (18 bits) | 27 525 (0.84) |
| 0x12 | R/W | reverb damping | Q1.15 unsigned | `"00" &` → Q.15 (18 bits) | 6 554 (0.2) |
| 0x13 | R/W | reverb mix | Q1.15 unsigned, 0 dry .. 1.0 (0x8000) reverb only | `"00" &` → Q.15 (18 bits) | 8 192 (0.25) |
| 0x10 | R | live state | — | + bit 11 reverb on | — |

- **0x0E and 0x0F are not used,** so the reverb's three registers stay
  together at 0x11 (0x10 is the live state). Writing them gives a NAK.
- **No clamps in ctrl_regs.** `reverb_stage` clamps feedback to 0 .. 0.98
  (32 113: at 1.0 the combs never fade), damping to 0 .. 0.4 (13 107) and
  mix to 0 .. 1.0 itself, so any 16-bit value is safe. fx.py still
  refuses values outside those ranges (`limited_q1_15`), to give a clear
  error instead of a setting the FPGA quietly changes.
- **Feedback** sets the decay time (Freeverb's room size: feedback = room
  x 0.28 + 0.7, so room 0 .. 1 is 0.70 .. 0.98); **damping** makes the
  tail darker (Freeverb's damp x 0.4). The defaults are Freeverb's room
  0.5 and damp 0.5.
- **Defaults in top:** `g_reverb_feedback`, `g_reverb_damp`,
  `g_reverb_mix` (reals, `integer(round(x * 32768.0))`).
- **fx.py:** `write reverb_feedback 0.9` (refuses above 0.98),
  `write reverb_damp 0.3` (refuses above 0.4), `write reverb_mix 0.3`,
  then `write control 0xC0` to turn the reverb on (PC control, the other
  effects off; 0xD0 adds the delay). `status` shows the reverb line and
  the three settings. The mix reuses the depth's conversion.
- **Checked by** `ctrl_regs_tb` (defaults, decode of 0x0E / 0x0F / 0x14,
  `fx_reverb` under the switches and the PC, live bit 11, version 5, every
  writable register its own value) and `top_tb` mode 7 (the reverb turned
  on over the UART, a bit-exact model checked in place and at the DAC,
  dry again after the button; the 60-frame run ends before the tail
  arrives at 1215 samples, so the tail itself is `reverb_stage_tb`'s job).

### `ctrl_regs` v6: the noise gate (2026-12-15)

The noise gate (effect #9, `noise_gate`) gets two registers and an on/off
bit. `g_version` = 6. Like the delay, **it has no switch: it is on only
under PC control** (bit 7 and bit 8 both set). In top it goes **first**,
before the distortion, so it gates the guitar's own level (after the
distortion the hiss would be squashed up to the notes' level).

**Register map v6** (v5 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | + bit 8 gate on (PC only) | `fx_gate` = bit 8 when PC control, else '0' | bit 7 = 0 |
| 0x14 | R/W | gate threshold | open level / 4, 2**23 = full scale, unsigned | `unsigned(15 downto 0)`, opens at value << 2 | 2 097 (-60 dBFS) |
| 0x15 | R/W | gate fade step | g's fall per sample once shut, Q.15 (1.0 = 32 768) | `unsigned(15 downto 0)` | 14 (48.8 ms) |
| 0x10 | R | live state | — | + bit 12 gate on | — |

- **0x16 and up were not used** (NAK) until v7 (the compressor, below).
  The control register's bit 8 and the live register's bit 12 are the
  first past the old 8 / 12-bit layouts.
- **Range:** the threshold covers about -126 dBFS (1) to -30 dBFS (65 535);
  the gate closes at half the open level. The fade covers 0.01 ms (65 535)
  to 682.7 ms (1). Every 16-bit value is safe in `noise_gate`.
- **Fixed in `noise_gate`** (generics, not registers): attack 1.33 ms
  (>> 6), release 21.3 ms (>> 10), hold 50 ms (2400 samples), ramp up
  1.33 ms (512 a sample).
- **Defaults in top:** `g_gate_threshold_dbfs` (-60.0) and
  `g_gate_fade_ms` (48.8), reals: `10 ** (dB / 20) x 2**23 / 4` and
  `32768 / (ms x 48)`, each rounded.
- **fx.py:** `write gate_threshold -55` (dBFS), `write gate_fade 20` (ms),
  then `write control 0x180` to turn the gate on (PC control, the other
  effects off). `status` shows the gate line and the two settings.
- **Checked by** `ctrl_regs_tb` (defaults, decode up to 0x15, 0x16
  ignored, `fx_gate` off without the PC and on with it, live bit 12,
  version 6, every register its own value) and `top_tb` modes 8 / 9 / 10
  (the gate turned on over the UART alone, with the hard clip and with
  the soft clip; a bit-exact model checked in place and at the DAC; hold
  2400 outlasts the 60-frame run, so shutting is `noise_gate_tb`'s job).

### `ctrl_regs` v7: the compressor (2026-12-17)

The compressor (effect #10, `compressor`) gets three settings, a read-only
gain-reduction meter and an on/off bit. `g_version` = 7. Like the gate,
**it has no switch: it is on only under PC control** (bit 7 and bit 9
both set). In top it goes **after the gate, before the distortion**: it
evens out the guitar's own level (the gate first, so the hiss between
notes isn't lifted by the make-up gain).

**Register map v7** (v6 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | + bit 9 compressor on (PC only) | `fx_comp` = bit 9 when PC control, else '0' | bit 7 = 0 |
| 0x16 | R/W | threshold | log2 units x 1024, signed: round(dBFS / 6.0206 x 1024) | `signed(15 downto 0)` | -4 167 (-24.5 dBFS) |
| 0x17 | R/W | slope | 1 - 1/ratio, Q0.16: round((1 - 1/R) x 65 536), at most 65 535 | `unsigned(15 downto 0)` | 49 552 (4.1:1) |
| 0x18 | R/W | make-up | log2 units x 1024: round(dB / 6.0206 x 1024) | `unsigned(11 downto 0)`; above 4 095 sends 4 095 | 1 174 (+6.9 dB) |
| 0x19 | R | gain reduction | — | the compressor's latest reduction, log2 units x 1024 | — |
| 0x10 | R | live state | — | + bit 13 compressor on | — |

- **0x1A and up were not used** (NAK) until v8 (the attack, below). A write
  to 0x19 is NAKed (read only).
- **Units:** the compressor works in log2 units (one octave = a doubling
  = 20 log10(2) = 6.0206 dB), x 1024, so a dB value is dB / 6.0206 x
  1024. No `10 ** (dB / 20)`: that is the gate's linear threshold.
- **Range:** the threshold covers -192.7 .. +192.6 dBFS, but the
  compressor's level never goes above about -6 dBFS (its envelope stops
  just short of full scale), so above that it never compresses. The
  slope covers 1:1 (0) to 65 536:1 (65 535, a limiter). The make-up
  covers 0 .. +24.07 dB. Every 16-bit value is safe.
- **Fixed in `compressor`** (generics, not registers): hard knee; attack
  5.3 ms (>> 8; a register since v8), release 171 ms (>> 13); 8 extra
  envelope fraction bits;
  log2 and exp2 from 64-entry tables. Latency 11 clocks.
- **Defaults in top:** `g_comp_threshold_dbfs` (-24.5), `g_comp_ratio`
  (4.1) and `g_comp_makeup_db` (6.9), reals, converted with the formulas
  above, each rounded (the slope with `minimum(65535, ...)` after the
  round).
- **fx.py:** `write comp_threshold -30` (dBFS), `write comp_ratio 6`,
  `write comp_makeup 4` (dB), then `write control 0x280` to turn it on
  (PC control, the other effects off). `read comp_reduction` gives the
  gain reduction now in dB; `status` shows the compressor line, the three
  settings and the gain reduction. The web app draws the gain reduction
  as a bar (polled every 200 ms with the live bits).
- **Checked by** `ctrl_regs_tb` (defaults 0xF00E / 49 152 / 1 020, decode
  up to 0x19, 0x1A ignored, the signed threshold, the make-up clamp, 0x19
  read only, `fx_comp` off without the PC and on with it, live bit 13,
  version 7), `compressor_tb` (bit-exact against
  `model/compressor_model.py`, 77 708 checks) and `top_tb` mode 11 (the
  compressor turned on over the UART alone, checked in place and at the
  DAC). On the board 2026-12-17: version 7, the defaults read back, a
  threshold write, and live bit 13 with control 0x280.

### v8: the compressor's attack (2026-12-26)

One more compressor setting; `g_version` = 8. By ear (2026-12-18) the fixed
5.3 ms attack let the pick click through, and the delay echoed it.

**Register map v8** (v7 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x1A | R/W | attack | shift n, 4 .. 8: round(log2(ms x 48)) | `unsigned(3 downto 0)`; below 4 sends 4, above 8 sends 8 | 8 (5.33 ms) |

- **What it is:** each sample the envelope closes 1/2**n of the gap to a
  louder input, so the time constant is 2**n samples:

  | n | 4 | 5 | 6 | 7 | 8 |
  |---|---|---|---|---|---|
  | attack | 0.33 ms | 0.67 ms | 1.33 ms | 2.67 ms | 5.33 ms |

- **The clamp** compares all 16 bits (20 gives 8, not its low 4 bits, 4).
  The register keeps what was written; fx.py and the web app show the
  clamped value.
- **0x1B and up are not used** (NAK).
- **Default in top:** `g_comp_attack_shift` (natural, 4 .. 8), passed on as
  it is; 6 (1.33 ms) since 2026-12-29, by ear. The 8 above is
  `ctrl_regs`' own, used only if top passes nothing.
- **fx.py:** `write comp_attack 1.3` (ms) sends the nearest of the five, 6,
  and reads back 1.33 ms; it refuses below 0.24 and above 7.5 ms. With a
  version 7 bitstream `status` stops at `comp_attack` (NAK); the web app
  shows "not on this board" instead.
- **Web app:** a slider with five marked stops (`server.SLIDER_STOPS`).
- **Checked by** `ctrl_regs_tb` (default, decode, the clamp at 0, 3, 9, 20,
  0x8000 and 0xFFFF, version 8), `compressor_tb` (every shift, 77 718
  checks) and `top_tb` (shift 6 from top's generic, all modes; mode 11
  through the compressor), in xsim. On the board 2026-12-27: all five
  settings write and read back.

### v9: the hum notch (2026-12-28)

An on/off bit for the hum notch (`hum_notch`: 50, 100 and 150 Hz, 5 Hz
wide); `g_version` = 9. Like the gate, **it has no switch: it is on only
under PC control** (bit 7 and bit 10 both set). In top it goes **first**, so
the gate and the compressor react to the playing and not the hum, and the
distortion can't turn hum into harmonics the notches would miss.

**Register map v9** (v8 plus):

| Reg | Access | Setting | PC sends | FPGA | Default |
|-----|--------|---------|----------|------|---------|
| 0x00 | R/W | control | + bit 10 hum notch on (PC only) | `fx_notch` = bit 10 when PC control, else '0' | bit 7 = 0 |
| 0x10 | R | live state | — | + bit 14 hum notch on | — |

- **No settings registers:** the frequencies and the width are fixed in
  `hum_notch`. **0x1B and up are still not used** (NAK).
- **An older bitstream** stores bit 10 (0x00 reads back as written) but does
  nothing with it: live bit 14 stays 0. fx.py and the web app show the
  notch as off there; the web app also warns that the versions differ.
- **fx.py:** `write control 0x480` turns it on (PC control, the other
  effects off); `status` shows the hum notch line.
- **Web app:** a Hum notch card, first in the list, with only a switch.
  Presets save it; one saved before v9 leaves it as it was.
- **Checked by** `ctrl_regs_tb` (`fx_notch` off without the PC and on with
  it, live bit 14, version 9) and `top_tb` mode 12 (the notch turned on over
  the UART alone, a bit-exact model checked in place and at the DAC), in
  xsim. On the board 2026-12-28: version 9, live bit 14 with control
  0x480, off with 0x400 (no PC control).

### v10: sample capture, for the spectrum (2026-12-31, on the board)

The PC reads a block of 4096 output samples and works out the spectrum
(webapp.md section 12). `g_version` = 10.

| Reg | Access | PC sends | FPGA does / replies |
|-----|--------|----------|---------------------|
| 0x1B | W | bit 0 = 1: start (bits 15..1: send 0, they do nothing yet) | clears "ready", stores the next 4096 valid samples; ACK |
| 0x1B | R | — | ACK + value: bit 0 = 1 when all 4096 are stored |
| 0x1C | R | the chunk number, 0 .. 15, as the read's 16-bit value | ACK + 256 samples, high byte first: 513 bytes, 45 ms |

- **Samples:** 16 bits, the top of the 24 (23 downto 8), taken just before
  the output gain. Two's complement.
- **The PC names the chunk; nothing moves on by itself.** Then a resend after
  a lost reply gets the same samples again, not the next ones.
- **RAM address = chunk (4 bits) & sample (8 bits):** no arithmetic. Only
  bits 3..0 of the chunk number are used.
- **Start while filling:** begins again from sample 0, so a resent start does
  no harm. "Ready" stays '1' until the next start, and is '0' at reset. The
  PC only reads chunks when it is '1'.
- 0x1C is read only (a write is NAKed). The spare bits of 0x1B could later
  choose what is captured (input or output).

**`cmd_decoder` must wait for room (`tx_full`).** The transmit queue holds
16 bytes, and a byte takes 8 530 clocks to go out. Replies were 3 bytes at
most, so `tx_full` was left open in top; a 513-byte reply would overflow it.
Send a byte only when `tx_full` = '0' **and** `s_tx_valid` = '0': the queue
stores a byte one clock after the decoder sends it, so `tx_full` is one
clock late, and sending on every clock would drop a byte at the last slot.

### v11: tone cutoff (2027-01-01, simulated only)

`g_version` = 11.

| Reg | Access | What | Value | Output | Default |
|-----|--------|------|-------|--------|---------|
| 0x1D | R/W | tone cutoff | a row of `tone_stage`'s table, 0 .. 63: 500 Hz x 16^(row / 63) | `natural range 0 to 63`; 64 and above send 63 | 41 (3038 Hz) |

- Hz to row: round(63 x log16(Hz / 500)).
- The filter walks to a new row, one every 4 samples (5 ms from end to end),
  because a jump clicks (`model/tone_table_model.py`).
- The register keeps what was written, as the delay time and the attack do.
- **fx.py:** `write tone_cutoff 1500` sends the nearest row (25) and reads
  back 1502 Hz. Below about 489 or above about 8178 Hz is refused.
- **Web app:** a slider on the Tone card, 64 stops, one per row. Presets
  save it; one saved before v11 leaves it as it was.
- A v10 pedal answers 0x1D with NAK; its cutoff is fixed at 3000 Hz.
- **Checked by** `ctrl_regs_tb`, `tone_stage_tb` and `top_tb` mode 4 (the
  cutoff moved over the UART, and put back by the button), in xsim.

### v12: a faster UART (2027-01-02)

`g_version` = 12. No new registers: the speed is 921 600 baud, not 115 200,
so that a spectrum (8 KB) doesn't take 0.8 s to send.

- `g_uart_clks_per_bit` = 107 in `top` (98 305 000 / 921 600 = 106.67), so
  918 738 baud really, 0.3 % slow. The receiver is tested to 3 %.
- One byte takes 10.9 us. The 1 ms timeout inside a command is unchanged.
- Half a bit is 107 / 2 = 53 clocks (VHDL rounds down), half a clock early:
  0.5 % of a bit.
- **fx.py** asks for the version at the fast speed, then at 115 200, so older
  bitstreams still work. At the wrong speed the question is a glitch or a
  broken byte to the pedal, never a command.

### Reading registers (user request, 2026-11-17)

Bit 7 of byte 1 = read. Still 3 bytes (value bytes ignored), so byte
counting, timeout and discard are unchanged; only st_lo's decision differs.

```
Write:  [ reg ]        [ hi ] [ lo ]  →  [ ACK ]
Read:   [ 0x80 | reg ] [ xx ] [ xx ]  →  [ ACK ] [ value hi ] [ value lo ]
Unknown register (or write to a read-only one)  →  [ NAK ]
```

Registers to read: the settings (raw 16-bit values as written), and
read-only **status** registers, e.g. 0x10 live state (effects actually on,
switch positions SW0..2, PC control), 0x11 locked / error counters, 0x7F
version constant (Python checks it).

Changes: ctrl_regs adds `reg_rdata` (16 bits, combinational from reg_addr)
and `reg_addr_writable`; cmd_decoder sends 3 bytes on 3 consecutive clocks
(new states st_rd_hi, st_rd_lo after st_lo; open: copy reg_rdata on the
first clock or read it live?); Python reads 1 byte, then 2 more on a read
ACK. Order: ctrl_regs (incl. read side) → decoder read path → Python.

### Earlier option comparison

| Option | PC side | FPGA side |
|--------|---------|-----------|
| **A. Binary packets**, e.g. 3 bytes: register number, value high byte, value low byte | a small Python script (`pyserial`) | simple: count 3 bytes, write a register |
| **B. Text commands** typed in a terminal, e.g. `trem 5.0` | any terminal (PuTTY, Tera Term) | harder: parse ASCII characters, digits, decimals |

A is easier in VHDL and the Python side is good practice; B is nicer to
use but the parser is a big step. Decide when the UART itself works.

Also to decide: which generics become runtime registers. Some are easy
(switch overrides, gains, tremolo depth). Some are built into tables at
elaboration (`g_soft_drive`'s tanh table) and would need a different design
to change at run time.

## 6. Order of work

1. `uart_tx` + testbench (Claude, with a model of the PC's receiver).
   Board test: the FPGA prints a fixed message, seen in a terminal on the PC.
2. `uart_rx` + testbench (Claude, with a model of the PC's transmitter).
3. Echo on the board: every byte typed comes straight back.
4. Protocol decision, command decoder, registers, Python (or terminal) side.
5. Effects controlled from the PC.

## 7. Open questions (user)

- Q1 Which of `uart_txd_in` / `uart_rxd_out` is the FPGA's input, and which
  its output? (Hint: the names describe the FTDI chip's pins.)
- Q2 At 115 200 baud and 98.305 MHz: clocks per bit (to the nearest whole
  number)? Percentage error from rounding? Counter width?
- Q3 Why does `uart_txd_in` need a 2-flip-flop synchroniser (like the
  switches), but the I2S `ad_sdout` input did not?
- Q4 How long is one byte on the wire at 115 200 baud, and how many bytes a
  second at most?
