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

import re

import pytest
import server
from fastapi.testclient import TestClient

from fake_fpga import ACK, FakeFpga

# 127.0.0.1: the server refuses requests addressed to any other name
# (server.check_request), and TestClient's own default, "testserver", is one.
client = TestClient(server.app, base_url="http://127.0.0.1:8000")

# The control register's bits, from docs/uart.md (ctrl_regs v9). Written out
# here on purpose, not taken from fx.CONTROL_BITS: a test that copied the
# server's table would agree with any mistake in it.
DOC_CONTROL_BITS = {
    "distortion": 0,
    "soft_clip": 1,
    "tremolo": 2,
    "tone": 3,
    "delay": 4,
    "mod_delay": 5,
    "reverb": 6,
    "pc_control": 7,
    "gate": 8,
    "compressor": 9,
    "hum_notch": 10,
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

    def close(self) -> None:
        """Record that it was let go of (fx.open_port closes ports that don't answer)."""
        self.closed = True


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
        "unit": "ms",
        "decimals": 0,  # server.PAGE_DECIMALS: the slider moves in whole ms
        "slider": {"min": 1.0, "max": 680.0, "step": 1.0},
    }
    read_only = [r["name"] for r in reply.json() if r["read_only"]]
    assert read_only == ["live", "comp_reduction", "version"]


def test_every_setting_has_a_slider_and_nothing_else_does() -> None:
    """The page builds a slider for each setting in fx.SETTINGS, and only those."""
    with_slider = [r["name"] for r in client.get("/api/registers").json() if r["slider"]]
    assert sorted(with_slider) == sorted(server.fx.SETTINGS)  # the list is in REGISTERS order


@pytest.mark.parametrize("name", list(server.SLIDERS))
def test_slider_ends_are_accepted_by_fx(name: str) -> None:
    """Both ends of every slider convert without fx.py refusing them (else the page sends a 400)."""
    low, high, step = server.SLIDERS[name]
    assert low < high
    assert 0 < step <= high - low
    fmt = server.fx.REGISTERS[name].fmt
    server.fx.to_raw(fmt, str(low))  # raises ValueError if out of range
    server.fx.to_raw(fmt, str(high))


def test_slider_stops_are_every_value_the_setting_can_take() -> None:
    """The attack's slider has a stop for each shift 4 .. 8, and each converts back to it."""
    registers = {r["name"]: r for r in client.get("/api/registers").json()}
    stops = registers["comp_attack"]["slider"]["stops"]
    assert stops == [0.33, 0.67, 1.33, 2.67, 5.33]
    assert [server.fx.to_raw("comp_ms", str(stop)) for stop in stops] == [4, 5, 6, 7, 8]
    with_stops = [n for n, r in registers.items() if r["slider"] and "stops" in r["slider"]]
    assert with_stops == list(server.SLIDER_STOPS)
    for name, values in server.SLIDER_STOPS.items():
        assert (values[0], values[-1]) == server.SLIDERS[name][:2]


# --- The page ------------------------------------------------------------------


def test_page_and_its_files_are_served() -> None:
    """/ gives the page; the script and the stylesheet it loads are there too."""
    page = client.get("/")
    assert page.status_code == 200
    assert "<title>guitar-fx</title>" in page.text
    assert 'id="side-bar"' in page.text  # app.js fills it with the effects
    assert 'id="preset-help"' in page.text  # and this with the chosen preset
    assert client.get("/static/app.js").status_code == 200
    assert client.get("/static/pico.min.css").status_code == 200


# --- GET /api/registers/{name} -------------------------------------------------


def test_read_one_register() -> None:
    """A register reads back as a number + unit, fx.py's text and the raw value."""
    reply = client.get("/api/registers/delay_time")
    assert reply.status_code == 200
    body = reply.json()
    assert 1 <= body["raw"] <= 0x7FFF
    assert body["unit"] == "ms"
    assert body["text"] == f"{body['value']:.0f} ms"  # the number and the text agree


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


