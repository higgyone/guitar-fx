# Code review, 2026-12-31 (version 10)

An agent read the code (VHDL, Python, web app, scripts; most testbenches);
Claude then checked section 1 and a sample of section 3 against the code.
`rtl/` fixes are the user's; the rest Claude can do. Tick
items off as they are done.

**No bug found in how the pedal makes sound.**

## 1. Bugs

- [x] **Web app: another website could change the pedal** (`webapp/server.py`,
  `check_request`). "Load preset" and "Default" are POSTs with no body, and
  requests were not checked for where they come from (`Origin`). Fixed
  2026-12-31: a request from another site's page gets a 403, as the WebSocket
  already did. Tested in a browser: a page at another address reset a copy
  without the check, not the fixed one.
- [x] `model/comp_curve.py`: compares the board (attack shift 6 at power-up)
  with a model that uses 8. Up to ~0.25 dB out. Pass the board's attack.
  Measured after: within 0.17 dB everywhere, 0.03 dB above the knee.
- [x] `model/record_effects.py`: does not set drive, threshold, tremolo or
  delay, so a recording uses whatever was set before. Use `fx.DEFAULTS`.
  Found on the way: `--play` and `--rec` were swapped; fixed.
- [x] `webapp/static/app.js` `askServer`: "it may still have been applied" is
  said only for PUT, not for a preset load, Default or delete.
- [x] Same function: the 5 s limit stops at the reply's headers, so a
  connection lost part-way through the reply can hang.
- [x] `app.js` `showSwitches`: an old status arriving late could flip a switch
  back for a moment (suspected, unlikely).
- [x] `rtl/soft_start.vhd:26` (user): the counter's range comes from the mute
  time only, but it counts the ramp too. Fine with today's values (144 000 and
  2 048); it breaks if the ramp is ever longer than the mute. Fixed 2027-01-01;
  `soft_start_tb` now has a case with a long ramp.

## 2. Tests missing

- [x] `top_tb`: almost no effects on together (only gate + distortion), so an
  effect that skipped its neighbour would pass. Added `top_chain_tb`: every
  effect on together, then each one off in turn. The wiring is right.
- [x] `cmd_decoder_tb`: bytes arriving while the samples are being sent
  (test 18: they are ignored).
- [x] `test_spectrum.py`: always the fake; add one for the real board.

## 3. Comments and docs that are wrong or out of date

VHDL (user, or Claude for comments):

- [x] `top.vhd`: effect numbers (tremolo 4 .. reverb 8) differ from the blocks
  and spec.md (tone 4, delay 5, chorus 6, reverb 7).
- [x] `top.vhd:641, 655`: the real rate is 48 000.5 Hz (0.001 % fast), not
  48.0025 kHz. `:84`: the compressor adds 11 clocks, not 10. `:972`: soft clip
  4, not 3. `:291`: "4:1", but the default is 4.1.
- [x] `cmd_decoder.vhd`: a bad byte does not go to st_discard "in any state";
  the state list lacks the two read states; "value ignored for a read" is not
  true of 0x1C (also `fx.py`, uart.md); `tx_data` is not only ACK / NAK / CAN.
- [x] `noise_gate.vhd:2`, `compressor.vhd:3`: the hum notch is first now.
- [x] `uart.vhd:26` (and `uart_tb`): the echo test in top is gone.
- [x] "2083 clocks per sample" is 2048: `delay_stage.vhd:44` and the testbenches
  for delay, gain, gain file, hard clip, soft start.
- [x] `mod_delay_stage.vhd:35`: latency 7, but 8 the way other blocks count.

The rest:

- [x] `top_tb`: "modes 5 .. 8" is 5 .. 12; `:1185` the gate's input is the
  notch mux.
- [x] `fake_fpga.py:20`, `spectrum.py:4`: the capture is on the board now.
- [x] `server.py`: endpoint list lacks `/api/spectrum`; `:1605` "every second"
  (WebSocket now); `:101` 42.7 ms (48.8).
- [x] `fx.py`, `comp_curve.py`: old power-on values called "top's"
  (now 48.8 ms, -24.5 dBFS, 4.1:1, +6.9 dB). `fx.py:265, 1118, 1124`: bit and
  decimal counts.
- [x] `app.js:1201`: a comment above the wrong function.
- [x] `run_gain_stage.py:15, 36`: it runs GHDL itself now.
- [x] `create_project.tcl:95`: unfinished comment.
- [x] Found on the way: `fake_fpga.py` powered up with the old gate and
  compressor values. Fixed, with a test that compares it with `fx.DEFAULTS`.
- [x] Docs: uart.md line 3 "No VHDL yet"; webapp.md section 7 version 9;
  spec.md section 4 "100 MHz"; vivado_todo.md old test counts, no v10 entry.

## 4. Hard to follow (clear before clever)

- [x] `ctrl_regs.vhd`: register numbers were bare, some decimal, some hex. Now
  named constants (`c_reg_mod_base`).
- [x] `hum_notch.vhd`: states started `s_`, like signals; now `st_`, as the others.
- [x] `soft_start.vhd`: no header comment.
- [x] `i2s_rx.vhd`: unnamed 24 and 25, now `c_last_bit` and `c_done`.
- [x] `server.py`: dense bit expressions, now `with_control_bit`.
- [x] `fake_fpga.py` `_made_up_samples` and `_live`, now in named steps.
- [x] `app.js` `drawSpectrum`: split into named steps (and bars added).
- [x] `top_tb` `uart_pc_tx`'s if chain: now a table, `control_for_mode`.

Not looked at closely: the checking code in the testbenches for allpass, comb,
compressor, delay, gain (both), hard and soft clip, tremolo, i2s, noise gate,
reverb, tone and uart.
