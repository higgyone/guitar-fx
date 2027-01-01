r"""Web app for the guitar-fx pedal: a FastAPI server between the browser and the board.

Spec: docs/webapp.md. The server is the only program that talks to the
board's COM port while it runs (fx.py and record_effects.py can't use the
port at the same time). It imports model/fx.py as a library, so the
register table and the conversions exist in one place only.

Run (repo root, PowerShell):
    .venv\Scripts\python webapp\server.py --fake          (no board: fake FPGA)
    .venv\Scripts\python webapp\server.py                (the Arty, found by its USB IDs)
    .venv\Scripts\python webapp\server.py --port COM15    (the Arty, port picked by hand)
The server turns PC control on as it starts (Q6.4), so the page's effect
switches work at once; add --switches to leave the board's switches in charge.
then open http://127.0.0.1:8000 in a browser. http://127.0.0.1:8000/docs
lists every endpoint and lets you try them by hand (not with --lan: /docs
then needs the token, which a browser can't add by itself).

From the phone on the home Wi-Fi (docs/webapp.md Q1.2, Q5.1), add --lan:
    .venv\Scripts\python webapp\server.py --fake --lan
The server then listens on the home network too, makes up a new token
(a password for this run), and prints the page's address and a QR code
with the token in it: scan it with the iPhone's camera. Every /api/
request must carry the token; the page and its files don't need it.
Walk-through: docs/learning/02_webapp_on_the_phone.md.

Endpoints (docs/webapp.md section 4):
    GET /api/registers          the register list (name, number, format, read-only, slider range)
    GET /api/registers/{name}   one register, read from the board
    PUT /api/registers/{name}   set one register: {"value": "8"}; replies with the read-back
    GET /api/status             what the pedal is doing: version, live bits, settings, meters
    PUT /api/control/{bit}      turn one effect (or PC control) on / off: {"on": true}
    GET    /api/presets              the presets: names and groups (section 10)
    GET    /api/presets/{name}       one preset's contents
    PUT    /api/presets/{name}       save what the board holds now under this name
                                    (body, optional: {"group": "Clean"} or null)
    POST   /api/presets/{name}/load  write a preset to the board; replies as /api/status
    DELETE /api/presets/{name}       delete one
    POST   /api/defaults             every setting to its power-on value, every effect off
    GET    /api/spectrum             the output's level at each frequency (section 12)
    WebSocket /ws                    the status, pushed as it changes (section 11)

Values go out as a number + unit, rounded to fx.FORMATS' decimal places
(Q4.3), with fx.py's text and the raw register next to them.

Presets (section 10): webapp/presets.json, in git.
Live state (section 11): the page's WebSocket /ws, polled once for every page.

Plumbing, not DSP: written by Claude (CLAUDE.md allows non-DSP tooling).
"""

import argparse
import asyncio
import io
import ipaddress
import json
import os
import re
import secrets
import socket
import sys
import threading
import time
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlsplit

import numpy as np
import qrcode
import uvicorn
from fastapi import FastAPI, HTTPException, Request, Response, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, StrictBool, StrictFloat, StrictInt, StrictStr

# fx.py and fake_fpga.py live in model/, which isn't a Python package: put
# that folder on the import path so "import fx" finds them, the same way
# fx.py itself does "from fake_fpga import FakeFpga".
REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "model"))

import fx  # noqa: E402 (must come after the sys.path line above)
import spectrum  # noqa: E402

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
    # dBFS: hiss sits around -80 .. -50; fx.py takes -132 .. -30.1
    "gate_threshold": (-96.0, -31.0, 0.5),
    # ms: the step is 32768 / (ms x 48), so long fades are coarse (step 2 =
    # 341 ms, step 1 = 683 ms): the slider stops at 340, where it still reads
    # back close to what it shows
    "gate_fade": (2.0, 340.0, 0.1),  # 0.1 ms: fx.FORMATS' 1 place (48.8 ms default)
    # dBFS: the compressor's level tops out about -6 dBFS (its envelope
    # never quite reaches full scale), so above that it never compresses
    "comp_threshold": (-60.0, -6.0, 0.5),
    "comp_ratio": (1.0, 20.0, 0.1),  # 1 = none, 4 = gentle, 20 = almost a limiter
    "comp_makeup": (0.0, 24.0, 0.1),  # dB; fx.py takes up to 24.07 (12 bits)
    "comp_attack": (0.33, 5.33, 0.01),  # ms; only five settings exist: see SLIDER_STOPS
    "out_gain": (0.0, 1.0, 0.001),  # small on purpose: the output is often turned well down
    "drive_gain": (0.0, 3.99, 0.01),  # Q3.13 tops out just under 4.0
    "threshold": (0.0, 0.99, 0.001),  # just under 1.0
    "tremolo_depth": (0.0, 1.0, 0.01),
    "tremolo_rate": (0.1, 20.0, 0.05),  # Hz; the register goes to ~187 Hz, past any tremolo
    "tone_cutoff": (500.0, 8000.0, 1.0),  # Hz; 64 settings: see SLIDER_STOPS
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

# Settings that can only take certain values: the page's slider moves from one
# stop to the next, evenly spaced, instead of through min .. max in steps.
# In the setting's unit, as shown, lowest first; the first and last are the
# SLIDERS ends (a test checks it).
SLIDER_STOPS = {
    # 0.33, 0.67, 1.33, 2.67, 5.33 ms: the attack is 2**n samples, n = 4 .. 8
    "comp_attack": [
        round(fx.comp_attack_to_ms(shift), fx.FORMATS["comp_ms"].decimals)
        for shift in range(fx.COMP_ATTACK_MIN, fx.COMP_ATTACK_MAX + 1)
    ],
    # 500, 522, 546 .. 7656, 8000 Hz: one stop for each row of the FPGA's
    # table, so each step of the slider sounds the same size
    "tone_cutoff": [
        round(fx.tone_row_to_hz(row), fx.FORMATS["tone_hz"].decimals)
        for row in range(fx.TONE_LAST_ROW + 1)
    ],
}

# Decimal places the page shows, where fewer than fx.FORMATS' are enough:
# no more than the slider's step uses (drive_gain moves in 0.01s, so
# "2.00", not "2.0000"). fx.FORMATS keeps more for fx.py, because one format
# covers several registers (out_gain shares drive_gain's, and goes down to
# 0.001). The feedbacks keep 3 on purpose: fx.FORMATS' comment.
PAGE_DECIMALS = {
    "out_gain": 3,  # slider step 0.001
    "drive_gain": 2,  # 0.01
    "threshold": 3,  # 0.001
    "delay_time": 0,  # 1 ms
}