def test_older_board_without_the_reverb_still_shows_the_warning(fake: FakeFpga) -> None:
    """A version 4 board (no 0x11..0x13): status still works, the reverb settings are null.

    Found in review 2026-12-11: status read every setting in one go, so the
    first NAK made the whole status a 503 and version_ok never reached the
    page, the one case its warning is for.
    """
    fake.version = 4
    for reg in (0x11, 0x12, 0x13):
        del fake.regs[reg]  # as ctrl_regs v4: these registers don't exist
    reply = client.get("/api/status")
    assert reply.status_code == 200
    status = reply.json()
    assert status["version_ok"] is False
    for name in ("reverb_feedback", "reverb_damp", "reverb_mix"):
        assert status["settings"][name] is None
    assert status["settings"]["delay_time"]["raw"] == 12000  # the rest still read


def test_a_missing_register_has_its_own_hint(fake: FakeFpga) -> None:
    """Reading a register the board NAKs says the board answered (not "is it plugged in?")."""
    del fake.regs[0x11]
    reply = client.get("/api/registers/reverb_feedback")
    assert reply.status_code == 503
    assert "NAK" in reply.json()["detail"]["error"]
    assert "the board answered" in reply.json()["detail"]["hint"]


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


def test_start_up_takes_pc_control(fake: FakeFpga, capsys: pytest.CaptureFixture) -> None:
    """take_pc_control() (run at start-up unless --switches) sets bit 7 and only bit 7."""
    fake.regs[0x00] = 0x0005  # distortion + tremolo already set: they must stay
    server.take_pc_control()
    assert fake.regs[0x00] == 0x0085
    assert "PC control on" in capsys.readouterr().out
    assert client.get("/api/status").json()["live"]["pc_control"] is True


def test_start_up_pc_control_twice_changes_nothing(fake: FakeFpga) -> None:
    """Already under PC control (a server restart): the register stays as it was."""
    fake.regs[0x00] = 0x0181
    server.take_pc_control()
    assert fake.regs[0x00] == 0x0181


def test_start_up_pc_control_with_no_board_only_warns(capsys: pytest.CaptureFixture) -> None:
    """A board that doesn't answer: a warning, and the server still starts."""
    server.port = SilentPort()
    server.take_pc_control()
    assert "WARNING: couldn't turn PC control on" in capsys.readouterr().out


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
    rate = status["settings"]["tremolo_rate"]  # 1748 is 5.0011 Hz, rounded to 5.0
    assert rate == {"value": 5.0, "unit": "Hz", "text": "5.00 Hz", "raw": 1748}
    assert status["settings"]["delay_time"]["raw"] == 12000  # 250 ms
    assert status["settings"]["out_gain"]["value"] == 0.031  # 0.03125 to PAGE_DECIMALS' 3 places


def test_status_lists_every_setting_in_signal_order() -> None:
    """Every setting is there, in the server's signal order (the page relies on it)."""
    settings = client.get("/api/status").json()["settings"]
    assert list(settings) == server.fx.SETTINGS
    assert len(settings) == 23
    assert list(settings)[:2] == ["gate_threshold", "gate_fade"]  # the hum notch has none
    compressor = ["comp_threshold", "comp_ratio", "comp_makeup", "comp_attack"]
    assert list(settings)[2:6] == compressor  # then this


def test_status_takes_the_lock_once(monkeypatch: pytest.MonkeyPatch) -> None:
    """All 27 of status's reads (version, live, control, 23 settings, a meter): one lock."""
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
        "reverb": False,
        "pc_control": True,
        "gate": False,
        "compressor": False,
        "hum_notch": False,
    }
    live = status["live"]
    assert live["pc_control"] is True
    assert live["distortion_on"] is False
    assert live["soft_clip"] is True
    assert live["tremolo_on"] is True
    assert live["tone_on"] is True
    assert live["delay_on"] is True
    assert live["mod_delay_on"] is False
    assert live["reverb_on"] is False
    assert live["gate_on"] is False
    assert live["compressor_on"] is False
    assert live["hum_notch_on"] is False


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


