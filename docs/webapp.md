# Web app for the pedal settings (spec; version 1 done 2026-12-11)

A page in the browser to set the effects over the UART, instead of typing
`fx.py` commands. Started 2026-12-06 (branch `webapp-spec`). The idea is in
[progress.md](progress.md) (Later list, "Web app for the settings").

Questions are marked **Q** with a `?` for the answer, as in
[spec.md](spec.md). Answer them before any code is written.

**Status 2026-12-06 (phone session):** all questions decided except
**Q3.2** (open the COM port once, keep it open) and **Q7.1** (first
tests), left for the laptop with the code open. Q5.1 (security on the
home network) decided 2026-12-06.

## 1. Goals

- Change every setting that `fx.py` can (registers 0x00 .. 0x0D) from
  sliders, switches and number boxes, in real units (Hz, ms, 0 .. 1.0).
- Show what the pedal is doing now (the `status` view: the live register
  0x10, the version), refreshed without a page reload.
- Learning goals (new ideas): HTTP and REST, JSON, async Python, pydantic
  validation, a small HTML / JavaScript front end, later WebSockets.

Q1.1 Anything else it must do on day one? (Presets? A "bypass all"
button? Hand back to the switches?) **Decided 2026-12-06:** version 1 =
everything `fx.py` can do, plus the PC / Switches toggle (Q6.4).
Presets and saving them: later (section 9).

Q1.2 Which browser / device will you use it from: the PC that has the
board's USB cable, or also your phone over the home Wi-Fi? (This decides
section 5.) **Decided 2026-12-06: localhost (`127.0.0.1`) for now;
across the home network later** (phone on the Wi-Fi). Moving is a
one-line change (listen on `0.0.0.0`), but Q5.1 must be answered first.

## 2. Already decided (progress.md, 2026-12-04)

- **Backend: FastAPI** (Python), importing `model/fx.py` as a library:
  `REGISTERS`, `to_raw` / `from_raw`, `write_reg` / `read_reg`. No register
  table or conversion is written twice.
- **One process owns the COM port.** While the server runs, the `fx.py`
  command line and `record_effects.py` can't use the board.
- **`--fake`** (`fake_fpga`) so the whole app is built and tested without
  the board.
- **Frontend:** a static HTML / JavaScript page served by FastAPI.
- **Later:** a WebSocket that pushes the live state when the switches move.

## 3. Pieces (block diagram)

```
browser (HTML + JS)  --HTTP/JSON-->  FastAPI server  --fx.py-->  COM port  -->  Arty
                                         |
                                     --fake: fake_fpga
```

Q3.1 Where do the files go? Suggestion: `webapp/` at the repo root
(`server.py`, `static/index.html`, `static/app.js`), its packages added to
`model/requirements.txt`. Or keep it under `model/`? **Decided
2026-12-06: `webapp/`** (`server.py`, `static/index.html`,
`static/app.js`), apart from the DSP models; FastAPI and its server go in
`model/requirements.txt`, so there is still one install step.

Q3.2 `fx.py` holds the port inside `main()` today. What does the server
need from it to open the port once at start-up and keep it open? (Hint:
look at what `write_reg` takes as its first argument.) ?

