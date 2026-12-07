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

# The control register's bits, from docs/uart.md (ctrl_regs v4). Written out
# here on purpose, not taken from fx.CONTROL_BITS: a test that copied the
# server's table would agree with any mistake in it.
DOC_CONTROL_BITS = {
    "distortion": 0,
    "soft_clip": 1,
    "tremolo": 2,
    "tone": 3,
    "delay": 4,
    "mod_delay": 5,
    "pc_control": 7,
}


class DeadPort:
    """A port whose USB cable has been pulled: pyserial raises on every write."""

    def write(self, data: bytes) -> int:
        """Fail as pyserial does when the device has gone."""
        import serial

        raise serial.SerialException("ClearCommError failed (PermissionError(13))")

    def read(self, size: int) -> bytes:
        """Never reached: write fails first."""
        return b""

    def reset_input_buffer(self) -> None:
        """Fail too: the device has gone (fx.send_command will call this first)."""
        import serial

        raise serial.SerialException("ClearCommError failed (PermissionError(13))")


class CountingLock:
    """Stands in for server.port_lock and counts how often it is taken."""

    def __init__(self) -> None:
        """Start with a real lock and a count of 0."""
        self.lock = server.threading.Lock()
        self.times_taken = 0

    def __enter__(self) -> None:
        """Take the lock (start of a "with port_lock:" block)."""
        self.times_taken += 1
        self.lock.acquire()

    def __exit__(self, *exc: object) -> None:
        """Release the lock (end of the block, error or not)."""
        self.lock.release()

    def locked(self) -> bool:
        """Say whether the lock is held (conftest checks it after each test)."""
        return self.lock.locked()


class SilentPort:
    """A port with nothing answering (wrong bitstream, board off): reads time out."""

    def write(self, data: bytes) -> int:
        """Accept the bytes; nobody listens."""
        return len(data)

    def read(self, size: int) -> bytes:
        """Time out: nothing came back."""
        return b""

    def reset_input_buffer(self) -> None:
        """Nothing waiting to throw away (fx.send_command will call this first)."""


# --- GET /api/registers --------------------------------------------------------


def test_register_list_has_every_register() -> None:
    """The list names every register in fx.REGISTERS, with its number and format."""
    reply = client.get("/api/registers")
    assert reply.status_code == 200
    names = [r["name"] for r in reply.json()]
    assert names == list(server.fx.REGISTERS)
    delay_time = next(r for r in reply.json() if r["name"] == "delay_time")
    assert delay_time == {
        "name": "delay_time",
        "number": "0x06",
        "format": "delay",
        "read_only": False,
    }
    read_only = [r["name"] for r in reply.json() if r["read_only"]]
    assert read_only == ["live", "version"]


# --- The page ------------------------------------------------------------------


def test_page_and_its_files_are_served() -> None:
    """/ gives the page; the script and the stylesheet it loads are there too."""
    page = client.get("/")
    assert page.status_code == 200
    assert "<title>guitar-fx</title>" in page.text
    assert client.get("/static/app.js").status_code == 200
    assert client.get("/static/pico.min.css").status_code == 200


# --- GET /api/registers/{name} -------------------------------------------------


def test_read_one_register() -> None:
    """A register reads back as a raw value and fx.py's text, in ms for a delay."""
    reply = client.get("/api/registers/delay_time")
    assert reply.status_code == 200
    assert 1 <= reply.json()["raw"] <= 0x7FFF
    assert reply.json()["text"].endswith(" ms")


def test_read_one_register_reads_the_right_one(fake: FakeFpga) -> None:
    """The value comes from the register asked for: the fake's delay default, 12000."""
    assert client.get("/api/registers/delay_time").json()["raw"] == 12000
    assert client.get("/api/registers/delay_mix").json()["raw"] == 16384


def test_version_matches_fx() -> None:
    """The board (or the fake) is the ctrl_regs version fx.py is written for.

    On the board: fails if the flash holds an older bitstream. On the fake:
    fails if fx.EXPECTED_VERSION was bumped but fake_fpga.py wasn't.
    """
    status = client.get("/api/status").json()
    assert status["version"] == server.fx.EXPECTED_VERSION
    assert status["version_ok"] is True


def test_version_mismatch_is_reported(fake: FakeFpga) -> None:
    """An older board version gives version_ok false (the page shows a warning)."""
    fake.version = server.fx.EXPECTED_VERSION - 1
    status = client.get("/api/status").json()
    assert status["version"] == server.fx.EXPECTED_VERSION - 1
    assert status["version_expected"] == server.fx.EXPECTED_VERSION
    assert status["version_ok"] is False


def test_start_up_warns_about_a_version_mismatch(
    fake: FakeFpga, capsys: pytest.CaptureFixture
) -> None:
    """check_version() (run at start-up) prints a loud warning on a mismatch."""
    fake.version = server.fx.EXPECTED_VERSION - 1
    server.check_version()
    printed = capsys.readouterr().out
    assert "WARNING" in printed
    assert f"version {server.fx.EXPECTED_VERSION - 1}" in printed