def test_reverb_only_runs_under_pc_control() -> None:
    """The reverb has no board switch either: bit 6 counts only with PC control on."""
    client.put("/api/control/reverb", json={"on": True})
    assert client.get("/api/status").json()["live"]["reverb_on"] is False
    client.put("/api/control/pc_control", json={"on": True})
    status = client.get("/api/status").json()
    assert status["live"]["reverb_on"] is True
    assert status["live"]["delay_on"] is False  # only its own bit


def test_gate_only_runs_under_pc_control(fake: FakeFpga) -> None:
    """The gate has no board switch: bit 8 counts only under PC control (live bit 12)."""
    client.put("/api/control/gate", json={"on": True})
    assert client.get("/api/status").json()["live"]["gate_on"] is False
    client.put("/api/control/pc_control", json={"on": True})
    status = client.get("/api/status").json()
    assert status["live"]["gate_on"] is True
    assert status["live"]["reverb_on"] is False  # only its own bit
    assert fake.regs[0x00] == 0x180  # bit 8 + PC control (bit 7)


def test_gate_settings_in_their_units(fake: FakeFpga) -> None:
    """The gate's two settings go out in dBFS and ms, and a write reads back in them."""
    settings = client.get("/api/status").json()["settings"]
    assert settings["gate_threshold"] == {
        "value": -60.0,
        "unit": "dBFS",
        "text": "-60.0 dBFS",
        "raw": 2097,
    }
    assert settings["gate_fade"] == {"value": 48.8, "unit": "ms", "text": "48.8 ms", "raw": 14}
    reply = client.put("/api/registers/gate_threshold", json={"value": "-50"})
    assert reply.status_code == 200
    assert fake.regs[0x14] == 6632  # 10 ** (-50 / 20) x 2**23 / 4 = 6631.8
    assert client.put("/api/registers/gate_threshold", json={"value": "-20"}).status_code == 400


def test_compressor_only_runs_under_pc_control(fake: FakeFpga) -> None:
    """The compressor has no board switch: bit 9 counts only under PC control (live bit 13)."""
    client.put("/api/control/compressor", json={"on": True})
    assert client.get("/api/status").json()["live"]["compressor_on"] is False
    client.put("/api/control/pc_control", json={"on": True})
    status = client.get("/api/status").json()
    assert status["live"]["compressor_on"] is True
    assert fake.regs[0x00] == 0x280


def test_hum_notch_only_runs_under_pc_control(fake: FakeFpga) -> None:
    """The hum notch has no board switch: bit 10 counts only under PC control (live bit 14)."""
    client.put("/api/control/hum_notch", json={"on": True})
    assert client.get("/api/status").json()["live"]["hum_notch_on"] is False
    client.put("/api/control/pc_control", json={"on": True})
    status = client.get("/api/status").json()
    assert status["live"]["hum_notch_on"] is True
    assert status["live"]["compressor_on"] is False  # only its own bit
    assert fake.regs[0x00] == 0x480
    client.put("/api/control/hum_notch", json={"on": False})
    assert client.get("/api/status").json()["live"]["hum_notch_on"] is False
    assert fake.regs[0x00] == 0x080  # PC control stays


