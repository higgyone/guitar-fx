r"""Web app for the guitar-fx pedal: a FastAPI server between the browser and the board.

Spec: docs/webapp.md. The server is the only program that talks to the
board's COM port while it runs (fx.py and record_effects.py can't use the
port at the same time). It imports model/fx.py as a library, so the
register table and the conversions exist in one place only.

Run (repo root, PowerShell):
    .venv\Scripts\python webapp\server.py --fake          (no board: fake FPGA)
    .venv\Scripts\python webapp\server.py                (the Arty, found by its USB IDs)
    .venv\Scripts\python webapp\server.py --port COM15    (the Arty, port picked by hand)
then open http://127.0.0.1:8000 in a browser. http://127.0.0.1:8000/docs
lists every endpoint and lets you try them by hand.

Endpoints (docs/webapp.md section 4):
    GET /api/registers          the register list (name, number, format, read-only, slider range)
    GET /api/registers/{name}   one register, read from the board
    PUT /api/registers/{name}   set one register: {"value": "8"}; replies with the read-back
    GET /api/status             what the pedal is doing: version, live bits, every setting
    PUT /api/control/{bit}      turn one effect (or PC control) on / off: {"on": true}

Values go out as a number + unit, rounded to fx.FORMATS' decimal places
(Q4.3), with fx.py's text and the raw register next to them.

Later (docs/webapp.md section 9): presets, a WebSocket for the live state.

Plumbing, not DSP: written by Claude (CLAUDE.md allows non-DSP tooling).
"""

import argparse
import sys
import threading
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

import uvicorn
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, StrictBool, StrictFloat, StrictInt, StrictStr

# fx.py and fake_fpga.py live in model/, which isn't a Python package: put
# that folder on the import path so "import fx" finds them, the same way
# fx.py itself does "from fake_fpga import FakeFpga".
REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "model"))

import fx  # noqa: E402 (must come after the sys.path line above)

STATIC_DIR = Path(__file__).resolve().parent / "static"

# The live bits, the settings list and the control bits come from fx.py
# (fx.LIVE_BITS, fx.SETTINGS, fx.CONTROL_BITS), so fx.py status and the web
# app can't disagree.

# The page's slider for each setting, in the setting's unit: (min, max,
# step). Only the page uses these: they are what a hand on a slider
# needs, not the register's limits (fx.py's conversions check those, and
# the number box next to each slider can type anything they accept).
# Every end must be accepted by fx.to_raw (a test checks it). Same order
# as fx.SETTINGS.
SLIDERS = {
    "out_gain": (0.0, 1.0, 0.001),  # small on purpose: the output is often turned well down
    "drive_gain": (0.0, 3.99, 0.01),  # Q3.13 tops out just under 4.0
    "threshold": (0.0, 0.99, 0.001),  # just under 1.0
    "tremolo_depth": (0.0, 1.0, 0.01),
    "tremolo_rate": (0.1, 20.0, 0.05),  # Hz; the register goes to ~187 Hz, past any tremolo
    "mod_rate": (0.05, 5.0, 0.01),  # Hz: chorus sweeps are slow
    "mod_base": (0.0, 30.0, 0.05),  # ms: flanger under ~5, chorus ~10 .. 30
    "mod_depth": (0.0, 10.0, 0.05),  # ms of sweep above the base
    "mod_feedback": (0.0, 0.95, 0.01),  # must stay below 1.0 (it would never die away)
    "mod_mix": (0.0, 1.0, 0.01),
    "delay_time": (1.0, 680.0, 1.0),  # ms; the buffer holds 682.6 ms
    "delay_feedback": (0.0, 0.95, 0.01),
    "delay_mix": (0.0, 1.0, 0.01),
    "reverb_feedback": (0.0, 0.98, 0.01),  # fx.py refuses above 0.98 (the FPGA clamps there)
    "reverb_damp": (0.0, 0.4, 0.01),  # fx.py refuses above 0.4 (the FPGA clamps there)
    "reverb_mix": (0.0, 1.0, 0.01),
}

app = FastAPI(title="guitar-fx")

# Set once at start-up by main(): the open serial port, or the fake FPGA.
port: fx.Port | None = None

# One lock round every use of the port (docs/webapp.md Q5.2). The UART
# protocol is one command at a time, but FastAPI runs requests at the same
# time; whoever holds the lock talks to the board, everyone else waits.
port_lock = threading.Lock()


