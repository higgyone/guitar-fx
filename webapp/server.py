r"""Web app for the guitar-fx pedal: a FastAPI server between the browser and the board.

Spec: docs/webapp.md. The server is the only program that talks to the
board's COM port while it runs (fx.py and record_effects.py can't use the
port at the same time). It imports model/fx.py as a library, so the
register table and the conversions exist in one place only.

Run (repo root, PowerShell):
    .venv\Scripts\python webapp\server.py --fake          (no board: fake FPGA)
    .venv\Scripts\python webapp\server.py --port COM15    (the Arty)
then open http://127.0.0.1:8000 in a browser. http://127.0.0.1:8000/docs
lists every endpoint and lets you try them by hand.

Endpoints so far (docs/webapp.md section 4):
    GET /api/registers          the register list (name, number, format)
    GET /api/registers/{name}   one register, read from the board
    GET /api/status             what the pedal is doing: version, live bits, every setting

Still to do (docs/webapp.md section 8):
    - PUT /api/registers/{name} (needs the Register dataclass with read_only in fx.py)
    - values as numbers + units, rounded (Q4.3), instead of fx.py's text
    - find the Arty's COM port by its USB IDs (Q3.2), --port as the override

Plumbing, not DSP: written by Claude (CLAUDE.md allows non-DSP tooling).
"""

import argparse
import sys
import threading
from pathlib import Path

import uvicorn
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

# fx.py and fake_fpga.py live in model/, which isn't a Python package: put
# that folder on the import path so "import fx" finds them, the same way
# fx.py itself does "from fake_fpga import FakeFpga".
REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "model"))

import fx  # noqa: E402 (must come after the sys.path line above)

STATIC_DIR = Path(__file__).resolve().parent / "static"

# The live register (0x10), bit by bit (docs/uart.md, ctrl_regs v4).
# name: bit number. "on" bits say what is really running, after the
# switches / PC choice; "sw" bits are the board's switches.
LIVE_BITS = {
    "distortion_on": 0,
    "soft_clip": 1,  # 1 = soft clip, 0 = hard clip
    "tremolo_on": 2,
    "tone_on": 3,
    "sw0": 4,
    "sw1": 5,
    "sw2": 6,
    "pc_control": 7,  # 1 = the PC decides, 0 = the switches decide
    "sw3": 8,
    "delay_on": 9,
    "mod_delay_on": 10,
}

# The settings shown by /api/status, in signal order (as fx.py status).
SETTINGS = [
    "out_gain",
    "drive_gain",
    "threshold",
    "tremolo_depth",
    "tremolo_rate",
    "mod_rate",
    "mod_base",
    "mod_depth",
    "mod_feedback",
    "mod_mix",
    "delay_time",
    "delay_feedback",
    "delay_mix",
]

app = FastAPI(title="guitar-fx")

# Set once at start-up by main(): the open serial port, or the fake FPGA.
port: fx.Port | None = None

# One lock round every use of the port (docs/webapp.md Q5.2). The UART
# protocol is one command at a time, but FastAPI runs requests at the same
# time; whoever holds the lock talks to the board, everyone else waits.
port_lock = threading.Lock()


def read_register(name: str) -> int:
    """Read one register from the board, by name.

    Args:
        name: a key of fx.REGISTERS, e.g. "delay_time".

    Returns:
        The register's raw 16-bit value.

    Raises:
        HTTPException: 404 if there is no such register, 503 if the board
            doesn't answer (or no port is open).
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
    if port is None:
        raise HTTPException(
            status_code=503,
            detail={
                "error": "no COM port is open",
                "hint": "start the server with --port or --fake",
            },
        )
    reg, _fmt = fx.REGISTERS[name]
    try:
        with port_lock:  # nobody else uses the port until this block ends
            return fx.read_reg(port, reg)
    except RuntimeError as err:  # send_command gave up: no reply after its retries
        raise HTTPException(
            status_code=503,
            detail={
                "register": name,
                "error": str(err),  # fx.py's own message, not reworded
                "hint": "is the Arty plugged in, and programmed with the guitar-fx bitstream?",
            },
        ) from err


@app.get("/api/registers")
def list_registers() -> list[dict]:
    """List every register: name, number and format (so the page can build itself)."""
    return [
        {"name": name, "number": f"0x{reg:02X}", "format": fmt}
        for name, (reg, fmt) in fx.REGISTERS.items()
    ]


@app.get("/api/registers/{name}")
def get_register(name: str) -> dict:
    """Read one register from the board.

    Args:
        name: the register, e.g. "tremolo_rate".

    Returns:
        The register's name, raw value and fx.py's text for it.
    """
    raw = read_register(name)
    _reg, fmt = fx.REGISTERS[name]
    return {"register": name, "raw": raw, "text": fx.from_raw(fmt, raw)}


@app.get("/api/status")
def get_status() -> dict:
    """Read what the pedal is doing: version, live bits and every setting.

    Returns:
        {"version": n, "live": {bit name: true / false}, "settings": {name: {raw, text}}}.
    """
    version = read_register("version")
    live = read_register("live")
    settings = {}
    for name in SETTINGS:
        raw = read_register(name)
        _reg, fmt = fx.REGISTERS[name]
        settings[name] = {"raw": raw, "text": fx.from_raw(fmt, raw)}
    return {
        "version": version,
        "live": {bit_name: bool(live & (1 << bit)) for bit_name, bit in LIVE_BITS.items()},
        "settings": settings,
    }


@app.get("/")
def index() -> FileResponse:
    """Serve the page."""
    return FileResponse(STATIC_DIR / "index.html")


# Everything else in webapp/static (app.js, pico.min.css) at /static/...
app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")


def main() -> None:
    """Open the port (or the fake FPGA) and run the server on this PC only."""
    global port  # main() sets the module's port, used by every request

    parser = argparse.ArgumentParser(description="Web app for the guitar-fx pedal.")
    parser.add_argument("--port", default="COM5", help="the Arty's COM port")
    parser.add_argument("--fake", action="store_true", help="use the fake FPGA (no board)")
    args = parser.parse_args()

    if args.fake:
        from fake_fpga import FakeFpga  # one fake for the whole run: writes are kept

        port = FakeFpga()
    else:
        import serial
        from serial.tools import list_ports

        try:
            port = serial.Serial(args.port, fx.BAUD, timeout=fx.REPLY_TIMEOUT_S)
        except serial.SerialException as err:
            found = [p.device for p in list_ports.comports()]
            raise SystemExit(
                f"error: can't open {args.port}. Ports on this PC: "
                f"{', '.join(found) or 'none (is the Arty plugged in?)'}. "
                f"Pick one with --port, or use --fake."
            ) from err

    # 127.0.0.1: only this PC can open the page (docs/webapp.md Q1.2).
    uvicorn.run(app, host="127.0.0.1", port=8000)


if __name__ == "__main__":
    main()