app = FastAPI(title="guitar-fx")

# Set once at start-up by main(): the open serial port, or the fake FPGA.
port: fx.Port | None = None

# One lock round every use of the port (docs/webapp.md Q5.2). The UART
# protocol is one command at a time, but FastAPI runs requests at the same
# time; whoever holds the lock talks to the board, everyone else waits.
port_lock = threading.Lock()

# Every register write the server makes, counted (docs/webapp.md Q11.8).
# Only changed by write_register, inside the lock; every status and every
# write reply carries it, so the page can tell a status read before its
# write (an older count) from one read after, and not put the old value
# back for a moment. Starts again at 0 when the server does.
write_count = 0

# Who may talk to the server (docs/webapp.md Q5.1). main() sets both at
# start-up; the defaults are the localhost-only server.
# allowed_hosts: the names / addresses a request may be addressed to (its
# Host header, without the port). Anything else is refused with a 400, so a
# web page on another site can't reach the server by pointing its own name
# at 127.0.0.1 (DNS rebinding). With --lan, the PC's own network addresses
# are added.
allowed_hosts: set[str] = {"127.0.0.1", "localhost"}
# lan_token: None = localhost only, no token. With --lan: the random token
# printed at start-up; every request except the page itself must carry it
# in an "Authorization: Bearer <token>" header, or it gets a 401.
lan_token: str | None = None

# Letters and digits that can't be mistaken for each other when typed from
# the screen (no 0 / o, 1 / l / i) and are all lower case (the iPhone's
# keyboard starts words with a capital).
TOKEN_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"
TOKEN_LENGTH = 10  # 31 ** 10 is about 8 * 10 ** 14 tokens: far too many to guess over Wi-Fi


def make_token() -> str:
    """Make a new random token for this run of the server.

    secrets (not random): its numbers can't be predicted from earlier ones.

    Returns:
        TOKEN_LENGTH characters from TOKEN_ALPHABET, e.g. "k7mq2xh9ta".
    """
    return "".join(secrets.choice(TOKEN_ALPHABET) for _ in range(TOKEN_LENGTH))


def needs_token(path: str) -> bool:
    """Say whether a request for this path needs the token (with --lan).

    Only the page ("/") and its files ("/static/...") work without it: they
    hold nothing secret, and the page has to load before it can ask for
    the token. Everything else needs it: the API, and /docs (which could
    call the API).

    Args:
        path: the request's path, e.g. "/api/status".

    Returns:
        True if the token is needed.
    """
    return path != "/" and not path.startswith("/static/")


def home_network_rank(address: str) -> int:
    """How likely an address is to be the one the phone can reach: lower is likelier.

    Home routers hand out 192.168.x.x nearly always, sometimes 10.x.x.x;
    172.16 .. 172.31 is mostly virtual adapters (WSL, Hyper-V, Docker).
    Anything else (e.g. a VPN's address) comes last.

    Args:
        address: an IPv4 address, e.g. "192.168.1.20".

    Returns:
        0 for 192.168.x.x, 1 for 10.x.x.x, 2 for 172.16-31.x.x, 3 otherwise.
    """
    ip = ipaddress.IPv4Address(address)
    if ip in ipaddress.IPv4Network("192.168.0.0/16"):
        return 0
    if ip in ipaddress.IPv4Network("10.0.0.0/8"):
        return 1
    if ip in ipaddress.IPv4Network("172.16.0.0/12"):
        return 2
    return 3


def lan_addresses() -> list[str]:
    """Find this PC's IPv4 addresses on the home network.

    Two ways, because neither finds everything on its own:
    - the address the PC would send from to reach the outside world: a
      UDP socket "connected" to a public address picks the route but sends
      nothing (UDP has no handshake), then says which address it chose;
    - the addresses Windows lists for this PC's name (every network
      adapter: Wi-Fi, Ethernet, also VPNs and virtual ones).
    Left out: 127.x.x.x (this PC only) and 169.254.x.x (an adapter that
    got no address from a router: nothing can reach it).

    Returns:
        The addresses, likeliest first (home_network_rank; for equal
        ranks the route's one first), with no repeats. Can be empty (no
        network). The first is the one in the QR code.
    """
    found: list[str] = []
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect(("192.0.2.1", 9))  # a documentation-only address: nothing is sent
            found.append(probe.getsockname()[0])
    except OSError:
        pass  # no route out (no network): the list below may still have some
    try:
        for *_rest, sockaddr in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            found.append(sockaddr[0])
    except OSError:
        pass
    addresses = []
    for address in found:
        ip = ipaddress.IPv4Address(address)
        if ip.is_loopback or ip.is_link_local or ip.is_unspecified or address in addresses:
            continue
        addresses.append(address)
    # sorted keeps the order of equal ranks, so the route's address stays first among them.
    return sorted(addresses, key=home_network_rank)


def host_name_only(host_header: str) -> str:
    """Take the port off a Host header and make it lower case.

    Args:
        host_header: e.g. "192.168.1.20:8000", "Localhost", "[::1]:8000".

    Returns:
        e.g. "192.168.1.20", "localhost", "[::1]".
    """
    host = host_header.strip().lower()
    if host.startswith("["):  # an IPv6 address: its colons are inside the brackets
        return host.split("]")[0] + "]"
    return host.split(":")[0]


def is_own_page(origin: str, host_header: str) -> bool:
    """Tell whether an Origin header names this server's own page.

    A browser adds the Origin header itself, and a web page can't change it:
    it is the address of the site whose page is asking.

    Args:
        origin: the Origin header, e.g. "http://127.0.0.1:8000", or "null".
        host_header: the Host header (where the request was sent), e.g.
            "127.0.0.1:8000".

    Returns:
        True if the page came from the same address and port as the request
        was sent to.
    """
    page_address = urlsplit(origin).netloc.lower()  # without the "http://"
    return page_address == host_header.lower()


def refuse(status_code: int, error: str, hint: str, headers: dict | None = None) -> JSONResponse:
    """A verbose error reply from the request checks, the same shape as the endpoints' errors.

    The checks run before FastAPI picks an endpoint, so they can't raise
    HTTPException (nothing would catch it there): they return this instead.

    Args:
        status_code: e.g. 401.
        error: what went wrong.
        hint: what to do about it.
        headers: extra reply headers, if any.

    Returns:
        A JSON reply {"detail": {"error": ..., "hint": ...}}.
    """
    return JSONResponse(
        status_code=status_code, content={"detail": {"error": error, "hint": hint}}, headers=headers
    )


