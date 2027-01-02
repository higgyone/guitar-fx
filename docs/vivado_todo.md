# Vivado-PC TODO

Tasks that need Vivado. Tick them off on the Vivado PC and push.

- [x] Installed Vivado version: **2025.2** on the Claude PC. Keep the
  other PC on the same version (a project made by a newer Vivado won't open
  in an older one; the script itself is version-neutral).
- [x] `scripts/create_project.tcl` builds the project (tested 2026-10-30:
  part, VHDL-2008 file types, sim-only testbenches, runtime `all`).
- [x] UART / PC control (2026-11-18, laptop; done 2026-11-19: all four
  top_tb modes pass, WNS +0.722 ns, status and write work): re-run
  `scripts/create_project.tcl` (new: uart_*, cmd_decoder, ctrl_regs and
  testbenches); run `top_tb` in all four modes (`g_mode` 0..3) with the
  real Clocking Wizard; build, program. Then, with the venv:
  `.venv\Scripts\python -m serial.tools.list_ports -v` (find the Arty's
  COM port), `fx.py --port COMx status`, `fx.py --port COMx write
  control 0x85` (PC control: distortion + tremolo on), `status` again,
  `write control 0` to hand back to the switches. (The `.venv` doesn't
  exist on a fresh PC: `python -m venv .venv`, then
  `.venv\Scripts\python -m pip install -r model\requirements.txt`.)
  Don't `run all` after `launch_simulation`: the runtime is already
  `all`, and running on past top_tb's `finish` fails with an index error.
- [x] UART stage 2 (2026-11-23, laptop, after the user's fx.py
  conversions; done 2026-11-25: top_tb modes 0..4 pass, WNS +1.605 ns,
  in the flash, board test passed, PR #48): no new files, but tremolo_stage, ctrl_regs and top
  changed. Run `top_tb` in all five modes (`g_mode` 0..4) with the real
  Clocking Wizard (mode 3 is now 150 Hz and writes depth 0 over the
  UART); build (check WNS), program. Then `fx.py --port COMx status`
  (version 2, tremolo depth 0.5, rate 5.0011 Hz), SW2 up and
  `write tremolo_rate 8`, `write tremolo_depth 1.0` (should dip to
  silence), `write control 0x88` (PC control, tone filter on, the rest
  off), `write control 0` to hand back to the switches.
- [x] Delay (2026-11-27, branch `effect-delay`, after the user's fx.py
  delay conversions; done 2026-11-29: board test passed, measured
  through a USB audio loopback, in the flash): re-run `scripts/create_project.tcl` (new:
  `rtl/delay_stage.vhd`, `sim/delay_stage_tb.vhd`). `top_tb` modes 0..5
  already pass in CLI xsim; build (check WNS, and the utilisation report:
  24 RAMB36 for the delay buffer; built 2026-11-27: WNS +0.667 ns,
  24 RAMB36 in `delay_stage`), program. Then `fx.py --port COMx
  status` (version 3, delay off, 250 ms / 0.5 / 0.5), `write control 0x90`
  (PC control, delay only: echoes 250 ms apart, each half the last),
  `write delay_time 400`, `write delay_feedback 0.8` (longer tail),
  `write delay_mix 1.0` (echo only), `write control 0x91` (distortion +
  delay), `write control 0` to hand back to the switches (delay off).
- [x] Chorus / flanger (2026-12-04, branch `effect-chorus`; done
  2026-12-04: WNS +0.699 ns, 27 RAMB36 + 2 RAMB18, 20 DSPs; board test
  passed through the USB loopback; in the flash, `status` version 4):
  re-run
  `scripts/create_project.tcl` (new: `rtl/mod_delay_stage.vhd`,
  `sim/mod_delay_stage_tb.vhd`; the script globs rtl/ and sim/).
  `top_tb` modes 0..6 already pass in CLI xsim. Build: check WNS (was
  +0.667 ns), block RAM (was 26 RAMB36 + 1 RAMB18; the 2048 x 24 buffer
  should add about 1 RAMB36 + 1 RAMB18) and DSPs (+5). Program, then
  `fx.py --port COMx status` (version 4, mod delay off, 0.2489 Hz, 1 ms,
  5 ms, 0.5, 0.5), `write control 0xA0` (PC control, mod delay only: the
  default flanger, a slow 1 .. 6 ms sweep), `write mod_rate 1`; a chorus:
  `write mod_base 15`, `write mod_depth 5`, `write mod_feedback 0`,
  `write mod_rate 0.5`; `write control 0xB0` (chorus + delay), `write
  control 0` to hand back to the switches. Loopback measurement idea: a
  steady tone through the flanger shows a comb whose notches move at the
  LFO rate; a burst shows the wet copy D after the dry one, D sweeping.
  Then the flash (`program_flash.tcl`, `status` after a power cycle).
- [ ] Web app tests on the board (branch `webapp-spec`, 2026-12-06): after
  `pip install -r model\requirements.txt`, run
  `.venv\Scripts\python -m pytest webapp -v --board COMx`. The fake-only tests
  are skipped (37 tests then, about 245 now). Any failure that passes on the fake means
  `fake_fpga.py` and the FPGA disagree. Repeat after every new bitstream.
- [x] Compressor attack register (branch `compressor-attack`, 2026-12-26):
  no new files. All 12 `top_tb` modes already pass in CLI xsim. Built
  2026-12-26 in `build/vivado/`: timing met, WNS +0.402 ns (was
  +0.465). In the flash 2026-12-27, `fx.py status` reads version 8 (the
  ear test is in progress.md). This build also
  brings the by-ear power-on defaults (`power-on-defaults`).
- [x] Hum notch (branch `hum-notch`, 2026-12-28): new files `hum_notch.vhd`
  and its testbench, so `scripts/create_project.tcl` re-run. All 13
  `top_tb` modes pass in CLI xsim. Built in `build/vivado/`: timing met,
  WNS +0.535 ns (was +0.402), 52 DSPs. In the flash the same day (this time
  it answered without pressing PROG), `fx.py status` reads version 9; the
  web app tests pass on the board (166 passed, 48 skipped). By ear
  2026-12-29: no hum difference in this setup, kept (off at power-up).
- [x] Compressor attack default 1.33 ms (2026-12-29): no new files. Timing
  met, WNS +0.436 ns; in the flash, power-on settings checked, web app
  tests on the board: 168 passed, 49 skipped.
- [ ] New testbench `sim/top_chain_tb.vhd` (2027-01-01): re-run
  `scripts/create_project.tcl` to have it in the Vivado project. It passes in
  CLI xsim. No new bitstream is needed.
- [x] Sample capture, version 10 (branch `spectrum`, 2026-12-31): new files
  `sample_capture.vhd`, its testbench and `top_capture_tb.vhd`, so
  `scripts/create_project.tcl` re-run. Timing met, WNS +0.340 ns; in the
  flash, `fx.py status` reads version 10.