def test_compressor_settings_in_their_units(fake: FakeFpga) -> None:
    """The compressor's settings go out in dBFS, a ratio and dB; writes convert as top does."""
    settings = client.get("/api/status").json()["settings"]
    assert settings["comp_threshold"] == {
        "value": -24.5,
        "unit": "dBFS",
        "text": "-24.5 dBFS",
        "raw": 0xEFB9,  # -4167, two's complement
    }
    assert settings["comp_ratio"] == {"value": 4.1, "unit": "", "text": "4.1", "raw": 49552}
    assert settings["comp_makeup"] == {"value": 6.9, "unit": "dB", "text": "6.9 dB", "raw": 1174}
    assert client.put("/api/registers/comp_threshold", json={"value": "-40"}).status_code == 200
    assert client.put("/api/registers/comp_ratio", json={"value": "8"}).status_code == 200
    assert client.put("/api/registers/comp_makeup", json={"value": "3"}).status_code == 200
    assert [fake.regs[r] for r in (0x16, 0x17, 0x18)] == [-6803 & 0xFFFF, 57344, 510]  # top_tb's
    for name, bad in (("comp_threshold", "193"), ("comp_ratio", "0.5"), ("comp_makeup", "25")):
        assert client.put(f"/api/registers/{name}", json={"value": bad}).status_code == 400


def test_compressor_attack_takes_the_nearest_setting(fake: FakeFpga) -> None:
    """The attack goes out in ms and is stored as a shift 4 .. 8, the nearest one."""
    attack = client.get("/api/status").json()["settings"]["comp_attack"]
    assert attack == {"value": 1.33, "unit": "ms", "text": "1.33 ms", "raw": 6}
    reply = client.put("/api/registers/comp_attack", json={"value": "2.5"})
    assert reply.status_code == 200
    assert reply.json()["text"] == "2.67 ms"  # what the board holds, not what was typed
    assert fake.regs[0x1A] == 7
    for bad in ("0", "0.2", "8"):
        assert client.put("/api/registers/comp_attack", json={"value": bad}).status_code == 400
    assert fake.regs[0x1A] == 7


def test_tone_cutoff_takes_the_nearest_row(fake: FakeFpga) -> None:
    """The cutoff goes out in Hz and is stored as a row 0 .. 63, the nearest one."""
    cutoff = client.get("/api/status").json()["settings"]["tone_cutoff"]
    assert cutoff == {"value": 3038, "unit": "Hz", "text": "3038 Hz", "raw": 41}
    reply = client.put("/api/registers/tone_cutoff", json={"value": "1500"})
    assert reply.status_code == 200
    assert reply.json()["text"] == "1502 Hz"  # what the board holds, not what was typed
    assert fake.regs[0x1D] == 25
    for bad in ("0", "400", "9000"):
        assert client.put("/api/registers/tone_cutoff", json={"value": bad}).status_code == 400
    assert fake.regs[0x1D] == 25


def test_tone_cutoff_slider_has_a_stop_for_every_row() -> None:
    """64 stops, and each one's text converts back to its own row."""
    registers = {r["name"]: r for r in client.get("/api/registers").json()}
    stops = registers["tone_cutoff"]["slider"]["stops"]
    assert [server.fx.to_raw("tone_hz", str(stop)) for stop in stops] == list(range(64))


def test_version_10_board_has_no_tone_cutoff(fake: FakeFpga) -> None:
    """A version 10 board (no 0x1D): the cutoff is null, the tone switch still works."""
    fake.version = 10
    del fake.regs[0x1D]
    client.put("/api/control/pc_control", json={"on": True})
    client.put("/api/control/tone", json={"on": True})
    status = client.get("/api/status").json()
    assert status["settings"]["tone_cutoff"] is None
    assert status["live"]["tone_on"] is True
    assert status["version_ok"] is False


def test_version_7_board_has_no_attack(fake: FakeFpga) -> None:
    """A version 7 board (no 0x1A): the attack is null, the rest of the compressor works."""
    fake.version = 7
    del fake.regs[0x1A]
    status = client.get("/api/status").json()
    assert status["settings"]["comp_attack"] is None
    assert status["settings"]["comp_makeup"]["raw"] == 1174
    assert status["version_ok"] is False