@app.middleware("http")
async def check_request(request: Request, call_next) -> Response:  # noqa: ANN001 (FastAPI's own type)
    """Check every request before it reaches an endpoint (docs/webapp.md Q5.1).

    A "middleware": FastAPI runs it for every request, the page and the
    static files too, before the endpoint. Three checks, in order:
    1. the Host header (who the request was addressed to) must be in
       allowed_hosts, else 400;
    2. the Origin header (which site's page is asking), if there is one, must
       be this server's own page, else 403. Without this, any web site open
       in a browser on this PC could load a preset or the defaults. A request
       without an Origin passes: a page's address typed in, a script, or a
       test, not another site changing something;
    3. with --lan, the token must be there and right, else 401. The page
       and its files are let through without it (needs_token).
    async def (FastAPI's rule for middleware); it only compares strings, so
    it never waits on the board.

    Args:
        request: the incoming request.
        call_next: hands the request on to the endpoint and gives its reply.

    Returns:
        The endpoint's reply, or a 400 / 401 / 403 refusal.
    """
    host_header = request.headers.get("host", "")
    host = host_name_only(host_header)
    if host not in allowed_hosts:
        return refuse(
            400,
            f"this server doesn't answer requests addressed to {host!r}",
            "open the page at the address the server printed when it started",
        )

    origin = request.headers.get("origin")
    if origin is not None and not is_own_page(origin, host_header):
        return refuse(
            403,
            f"this request came from another site's page ({origin!r})",
            "use the pedal's own page, at the address the server printed when it started",
        )

    if lan_token is not None and needs_token(request.url.path):
        # "Bearer k7mq2xh9ta": the scheme, a space, the token. HTTP says the
        # scheme's case doesn't matter ("bearer" counts too).
        scheme, _space, given = request.headers.get("authorization", "").partition(" ")
        if scheme.lower() != "bearer":
            return refuse(
                401,
                "this server was started with --lan, so every request needs its token, "
                "and this one had none",
                "scan the QR code the server printed, or type the token into the page",
                headers={"WWW-Authenticate": "Bearer"},  # HTTP says a 401 names the scheme
            )
        # compare_digest takes as long for a near miss as for a far one, so
        # the reply time doesn't tell a guesser how many characters were right.
        if not secrets.compare_digest(given.encode(), lan_token.encode()):
            return refuse(
                401,
                "wrong token",
                "the server makes a new token each time it starts: if it restarted, "
                "scan its new QR code or type the new token",
                headers={"WWW-Authenticate": "Bearer"},
            )
    return await call_next(request)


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


def write_register(p: fx.Port, reg: int, value: int) -> None:
    """Write one register, count it, and wake the live loop (call it inside "with board()").

    Every write the server makes goes through here, so write_count counts
    them all (Q11.8) and every page hears about it at once (Q11.1).

    Args:
        p: the port, from "with board() as p".
        reg: register number.
        value: 16-bit value.
    """
    global write_count
    fx.write_reg(p, reg, value)
    write_count += 1
    wake_live_loop()


def read_registers(
    names: list[str], optional: frozenset[str] = frozenset()
) -> dict[str, int | None]:
    """Read several registers in one go, as one snapshot (read_registers_counted, less the count).

    Args:
        names: keys of fx.REGISTERS, already checked with check_name.
        optional: names that may be missing (see read_registers_counted).

    Returns:
        {name: raw 16-bit value, or None for an optional one the board NAKed}.
    """
    return read_registers_counted(names, optional)[0]


def read_registers_counted(
    names: list[str], optional: frozenset[str] = frozenset()
) -> tuple[dict[str, int | None], int]:
    """Read several registers in one go, as one snapshot, with the write count.

    One "with board()" for all of them, so nothing else (a write from
    another tab) can land in the middle.

    Args:
        names: keys of fx.REGISTERS, already checked with check_name.
        optional: names that may be missing: if the board NAKs one (it
            doesn't have it: an older bitstream) it gives None instead of
            failing the whole read.

    Returns:
        ({name: raw 16-bit value, or None for an optional one the board
        NAKed}, in the order asked for; write_count when they were read).
    """
    values: dict[str, int | None] = {}
    with board() as p:
        writes = write_count  # inside the lock: no write can come between this and the reads
        for name in names:
            try:
                values[name] = fx.read_reg(p, fx.REGISTERS[name].addr)
            except fx.NakError:
                if name not in optional:
                    raise
                values[name] = None
    return values, writes


def shown(name: str, raw: int) -> dict:
    """Everything the page shows for one register value (Q4.3).

    Args:
        name: a key of fx.REGISTERS.
        raw: the 16-bit value read from the board.

    Returns:
        {"value": number in the unit, rounded to page_decimals' places,
         "unit": "Hz" / "ms" / "", "text": the number with those places and
         the unit ("2.00", "250 ms"), "raw": raw}. "bits" and "raw"
        registers aren't scaled: value is the raw number, text fx.py's.
    """
    fmt = fx.REGISTERS[name].fmt
    if fmt in ("bits", "raw"):
        return {"value": raw, "unit": "", "text": fx.from_raw(fmt, raw), "raw": raw}
    places = page_decimals(name)
    number = fx.raw_to_number(fmt, raw)
    unit = fx.FORMATS[fmt].unit
    text = f"{number:.{places}f} {unit}".rstrip()
    return {"value": round(number, places), "unit": unit, "text": text, "raw": raw}


def page_decimals(name: str) -> int:
    """The decimal places the page shows for a register (PAGE_DECIMALS, else fx.FORMATS').

    Args:
        name: a key of fx.REGISTERS.

    Returns:
        e.g. 2 for drive_gain.
    """
    return PAGE_DECIMALS.get(name, fx.FORMATS[fx.REGISTERS[name].fmt].decimals)


