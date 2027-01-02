"""Tests of GET /api/spectrum (docs/webapp.md section 12).

On the fake FPGA, except one that uses the real board when run with --board.

Written by Claude.
"""

import threading

import pytest
import server
from fastapi.testclient import TestClient

from fake_fpga import FakeFpga


@pytest.fixture
def fake(monkeypatch: pytest.MonkeyPatch) -> FakeFpga:
    """A fake FPGA of its own for each test, whatever --board says.

    Args:
        monkeypatch: puts the server's own port back afterwards.

    Returns:
        The fake the server now talks to.
    """
    fpga = FakeFpga()
    monkeypatch.setattr(server, "port", fpga)
    return fpga


@pytest.fixture
def page() -> TestClient:
    """A browser on this PC.

    Returns:
        A client addressing the server as 127.0.0.1.
    """
    return TestClient(server.app, base_url="http://127.0.0.1:8000")


def test_a_spectrum_from_the_pedal(port_under_test: object, page: TestClient) -> None:
    """On the real board with --board, on the fake without: a whole, sensible spectrum.

    Every other test here uses the fake, so only this one notices if the
    fake and the board no longer agree. It doesn't say what sound to expect,
    as anything (or nothing) may be plugged in.
    """
    reply = page.get("/api/spectrum")
    assert reply.status_code == 200
    body = reply.json()
    assert body["made_up"] is isinstance(port_under_test, FakeFpga)
    assert len(body["levels"]) == 2049
    assert all(-200 <= level <= 1 for level in body["levels"])
    assert len(set(body["levels"])) > 100  # a real recording: not all one value
    assert [hum["hz"] for hum in body["hum"]] == [50, 100, 150]


def put_tone(fake: FakeFpga, bin_number: int, amplitude: float) -> None:
    """Make the fake capture a pure tone exactly on a bin.

    Args:
        fake: the fake FPGA.
        bin_number: whole cycles in the block.
        amplitude: 1.0 = full scale.
    """
    t = server.np.arange(4096) / 4096
    tone = amplitude * 32767 * server.np.sin(2 * server.np.pi * bin_number * t)
    fake._made_up_samples = lambda: server.np.round(tone).astype(">i2").tobytes()


def test_a_tone_shows_at_its_frequency_and_level(fake: FakeFpga, page: TestClient) -> None:
    """Half of full scale at bin 100 (1171.9 Hz) reads -6 dBFS there, and nothing far away."""
    put_tone(fake, 100, 0.5)
    body = page.get("/api/spectrum").json()
    assert len(body["levels"]) == 2049
    assert body["step_hz"] == pytest.approx(11.71875)
    assert body["loudest"] == {"hz": 1172, "level": pytest.approx(-6.0, abs=0.1)}
    assert max(body["levels"][:95] + body["levels"][106:]) < -90
    assert body["made_up"] is True


def test_samples_arrive_in_order(fake: FakeFpga, page: TestClient) -> None:
    """Every chunk in its place, high byte first, negative numbers too."""
    ramp = server.np.arange(-2048, 2048) * 16
    fake._made_up_samples = lambda: ramp.astype(">i2").tobytes()
    assert server.capture_samples() == ramp.tolist()


def test_the_hum_notch_lowers_the_hum(fake: FakeFpga, page: TestClient) -> None:
    """The hum levels are the made-up hum's, and drop with the notch on."""
    before = page.get("/api/spectrum").json()["hum"]
    assert [h["hz"] for h in before] == [50, 100, 150]
    assert before[0]["level"] == pytest.approx(-40, abs=1.5)
    page.put("/api/control/pc_control", json={"on": True})
    page.put("/api/control/hum_notch", json={"on": True})
    after = page.get("/api/spectrum").json()["hum"]
    for was, now in zip(before, after, strict=True):
        assert now["level"] < was["level"] - 20


def test_only_bit_0_starts_a_capture(fake: FakeFpga) -> None:
    """Agreed for v10: the other bits are ACKed and do nothing; ready only after a start."""
    fx = server.fx
    assert not fx.capture_ready(fake)
    fx.write_reg(fake, fx.CAPTURE_REG, 0xFFFE)
    assert (fake.captures, fx.capture_ready(fake)) == (0, False)
    fx.start_capture(fake)
    assert (fake.captures, fx.capture_ready(fake)) == (1, True)


def test_a_chunk_can_be_read_again(fake: FakeFpga) -> None:
    """A retry gets the same samples: the PC says which chunk, nothing moves on by itself."""
    fx = server.fx
    fx.start_capture(fake)
    last, first, again = (fx.read_samples(fake, chunk) for chunk in (15, 0, 15))
    assert last == again
    assert first != last


def test_a_pedal_without_the_capture_says_so(fake: FakeFpga, page: TestClient) -> None:
    """Version 9 NAKs the command: a 501 in plain words, not a board failure."""
    fake.has_capture = False
    reply = page.get("/api/spectrum")
    assert reply.status_code == 501
    assert "can't send its samples yet" in reply.json()["detail"]["error"]
    assert page.get("/api/status").status_code == 200


def test_a_capture_that_never_finishes(
    fake: FakeFpga, page: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    """No audio clocks: a 503 after a short wait, not a hang."""
    monkeypatch.setattr(server.fx, "capture_ready", lambda _port: False)
    reply = page.get("/api/spectrum")
    assert reply.status_code == 503
    assert "didn't finish" in reply.json()["detail"]["error"]


def test_a_lost_chunk_is_asked_for_again(fake: FakeFpga, page: TestClient) -> None:
    """One lost reply: fx.py resends, and the samples are still right."""
    put_tone(fake, 100, 0.5)
    real = server.fx.read_samples

    def lose_one(port: FakeFpga, chunk: int) -> list[int]:
        if chunk == 3:
            port.lose_next_reply()
        return real(port, chunk)

    server.fx.read_samples = lose_one
    try:
        body = page.get("/api/spectrum").json()
    finally:
        server.fx.read_samples = real
    assert body["loudest"]["hz"] == 1172


def test_a_slider_gets_in_while_a_block_is_read(
    fake: FakeFpga, page: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The port is free between chunks: a write lands before the block is finished."""
    chunks_seen: list[int] = []
    wrote_at: list[int] = []
    real = server.fx.read_samples
    writer: list[threading.Thread] = []

    def write() -> None:
        page.put("/api/registers/tremolo_rate", json={"value": "5"})
        wrote_at.append(len(chunks_seen))

    def slow(port: FakeFpga, chunk: int) -> list[int]:
        chunks_seen.append(chunk)
        if chunk == 1:
            writer.append(threading.Thread(target=write))
            writer[0].start()
        server.time.sleep(0.03)
        return real(port, chunk)

    monkeypatch.setattr(server.fx, "read_samples", slow)
    assert page.get("/api/spectrum").status_code == 200
    writer[0].join()
    assert wrote_at[0] < 16
