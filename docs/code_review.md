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
- [ ] `model/comp_curve.py`: compares the board (attack shift 6 at power-up)
  with a model that uses 8. Up to ~0.25 dB out. Pass the board's attack.
- [ ] `model/record_effects.py`: does not set drive, threshold, tremolo or
  delay, so a recording uses whatever was set before. Use `fx.DEFAULTS`.
- [ ] `webapp/static/app.js` `askServer`: "it may still have been applied" is
  said only for PUT, not for a preset load, Default or delete.
- [ ] Same function: the 5 s limit stops at the reply's headers, so a
  connection lost part-way through the reply can hang.
- [ ] `app.js` `showSwitches`: an old status arriving late could flip a switch
  back for a moment (suspected, unlikely).
- [ ] `rtl/soft_start.vhd:26` (user): the counter's range comes from the mute
  time only, but it counts the ramp too. Fine with today's values (144 000 and
  2 048); it breaks if the ramp is ever longer than the mute.

## 2. Tests missing

- [ ] `top_tb`: almost no effects on together (only gate + distortion), so an
  effect that skipped its neighbour would pass. The wiring is right today.
- [ ] `cmd_decoder_tb`: bytes arriving while the samples are being sent.
- [ ] `test_spectrum.py`: always the fake; add one for the real board.

## 3. Comments and docs that are wrong or out of date

VHDL (user, or Claude for comments):

- [ ] `top.vhd`: effect numbers (tremolo 4 .. reverb 8) differ from the blocks
  and spec.md (tone 4, delay 5, chorus 6, reverb 7).
- [ ] `top.vhd:641, 655`: the real rate is 48 000.5 Hz (0.001 % fast), not
  48.0025 kHz. `:84`: the compressor adds 11 clocks, not 10. `:972`: soft clip
  4, not 3. `:291`: "4:1", but the default is 4.1.
- [ ] `cmd_decoder.vhd`: a bad byte does not go to st_discard "in any state";
  the state list lacks the two read states; "value ignored for a read" is not
  true of 0x1C (also `fx.py`, uart.md); `tx_data` is not only ACK / NAK / CAN.
- [ ] `noise_gate.vhd:2`, `compressor.vhd:3`: the hum notch is first now.
- [ ] `uart.vhd:26` (and `uart_tb`): the echo test in top is gone.
- [ ] "2083 clocks per sample" is 2048: `delay_stage.vhd:44` and the testbenches
  for delay, gain, gain file, hard clip, soft start.
- [ ] `mod_delay_stage.vhd:35`: latency 7, but 8 the way other blocks count.

The rest:

- [ ] `top_tb`: "modes 5 .. 8" is 5 .. 12; `:1185` the gate's input is the
  notch mux.
- [ ] `fake_fpga.py:20`, `spectrum.py:4`: the capture is on the board now.
- [ ] `server.py`: endpoint list lacks `/api/spectrum`; `:1605` "every second"
  (WebSocket now); `:101` 42.7 ms (48.8).
- [ ] `fx.py`, `comp_curve.py`: old power-on values called "top's"
  (now 48.8 ms, -24.5 dBFS, 4.1:1, +6.9 dB). `fx.py:265, 1118, 1124`: bit and
  decimal counts.
- [ ] `app.js:1201`: a comment above the wrong function.
- [ ] `create_project.tcl:95`: unfinished comment. `run_gain_stage.py:15, 36`:
  it runs GHDL itself now.
- [ ] Docs: uart.md line 3 "No VHDL yet"; webapp.md section 7 version 9;
  spec.md section 4 "100 MHz"; vivado_todo.md old test counts, no v10 entry.

## 4. Hard to follow (clear before clever)

- [ ] `ctrl_regs.vhd` (user): register numbers are bare, some decimal, some hex.
  Named constants (`c_reg_mod_base`) would read better.
- [ ] `hum_notch.vhd` (user): states start `s_`, like signals; others use `st_`.
- [ ] `soft_start.vhd`: no header comment. `i2s_rx.vhd`: unnamed 24 and 25.
- [ ] `server.py:1027-1030, 1511`: dense bit expressions.
- [ ] `fake_fpga.py` `_made_up_samples`; `app.js` `drawSpectrum`; `top_tb`
  `uart_pc_tx`'s if chain.

Not looked at closely: the checking code in the testbenches for allpass, comb,
compressor, delay, gain (both), hard and soft clip, tremolo, i2s, noise gate,
reverb, tone and uart.
