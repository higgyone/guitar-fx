r"""Tests for the live state WebSocket /ws in webapp/server.py (docs/webapp.md section 11).

Run (repo root, PowerShell), with the other web app tests:
    .venv\Scripts\python -m pytest webapp -v                  fake FPGA, no board
    .venv\Scripts\python -m pytest webapp -v --board COM15    the real Arty

Each test opens its own TestClient with "with": one event loop for the
whole test, so the WebSocket, the server's poll loop and the PUTs all run
on it, as under uvicorn. The poll times are made short (the `fast_times`
fixture), so a test takes a fraction of a second. TestClient can't wait
for a message with a time limit, so "nothing was pushed" is checked by
timing: the next message comes only at the keep-alive.

Written by Claude (test plumbing, as CLAUDE.md allows testbenches).
"""

import time
from collections.abc import Iterator

import pytest
import server
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from fake_fpga import FakeFpga

BASE = "http://127.0.0.1:8000"
# What the page's own browser tab sends. TestClient's WebSockets ignore
# base_url and say Host: testserver, so the Host is given here too.
HOST = {"host": "127.0.0.1:8000"}
ORIGIN = {**HOST, "origin": BASE}


@pytest.fixture(autouse=True)
def fast_times(monkeypatch: pytest.MonkeyPatch) -> None:
    """Short poll times, so the tests are quick (the ratios stay as in the server).

    Args:
        monkeypatch: puts the real times back after the test.
    """
    monkeypatch.setattr(server, "LIVE_POLL_S", 0.02)
    monkeypatch.setattr(server, "SETTINGS_POLL_S", 0.1)
    monkeypatch.setattr(server, "KEEPALIVE_S", 0.5)
    monkeypatch.setattr(server, "TOKEN_WAIT_S", 0.3)


@pytest.fixture
def client() -> Iterator[TestClient]:
    """A TestClient with one event loop for the whole test; waits for the poll loop to stop.

    Yields:
        The client.
    """
    with TestClient(server.app, base_url=BASE) as test_client:
        yield test_client
        # The pages are closed: the poll loop ends within one poll.
        wait_until(lambda: server.live_task is None or server.live_task.done())


def wait_until(condition: object, timeout: float = 2.0) -> None:
    """Wait (briefly) for something to become true; fail if it doesn't.

    Args:
        condition: a function of no arguments returning True when done.
        timeout: seconds to wait at most.
    """
    end = time.monotonic() + timeout
    while not condition():
        assert time.monotonic() < end, "timed out"
        time.sleep(0.01)


def hello(ws: object, token: str = "") -> dict:
    """Send the page's first message (the token), get the first status.

    Args:
        ws: the WebSocket test session.
        token: the token ("" without --lan).

    Returns:
        The first message.
    """
    ws.send_json({"token": token})
    return ws.receive_json()


def test_first_message_is_the_status(client: TestClient) -> None:
    """A page gets the whole status at once, as GET /api/status gives it (Q11.3)."""
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        status = hello(ws)
    assert status == client.get("/api/status").json()
    assert {"version", "live", "control", "settings", "writes"} <= set(status)