def test_gain_reduction_meter(fake: FakeFpga) -> None:
    """The status carries the gain reduction (0x19) as a meter in dB, not as a setting."""
    fake.comp_reduction = 1532  # log2 x 1024: 9.0 dB
    status = client.get("/api/status").json()
    assert status["meters"] == {
        "comp_reduction": {"value": 9.0, "unit": "dB", "text": "9.0 dB", "raw": 1532}
    }
    assert "comp_reduction" not in status["settings"]


def test_meter_is_null_on_an_older_board(fake: FakeFpga) -> None:
    """A version 6 board (no 0x16..0x1A): status still works, the meter and settings are null."""
    fake.version = 6
    fake.comp_reduction = None
    for addr in (0x16, 0x17, 0x18, 0x1A):
        del fake.regs[addr]
    reply = client.get("/api/status")
    assert reply.status_code == 200
    status = reply.json()
    assert status["meters"] == {"comp_reduction": None}
    assert status["settings"]["comp_ratio"] is None
    assert status["version_ok"] is False


def test_unknown_control_bit_is_404(fake: FakeFpga) -> None:
    """An unknown bit is refused before the board, and the reply lists the real ones."""
    reply = client.put("/api/control/looper", json={"on": True})
    assert reply.status_code == 404
    assert "tremolo" in reply.json()["detail"]["hint"]
    assert fake.commands == 0


@pytest.mark.parametrize("body", [{"on": "yes"}, {"on": 1}, {"onn": True}, {}])
def test_bad_body_is_422(body: dict) -> None:
    """Only a real JSON true / false is accepted (StrictBool); FastAPI sends the 422."""
    assert client.put("/api/control/tone", json=body).status_code == 422


# --- PUT /api/registers/{name} -------------------------------------------------
# Tests that change a setting carry @pytest.mark.writes_settings: on the
# board, conftest then doesn't count the change as a mistake (it still puts
# every setting back afterwards).


@pytest.mark.writes_settings
def test_set_a_register_and_read_it_back() -> None:
    """8 Hz is stored as 7.9994 Hz; the reply shows what the board holds, rounded (Q4.3)."""
    reply = client.put("/api/registers/tremolo_rate", json={"value": "8"})
    assert reply.status_code == 200
    body = reply.json()
    assert body["register"] == "tremolo_rate"
    assert body["value"] == 8.0
    assert body["unit"] == "Hz"
    assert body["text"] == "8.00 Hz"
    assert body["raw"] == server.fx.rate_to_reg(8.0)
    assert client.get("/api/registers/tremolo_rate").json()["raw"] == body["raw"]  # it stuck


@pytest.mark.writes_settings
@pytest.mark.parametrize("value", ["300", 300, 300.0])
def test_value_can_be_text_or_a_number(value: object) -> None:
    """{"value": "300"}, 300 and 300.0 all set the delay to 300 ms."""
    reply = client.put("/api/registers/delay_time", json={"value": value})
    assert reply.status_code == 200
    assert reply.json()["value"] == 300.0


@pytest.mark.writes_settings
def test_set_control_as_a_whole() -> None:
    """The control register is "bits": value is the raw number (0x84 = PC + tremolo), no unit."""
    reply = client.put("/api/registers/control", json={"value": "0x84"})
    assert reply.json()["value"] == 0x84
    assert reply.json()["unit"] == ""
    assert client.get("/api/status").json()["control"]["tremolo"] is True


@pytest.mark.parametrize("name", ["version", "live", "comp_reduction"])
def test_read_only_register_is_405_and_never_reaches_the_board(fake: FakeFpga, name: str) -> None:
    """A read-only register is refused by the server (not NAKed by the board), with Allow: GET."""
    reply = client.put(f"/api/registers/{name}", json={"value": "1"})
    assert reply.status_code == 405
    assert reply.headers["allow"] == "GET"
    assert "read-only" in reply.json()["detail"]["error"]
    assert fake.commands == 0


def test_unknown_register_put_is_404(fake: FakeFpga) -> None:
    """An unknown name is refused before the board, as for GET."""
    reply = client.put("/api/registers/reverb_size", json={"value": "1"})
    assert reply.status_code == 404
    assert fake.commands == 0