Requirement (2026-12-06): **portable between laptops.** The board may be
plugged into different PCs, so nothing PC-specific is hard-coded: the
COM port differs per PC (COM5, COM15 seen so far). Proposal for Q3.2:
find the Arty by its USB IDs (the FTDI chip: `pyserial`'s
`serial.tools.list_ports` lists each port's VID / PID / description),
with `--port` to override; if nothing is found, a 503 that lists the
ports it did see. The same finder could replace `fx.py`'s `COM5`
default. Paths relative to the repo; one install step from
`requirements.txt`. All the PCs are **Windows** (confirmed 2026-12-06).
**First task on the PC:** with the Arty plugged in, run
`.venv\Scripts\python -m serial.tools.list_ports -v` and find its VID /
PID in the output. **Done 2026-12-11:** the Arty is **0403:6010** (FTDI
FT2232; only its UART half is a COM port). `fx.open_port(name)` opens the
port named by `--port`, or else the one port with those IDs; none or
several stop with the ports listed (a start-up error, not a 503: the
server opens the port once, before it serves anything). fx.py, the server
and `record_effects.py` all use it, so `--port` is optional everywhere.
Tests: no Arty, another FTDI chip, two Artys, one Arty among other ports.

## 4. API (first draft, to be agreed)

| Method | Path | Body | Reply |
|--------|------|------|-------|
| GET | `/api/status` | — | every register, in units, + live bits decoded |
| GET | `/api/registers` | — | the register list: name, address, format, read-only? (so the page builds itself) |
| GET | `/api/registers/{name}` | — | one register, in units |
| PUT | `/api/registers/{name}` | `{"value": "400"}` | the value read back, or fx.py's error message |

Q4.1 REST style: `POST /api/write` with the name in the body, or
`PUT /api/registers/delay_time` with the value? **Decided 2026-12-06:
`PUT /api/registers/{name}`** with `{"value": "400"}`. One address per
register: `GET` on the same path reads it, `PUT` sets it. PUT means "set
this to this value" (sending it twice gives the same result), which is
what a register write is. The standard REST pattern; reads well later.

Q4.2 Errors: which HTTP status for "value out of range" (fx.py raises),
"unknown register" (NAK), and "board didn't answer" (3 tries, no reply)?
**Decided 2026-12-06:**

| Status | When | Who sends it |
|--------|------|--------------|
| 200 OK | it worked | our code |
| 400 Bad Request | value refused by fx.py's conversion (out of range, not a number) | our code |
| 403 Forbidden | the request came from another site's page (its `Origin` isn't this server's own address; since 2026-12-31) | our code |
| 404 Not Found | register name not in `REGISTERS` (checked before the board) | our code |
| 405 Method Not Allowed | PUT on a read-only register (`live`, `version`): it exists, but can't be written (checked before the board) | our code |
| 422 Unprocessable Content | body has the wrong shape (`{"valu": 400}`) | FastAPI, by itself |
| 503 Service Unavailable | board didn't answer after fx.py's 3 tries, or COM port not open | our code |

4xx = the caller asked for something wrong; 5xx = the server's side failed
(retry later may work). **Error replies are verbose** (user's wish): the
body says what was asked, what went wrong, and what to do, e.g.

```json
{"detail": {
    "register": "delay_feedback",
    "value": "1.0",
    "error": "feedback must be below 1.0 (it would never die away)",
    "hint": "try 0.0 .. 0.99"}}
```

`error` is fx.py's own message (not reworded), so the command line and the
page say the same thing. FastAPI's `HTTPException(status_code, detail=...)`
gives the `{"detail": ...}` wrapper.

Mapping from fx.py: conversions `raise ValueError` → 400; `send_command`
`raise RuntimeError` (no reply) → 503. **Catch:** a NAK is also a
`RuntimeError`, so a PUT to `version` would come back as 503 "board
unavailable", which is wrong. Fix: the server checks read-only itself,
before the board, and answers 405. `REGISTERS` only says read-only in a
comment today, so it needs a read-only flag (a small fx.py change, step 2
of section 8). **Agreed 2026-12-06: the flag lives in fx.py** (one place;
the `fx.py write` command line can refuse `write version` itself too,
instead of getting a NAK from the board). Shape: a small **dataclass**
`Register(addr, fmt, read_only)` instead of the tuple, so code reads
`reg.read_only`, not `reg[2]` (user's rule: easier to understand and
harder to get wrong beats shorter). **Decided 2026-12-06:** the unit and
decimal places belong to the **format**, not the register: a second small
table (e.g. "rate" = Hz, 2 places), so `tremolo_rate` and `mod_rate` can't
drift apart; a `Register` just names its format. Both as
`@dataclass(frozen=True)`; `read_only: bool = False` so only `live` and
`version` mention it. Places that unpack or index the old tuples (each
fails loudly once REGISTERS holds dataclasses): fx.py 5, server.py 6,
conftest.py 3. A NAK that still reaches the board after the read-only check
really is a bug (fx.py and ctrl_regs disagree).

**What server.py / conftest.py now expect from fx.py** (branch
`webapp-dataclass`, Claude's half done 2026-12-06; the user writes fx.py
on the same branch, and the tests go green when both halves are there):
- `REGISTERS[name].addr`, `.fmt`, `.read_only` (only `live` and
  `version` are read-only);
- `LIVE_BITS`, `SETTINGS`, `CONTROL_BITS`, with the same names and
  contents as the copies that were in server.py at commit `db13cff`
  (pasted in the task sheet), and used by fx.py's `show_status` too;
- the format table (unit, decimals) isn't used by the server yet: its
  names are the user's choice, the server follows.

**The step-by-step task sheet for the laptop:**
[fx_dataclass_task.md](fx_dataclass_task.md) (order, exact names, the
three tables, commands, expected test counts, the xfail, merging).

Q4.3 After a write, read the register back and return it? (The board
rounds: 8 Hz reads back as 7.9994 Hz, so the slider should show the real
value.) **Decided 2026-12-06: yes, read back, and the server rounds it**
to a sensible number of places for its format (8 Hz, not 7.9994 Hz: the
difference can't be heard). Rounding lives in one place on the server,
not in the JavaScript. A reply carries the value as a number, its unit,
and the raw register for debugging, e.g.

```json
{"register": "tremolo_rate", "value": 8.0, "unit": "Hz", "raw": 1789}
```

(Raw value illustrative.) **Done 2026-12-07 (fx.py, branch
`webapp-dataclass`):** one table of formats shared by `from_raw` and the
server, so the two can't drift apart. `fx.FORMATS` maps each format name
to `fx.Format(unit, decimals)` (rate 2 places, delay 1, mod_ms 2, depth /
mix / feedback 2, gains and threshold 4); `fx.raw_to_number(fmt, raw)`
gives the unrounded number (the scaling alone). `from_raw` is built from
the two, so the command line now prints `"8.00 Hz"`. The server's reply:
`round(raw_to_number(...), FORMATS[fmt].decimals)` and `FORMATS[fmt].unit`.

Q4.4 The `control` register is bits. Send the whole 16-bit value, or one
endpoint per effect (on / off) that does the read-modify-write on the
server? Who should own that read-modify-write, and why? **Decided
2026-12-06: the server**, so there is one source of truth (the board,
read fresh by the server). The page says "tremolo on"; the server reads
`control`, sets bit 2, writes it back, and returns the new value. Two
tabs doing it at once could each read the old value and the second write
undo the first, so the read-modify-write must not be interrupted: see
Q5.2 (a lock round the COM port). Endpoint shape: decide when coding
(e.g. `PUT /api/effects/tremolo` with `{"on": true}`).

## 5. Safety and access

- Serve on `127.0.0.1` only, no login, for the first version (Q1.2).
- Planned: the home network later (Q1.2), so Q5.1 is a real question.

Q5.1 If the answer to Q1.2 is "the phone too", it has to listen on the
home network (`0.0.0.0`). What could anyone on that network then do? Is
that acceptable at home, or add a simple token? ? **Decided 2026-12-06:**
the server is a front door into the PC, but a narrow one: it only answers
our endpoints and serves `webapp/static/`. Worst case through the door: the
pedal's settings change; the bigger risk is a bug in the server or its
libraries widening the door, so don't open doors that aren't needed.
- **Localhost stays the default.** The home network only with a deliberate
  `--lan` flag at start-up (never open by accident).
- **With `--lan`, a token is required:** the server prints a random token
  at start-up; the page asks for it once and sends it with every request
  (a header); anything without it gets **401 Unauthorized**. Keep it in
  the browser's `sessionStorage` (forgotten when the tab closes), not
  `localStorage` (stays for anyone who later uses that browser).
- **Windows firewall prompt: Private networks only**, never Public.
- **Never port-forward** on the router: not on the internet, ever.
- **Even on localhost:** only answer requests addressed to `127.0.0.1` /
  `localhost` (and the PC's own address with `--lan`): FastAPI's
  `TrustedHostMiddleware`, one line. A web page you visit in the same
  browser could otherwise try to reach the server (DNS rebinding).
- Tests to add with it: 401 without / with a wrong token, 200 with it;
  a request with a foreign `Host` header refused.
- **Built 2026-12-15 (Claude, branch `webapp-lan`):** `server.py --lan`
  listens on `0.0.0.0`, adds the PC's addresses and name (`<name>.local`)
  to the allowed hosts, makes a 10-character token (new every start) and
  prints the addresses and a QR code of `http://<PC>:8000/#token=...`
  (the iPhone camera opens it). One middleware, `check_request`, does both
  checks for every request: Host (400, all the time), Origin (403, all
  the time, added 2026-12-31: not another site's page) then the token
  (`Authorization: Bearer`, 401, with `--lan` only; the page and
  `/static/` go without it). The page takes the token from the address's
  `#` part into `sessionStorage`, asks for it on a 401, and gives every
  request a 5 s timeout. Tests: `webapp/test_lan.py`. Walk-through:
  [learning/02_webapp_on_the_phone.md](learning/02_webapp_on_the_phone.md).
  **Review 2026-12-15 (an agent), all fixed:** addresses sorted home
  ranges first (a VPN's route address no longer goes in the QR code),
  169.254.x.x left out; request log off with `--lan` (it scrolled the
  token away); `qrcode` imported at the top; the QR drawn into text then
  printed whole; the timeout an `AbortController` (all Safaris), and a
  timed-out change says it may still have been done; "bearer" in any case;
  `/docs` needs the token with `--lan` (noted); tests for `open_to_lan`,
  methods, path tricks, address order. 143 tests on the fake.

Q5.2 Two browser tabs move the same slider at once: what happens? Does the
server need a lock round the COM port? (Hint: FastAPI can run requests
concurrently; the UART protocol is one command at a time.) **Decided
2026-12-06: yes, one lock, and every board access goes through it**
(single reads and writes too, not only the `control` read-modify-write),
so nobody has to remember which calls need it. Like the FPGA side: one
UART pipeline, one command at a time. Python: `with port_lock:` round
the calls; the lock is released at the end of the block even on an
error. A lock queues requests in order; it does not drop any (see
Q6.2 for skipping the in-between slider values).

## 6. The page

Q6.1 Layout: one card per effect (on/off switch + its sliders), in signal
order (distortion, tremolo, tone, chorus, delay, output gain)? **Decided
2026-12-06: yes**, one card per effect in signal order, each with its
on/off switch and its sliders.

Q6.2 Sliders send on every move or only on release? (A slider can fire
dozens of events a second; each write is 3 bytes + reply, ~0.5 ms of UART
time, plus up to 100 ms on a retry.) **Decided 2026-12-06: on every move
(the `input` event)**, so a sweep is heard while dragging, like a pedal
knob. ~30 writes/s is ~3 % of the UART; the lock queues them in order.
Fallback if it misbehaves: the `change` event (sends on release only), a
one-word swap. Watch for: read-back replies arriving while still
dragging and pulling the slider back (see Q6.5).

Q6.3 How often should the page poll `/api/status` before the WebSocket
exists? **Decided 2026-12-06: once a second.** Cheap (one status read
per second on the UART) and quick enough to see a flipped switch. The
WebSocket can replace it later.

Q6.4 PC control (control bit 7): when you touch a setting, should the app
turn on PC control by itself, or show a clear "PC / switches" toggle?
**Decided 2026-12-06: a clear "PC / Switches" toggle** at the top of the
page. **Changed 2026-12-15: the server turns PC control on as it starts**
(only bit 7; the effect bits stay, all off after a reset), so the page's
switches work at once, from the phone too. `--switches` leaves the
board's switches in charge. The toggle stays; touching a setting still
never takes control.

Q6.5 With `input`, each PUT reply carries the read-back value (Q4.3).
If the page moves the slider to each reply, an older reply can arrive
while the hand is still dragging and pull the knob backwards. Show the
read-back in a label next to the slider instead, and only move the
slider itself from `/api/status`? **Decided 2026-12-06: yes.** A PUT
reply only updates the label beside its slider ("8.00 Hz"); the sliders
themselves move only from the status refresh (e.g. a change made from the
command line).

**Side bar (user's request, 2027-01-01).** Every card by name, in the page's
order, with a light and "on" / "off"; a click scrolls to the card and puts the
keyboard's place on its title. The light follows the live bits, so it shows
what is really running (the board's switches too), not what the page asked
for. "?" when the connection is lost. The output has no light: always in the
chain. Under 600 px wide (a phone) it is one row along the top that slides
sideways. "Top" comes first (2027-01-02, user's request): back to PC control
and the presets. Code: `buildSideBar` in `app.js`, `.side-bar` in `index.html`.

**Setting names (user's request, 2027-01-01).** On its own card a setting
drops the effect's name: "Mix", not "reverb mix" (`shortName` in `app.js`).
The "Last change" line, errors and screen readers keep the full name.

## 7. Testing

- The fake FPGA makes the server testable with no board.

Q7.1 FastAPI has a test client (`TestClient`) that calls the API without a
browser. Which three tests would you write first? ? **Done 2026-12-06 (Claude, while
the user was away from the laptop):** `webapp/test_server.py`, pytest +
TestClient + a fresh `FakeFpga` per test: 17 tests (register list, one
read, 404 before the board, lost reply retried, 503 for no port / silent
board / pulled cable, status defaults, status takes the lock once, control
bits: PC on, one bit changes and the others stay, delay only under PC
control, 404 unknown bit, 422 bad bodies) and one **expected failure**:
the late-reply bug in `fx.send_command`. It is marked
`xfail(strict=True)`: after the fix (clear the receive buffer; `FakeFpga`
needs a matching `reset_input_buffer`) pytest reports XPASS as a failure,
the reminder to delete the marker. Run: `.venv\Scripts\python -m pytest
webapp -v`.

**Keeping the fake honest (2026-12-06).** The tests only prove the server
agrees with `fake_fpga.py`; a change to `ctrl_regs` not copied into the
fake would pass every test. Two guards:
- `fx.EXPECTED_VERSION` (10 since the sample capture): the ctrl_regs version fx.py is written for.
  The server checks the board's register 0x7F at start-up and prints a
  loud warning if they differ; `/api/status` returns `version_ok` and the
  page shows the warning. `test_version_matches_fx` fails on the fake if
  the constant is bumped and the fake isn't, and on the board if the flash
  holds an older bitstream. **Bump `EXPECTED_VERSION` with every
  ctrl_regs version.**
- `pytest webapp -v --board COM15` runs the same tests on the real Arty
  (`webapp/conftest.py`). Tests that look inside the fake are skipped;
  the control register is saved, cleared and put back around each test.
  Run it on the Vivado PC after each new bitstream, like `top_tb`.

**Test review 2026-12-06** (mutation testing: 16 of 24 small server bugs
were missed), fixed by Claude: the PUT read-back (fake `ignore_next_write`),
set-not-toggle, the version guard and start-up warning, every control bit
against uart.md's own table (not the server's), status settings order and
live / control bits, a NAK halfway through a PUT (fake `nak_next_write`),
the page and static files, a real lock count (`CountingLock`), the strict
xfail now `raises=AssertionError` and uses `inject_late_reply`. Board mode
saves every writable register, fails a test that changed a setting other
than control, writes them all back (printing them if that fails), and
stops with one clear message for a wrong COM port. Now **36 passed + 1
xfail** on the fake; **27 passed, 10 skipped** with `--board` (simulated).
Spot-checked: toggle, no read-back, `version_ok` always true, lock
removed, a stray write to 0x01 on the board: all caught.

## 8. Order of work (proposal)

1. Answer the questions above; freeze the API table.
2. `fx.py` refactor if Q3.2 needs one (small, so `main()` and the server
   share the same functions).
3. Server with `/api/registers` and `/api/status` on `--fake`; try it in
   the browser and in FastAPI's `/docs` page.
   **Started 2026-12-06 (Claude, branch `webapp-spec`):** `webapp/server.py`
   (GET `/api/registers`, `/api/registers/{name}`, `/api/status`, the
   port lock, 404 / 503 verbose errors, `--fake` / `--port`, localhost);
   `webapp/static/index.html` + `app.js` (read-only cards, 1 s refresh);
   Pico CSS 2.1.1 (MIT) copied into `webapp/static/` so it works offline.
   Values are still fx.py's text; numbers + units come with Q4.3's format
   table (now in fx.py: `FORMATS`, `raw_to_number`, 2026-12-07).
   **Code review 2026-12-06** (a review agent): fixed by Claude in the
   server / page: a pulled cable (pyserial `SerialException`) now gives a
   verbose 503, not a bare 500; `/api/status` holds the lock once for all
   15 reads (one snapshot); the page tells "server down", "reply not JSON"
   and "server error" apart and shows "?" after an error; the next refresh
   starts only after the last one finished (`setTimeout`, not
   `setInterval`); cards built with `textContent` (no `innerHTML`); element
   ids prefixed (`page-`, `live-`, `setting-`); a comment on why the
   endpoints are plain `def`. **For the user, in fx.py (with the
   `Register` dataclass):**
   **All done 2026-12-07 on `webapp-dataclass`** (see progress.md), plus a
   review pass: a pulled cable now gives `error:` in fx.py too, and the
   self-test checks every format has a `FORMATS` entry.
   - `send_command`: clear the receive buffer before each command
     (`port.reset_input_buffer()`, and the same method on `FakeFpga`). A
     reply that arrives after the 0.1 s timeout otherwise stays in the
     buffer and every later read gets the answer before its own, until a
     restart. Harmless in the one-shot command line, real in a server that
     runs for hours. (Reproduced with the fake FPGA.)
   - Move `LIVE_BITS` and `SETTINGS` into fx.py and use them in
     `show_status` too (now on branch `webapp-dataclass`: server.py already
     uses `fx.LIVE_BITS` etc.; see [fx_dataclass_task.md](fx_dataclass_task.md)).
   **Switches added 2026-12-06 (Claude):** `PUT /api/control/{bit}` with
   `{"on": true}` (bits: distortion, soft_clip, tremolo, tone, delay,
   mod_delay, pc_control), the read-modify-write in one locked block on
   the server (Q4.4), read back after the write; 404 for an unknown bit,
   422 from FastAPI for a bad body. `/api/status` now also returns
   `control` (what the PC asks for) next to `live` (what really runs).
   Page: a PC control switch at the top (Q6.4) and one switch per effect
   card (+ soft clip), greyed out under Switches control. `board()` is
   now the one place that opens the lock and turns failures into 503s.
   Tested with the fake FPGA (TestClient, and the page in jsdom).
   `CONTROL_BITS` is a third table to move into fx.py (same task sheet).
   **Second review 2026-12-06** (no high findings), fixed by Claude: switch
   results on their own line (`page-action`) so the refresh doesn't wipe an
   error; a "clipping: soft / hard" line from the live register (under
   Switches control the board's switch decides); one `askServer` helper so
   every request reports errors the same three ways; `StrictBool` (only a
   real JSON true / false, else 422); a hint next to the PC toggle. Accepted
   for now: no fetch timeout; switches keep their last positions after an
   error.
4. `PUT /api/registers/{name}` + errors + tests.
5. The page: one effect card first (tremolo), then the rest.
   **4 and 5 done 2026-12-07 (Claude):** `PUT /api/registers/{name}` with
   `{"value": "8"}` (text or a JSON number; true / null → 422): 404, 405
   (read-only, `Allow: GET`), 400 (fx.py's own message + the slider
   range), all before the board; write + read-back in one lock; reply
   `{register, value, unit, text, raw}`. `/api/status` and
   `GET /api/registers/{name}` carry the same `value` / `unit` / `text` /
   `raw`. `/api/registers` gives each setting's `unit` and `slider`
   (`server.SLIDERS`: min / max / step per setting, page-only; a test
   checks fx.py accepts both ends). The page: each setting has a slider
   (sends on `input`), a number box (sends on Enter / leaving it) and the
   read-back label (Q6.5); one PUT per setting at a time, only the newest
   waiting value goes next; the status refresh doesn't move a slider or
   box being used. Tests: 77 (marker `writes_settings` lets the board
   run keep a test's setting changes; they are still put back).
   **Code review 2026-12-07, all fixed:** a status asked for before a
   setting's last PUT reply is ignored for that setting (it could hold the
   value from before the write and snap the slider back); `fx.to_raw`
   refuses `inf` / `nan` / `1e400` with a ValueError (round(inf) raised
   OverflowError: a 500 on the server, a traceback in fx.py); a JSON
   `132.0` counts as 132 for control; control's 400 hint says what it
   takes; one page-wide pointerup listener.
6. On the board. **Done 2026-12-11 (Claude, this PC, reverb build in
   flash):** main merged in (the reverb: its three rows as `Register`,
   `reverb_on` live bit 11, `reverb` control bit 6, three sliders,
   `EXPECTED_VERSION = 5`, a Reverb card after Delay). Fake: 86 tests
   pass. Board: `pytest webapp -q --board COM15` 54 passed, 28 skipped
   (the ones that look inside the fake), control put back to 0. In the
   browser on the board: version 5, every card shows the board's values,
   PC control + the reverb switch -> "running: on" from the live bit,
   feedback 0.9 written and read back (raw 29491), 0.99 refused with
   fx.py's message, all put back. Q3.2 done (above).
   **Review fixes (2026-12-11, an agent's review of PR #55):**
   - An older bitstream (v4, no reverb registers) made `/api/status` a
     503 on the first NAK, so the page's version warning never showed.
     Now the settings are read as optional: one the board NAKs is `null`,
     the page shows it as "not on this board" and greys it out, and the
     warning appears. A NAK (`fx.NakError`) gets its own 503 hint ("the
     board answered but doesn't have this register").
   - `feedback` shows 3 places: with 2, 0.995 and above read "1.00",
     the never-fading value fx.py refuses.
   - `open_port` no longer trusts the USB IDs alone (the Nexys A7 has the
     same FT2232; on Linux both halves are ports): it asks each candidate
     for its version and keeps the one that answers.
   - The page ends a slider drag on `pointercancel` / `lostpointercapture`
     too (a touch screen turning the drag into a scroll).
   - `record_effects.py` tries every put-back write even if one fails,
     then lists the failures.
   Fake: 91 tests; board: 61 passed, 30 skipped.
7. Later: WebSocket for live state, presets (presets: done 2026-12-15, section 10).

## 9. Later

- **Presets** (decided 2026-12-06: not in version 1): save the current
  settings under a name ("Shimmer") and load them again. Needs a file on
  the server (e.g. JSON) to keep them between runs. **Done 2026-12-15:
  section 10.**
- **WebSocket** for the live state, replacing the 1 s status poll (Q6.3). **Started
  2026-12-15: section 11.** Done 2026-12-15.
- ~~**Home network** (Q1.2), after Q5.1.~~ Done 2026-12-15: `--lan` (section 5).

## 10. Presets (version 2, started 2026-12-15, branch `webapp-presets`)

A preset is a named sound: which effects are on and their settings,
saved on the server and loaded again with one press, the way a gigging
player switches from "Clean verse" to "Lead" between songs. Built from
`main` (ctrl_regs v5); the noise gate (v6, `effect-noise-gate`) joins
when both are merged, which should need no preset code: everything below
works from `fx.SETTINGS` and `fx.CONTROL_BITS`, not a list of its own.

Questions as before: **Q** with a `?`, a proposal after each. **All
decided 2026-12-15** (all as proposed except Q10.4: the file goes in git,
no built-ins).

**What a preset holds**

Q10.1 Which settings go in a preset? Proposal: **the effect switches
(control bits 0 .. 6, and 8 later) and every effect setting, but not
`out_gain` and not PC control.** `out_gain` is about what the output is
plugged into (the PC's mic input, an amp), not the sound, so changing
presets shouldn't change it; PC control must be on for a preset to mean
anything, so loading one turns it on. **Decided 2026-12-15: as proposed.**

Q10.2 Saved in units or raw registers? Proposal: **units, as fx.py's
text takes them** (`{"delay_time": "250", "reverb_mix": "0.25", ...}`,
`to_raw` converts on loading). Readable and hand-editable, and it
survives a register format change (the delay register moving from
samples to something else wouldn't break old presets). Raw values are
exact but meaningless to read. **Decided 2026-12-15: units.**

Q10.3 A preset saved before a setting existed (e.g. no gate settings):
leave that setting as it is on the board, or set the reset default?
Proposal: **leave it**, and say so in the reply ("not in this preset:
gate_threshold, gate_fade"). A setting the preset has but the board
doesn't (an older bitstream): skip it, and say so too. **Decided 2026-12-15: leave it,
and list both kinds in the reply.**

**Where they live**

Q10.4 One JSON file on the server: where, and in git or not? Proposal:
**`webapp/presets.json`, ignored by git** (your sounds, not the code's),
plus a few **built-in presets in the code** that can't be deleted or
overwritten (e.g. "Clean", "Crunch", "Hall", from record_effects.py's
list), so a fresh checkout isn't empty. **Decided 2026-12-15: `webapp/presets.json`
committed to git**, so presets travel between the two PCs with `git
pull` (a save is then a change to commit). No built-ins in the code: a
few starter presets go in the committed file instead (from
record_effects.py's list), and every preset can be changed or deleted.

Q10.5 Writing the file safely: a crash halfway through a write must not
lose every preset. Proposal: write a new file next to it, then rename it
over the old one (a rename is all or nothing). **Decided 2026-12-15: as proposed**
(`os.replace`).

**Loading**

Q10.6 Loading writes ~20 registers (about 20 ms over the UART). In what
order, so you don't hear a half-changed sound? Proposal: **the settings
first, the control register (which effects are on) last**, all in one
locked block so the page's status poll can't read halfway. Clicks while
a setting jumps (a delay time changing under a running echo) are left
for the board to show; the switches already click today. **Decided 2026-12-15: as
proposed.**

Q10.7 After loading, read every register back and reply with what the
board really holds (Q4.3, as every PUT does)? Proposal: **yes**, the
same shape as `/api/status`, so the page just redraws. **Decided 2026-12-15:
yes.**

**API** (first draft, after Q10.1 .. Q10.7)

```
GET    /api/presets               names, in the file's order
GET    /api/presets/{name}        one preset's contents
PUT    /api/presets/{name}        save what the board holds now under this name
POST   /api/presets/{name}/load   write it to the board, reply with the status
DELETE /api/presets/{name}        delete one
```

Q10.8 Saving: from what the board holds (read it all back) or from what
the page sends? Proposal: **from the board**, so a preset is always
something you heard. **Decided 2026-12-15: from the board.**

Q10.9 Names: which characters, how long, case? Proposal: **1 .. 30
characters, letters, digits, space, `-` and `_`**, kept as typed, but
"Hall" and "hall" count as the same name (no two presets that look
alike). Saving over an existing name: the page asks first. **Decided 2026-12-15: as
proposed.**

**The page**

Q10.10 Where on the page? Proposal: **a "Presets" bar under the PC
control switch:** a drop-down of names, **Load**, **Save as...** (asks
for a name), **Delete** (asks to be sure; greyed out for built-ins). The
loaded preset's name is shown until a setting is changed by hand, then
"(changed)". **Decided 2026-12-15: as proposed.**

**Default (added 2026-12-29, user's request)**

The drop-down's first entry, "Default (power-on)": **Load** puts
every setting back to its power-on value and turns every effect off, with
PC control left on. Unlike a preset it resets `out_gain` too.

```
POST   /api/defaults              every setting to its default, reply with the status
```

- Built in, not in `presets.json`: Delete is greyed out for it, and no
  preset can have its name (Q10.9 allows no brackets).
- The values are `fx.DEFAULTS`, a copy of top's generics:
  `test_defaults_match_top` reads `rtl/top.vhd` and fails if they differ.
  A bitstream built before a default changed still powers up with the old
  one. On the board 2026-12-29: all 22 power-on settings equal them.

**Built 2026-12-15 (Claude, branch `webapp-presets`)**

- `server.py`: the five endpoints above. `PRESET_BITS` / `PRESET_SETTINGS`
  come from `fx.CONTROL_BITS` / `fx.SETTINGS` (less `pc_control` and
  `out_gain`), so a new effect's settings join presets with no change here.
  Values are saved with the page's decimal places, or more if those
  don't give the same register back (`setting_text`: a delay of 8
  samples is 0.1667 ms, and "0.2" would load as 10), so a preset loads
  exactly what was saved. Names are matched with `casefold()`.
- `webapp/presets.json` (in git): 11 starter presets from
  record_effects.py's list (Clean, Hard clip, Soft clip, Tremolo,
  Flanger, Chorus, Delay, Small room, Hall, Delay hall, Crunch chorus
  delay), made by saving each sound from the fake through the server
  itself, so every value is one fx.py accepts. **After a save or delete
  on the page, commit `webapp/presets.json`** (git sees the change).
- The page: the bar under PC control (drop-down + Load; Save as… and
  Delete), the browser's own `prompt` / `confirm` boxes for the name and
  "are you sure". The line under it: "Preset: Hall", "(changed)" after
  any switch or setting is moved by hand.
- `test_presets.py`: 28 tests (174 in all, fake): saving from the board,
  what is in a preset, case-blind names, good / bad names, 404s, a broken
  file (500 naming `git checkout`), the round trip, exact values, out_gain
  untouched, settings before control, a bad value changing nothing,
  Q10.3's two lists (a register deleted from the fake stands in for an
  older bitstream), delete, and every committed preset loading. Each
  test has its own presets file in `tmp_path`; the committed file is
  only read. Mutations: case-sensitive names, out_gain in presets and
  plain rounding are all caught.
- Tried in the browser with the fake (a scratch copy of the file):
  load "Delay hall", change the delay (-> "(changed)"), save as "delay
  HALL" (asked to replace "Delay hall"; replaced in its place), delete
  it, a bad name ("Lead!": the 400 is shown). **Tried by the user on the
  iPhone 2026-12-15** (`--fake --lan`): presets load and save, with
  Safari's own name and "are you sure" boxes.

**Groups (2027-01-01, user's request, branch `style-presets`)**

Nine presets by style, named for the sound and not the genre (one genre uses
several sounds), under headings in the drop-down: Clean, Crunch, Heavy, Space.
Three optional extras per preset in `presets.json`, which `GET /api/presets`
now gives with each name:

- `group`: its heading. Without one: "Other presets", at the end.
- `about`: who uses it, e.g. "jazz".
- `untested`: true until it has been tried with a guitar. The list shows
  "(untested)". **Saving over the preset clears it** and keeps the group.

They don't hold the hum notch (for the room, not the sound): it is left as it
is. Saving from the page does store it, as for every preset.

**Save as...** opens a small form (`openSaveForm` in `app.js`): the name, and
the group to put the preset in, which can be one in use, none, or a new one.
It starts with the loaded preset's name and group, and says when a preset
will be replaced. The server takes the group as the optional body of
`PUT /api/presets/{name}`: `{"group": "Clean"}`, or `{"group": null}` for
none; left out, a replaced preset stays where it is. Group names follow the
preset names' rule, and "clean" joins "Clean". A group is only its presets:
deleting or moving the last one removes the heading.

The "i" button under the list shows what the chosen preset sets, before it is
loaded: the effects it turns on with their settings, those it turns off, and
what it leaves alone (`showPresetHelp` in `app.js`).

**Later, not now**

- Next / previous preset from a board button or the rotary encoder (the
  real gig use: hands on the guitar).
- `fx.py preset load Hall` from the command line (needs the server not
  running, as every fx.py command does).

## 11. WebSocket live state (version 3, started 2026-12-15, branch `webapp-websocket`)

Today every open page asks `GET /api/status` once a second (Q6.3): 19
register reads each time, per page. Two pages (the PC and the phone) are
twice the UART traffic, a change made in one shows in the other up to a
second later, and over the Wi-Fi each poll is a new request.

A WebSocket is one connection the page opens and keeps open; either end
can send a message at any time. The board still can't tell the PC
anything by itself (the UART only answers), so **the server still has to
poll the board**; what changes is that it does it once for every page,
and pushes the status to the pages. Built on `webapp-presets` (same
files).

Questions as before: **Q** with a `?`, a proposal after each. **All
decided 2026-12-15, all as proposed.**

**What the server does**

Q11.1 How often does the server read the board, and what does it push?
Proposal: **one poll loop for all pages: the live and control registers
every 200 ms** (2 reads, cheap: a flipped board switch shows in a fifth
of a second), **every setting once a second; push the full status only
when something changed**, and at once after any write (a PUT, a switch,
a preset load), so every page sees a change straight away. **Decided 2026-12-15: as proposed.**

Q11.2 Poll when no page is open? Proposal: **no**: the loop starts with
the first page and stops after the last one goes, so the board is quiet
(and fx.py's own numbers are easier to follow) when nobody is looking. **Decided 2026-12-15: as proposed.**

Q11.3 Each push: the whole status, or only what changed? Proposal: **the
whole status**, the same shape as `GET /api/status` (about 2 KB). The
page's `showStatus` stays as it is, and a page that missed a message is
right again at the next one. **Decided 2026-12-15: as proposed.**

Q11.4 Writes over the WebSocket too, or only reads? Proposal: **the
WebSocket only pushes (server -> page); writes stay `PUT` / `POST` as
now**, with their verbose errors and tests. `GET /api/status` stays too
(fx.py-free checks, the tests, a fallback). **Decided 2026-12-15: as proposed.**

**Safety (section 5)**

Q11.5 A browser doesn't apply the same-origin rule to WebSockets: any web
site you visit could open `ws://127.0.0.1:8000/ws` and read the pedal's
state ("cross-site WebSocket hijacking"). Proposal: **check the `Origin`
header** (the page's own address: the allowed hosts, as the Host check)
and refuse anything else, as well as the Host check every request
already has. **Decided 2026-12-15: as proposed.**

Q11.6 The token (`--lan`): the browser's WebSocket can't add an
`Authorization` header. Proposal: **the page sends the token as its
first message**; the server pushes nothing until it is right, and closes
the connection (code 4401, "wrong token") if it isn't, or if it doesn't
come within 5 s. Not in the address (`/ws?token=...`): addresses end up
in logs. **Decided 2026-12-15: as proposed.**

**When things go wrong**

Q11.7 How does the page know the connection is alive when nothing
changes? Proposal: **the server sends the status at least every 5 s**
even if nothing changed; **10 s with no message: the page says "lost",
shows "?" as today, and reconnects.** Reconnect: after 1 s, then 2, 4, up
to 10 s between tries (the phone waking up, the server restarted). **Decided 2026-12-15: as proposed.**

Q11.8 A push read before a write, arriving after its reply, would put
the old value back for a moment (today's `lastReply` / `askedAt` rule,
Q6.5). Proposal: **the server counts writes** (one counter, +1 inside
the board lock at each write); every status and every write reply carries
it; **the page ignores a setting's value from a status older than that
setting's last write reply.** Same idea as now, but exact (no clocks). **Decided 2026-12-15: as proposed.**

Q11.9 The board fails (unplugged) while pages are connected. Proposal:
**push `{"error": ..., "hint": ...}`** (the 503's words) instead of a
status, keep the connection, try again at the next poll; the page shows
it as it shows a failed status today. **Decided 2026-12-15: as proposed.**

**Inside the server**

Q11.10 The endpoints are plain `def` run in threads (the serial port
waits); a WebSocket is `async`. Proposal: **the poll loop is one asyncio
task; each board read runs in a thread (`asyncio.to_thread`)**, under the
same `port_lock`, so the event loop is never stuck waiting on the UART
and the PUTs still can't land in the middle of a read. Writes tell the
loop "push now" through an `asyncio.Event`. **Decided 2026-12-15: as proposed.**

**Tests**

Q11.11 Proposal: **pytest with TestClient's `websocket_connect`**, on the
fake: first message is a status; a PUT from "another page" is pushed;
nothing pushed when nothing changes, then the 5 s keep-alive (with the
times made short for the test); a wrong / missing / late token closes
with 4401; a foreign Origin refused; the board failing gives an error
message, then status again when it's back; the loop stops after the last
page. Then the browser, two tabs side by side, and the phone. **Decided 2026-12-15: as proposed.**

**Built 2026-12-15 (Claude, branch `webapp-websocket`)**

- `server.py`: `WebSocket /ws`. Its own Host and Origin checks (the http
  middleware doesn't see WebSockets): refused with close code 4403. The
  first message must be `{"token": ...}` within 5 s (`""` without
  `--lan`), else 4401. Then `live_poll_loop` (one asyncio task, started
  by the first page, ending after the last) reads live + control every
  0.2 s and the whole status every 1 s or at once after a write, each
  read in a thread under `port_lock`; it pushes when the JSON text
  changed or 5 s after the last push. Each page has a `LivePage` holding
  only the newest message (a slow phone skips the in-between ones).
  Every write goes through `write_register` (counts it, wakes the loop
  with `call_soon_threadsafe`); `write_count` is in every status and
  every write reply. A board failure is pushed as `{"error", "hint"}`.
  Needs the `websockets` package (uvicorn's WebSocket support): added to
  `model/requirements.txt`, so **`pip install -r model\requirements.txt`
  on the other PC**.
- The page: no more 1 s poll. `connectLive` opens the socket, sends the
  token, shows each push; 10 s of silence or a close: "?" everywhere,
  the reason, and a retry after 1, 2, 4 .. 10 s (a 4401 shows the token
  box; typing a token reconnects at once). Each setting remembers the
  write count of its last PUT reply and ignores an older status (Q11.8);
  the count is forgotten on each new connection (a restarted server
  counts from 0).
- **Bug found in the browser, fixed:** a push can arrive before the
  PUT's own reply (the WebSocket is quicker), while the setting is still
  busy and skips it; nothing more comes until the keep-alive, so the
  slider stayed at the old value for up to 5 s (the 1 s poll used to hide
  this). Now the newest status is kept (`lastStatus`) and the setting is
  shown from it when its reply is in.
- `test_live.py`: 17 tests (191 in all, fake, three runs clean): first
  status, a PUT pushed at once (with the 1 s read and keep-alive made
  long, so only the wake-up can do it), a board switch within a live
  poll, nothing pushed until the keep-alive, the write count, two pages,
  the loop stopping with the last page (no more board commands), a
  failure pushed then the status back, four foreign Host / Origin
  cases, wrong / missing token, the right token, no first message.
  Mutations caught: no Origin check, no wake on write, no token check,
  loop never stopping, push every poll, no write count.
- Tried in the browser with the fake, two tabs: "Hall" loaded in one
  showed in the other 7 ms later; no `/api/status` requests any more;
  server stopped: "lost the server ... trying again in 4 s" and "?";
  restarted: both tabs reconnected by themselves. Not yet on the phone
  or the board.

## 12. Spectrum (started 2026-12-31, branch `spectrum`)

A live graph of level against frequency, on its own card with a switch (off
at first). The FPGA stores 4096 output samples in a row, the server reads
them over the UART and does the maths (`model/spectrum.py`), and the page
draws it. **Works on the real pedal since version 10 (2026-12-31);** an older
pedal answers NAK, and the page says it can't send its samples yet. The
fake's sound is made up, and the page says so.

**The UART commands, agreed 2026-12-31** (0x1B starts a capture and says when
it is ready, 0x1C reads one chunk of 256 samples): uart.md section 5, "v10".
The user wrote the VHDL.

- The server lets other commands in between chunks, so a command waits for
  one chunk (48 ms measured), not for all 16.
- **Version 12 (2027-01-02, 921 600 baud, the USB chip's latency timer at
  1 ms): a graph every 0.29 s,** 0.10 s of it reading the samples. The two
  timings below are version 11's.
- Measured on the board: 0.10 s to fill, 0.77 s to read; about 1.5 s from
  one graph to the next with the page open (its live state is read too).
- Setting a value takes 0.43 s, or 0.47 s with the graph on: almost all of
  it was there before (the server reads every register back after a write).

**Line or bars** (2027-01-01): a choice above the graph, remembered by the
browser. 30 bars, a third of an octave each, 20 Hz to 20 kHz. A bar shows the
loudest level in its part, not the total, so it agrees with the line's peaks.
The levels are 11.7 Hz apart, so the lowest bars can have none of their own
and take the nearest: neighbours there can be the same height.

**Peak markers** (bars only): the mark above each bar is its loudest level in
the last 5 s (`SPECTRUM_PEAK_MS`), from the graphs that arrived in that time.
A new graph takes about 0.3 s on the real pedal, so that is about 17 graphs.
Each is a short snapshot (85 ms): a peak between two of them isn't seen.

`GET /api/spectrum`: one capture and its spectrum (`step_hz`, `levels` in
dBFS, `loudest`, `hum`, `made_up`). 501: the board has no capture block; 503:
it didn't answer or finish. The page asks again 50 ms after each reply, not
while it is hidden, and stops at an error.

Tests: `test_spectrum.py` (9, always on the fake): a tone's frequency and
level, sample order, the notch, NAK, never ready, a lost reply, a write
getting in between chunks.

## 13. Accessibility (2026-12-31)

Audited by an agent against WCAG 2.2 AA; the main findings are fixed:

- An error shows beside its own switch or setting, not only at the top.
- Errors, preset results and connection changes are read out (`announce`, a
  `role="status"` line). Not slider moves, meters or the graph: too chatty.
- A control waiting for a reply is `aria-disabled`, not `disabled`, so it
  keeps the keyboard's focus; after a lost connection the focus is put back.
- A half-typed number isn't sent when the connection drops.
- Every card's title is a heading; every slider says its value and unit.
- Clearer sliders, box borders and focus outline; the "i" buttons are 28 px
  and take a finger 8 px past the edge.

Not done: very large text on a phone overflows; the page shifts when the first
message appears; Windows high contrast. Not tried with a real screen reader or
on the iPhone.
