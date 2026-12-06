r"""Tests for webapp/server.py, on the fake FPGA (default) or the real board.

Run (repo root, PowerShell):
    .venv\Scripts\python -m pytest webapp -v                  fake FPGA, no board
    .venv\Scripts\python -m pytest webapp -v --board COM15    the real Arty

Each test calls the API through FastAPI's TestClient: it sends real HTTP
requests to the app in memory, with no browser and no server running.
conftest.py (pytest reads it by itself) gives every test its port: a
fresh fake FPGA, or the real board with its control register saved and
put back. Tests that take the `fake` argument look inside the fake, so
they are skipped on the board.

Written by Claude (test plumbing, as CLAUDE.md allows testbenches).
"""

import pytest
import server
from fastapi.testclient import TestClient

from fake_fpga import ACK, FakeFpga

client = TestClient(server.app)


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
    """A register reads back as a raw value and fx.py's text, in ms for a delay."""
    reply = client.get("/api/registers/delay_time")
    assert reply.status_code == 200
    assert 1 <= reply.json()["raw"] <= 0x7FFF
    assert reply.json()["text"].endswith(" ms")


def test_version_matches_fx() -> None:
    """The board (or the fake) is the ctrl_regs version fx.py is written for.

    On the board: fails if the flash holds an older bitstream. On the fake:
    fails if fx.EXPECTED_VERSION was bumped but fake_fpga.py wasn't.
    """
    status = client.get("/api/status").json()
    assert status["version"] == server.fx.EXPECTED_VERSION
    assert status["version_ok"] is True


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


def test_status_after_reset(fake: FakeFpga) -> None:
    """Status shows the fake's defaults: switches in charge, nothing on, 5 Hz tremolo."""
    reply = client.get("/api/status")
    assert reply.status_code == 200
    status = reply.json()
    assert status["live"]["pc_control"] is False
    assert not any(status["control"].values())
    assert status["settings"]["tremolo_rate"]["text"] == "5.0011 Hz"
    assert status["settings"]["delay_time"]["raw"] == 12000  # 250 ms


def test_status_takes_the_lock_once(monkeypatch: pytest.MonkeyPatch) -> None:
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
    """The read-modify-write touches only its own bit (Q4.4). Control starts at 0."""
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