@pytest.mark.parametrize(
    ("name", "value"),
    [
        ("delay_feedback", "1.0"),
        ("delay_time", "0"),
        ("tremolo_depth", "1.5"),
        ("delay_mix", "loud"),
        ("delay_time", "inf"),  # round(inf) raised OverflowError: a bare 500 before
        ("out_gain", "nan"),
        ("tremolo_rate", "1e400"),  # a float too big: inf
    ],
)
def test_bad_value_is_400_with_fx_message(fake: FakeFpga, name: str, value: str) -> None:
    """fx.py's conversion refuses it: 400, fx.py's own message, the page's range, nothing sent."""
    reply = client.put(f"/api/registers/{name}", json={"value": value})
    assert reply.status_code == 400
    detail = reply.json()["detail"]
    assert detail["register"] == name
    assert detail["value"] == value
    with pytest.raises(ValueError) as fx_error:
        server.fx.to_raw(server.fx.REGISTERS[name].fmt, value)
    assert detail["error"] == str(fx_error.value)  # not reworded
    assert "range" in detail["hint"]
    assert fake.commands == 0


def test_bad_control_value_hint_says_what_it_takes(fake: FakeFpga) -> None:
    """The control register has no slider: its 400 hint says what a bits register takes."""
    reply = client.put("/api/registers/control", json={"value": "on"})
    assert reply.status_code == 400
    assert "0x" in reply.json()["detail"]["hint"]
    assert fake.commands == 0


@pytest.mark.writes_settings
def test_whole_number_float_works_for_control() -> None:
    """A JSON 132.0 is the whole number 132, also for a bits register (int() can't read "132.0")."""
    reply = client.put("/api/registers/control", json={"value": 132.0})
    assert reply.status_code == 200
    assert reply.json()["raw"] == 132


@pytest.mark.parametrize(
    "body", [{"value": True}, {"value": None}, {"value": [1]}, {"valu": "1"}, {}]
)
def test_bad_put_body_is_422(fake: FakeFpga, body: dict) -> None:
    """Only text or a number is accepted (strict: true is not 1); FastAPI sends the 422."""
    assert client.put("/api/registers/delay_mix", json=body).status_code == 422
    assert fake.commands == 0


def test_put_reply_is_what_the_board_holds(fake: FakeFpga) -> None:
    """The board ACKs but keeps its old value: the reply says so (read back, not echoed)."""
    fake.ignore_next_write()
    reply = client.put("/api/registers/delay_mix", json={"value": "0.9"})
    assert reply.status_code == 200
    assert reply.json()["value"] == 0.5  # the fake's default, unchanged


def test_put_nak_is_503_and_releases_the_lock(fake: FakeFpga) -> None:
    """The write gets a NAK: 503 with fx.py's message, the lock is free, nothing changed."""
    fake.nak_next_write()
    reply = client.put("/api/registers/delay_mix", json={"value": "0.9"})
    assert reply.status_code == 503
    assert "NAK" in reply.json()["detail"]["error"]
    assert fake.regs[0x08] == 16384
    assert not server.port_lock.locked()


def test_put_to_a_silent_board_is_503() -> None:
    """Nothing answers: 503, as for reads."""
    server.port = SilentPort()
    assert client.put("/api/registers/delay_mix", json={"value": "0.9"}).status_code == 503


@pytest.mark.writes_settings
def test_put_takes_the_lock_once(monkeypatch: pytest.MonkeyPatch) -> None:
    """The write and its read-back are one turn of the lock: nothing can land between them."""
    lock = CountingLock()
    monkeypatch.setattr(server, "port_lock", lock)
    assert client.put("/api/registers/delay_mix", json={"value": "0.9"}).status_code == 200
    assert lock.times_taken == 1


# --- Late replies (fx.send_command clears the receive buffer) -----------------


