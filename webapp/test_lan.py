r"""Tests for the request checks in webapp/server.py: the Host header and the --lan token.

docs/webapp.md Q5.1: localhost by default; --lan adds the PC's own
addresses and a token. These tests set server.allowed_hosts and
server.lan_token by hand (what server.open_to_lan does at start-up), so
nothing here needs a network. They run the same on the fake or the board
(they only read).

Run (repo root, PowerShell):
    .venv\Scripts\python -m pytest webapp -v

Written by Claude (test plumbing).
"""

from collections.abc import Iterator

import pytest
import server
from fastapi.testclient import TestClient

# A made-up home network address for the PC, and a made-up token.
PC_ADDRESS = "192.168.1.20"
TOKEN = "k7mq2xh9ta"


def client_for(host: str) -> TestClient:
    """A test client whose requests are addressed to this host (their Host header).

    Args:
        host: e.g. "127.0.0.1" or "192.168.1.20".

    Returns:
        A TestClient for server.app.
    """
    return TestClient(server.app, base_url=f"http://{host}:8000")


@pytest.fixture
def lan() -> Iterator[None]:
    """Start-up with --lan for one test (PC address allowed, token set); put it back after."""
    saved_hosts = set(server.allowed_hosts)
    server.allowed_hosts.add(PC_ADDRESS)
    server.lan_token = TOKEN
    yield
    server.allowed_hosts.clear()
    server.allowed_hosts.update(saved_hosts)
    server.lan_token = None


def bearer(token: str) -> dict[str, str]:
    """The header the page sends with the token.

    Args:
        token: the token.

    Returns:
        {"Authorization": "Bearer <token>"}.
    """
    return {"Authorization": f"Bearer {token}"}


# --- The Host check (all the time, --lan or not) -------------------------------


@pytest.mark.parametrize("host", ["127.0.0.1", "localhost", "LOCALHOST"])
def test_localhost_names_are_answered(host: str) -> None:
    """The PC's own names work without --lan (and without a token)."""
    assert client_for(host).get("/api/status").status_code == 200


@pytest.mark.parametrize("host", ["evil.example.com", PC_ADDRESS, "testserver"])
def test_other_host_names_are_refused_without_lan(host: str) -> None:
    """A request addressed to any other name gets a verbose 400, before any endpoint."""
    reply = client_for(host).get("/api/status")
    assert reply.status_code == 400
    assert host.lower() in reply.json()["detail"]["error"]
    assert "address the server printed" in reply.json()["detail"]["hint"]


def test_the_page_is_refused_for_a_foreign_host_too() -> None:
    """The Host check covers the page and its files, not just the API."""
    assert client_for("evil.example.com").get("/").status_code == 400
    assert client_for("evil.example.com").get("/static/app.js").status_code == 400


def test_foreign_host_with_the_token_is_still_refused(lan: None) -> None:
    """With --lan, the token doesn't get round the Host check."""
    reply = client_for("evil.example.com").get("/api/status", headers=bearer(TOKEN))
    assert reply.status_code == 400


@pytest.mark.parametrize(
    "header, name",
    [
        ("192.168.1.20:8000", "192.168.1.20"),
        ("LocalHost:8000", "localhost"),
        ("localhost", "localhost"),
        ("[::1]:8000", "[::1]"),
        ("", ""),
    ],
)
def test_host_name_only(header: str, name: str) -> None:
    """The port comes off and the name is lower case (an IPv6 address keeps its colons)."""
    assert server.host_name_only(header) == name


# --- The token (--lan only) ----------------------------------------------------


def test_no_token_needed_without_lan() -> None:
    """Localhost only (the default): no token, as before."""
    assert server.lan_token is None
    assert client_for("127.0.0.1").get("/api/status").status_code == 200


@pytest.mark.parametrize("host", [PC_ADDRESS, "127.0.0.1"])
def test_lan_without_token_is_401(lan: None, host: str) -> None:
    """With --lan, no token is a verbose 401, from the phone or from the PC itself."""
    reply = client_for(host).get("/api/status")
    assert reply.status_code == 401
    assert reply.headers["WWW-Authenticate"] == "Bearer"
    assert "had none" in reply.json()["detail"]["error"]
    assert "QR code" in reply.json()["detail"]["hint"]


@pytest.mark.parametrize(
    "header",
    [
        f"Bearer {TOKEN[:-1]}",  # one character short
        f"Bearer {TOKEN}x",  # one too many
        f"Bearer {TOKEN.upper()}",  # tokens are lower case: case matters
        "Bearer ",
        "Bearer é",  # not plain ASCII: refused, not a crash (compare_digest takes bytes)
    ],
)
def test_lan_wrong_token_is_401(lan: None, header: str) -> None:
    """A wrong token is a 401 that says so (and that the token changes each start)."""
    # Sent as Latin-1 bytes: httpx refuses a str header that isn't ASCII,
    # but a browser or a script could send those bytes.
    raw = {"Authorization": header.encode("latin-1")}
    reply = client_for(PC_ADDRESS).get("/api/status", headers=raw)
    assert reply.status_code == 401
    assert reply.json()["detail"]["error"] == "wrong token"