def check_name(name: str) -> None:
    """Refuse a register name that fx.py doesn't know, before going near the board.

    Args:
        name: the register name from the request, e.g. "delay_time".

    Raises:
        HTTPException: 404 if there is no such register.
    """
    if name not in fx.REGISTERS:
        raise HTTPException(
            status_code=404,
            detail={
                "register": name,
                "error": f"there is no register called {name!r}",
                "hint": "GET /api/registers lists them all",
            },
        )


@contextmanager
def board() -> Iterator[fx.Port]:
    """Use the board's port: hold the lock, and turn failures into verbose 503s.

    Use it as "with board() as p:", then call fx.read_reg / fx.write_reg on
    p inside the block. Everything inside the block happens with nothing
    else in between (no other request can use the port), and the lock is
    released at the end of the block, error or not.

    Yields:
        The open port (a pyserial Serial, or the fake FPGA).

    Raises:
        HTTPException: 503 if no port is open, the board doesn't answer, or
            the USB cable has gone.
    """
    if port is None:
        raise HTTPException(
            status_code=503,
            detail={
                "error": "no COM port is open",
                "hint": "start the server with --port or --fake",
            },
        )
    # Keep "with board()" blocks small (just fx.py calls): any RuntimeError in
    # the block lands in the except below and is reported as a board problem.
    try:
        with port_lock:  # nobody else uses the port until this block ends
            yield port
    except fx.NakError as err:  # the board answered, but has no such register
        raise HTTPException(
            status_code=503,
            detail={
                "error": str(err),
                "hint": "the board answered but doesn't have this register: is its bitstream "
                "older or newer than fx.py? GET /api/status shows both versions",
            },
        ) from err
    except RuntimeError as err:  # send_command gave up: NAK, or no reply after its retries
        raise HTTPException(
            status_code=503,
            detail={
                "error": str(err),  # fx.py's own message (it names the register), not reworded
                "hint": "is the Arty plugged in, and programmed with the guitar-fx bitstream?",
            },
        ) from err
    except OSError as err:  # pyserial's SerialException is an OSError: the port itself failed
        raise HTTPException(
            status_code=503,
            detail={
                "error": f"the COM port stopped working: {err}",
                "hint": "USB cable unplugged? Plug it back in and restart the server",
            },
        ) from err


def read_registers(
    names: list[str], optional: frozenset[str] = frozenset()
) -> dict[str, int | None]:
    """Read several registers in one go, as one snapshot.

    One "with board()" for all of them, so nothing else (a write from
    another tab) can land in the middle.

    Args:
        names: keys of fx.REGISTERS, already checked with check_name.
        optional: names that may be missing: if the board NAKs one (it
            doesn't have it: an older bitstream) it gives None instead of
            failing the whole read.

    Returns:
        {name: raw 16-bit value, or None for an optional one the board NAKed},
        in the order asked for.
    """
    values: dict[str, int | None] = {}
    with board() as p:
        for name in names:
            try:
                values[name] = fx.read_reg(p, fx.REGISTERS[name].addr)
            except fx.NakError:
                if name not in optional:
                    raise
                values[name] = None
    return values


def shown(name: str, raw: int) -> dict:
    """Everything the page shows for one register value (Q4.3).

    Args:
        name: a key of fx.REGISTERS.
        raw: the 16-bit value read from the board.

    Returns:
        {"value": number in the unit, rounded to fx.FORMATS' places,
         "unit": "Hz" / "ms" / "", "text": fx.py's text, "raw": raw}.
        "bits" and "raw" registers aren't scaled: value is the raw number.
    """
    fmt = fx.REGISTERS[name].fmt
    if fmt in ("bits", "raw"):
        value: float = raw
    else:
        value = round(fx.raw_to_number(fmt, raw), fx.FORMATS[fmt].decimals)
    return {"value": value, "unit": fx.FORMATS[fmt].unit, "text": fx.from_raw(fmt, raw), "raw": raw}


def decode_bits(value: int, bits: dict[str, int]) -> dict[str, bool]:
    """Split a register into named on / off bits.

    Args:
        value: the raw 16-bit register value.
        bits: {name: bit number}, e.g. fx.CONTROL_BITS.

    Returns:
        {name: True if that bit is 1}.
    """
    return {name: bool(value & (1 << bit)) for name, bit in bits.items()}


# The endpoints below are plain "def", not "async def", on purpose: FastAPI
# runs plain def endpoints in a pool of threads, so one waiting on the
# serial port (up to ~0.3 s on a retry) doesn't stop the others, and
# threading.Lock is the right lock. With "async def" the serial waits would
# freeze the whole server.