def test_late_reply_does_not_shift_later_reads(fake: FakeFpga) -> None:
    """A reply that arrived after fx.py stopped waiting must not be taken as the next answer.

    send_command clears the receive buffer before each try, so the stray
    reply is thrown away and the read gets its own answer.
    """
    fake.inject_late_reply(bytes([ACK, 0x12, 0x34]))  # a late reply left in the buffer
    reply = client.get("/api/registers/version")
    assert reply.json()["raw"] == server.fx.EXPECTED_VERSION


def test_feedback_near_one_does_not_show_as_one() -> None:
    """0.996 is accepted (below 1.0), so it must not read back as "1.00", which fx.py refuses."""
    raw = server.fx.to_raw("feedback", "0.996")
    assert server.fx.from_raw("feedback", raw) == "0.996"
    # Every value typed to three places reads back as typed. (Only the very
    # top raws, 0.9995 and above, still round to 1.000: nobody types those.)
    for typed in ("0.5", "0.95", "0.99", "0.995", "0.999"):
        assert (
            server.fx.from_raw("feedback", server.fx.to_raw("feedback", typed))
            == f"{float(typed):.3f}"
        )


# --- Finding the Arty's port (fx.open_port, Q3.2) ------------------------------
# open_port picks the ports with the FT2232's USB IDs, then asks each one
# for its version: other Digilent boards share the IDs, and on Linux both
# halves of the chip are ports, so only an answer proves it is the pedal.
# SilentPort (above) stands in for a port with something else behind it.


class ListedPort:
    """What serial.tools.list_ports.comports() gives for one port (the parts open_port reads)."""

    def __init__(self, device: str, vid: int | None, pid: int | None) -> None:
        """Make a stand-in port with a name and USB IDs (None: not a USB device)."""
        self.device = device
        self.vid = vid
        self.pid = pid
        self.description = f"stand-in {device}"


class AnsweringPort(FakeFpga):
    """A port with the guitar-fx bitstream behind it: the fake FPGA, plus close()."""

    def close(self) -> None:
        """Record that open_port let go of it."""
        self.closed = True


FT2232 = (0x0403, 0x6010)


def use_ports(monkeypatch: pytest.MonkeyPatch, ports: dict[str, tuple, object]) -> dict:
    """Make list_ports and serial.Serial see stand-ins.

    Args:
        monkeypatch: pytest's monkeypatch.
        ports: device -> (vid, pid, the object serial.Serial returns for it).

    Returns:
        The device -> object map, to look at afterwards.
    """
    import serial
    from serial.tools import list_ports

    listed = [ListedPort(device, vid, pid) for device, (vid, pid, _obj) in ports.items()]
    monkeypatch.setattr(list_ports, "comports", lambda: listed)
    monkeypatch.setattr(serial, "Serial", lambda device, baud, timeout: ports[device][2])
    return {device: obj for device, (_vid, _pid, obj) in ports.items()}


def test_open_port_keeps_the_one_that_answers(monkeypatch: pytest.MonkeyPatch) -> None:
    """Two FT2232 ports (the pedal, and say a Nexys): the one that answers is kept."""
    objs = use_ports(
        monkeypatch,
        {
            "COM1": (None, None, SilentPort()),  # not USB: not even tried
            "COM5": (*FT2232, SilentPort()),
            "COM15": (*FT2232, AnsweringPort()),
        },
    )
    assert server.fx.open_port(None) is objs["COM15"]
    assert getattr(objs["COM5"], "closed", False)
    assert not getattr(objs["COM1"], "closed", False)  # never opened