@pytest.mark.parametrize("header", [TOKEN, f"Basic {TOKEN}", f"bearer{TOKEN}"])
def test_lan_token_without_bearer_is_401(lan: None, header: str) -> None:
    """The token alone, or under another scheme, counts as no token."""
    reply = client_for(PC_ADDRESS).get("/api/status", headers={"Authorization": header})
    assert reply.status_code == 401
    assert "had none" in reply.json()["detail"]["error"]


def test_lan_right_token_works(lan: None) -> None:
    """With the right token, reads and writes work from the phone's side."""
    phone = client_for(PC_ADDRESS)
    assert phone.get("/api/status", headers=bearer(TOKEN)).status_code == 200
    reply = phone.put("/api/control/pc_control", json={"on": True}, headers=bearer(TOKEN))
    assert reply.status_code == 200
    assert reply.json()["control"]["pc_control"] is True


def test_lan_refused_request_never_reaches_the_board(lan: None, port_under_test: object) -> None:
    """A PUT without the token changes nothing on the board."""
    phone = client_for(PC_ADDRESS)
    before = phone.get("/api/registers/control", headers=bearer(TOKEN)).json()["raw"]
    assert phone.put("/api/control/pc_control", json={"on": True}).status_code == 401
    after = phone.get("/api/registers/control", headers=bearer(TOKEN)).json()["raw"]
    assert after == before


def test_lan_page_and_files_need_no_token(lan: None) -> None:
    """The page loads without the token (it has to, to ask for it); the API doesn't."""
    phone = client_for(PC_ADDRESS)
    assert phone.get("/").status_code == 200
    assert phone.get("/static/app.js").status_code == 200
    assert phone.get("/static/pico.min.css").status_code == 200
    assert phone.get("/api/registers").status_code == 401
    assert phone.get("/docs").status_code == 401  # /docs could call the API
    assert phone.get("/openapi.json").status_code == 401


@pytest.mark.parametrize(
    "path, needs",
    [
        ("/", False),
        ("/static/app.js", False),
        ("/api/status", True),
        ("/docs", True),
        ("/static", True),  # not the folder itself, only files in it
        ("/staticfoo", True),
    ],
)
def test_needs_token(path: str, needs: bool) -> None:
    """Only the page and the files under /static/ go without the token."""
    assert server.needs_token(path) is needs


# --- Making the token and finding the addresses -------------------------------


def test_token_shape() -> None:
    """10 characters, all from the easy-to-read alphabet, different each time."""
    tokens = {server.make_token() for _ in range(100)}
    assert len(tokens) == 100
    for token in tokens:
        assert len(token) == server.TOKEN_LENGTH == 10
        assert set(token) <= set(server.TOKEN_ALPHABET)
    for confusing in "0o1li":
        assert confusing not in server.TOKEN_ALPHABET


def test_lan_addresses_leave_out_loopback(monkeypatch: pytest.MonkeyPatch) -> None:
    """127.x and repeats are dropped; the route's address comes first."""

    class Probe:
        """Stands in for the UDP socket: says the route goes out from 192.168.1.20."""

        def __enter__(self) -> "Probe":
            return self

        def __exit__(self, *exc: object) -> None:
            pass

        def connect(self, address: tuple) -> None:
            pass

        def getsockname(self) -> tuple:
            return (PC_ADDRESS, 50000)

    monkeypatch.setattr(server.socket, "socket", lambda *args: Probe())
    monkeypatch.setattr(
        server.socket,
        "getaddrinfo",
        lambda *args: [
            (None, None, None, "", ("127.0.0.1", 0)),
            (None, None, None, "", ("172.20.0.1", 0)),  # e.g. a virtual adapter
            (None, None, None, "", (PC_ADDRESS, 0)),
        ],
    )
    assert server.lan_addresses() == [PC_ADDRESS, "172.20.0.1"]


def test_lan_addresses_without_a_network(monkeypatch: pytest.MonkeyPatch) -> None:
    """No network at all: an empty list (open_to_lan then stops with a message)."""

    def no_network(*args: object) -> None:
        raise OSError("Network is unreachable")

    monkeypatch.setattr(server.socket, "socket", no_network)
    monkeypatch.setattr(server.socket, "getaddrinfo", no_network)
    assert server.lan_addresses() == []
