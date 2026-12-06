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
losing a reply on purpose) are skipped. The control register is saved
before each test, cleared, and written back afterwards, so the pedal ends
as it started.

Written by Claude (test plumbing).
"""

import sys
from collections.abc import Iterator
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import server  # noqa: E402 (must come after the sys.path line above)

from fake_fpga import FakeFpga  # noqa: E402 (model/ is on the path once server is imported)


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

    port = serial.Serial(name, server.fx.BAUD, timeout=server.fx.REPLY_TIMEOUT_S)
    yield port
    port.close()


@pytest.fixture(autouse=True)
def port_under_test(board_port: object | None) -> Iterator[object]:
    """Give each test the port to use: a fresh fake FPGA, or the real board.

    Real board: save the control register, clear it (switches in charge,
    nothing on: the same start as a fresh fake), and write it back after
    the test.

    Args:
        board_port: the board's open port, or None for the fake.

    Yields:
        The port the server is using for this test.
    """
    if board_port is None:
        port = FakeFpga()
        server.port = port
        yield port
    else:
        server.port = board_port
        control_reg, _fmt = server.fx.REGISTERS["control"]
        saved = server.fx.read_reg(board_port, control_reg)
        server.fx.write_reg(board_port, control_reg, 0)
        yield board_port
        server.fx.write_reg(board_port, control_reg, saved)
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