@pytest.mark.writes_settings
def test_another_pages_write_is_pushed_at_once(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A PUT (from the phone, say) reaches this page straight away, not at the next poll."""
    monkeypatch.setattr(server, "SETTINGS_POLL_S", 10.0)  # only the write's wake-up can do it
    monkeypatch.setattr(server, "KEEPALIVE_S", 10.0)
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        hello(ws)
        start = time.monotonic()
        reply = client.put("/api/registers/delay_time", json={"value": "321"})
        status = ws.receive_json()
        took = time.monotonic() - start
    assert status["settings"]["delay_time"]["value"] == 321.0
    assert took < 1.0
    assert status["writes"] == reply.json()["writes"]  # read after the write (Q11.8)


def test_board_switch_shows_within_a_live_poll(
    client: TestClient, fake: FakeFpga, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A board switch flipped (no write) shows at the next 200 ms poll, not the 1 s one."""
    monkeypatch.setattr(server, "SETTINGS_POLL_S", 10.0)
    monkeypatch.setattr(server, "KEEPALIVE_S", 10.0)
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        assert hello(ws)["live"]["distortion_on"] is False
        fake.switches = 0b0001  # SW0: distortion, under Switches control
        status = ws.receive_json()
    assert status["live"]["distortion_on"] is True


def test_meter_shows_within_a_live_poll(
    client: TestClient, fake: FakeFpga, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The gain reduction moves with the playing: it goes with the 200 ms poll, not the 1 s one."""
    monkeypatch.setattr(server, "SETTINGS_POLL_S", 10.0)
    monkeypatch.setattr(server, "KEEPALIVE_S", 10.0)
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        assert hello(ws)["meters"]["comp_reduction"]["raw"] == 0
        fake.comp_reduction = 1024  # 6.0 dB
        status = ws.receive_json()
    assert status["meters"]["comp_reduction"]["text"] == "6.0 dB"


def test_nothing_pushed_until_the_keepalive(client: TestClient) -> None:
    """Q11.1 / Q11.7: no change, no message, except one every KEEPALIVE_S."""
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        first = hello(ws)
        start = time.monotonic()
        second = ws.receive_json()
        gap = time.monotonic() - start
    assert second == first
    assert 0.3 < gap < 1.5  # ~0.5 s: many polls (every 0.02 s) sent nothing


@pytest.mark.writes_settings
def test_writes_counted(client: TestClient) -> None:
    """Q11.8: each write adds one; replies and statuses carry the count."""
    before = client.get("/api/status").json()["writes"]
    first = client.put("/api/registers/delay_mix", json={"value": "0.3"}).json()["writes"]
    second = client.put("/api/control/tremolo", json={"on": True}).json()["writes"]
    assert first == before + 1
    assert second == before + 2
    assert client.get("/api/status").json()["writes"] == second


@pytest.mark.writes_settings
def test_two_pages_both_hear(client: TestClient) -> None:
    """One poll loop for every page: both get the change."""
    # Each page says hello as soon as it connects: on the real board the first
    # status takes longer than the server waits for a hello (TOKEN_WAIT_S).
    with client.websocket_connect("/ws", headers=ORIGIN) as one:
        hello(one)
        with client.websocket_connect("/ws", headers=ORIGIN) as two:
            hello(two)
            client.put("/api/registers/reverb_mix", json={"value": "0.4"})
            for ws in (one, two):
                status = ws.receive_json()
                while status["settings"]["reverb_mix"]["value"] != 0.4:  # a poll may come first
                    status = ws.receive_json()


def test_poll_loop_stops_with_the_last_page(client: TestClient, fake: FakeFpga) -> None:
    """Q11.2: no page open, no polling: the board is left alone."""
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        hello(ws)
    wait_until(lambda: server.live_task.done())
    commands = fake.commands
    time.sleep(0.2)  # ten polls' worth
    assert fake.commands == commands


def test_board_failure_pushed_then_recovers(
    client: TestClient, monkeypatch: pytest.MonkeyPatch, port_under_test: object
) -> None:
    """Q11.9: the board failing is pushed as the 503's words; the status comes back with it."""
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        hello(ws)
        monkeypatch.setattr(server, "port", None)  # as if unplugged
        message = ws.receive_json()
        while "error" not in message:  # a status read just before may come first
            message = ws.receive_json()
        assert message["error"] == "no COM port is open"
        assert "--fake" in message["hint"]
        monkeypatch.setattr(server, "port", port_under_test)  # plugged back in
        message = ws.receive_json()
        assert "version" in message


# --- Safety (Q11.5, Q11.6) ---------------------------------------------------


@pytest.mark.parametrize(
    "headers",
    [
        {**HOST, "origin": "http://evil.example"},  # another web site's page
        {**HOST, "origin": "http://127.0.0.1:9999"},  # another program on this PC
        HOST,  # no Origin: not a browser page of ours
        {"origin": BASE, "host": "evil.example"},  # DNS rebinding (the http Host check's job)
    ],
)
def test_foreign_pages_refused(client: TestClient, headers: dict) -> None:
    """Only this server's own page may connect: Origin and Host are checked."""
    with pytest.raises(WebSocketDisconnect) as refused:
        with client.websocket_connect("/ws", headers=headers) as ws:
            ws.receive_json()
    assert refused.value.code == server.CLOSE_REFUSED


@pytest.mark.parametrize("token", ["wrong", "", None])
def test_lan_wrong_token_closed(
    client: TestClient, monkeypatch: pytest.MonkeyPatch, token: str | None
) -> None:
    """--lan: a wrong or missing token closes the connection with 4401, nothing sent."""
    monkeypatch.setattr(server, "lan_token", "k7mq2xh9ta")
    with pytest.raises(WebSocketDisconnect) as closed:
        with client.websocket_connect("/ws", headers=ORIGIN) as ws:
            ws.send_json({"token": token} if token is not None else {"nothing": 1})
            ws.receive_json()
    assert closed.value.code == server.CLOSE_WRONG_TOKEN


def test_lan_right_token(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> None:
    """--lan: the right token as the first message, then the status."""
    monkeypatch.setattr(server, "lan_token", "k7mq2xh9ta")
    with client.websocket_connect("/ws", headers=ORIGIN) as ws:
        assert "version" in hello(ws, "k7mq2xh9ta")


def test_no_first_message_closed(client: TestClient) -> None:
    """A connection that sends nothing within TOKEN_WAIT_S is closed (not the page)."""
    with pytest.raises(WebSocketDisconnect) as closed:
        with client.websocket_connect("/ws", headers=ORIGIN) as ws:
            ws.receive_json()
    assert closed.value.code == server.CLOSE_WRONG_TOKEN