def with_control_bit(control: int, name: str, on: bool) -> int:
    """Set or clear one bit of a control register value; the others stay as they are.

    Args:
        control: the 16-bit control value to start from.
        name: the bit's name in fx.CONTROL_BITS, e.g. "tremolo" (bit 2).
        on: True sets the bit, False clears it.

    Returns:
        The new 16-bit control value.
    """
    mask = 1 << fx.CONTROL_BITS[name]  # a 1 at that bit only, e.g. 0b100 for bit 2
    if on:
        return control | mask
    return control & ~mask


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
        unit, plus "stops": [values] if it only takes a few (SLIDER_STOPS);
        null if the page has no slider for it).
    """
    registers = []
    for name, register in fx.REGISTERS.items():
        slider = None
        if name in SLIDERS:
            low, high, step = SLIDERS[name]
            slider = {"min": low, "max": high, "step": step}
            if name in SLIDER_STOPS:
                slider["stops"] = SLIDER_STOPS[name]
        registers.append(
            {
                "name": name,
                "number": f"0x{register.addr:02X}",
                "format": register.fmt,
                "read_only": register.read_only,
                "unit": fx.FORMATS[register.fmt].unit,
                "decimals": page_decimals(name),  # the page's box shows this many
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
        {"register": name, "value", "unit", "text", "raw", "writes"}: what
        the board holds after the write, which can differ a little from what
        was sent (8 Hz is stored as 7.9994 Hz, shown rounded as 8.0);
        writes: this write's number (Q11.8).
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
        write_register(p, register.addr, raw)
        after = fx.read_reg(p, register.addr)  # what the board really holds
        writes = write_count  # this write's number: the page's Q11.8 check
    return {"register": name, **shown(name, after), "writes": writes}


@app.get("/api/status")
def get_status() -> dict:
    """Read what the pedal is doing: version, live bits and every setting, as one snapshot.

    Returns:
        {"version": n, "version_expected": n, "version_ok": true / false,
         "live": {bit name: true / false}      what is really running,
         "control": {bit name: true / false}   what the PC asks for,
         "settings": {name: {value, unit, text, raw}, or null if the board
                      doesn't have that register (see version_ok)},
         "meters": {name: {value, unit, text, raw}, or null, as settings}
                      read-only values that change all the time (fx.METERS:
                      the compressor's gain reduction),
         "writes": n   the server's write count when this was read (Q11.8)}.
    """
    # version, live and control are on every board; a setting the board
    # doesn't have (a bitstream older than fx.py) is null rather than a
    # failure, so the version warning still reaches the page.
    values, writes = read_registers_counted(
        ["version", "live", "control", *fx.SETTINGS, *fx.METERS],
        frozenset([*fx.SETTINGS, *fx.METERS]),
    )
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
        "meters": shown_meters(values),
        "writes": writes,  # write_count when this was read (Q11.8)
    }


def shown_meters(values: dict[str, int | None]) -> dict[str, dict | None]:
    """The meters (fx.METERS) as the page shows them, from a read's raw values.

    Args:
        values: raw values by name, including every name in fx.METERS (None
            for one the board doesn't have).

    Returns:
        {name: shown() of it, or None}.
    """
    return {name: None if values[name] is None else shown(name, values[name]) for name in fx.METERS}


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
    with board() as p:
        old = fx.read_reg(p, reg)
        new = with_control_bit(old, bit, body.on)
        write_register(p, reg, new)
        after = fx.read_reg(p, reg)  # read back (Q4.3): what the board really holds
        writes = write_count
    return {"control": decode_bits(after, fx.CONTROL_BITS), "raw": after, "writes": writes}


# --- Presets (docs/webapp.md section 10) -------------------------------------
# A preset is a named sound: which effects are on, and every effect setting,
# in its unit as fx.py's text takes it ({"delay_time": "250.0", ...}). Kept in
# webapp/presets.json, which is in git, so the presets go between the two PCs
# with git pull (Q10.4). Not in a preset (Q10.1): out_gain (it depends on what
# the output is plugged into, not the sound) and pc_control (loading a preset
# turns it on, or the preset couldn't be heard).

PRESETS_FILE = Path(__file__).resolve().parent / "presets.json"

# One lock round every read-change-write of the file, so two saves at once
# can't each read the old file and the second undo the first.
presets_lock = threading.Lock()

# What a preset holds (Q10.1): the effect switches and the effect settings.
PRESET_BITS = [bit for bit in fx.CONTROL_BITS if bit != "pc_control"]
PRESET_SETTINGS = [name for name in fx.SETTINGS if name != "out_gain"]

# A name: 1 .. 30 letters, digits, spaces, - and _ (Q10.9); not starting or
# ending with a space, so "Hall" and "Hall " can't both exist.
PRESET_NAME = re.compile(r"[A-Za-z0-9_-]([A-Za-z0-9 _-]{0,28}[A-Za-z0-9_-])?")


def check_preset_name(name: str) -> None:
    """Refuse a preset name that breaks Q10.9's rule, before anything else.

    Args:
        name: the name from the request's address, e.g. "Hall".

    Raises:
        HTTPException: 400, saying what is allowed.
    """
    if not PRESET_NAME.fullmatch(name):
        raise HTTPException(
            status_code=400,
            detail={
                "preset": name,
                "error": f"{name!r} can't be a preset name",
                "hint": "1 .. 30 letters, digits, spaces, - and _, "
                "not starting or ending with a space",
            },
        )


def check_group_name(group: str) -> None:
    """Refuse a group name that breaks the presets' own naming rule.

    Args:
        group: the group from the request, e.g. "Clean".

    Raises:
        HTTPException: 400, saying what is allowed.
    """
    if not PRESET_NAME.fullmatch(group):
        raise HTTPException(
            status_code=400,
            detail={
                "group": group,
                "error": f"{group!r} can't be a group name",
                "hint": "1 .. 30 letters, digits, spaces, - and _, "
                "not starting or ending with a space",
            },
        )


def spell_group(presets: list[dict], group: str) -> str:
    """Spell a group as the file already does, so "clean" joins "Clean".

    Args:
        presets: the list from read_presets.
        group: the group asked for.

    Returns:
        The spelling in use, or the group as typed if it is a new one.
    """
    for preset in presets:
        used = preset.get("group")
        if used is not None and used.casefold() == group.casefold():
            return used
    return group


def read_presets() -> list[dict]:
    """Read every preset from the file (call it holding presets_lock).

    Returns:
        The presets in the file's order: [{"name", "effects", "settings"}],
        some with "group", "about" and "untested" too (list_presets).
        No file yet: an empty list.

    Raises:
        HTTPException: 500 if the file isn't JSON in the expected shape (a
            hand edit gone wrong, or a git merge conflict left in it).
    """
    if not PRESETS_FILE.exists():
        return []
    try:
        data = json.loads(PRESETS_FILE.read_text(encoding="utf-8"))
        presets = data["presets"]
        if not isinstance(presets, list) or not all(
            isinstance(p, dict) and isinstance(p.get("name"), str) for p in presets
        ):
            raise ValueError("'presets' isn't a list of {\"name\": ...}")
    except (ValueError, KeyError, TypeError) as err:  # json's JSONDecodeError is a ValueError
        raise HTTPException(
            status_code=500,
            detail={
                "error": f"{PRESETS_FILE.name} can't be read: {err}",
                "hint": "fix it by hand, or get the last committed one back: "
                f"git checkout webapp/{PRESETS_FILE.name}",
            },
        ) from err
    return presets


def write_presets(presets: list[dict]) -> None:
    """Write every preset to the file, safely (call it holding presets_lock).

    Q10.5: write a new file next to the old one, then rename it over the
    old one. os.replace is all or nothing, so a crash (or a full disk) part
    way through leaves the old file whole, never half a file.

    Args:
        presets: the whole list, in the order to keep.
    """
    text = json.dumps({"presets": presets}, indent=2) + "\n"
    new = PRESETS_FILE.with_name(PRESETS_FILE.name + ".new")
    new.write_text(
        text, encoding="utf-8", newline="\n"
    )  # \n on Windows too: git sees no change of line ends
    os.replace(new, PRESETS_FILE)


def find_preset(presets: list[dict], name: str) -> int | None:
    """Find a preset by name, ignoring case ("hall" finds "Hall", Q10.9).

    Args:
        presets: the list from read_presets.
        name: the name to look for.

    Returns:
        Its index in the list, or None if there is no such preset.
    """
    for index, preset in enumerate(presets):
        if preset["name"].casefold() == name.casefold():
            return index
    return None


def no_such_preset(name: str) -> HTTPException:
    """The 404 for a preset that isn't in the file.

    Args:
        name: the name asked for.

    Returns:
        The exception to raise.
    """
    return HTTPException(
        status_code=404,
        detail={
            "preset": name,
            "error": f"there is no preset called {name!r}",
            "hint": "GET /api/presets lists them",
        },
    )


def setting_text(name: str, raw: int) -> str:
    """A setting's register value as text in its unit, that converts back to the same value.

    fx.FORMATS' decimal places first (what the page shows, e.g. "8.0000");
    more places only if those don't give the same register back, so a
    preset loads exactly what was saved, not a rounded neighbour.

    Args:
        name: a key of fx.REGISTERS, not a "bits" or "raw" one.
        raw: the 16-bit value read from the board.

    Returns:
        e.g. "250.0" for a delay_time of 250 ms.
    """
    fmt = fx.REGISTERS[name].fmt
    number = fx.raw_to_number(fmt, raw)
    for places in range(fx.FORMATS[fmt].decimals, 10):
        text = f"{number:.{places}f}"
        try:
            if fx.to_raw(fmt, text) == raw:
                return text
        except ValueError:
            pass  # rounded just past an end of the range: try more places
    return repr(number)  # all of Python's digits: always converts back


@app.get("/api/presets")
def list_presets() -> list[dict]:
    """List the presets for the page's drop-down, in the file's order.

    Returns:
        One entry per preset, e.g. {"name": "Warm", "group": "Clean",
        "about": "jazz", "untested": True}. group and about are None for a
        preset without them (every one saved under a new name on the page).
        untested: its values haven't been tried with a guitar yet.
    """
    with presets_lock:
        presets = read_presets()
    return [
        {
            "name": preset["name"],
            "group": preset.get("group"),
            "about": preset.get("about"),
            "untested": preset.get("untested", False),
        }
        for preset in presets
    ]


@app.get("/api/presets/{name}")
def get_preset(name: str) -> dict:
    """One preset's contents, as saved.

    Args:
        name: the preset's name, any case.

    Returns:
        {"name", "effects": {bit: true / false}, "settings": {name: "text"}}.
    """
    with presets_lock:
        presets = read_presets()
    index = find_preset(presets, name)
    if index is None:
        raise no_such_preset(name)
    return presets[index]


class SaveBody(BaseModel):
    """The body of PUT /api/presets/{name}, which may be left out.

    {"group": "Clean"} puts the preset in that group, making the group if it
    is new. {"group": null} puts it in none. Left out: a replaced preset stays
    in its group, and a new one has none.
    """

    group: StrictStr | None = None


@app.put("/api/presets/{name}")
def save_preset(name: str, body: SaveBody | None = None) -> dict:
    """Save what the board holds now under this name (Q10.8: from the board).

    A preset with the same name in another case is replaced, in its place
    in the list, and takes the name as typed now; a new one goes at the
    end. The page asks before replacing one (Q10.9); the server doesn't.
    A replaced preset keeps its about, and its group unless the body gives
    one, but is no longer untested: saving over it means someone has tried it
    and adjusted it. A setting the board doesn't have (an older bitstream)
    isn't saved.

    Args:
        name: the name, 1 .. 30 letters, digits, spaces, - and _.
        body: the group to put it in (SaveBody), or None.

    Returns:
        The saved preset: {"name", "effects", "settings"}, and "group" and
        "about" if it has them.
    """
    check_preset_name(name)
    # Was a group given at all? {"group": null} was: it means "no group".
    group_given = body is not None and "group" in body.model_fields_set
    if group_given and body.group is not None:
        check_group_name(body.group)
    values = read_registers(["control", *PRESET_SETTINGS], frozenset(PRESET_SETTINGS))
    control = decode_bits(values["control"], fx.CONTROL_BITS)
    preset = {
        "name": name,
        "effects": {bit: control[bit] for bit in PRESET_BITS},
        "settings": {
            setting: setting_text(setting, values[setting])
            for setting in PRESET_SETTINGS
            if values[setting] is not None
        },
    }
    with presets_lock:
        presets = read_presets()
        index = find_preset(presets, name)
        if index is None:
            presets.append(preset)
        else:
            for key in ("group", "about"):
                if key in presets[index]:
                    preset[key] = presets[index][key]
            presets[index] = preset
        if group_given:
            if body.group is None:
                preset.pop("group", None)
            else:
                preset["group"] = spell_group(presets, body.group)
        write_presets(presets)
    return preset


def write_sound(raws: dict[str, int], effects: dict[str, bool]) -> list[str]:
    """Write settings, then the effect switches, in one go (Q10.6).

    In one "with board()", so the page's status poll can't read a
    half-loaded sound: the settings first, the control register last (the
    effects go on with their new settings already in place), with PC
    control on.

    Args:
        raws: {setting: 16-bit value}, written in this order.
        effects: {bit: on}; an effect bit that isn't here keeps its state.

    Returns:
        The settings this board doesn't have (an older bitstream): skipped.
    """
    skipped: list[str] = []
    with board() as p:
        for setting, raw in raws.items():
            try:
                write_register(p, fx.REGISTERS[setting].addr, raw)
            except fx.NakError:
                skipped.append(setting)
        reg = fx.REGISTERS["control"].addr
        control = fx.read_reg(p, reg)
        for bit in PRESET_BITS:
            if bit in effects:
                control = with_control_bit(control, bit, effects[bit])
        control = with_control_bit(control, "pc_control", True)
        write_register(p, reg, control)
    return skipped


@app.post("/api/defaults")
def load_defaults() -> dict:
    """Put every setting back to its power-on value, with every effect off.

    The values are fx.DEFAULTS (top's generics). Unlike a preset this
    includes out_gain. PC control stays on, so the page keeps working. The
    page's "Default" in the preset list; not a preset, so it can't be
    deleted or saved over (docs/webapp.md section 10).

    Returns:
        What GET /api/status returns, plus "not_on_board": [settings this
        board doesn't have, skipped].
    """
    raws = {name: fx.to_raw(fx.REGISTERS[name].fmt, text) for name, text in fx.DEFAULTS.items()}
    skipped = write_sound(raws, dict.fromkeys(PRESET_BITS, False))
    return {"not_on_board": skipped, **get_status()}


@app.post("/api/presets/{name}/load")
def load_preset(name: str) -> dict:
    """Write a preset to the board, then read everything back (Q10.6, Q10.7).

    Every value is converted (fx.to_raw) before the board is touched, so a
    bad value in the file stops the load with nothing changed. Then
    write_sound: the settings first, the effect switches last.

    Q10.3: a setting the preset doesn't have (saved before it existed) is
    left as the board has it; one the board doesn't have (an older
    bitstream, or a name fx.py doesn't know) is skipped. Both are listed.

    Args:
        name: the preset's name, any case.

    Returns:
        What GET /api/status returns (the page redraws from it), plus
        "preset": its name, "not_in_preset": [settings and effects left as
        they were], "not_on_board": [ones skipped].
    """
    with presets_lock:
        presets = read_presets()
    index = find_preset(presets, name)
    if index is None:
        raise no_such_preset(name)
    preset = presets[index]
    settings = preset.get("settings", {})
    effects = preset.get("effects", {})

    raws: dict[str, int] = {}
    not_on_board: list[str] = []
    for setting, text in settings.items():
        if setting not in PRESET_SETTINGS:
            not_on_board.append(setting)  # fx.py doesn't know it (or it's out_gain, by hand)
            continue
        try:
            raws[setting] = fx.to_raw(fx.REGISTERS[setting].fmt, str(text))
        except ValueError as err:
            raise HTTPException(
                status_code=400,
                detail={
                    "preset": preset["name"],
                    "register": setting,
                    "value": str(text),
                    "error": str(err),  # fx.py's own message
                    "hint": f"fix it in webapp/{PRESETS_FILE.name}, or save the preset again",
                },
            ) from err
    not_on_board += [bit for bit in effects if bit not in PRESET_BITS]
    not_in_preset = [s for s in PRESET_SETTINGS if s not in settings]
    not_in_preset += [bit for bit in PRESET_BITS if bit not in effects]

    not_on_board += write_sound(raws, effects)
    return {
        "preset": preset["name"],
        "not_in_preset": not_in_preset,
        "not_on_board": not_on_board,
        **get_status(),
    }


@app.delete("/api/presets/{name}")
def delete_preset(name: str) -> dict:
    """Delete a preset. The page asks first; git still has it if it was committed.

    Args:
        name: the preset's name, any case.

    Returns:
        {"deleted": its name as saved}.
    """
    with presets_lock:
        presets = read_presets()
        index = find_preset(presets, name)
        if index is None:
            raise no_such_preset(name)
        deleted = presets.pop(index)
        write_presets(presets)
    return {"deleted": deleted["name"]}


# --- Spectrum (docs/webapp.md section 12) ------------------------------------
# The FPGA stores 4096 samples in a row, the server reads them over the UART
# and works out the level of each frequency (model/spectrum.py). The page asks
# for one spectrum after another while its switch is on.

CAPTURE_WAIT_S = 0.09  # 4096 samples take 85 ms
CAPTURE_TRIES = 10  # then ask this often, 10 ms apart, before giving up
CHUNK_GAP_S = 0.002  # let go of the port between chunks, so a slider's write gets in
HUM_HZ = (50, 100, 150)  # what the hum notch cuts

# One capture at a time: a second page's start would overwrite the block the
# first is still reading.
spectrum_lock = threading.Lock()


def capture_samples() -> list[int]:
    """Have the FPGA capture a block, and read it.

    The port is locked for one command at a time, not the whole 0.8 s, so the
    sliders and switches still work in between.

    Returns:
        fx.CAPTURE_SAMPLES samples, -32768 .. 32767.

    Raises:
        HTTPException: 501 if the board has no capture block (NAK), 503 if it
            never says the block is ready, or doesn't answer.
    """
    with board() as p:
        try:
            fx.start_capture(p)
        except fx.NakError as err:
            raise HTTPException(
                status_code=501,
                detail={
                    "error": "this pedal can't send its samples yet",
                    "hint": "the capture block isn't in its bitstream",
                },
            ) from err
    time.sleep(CAPTURE_WAIT_S)
    for _try in range(CAPTURE_TRIES):
        with board() as p:
            ready = fx.capture_ready(p)
        if ready:
            break
        time.sleep(0.01)
    else:
        raise HTTPException(
            status_code=503,
            detail={
                "error": "the pedal didn't finish capturing its samples",
                "hint": "is audio running (the codec's clocks)?",
            },
        )
    samples: list[int] = []
    for chunk in range(fx.CAPTURE_SAMPLES // fx.CHUNK_SAMPLES):
        with board() as p:
            samples += fx.read_samples(p, chunk)
        time.sleep(CHUNK_GAP_S)
    return samples


@app.get("/api/spectrum")
def get_spectrum() -> dict:
    """Capture a block and return its spectrum.

    Returns:
        {"step_hz": Hz from one level to the next, "levels": dBFS from 0 Hz
        up, "loudest": {"hz", "level"} above 20 Hz, "hum": [{"hz", "level"}]
        at HUM_HZ, "made_up": True from the fake FPGA (not real sound)}.
    """
    with spectrum_lock:
        samples = capture_samples()
    levels = spectrum.to_dbfs(spectrum.amplitudes(np.array(samples) / 32768))
    step = spectrum.FS / len(samples)

    def near(hz: float) -> float:
        """The level at a frequency: the higher of the two bins it lies between."""
        low = int(hz / step)
        return round(float(levels[low : low + 2].max()), 1)

    first = int(20 / step) + 1  # below 20 Hz can't be heard
    loudest = first + int(levels[first:].argmax())
    return {
        "step_hz": step,
        "levels": levels.round(1).tolist(),
        "loudest": {"hz": round(loudest * step), "level": round(float(levels[loudest]), 1)},
        "hum": [{"hz": hz, "level": near(hz)} for hz in HUM_HZ],
        "made_up": type(port).__name__ == "FakeFpga",
    }


# --- Live state over a WebSocket (docs/webapp.md section 11) ----------------
# The board can't tell the PC anything by itself (the UART only answers), so
# the server still polls it, but once for every page, and pushes the status
# to each page over its WebSocket (Q11.1). The loop runs only while at least
# one page is connected (Q11.2). Writes stay PUT / POST (Q11.4); each one
# wakes the loop to read and push at once.

LIVE_POLL_S = 0.2  # live + control registers this often (a board switch shows in 1/5 s)
SETTINGS_POLL_S = 1.0  # every setting this often (they only change by a write)
KEEPALIVE_S = 5.0  # push at least this often, changed or not (Q11.7)
TOKEN_WAIT_S = 5.0  # the page's first message (the token) must come within this (Q11.6)

# Close codes: 4000 .. 4999 are free for an application's own use. The page
# tells them apart: 4401 shows the token box.
CLOSE_REFUSED = 4403  # wrong Host or Origin (Q11.5)
CLOSE_WRONG_TOKEN = 4401  # wrong, missing or late token (Q11.6)


class LivePage:
    """One connected page: the newest message waiting for it.

    Only the newest waits (a slow phone skips the in-between ones, as the
    sliders do with their PUTs): offer() replaces it, send_all() sends it.
    """

    def __init__(self) -> None:
        """Start with nothing to send."""
        self.newest: str | None = None
        self.waiting = asyncio.Event()

    def offer(self, text: str) -> None:
        """Hand the page a new message (replacing one not yet sent).

        Args:
            text: the JSON message.
        """
        self.newest = text
        self.waiting.set()

    async def send_all(self, websocket: WebSocket) -> None:
        """Send each newest message as it comes, until the connection fails.

        Args:
            websocket: this page's connection.
        """
        while True:
            await self.waiting.wait()
            self.waiting.clear()
            await websocket.send_text(self.newest)


live_pages: set[LivePage] = set()
live_task: asyncio.Task | None = None  # the poll loop, while it runs
live_loop: asyncio.AbstractEventLoop | None = None  # the event loop it runs on
live_wake: asyncio.Event | None = None  # set by a write: read and push now
last_message: str | None = None  # the last message pushed, for a page that joins


def wake_live_loop() -> None:
    """Tell the poll loop a write happened, so every page hears about it now.

    Called from the endpoints' threads (they are plain def, Q11.10), so it
    goes through call_soon_threadsafe: an asyncio.Event may only be set
    from its own event loop's thread.
    """
    loop, wake = live_loop, live_wake
    if loop is not None and wake is not None and not loop.is_closed():
        loop.call_soon_threadsafe(wake.set)


def read_live_and_control() -> tuple[int, int, dict[str, int | None]]:
    """Read just the live and control registers and the meters (the 200 ms poll).

    The meters (the compressor's gain reduction) go with the live bits, not
    the 1 s settings: they move with the playing.

    Returns:
        (live, control, {meter name: raw, or None if the board lacks it}).
    """
    values, _writes = read_registers_counted(["live", "control", *fx.METERS], frozenset(fx.METERS))
    return values["live"], values["control"], values


def error_message(err: Exception) -> dict:
    """A failed read as a message for the pages (Q11.9): the 503's own words.

    Args:
        err: what the read raised.

    Returns:
        {"error": ..., "hint": ...}.
    """
    if isinstance(err, HTTPException) and isinstance(err.detail, dict):
        return {"error": err.detail.get("error", str(err)), "hint": err.detail.get("hint", "")}
    return {"error": f"server error: {err!r}", "hint": "see the server's window"}


async def live_poll_loop() -> None:
    """Poll the board and push to every connected page, until the last page goes.

    Every LIVE_POLL_S: the live and control registers. Every
    SETTINGS_POLL_S, or at once after a write: the whole status. A page is
    sent the status when it changed, or KEEPALIVE_S after the last push.
    Each board read runs in a thread (asyncio.to_thread) under port_lock,
    so this loop never waits on the UART itself (Q11.10).
    """
    global last_message
    status: dict | None = None  # the last full status read
    last_full = last_push = float("-inf")
    full_now = True
    while live_pages:
        now = time.monotonic()
        try:
            if full_now or status is None or now - last_full >= SETTINGS_POLL_S:
                status = await asyncio.to_thread(get_status)
                last_full = now
            else:
                live, control, meters = await asyncio.to_thread(read_live_and_control)
                # Fresh switches and meters, the settings as last read.
                # "writes" stays the full read's count: the settings are
                # that old (Q11.8).
                status = {
                    **status,
                    "live": decode_bits(live, fx.LIVE_BITS),
                    "control": decode_bits(control, fx.CONTROL_BITS),
                    "meters": shown_meters(meters),
                }
            message = status
        except Exception as err:  # noqa: BLE001 (any failure goes to the pages, the loop keeps going)
            status = None  # read everything again next time
            message = error_message(err)
        text = json.dumps(message)
        if text != last_message or now - last_push >= KEEPALIVE_S:
            last_message = text
            last_push = now
            for page in live_pages:
                page.offer(text)
        full_now = False
        try:
            await asyncio.wait_for(live_wake.wait(), LIVE_POLL_S)
            live_wake.clear()
            full_now = True  # a write: the settings may have changed
        except TimeoutError:
            pass
    last_message = None  # the next page to come gets a fresh read, not this


def websocket_refusal(websocket: WebSocket) -> str | None:
    """Check a WebSocket's Host and Origin before accepting it (Q11.5).

    The http middleware (check_request) doesn't see WebSockets, so the Host
    check is done here too. And a browser lets any web site open a
    WebSocket to any address, sending the site's own address as Origin:
    only the page this server serves may connect.

    Args:
        websocket: the connection asked for.

    Returns:
        Why it is refused, or None if it may connect.
    """
    host_header = websocket.headers.get("host", "")
    if host_name_only(host_header) not in allowed_hosts:
        return f"not addressed to this server ({host_header!r})"
    origin = websocket.headers.get("origin", "")
    if not is_own_page(origin, host_header):
        return f"opened by another site ({origin!r}), not this server's page"
    return None


async def drain(websocket: WebSocket) -> None:
    """Read (and ignore) anything the page sends, so a closed page is noticed.

    Args:
        websocket: this page's connection.
    """
    while True:
        await websocket.receive_text()


@app.websocket("/ws")
async def live_websocket(websocket: WebSocket) -> None:
    """Push the pedal's status to the page as it changes (docs/webapp.md section 11).

    The page connects, sends {"token": "..."} as its first message (Q11.6;
    "" without --lan), then gets messages only: a status (GET
    /api/status's shape) when something changes and at least every
    KEEPALIVE_S, or {"error", "hint"} while the board fails (Q11.9).

    Args:
        websocket: the connection.
    """
    global live_task, live_loop, live_wake
    refusal = websocket_refusal(websocket)
    if refusal is not None:
        await websocket.close(code=CLOSE_REFUSED, reason=refusal)
        return
    await websocket.accept()
    try:
        first = await asyncio.wait_for(websocket.receive_json(), TOKEN_WAIT_S)
    except (TimeoutError, ValueError, WebSocketDisconnect):  # none in time, not JSON, gone
        first = None
    token = first.get("token") if isinstance(first, dict) else None
    if lan_token is not None and not (
        isinstance(token, str) and secrets.compare_digest(token.encode(), lan_token.encode())
    ):
        await websocket.close(code=CLOSE_WRONG_TOKEN, reason="wrong token")
        return
    if first is None:  # no first message at all: not the page
        await websocket.close(code=CLOSE_WRONG_TOKEN, reason='send {"token": ...} first')
        return

    page = LivePage()
    live_pages.add(page)
    if last_message is not None:
        page.offer(last_message)  # something to show at once
    # A new loop if none runs, or the last one ran on an event loop that has
    # since closed (each test's TestClient has its own).
    if live_task is None or live_task.done() or live_loop is not asyncio.get_running_loop():
        live_loop = asyncio.get_running_loop()
        live_wake = asyncio.Event()
        live_task = asyncio.create_task(live_poll_loop())
    else:
        live_wake.set()  # a fresh read for the new page
    sender = asyncio.create_task(page.send_all(websocket))
    receiver = asyncio.create_task(drain(websocket))
    try:
        await asyncio.wait({sender, receiver}, return_when=asyncio.FIRST_COMPLETED)
    finally:
        live_pages.discard(page)
        sender.cancel()
        receiver.cancel()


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


def take_pc_control() -> None:
    """Turn PC control on at start-up (control bit 7), unless --switches.

    Decided 2026-12-15 (docs/webapp.md Q6.4): the server starts in charge,
    so the page's effect switches work straight away. Only bit 7 changes:
    the effect bits stay as they are (after a reset all 0, so the pedal
    goes clean until an effect is turned on). The board's own switches
    stop counting until PC control is turned off again (the page's
    toggle, or --switches next time). A board that doesn't answer gets a
    warning, not a stop: the page shows the problem too.
    """
    reg = fx.REGISTERS["control"].addr
    try:
        with port_lock:
            old = fx.read_reg(port, reg)
            write_register(port, reg, with_control_bit(old, "pc_control", True))
            after = fx.read_reg(port, reg)  # read back: what the board really holds
    except (RuntimeError, OSError) as err:
        print(f"WARNING: couldn't turn PC control on: {err}")
        return
    if decode_bits(after, fx.CONTROL_BITS)["pc_control"]:
        print("PC control on: the page's switches decide (--switches keeps the board's)")
    else:
        print(f"WARNING: PC control didn't stick (control reads 0x{after:04X})")


def open_to_lan() -> None:
    """Get ready for --lan: allow the PC's own addresses, make a token, print how to connect.

    Sets allowed_hosts and lan_token. Stops the server with a message if the
    PC has no network address (nothing the phone could reach).
    """
    global lan_token  # the module's token, checked by check_request

    addresses = lan_addresses()
    if not addresses:
        sys.exit(
            "--lan: this PC has no network address (only 127.0.0.1), so the phone has "
            "nothing to connect to. Is the PC on the Wi-Fi / Ethernet? Without --lan the "
            "page still works on this PC."
        )
    hostname = socket.gethostname().lower()
    # The PC's name too, e.g. http://yoga-laptop.local:8000: the iPhone can
    # find a Windows PC by its name + ".local" (mDNS), handy if the router
    # gives the PC a new address one day.
    allowed_hosts.update(addresses)
    allowed_hosts.update({hostname, f"{hostname}.local"})
    lan_token = make_token()

    first = f"http://{addresses[0]}:8000/#token={lan_token}"
    print("=" * 70)
    print("--lan: listening on the home network too. On the phone (same Wi-Fi), open")
    for address in addresses:
        print(f"    http://{address}:8000/#token={lan_token}")
    print(f"or http://{addresses[0]}:8000 and type the token: {lan_token}")
    print(f"On this PC: http://127.0.0.1:8000/#token={lan_token}")
    print("(A new token every start. Windows firewall asks once: tick Private only.)")
    print("(The request log is off with --lan, so this stays on screen.)")
    print(f"Scan with the iPhone's camera (it holds {addresses[0]}):")
    code = qrcode.QRCode(border=2)
    code.add_data(first)
    drawing = io.StringIO()  # drawn into text first, then printed in one go
    # invert=True: drawn for a dark terminal (Windows Terminal's default),
    # where "█" shows light, so the code's dark squares are spaces. On a
    # light terminal it comes out as a negative; the iPhone camera usually
    # reads that too.
    code.print_ascii(out=drawing, invert=True)
    try:
        print(drawing.getvalue(), end="")
    except UnicodeEncodeError:
        # The block characters need a UTF-8 terminal; output sent to a file
        # on Windows may not be one. The addresses above still work.
        print("(couldn't draw the QR code in this terminal: use the address above)")
    print("=" * 70)


def main() -> None:
    """Open the port (or the fake FPGA) and run the server (this PC only, or --lan)."""
    global port  # main() sets the module's port, used by every request

    parser = argparse.ArgumentParser(description="Web app for the guitar-fx pedal.")
    parser.add_argument("--port", help="the Arty's COM port (default: found by its USB IDs)")
    parser.add_argument("--fake", action="store_true", help="use the fake FPGA (no board)")
    parser.add_argument(
        "--lan",
        action="store_true",
        help="also listen on the home network (for the phone), with a token; default: this PC only",
    )
    parser.add_argument(
        "--switches",
        action="store_true",
        help="leave the board's switches in charge (default: turn PC control on at start-up)",
    )
    args = parser.parse_args()

    if args.fake:
        from fake_fpga import FakeFpga  # one fake for the whole run: writes are kept

        port = FakeFpga()
    else:
        port = fx.open_port(args.port)  # --port, or the Arty found by its USB IDs

    check_version()
    if not args.switches:
        take_pc_control()

    if args.lan:
        open_to_lan()
        # 0.0.0.0: answer on every address this PC has (the Wi-Fi one too).
        host = "0.0.0.0"
    else:
        # 127.0.0.1: only this PC can open the page (docs/webapp.md Q1.2).
        host = "127.0.0.1"
    # access_log: uvicorn prints one line per request. With --lan it is
    # off: dragging a slider sends many requests a second, which would
    # scroll the token and QR code off the screen.
    uvicorn.run(app, host=host, port=8000, access_log=not args.lan)


if __name__ == "__main__":
    main()