@pytest.mark.parametrize(
    "ports, problem",
    [
        ({"COM1": (None, None, SilentPort())}, "no Arty found"),
        ({"COM3": (0x0403, 0x6001, AnsweringPort())}, "no Arty found"),  # another FTDI chip
        ({"COM5": (*FT2232, SilentPort())}, "no board answered as guitar-fx on COM5"),
        (
            {"COM5": (*FT2232, AnsweringPort()), "COM7": (*FT2232, AnsweringPort())},
            "2 boards answered as guitar-fx (COM5, COM7)",
        ),
    ],
)
def test_open_port_needs_exactly_one_answer(
    monkeypatch: pytest.MonkeyPatch, ports: dict, problem: str
) -> None:
    """No pedal, a board that doesn't answer, or two pedals: stop with the ports listed."""
    objs = use_ports(monkeypatch, ports)
    with pytest.raises(SystemExit) as stop:
        server.fx.open_port(None)
    assert problem in str(stop.value)
    assert next(iter(ports)) in str(stop.value)  # the ports on this PC are listed
    for device, (vid, pid, _obj) in ports.items():
        if (vid, pid) == FT2232:
            assert getattr(objs[device], "closed", False)  # nothing left open


def test_open_port_named_skips_the_search(monkeypatch: pytest.MonkeyPatch) -> None:
    """--port opens that port whatever its USB IDs, and doesn't look at the others."""
    other = (*FT2232, AnsweringPort())
    objs = use_ports(monkeypatch, {"COM5": other, "COM9": (None, None, AnsweringPort())})
    assert server.fx.open_port("COM9") is objs["COM9"]


def test_open_port_named_but_silent(monkeypatch: pytest.MonkeyPatch) -> None:
    """--port with no pedal behind it: stop and say so, with the port let go."""
    objs = use_ports(monkeypatch, {"COM9": (None, None, SilentPort())})
    with pytest.raises(SystemExit, match="nothing answered as guitar-fx on COM9"):
        server.fx.open_port("COM9")
    assert objs["COM9"].closed


class OneSpeedPort(AnsweringPort):
    """A pedal that only answers at its own speed, as a real one does."""

    def __init__(self, speed: int) -> None:
        """Make a pedal that talks at this speed, in bits a second."""
        super().__init__()
        self.speed = speed
        self.baudrate = 0

    def read(self, size: int) -> bytes:
        """Answer at the right speed; time out at any other."""
        reply = super().read(size)
        return reply if self.baudrate == self.speed else b""


@pytest.mark.parametrize("speed", [921600, 115200])
@pytest.mark.parametrize("name", [None, "COM5"])
def test_open_port_finds_the_speed(
    monkeypatch: pytest.MonkeyPatch, name: str | None, speed: int
) -> None:
    """Version 12's speed and the older one both work, and the port is left at it."""
    use_ports(monkeypatch, {"COM5": (*FT2232, OneSpeedPort(speed))})
    assert server.fx.open_port(name).baudrate == speed


def test_page_decimals_match_the_slider_steps() -> None:
    """The page shows no more places than a slider step uses (drive_gain: "2.00", not "2.0000").

    Except the feedbacks: 3 places, so 0.995 and above don't show as "1.00"
    (fx.FORMATS' comment), though their sliders move in 0.01s.
    """
    keep_three = {"delay_feedback", "mod_feedback"}
    for name, (_low, _high, step) in server.SLIDERS.items():
        places = server.page_decimals(name)
        assert round(step, places) == step, f"{name}: {places} places can't show a {step} step"
        if name not in keep_three:
            assert round(step, places - 1) != step, f"{name}: {places} places, one unused"
    assert client.get("/api/registers/drive_gain").json()["text"] == "2.00"


def test_every_setting_has_help() -> None:
    """Each setting has a line in its card's help (app.js EFFECTS, the "i" button).

    Reads app.js as text: a help entry is the setting's name as a bare key
    ("drive_gain: ..."), the settings lists have it in quotes. Catches a new
    effect's settings added to the page without any help.
    """
    app_js = (server.STATIC_DIR / "app.js").read_text(encoding="utf-8")
    missing = [n for n in server.fx.SETTINGS if not re.search(rf"^\s+{n}:", app_js, re.MULTILINE)]
    assert not missing, f"no help line in app.js for: {missing}"
