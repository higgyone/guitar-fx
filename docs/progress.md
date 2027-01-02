# Progress log

Where the project stands and what comes next. **Read this at the start of
every session (either PC); update it at the end.**

## Where it stopped (2027-01-01, Vivado PC)

**Next: `rtl/eq_stage.vhd`, the three-band EQ, on branch `three-band-eq`.**
The Python model is done and the formats settled (see "Three-band EQ" below).
Claude walks through the ports, the order of the steps and what each clock
does; the user writes it; Claude writes the testbench. The pieces are ones the
user has built: `hum_notch`'s state machine and shared multiplier, and
`tone_stage`'s table and walk.

- Everything up to version 12 is in `main` (merged 2027-01-02) and the older
  branches are deleted. Only `three-band-eq` goes on, for the EQ.
- By ear, 2027-01-02: the cutoff slider and the spectrum pass. The nine
  presets are set. The faster UART is in (version 12).
- The board has version 12 in its flash.

## Priorities (set 2026-11-07)

**Now:**
1. ~~The preamp PCB (PR #6)~~ built, bench-tested and played with the
   guitar 2026-11-24, see "Preamp board built + first guitar test".
2. Implementing the effects (spec section 6), on top of the working I2S path.

**Later (not before the PCB and effects):**
- **Variable tone cutoff (learning + implementation, decided 2026-11-23).**
  The biquad coefficients need cos/sin(2 pi fc / fs) and a divide by a0, so
  a run-time cutoff can't be a simple register. Options, simplest first:
  (1) coefficient ROM built at elaboration with math_real (e.g. 64
  cutoffs), the register picks an entry; (2) CORDIC (sin/cos, shifts and
  adds, ~16-20 clocks) + an iterative divider (~1 clock per bit), a good
  learning exercise; (3) a softcore (MicroBlaze V / small RISC-V) doing
  the maths in C, overkill for this alone. The audio path stays in
  hardware either way; only the coefficients change. Also: change
  coefficients without a click (swap between samples, or ramp).
  **Started 2027-01-01: option 1, branch `tone-cutoff`** (from `spectrum`,
  so merge `spectrum` into main first). 64 rows, 500 Hz .. 8 kHz, each x 1.045
  the last; row 41 (3038 Hz) the default. `model/tone_table_model.py`
  (Claude) checks every row: within 0.036 dB of the exact filter, stable,
  rounding noise -117 dBFS. Store b0, b1, a1, a2 (b2 = b0 in every row; b1
  isn't always 2 x b0). **Walk to a new row, one every 4 samples:** end to
  end in one jump clicks 12 dB below the note, walking 62 dB below.
  ![tone table](img/tone_table.png)
  - [x] Python model (Claude).
  - [x] Table, walk and `cutoff_row` input in `tone_stage` (user,
    2027-01-01); `tone_stage_tb` updated (Claude): moving cutoff, rows 0, 41
    and 63, six broken copies caught. The old fixed
    constants and `g_cutoff_hz` are gone; top's `g_tone_cutoff_row` (41)
    is the power-up row.
  - [x] Register 0x1D (the row, 64 and above give 63) and the wiring in top
    (user; the repetitive lines Claude), version 11. Simulated only:
    `top_tb` mode 4 moves the cutoff over the UART.
  - [x] `fx.py` (`tone_cutoff`, in Hz), the fake pedal and the web page's
    slider, one stop per row (Claude). Tried on the fake pedal only.
  - [x] Version 11 built (2027-01-01, Vivado PC): timing met, **WNS +0.336
    ns** (version 10: +0.340), WHS +0.024. Worst path: noise gate output
    gain to the delay's dry mix gain. The worst through `tone_filter` has
    2.824 ns. 4256 LUTs, 52 DSPs, block RAM unchanged.
  - [x] **Version 11 is in the flash** (2027-01-01): the board answers as 11,
    and 0x1D takes 500, 1502, 8000 and 3038 Hz and reads each one back.
  - [x] Measured on the board (2027-01-01): a test sound in, captured before
    the output gain, at five cutoffs. Within 0.22 dB of the table down to
    -30 dB.
    ![measured](img/tone_real.png)
  - [x] No clicks measured (2027-01-01): a 211 Hz note, the cutoff thrown end
    to end. Loudest above 2 kHz: 50 dB below the note, the same as the
    background with the cutoff still (49). A jump would be about 12.
  - [x] By ear: the cutoff slider with the guitar (2027-01-02, user): fine.
- [x] **A guide to the settings (done 2027-01-01, user's request;
  Claude):** [settings.md](settings.md), its graphs drawn by
  `model/settings_graphs.py`. Re-run that if a default or a model changes.
- **Three-band EQ (started 2027-01-01, branch `three-band-eq`, from
  `style-presets`).** After the tone control. Bass: low shelf, 120 Hz.
  Middle: peak, 650 Hz, Q 0.7. Treble: high shelf, 3000 Hz. Each -12 .. +12
  dB in 1 dB steps (25 rows, row 12 = 0 dB, the default). Three biquads in a
  chain, sharing one multiplier as `hum_notch` does, each with a table as
  `tone_stage` has. Settled by `model/eq_model.py`:
  - Coefficients **Q4.21** (25 bits): treble at +12 dB needs -5.29, and with
    16 fraction bits the bass curve is up to 0.84 dB out (21: 0.025).
  - Samples inside the filters **Q5.30** (35 bits): with Q1.23's 23 fraction
    bits the noise is -94 dBFS at worst (30: -137). The worst possible input
    reaches 10.2, so 5 whole bits. 25 x 35 should fit 2 DSPs.
  - Only the end rounds and saturates to Q1.23. All at 0 dB: the output is
    exactly the input.
  - **Walk a row every 16 samples** (8 ms end to end): clicks 53 dB or more
    below the note; one jump, 27 below.
  ![EQ curves](img/eq_curves.png)
  - [x] Python model (Claude).
  - [ ] `rtl/eq_stage.vhd` (user) and its testbench (Claude).
  - [ ] Registers (three rows), control and live bits, top, version 13.
  - [ ] `fx.py`, the fake pedal, the web page, `settings.md`, the presets.
- **Looper (decided 2026-11-25; the user wants one).** Record a riff,
  play it back on a loop and play over it (overdub). Needs the Arty's
  256 MB DDR3L (block RAM tops out at ~1 s on the 35T; DDR3 holds ~30 min
  of 24-bit 48 kHz audio): Xilinx MIG memory controller IP, its AXI /
  native interface (requests, bursts, variable latency), FIFOs between the
  audio side and the memory side. Bandwidth is no problem (~0.3 MB/s per
  stream). Controls: record / play / overdub / clear on a button or the
  UART. Do it after the block-RAM delay (effect #5), which teaches the
  circular buffer first.
- [ ] **Real-time spectrum of the output (added 2026-12-29, user's
  request).** A live graph of level against frequency, e.g. to see the hum
  at 50 / 100 / 150 Hz drop with the notch, or the harmonics the distortion
  adds. The raw audio doesn't fit the UART: 48 kHz x 24 bits is 144 kB/s,
  115 200 baud carries 11.5 kB/s. Options, simplest first: (1) no VHDL:
  record the line out with the PC's sound card and do the FFT in the web
  app or Python; (2) the FPGA stores a block of output samples in Block
  RAM, the PC reads it over the UART and does the FFT (4096 samples: 11.7
  Hz per bin, ~2 of the 5.5 free RAMB36, ~0.7 s a block at 16 bits, so a
  faster baud rate would help); (3) the FFT in the FPGA, sending only the
  levels: the most to learn (butterflies, twiddle ROM, windowing, block
  scaling), and it needs Block RAM and DSPs.
  **Decided 2026-12-29: option 2** (the user's idea: samples over the
  UART, the maths in Python). Exact samples, no adapter hiss or ground
  loop. Tap just before the output gain; an input tap maybe later.
  Branch `spectrum`:
  - [x] `model/spectrum.py` (Claude, at the user's request): Hann window,
    FFT, dBFS; checks itself and plots a test signal.
  - [x] Capture block (user, 2026-12-31): `rtl/sample_capture.vhd`, right
    first time; `sample_capture_tb` (Claude) passes with 16 and 4096
    samples and catches six broken versions.
  - [x] A block-read command (user): one command sends back many samples,
    in short chunks so the sliders still answer. 0x1B (start, ready) is in
    `ctrl_regs`, 0x1C (512 bytes, waiting for `tx_full`) in `cmd_decoder`;
    connected in top, version 10, on the board (2026-12-31).
  - [x] The live graph on the web page (Claude, 2026-12-31): works on the
    fake FPGA's made-up sound; the UART commands (0x1B, 0x1C) are agreed:
    uart.md section 5, v10.
  - [x] By ear / eye with the guitar (2027-01-02, user): works, but updates
    too slowly (about 1.5 s a graph, 0.77 s of it the UART).
  - [x] **Faster UART, version 12 (2027-01-02):** `g_uart_clks_per_bit` 853
    -> 107 (921 600 baud, 0.3 % slow; Claude made the edit, user's request).
    `fx.py` tries both speeds, the page's pause went from 150 to 50 ms. Every
    testbench that touches it passes, the UART ones at 107 as well. Built:
    WNS +0.240 ns, WHS +0.034, 4254 LUTs, 52 DSPs. In the flash and verified;
    the board answers as 12.
  - Measured: 4096 samples 0.78 -> 0.34 s, a graph 1.5 .. 1.9 -> 1.0 s.
  - [x] **The USB chip's latency timer, 16 -> 1 ms** (a Windows setting, user,
    2027-01-02, this PC). Every reply waited for it. Device Manager, Ports,
    USB Serial Port, Port Settings, Advanced, Latency Timer. Windows asked for
    a restart, but opening the port again was enough. Now: one register 1.0 ms
    (was 16), 4096 samples 0.10 s, **a graph every 0.29 s**, a whole status
    0.03 s (was 0.5 .. 0.9).
  - [ ] The same setting on the laptop.
- [x] **Agent review of the code (user's request; run 2026-12-31).**
  Findings, being worked through: [code_review.md](code_review.md). An agent reads the code (VHDL, testbenches,
  Python, web app) and lists issues: bugs, wrong or stale comments, and code
  that is hard to follow. The user prefers clear, wordier code to short,
  clever code, so it should flag clever one-liners, and not suggest making
  code shorter for its own sake. Findings first, no edits; `rtl/` fixes are
  the user's.
- [x] **The PCB logo in the web app (added 2026-12-29, user's request).**
  The guitar / amp / lightning bolt from the preamp's silkscreen,
  `hardware/preamp/art/guitar_amp_bolt.svg`, beside the page's title
  (Claude, 2026-12-29).
- **Pmod rotary encoder (added 2026-11-29; the user has one).** Turn a
  knob to change effect settings on the board, without the PC. New ideas:
  quadrature decoding (two signals 90° apart; the order of their edges
  gives the direction), synchronising and debouncing the inputs, and the
  push button. Writes the same ctrl_regs registers as the UART (so the
  two sources need a rule for who wins). Something has to show which
  setting the knob changes: the LEDs, or the UART `status`.
- **Port to the Nexys A7 (added 2026-11-29, made a planned port
  2026-12-04; the user has one).** A second target, mainly for more
  switches: 16 switches (one per effect, plus settings), 16 LEDs, 5 push
  buttons and an 8-digit 7-segment display (could show the setting the
  encoder changes). If it is the A7-100T: ~135 RAMB36 (vs 50 here), more
  room for reverb and longer delays; DDR2, not DDR3, for a looper.
  **No usable audio ADC / DAC on the board:** its audio is a PWM output
  (a pin plus a low-pass filter to a mono jack) and a PDM MEMS
  microphone; the FPGA's own XADC (on the JXADC Pmod header) is 12-bit
  with a 0 .. 1 V input, far short of the Pmod I2S2's 24-bit CS5343 /
  CS4344. So the Pmod I2S2 and the preamp move across to one of its Pmod
  ports, unchanged. Needs its own XDC (pins, switches), clock wizard
  settings (its clock is 100 MHz, like the Arty's), and the part in
  `create_project.tcl` (a board choice in the script, so one repo builds
  both). Check which variant it is (50T or 100T).
- **Web app from the iPhone (added 2026-12-15).** Simplest first: the
  existing server on the PC, listening on `0.0.0.0`, opened from the
  phone's Safari over the home Wi-Fi (Q1.2; answer Q5.1 first). Without
  the PC: iOS has no Web Serial and blocks USB-UART cables, so an ESP32
  Wi-Fi bridge (talks to the Arty's UART, serves the page, WebSocket
  instead of the server's REST calls). Fallback: a BLE-UART module
  (e.g. HM-10) and the Bluefy browser (has Web Bluetooth). The VHDL UART
  stays unchanged either way.
  **Step 1 built 2026-12-15 (Claude, branch `webapp-lan`):**
  `webapp\server.py --lan` (token + QR code + Host check, Q5.1); try it
  from the phone with [learning/02_webapp_on_the_phone.md](learning/02_webapp_on_the_phone.md)
  section 8 (Windows firewall: Private only).
- **Web app for the settings — version 1 done 2026-12-11** (spec in
  [webapp.md](webapp.md), branch `webapp-spec`, PR to main). main merged in
  with the reverb (sliders, switch, live bit, `EXPECTED_VERSION = 5`); 91
  tests on the fake, 61 on the board (after the review fixes); tried in the browser on the board;
  the Arty's port found by its USB IDs (0403:6010), so `--port` is
  optional in fx.py, the server and `record_effects.py`. Run:
  `.venv\Scripts\python webapp\server.py`, then http://127.0.0.1:8000.
  **Live state over a WebSocket (version 3) built 2026-12-15** (Claude,
  branch `webapp-websocket`, built on `webapp-presets`, webapp.md
  section 11): the server polls the board once for every page and
  pushes changes (a change in one tab shows in another in ~10 ms);
  Origin + token checks; 17 new tests (191 in all); tried in two browser
  tabs. Needs `pip install -r model\requirements.txt` (adds
  websockets). Tried on the iPhone by the user (fake): live updates show.
  Then (user's asks): the PC control help behind an "i" button, names
  without underscores ("drive gain"), and no unused decimal places
  (`server.PAGE_DECIMALS`: drive gain 2.00, out gain / threshold 3,
  delay time whole ms; a test checks every setting against its slider
  step; the feedbacks keep 3 on purpose). Not yet on the board. History
  below.
  **Presets (version 2) built 2026-12-15** (Claude, branch
  `webapp-presets`, [webapp.md](webapp.md) section 10): save / load /
  delete named sounds from a bar under PC control; kept in
  `webapp/presets.json`, in git (commit it after saving on the page), 11
  starter presets; 28 new tests (174 in all, fake); tried in the
  browser, and on the iPhone by the user (fake). Not yet on the board.
  **2026-12-06 (phone, spec only):** decided REST `GET`/`PUT
  /api/registers/{name}`, verbose errors 400 / 404 / 405 / 422 / 503,
  read-back rounded on the server, one lock round the COM port, the
  server owns the `control` read-modify-write, sliders send on `input`
  with the read-back in a label, 1 s status poll, PC / Switches toggle,
  `webapp/` folder; presets later. `REGISTERS` becomes a `Register`
  dataclass with `read_only`. Must be portable between laptops (all Windows): find
  the Arty's COM port by USB IDs, `--port` override.
  **Built 2026-12-06 (Claude, user on the phone; plumbing, so allowed):**
  `webapp/server.py` (GET registers / status, PUT control bits, one lock,
  verbose 404 / 405 / 422 / 503, version check against
  `fx.EXPECTED_VERSION`), `webapp/static/` (cards, switches, PC toggle,
  Pico CSS copied in), `webapp/test_server.py` + `conftest.py` (36 tests +
  1 strict xfail on the fake; `--board COMx` for the real Arty). Two
  review-agent passes on the code and one on the tests, all fixed; details
  in webapp.md section 8. Try: `pip install -r model\requirements.txt`,
  `.venv\Scripts\python webapp\server.py --fake`, http://127.0.0.1:8000.
  **Done 2026-12-07 (laptop): [fx_dataclass_task.md](fx_dataclass_task.md)
  on branch `webapp-dataclass`** (user, with Claude doing the boilerplate
  on request): step 1 `Register(addr, fmt, read_only)`, `write` refuses
  `live` / `version` before sending; step 2 `LIVE_BITS`, `CONTROL_BITS`,
  `SETTINGS` in fx.py, `show_status` reads the live bits by name
  (`is_set` / `on`) and loops over `SETTINGS` (output checked unchanged);
  step 3 `Format(unit, decimals)` + `FORMATS` and `raw_to_number` (the
  scaling alone, for the server), `from_raw` built from them, sensible
  decimals (`5.00 Hz`, `250.0 ms`, `1.00 ms`, `0.50`, gains / threshold 4
  places); step 4 `send_command` clears the receive buffer before every
  try (`reset_input_buffer` in `Port` and `FakeFpga`), the late-reply
  test no longer xfail. Code review after: fx.py catches a pulled cable
  (`OSError`) too, the self-test checks every format has a `FORMATS`
  entry, comments put back on `CONTROL_BITS`; a late reply can still give
  one wrong answer (comment says so). **37 tests pass**; Python checks
  green. Merged into `webapp-spec` (fast-forward) and the branch deleted.
  **Sliders done 2026-12-07 (Claude, laptop, fake FPGA):**
  `PUT /api/registers/{name}`, value + unit in every reply, a slider +
  number box + read-back label per setting; 77 tests pass; tried in the
  browser (number box, drag, a refused value). Code review: 5 findings,
  all fixed (incl. `fx.to_raw` now refuses `inf` / `nan`). Details in
  webapp.md section 8. **Next:** (1) `python -m serial.tools.list_ports
  -v` with the Arty plugged in: its VID / PID (Q3.2). (2) On the board:
  `pytest webapp -v --board COMx`, and try the sliders by ear.
  **Bump `fx.EXPECTED_VERSION` with every ctrl_regs version.**
  **End of session 2026-12-07 (laptop):** number boxes show the label's
  decimal places (3.00, not 3); all web app work committed and pushed on
  `webapp-spec` (38 commits ahead of `main`; PR to `main` after the board
  test). Next on the laptop (branch `effect-reverb`, where comb_filter,
  allpass_filter and both testbenches are done): `reverb_stage` sections
  3-6 (user), then `reverb_stage_tb` (Claude).
  **End of session 2026-12-06 (phone):** Q5.1 (home-network security)
  decided in webapp.md; only Q3.2 (USB IDs, needs the board) is open. Two
  branches: `webapp-spec` and `webapp-dataclass` (fx.py half done
  2026-12-07, see above; merge it into `webapp-spec`). Reverb questions
  waiting (thread, 2026-12-06): worst case of `bufout - in`, `shift_right`
  vs a 0.5 gain_stage on -3, the block RAM budget for 8 combs + 4
  all-passes, and comb_filter's reset question (in the reverb section on
  branch `effect-reverb`). A page in the browser
  (sliders, switches, the live status) instead of typing `fx.py`
  commands. Backend: **FastAPI** (Python) importing `model/fx.py` as a
  library: `REGISTERS`, the conversions (`to_raw` / `from_raw`),
  `write_reg` / `read_reg`. One process owns the COM port, so the
  backend is the only thing that talks to the board (the `fx.py` command
  line and `record_effects.py` can't run while it has the port).
  Endpoints, roughly `GET /status` (every register, in units) and
  `POST /write` (register + value, checked by the same conversions, so a
  bad value gets fx.py's error message back). Frontend: a static HTML /
  JavaScript page served by FastAPI. Later, a WebSocket that pushes the
  live state when the switches change. New ideas: HTTP / REST, JSON, async
  Python, pydantic validation, a browser front end. `--fake` (fake_fpga)
  lets the whole app be built and tested without the board. Serve on
  localhost only (no authentication).
- ~~**Boot from the Arty's QSPI flash.**~~ Done 2026-11-09, see below and
  [qspi_boot.md](qspi_boot.md).
- **Control over the Arty's USB-UART.** Commands from the PC to switch
  effects in and out and change their parameters (spec Q5.1 / Q5.2).
  **Started 2026-11-13 (laptop):** groundwork in [uart.md](uart.md)
  (8N1 at 115 200 baud, blocks uart_tx -> uart_rx -> echo -> command
  decoder). Section 7 answered (A9 = FPGA in / D10 = out, 853 clocks per
  bit = +0.04 %, 2-FF sync for the async input, 86.8 us per byte ~ 4
  samples).
  - **`uart_tx` done** (user-written): 10-bit shift register loaded
    `'1' & data & '0'`, right shift filling '1', tx = bit 0, generic
    `g_clks_per_bit`. `sim/uart_tx_tb.vhd` (PC receiver model, 16 clocks
    per bit) passes: 7 bytes, start bit and busy length exact, valid
    while busy ignored, back-to-back, idle. Lessons: reset must be the
    outer if (counting outside it runs during reset and idle); VHDL
    range-checks every assignment, so `x + 1` at the limit fails even if
    a later line overrides it (put the increment in an `else`); `&`
    joins left to right, so `v(8 downto 0) & '1'` is a left shift.
    Header and comments added (Claude, on request).
  - **`uart_rx` done** (2026-11-14, user-written): 2-FF synchroniser
    (starts '1'), states idle / start (half bit, glitch check) / data (8 x
    full bit, shift in at the top) / stop (full bit: valid or
    frame_error pulse, back to idle mid-stop). `sim/uart_rx_tb.vhd` (PC
    transmitter model, 32 clocks per bit, line edges not clock-aligned)
    passes: 8 bytes, back-to-back, +/-3 % baud, glitch, framing error,
    reset mid-frame. Lessons: copying a limit from another state (half
    bit in st_data samples edges); an `else` that resets instead of
    counting hangs the state. Header by Claude (on request).
  - **Next: echo test on the board** (Vivado PC): uncomment the two
    UART pins in the XDC, wire uart_rx's byte + valid straight into
    uart_tx in top.vhd, type in a terminal at 115200 8N1. Question for
    the user first: can uart_tx ever be busy when a byte arrives?
    Answered yes (uart.md, echo section): back-to-back input from a PC
    even slightly faster than 115 246 baud drops bytes; typed keys are
    fine, pasted text may lose characters.
  - **`uart_fifo` done** (Vivado PC, branch `uart-fifo`): count-based
    circular buffer, show-ahead read, guarded write/read, overflow pulse;
    the branch also uncomments the UART pins in the XDC.
  - **`uart` wrapper done** (2026-11-15, laptop, user-written wiring):
    uart_rx straight out (rx_data / rx_valid / rx_frame_error);
    tx_data / tx_valid -> uart_fifo -> uart_tx; one line
    `s_fifo_rd_en = not empty and not busy` drives the FIFO's rd_en and
    uart_tx's data_in_valid. `sim/uart_tb.vhd` (end to end, echo in the
    TB) passes: typed echo, 24 pasted bytes from a PC 0.5 % fast, a
    20-byte burst (17 out in order, 3 dropped + tx_overflow). Lesson: the
    queue goes in front of the slow part (transmit), not the entrance.
    Header by Claude (on request).
  - **top.vhd done** (2026-11-15, user-written): ports uart_txd_in /
    uart_rxd_out, generic g_uart_clks_per_bit (853), one `uart_stage`,
    echo through s_uart_rx_data / s_uart_rx_valid. Header and comments by
    Claude. top_tb check 7 (Claude): "Hi!" + CR back-to-back after lock
    must echo in order (g_uart_clks_per_bit 16). Analyses in GHDL;
    **top_tb not yet run** (needs Vivado: Clocking Wizard IP).
  - ~~**Still to do (Vivado PC):** echo test in a terminal~~ superseded:
    the echo was replaced by PC control before it reached the board; the
    UART path was proved by the fx.py test instead (below).
  - **Command protocol decided** (2026-11-16, uart.md section 5): binary,
    3 bytes [register][value hi][value lo] from a Python script; replies
    ACK 0x06 / NAK 0x15 (unknown register) / CAN 0x18 (broken, resend);
    1 ms timeout (98 305 clocks, 17 bits); st_discard so a broken command
    gets exactly one CAN; Python resends on CAN or no reply (100 ms).
    Register 0x00 bit 7 = PC control vs board switches. Split into
    `cmd_decoder` (protocol) + `ctrl_regs` (meanings).
  - **`cmd_decoder` done** (laptop, user-written logic): states st_reg /
    st_hi / st_lo / st_discard, timer that stops at the top.
    `sim/cmd_decoder_tb.vhd` (fake ctrl_regs: 0x00..0x05 exist) passes
    all checks: good, unknown register, missing byte, bad byte + rest,
    bad byte + stream (one CAN), back-to-back, reset mid-command, resync.
    Header and comments by Claude (on request). Lessons: count if/end
    if from the outside; an output port with no driver gives no GHDL
    warning, only a silent block.
  - **Register reads added to the protocol** (user request, 2026-11-17):
    bit 7 of byte 1 = read; reply ACK + value hi + value lo. Status
    registers 0x10 (live state) and 0x7F (version), read-only.
  - **`ctrl_regs` done** (2026-11-17, user-written logic): registers
    0x00 control (bits 0..2 effects, bit 7 PC control), 0x01 output gain
    Q3.13, 0x02 drive Q3.13 (`& "00"` -> Q3.15), 0x03 threshold Q0.16
    (`& 7 zeros` -> Q0.23), 0x10 live, 0x7F version; register number =
    reg_addr(6 downto 0); combinational read process with defaults first
    (no latches); fx_* = PC bit or switch (mux on bit 7). Defaults = the
    pedal's fixed settings. `sim/ctrl_regs_tb.vhd` passes (defaults,
    decode, writes, read-only ignored, switches vs PC, version, reset).
    Header/comments by Claude. Lessons: GHDL only catches width / range
    mistakes when the sim runs; a port's width is set by what connects
    to it, pick bits inside with a slice; `16#10#` is a number, `x"10"`
    a bit string.
  - **cmd_decoder read path done** (2026-11-18, user-written logic): new
    inputs reg_addr_writable / reg_rdata; st_lo decides in order: not
    valid -> NAK; read flag -> snapshot reg_rdata into s_rd_data, ACK,
    st_rd_hi -> st_rd_lo (one byte each, consecutive clocks); writable ->
    write + ACK; else NAK. `sim/cmd_decoder_tb.vhd` reworked to log every
    reply byte; 12 tests incl. reads, read-only NAK, unknown read,
    write-then-read, and a snapshot check (fake register changes every
    clock; a decoder reading reg_rdata live fails it). Header by Claude.
    Lessons: `elsif` vs `else if`; a read needs no pulse (the value is
    always there), a write does; snapshot multi-byte values.
  - **Python control script done** (2026-11-18): `model/fx.py`. Steps
    1..3 user-written: gain <-> Q3.13 (round, range check, `& 0xFFFF` for
    negatives), threshold <-> Q0.16, `send_command` (3 bytes, retry on
    CAN / silence, NAK raises, read = ACK + 2 bytes), `write_reg` /
    `read_reg`. Step 4 (argparse: write / read / status, --port, --fake)
    and `model/fake_fpga.py` (cmd_decoder + ctrl_regs in Python, can lose
    a byte or a reply) by Claude. `fx.py` with no arguments = self-test.
    pyserial added to requirements (other PC: pip install -r again).
    Lessons: Ruff checks hints exist, not that they are true (read_reg
    returned bytes); a lost ACK makes the retry write twice, harmless.
  - **PC control wired into top.vhd** (2026-11-18, user-written): echo
    replaced by uart -> cmd_stage (cmd_decoder) -> ctrl_stage (ctrl_regs);
    defaults from top's generics `/ 2**2` (Q3.15 -> Q3.13) and `/ 2**7`
    (Q0.23 -> Q0.16); the muxes use s_fx_*, the gain stages and clipper
    s_out_gain / s_drive_gain / s_threshold. Header and comments by
    Claude. top_tb check 7 now sends reads (version, live, unknown) and
    checks ACK / value / NAK. **All four top_tb modes pass in GHDL** with
    a scratch stand-in for the Clocking Wizard (not in the repo: Vivado
    would see two clk_wiz_audio). VSG removes comments inside generic /
    port maps.
  - **✅ PC control works on the board** (2026-11-19, Vivado PC):
    create_project.tcl re-run (picks up the UART files); `top_tb` passes
    in all four modes with the real Clocking Wizard; bitstream WNS
    +0.722 ns (was 0.589; placement variation, the soft-clip TODO
    stands); `fx.py --port COMx status` and `write` both work on the
    Arty. Lessons: the project's sim runtime is `all`, so
    `launch_simulation` already runs top_tb to its `finish`; an extra
    `run all` restarts it past the end (index 63 out of `sent`'s 0..62).
    Close the sim before changing `g_mode` and clear the generic after.
    The `.venv` is per PC (gitignored): create it from
    model/requirements.txt on each machine.
  - **Next on the laptop (options, 2026-11-18):** ~~(1) tone filter~~
    done 2026-11-20, see Effect #5; ~~(2) UART stage 2~~ in progress
    2026-11-23, below; ~~(3) soft-clip timing margin~~ done 2026-11-19,
    see the soft clip section.
  - **UART stage 2** (2026-11-23, laptop, branch `uart-stage2`): tremolo
    depth (0x04, Q1.15) and rate (0x05, phase step / 256) as registers,
    tone filter on/off as control bit 3, live bits 3 (tone on) and 8 (SW3),
    version 2. Design in [uart.md](uart.md) (`ctrl_regs` v2).
    - User-written: `tremolo_stage` generics -> ports `rate_step` /
      `depth`; `ctrl_regs` registers, muxes and outputs; `top.vhd` wiring
      and the defaults from the real generics. Bugs found on the way:
      `fx_tone => s_tone` (two drivers on the synchronised switch, and a
      loop back into sw_tone); the tone mux's sample and valid on
      different selects; depth divided by 2**15 (and integer / real
      mixed); the rate default missing / 256 (447 392 truncated to 16 bits
      at reset: a 155 Hz tremolo, only a GHDL warning); tremolo_step 44
      bits, then 24 (widths aren't checked at analysis, only elaboration).
      Lessons: shift_right is for bit vectors, a real divides (256 = 2**8,
      8 bits not 4); unsigned before signed for a Q1.15 value.
    - Claude: headers/comments, `tremolo_stage_tb` (settings from the
      reals; GHDL can't override a real generic, so each depth runs from a
      scratch copy), `ctrl_regs_tb` (0x04 / 0x05, depth 0x8000 and 0xFFFF
      positive, rate 0xFFFF -> 0x00FFFF00, 16 switch combinations),
      `top_tb` (reads version 2, live with SW3, depth 0x4000 and rate
      0xCCCD from top's generics, writes depth 0; mode 3 now 150 Hz:
      exact at depth 0 before the button, dipped after it resets the
      default; catches a depth port tied to 0.5). All 5 modes pass in GHDL.
    - `fx.py`: registers `tremolo_depth` / `tremolo_rate`, status shows
      tone and SW3; fake_fpga v2. **Left for the user:** the four
      conversions `depth_to_q1_15`, `q1_15_to_depth`, `rate_to_reg`,
      `reg_to_rate` (stubs + self-test checks in place).
    - **Then on the Vivado PC:** re-run create_project.tcl, `top_tb` in
      all 5 modes with the real Clocking Wizard, build, program;
      `fx.py write tremolo_rate 8`, `write tremolo_depth 1.0`,
      `write control 0x88` (PC control, tone on) and listen.
    - ✅ **Done 2026-11-25 (laptop, board booting stage 2 from flash):**
      the user wrote the four conversions (slips: the depth check on
      `depth` instead of the scaled value, `>=` refusing 1.0, `0 < reg`
      backwards, a missing `:`); self-test passes. On the board (COM15):
      status reads version 2, depth 0.5, rate 5.0011 Hz; `tremolo_rate 8`
      reads back 7.9994 Hz, `tremolo_depth 1.0` reads 1.00000;
      `control 0x88` gives PC control + tone, `control 0` back to the
      switches. Measured with 1 kHz from the USB adapter through the board
      and back into its mic input, `control 0x84` (PC, tremolo only):
      8 Hz / depth 1.0 pulses at 7.99 Hz down to silence; 2 Hz / 0.5 dips
      to about half (the recording's own level wobbles ~±5 %).
      ![tremolo set over the UART](img/tremolo_uart.png)

## Effect #10: compressor — merged (PR #62, 2026-12-17), on the board, in flash

**Where it stopped (2026-12-18, end of session, Vivado PC):** the
compressor is built, tested, in flash and answering on the board
(version 7); its static curve is measured on the board (below). **Merged
into main (PR #62, 2026-12-17)**. **Tried by ear with the guitar
2026-12-18:** the gain-reduction bar works; the preset "Gate and
compressor" is now gate -60 dBFS / 48.8 ms, compressor -24.5 dBFS /
4.1:1 / +6.9 dB (PR #64, merged). Found: with the delay on, the pick
attack comes through sharp and is echoed (step 4). A net gain readout
(make-up - reduction) was tried in the web app and dropped: it added
little.

**Where it stopped (2026-12-28): the hum notch, step 5 below.**
Branch `hum-notch` (on top of `compressor-attack`): the model, the VHDL and
its testbench are done; `hum_notch` is first in top's chain with its mux;
`ctrl_regs` has the control bit (10), the live bit (14) and version 9.
`fx_notch` is connected in top, so the PC can switch the notch on; all 13
`top_tb` modes pass (12 is the hum notch). `fx.py`, the web app and
docs/uart.md have it too. Built (timing met) and in the pedal's flash:
**the board runs version 9.** Both ear tests done 2026-12-29, and the
1.33 ms attack is top's default, built and in the flash. All merged into
main: every effect in the spec is done.

**Where it stopped (2026-12-31, Vivado PC): the real-time
spectrum, branch `spectrum`** (plan: the Later list at the top). The maths
is done (`model/spectrum.py`) and tried on real sound.
**The spectrum works on the
real pedal: version 10 is in the flash** (WNS +0.340 ns). The user wrote
`sample_capture`, 0x1B in `ctrl_regs`, 0x1C in `cmd_decoder` and the wiring in
top. Tested: each block's testbench, `top_tb`, and `top_capture_tb` (a full
4096-sample block through top over the UART, with a stand-in clock from
`sim/stubs/`); on the board, captures and the live graph (webapp.md section
12 has the times). **Checked with known tones** (USB
adapter into the pedal): five tones of equal level, 50 to 1000 Hz, all read
-38.1 dBFS, and a tone 15.6 dB louder read 15.6 dB higher. **The hum notch,
measured again from the pedal's own samples:** 50 Hz -33 dB, 100 Hz -44, 150 Hz
-47 (100 and 150 end up at the noise floor, so the real drops may be more);
440 Hz and 1 kHz unchanged. Same twice.

**The review's list, [code_review.md](code_review.md), is finished
(2027-01-01).** The web app's spectrum also has bars with peak markers; not
yet tried on the real pedal. The pedal needs no rebuild: with today's
settings `soft_start` makes the same hardware.

**Before that (2026-12-27, Vivado PC): the attack register, step 4
below.** Two branches pushed, neither merged:
- `power-on-defaults`: the by-ear defaults in top, plus their comments
  and docs/uart.md. On the board as part of `compressor-attack`.
- `compressor-attack` (on top of it): `compressor` has an `attack_shift`
  input, `unsigned(3 downto 0)`, instead of `g_attack_shift`; `ctrl_regs`
  has register 0x1A (clamped to 4 .. 8, default 8), version 8; `top`
  connects them, with the generic `g_comp_attack_shift`. `compressor_tb`,
  `ctrl_regs_tb` and all 12 `top_tb` modes pass in xsim (real Clocking
  Wizard model). The model, fx.py and the web app have it too. **Built,
  timing met: WNS +0.402 ns** (details in step 4). **Version 8 is in the
  pedal's flash (2026-12-27).** Next: set the attack by ear (needs the
  guitar; not done yet).

**Next, in order:**
1. ~~By-ear defaults in top's generics~~ done 2026-12-24 (branch
   `power-on-defaults`); on the board 2026-12-27. The **gate threshold** stayed at -60 dBFS: check the
   hiss between notes with the guitar's volume up before fixing it.
   `model/comp_curve.py --threshold ... --ratio ...` measures any setting.
2. ~~Merge PR #62~~ done 2026-12-17: `git pull` main on the laptop
   (and `git fetch --prune` to drop the deleted branch).
3. **Small fixes:** reset fan-out (`max_fanout` on `s_reset` in top, the
   old worst path), the mod delay's dry-mix path (near the limit). Now
   WNS +0.402 ns, worst path the noise gate's gain -> the soft start.
4. **Compressor attack register** (found by ear 2026-12-18): with the
   compressor and the delay on, the pick attack comes through sharp and
   the delay echoes it. Cause: the attack is fixed at `>>8` (5.3 ms, 256
   samples), longer than a pick transient (1-5 ms), so the click passes
   with the full make-up and almost no reduction and sticks out above the
   compressed sustain. Fix: an attack shift register (ctrl_regs v8, e.g.
   `>>4` .. `>>8`: 0.3 .. 5.3 ms; `>>6` is 1.3 ms, `>>5` 0.7 ms), set by
   ear in the web app (fx.py, fake board, slider, tests, compressor_tb,
   top_tb, `comp_fixed` with the shift as a parameter). Very fast attacks
   can distort low notes (the gain follows the waveform). Lookahead
   (delay the audio a few ms behind the detector) catches the click
   fully: a bigger change, for later. Until then: Tone on, less make-up,
   lower delay mix. **Progress (2026-12-24):**
   - [x] `compressor`: the `attack_shift` input (user), `compressor_tb`.
   - [x] `ctrl_regs`: 0x1A, the clamp, version 8 (user), `ctrl_regs_tb`.
   - [x] `top` (user, 2026-12-26): signal `s_comp_attack`, generic
     `g_comp_attack_shift`; `top_tb` runs with shift 6, not the default.
   - [x] `comp_fixed`: `attack_shift` parameter, default 8 (Claude, at the
     user's request, 2026-12-26); matches `compressor_tb`'s golden values.
     Model, a sudden -6 dBFS square wave at the by-ear settings (settles at
     13.9 dB): reduction after 1 ms is 2.4 dB at shift 8, 6.4 at 7, 9.8 at
     6, 12.4 at 5, 13.7 at 4. Try 6 first by ear.
   - [x] fx.py (`comp_attack`, ms), the fake board, the web app (a slider
     with five stops) and tests, docs/uart.md v8 (Claude, at the user's
     request, 2026-12-26). The presets don't set the attack yet: add it to
     them once it is set by ear. fx.py `status` needs a version 8 board.
   - [x] Timing build (2026-12-26): **WNS +0.465 -> +0.402 ns**, WHS
     +0.036, no failing endpoints. The attack isn't the limit: the
     envelope's worst path (18 -> 19 logic levels) has +2.126 ns spare
     (was +2.407). The worst path is now the noise gate's output gain ->
     the soft start's gain. 3558 LUTs (+63), 2656 registers (+16), 49
     DSPs and 44.5 Block RAMs (both unchanged). Built in the
     usual project, `build/vivado/guitar-fx.xpr`, ready to program.
   - [x] On the board (2026-12-27, in the flash): version 8, the by-ear
     defaults read back, all five attack settings write and read back.
     Web app tests with `--board`: 164 passed; the other three were faults
     in `test_live.py` (not marked `writes_settings`, a hello sent too late
     for the real board's speed), fixed, and that file passes on the board.
     After programming the flash, press PROG: until then the FPGA runs
     Vivado's flash helper and the UART doesn't answer.
   - [x] Set by ear (user, 2026-12-29): **1.33 ms, shift 6**.
   - [x] top's default (user, 2026-12-29; all 13 `top_tb` modes pass, now
     with shift 5) and in the "Gate and compressor" preset, the only one
     that turns the compressor on.
   - [x] Web app: "Default (power-on)" first in the preset list (Claude, at
     the user's request, 2026-12-29): every setting back to `fx.DEFAULTS`,
     every effect off. Change `fx.DEFAULTS` with top's generics: a test
     compares them.
   - [x] Built and in the flash (2026-12-29): timing met, WNS +0.436 ns,
     WHS +0.024, same size (4153 LUTs, 52 DSPs, 44.5 Block RAM). All 22
     power-on settings on the board equal `fx.DEFAULTS` (attack 1.33 ms);
     web app tests with `--board COM4`: 168 passed, 49 skipped (fake only).
   - [x] `hum-notch` merged into main (2026-12-29), and with it
     `power-on-defaults` and `compressor-attack`.
5. **Hum notch** (spec section 6, "opt": the last effect on the spec's
   list): IIR notches at 50 Hz and harmonics, cascaded biquads. Reuses the
   tone filter's biquad; the new ideas are a notch's pole / zero placement
   and cascading. A few DSPs (49 / 90 used before it), no Block RAM (44.5 / 50
   used). Suggested next effect: small, and it finishes the spec.
   **Started 2026-12-27, branch `hum-notch` (on top of
   `compressor-attack`):**
   - [x] The maths, step by step: zeros, poles, width, cascading.
   - [x] `model/notch_model.py` (Claude, at the user's request): three
     notches, 50 / 100 / 150 Hz, 5 Hz wide. Coefficients Q2.23 (in Q2.16
     the 50 Hz notch lands at 59.7 Hz), state Q3.35 (38 bits: with Q1.23
     state the noise is -77 dBFS). Low G (98 Hz) loses 4 dB, the D string
     2 dB: judge the width by ear.
   - [x] `rtl/hum_notch.vhd` (user, 2026-12-27): two multiplies per notch,
     y = b0*(x + x2 - 2*y2) + a1*(x1 - y1) + y2, all six through one shared
     40 x 25 multiplier and a state machine; 26 clocks per sample.
     `sim/hum_notch_tb.vhd` (Claude): 26,992 outputs match the model bit for
     bit, hum cut by 32 dB; it caught five deliberate bugs.
   - [x] In top's chain (user, 2026-12-28): first, before the noise gate
     and compressor (they react to the playing, not the hum) and before the
     distortion (it would turn hum into harmonics the notches can't
     remove). With the notch off all 12 `top_tb` modes passed (before the
     version change); forced on, the audio goes through it.
   - [x] `ctrl_regs` (user, 2026-12-28): control bit 10, live bit 14,
     version 9; `ctrl_regs_tb` covers them.
   - [x] `fx_notch` connected in top (user, 2026-12-28). `top_tb` expects
     version 9 and has mode 12: hum notch on over the UART, bit-exact at
     the DAC; five deliberate wiring bugs caught.
   - [x] fx.py (`write control 0x480`, `status`), the web app's Hum notch
     card and docs/uart.md v9 (Claude, 2026-12-28); tested on the fake.
   - [x] Built 2026-12-28 in `build/vivado/`: timing met, WNS +0.535 ns
     (version 8: +0.402), WHS +0.024. 4153 LUTs (+595), 3352 registers,
     52 DSPs (+3, all in `hum_notch`), Block RAM the same (44.5 of 50).
   - [x] On the board (2026-12-28, in the flash): version 9; the notch goes
     on only with PC control, apart from the gate and compressor bits. Web
     app tests with `--board COM4`: 166 passed, 48 skipped (fake only).
   - [x] By ear (user, 2026-12-29): no noticeable change in the hum; low G
     slightly quieter (the model: 4 dB), so the notch is in the audio. Not
     the preamp (its low cuts are at 5 .. 7 Hz). Likely: the speaker plays
     little at 50 Hz, the hum was small to start with (4.5 mV at J3 against
     a 551 mV strum).
     **Guitar noise measured 2026-12-29** (preamp on, strings held, WDM-KS,
     out_gain 3, one 8 s recording each; an earlier pair was dropped, the
     preamp may have been off). dBFS at the adapter, volume up / down:
     50 Hz -72 / -64, 150 Hz -86 / -76, 250 Hz -85 / -77, 350 Hz -86 / -78
     (adapter alone: -82 .. -78 at 50 Hz, about -88 for the others). Mostly
     50 Hz, some 65 .. 70 dB under a strum. **Louder with the volume at 0,
     so mostly not the pickups:** it gets in after the volume knob (lead,
     grounds, preamp or its supply; not found which). The notch reaches
     most of it, but 50 Hz that quiet is hard to hear.
     ![guitar noise](img/guitar_noise.png)
     **The notch itself, measured** (tones
     through the USB adapter loop, `model/spectrum.py`, two runs): 50 Hz
     -35 / -34 dB, 100 Hz -46 / -45 dB, 150 Hz -47 / -55 dB; 440 Hz and
     1 kHz changed by 0.3 .. 2.1 dB, about the loop's own scatter (two
     recordings with the notch off differ by up to 1.6 dB).
     **Treat the drops as rough:** recorded through shared WASAPI, whose
     mic processing hides quiet sounds, so the real ones may be smaller
     (`hum_notch_tb`: 32 dB). Measured again
     2026-12-31 from the pedal's own samples: -33 / -44 / -47 dB.
     ![hum notch bench](img/hum_notch_bench.png)
     **Kept as it is, off at power-up**; no VHDL change.
6. **Then a bigger one** (see "Priorities: Later" at the top): the
   variable tone cutoff (coefficient ROM, or CORDIC + divider: maths in
   hardware) or the **looper** (the user wants one: DDR3 through the MIG
   IP, AXI, FIFOs; Block RAM is 89 % full, so it must be DDR3). Also
   there: the Pmod rotary encoder, the Nexys A7 port, the phone without
   the PC (ESP32 bridge).
7. Compressor extras, any time: an RMS detector (QC.3: follow x²,
   halve the log2) and a soft knee (QC.5).
8. **Presets by style: nine added 2027-01-01 (Claude, branch
   `style-presets`, from `tone-cutoff`).** Grouped by sound:
   Clean (Sparkle, Warm, Acoustic), Crunch (Edge of breakup, Classic rock),
   Heavy (Tight rhythm, Singing lead), Space (Ambient, Surf). webapp.md
   section 10.
   - [x] By ear with the guitar (2027-01-02, user): all nine saved. Changed:
     Warm's cutoff 1502 -> 3038 Hz, Classic rock's 3956 -> 3786 Hz, Ambient's
     chorus depth 4 -> 3 ms and mix 0.4 -> 0.25, Sparkle's compressor ratio
     4 -> 2.6 and attack 5.33 -> 1.33 ms.
   - Also: an "i" button showing what the chosen preset sets, and Save
     as... is a form with a name and a group (new groups too).
   - Limits: no EQ or speaker cabinet sound, so metal is rough; the soft
     clip's drive is fixed; the level jumps between presets (they don't set
     the output gain, and the soft clip is louder than the hard). A
     three-band EQ (biquads, like the tone filter) would help most.

**Done 2026-12-17 (Vivado PC):**
- `gain_stage` `g_gain_width` generic (user; Claude skeleton + tidy):
  `gain_stage_tb` passes at 18 and 21 (xsim), `reverb_stage_tb` still
  passes. (0b6129e)
- `rtl/compressor.vhd` datapath (user) and `sim/compressor_tb.vhd`
  (Claude): bit-exact in-file model of `comp_fixed`, a queue checking
  each output's clock, value and gain reduction; silence, the Python
  golden run, full scale, register edges, 40 000 random samples (every
  table slot), reset at every edge. Six planted bugs each fail it.
  Bugs found in review and fixed by the user: a 25-bit slice, `resize`
  taking the low half of over x slope, the exp2 index read as signed,
  valid set on one branch only. (0b6d884)
- `ctrl_regs` v7 (user; Claude skeleton + tidy + `ctrl_regs_tb`):
  0x16 .. 0x18 R/W, 0x19 read only, control bit 9, live bit 13, the
  make-up clamped at 4095. Nine planted bugs each fail the TB. (4c5a795)
- `top`: the compressor after the gate (the gate mux now drives
  `s_gated_*`, a comp mux after it); generics `g_comp_threshold_dbfs`,
  `g_comp_ratio`, `g_comp_makeup_db` converted for ctrl_regs (the user's
  first try used the gate's `10 ** (dB / 20)`: the compressor's units
  are log2 x 1024, dB / 6.0206 x 1024). `top_tb` mode 11 (-40 dBFS, 8:1,
  +3 dB, not top's defaults, so a missed conversion shows): the
  compressor checked in place against a bit-exact model and at the DAC;
  every mode checks the three settings; version 7. A `10 **` threshold
  and a comp mux that ignores bit 9 each fail it. (28dc8ee)
- **Timing:** the first build missed by 1.264 ns (33 endpoints, all
  `compressor/s_env`): the gate's `gain_stage` rounds and saturates after
  its register, so its output ends a carry chain, and abs + the
  envelope's subtract and add followed it in one clock (11.3 ns). Fixed
  by the user: abs in its own stage (`abs_stage`, `s_abs`), latency 11,
  samples at least 10 clocks apart (`compressor_tb`: 9 apart fails).
  Rebuilt: **WNS +0.465 ns**, WHS +0.035, worst path now the reverb's
  dry mix. 3495 LUTs, 2640 FFs, 49 DSPs, 44.5 BRAM. (37df9b8)
- `fx.py` + web app (Claude, the user asked): the four registers and
  their conversions (`fx.METERS` for the gain reduction), the Compressor
  card with a gain-reduction bar (polled with the live bits every 200
  ms), 208 web app tests. (b292baf) Starter preset "Gate and compressor"
  (gate + compressor on at the defaults, the rest as "Clean"; the other
  starter presets leave the gate and compressor as they are).
  `docs/uart.md` "ctrl_regs v7".
- **On the board:** the first flash write didn't take (still version 6,
  even after PROG); programming the flash again worked: version 7, the
  defaults read back, a threshold write reads back, live bit 13 with
  control 0x280. Lesson: after programming, check `fx.py read version`.
- **Static curve measured on the board** (`model/comp_curve.py`,
  Claude, the user asked): steady 220 Hz tones over the USB loopback,
  compressor off then on, the gain = on / off. At -24 dBFS / 4:1 / +6 dB:
  make-up 6.01 dB, ratio 4.06:1, within 0.21 dB of `comp_fixed` at every
  level; at -36 dBFS: ratio 4.02:1, within 0.18 dB. The meter (0x19)
  agrees with the measured reduction within 0.2 dB. The loopback loses
  12.1 dB (the compressor sees the played level -12.1 dB), and the
  envelope sits 0.55 dB under a sine's peak (in the model too).
  Plots: `sim/out/compressor/board_curve.png` (gitignored).

The other half of spec effect #8 (noise gate / compressor). A compressor
turns loud notes down and (with make-up gain) quiet ones up, so the
picking sounds even and a held note seems to ring longer: as it dies away
the compressor keeps turning it back up (sustain). New idea: a **gain
curve in decibels**, so the hardware needs log and exp: a leading-one
count plus small lookup tables, or a divide.

Same plan as the gate: decide the design here, then the Python model
(user: float, then a bit-exact fixed-point golden model), then the RTL
skeleton (Claude) and RTL (user), the TB (Claude), ctrl_regs, top, fx.py,
the web app. Questions marked **Q** with a `?`, a proposal after each.
**All decided 2026-12-16**, all as proposed; the detector (QC.2 / QC.3)
talked through first.

**Summary:** after the gate, before the distortion. Own peak follower
(attack `>> 8` 5.3 ms, release `>> 13` 171 ms, generics). log2 (leading
one + 64-entry table) → hard-knee curve in log2 units → exp2 (table +
shift). Settings: threshold 0x16, ratio as slope `1 - 1/R` in Q0.16 0x17,
make-up 0x18 (0 .. +24 dB); gain-reduction meter 0x19 (read-only).
Control bit 9, live bit 13, PC only, version 7.
**Next: `model/compressor_model.py` (user)**, float first, then the
bit-exact fixed-point model.
- `model/compressor_model.py` skeleton (Claude, 2026-12-16): the steps
  per sample in the docstring; fixed values and formats (log2 units in
  1/1024ths, `LOG_FRAC_BITS = 10`; g in Q.15, may go above 1.0 for the
  make-up); 9 TODOs for the user in order A `comp_float`, B the two
  tables + `log2_fixed` / `exp2_fixed`, C the three register
  conversions, D `comp_fixed`. Plumbing done: the riff with its 2nd and
  4th quarters 12 dB softer, a dying 110 Hz note (sustain), steady tones
  -48 .. 0 dBFS for the static curve, plots, WAVs off / on,
  `check_tables`, `compare_fixed` (in dB). Runs at every stage, skipping
  what isn't written. Checked with Claude's private reference of every
  TODO (scratch, not committed): **tables at the middle of each slot**
  (the bottom gives 0.135 dB; the middle 0.070 for log2, 0.055 for exp2,
  -36 .. +24 dB); fixed vs float 0.08 dB gain reduction, 0.11 dB output.
  With the starting defaults (-24 dBFS, 4:1, +6 dB) the riff gets only
  4.5 dB of reduction: tune them by ear in A.
- Model done (2026-12-16): A `comp_float` (user), B log2 / exp2 and C the
  register conversions and D `comp_fixed` (Claude, at the user's request).
  log2 worst 0.070 dB, exp2 0.055 dB; exp2's middle-of-slot table makes
  0 dB come out 0.05 dB loud (inaudible). Threshold register is signed
  16-bit (-24 dBFS = -4082). **Envelope gets `ENV_FRAC_BITS = 8` extra
  fraction bits (32-bit register; decided 2026-12-16):** without them `>>`
  rounding down made a quiet envelope fall too fast, 0.49 dB low at -40
  .. -50 dBFS, and fixed vs float was 0.3 dB at a -40 dBFS threshold; with
  them the envelope is within 0.002 dB and fixed vs float within 0.12 dB
  at every setting tried (-24 / -30 / -40 / -48 dBFS, 1:1 .. inf:1).
- **gain_stage needs a `g_gain_width` generic (decided 2026-12-16):** its
  gain is 18 bits (Q3.15, under 4.0 = +12 dB) but the make-up goes to +24
  dB, where g reaches 521 456: 21 bits. Default 18 keeps every other
  effect as it is; the compressor uses 21. User edits gain_stage, then its
  TB is run at 21 too. (Other options were: make-up only to +12 dB, or the
  compressor's own multiply.)
- `rtl/compressor.vhd` skeleton (Claude, 2026-12-16): header (the five
  steps, ports and units, timing), entity (generics attack 8, release 13,
  env frac 8; ports threshold `signed(15:0)`, slope `unsigned(15:0)`,
  makeup `unsigned(11:0)` = 0 .. +24.07 dB, gain_reduction out
  `unsigned(15:0)`), every signal, both tables as constants (from the
  model), nine process shells with TODOs, the gain_stage instance with
  `g_gain_width => 21`. One step per edge: envelope, find the leading 1,
  the shift for the index, table + sum, over, x slope, make-up minus,
  exp2 table, exp2 shift, gain_stage; latency 10, samples at least 9
  apart. **The two deep stages are split (decided 2026-12-16, for
  timing):** the leading-1 search and its shift, and exp2's table and its
  shift, each over two edges (WNS is +0.073 ns; latency costs nothing at
  2048 clocks per sample). Fix the reverb's worst path before building
  with the compressor, so a failure points at one or the other. Analyses in GHDL (against a scratch
  gain_stage with the generic; unused-variable warnings until the TODOs
  are in), VSG clean (it puts the tables one entry per line).

**Where it goes**

QC.1 Place in the chain? Proposal: **after the gate, before the
distortion** (ADC → gate → compressor → distortion → …), as on most
pedalboards: an even level into the distortion gives an even drive, and
the gate first stops the make-up gain lifting the hiss between notes.
After the distortion it would do little (a clipper already squashes the
level). **Decided 2026-12-16: after the gate, before the distortion.**

**Measuring the level**

QC.2 The detector: reuse the gate's envelope, or its own? Proposal: **its
own peak follower, the gate's design with slower times**: attack `>> 8`
(256 samples, 5.3 ms: lets the pick's click through, which keeps the
attack of a note sounding natural), release `>> 13` (8192 samples, 171 ms:
slow enough not to follow the low E's waveform, or the gain would wobble
at 82 Hz and distort it). Generics, not settings. The gate's 21 ms release
would make the compressor "pump". **Decided 2026-12-16: its own peak
follower, attack `>> 8`, release `>> 13`.** (Talked through: over one
low E cycle, 12 ms, the gate's `>> 10` release sags 44 % between peaks, so
the gain would wobble at 82 Hz; `>> 13` sags 7 %.)

QC.3 Peak or RMS (average power)? Proposal: **peak** (the gate's follower,
already built and tested). RMS needs a square and a square root, and
sounds smoother, but a peak detector is what most guitar compressors use.
**Decided 2026-12-16: peak now, RMS possibly later.** RMS is cheap here
once the log2 exists: follow `x²` instead of `|x|`, then
`log2(sqrt(m)) = log2(m) / 2` is a shift by one bit; it needs a slower
average (x² ripples at twice the note's frequency). Keep the detector a
separate stage in the RTL, so it can be swapped.

**The gain curve**

Above the threshold T, a ratio R means: for every R dB the input rises,
the output rises 1 dB. In dB: `gain_dB = -(1 - 1/R) × (level_dB - T)`
above T, 0 below. Linear maths can't do that cheaply (a power `x^(1/R)`);
in dB it is a subtract and a multiply.

QC.4 How to get to dB and back? Proposal: **log2 / exp2, the integer way**:
log2 of the envelope = the position of its highest 1 bit (a leading-one
count, 0 .. 23) plus a fraction from a small table on the next bits (e.g.
64 entries); back again with an exp2 table on the fraction and a shift
for the whole part. Work in "log2 units" (1 unit = 6.02 dB) throughout:
no 20·log10 in the hardware. Error under 0.1 dB with a 64-entry table
(to be checked in the model). The alternative, a ratio of infinity only (a
limiter: gain = T / level), needs a divide (~24 clocks, fine at ~2000
clocks per sample) but no ratio knob. **Decided 2026-12-16: as proposed.**

QC.5 Hard or soft knee (the corner at the threshold: sudden, or a gentle
bend over a few dB)? Proposal: **hard knee first**; a soft knee is a later
refinement (a quadratic over the knee width). **Decided 2026-12-16: as proposed.**

QC.6 Smoothing the gain: the envelope is already smooth, so the gain can
follow it sample by sample. Proposal: **no extra smoothing**; check in the
model that the gain doesn't step audibly (the envelope moves at most 1/256
of the difference per sample). **Decided 2026-12-16: as proposed.**

**Settings (registers)**

QC.7 Which settings? Proposal: **threshold (dBFS), ratio, make-up gain
(dB)**, registers 0x16 .. 0x18; attack and release as generics (fixed).
Ratio as a register holding the slope `1 - 1/R` in Q0.16 (fx.py converts:
R = 1 → 0, R = 4 → 0.75, R = ∞ → just under 1), so the hardware only
multiplies. Make-up gain added in the log domain (free: one more add
before the exp2), 0 .. +24 dB. **Decided 2026-12-16: as proposed.**

QC.8 Control: PC only (no switch left, as the gate)? Proposal: **yes:
control bit 9, live bit 13, version 7**; off without the PC. **Decided 2026-12-16: as proposed.**

QC.9 A gain-reduction meter: a read-only register with how many dB the
compressor is turning down right now, shown as a bar in the web app (how
real compressors show it, and the best way to set the threshold)?
Proposal: **yes**, register 0x19 (read-only, in log2 units), read with the
live state. **Decided 2026-12-16: as proposed.**

**Testing**

QC.10 Model and test signal? Proposal: `model/compressor_model.py` (user),
as the gate's: `comp_float` (A, in real dB) and `comp_fixed` (B,
bit-exact, log2 / exp2 tables), on the riff with some notes played
softer, plus a test of steady tones at -40 .. 0 dBFS (the static curve:
output level against input level, the picture every compressor manual
shows); plots of envelope, gain reduction and output; WAVs off / on to
listen to. Fixed vs float within ~0.1 dB. **Decided 2026-12-16: as proposed.**

## Timing: the reverb (2026-12-17, branch `timing-reverb`)

After the gate, WNS was +0.073 ns; the worst paths were all in the reverb.
- ✅ **Fix 1, the comb sum** (user; skeleton by Claude). `comb_sum` added
  the 8 comb outputs and saturated in one clock (14 logic levels, 8 carry
  chains). Now two clocks: `comb_sum_halves` registers two partial sums of
  four (`s_comb_sum_a` / `_b`, Q3.23, 26 bits: 4 x full scale can't wrap)
  with `s_comb_sum_valid`; `comb_sum` adds them at 27 bits (Q4.23) and
  saturates once, as before, so the output is still bit-exact with
  `reverb_fixed`. Reverb latency 9 -> 10; samples now at least **8** clocks
  apart (the dry gain reads `s_dry` at edge 8). `reverb_stage_tb` moved to
  latency 10, gap 8..15, test 7's resets at edges 0..11: 38977 checks
  pass; top_tb mode 7 passes. Build: **WNS +0.073 -> +0.188 ns**, WHS
  +0.024; 3152 LUTs, 44 Block RAM tiles, 47 DSPs. Not flashed.
- ✅ **Fix 2, the comb damping** (user; skeleton by Claude). All 10 worst
  paths (+0.188 .. +0.289 ns) were inside `comb_filter`: `out_damp`'s DSP
  -> gain_stage's saturate mux -> `store_add`'s add (5 carry chains) -> its
  saturate -> `s_store`. New `damp_regs` registers the two products
  (`s_out_reg`, `s_store_reg`, `s_parts_valid`) at edge 2; `store_add`
  starts on `s_parts_valid`, so `s_store` lands at edge 3 and the RAM write
  at edge 6 (the update takes 6 clocks; samples at least 7 apart). The
  comb's output stays at edge 1, so the reverb latency stays 10.
  gain_stage untouched (the `effect-compressor` branch changes it). Slip
  in review: `store_add` still started on `s_damp_valid`, the same edge
  `damp_regs` loads, so it read the previous sample's parts
  (`comb_filter_tb` failed at test 1). `comb_filter_tb`: gap 7..12, test 9
  resets at edges 0..6, 12522 checks pass; `reverb_stage_tb` test 7 combs
  write only with no reset at edges 0..5, 38977 checks pass; top_tb mode 7
  passes. Build: **WNS +0.188 -> +0.370 ns**, WHS +0.024; 3116 LUTs, 44
  Block RAM tiles, 47 DSPs. Not flashed.
- Worst paths now: **`s_reset` fan-out** (+0.370 / +0.440 ns: 0 logic
  levels, 1062 loads, 8.6 ns of routing; fix: a `max_fanout` attribute on
  `s_reset` in top so Vivado copies the register) and **`mod_delay`'s dry
  mix** (+0.471 ns: gain_stage saturate + add + saturate in one clock;
  fix: register the mix products, as the comb). Neither needed before the
  compressor.

## Effect #9: noise gate — designed (2026-12-14, branch `effect-noise-gate`)

Spec effect #8 (noise gate / compressor). The gate first; a compressor
could come later, reusing the same envelope detector with a different gain
rule (it needs dB maths: a log table or a divide). No Block RAM.
- **Place in the chain: first**, ADC → gate → distortion → … → delay →
  reverb → soft_start. All the noise comes in at the input (pickups,
  preamp, ADC); the digital effects add none. Before the distortion the
  envelope still tells notes from hiss. Last would chop the delay and
  reverb tails.
- **Design (decided with the user, 2026-12-14):**

  | Part | Design |
  |---|---|
  | `abs` | `abs(resize(x, 25))`: abs of −8 388 608 doesn't fit in 24 signed bits |
  | Envelope | peak follower, `env += (abs(x) − env) >> n`: attack n = 6 (64 samples, 1.33 ms) when abs(x) > env, release n = 10 (1024, 21.3 ms) otherwise. Fixed. A 1.33 ms release would drop to ~0 between the low E's peaks (82 Hz, ~6 ms apart) and chatter; 21.3 ms sags ~25 % |
  | Thresholds | open = `reg << 2` (**setting**, 16-bit register: −126 .. −30 dBFS, a step of 4); close = open >> 1 (6 dB hysteresis), fixed |
  | State machine | CLOSED → OPEN (env > open); OPEN → HOLD (env < close); HOLD → OPEN (env > open); HOLD → CLOSED (hold ends) |
  | Hold | 2400 samples (50 ms), 12-bit counter, fixed |
  | Gain ramp | g in Q1.15 (1.0 = 32768), linear: up step 512 (64 samples, 1.33 ms), fixed; down step = **setting**, default 16 (2048 samples, 42.7 ms); `min` / `max` clamp the last step |
  | Output | `x × g` (a gain_stage) |

- Two settings only (threshold, fade-out step); the rest are generics.
  Default threshold: about −60 dBFS = reg 2097 until the board's hiss is
  measured. Registers 0x14 onwards in ctrl_regs.
- Points that came up: the cutoff is on `env`, not `x` (a cutoff on `x`
  would be crossover distortion); a well-set gate leaves the notes
  untouched; set too high it cuts tails, loses quiet notes and "breathes".
- ✅ `model/noise_gate_model.py` (user; skeleton and plumbing by Claude,
  commit `d8a00c1`, 2026-12-14): `gate_float` (A) and the bit-exact golden
  model `gate_fixed` (B), `threshold_reg` (-60 dBFS = 2097). Test signal:
  the riff + 2 s silence with -75 dBFS hiss; writes clean / driven, gate
  off / on WAVs and a plot to `sim/out/noise_gate/`. Gate open 84 %; the
  hold is exactly 2400 samples; fixed vs float worst 399 LSB (the integer
  envelope crosses the close threshold a sample or so apart, so the fade
  starts a little differently). `gate_fixed` matched Claude's reference bit
  for bit on the riff, 50 000 random full-scale samples (with -2**23) and
  a fast fade. Slips fixed: the state machine was outside the `for` loop
  (indentation), the hold compared with `HOLD_SAMPLES` (one too many: N
  items count 0 .. N - 1), `int()` truncates (use `round()`, and
  `np.round` returns a float). The user asked for the meter (env) / marks
  (thresholds) / fader (g) picture again: it helped.
- `rtl/noise_gate.vhd` skeleton (Claude, 2026-12-14): header (the five
  steps, ports, timing), entity, every signal, four process shells and 14
  TODOs. One step per edge: edge 0 `envelope` (s_env, s_x), edge 1
  `decide` (state, count), edge 2 `ramp` (g), edge 3 the gain_stage;
  latency 4. Settings ports `threshold` and `fade_step`,
  `unsigned(15 downto 0)`. Compiles in GHDL, passes VSG (the TODO comments
  in the empty branches sit too far left until code is there).
- ✅ `rtl/noise_gate.vhd` filled in (user, 2026-12-14). Slips fixed:
  `resize(abs(x), 25)` (abs first wraps -2**23 in 24 bits: the trap the
  design started with; innermost runs first, so `abs(resize(x, 25))`);
  `st_closed:` without `case ... when ... =>` (GHDL read it as a statement
  label that hid the state name; the error showed up where the name was
  used, the warning above it named the cause). Claude, on request: the
  `case` wrapper, the tidy-up (TODO comments out, instance `output_gain`).
  Compiles with `-Wall` clean. Samples need only be 3 clocks apart (the
  gain_stage reads the old s_x on the edge the next sample overwrites it).
- ✅ `sim/noise_gate_tb.vhd` (Claude): in-file model of `gate_fixed`, a
  queue checked every clock; tests: starts shut, 33 golden values from
  `gate_fixed` (opens at 200, hold exactly 2400, zero at 12739), -2**23
  from reset, settings at their edges (threshold 0 / 65535, fade 65535 /
  40000 / 0, a note on the last hold sample), random ~60 000 samples with
  every path taken, reset mid-sample at edges 0..5 held 1..3, latency 4.
  **181 965 checks pass in GHDL** at 3 clocks apart (2 apart fails). 19 of
  19 mutations caught (the last-hold-sample one only after test 4f).
- ✅ `rtl/ctrl_regs.vhd` for the gate (user, 2026-12-15; TODO markers,
  header and tidy by Claude): control bit 8 = gate on, **PC only, off
  without the PC** (turn it on by default later, once the board's hiss is
  measured); 0x14 threshold (default 2097 = -60 dBFS), 0x15 fade step
  (default 16), both straight to noise_gate's `unsigned(15 downto 0)`
  ports; live bit 12 = fx_gate; version 6. Slips fixed: the threshold
  register declared 24 bits (the audio width crept in; `ghdl -a` passed,
  only elaborating the TB showed "got 16, expect 24": build the TB, not
  just the file); the two output lines (7b) left out (an undriven `out`
  port compiles: 'U' in sim, 0 in synthesis). The header's "fx_* follow
  bits 0..5" was stale since the reverb: now 0..6 and 8.
- ✅ `sim/ctrl_regs_tb.vhd` extended (Claude): gate defaults, 0x11..0x15
  valid, gate writes (0, 0x8000, 0xFFFF straight through), 0x16 ignored,
  bit 8 off without the PC and on with it, live bit 12, version 6, every
  register its own value (19), reset. All 8 tests pass in GHDL; 13 of 13
  gate mutations caught.
- ✅ `rtl/top.vhd` (user, 2026-12-15; TODO markers, header and tidy by
  Claude): the gate first in the chain, i2s_rx -> noise_gate / bypass ->
  gate mux (fx_gate, PC only) -> `s_in_sample`, which feeds all three
  distortion inputs (drive gain, soft clip, dry). Generics
  `g_gate_threshold_dbfs` (-60.0) and `g_gate_fade_ms` (42.7), converted
  at build time: `10 ** (dB / 20) x 2**23 / 4` = 2097, `32768 / (ms x 48)`
  = 16. Slips fixed: the mux first assigned `s_gate_sample` (the gate's
  own output: two drivers and a loop; `ghdl -a` passes it, as `signed` is
  a resolved type); the drive and soft clip inputs left on `s_rx_sample`
  (the gate would only have worked with distortion off, where hiss
  matters least); the fade first as samples (2050), then as `ms x 32768
  / 1000 x 48000` (67 million: brackets, and left-to-right evaluation).
  Effect numbers in top's header now match this file.
- ✅ `sim/top_tb.vhd` extended (Claude): version 6; every mode checks the
  gate settings ctrl_regs sends (top_tb uses -40 dBFS / 10 ms -> 20972 /
  68, not the defaults, so a missed conversion shows); new modes 8 (gate),
  9 (gate + hard clip) and 10 (gate + soft clip): the PC writes control
  0x0180 / 0x0181 / 0x0183, `gate_model` runs the bit-exact gate on
  `s_rx_sample`, checks every noise_gate output in place, and the DAC
  must play dry, then the (distorted) gated value, then dry after the
  button. The gate never shuts in a 60-frame run (hold 2400): that's
  noise_gate_tb's job. **All 11 modes pass in GHDL** (Clocking Wizard
  replaced by a pass-through stub). 11 of 11 gate-wiring mutations of
  top caught; the drive gain and soft clip left on `s_rx_sample` (the
  user's first-draft slip) are caught only by modes 9 / 10, the reason
  they exist.
- ✅ `model/fx.py` stage 6 (2026-12-15; plumbing and skeleton by Claude,
  `db_to_gate_reg` by the user, the other three conversions finished by
  Claude on request): `gate_threshold` 0x14 in dBFS (`db_to_gate_reg` /
  `gate_reg_to_db`, -132 .. -30 dBFS), `gate_fade` 0x15 in ms
  (`fade_ms_to_reg` / `reg_to_fade_ms`, 0.0105 .. 1365 ms), control bit
  8, live bit 12, version 6, `status` gate line, `bits` 13 digits;
  fake_fpga v6; uart.md "ctrl_regs v6". **0 refused both ways in** (a
  threshold of 0 never shuts, a step of 0 never fades: bit 8 turns the
  gate off), and **a read-back never raises**: a 0 on the board shows as
  the nearest real setting, so one odd register can't break `status` or
  the web page. Slips (user): rounded then shifted (`round(x) >> 2`:
  -40 dBFS gave 20971, not top's 20972; divide inside one `round`); a
  range check copied from `limited_q1_15` (`top` undefined), then
  `2**15` as the 16-bit top. Self-test passes.
- ✅ Web app (Claude): a "Noise gate" card first on the page (switch,
  threshold slider -96 .. -31 dBFS, fade 2 .. 340 ms: long fades are
  coarse, step 2 = 341 ms, step 1 = 683 ms); tests for the gate bit
  under PC control only and the two settings in dBFS / ms; 151 tests
  pass. Tried in the browser with the fake: version 6, the gate card,
  switch -> running on, -50 -> -50.0 dBFS.
- ✅ **On the board (2026-12-16, Vivado PC).**
  - top_tb in xsim with the real Clocking Wizard: modes 0, 8, 9 and 10
    pass. First a fresh project failed with "led_locked never went high":
    `simulator_language VHDL` made the Clocking Wizard a black box (its
    simulation model is Verilog only; the VHDL one is written only by
    synthesizing the IP). `create_project.tcl` now sets `Mixed`.
  - Build: WNS **+0.073 ns** (was +0.143), WHS +0.052; Block RAM 44 of
    50 (unchanged: the gate uses none), 47 DSPs, 3156 LUTs. In flash,
    reads version 6. **WNS is now 73 ps: the timing TODO (the worst path)
    is next before any further effect.**
  - Hiss, with the gate as the meter (silence in, open threshold lowered
    in 3 dB steps): opens at -72 dBFS, shut at -69, so the bench hiss
    envelope at the gate's input is about **-70 dBFS**. Shut = exactly
    the recording floor (out_gain 0). Measured through WDM-KS (devices
    20 in / 19 out): MME's mic processing hides the hiss altogether.
  - Riff + 3 s silence, gate off vs on at -60 dBFS: the riff identical
    (0.00 dB, within 0.1 dB in 10 ms windows); after the last note the
    gate reaches the floor ~115-150 ms later (envelope ~21 ms + hold 50 +
    fade 42.7), the hiss stays with the gate off. WAVs
    `sim/out/noise_gate/board_gate_off.wav` / `board_gate_on.wav`.
  - Default threshold stays -60 dBFS (10 dB above the bench hiss). The
    guitar + preamp will add hiss and hum of its own: set it by ear in the
    web app (raise it until the gaps are quiet without chopping note
    ends) and make that the default.
- PR `effect-noise-gate` -> main opened 2026-12-16 (the gate works on the
  board; the board is in flash at version 6). Still open after the merge:
  set the default threshold by ear with the guitar (above); the timing TODO
  (WNS +0.073 ns) before the next effect; merge main into
  `webapp-websocket` (presets + live WebSocket, still version 5) to give it
  the gate.

## Effect #8: reverb — merged (PR #53, 2026-12-11), on the board, in flash

Spec effect #7. Freeverb, mono, at 48 kHz.
- Model: `model/reverb_model.py` (user, other PC): the float reverb, rooms
  rendered to WAV, RT60, the block RAM budget, and the bit-exact
  fixed-point golden model `comb_fixed`, `allpass_fixed` and `reverb_fixed`.
- Design: 8 parallel combs (lengths 1215 .. ~1760, 2048-sample buffers),
  each with a one-pole damping low-pass in its feedback loop (feedback
  0.70 .. 0.98, damp 0 .. 0.4). Their sum goes through 4 all-passes in
  series (605, 480, 371, 245; 1024-sample buffers; feedback 0.5). The
  reverb input is shifted right by 6.
- ✅ `rtl/comb_filter.vhd` (user; skeleton and comments by Claude). It
  uses three gain_stages: out x (1 - damp), store x damp and store x
  feedback. Both adds saturate at 25 bits. Latency 1; the update takes 5
  clocks. Slips fixed: the store add was not saturated, reset was not
  the outer `if`, the `pointer` process was missing. This is the first
  `assert` on a generic in `rtl/` (`g_length < 2**g_addr_bits`): use an
  assert for build-time generics, a clamp for run-time ports.
- ✅ `sim/comb_filter_tb.vhd` (Claude): two DUTs (lengths 5 and 1215), an
  in-file model, 40 golden values from `comb_fixed`, saturation (damp 0.5
  is the only way the store add can overflow), 3000 random samples, reset,
  latency. **10 506 checks pass in GHDL.** Samples can be 6 clocks apart,
  not 5. Ten mutations all fail it.
- ✅ `rtl/allpass_filter.vhd` (user, 2026-12-06; skeleton and comments by
  Claude). Buffer as in the comb; one `process_sum` with both sums at 25
  bits, saturated (`bufout - in`, `in + shift_right(bufout, 1)`), reset
  the outer `if` (it drives `s_wr_en`); pointer. Latency 1, samples at
  least 3 clocks apart. Slips fixed in review: the write sum and
  `sample_out_valid <= '1'` were missing at first; comments copied from
  the comb ("no new store", "both parts are ready") didn't fit.
- ✅ `sim/allpass_filter_tb.vhd` (Claude): two DUTs (lengths 5 and 605),
  an in-file model (floor halving done with integers, not a copy of
  `shift_right`), impulse (-0.5 at once, then 0.5 / 0.25 / 0.125 every
  605), 40 golden values from `allpass_fixed` (both sums saturate; -5
  halves to -3, where a gain_stage would give -2), 3000 random samples,
  resets between samples and mid-sample (edges 0..3; a reset at the valid
  edge drops the sample), latency. **12 432 checks pass in xsim and in
  GHDL (laptop, 2026-12-08).** Eleven mutations all fail it, including
  round-to-nearest and samples 2 clocks apart. Lesson: zeros can't empty
  an all-pass buffer (floor-halving a negative stops at -1), so the TB
  flushes with inputs of -(bufout / 2).
- ✅ `rtl/reverb_stage.vhd` (user, 2026-12-06 .. 08; skeleton and
  comments by Claude). Section 1: the input (`s_dry` held, `>> 6` to the
  combs); 2: clamps (feedback 0..0.98, damp 0..0.4, mix 0..1.0, dry gain
  1 - mix); 3: 8 `comb_filter`s by `for ... generate`; 4: `comb_sum`, the
  8 outputs added at 27 bits in a `for` loop over a variable, saturated
  once (as the model); 5: 4 `allpass_filter`s by `for ... generate`,
  chained `s_ap_sample(i)` -> `(i + 1)`; 6: the mix (two gain_stages,
  `mix_add`). Latency 9; samples at least 7 clocks apart. New VHDL: the
  two kinds of `for` (generate: copies of hardware; loop in a process: one
  chain of adders), variables (`:=` updates at once), `open`. Slips fixed
  in review: section 4 drove `sample_out_valid` (the output port, also
  driven by `mix_add`) instead of `s_ap_valid(0)`, wrote the sum one clock
  after its valid, and put 24-bit values in the 27-bit variable; section 6
  copied `mod_delay_stage`'s feedback loop (`feedback_gain`, `write_add`)
  as well as its mix. GHDL is on the laptop now: `ghdl -a --std=08` checks
  the grammar before a review.
- ✅ `sim/reverb_stage_tb.vhd` (Claude, 2026-12-08): the real reverb, an
  in-file model of all 12 filters + mix; samples 7..14 clocks apart, so
  two can be in the pipeline: a queue of expected outputs, checked every
  clock (value, due clock, nothing extra). Impulse (65536 at 1215 and 1293,
  0 elsewhere before), 40 golden values from `reverb_fixed`, mix 0 = the
  input, saturation (a square wave then DC: comb sum 500 times, mix sum
  144), clamps (each setting too big and negative, long enough for the
  comb feedback to come round), 3000 random samples with random settings
  and two resets, resets mid-sample at edges 0..10 held 1..3 (the model
  works out from the RTL which blocks still act: e.g. a reset at edge 1
  alone lets the comb outputs through but zeroes the all-pass pointers
  before they read). **38 824 checks pass in GHDL.** 15 mutations all fail
  it, including samples 6 clocks apart. Lesson: swapping the all-pass
  order changes only rounding (they are linear), caught by 1 LSB.
- ✅ `rtl/ctrl_regs.vhd` reverb registers (user, 2026-12-09; header,
  comments and tidy-ups by Claude): control bit 6 = reverb on (PC only, no
  switch), 0x11 feedback (default 27525 = 0.84), 0x12 damp (6554 = 0.2),
  0x13 mix (8192 = 0.25), all Q1.15 -> `"00" & value` (no clamps:
  reverb_stage clamps), live bit 11, version 5. 0x0E / 0x0F left unused so
  the reverb's three stay together. Slips fixed in review: `when 14 / 15 /
  16` were decimal (16 = 0x10, the live register: GHDL "duplicate
  choice"); renumbering then shifted every write branch by one and later
  dropped the mod mix's `when 13` (the read side still said writable, so
  the PC would get an ACK for a write that never lands). Lesson: compare
  the write and read `case`s number by number.
- ✅ `sim/ctrl_regs_tb.vhd` (Claude) extended: reverb defaults, decode
  (0x11..0x13 writable, 0x0E / 0x0F / 0x14 not), writes (0x8000 / 0xFFFF
  stay positive), bit 6 only with PC control, live bit 11, version 5, and
  new test 7: every writable register its own value, all 17 read back.
  **Passes in GHDL**; 11 mutations caught, including both review slips.
- ✅ `rtl/top.vhd` reverb (user, 2026-12-10; skeleton, header, diagram
  and comments by Claude). The reverb goes **last, after the delay** (the
  usual pedal order: each echo gets the room; the other way the delay
  would repeat the whole tail): `s_time_sample` -> `reverb_stage` ->
  reverb mux on `fx_reverb` -> `s_space_sample` -> `soft_start`. Generics
  `g_reverb_feedback` 0.84, `g_reverb_damp` 0.2, `g_reverb_mix` 0.25
  (reals, `integer(round(x * 32768.0))` into ctrl_regs). Block RAM about
  38 of 50 with the delay and the chorus. Slip fixed in review: the mux
  first assigned `s_reverb_sample`, the reverb's own output (two drivers:
  `signed` is resolved, so it compiles, simulates as 'X' and fails in
  synthesis); fixed with the new `s_space_sample`.
- ✅ `sim/top_tb.vhd` mode 7, reverb (Claude, 2026-12-11): the PC turns it
  on with control 0x00C0; `reverb_model` watches the reverb's real input
  (`s_time_sample`, external names), runs a bit-exact model of all 12
  filters + mix, checks every reverb output in place and records each
  frame's value for the DAC (dry, then the model, then dry after the
  button). Every mode also checks that ctrl_regs sends out the generics x
  2**15 (27525 / 6554 / 8192). The UART check now expects version 5 (it
  still said 4, so every mode would have failed). Limit: the shortest
  comb is 1215 samples and the run is 60 frames, so the tail never
  arrives (the DAC hears dry x 0.75); the tail is `reverb_stage_tb`'s job.
  **All 8 modes pass in xsim** (`be8e6de`); a 1-LSB mutation in the model
  fails mode 7.
- ✅ `docs/uart.md`: register map v5 (0x11..0x13, control bit 6, live bit
  11).
- ✅ `model/record_effects.py` (Claude, 2026-12-11): `reverb_model.py`'s
  four rooms (10_small_room .. 13_huge_dark, Freeverb room / damp
  converted to the registers) and 14_delay_hall (control 0xD0); the reverb
  defaults in BASE / RESTORE; tail 3 s. Runs on the board (12_hall).
- ✅ `model/fx.py` + `fake_fpga.py` stage 5 (Claude, at the user's
  request, 2026-12-11): `reverb_feedback` 0x11 (refuses above 0.98),
  `reverb_damp` 0x12 (refuses above 0.4), `reverb_mix` 0x13 (Q1.15 0..1.0),
  via `limited_q1_15`; control bit 6; `status` shows the reverb (live bit
  11, `bits` now 12 digits); self-test checks the conversions, the
  defaults, 0x0E / 0x0F / 0x14 NAK, bit 6 only with PC control, version
  5. Checked on the board: write, read back, 0.99 refused, `status`.
  **Merge note:** the web app branch (`webapp-spec`, not yet merged)
  rewrote REGISTERS as `Register(...)` with `EXPECTED_VERSION = 4`.
  Whichever merges second: convert the three reverb rows, set
  `EXPECTED_VERSION = 5`.
- ✅ **Board test (2026-12-11, this PC; listened, then written to the
  flash with `program_flash.tcl`).** `create_project.tcl` re-run (picks up the new files), then
  Generate Bitstream. **Timing met: WNS +0.143 ns** (was +0.699 with the
  chorus; the reverb's adder chains are now the slowest path), **WHS
  +0.031 ns**. **Block RAM 44 of 50 tiles** (39 RAMB36 + 10 RAMB18):

  | Block | RAMB36 | RAMB18 | Tiles |
  |---|---|---|---|
  | Delay (32 768 x 24) | 24 | 0 | 24 |
  | Reverb (8 combs 2048 x 24, 4 all-passes 1024 x 24) | 12 | 8 | 16 |
  | Soft clip table | 2 | 0 | 2 |
  | Mod delay (2048 x 24) | 1 | 1 | 1.5 |
  | Tremolo sine table | 0 | 1 | 0.5 |

  A 2048-deep RAMB36 is only 18 bits wide, so each 24-bit comb takes a
  RAMB36 + a RAMB18 (the RAMB18 a third used); 1024-deep all-passes fit
  one RAMB36 (36 wide). **6 tiles left:** another Block RAM user needs a
  shorter delay (16 384 samples frees ~12) or the Nexys A7 (135 tiles).
  - UART: version 5; control 0xC0 -> live = PC control + bit 11;
    0x11..0x13 read back 27525 / 6554 / 8192; 0x0E and 0x14 NAK.
  - Click test (USB loopback, out_gain 1.0, defaults): the dry click
    drops to 0.772 x (expected 0.75 = 1 - mix); the tail is 13x louder
    than reverb-off at 30..200 ms, ~95x at 200..500 ms, gone by ~1 s.
    Decay 5..6 dB per 100 ms after 230 ms = **RT60 about 1.1 s** (feedback
    0.84 round a ~31 ms comb is 1.5 dB a loop, ~1.2 s; damping takes the
    treble faster). The first echo (25.3 ms) is hidden by the click's own
    analogue ringing.
  - Riff recordings (`record_effects.py`'s riff, raw register writes from
    a scratch script since fx.py has no reverb names yet) in
    `sim/out/effects/`: clean, the four rooms, delay into hall. Sound left
    after the riff grows with the room: 0.00001 clean, 0.00002 small,
    0.00003 medium, 0.00016 hall, 0.00037 huge, 0.00056 delay + hall.
  - Loopback lesson: two silent runs were the cables, not the design:
    the Pmod on the wrong port, then in / out swapped. A dry run that
    is as quiet as the noise floor (~0.00002) means nothing is connected.
- ✅ **Merged** as PR #53 (2026-12-11); branch deleted. GHDL: every block
  TB already passed there after its files' last change (comb / allpass
  2026-12-08, reverb_stage 2026-12-08, ctrl_regs 2026-12-09); `top_tb`
  can't run in GHDL (Clocking Wizard IP), it passes in xsim. Old merged
  local branches deleted too: only `main` and `webapp-spec` remain.
- ✅ Web app finished with the reverb (2026-12-11), see "Web app for the
  settings" in the Later list. **Next:** the last spec effect (8; would
  be logged as #9), noise gate / compressor (no Block RAM: 6 tiles left).
  The noise gate is designed (2026-12-14), see "Effect #9: noise gate".
- ✅ **Reset question answered (2026-12-06, commit `9e602b6`).** `output`
  and `write_add` had no reset branch. New test 9 in `comb_filter_tb`
  (reset mid-sample at every update edge 0..5, held 1..3 clocks) found a
  real bug: a one-clock reset at edge 3 let `write_add` set `s_wr_en`,
  which took effect after reset had ended, so the pointer came out of
  reset at 1 instead of 0. Fix (user): a reset branch in `write_add`
  (`null;`, the default keeps `s_wr_en` at '0'). `output` keeps no reset,
  with a comment saying why. **Rule: reset the state (store, pointer) and
  anything that can start a write; registers that only pass a sample on
  don't need one.** In `allpass_filter`, `sums` drives `s_wr_en`, so it
  needs the reset branch. Lessons: a valid that is set during reset can
  still take effect after reset ends; an empty `if` branch is legal VHDL,
  but `null;` shows it is empty on purpose. **12 234 checks pass in xsim
  and in GHDL (laptop, 2026-12-08).**

## Effect #7: chorus / flanger — on the board (2026-12-04, branch `effect-chorus`)

Spec effect #6. `rtl/mod_delay_stage.vhd` (user-written, mentor mode;
skeleton and comments by Claude).
- Design: a short delay whose length is swept by a triangle LFO, read
  between two samples with linear interpolation, mixed with the dry signal.
  `D = base + depth x u`; `a = buf[wr_ptr - i]`, `b = buf[wr_ptr - i - 1]`;
  `wet = a + f x (b - a)`; write `in + feedback x wet` (saturated); output
  `in x (1 - mix) + wet x mix` (a crossfade, saturated). Buffer 2048
  samples (42.7 ms), an 11-bit pointer that wraps on its own.
- Formats: base and depth UQ11.5 samples (integer = samples x 32); the LFO
  a 32-bit phase, triangle `u` = phase bits 30..15 (UQ0.16), inverted while
  bit 31 is '1'; `depth x u` = UQ11.21, keep bits 31..8 → UQ11.13; base
  `& x"00"`; the sum at 25 bits (can't wrap), clamped (a register) to 1 ..
  2047 - 1/8192 samples; i = bits 23..13, f = bits 12..0.
- Timing: a 6-bit `s_step` shift register (`sample_in_valid` shifted in)
  sequences one sample: one RAM read port reads a, then b (`wr_ptr - i - 1`
  while `s_step(1)`); gap at 25 bits, gap x f (DSP), wet; three
  gain_stages (3 DSPs) started together; the two saturating sums. Latency
  7 clocks.
- Slips fixed on the way: `s_step` assigned outside `rising_edge` (and the
  wrong width, no reset); the read address built from `s_a` (a sample
  value, not a slot number); `s_wet` as `signed('0' & ...)` (lost the sign,
  too narrow); the mix gains written as processes, and mix_add copied from
  write_add (two drivers again: compiles, 'X' in simulation).
- `sim/mod_delay_stage_tb.vhd` (Claude): bit-exact real-arithmetic model,
  the delay checked inside through an external name, latency 7; whole and
  half-sample delays, ±1.0 gaps, both clamps, flanger and chorus sweeps,
  feedback / mix clamps, saturation, reset, output count. **Passes in
  xsim: 10 199 checks, 3 282 samples;** seven mutations (b not older, a
  24-bit wet, the old wet bug, no triangle, no min clamp, no feedback
  clamp, a stuck sequencer) all fail it.
- 2026-12-04, ctrl_regs v4 (user-written): control bit 5 mod delay on (PC
  only), registers 0x09 rate (as 0x05), 0x0A base and 0x0B depth (UQ11.5,
  straight through: the stage clamps), 0x0C feedback, 0x0D mix (`"00" &`),
  live bit 10, version 4. See [uart.md](uart.md) "ctrl_regs v4".
  `ctrl_regs_tb` (Claude) extended; passes, and seven mutations fail it.
- 2026-12-04, top (user-written): `mod_delay` between the tone mux and the
  delay, behind a PC-only chorus mux (`s_chorus_sample` feeds the delay and
  the delay mux's off path); generics `g_mod_rate_hz` 0.25,
  `g_mod_base_ms` 1.0, `g_mod_depth_ms` 5.0, `g_mod_feedback` 0.5,
  `g_mod_mix` 0.5 (a flanger sweeping 1 .. 6 ms). Formulas: ms x 48 x 32
  for base / depth (rounded once), x 32 768 for feedback / mix.
  `top_tb` mode 6 (Claude): 150 Hz, base 2.5 samples, depth 16 samples
  (checks the ms → UQ11.5 conversion), feedback 0.5, mix 0.375; the PC
  writes control 0x00A0; a bit-exact model checked in place and at the
  DAC; dry again after the button. **All seven modes pass** (CLI xsim,
  real Clocking Wizard model); mode 6 saw whole delays 2 .. 5 and 54
  samples with a fraction. Mutations caught by mode 6: base without x 32,
  base / depth swapped, mix wired to feedback, the chorus mux stuck off,
  `fx_mod` from bit 4, b not older. Not caught: the triangle's falling
  half (the run is too short to reach it; `mod_delay_stage_tb` covers it).
- Lessons: a conversion formula with the wrong constant still compiles,
  and `to_unsigned(…, 16)` keeps only the bottom bits (a warning, not an
  error), so a mix of 0.5 x 48 000 x 32 768 powers up as 0. Check every
  default against the register value you expect. In a port map, an
  instance's input and output must be different signals: the same name on
  both sides is a loop.
- fx.py (Claude, conversions by the user): `mod_rate`, `mod_base`,
  `mod_depth` (ms, `mod_ms_to_reg` / `reg_to_mod_ms`: × 48 × 32, rounded
  once so the fraction survives; 0 allowed), `mod_feedback`, `mod_mix`;
  `status` shows the mod delay; fake_fpga v4. Self-test passes.
- Build (2026-12-04): **WNS +0.699 ns**, WHS +0.024 ns; block RAM 27
  RAMB36 + 2 RAMB18 (was 26 + 1: the 2048 x 24 buffer is one 2K x 18
  RAMB36 plus one 2K x 9 RAMB18, as predicted); 20 DSPs; 1109 LUTs,
  1005 FFs. Worst path: `mod_delay/dry_mix_gain` rounding →
  `mod_delay/sample_out_reg`. `top.bin` written for the flash.
- **Board test passed (2026-12-04)**, measured through the USB audio
  loopback (out_gain 0.25 for the test, loop latency about 252 ms):
  - depth 0, mix 0.5: the wet copy lands exactly 2.5, 5, 10, 20, 30 and
    40 ms after the dry one;
  - mix 0, 0.25, 0.5, 1.0: dry / wet levels as expected (1.0 = wet only);
  - feedback 0.5 (10 ms, mix 1.0): copies every 10 ms, each about half
    the last (0.50, 0.47, 0.46, 0.44; the slight fall is the loopback's
    treble loss);
  - sweep, base 5 ms, depth 10 ms, rate 0.5 Hz: a noise burst every
    100 ms, matched filter per burst → the delay traces a triangle
    5.000 .. 14.94 ms, 1 ms per 100 ms, period 2 s.
  Measuring tip: an autocorrelation over a fixed window gave a false "no
  wet copy" when the window was misaligned by ~8 ms; one burst per
  measurement and a matched filter (find the dry and wet peaks per burst)
  is reliable. Scratch script `sweep_mod.py` (not in the repo).
- Flash (2026-12-04): `program_flash.tcl`, power cycle, `status` →
  version 4. The Hardware Manager had lost the flash device after
  `create_project.tcl` rebuilt the project (it belongs to the hardware
  session, not the project); the script adds it back on its own.
- ✅ Merged to main in PR #50 (2026-12-04).

## Effect #6: delay / echo — on the board (2026-11-29, branch `effect-delay`)

Spec effect #5. `rtl/delay_stage.vhd` (user-written, mentor mode; analyses
clean in xvhdl -2008, not simulated yet).
- Design: circular buffer of 2**g_addr_bits samples in block RAM
  (g_addr_bits 15 = 32 768 samples = 683 ms = 32 block RAMs of 50);
  read at `s_wr_ptr - delay_samples` (both g_addr_bits wide, so it wraps
  for free); written with `in + feedback x echo` (saturating add: can reach
  ~2.0); output = crossfade `dry x (1 - mix) + echo x mix` (can't
  overflow). Goes after the tone filter in top; on/off as a PC control bit
  (all 4 switches used); delay time / feedback / mix as UART registers
  0x06..0x08.
- Ports: `delay_samples` unsigned(g_addr_bits-1..0); `feedback`, `mix`
  signed(17 downto 0) Q.15 (like tremolo depth).
- Done: feedback clamp (>= 1.0 -> 0x7FFF, negative -> 0; fx.py will also
  refuse >= 1.0 when the registers are added); block RAM in the inference
  pattern (registered read, no reset on the array); feedback gain_stage
  (echo x s_feedback) + `dry_delay` (input held 1 clock to line up).
- Lessons: s_wr_ptr must move with the write (same edge reads the old
  value), else every echo is one sample late; to_signed(value, width);
  "is not declared" = a spelling slip; the gain_stage's data (the echo)
  and its trigger (sample_in_valid) come from different places.
- 2026-11-26: saturating write add (25 bits, +-2**23) + s_wr_en pulse,
  pointer on s_wr_en, crossfade mix (32768 - mix, two gain_stages,
  saturating add). Mix clamped to 0 .. 1.0 and s_ram given an initial value
  of zeros (both on request; without it the buffer is 'U' in simulation).
  Slips fixed on the way: the add used sample_in not s_dry; limits 2**24
  instead of 2**23; integer assigned to signed (to_signed); the pointer on
  s_fb_echo_valid (one clock early: every echo 1 sample late).
- `sim/delay_stage_tb.vhd` (Claude): 16-sample buffer, bit-exact model of
  every output plus named checks (click at D, D = 15 across the wrap,
  feedback 1/2/1/4/1/8, feedback and mix clamps, mix ends, saturation,
  latency 2). **Passes in xsim: 317 checks, 287 samples.** Mutation check:
  moving the pointer on s_fb_echo_valid fails it at the first echo.
- 2026-11-27, ctrl_regs v3 (user-written, mentor mode): control bit 4
  delay on (PC only: no switch left, off under the switches), registers
  0x06 delay time (samples; the output clamps 0x8000+ to 0x7FFF, the
  register keeps what was written), 0x07 feedback, 0x08 mix (Q1.15, `"00"
  &` like the depth), live bit 9, version 3. `ctrl_regs_tb` (Claude)
  extended: defaults, the clamp, fx_delay under switches / PC, live bit 9;
  passes, and a copy without the clamp fails it.
- 2026-11-27, top (user-written): delay_stage after the tone mux, before
  soft_start; generics `g_delay_ms` 250.0, `g_delay_feedback` 0.5,
  `g_delay_mix` 0.5 converted for ctrl_regs (ms / 1000 x 48 000, x 2**15,
  rounded). `top_tb` mode 5 (Claude): delay 5/48 ms (checks the ms ->
  samples conversion), feedback 0.75, mix 0.25 (not 0.5, so swapped gains
  show); the PC writes control 0x0090 over the UART; a bit-exact delay
  model checked in place and at the DAC; dry again after the button. All
  six modes pass in xsim (CLI, real Clocking Wizard model); a copy with
  dry / echo gains swapped fails mode 5. The version check moved to 3.
- Lesson: two drivers on a resolved signal (`std_logic`, `signed`) compile
  fine; they only show as 'X' in simulation and a multiple-driver error
  in synthesis. Delete the temporary assignments when the real driver
  arrives.
- docs/uart.md: "ctrl_regs v3" register table. fx.py: registers,
  formats, status and self-test done (Claude); the conversions
  `delay_to_reg`, `reg_to_delay` (with the bit-15 clamp) and
  `feedback_to_q1_15` (refuses 1.0: it would never fade) written by the
  user 2026-11-29; the mix reuses the depth's. Self-test passes.
- **Build (2026-11-27):** WNS +0.667 ns (was +1.605 ns). Block RAM 26
  RAMB36 + 1 RAMB18; `delay_stage` is 24 RAMB36, not the 32 estimated:
  Vivado sets each tile up as 32K x 1 bit, one tile per sample bit, so
  none of the 36-bit width is wasted.
- **Board test (2026-11-29): passed.** Measured through a USB audio
  loopback (PC out → board in, board out → PC mic): a 5 ms burst played,
  the recording's peaks timed and compared. Defaults: echoes exactly
  250 ms apart, the first as loud as the dry signal (both x 0.5), then
  0.50 of the last. 400 ms / feedback 0.8: exactly 400 ms, 0.79, 0.64,
  0.48, 0.37 (0.8^n), audible for 3 s. Mix 1.0: the dry signal gone,
  the echo twice as loud. Control 0x91: the echoes follow the distorted
  signal (the delay is after the distortion). Control 0: one peak, delay
  off. In the QSPI flash (`program_flash.tcl`); boots version 3 after a
  power cycle.
- Lesson: Program Device with the `.bit` loads only the FPGA, which a
  power cycle wipes; the flash needs the `.bin` through
  `program_flash.tcl`. Check with `status` after a power cycle.

## Effect #5: tone filter — on the board (2026-11-20, branch `effect-tone`)

(Spec section 6 calls it #4.) A biquad low-pass on SW3 (A10), after the
tremolo mux, before soft_start: tames the distortion's fizz.

- Theory, one question at a time: averaging = FIR low-pass; feedback =
  IIR (an impulse never quite dies); feedback > 1 = unstable; the biquad
  (2 past inputs, 2 past outputs: 12 dB/octave, Q); coefficients from the
  Audio EQ Cookbook; Q2.16 because a1 approaches -2.
- `model/biquad_model.py` (user-written, skeleton and main checks by
  Claude): `lowpass_coeffs`, `quantise` (Q2.16, range check after
  rounding), `plot_response` (exact vs Q2.16: identical at 3 kHz, +0.09 dB
  DC error at 300 Hz, so lower cutoffs or the 50 Hz hum notch need more
  fraction bits), and the bit-exact Direct Form I `biquad_q` (sum Q6.39 =
  45 bits, + 2**15, >> 16, clip). A step settles 1 LSB off: deadband from
  rounding in the loop, the hardware does the same.
- `rtl/tone_stage.vhd` (user-written, skeleton / header by Claude):
  generics `g_cutoff_hz`, `g_q`, `g_sample_rate`; coefficients worked out
  with math_real at build time (1963, 3926, 1963, -95302, 37618 at 3 kHz,
  same as Python); 5 DSPs; stage 1 products (42 bits), stage 2 sum (45
  bits, `resize` the first term), stage 3 round + saturate; the y state
  moves the clock after stage 3. Latency 3, samples >= 4 clocks apart.
  Bugs found on the way: product width off by one (`42 downto 0`); y
  shift nested inside stage 3's if (valid_2 and valid_3 never both '1':
  the feedback would stay 0, a FIR); y shift outside the reset's else.
- `sim/tone_stage_tb.vhd` (Claude): bit-exact model + Python's impulse
  and step numbers; full-scale steps overshoot and clip both ways; reset
  with a sample in flight; sines; 3000 random samples 4..12 clocks apart.
  5012 outputs pass; catches the nested-y-shift bug; also passes at 1 kHz
  Q 2.0 (+6.0 dB peak at the cutoff).
- `top.vhd` (user-written wiring, comments by Claude): `tone_filter` after
  the tremolo mux, `s_lowpass_sample` -> tone mux (SW3, synchronised) ->
  `s_eq_sample` -> soft_start; generics `g_tone_cutoff_hz` / `g_tone_q`.
  The test tone's instance and signals renamed `test_tone` /
  `s_test_tone_sample` (it was also called "tone"). Not in ctrl_regs yet.
- `top_tb` mode 4 (Claude): SW3 up, dry. A filter has memory, so a model
  process watches `s_mod_sample` inside top (external names), checks
  every filter output in place and records each frame's filtered value;
  the DAC must play exactly that. All five modes pass in xsim with the
  real Clocking Wizard. Vivado gotcha: tone_stage.vhd wasn't in the
  project at first ("not compiled in library xil_defaultlib"); re-run
  create_project.tcl after adding files.
- Build: WNS +1.602 ns (worst path still drive gain -> hard clip).
- **Bench** (USB adapter, stepped sweep -12 dBFS, SW3 on minus SW3 off):
  -3 dB at **2951 Hz** (design 3000), within 0.5 dB of the model from
  100 Hz to 9 kHz; noise floor scatter above 10 kHz.
  ![tone filter bench](img/tone_bench.png)

## Preamp board built + first guitar test (2026-11-24, Vivado PC)

The whole chain works with the real guitar for the first time:
guitar → preamp J2 → J3 → Pmod LINE IN (blue) → FPGA → Pmod LINE OUT
(green) → amp. Preamp on its 9 V pedal supply, Arty on USB (UART kept).

- **Preamp board (rev 1)** bench-tested first, details in
  [preamp.md](preamp.md) "Bench test": VCC 8.50 V, output DC at Vbias,
  flat within 0.2 dB 100 Hz – 20 kHz, clean to 1.49 V peak. RV1 trimmed
  from ×3.29 to **×2.983** with `model/preamp_bench.py trim` (PR #45).
- **Guitar strum on the scope** (B on J2's tip, A on J3's tip, triggered
  on the input, scratch `strum2.py`): input **189 mV** peak (the 205 mV
  measured at design time), output **551 mV** (×2.92), strongest lines
  82 Hz (low E) and 164 Hz; 50 Hz hum at J3 4.5 mV, under 1 % of the
  strum. ADC clips at 0.63 V at the jack, 3× the strum.
- **Output level:** `fx.py write out_gain 0.5` for the amp (the 1/32
  default is set for the USB mic input; BTN0 / power-up resets it).
- **Debugging "only hum, no guitar"**, in this order (worth reusing):
  `fx.py write out_gain 0` (digital silence): hum gone → it comes *through*
  the FPGA, i.e. the input side, not a ground loop after the DAC (then the
  isolator between line out and amp would be the fix). Then the scope on
  J2 / J3 while strumming: guitar on both → the preamp is fine, the break
  is after J3. Cause: **the 3.5 mm plug wasn't pushed fully into the
  Pmod's line-in jack** (only the ground connected, so the open input
  picked up hum). The Pmod jacks are stiff: push until it clicks.
- Flash now updated with `scripts/program_flash.tcl` (PR #46); the board
  boots the `uart-stage2` build (ctrl_regs v2) from flash.
- **Next:** play through the effects with the guitar (distortion soft /
  hard, tone filter on the distortion, tremolo) and note what needs
  changing (drive, threshold, cutoff, levels); finish `uart-stage2` (the
  four `fx.py` conversions, board test, PR).

## Effect #4: tremolo — on the board (2026-11-13, branch `effect-tremolo`)

(Spec section 6 calls it #3; this log already used #3 for the soft clip.)

- `rtl/tremolo_stage.vhd` (user-written): `gain = 1 - depth * (1 + sin) / 2`,
  `out = in * gain`, so the gain swings from 1.0 down to 1 - depth and never
  boosts.
  - LFO: a 32-bit phase accumulator, `c_step = rate * 2**32 / fs` (5 Hz:
    447 392), stepping once per sample; it wraps by itself, so it repeats
    with no reset logic and keeps its fractional remainder.
  - Sine table: 1024 × Q2.15, filled at build time; address = phase bits
    31..22.
  - Gain: a 5-register pipeline every clock (sine → (1 + sin) / 2 → × depth
    in a DSP → back to Q.15 → 1 - dip), into a `gain_stage` instance. No
    valid chain needed: the gain changes far slower than a few clocks.
  - Generics `g_rate_hz` (5.0), `g_depth` (0.5), `g_sample_rate` (48000.0).
- `sim/tremolo_stage_tb.vhd`: depth 0.5, 1.0 and 0.0 all pass (never above
  the input, right sign, first sample at 1 - depth/2, min / max, 480-sample
  period at 100 Hz, depth 0 bit-exact).
- `top.vhd`: tremolo after the distortion mux (a clipper would flatten it
  if it came first), its own bypass mux on **SW2** (`tremolo_sw`, C10, 2-FF
  synchroniser), generics `g_tremolo_rate_hz` / `g_tremolo_depth`.
  `top_tb` mode 3 checks the envelope (between 0.5 and 1.0 × dry, dipped and
  full-level frames both seen); modes 0..2 still bit-exact.
- **Bench** (1 kHz at −12 dBFS, SW2 up, SW0 down, scratch `trem_test.py`):
  rate **5.00 Hz**, depth **0.500** (6.0 dB swing), the envelope a clean
  sine. Its top matches the SW2-down level to 0.1 dB, so the gain really
  reaches 1.0. ![tremolo on the bench](img/tremolo_bench.png)
- Written to the QSPI flash: the board boots with all three switches.

## QSPI flash boot — done (2026-11-09, branch `qspi-boot`)

- The board boots from its QSPI flash (Micron MT25QL128,
  `mt25ql128-spi-x1_x2_x4`) at power-on, with the MODE jumper on.
- XDC: quad SPI, 33 MHz configuration clock, compression.
  `create_project.tcl` writes a `.bin` with every `.bit` (`-bin_file`).
- Image 408 KB (compression saved 14.3 Mbit of ~17.5), ~25 ms to load.
  Timing unchanged (WNS +0.589 ns).
- Tested after a power cycle: locked LED on, audio through at the usual
  bypass gain (−28.8 dB).
- How to update the flash: [qspi_boot.md](qspi_boot.md).

## Effect #3: soft-clip distortion — on the board (2026-11-08, branch `effect-soft-clip`)

- `rtl/soft_clip_stage.vhd` (user-written): `out = tanh(k·in) / tanh(k)`,
  k = generic `g_drive` (real, default 3.0). A 1024-entry ROM of the
  positive half, filled at elaboration by a `math_real` function; negative
  inputs use `not x` (= −x − 1, no overflow) on the way in and out (odd
  symmetry). Address = bits 22..13 of |x|, so the curve is a 1024-step
  staircase. Registered read (block RAM), 1 clock latency.
  `sim/soft_clip_stage_tb.vhd`: 2062 samples (every entry, both signs,
  symmetry, monotonic, small-signal gain 3.013), passes in xsim.
- `top.vhd`: soft clip fed from `s_rx_sample` (no drive stage), generic
  `g_soft_drive` (3.0). **SW0** = distortion on/off, **SW1**
  (`soft_clip_sw`, C11, 2-FF synchroniser) = soft ('1') / hard ('0'),
  one 3-way `when ... else` mux.
- `top_tb` generic `g_mode` (0 dry, 1 hard, 2 soft): all three pass.
- **Bench test** (USB adapter, 1 kHz sine, SW0 + SW1 up):
  - Gain −19.2 dB at every level, 9.5 dB above bypass: the curve's slope at
    zero, k / tanh(k) = 3.01 (9.6 dB).
  - At −6 dBFS in, H3 is −40 dB (tanh predicts −39 dB) and THD rises 0.6 →
    1.0 %: the curve is starting to bend. The bench can't go further: its
    full scale is ~0.25 of the ADC's, × k = 0.75, where tanh is still near
    straight. Needs the guitar + preamp (or a bigger `g_soft_drive`) to
    hear it properly.
  - ![clean vs hard vs soft](img/soft_vs_hard.png)
- **Next:** try it with the guitar once the preamp boards arrive; maybe
  interpolate between table entries to remove the staircase.
- **Interpolation** (2026-11-09, branch `effect-soft-clip-interp`): linear
  interpolation between entries, `T(a) + ((T(a+1) - T(a)) * f) / 8192`
  with f = bits 12..0; table now 1025 entries (entry 1024 = 2**23 - 1).
  3-stage pipeline (dual-port ROM read, gap × f in a DSP, add + sign),
  latency 3. No staircase, no dead zone below one step. TB 2064 samples
  and all three `top_tb` modes pass. Routed WNS **+0.589 ns** (was +2.549).
  - Bench (SW0 + SW1 up), against the staircase build: the gain is now
    flat down to −42 dBFS in (−19.9 dB; the staircase lost 4.5 dB there to
    the dead zone), and low-level THD halves (−42 dBFS: 45 → 22 %; −36:
    15 → 11 %; what is left is the bench noise floor). Mid and high levels
    unchanged, as expected.
  - Listening test: the five PicoScope strums (scaled to the bench's full
    scale) played through the board clean, hard and soft (scratch
    `fx_record.py`). Recorded peaks: clean −29.5, hard −31.9, soft −21.2
    dBFS (soft's ×3 small-signal gain).
- **TODO (timing, later):** the worst path is now block RAM output (2.45
  ns, its output register unused) → 24-bit subtract `T(a+1) - T(a)` → DSP
  input, all in one clock. Met, but only ~6 % margin, and it moves between
  builds. Fix when more is added: (1) register the gap in its own stage
  before the multiply, and/or (2) add a second register on the ROM read so
  Vivado uses the block RAM's built-in output register (~2.45 → ~0.8 ns).
  Each adds a clock of latency (harmless: ~2000 clocks per sample).
  **Done (2026-11-19, option 1, user-designed):** new stage 2 registers
  the gap (with T(a), f, sign, valid copies); multiply in stage 3, add in
  stage 4; latency 3 -> 4 clocks. soft_clip_stage_tb (2064 samples) and
  top_tb mode 2 pass; **WNS +0.722 -> +1.608 ns**. Option 2 stays in
  reserve.
- **Next timing item (not needed yet, 1.608 ns = ~16 % margin):** the
  worst path is now drive_gain_stage -> hard clip: gain_stage registers
  only the multiply; its round (42-bit add), overflow check and saturate
  mux are combinational and share a clock with hard_clip_stage's two
  24-bit compares against ±threshold (now a ctrl_regs register, no longer
  a constant). Fix if it ever fails: register gain_stage's output after
  the saturate (+1 clock in every gain_stage: drive, output gain,
  tremolo; all valid-gated, so the TBs cope).

## Effect #2: hard-clip distortion — on the board (2026-11-08, branch `effect-distortion`)

- `rtl/hard_clip_stage.vhd` (user-written): clamps each sample to
  ±threshold, 1 clock latency. `threshold` is `unsigned(22 downto 0)`
  (Q0.23), so a negative clip level can't be passed in (0x800000 would
  negate to itself). `sim/hard_clip_stage_tb.vhd`: 22 checks, passes in xsim.
- `top.vhd`: `i2s_rx → drive_gain_stage (gain_stage, g_drive_gain) →
  clip_stage (g_threshold) → bypass mux → soft_start → output gain`.
  **SW0** (`distortion_sw`, 2-FF synchroniser, starts bypassed) picks
  distortion ('1') or dry ('0'). Defaults: drive ×2.0, threshold 0.125
  (sized for the guitar's 205 mV through the preamp at G = 3). Sample
  signals renamed after the block that drives them (`s_rx_sample`, ...).
- `top_tb` holds SW0 at bypass: exact pass-through still checked (passes).
- Routed: WNS +2.549 ns (was +5.107), 3 DSPs, 158 LUTs.
- **Bench test** (USB adapter, 1 kHz sine, scratch `dist_test.py`):
  - SW0 down: gain −28.8 dB at every level, as before.
  - SW0 up: +6.1 dB below the clip (the ×2 drive); clipping starts between
    −12 and −9 dBFS in (predicted −11.9: the adapter's full scale is about
    12.2 dB below the ADC's); above it the output levels off, H3 rises
    from −46 to −13 dB, crest factor 4.3 → 2.9 dB (toward a square).
  - Waveforms and spectra: ![clean vs distortion](img/distortion_vs_clean.png)
    (each wave averaged over ~1000 cycles; the slope on the flat tops is
    the USB mic input's AC coupling, not the FPGA).
- **Next:** a `top_tb` run with SW0 up (check the clipped output); then soft
  clip with a lookup table (the new idea in effect #2).

## Board test — done (2026-11-06, Vivado PC)

Arty A7-35T + Pmod I2S2 on JA, USB audio adapter (headphone out → LINE IN,
LINE OUT → mic in), PicoScope 2207A.

- Pass-through with `g_gain` 1024: gain −29..−30 dB, flat within 1 dB from
  200 Hz to 15 kHz (−3 dB at 100 Hz), no dropouts.
- Soft start: a BTN0 tap mutes for 3.0 s, then a linear ramp (32 ms
  10–90 %) back to the same level.
- Test tone (#22): `rtl/tone_gen.vhd` (1 kHz, −20 dBFS), sent straight to the
  DAC when `top`'s generic `g_test_tone` is `true` (default `false`). Line out 108 mV peak; recorded at −9.8 dBFS, THD 0.03 %.
- Output gain stage after soft_start (#21): generic `g_gain`, Q3.15.
- **Bench gotcha:** Windows' microphone processing (MME / shared WASAPI)
  removes a steady tone, which looks exactly like hardware dropouts. Record
  raw (WDM-KS or exclusive WASAPI, one full-duplex stream).

## Earlier state (2026-11-04, end of session, laptop)

### FPGA: `gain_stage` — complete (#11)

Registered Q4.38 product, round to nearest (`c_round` = bit 14 added after
the register), saturate (bits 41..38 mixed → clamp, direction from bit 41),
slice `(38 downto 15)` → Q1.23. Latency 1 clock. All 29 tests pass.
`s_rounded` now has an initial value (silences a 0 ms metavalue warning).

### FPGA: `soft_start` — complete (#13)

Hides the power-up thump: mute 3 s, then ramp the gain 0 → 1.0 over
2,048 samples (42.7 ms, step 16), then run at 1.0.

- Standard effect interface; **contains a `gain_stage` instance**
  (`gain_stage0`) whose `gain` is driven by `s_gain` — first hierarchical
  design.
- State machine `t_state` (st_mute, st_ramp, st_run) in a clocked process,
  stepping only on `sample_in_valid`; counter `natural range 0 to
  g_mute_samples - 1`, count-to-limit pattern (limit − 1, then reset to 0).
- Ramp gain `to_signed(s_counter * 2 ** (15 - g_ramp_bits), 18)`; jumps to
  1.0 at the last ramp sample. Generics `g_mute_samples` (144000),
  `g_ramp_bits` (11).
- `sim/soft_start_tb.vhd` (mute 6, ramp bits 2) checks mute = 0, ramp
  monotonic/bounded/long enough, run = input, reset → mute again. Passes.
- Known, harmless quirks: output lags the gain by one sample (s_gain and
  the product register update on the same edge) so the ramp starts with two
  zeros; the last ramp step is 2 steps (jump to 1.0).
- Lessons on the way: state changes must sit inside the count-to-limit
  `if`; reset must be the outer `if` (last assignment wins); `signed *
  integer` doubles the width (use integer maths then `to_signed`, or
  `shift_left`).

### Python: hear-it pipeline — working (#14)

- Project venv `.venv` (gitignored); packages in `model/requirements.txt`
  (numpy, scipy, matplotlib, ruff). Other PC: create the venv once (commands
  in that file's header).
- `model/gain_stage_model.py` (user-written): `gain_stage` (one sample,
  bit-exact) and `gain_stage_array` (numpy, `np.clip`); agree on 10,000
  random samples.
- `model/run_gain_stage.py` (user-written): reads `sim/out/test_guitar.wav`,
  writes `gain_in.txt`, runs GHDL (`subprocess`, gain passed as
  `-gg_gain=`), compares VHDL output with the model (0 mismatches on
  240,000 samples), writes `sim/out/gain_out.wav`. One command:
  `.venv\Scripts\python model\run_gain_stage.py` (repo root). GAIN was left
  at 2**10 (1/32) while its comment says 2.0 — user to fix.
- Plumbing by Claude: `model/wav_io.py`, `model/make_test_signal.py`
  (synthetic plucked guitar, 5 s), `sim/gain_stage_file_tb.vhd`.
- Ruff lints/formats Python (`ruff.toml`, pre-commit hook): docstrings with
  Args/Returns and type hints required on every function.

**Next — the user picks one:**
1. Effect 2: hard/soft clip distortion (non-linear functions, lookup tables).
2. **I2S interface — groundwork done** in [i2s.md](i2s.md) (2026-11-04): one
   98.304 MHz clock domain, MCLK/SCLK/LRCK from a free-running counter,
   blocks i2s_clocks → i2s_rx → i2s_tx → top. Clock design answered:
   11-bit counter, MCLK/SCLK/LRCK = bits 2/4/10, strobes at 15/31/2047
   (port table in i2s.md §3).
   - 2026-11-05 (Vivado PC): **`i2s_clocks` done** (user-written; branch
     `i2s-clocks`). `sim/i2s_clocks_tb.vhd` passes in xsim: every clock
     checked against an integer model, strobe-before-edge, LRCK changes only
     where SCLK falls, exact periods, 64/64/1 strobes per frame, reset
     mid-frame; it catches mutated strobe values / clock bits. TB clock is
     10.172 ns (an even number of ps, so the half period is exact). Grammar
     learned: bit select `v(n)`, slices, `when … else`, `to_unsigned`, and
     that `(others => '1')` is an aggregate, not an index.
   - 2026-11-05: **`i2s_rx` done** (user-written; branch `i2s-rx`). Counts
     sclk rising edges k from frame_start (counter stops at 25, reset/power-up
     at 25 so a mid-frame reset waits for the next frame), shifts k = 1..24,
     outputs `s_shift(22 downto 0) & sdout` at k = 24. `sim/i2s_rx_tb.vhd`
     (i2s_clocks + CS5343 model: delay bit = NOT b23, padding 1010, right
     slot = complement) passes in xsim; catches the Q5 copy trap, reset-to-0
     and a late shift start. Lessons: signals update after the edge (read =
     old value); a default outside `rising_edge` runs on both clock edges
     (half-clock pulse); `natural range a to b` starts at a unless given
     `:=`; last assignment wins.
   - 2026-11-05: **`i2s_tx` done** (user-written; branch `i2s-tx`). Counts
     sclk falling edges m (frame_start = m 0, tested before sclk_fall since
     both are '1' there; sets s_m to 1), position = m mod 32: 0 load / delay
     bit, 1..24 send s_shift(23) and shift, else '0'. Double buffer: s_hold
     catches samples any time, s_frame <= s_hold at m 0 (s_shift loads from
     s_hold on that clock), right slot reloads from s_frame at m 32.
     `sim/i2s_tx_tb.vhd` (i2s_clocks + CS4344 model; samples fed at awkward
     points incl. the frame_start and m 32 clocks; sdin stable ±30 ns round
     sclk rising) passes in xsim; catches strobe order, s_m 0, Q5-style
     load from s_frame, no double buffer, 23 bits. Lessons: count if/end if
     from the outside when the compiler says "syntax error near X" (the bug
     is above X); mutually exclusive cases belong in one if/elsif/else (the
     two separate ifs at positions 0 and 1..24 still work; merging is the
     user's call) — merged into one if/elsif/else afterwards (at the user's request).
   - 2026-11-05: **loopback sim passes** (`sim/i2s_loopback_tb.vhd`):
     ADC model → i2s_rx → i2s_tx → DAC model, rx output wired straight into
     tx. 39 frames of edge cases + a sine: DAC left = right = the ADC sample
     from the frame before (latency exactly one frame, 20.8 µs). Catches a
     broken rx (no `& sdout`) and a broken tx (23 bits).
   - 2026-11-06 (Vivado PC): **top level done** (branch `i2s-top`, user
     wrote all the VHDL and Vivado config):
     - XDC: 11 ports — `clk100mhz` (E3, lowercase; master `create_clock`
       commented out, the IP constrains its input), `reset_btn` (BTN0 D9),
       `led_locked` (LD4 H5), JA renamed `da_mclk/da_lrck/da_sclk/da_sdin/
       ad_mclk/ad_lrck/ad_sclk/ad_sdout`; all other pins commented; CFGBVS /
       CONFIG_VOLTAGE 3.3 added.
     - Clocking Wizard `clk_wiz_audio` created by `create_project.tcl`
       (create_ip + CONFIG only): 100 MHz → 98.30508 MHz (VCO 725 MHz =
       ×7.25, /7.375), 11 ppm off. Script also sets tops `top` / `top_tb`.
       Run it with the full path: `& "C:\AMDDesignTools\2025.2\Vivado\bin\vivado.bat"
       -mode batch -source scripts/create_project.tcl` (Vivado not on PATH).
     - `rtl/top.vhd`: IP as a component (MMCM reset '0'), reset =
       `reset_btn or not locked` through a 2-FF synchroniser on s_clk
       (start '1'), i2s_clocks → rx → soft_start → tx, one set of I2S
       clocks to both Pmod rows; generics pass through to soft_start
       (defaults = hardware 3 s mute).
     - `sim/top_tb.vhd` (pins only: 100 MHz osc, ADC + DAC models, one
       button press) passes in Vivado with the real IP (~1.29 ms sim).
     - Implemented: **WNS +5.107 ns**, no critical warnings.
     - Lessons: XDC = only rename inside `get_ports { }`; a port has one
       direction (JA can't be one vector); IP needs a component; every
       signal exactly one driver; wire by where a signal comes from;
       generic map has no `;` before port map.
   - **Next: board test** when the Pmod I2S2 arrives (JA, JP1 = SLV): PC
     audio → LINE IN, LINE OUT → USB adapter mic in; expect 3 s silence
     then pass-through; BTN0 = silence then fade-in. For the mic input the
     level must be cut ~30 dB (÷32) — see the bench-kit note.

Run (repo root, PowerShell), e.g.:

    ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/gain_stage.vhd rtl/soft_start.vhd sim/soft_start_tb.vhd
    ghdl -r --std=08 --workdir=$env:TEMP soft_start_tb

On the Vivado PC: re-run `scripts/create_project.tcl` after pulling (new files).

### Preamp (docs/preamp.md)

Designed except the op-amp: gain stage (Rg 10k, Rf 4.7k + 50k trim,
G 1.47–6.47), coupling caps, Vbias (100k/100k + 10 µF, buffered by the spare
op-amp half), supply input (1N5817, 100 Ω + 470 µF, 100 nF decoupling).
**Open:** fill the op-amp comparison table and choose a part.

### Hardware

Pmod I2S2 to be bought. Guitar peak level not measured yet (scope, ×10 probe).

## How the user learns best

- **Clear before clever (2026-12-31).** Code may be longer and wordier if
  that makes it easier to understand: one step per line, named signals and
  constants, plain `if`s. Don't suggest shorter forms just to save lines.
- **The VHDL is what they want to write (2026-12-29).** They are less
  interested in the Python: Claude writes it, the DSP parts too, and
  explains what was done. The VHDL stays theirs, step by step.
- Short steps, one question at a time; check understanding before moving on.
- Recurring slips: off-by-one in bit ranges (N bits = `N-1 downto 0`) and
  in counts (N bits hold up to 2^N − 1; count 0..N−1 for N items), unit
  prefixes (k/µ/n — use "kΩ × µF = ms"), series vs parallel resistance.
  Worked small examples (Q1.3, 8-bit) help more than formulas.
- When stuck after a couple of tries, give a fill-in-the-blanks skeleton.
- Say which part of an example to copy: "the same conversion as this line"
  got the whole line copied, table lookup included (2026-12-24).
- Wiring a chain (2026-12-28): two similar names (`s_notch_sample`,
  `s_notched_sample`) got swapped between neighbouring port maps. Give new
  signals clearly different names; check that each block's input is the
  output of the block before it, and that each signal has one driver.
- Range slips again in hum_notch (2026-12-27): top bit = bottom + bits - 1
  (check: top - bottom + 1 = bits). Decimal worked examples cleared up which
  shift lines up the binary points.
- Mix-ups in the attack register (2026-12-24): a setting's default vs its
  lower limit, and the 16-bit register vs the narrower output port.

## Done

- 2026-10-29: project setup, spec, fixed-point lesson, preamp design (#1–#5).
- 2026-10-30: Vivado project script (#7).
- 2026-11-01: VS Code set up (VHDL LS, VHDLwhiz, EditorConfig); gain_stage v1
  + testbench (#8); saturation tests; v2 saturation done (#10).
- 2026-11-02: gain_stage v3 rounding (#11); gain stage complete.
  soft_start designed (states, numbers, option B); entity written.
- 2026-11-03: soft_start complete (state machine, ramp, gain_stage instance) + testbench (#13).
- 2026-11-04: Python venv, gain stage model, hear-it pipeline (0 mismatches), Ruff (#14).