@app.get("/api/registers")
def list_registers() -> list[dict]:
    """List every register, so the page can build itself.

    Returns:
        One entry per register: name, number, format, read_only, unit,
        decimals (fx.FORMATS' places, so the page's number box shows 3.00,
        not 3, as the label does), and slider ({"min", "max", "step"} in the
        unit; null if the page has no slider for it).
    """
    registers = []
    for name, register in fx.REGISTERS.items():
        slider = None
        if name in SLIDERS:
            low, high, step = SLIDERS[name]
            slider = {"min": low, "max": high, "step": step}
        registers.append(
            {
                "name": name,
                "number": f"0x{register.addr:02X}",
                "format": register.fmt,
                "read_only": register.read_only,
                "unit": fx.FORMATS[register.fmt].unit,
                "decimals": fx.FORMATS[register.fmt].decimals,  # the page's box shows this many
                "slider": slider,
            }
        )
    return registers


@app.get("/api/registers/{name}")
def get_register(name: str) -> dict:
    """Read one register from the board.

    Args:
        name: the register, e.g. "tremolo_rate".

    Returns:
        {"register": name, "value", "unit", "text", "raw"} (see shown()).
    """
    check_name(name)
    raw = read_registers([name])[name]
    return {"register": name, **shown(name, raw)}


class ValueBody(BaseModel):
    """The body of PUT /api/registers/{name}: {"value": "8"} or {"value": 8}.

    The value goes to fx.to_raw as text, as if typed on the fx.py command
    line, so the page and the command line accept and refuse the same
    things with the same messages. A JSON number is turned into text first.
    Strict types: true / false and null are refused (422), not taken as 1 / 0.
    """

    value: StrictStr | StrictInt | StrictFloat


@app.put("/api/registers/{name}")
def put_register(name: str, body: ValueBody) -> dict:
    """Set one register, then read it back (Q4.3).

    Checks, in order, all before the board: the name (404), read-only (405),
    the value through fx.py's conversion (400, with fx.py's own message).
    Then the write and the read-back in one "with board()" (503 if the
    board fails), so nothing else lands between them.

    Args:
        name: the register, e.g. "tremolo_rate".
        body: {"value": "8"}, in the register's unit (Hz for a rate).

    Returns:
        {"register": name, "value", "unit", "text", "raw"}: what the board
        holds after the write, which can differ a little from what was sent
        (8 Hz is stored as 7.9994 Hz, shown rounded as 8.0).
    """
    check_name(name)
    register = fx.REGISTERS[name]
    if register.read_only:
        raise HTTPException(
            status_code=405,
            headers={"Allow": "GET"},  # HTTP says a 405 lists what does work
            detail={
                "register": name,
                "error": f"{name} is read-only: the board only reports it",
                "hint": f"GET /api/registers/{name} reads it",
            },
        )
    value = body.value
    if isinstance(value, float) and value.is_integer():
        value = int(value)  # 132.0 -> "132": a "bits" register reads text with int()
    text = str(value)
    try:
        raw = fx.to_raw(register.fmt, text)
    except ValueError as err:
        if register.fmt in ("bits", "raw"):
            hint = "a whole number 0 .. 65535: decimal, 0x.. hex or 0b.. binary (e.g. 0x85)"
        else:
            hint = "GET /api/registers lists each setting's slider range"
        if name in SLIDERS:
            low, high, _step = SLIDERS[name]
            unit = fx.FORMATS[register.fmt].unit
            hint = f"the page's range is {low} .. {high} {unit}".rstrip()
        raise HTTPException(
            status_code=400,
            detail={
                "register": name,
                "value": text,
                "error": str(err),  # fx.py's own message, not reworded
                "hint": hint,
            },
        ) from err
    with board() as p:
        fx.write_reg(p, register.addr, raw)
        after = fx.read_reg(p, register.addr)  # what the board really holds
    return {"register": name, **shown(name, after)}


