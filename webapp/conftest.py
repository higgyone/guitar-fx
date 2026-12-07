r"""pytest set-up for the web app tests: the fake FPGA, or the real board.

pytest reads this file by itself before the tests in this folder.

    .venv\Scripts\python -m pytest webapp -v                  fake FPGA (default)
    .venv\Scripts\python -m pytest webapp -v --board COM15    the real Arty

Why the board option: the tests only prove the server agrees with
fake_fpga.py. If ctrl_regs changes and the fake doesn't, every fake test
still passes. Run with --board after each new bitstream (like top_tb):
a test that passes on the fake but fails on the board means the fake and
the FPGA have drifted apart.

On the board, tests that need the fake's insides (its command counter,
losing a reply on purpose) are skipped. Every writable register is saved
before each test; control is cleared (the same start as a fresh fake);
afterwards every setting except control is checked to be unchanged (a
test that wrote one by mistake fails), and all of them are written back,
so the pedal ends as it started. If the board is unplugged during the
put-back, the saved values are printed so you can restore them by hand.

Written by Claude (test plumbing).
"""

import sys
from collections.abc import Iterator
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import server  # noqa: E402 (must come after the sys.path line above)

from fake_fpga import FakeFpga  # noqa: E402 (model/ is on the path once server is imported)


def pytest_configure(config: pytest.Config) -> None:
    """Register the writes_settings marker (so pytest doesn't warn it is unknown).

    Args:
        config: pytest's configuration.
    """
    config.addinivalue_line(
        "markers",
        "writes_settings: the test changes settings on purpose (on the board, "
        "the changed-settings check is skipped; they are still put back)",
    )


def pytest_addoption(parser: pytest.Parser) -> None:
    """Add --board COMx to pytest's command line.

    Args:
        parser: pytest's command-line parser.
    """
    parser.addoption(
        "--board",
        metavar="COMx",
        default=None,
        help="run against the real Arty on this COM port instead of the fake FPGA",
    )


@pytest.fixture(scope="session")
def board_port(request: pytest.FixtureRequest) -> Iterator[object | None]:
    """Open the board's COM port once for the whole run (None when using the fake).

    Args:
        request: pytest's view of the run (gives the --board value).

    Yields:
        The open serial port, or None for the fake FPGA.
    """
    name = request.config.getoption("--board")
    if name is None:
        yield None
        return
    import serial
    from serial.tools import list_ports

    try:
        port = serial.Serial(name, server.fx.BAUD, timeout=server.fx.REPLY_TIMEOUT_S)
    except serial.SerialException as err:
        found = [p.device for p in list_ports.comports()]
        # Stop the whole run with one clear message, not one error per test.
        pytest.exit(f"can't open {name}: {err}. Ports on this PC: {', '.join(found) or 'none'}")
    yield port
    port.close()


# The registers a test could change on the real board: everything but the
# read-only ones.
WRITABLE = [name for name, register in server.fx.REGISTERS.items() if not register.read_only]


def read_writable(port: object) -> dict[str, int]:
    """Read every writable register from the board.

    Args:
        port: the board's open port.

    Returns:
        {name: raw value}.
    """
    return {name: server.fx.read_reg(port, server.fx.REGISTERS[name].addr) for name in WRITABLE}


def write_back(port: object, saved: dict[str, int]) -> None:
    """Write saved values back to the board; if that fails, print them for a by-hand restore.

    Args:
        port: the board's open port.
        saved: {name: raw value} from read_writable.
    """
    try:
        for name, value in saved.items():
            server.fx.write_reg(port, server.fx.REGISTERS[name].addr, value)
    except (RuntimeError, OSError) as err:
        print(f"\nCOULDN'T PUT THE PEDAL BACK ({err}). Restore by hand with fx.py:")
        for name, value in saved.items():
            print(f"    fx.py write {name} 0x{value:04X}")
        raise


@pytest.fixture(autouse=True)
def port_under_test(board_port: object | None, request: pytest.FixtureRequest) -> Iterator[object]:
    """Give each test the port to use: a fresh fake FPGA, or the real board.

    Real board: save every writable register, clear control (switches in
    charge, nothing on: the same start as a fresh fake). After the test,
    check no setting other than control changed (unless the test is marked
    writes_settings), then write them all back.

    Args:
        board_port: the board's open port, or None for the fake.
        request: pytest's view of this test (gives its markers).

    Yields:
        The port the server is using for this test.
    """
    if board_port is None:
        port = FakeFpga()
        server.port = port
        yield port
    else:
        server.port = board_port
        saved = read_writable(board_port)
        server.fx.write_reg(board_port, server.fx.REGISTERS["control"].addr, 0)
        yield board_port
        server.port = board_port  # some tests swap the port; check the real board
        try:
            after = read_writable(board_port)
            changed = [n for n in WRITABLE if n != "control" and after[n] != saved[n]]
        finally:
            write_back(board_port, saved)
        if request.node.get_closest_marker("writes_settings") is None:
            assert not changed, f"the test changed these settings on the board: {changed}"
    server.port = None
    assert not server.port_lock.locked(), "a test left the port lock held"


@pytest.fixture
def fake(port_under_test: object) -> FakeFpga:
    """The fake FPGA, for tests that look inside it; skips the test on the real board.

    Args:
        port_under_test: this test's port.

    Returns:
        The fake FPGA.
    """
    if not isinstance(port_under_test, FakeFpga):
        pytest.skip("needs the fake FPGA (looks inside it)")
    return port_under_test
