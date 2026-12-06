r"""Tests for webapp/server.py, run against the fake FPGA (no board needed).

Run (repo root, PowerShell):
    .venv\Scripts\python -m pytest webapp -v

Each test calls the API through FastAPI's TestClient: it sends real HTTP
requests to the app in memory, with no browser and no server running.
The `fake` fixture gives every test a fresh fake FPGA (the ctrl_regs
defaults), so the tests don't affect each other.

Written by Claude (test plumbing, as CLAUDE.md allows testbenches).
"""

import sys
from collections.abc import Iterator
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

# server.py and fx.py / fake_fpga.py are in two folders that aren't Python
# packages: put both on the import path (server.py adds model/ itself).
sys.path.insert(0, str(Path(__file__).resolve().parent))

import server  # noqa: E402 (must come after the sys.path line above)

from fake_fpga import ACK, FakeFpga  # noqa: E402 (model/ is on the path once server is imported)

client = TestClient(server.app)


@pytest.fixture(autouse=True)
def fake() -> Iterator[FakeFpga]:
    """Give each test a fresh fake FPGA as the server's port, and remove it afterwards.

    Yields:
        The fake, so a test can look inside it or make it misbehave.
    """
    board = FakeFpga()
    server.port = board
    yield board
    server.port = None
    assert not server.port_lock.locked(), "a test left the port lock held"


class DeadPort:
    """A port whose USB cable has been pulled: pyserial raises on every write."""

    def write(self, data: bytes) -> int:
        """Fail as pyserial does when the device has gone."""
        import serial

        raise serial.SerialException("ClearCommError failed (PermissionError(13))")

    def read(self, size: int) -> bytes:
        """Never reached: write fails first."""
        return b""


class SilentPort:
    """A port with nothing answering (wrong bitstream, board off): reads time out."""

    def write(self, data: bytes) -> int:
        """Accept the bytes; nobody listens."""
        return len(data)

    def read(self, size: int) -> bytes:
        """Time out: nothing came back."""
        return b""


# --- GET /api/registers --------------------------------------------------------


def test_register_list_has_every_register() -> None:
    """The list names every register in fx.REGISTERS, with its number."""
    reply = client.get("/api/registers")
    assert reply.status_code == 200
    names = [r["name"] for r in reply.json()]
    assert names == list(server.fx.REGISTERS)
    delay_time = next(r for r in reply.json() if r["name"] == "delay_time")
    assert delay_time["number"] == "0x06"


# --- GET /api/registers/{name} -------------------------------------------------


def test_read_one_register() -> None:
    """A register reads the fake's default: delay 12000 samples = 250 ms."""
    reply = client.get("/api/registers/delay_time")
    assert reply.status_code == 200
    assert reply.json()["raw"] == 12000
    assert reply.json()["text"] == "250.000 ms"


def test_unknown_register_is_404_and_never_reaches_the_board(fake: FakeFpga) -> None:
    """An unknown name is refused by the server itself, with a verbose reply."""
    reply = client.get("/api/registers/reverb_size")
    assert reply.status_code == 404
    detail = reply.json()["detail"]
    assert detail["register"] == "reverb_size"
    assert "reverb_size" in detail["error"]
    assert detail["hint"]
    assert fake.commands == 0  # nothing was sent to the board


def test_lost_reply_is_retried(fake: FakeFpga) -> None:
    """fx.py's retry still works through the server: a lost reply is sent again."""
    fake.lose_next_reply()
    reply = client.get("/api/registers/version")
    assert reply.status_code == 200
    assert reply.json()["raw"] == 4
    assert fake.commands == 2  # the first try, then the retry


# --- Board problems: 503 -------------------------------------------------------


def test_no_port_open_is_503() -> None:
    """With no port (main() never ran), every board request is a clear 503."""
    server.port = None
    reply = client.get("/api/status")
    assert reply.status_code == 503
    assert "no COM port" in reply.json()["detail"]["error"]