@app.get("/api/status")
def get_status() -> dict:
    """Read what the pedal is doing: version, live bits and every setting, as one snapshot.

    Returns:
        {"version": n, "version_expected": n, "version_ok": true / false,
         "live": {bit name: true / false}      what is really running,
         "control": {bit name: true / false}   what the PC asks for,
         "settings": {name: {value, unit, text, raw}, or null if the board
                      doesn't have that register (see version_ok)}}.
    """
    # version, live and control are on every board; a setting the board
    # doesn't have (a bitstream older than fx.py) is null rather than a
    # failure, so the version warning still reaches the page.
    values = read_registers(["version", "live", "control", *fx.SETTINGS], frozenset(fx.SETTINGS))
    settings = {
        name: None if values[name] is None else shown(name, values[name]) for name in fx.SETTINGS
    }
    return {
        "version": values["version"],
        "version_expected": fx.EXPECTED_VERSION,
        "version_ok": values["version"] == fx.EXPECTED_VERSION,
        "live": decode_bits(values["live"], fx.LIVE_BITS),
        "control": decode_bits(values["control"], fx.CONTROL_BITS),
        "settings": settings,
    }


class SwitchBody(BaseModel):
    """The body of PUT /api/control/{bit}: {"on": true} or {"on": false}.

    FastAPI checks the body against this: anything else ({"on": "yes"},
    {"on": 1}, {"onn": true}) gets a 422 by itself, before our code runs.
    StrictBool, not bool: a plain bool would quietly accept "yes" and 1 as
    true; strict means only a real JSON true / false.
    """

    on: StrictBool


@app.put("/api/control/{bit}")
def put_control_bit(bit: str, body: SwitchBody) -> dict:
    """Turn one control bit on or off, e.g. the tremolo, or PC control itself.

    The read-modify-write is done here, on the server (docs/webapp.md
    Q4.4): read the control register, change just this one bit, write it
    back, read it again. All inside one "with board()", so another tab
    can't change control in between and have its change undone.

    Args:
        bit: a key of fx.CONTROL_BITS, e.g. "tremolo" or "pc_control".
        body: {"on": true / false}.

    Returns:
        The control register after the write, read back from the board:
        {"control": {bit name: true / false}, "raw": n}.
    """
    if bit not in fx.CONTROL_BITS:
        raise HTTPException(
            status_code=404,
            detail={
                "bit": bit,
                "error": f"there is no control bit called {bit!r}",
                "hint": f"the control bits are: {', '.join(fx.CONTROL_BITS)}",
            },
        )
    reg = fx.REGISTERS["control"].addr
    mask = 1 << fx.CONTROL_BITS[bit]  # e.g. tremolo, bit 2: 0b100
    with board() as p:
        old = fx.read_reg(p, reg)
        new = old | mask if body.on else old & ~mask  # set or clear just this bit
        fx.write_reg(p, reg, new)
        after = fx.read_reg(p, reg)  # read back (Q4.3): what the board really holds
    return {"control": decode_bits(after, fx.CONTROL_BITS), "raw": after}


@app.get("/")
def index() -> FileResponse:
    """Serve the page."""
    return FileResponse(STATIC_DIR / "index.html")


# Everything else in webapp/static (app.js, pico.min.css) at /static/...
app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")


def check_version() -> None:
    """Compare the board's version (register 0x7F) with the one fx.py is written for.

    Prints a loud warning if they differ: an old bitstream in the flash, or
    fx.py / ctrl_regs changed on one side only. The server still starts
    (the page shows the warning too), so you can look at what's there.
    """
    try:
        with port_lock:
            version = fx.read_reg(port, fx.REGISTERS["version"].addr)
    except (RuntimeError, OSError) as err:
        print(f"WARNING: couldn't read the board's version: {err}")
        return
    if version == fx.EXPECTED_VERSION:
        print(f"board version {version}: matches fx.py")
    else:
        print("*" * 70)
        print(f"WARNING: the board is version {version}, fx.py expects {fx.EXPECTED_VERSION}.")
        print("Settings may go to the wrong registers. Re-flash the board, or update fx.py.")
        print("*" * 70)


def main() -> None:
    """Open the port (or the fake FPGA) and run the server on this PC only."""
    global port  # main() sets the module's port, used by every request

    parser = argparse.ArgumentParser(description="Web app for the guitar-fx pedal.")
    parser.add_argument("--port", help="the Arty's COM port (default: found by its USB IDs)")
    parser.add_argument("--fake", action="store_true", help="use the fake FPGA (no board)")
    args = parser.parse_args()

    if args.fake:
        from fake_fpga import FakeFpga  # one fake for the whole run: writes are kept

        port = FakeFpga()
    else:
        port = fx.open_port(args.port)  # --port, or the Arty found by its USB IDs

    check_version()

    # 127.0.0.1: only this PC can open the page (docs/webapp.md Q1.2).
    uvicorn.run(app, host="127.0.0.1", port=8000)


if __name__ == "__main__":
    main()