def test_start_up_is_quiet_when_versions_match(capsys: pytest.CaptureFixture) -> None:
    """No warning when the board and fx.py agree."""
    server.check_version()
    assert "WARNING" not in capsys.readouterr().out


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
    assert reply.json()["raw"] == server.fx.EXPECTED_VERSION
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
    assert status["settings"]["tremolo_rate"]["text"] == "5.00 Hz"  # fx.FORMATS: rate to 2 places
    assert status["settings"]["delay_time"]["raw"] == 12000  # 250 ms


def test_status_lists_every_setting_in_signal_order() -> None:
    """Every setting is there, in the server's signal order (the page relies on it)."""
    settings = client.get("/api/status").json()["settings"]
    assert list(settings) == server.fx.SETTINGS
    assert len(settings) == 13


def test_status_takes_the_lock_once(monkeypatch: pytest.MonkeyPatch) -> None:
    """All of status's 16 reads happen in one turn of the lock: one snapshot."""
    lock = CountingLock()
    monkeypatch.setattr(server, "port_lock", lock)
    assert client.get("/api/status").status_code == 200
    assert lock.times_taken == 1


def test_every_request_takes_the_lock(monkeypatch: pytest.MonkeyPatch) -> None:
    """Reads and writes all go through the lock (Q5.2): none talk to the port without it."""
    lock = CountingLock()
    monkeypatch.setattr(server, "port_lock", lock)
    client.get("/api/registers/version")
    client.put("/api/control/tone", json={"on": True})
    assert lock.times_taken == 2


# --- PUT /api/control/{bit} ----------------------------------------------------


def test_pc_control_on() -> None:
    """Turning PC control on sets bit 7 and reads it back."""
    reply = client.put("/api/control/pc_control", json={"on": True})
    assert reply.status_code == 200
    assert reply.json()["raw"] == 0x80
    assert reply.json()["control"]["pc_control"] is True


@pytest.mark.parametrize("bit", list(DOC_CONTROL_BITS))
def test_each_control_bit_is_where_uart_md_says(bit: str) -> None:
    """Each switch sets the bit docs/uart.md gives it, and only that bit (control starts at 0)."""
    reply = client.put(f"/api/control/{bit}", json={"on": True})
    assert reply.json()["raw"] == 1 << DOC_CONTROL_BITS[bit]
    assert [name for name, on in reply.json()["control"].items() if on] == [bit]


def test_on_twice_stays_on_and_off_twice_stays_off() -> None:
    """Set and clear, never toggle: repeating a switch changes nothing."""
    client.put("/api/control/pc_control", json={"on": True})
    client.put("/api/control/tremolo", json={"on": True})
    assert client.put("/api/control/tremolo", json={"on": True}).json()["raw"] == 0x84
    client.put("/api/control/tremolo", json={"on": False})
    assert client.put("/api/control/tremolo", json={"on": False}).json()["raw"] == 0x80


def test_put_replies_with_what_the_board_holds(fake: FakeFpga) -> None:
    """The reply is read back from the board (Q4.3), not what the server sent."""
    fake.ignore_next_write()  # the board ACKs the write but keeps its old value
    reply = client.put("/api/control/tremolo", json={"on": True})
    assert reply.status_code == 200
    assert reply.json()["raw"] == 0  # unchanged: the server reports the truth
    assert reply.json()["control"]["tremolo"] is False


def test_write_failing_halfway_is_503_and_changes_nothing(fake: FakeFpga) -> None:
    """The read works, the write gets a NAK: 503, the lock is released, control unchanged."""
    fake.nak_next_write()
    reply = client.put("/api/control/tremolo", json={"on": True})
    assert reply.status_code == 503
    assert "NAK" in reply.json()["detail"]["error"]  # fx.py's own message
    assert fake.regs[0x00] == 0
    assert not server.port_lock.locked()


def test_status_shows_the_control_and_live_bits() -> None:
    """After a known pattern of switches, status shows each bit in the right place."""
    for bit in ("pc_control", "tremolo", "tone", "soft_clip", "delay"):
        client.put(f"/api/control/{bit}", json={"on": True})
    status = client.get("/api/status").json()
    assert status["control"] == {
        "distortion": False,
        "soft_clip": True,
        "tremolo": True,
        "tone": True,
        "delay": True,
        "mod_delay": False,
        "pc_control": True,
    }
    live = status["live"]
    assert live["pc_control"] is True
    assert live["distortion_on"] is False
    assert live["soft_clip"] is True
    assert live["tremolo_on"] is True
    assert live["tone_on"] is True
    assert live["delay_on"] is True
    assert live["mod_delay_on"] is False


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
    raises=AssertionError,
    reason="fx.send_command doesn't clear the receive buffer yet (docs/webapp.md section 8)",
)
def test_late_reply_does_not_shift_later_reads(fake: FakeFpga) -> None:
    """A reply that arrived after fx.py stopped waiting must not be taken as the next answer.

    Expected to FAIL until send_command clears the receive buffer first.
    strict=True: when your fix makes it pass, pytest reports it ("XPASS")
    as a failure, to remind you to delete this xfail marker.
    raises=AssertionError: only a wrong value counts as the expected
    failure. A half-done fix that crashes (e.g. FakeFpga missing
    reset_input_buffer) fails the run, so it can't hide here.
    """
    fake.inject_late_reply(bytes([ACK, 0x12, 0x34]))  # a late reply left in the buffer
    reply = client.get("/api/registers/version")
    assert reply.json()["raw"] == server.fx.EXPECTED_VERSION