def test_board_not_answering_is_503() -> None:
    """Nothing answers: fx.py gives up after its tries, the server says 503."""
    server.port = SilentPort()
    reply = client.get("/api/registers/version")
    assert reply.status_code == 503
    assert "no reply" in reply.json()["detail"]["error"]  # fx.py's own message


def test_pulled_cable_is_503_not_500() -> None:
    """A pyserial SerialException becomes a verbose 503 (code review item 1)."""
    server.port = DeadPort()
    reply = client.get("/api/status")
    assert reply.status_code == 503
    assert "unplugged" in reply.json()["detail"]["hint"]


# --- GET /api/status -----------------------------------------------------------


def test_status_after_reset() -> None:
    """Status shows the fake's defaults: version 4, switches in charge, nothing on."""
    reply = client.get("/api/status")
    assert reply.status_code == 200
    status = reply.json()
    assert status["version"] == 4
    assert status["live"]["pc_control"] is False
    assert not any(status["control"].values())
    assert status["settings"]["tremolo_rate"]["text"] == "5.0011 Hz"


def test_status_takes_the_lock_once(fake: FakeFpga, monkeypatch: pytest.MonkeyPatch) -> None:
    """All of status's reads happen inside one lock: one snapshot (code review item 3)."""
    times = 0
    real_board = server.board

    def counting_board() -> object:
        nonlocal times
        times += 1
        return real_board()

    monkeypatch.setattr(server, "board", counting_board)
    assert client.get("/api/status").status_code == 200
    assert times == 1


# --- PUT /api/control/{bit} ----------------------------------------------------


def test_pc_control_on() -> None:
    """Turning PC control on sets bit 7 and reads it back."""
    reply = client.put("/api/control/pc_control", json={"on": True})
    assert reply.status_code == 200
    assert reply.json()["raw"] == 0x80
    assert reply.json()["control"]["pc_control"] is True


def test_one_bit_changes_and_the_others_stay() -> None:
    """The read-modify-write touches only its own bit (Q4.4)."""
    client.put("/api/control/pc_control", json={"on": True})
    client.put("/api/control/delay", json={"on": True})
    client.put("/api/control/tremolo", json={"on": True})
    assert client.put("/api/control/tremolo", json={"on": False}).json()["raw"] == 0x90
    # 0x90 = PC control (bit 7) + delay (bit 4): both still on, tremolo off.


def test_delay_only_runs_under_pc_control() -> None:
    """The delay has no board switch: its bit counts only with PC control on."""
    client.put("/api/control/delay", json={"on": True})
    assert client.get("/api/status").json()["live"]["delay_on"] is False
    client.put("/api/control/pc_control", json={"on": True})
    assert client.get("/api/status").json()["live"]["delay_on"] is True


def test_unknown_control_bit_is_404(fake: FakeFpga) -> None:
    """An unknown bit is refused before the board, and the reply lists the real ones."""
    reply = client.put("/api/control/reverb", json={"on": True})
    assert reply.status_code == 404
    assert "tremolo" in reply.json()["detail"]["hint"]
    assert fake.commands == 0


@pytest.mark.parametrize("body", [{"on": "yes"}, {"on": 1}, {"onn": True}, {}])
def test_bad_body_is_422(body: dict) -> None:
    """Only a real JSON true / false is accepted (StrictBool); FastAPI sends the 422."""
    assert client.put("/api/control/tone", json=body).status_code == 422


# --- Known bug, for the user to fix in fx.py -----------------------------------


@pytest.mark.xfail(
    strict=True,
    reason="fx.send_command doesn't clear the receive buffer yet (docs/webapp.md section 8)",
)
def test_late_reply_does_not_shift_later_reads(fake: FakeFpga) -> None:
    """A reply that arrived after fx.py stopped waiting must not be taken as the next answer.

    Expected to FAIL until send_command clears the receive buffer first.
    strict=True: when your fix makes it pass, pytest reports it ("XPASS")
    as a failure, to remind you to delete this xfail marker.
    """
    fake._tx += bytes([ACK, 0x12, 0x34])  # a late reply left in the buffer
    assert client.get("/api/registers/version").json()["raw"] == 4
