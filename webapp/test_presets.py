r"""Tests for the presets in webapp/server.py (docs/webapp.md section 10).

Run (repo root, PowerShell), with the other web app tests:
    .venv\Scripts\python -m pytest webapp -v                  fake FPGA, no board
    .venv\Scripts\python -m pytest webapp -v --board COM15    the real Arty

Every test gets its own empty presets file in pytest's tmp_path (the
`presets_file` fixture), so the committed webapp/presets.json is never
written; only test_committed_presets_all_load reads it. Loading a preset
writes settings, so on the board every test here is writes_settings
(conftest.py puts them all back afterwards).

Written by Claude (test plumbing, as CLAUDE.md allows testbenches).
"""

import json
import re
from pathlib import Path

import pytest
import server
from fastapi.testclient import TestClient

from fake_fpga import FakeFpga

# 127.0.0.1: the server refuses requests addressed to any other name.
client = TestClient(server.app, base_url="http://127.0.0.1:8000")

# Every test here may change settings (loading a preset writes them all).
pytestmark = pytest.mark.writes_settings

# The committed starter file, read before any test points the server elsewhere.
COMMITTED_FILE = server.PRESETS_FILE


@pytest.fixture(autouse=True)
def presets_file(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """Point the server at an empty presets file of this test's own.

    Args:
        tmp_path: a new empty folder for this test (pytest makes it).
        monkeypatch: puts server.PRESETS_FILE back after the test.

    Returns:
        The file's path (it doesn't exist until something is saved).
    """
    path = tmp_path / "presets.json"
    monkeypatch.setattr(server, "PRESETS_FILE", path)
    return path


def put(name: str, value: str) -> None:
    """Set one register through the API, and check it worked.

    Args:
        name: the register, e.g. "delay_time".
        value: in its unit, e.g. "300".
    """
    reply = client.put(f"/api/registers/{name}", json={"value": value})
    assert reply.status_code == 200, reply.text


def switch(bit: str, on: bool) -> None:
    """Turn one control bit on or off through the API, and check it worked.

    Args:
        bit: e.g. "tremolo", or "pc_control".
        on: True for on.
    """
    reply = client.put(f"/api/control/{bit}", json={"on": on})
    assert reply.status_code == 200, reply.text


def setting(name: str) -> float:
    """Read one setting's value (in its unit) through the API.

    Args:
        name: the register, e.g. "delay_time".

    Returns:
        The value the board holds, rounded as the page shows it.
    """
    return client.get(f"/api/registers/{name}").json()["value"]


def preset_names() -> list[str]:
    """The names in the preset list, in its order."""
    return [preset["name"] for preset in client.get("/api/presets").json()]


def write_file(path: Path, presets: list[dict]) -> None:
    """Write a presets file by hand (as a hand edit, or an older file, would be).

    Args:
        path: the file.
        presets: the list to put in it.
    """
    path.write_text(json.dumps({"presets": presets}), encoding="utf-8")


# --- Listing, saving, getting ------------------------------------------------


def test_no_file_no_presets() -> None:
    """A checkout with no presets file lists none (it isn't an error)."""
    reply = client.get("/api/presets")
    assert reply.status_code == 200
    assert reply.json() == []


def test_save_holds_what_the_board_holds() -> None:
    """Saving reads the board (Q10.8): its switches and settings, in units, as text."""
    switch("pc_control", True)
    switch("tremolo", True)
    switch("delay", True)
    put("delay_time", "300")
    put("tremolo_rate", "6")

    reply = client.put("/api/presets/Slow echo")
    assert reply.status_code == 200, reply.text
    preset = reply.json()
    assert preset["name"] == "Slow echo"
    assert preset["effects"]["tremolo"] is True
    assert preset["effects"]["delay"] is True
    assert preset["effects"]["reverb"] is False
    assert preset["settings"]["delay_time"] == "300.0"
    assert float(preset["settings"]["tremolo_rate"]) == pytest.approx(6, abs=0.001)
    assert preset_names() == ["Slow echo"]
    assert client.get("/api/presets/Slow echo").json() == preset


def test_preset_holds_effects_not_output_or_pc_control() -> None:
    """Q10.1: every effect switch and effect setting; not out_gain, not pc_control."""
    preset = client.put("/api/presets/All").json()
    assert set(preset["effects"]) == set(server.fx.CONTROL_BITS) - {"pc_control"}
    assert set(preset["settings"]) == set(server.fx.SETTINGS) - {"out_gain"}
    assert all(isinstance(text, str) for text in preset["settings"].values())


def test_file_is_json_with_unix_line_ends(presets_file: Path) -> None:
    """The file is readable JSON, ends lines with LF only (no git noise), and no .new is left."""
    client.put("/api/presets/Clean")
    data = presets_file.read_bytes()
    assert b"\r\n" not in data
    assert data.endswith(b"}\n")
    assert json.loads(data)["presets"][0]["name"] == "Clean"
    assert list(presets_file.parent.iterdir()) == [presets_file]  # presets.json.new renamed away


def test_save_keeps_the_order_new_ones_at_the_end() -> None:
    """New presets go at the end; replacing one keeps its place."""
    for name in ["One", "Two", "Three"]:
        client.put(f"/api/presets/{name}")
    client.put("/api/presets/Two")
    assert preset_names() == ["One", "Two", "Three"]


def test_list_gives_group_about_and_untested(presets_file: Path) -> None:
    """The list carries what the drop-down shows; a plain preset has none of it."""
    warm = {"name": "Warm", "group": "Clean", "about": "jazz", "untested": True}
    write_file(presets_file, [{**warm, "effects": {}, "settings": {}}])
    client.put("/api/presets/Mine")
    plain = {"name": "Mine", "group": None, "about": None, "untested": False}
    assert client.get("/api/presets").json() == [warm, plain]


def test_saving_over_an_untested_preset(presets_file: Path) -> None:
    """It stays in its group, and the untested mark goes: it has been tried now."""
    warm = {"name": "Warm", "group": "Clean", "about": "jazz", "untested": True}
    write_file(presets_file, [{**warm, "effects": {}, "settings": {}}])
    client.put("/api/presets/Warm")
    assert client.get("/api/presets").json() == [{**warm, "untested": False}]


def save_in_group(name: str, group: str | None) -> dict:
    """Save a preset in a group (None: in no group), and check it worked."""
    reply = client.put(f"/api/presets/{name}", json={"group": group})
    assert reply.status_code == 200, reply.text
    return reply.json()


def test_save_into_a_new_group_then_join_it() -> None:
    """A new group is made by using it; "my songs" joins "My songs"."""
    assert save_in_group("One", "My songs")["group"] == "My songs"
    assert save_in_group("Two", "my songs")["group"] == "My songs"
    groups = [preset["group"] for preset in client.get("/api/presets").json()]
    assert groups == ["My songs", "My songs"]


def test_saving_over_a_preset_can_move_it() -> None:
    """Its group is kept unless the save gives another, or null for none."""
    save_in_group("One", "Clean")
    assert client.put("/api/presets/One").json()["group"] == "Clean"
    assert client.put("/api/presets/One", json={}).json()["group"] == "Clean"
    assert save_in_group("One", "Heavy")["group"] == "Heavy"
    assert "group" not in save_in_group("One", None)


def test_deleting_the_last_in_a_group_removes_the_group() -> None:
    """A group is only its presets: nothing of it is left behind."""
    save_in_group("One", "Clean")
    save_in_group("Two", "Heavy")
    assert client.delete("/api/presets/One").json() == {"deleted": "One"}
    assert [preset["group"] for preset in client.get("/api/presets").json()] == ["Heavy"]


@pytest.mark.parametrize("group", ["", " Clean", "Clean ", "Lead!", "a" * 31])
def test_bad_group_names_refused(group: str) -> None:
    """400, and nothing is saved."""
    reply = client.put("/api/presets/One", json={"group": group})
    assert reply.status_code == 400
    assert "group name" in reply.json()["detail"]["error"]
    assert preset_names() == []


def test_names_ignore_case() -> None:
    """Q10.9: "Hall" and "hall" are the same preset; saving replaces it, as typed now."""
    switch("pc_control", True)
    switch("reverb", True)
    client.put("/api/presets/Hall")
    switch("reverb", False)
    reply = client.put("/api/presets/hall")
    assert reply.status_code == 200
    assert preset_names() == ["hall"]  # one preset, the new spelling
    assert client.get("/api/presets/HALL").json()["effects"]["reverb"] is False


@pytest.mark.parametrize(
    "name",
    ["Lead!", "a" * 31, " Lead", "Lead ", "Café", "a.b"],
)
def test_bad_names_refused(name: str) -> None:
    """Q10.9: 1 .. 30 letters, digits, spaces, - and _, no space at either end."""
    reply = client.put(f"/api/presets/{name}")
    assert reply.status_code == 400
    assert "1 .. 30 letters" in reply.json()["detail"]["hint"]
    assert preset_names() == []


@pytest.mark.parametrize("name", ["a", "a" * 30, "Clean verse", "lead-2_b"])
def test_good_names_kept_as_typed(name: str) -> None:
    """Names at the limits, with spaces, digits, - and _ are fine, and kept exactly."""
    reply = client.put(f"/api/presets/{name}")
    assert reply.status_code == 200, reply.text
    assert preset_names() == [name]


def test_unknown_preset_is_404() -> None:
    """Getting, loading or deleting a preset that isn't there: a 404 that says so."""
    for method, url in [
        ("GET", "/api/presets/Nope"),
        ("POST", "/api/presets/Nope/load"),
        ("DELETE", "/api/presets/Nope"),
    ]:
        reply = client.request(method, url)
        assert reply.status_code == 404, (method, url)
        assert "no preset called 'Nope'" in reply.json()["detail"]["error"]


def test_broken_file_is_a_clear_500(presets_file: Path) -> None:
    """A hand edit gone wrong (or a git conflict) says which file and how to get it back."""
    presets_file.write_text('{"presets": [\n<<<<<<< HEAD', encoding="utf-8")
    reply = client.get("/api/presets")
    assert reply.status_code == 500
    assert "presets.json can't be read" in reply.json()["detail"]["error"]
    assert "git checkout webapp/presets.json" in reply.json()["detail"]["hint"]


# --- Loading -----------------------------------------------------------------


def test_load_puts_the_sound_back() -> None:
    """Save, change everything, load: the switches and settings come back, PC control on."""
    switch("pc_control", True)
    switch("delay", True)
    put("delay_time", "320")
    put("reverb_mix", "0.4")
    client.put("/api/presets/Mine")

    switch("delay", False)
    switch("tremolo", True)
    put("delay_time", "100")
    put("reverb_mix", "0.1")
    switch("pc_control", False)

    reply = client.post("/api/presets/mine/load")  # any case
    assert reply.status_code == 200, reply.text
    body = reply.json()
    assert body["preset"] == "Mine"
    assert body["not_in_preset"] == []
    assert body["not_on_board"] == []
    # The reply is a full status (Q10.7), read back from the board.
    assert body["control"]["pc_control"] is True
    assert body["control"]["delay"] is True
    assert body["control"]["tremolo"] is False
    assert body["settings"]["delay_time"]["value"] == 320.0
    assert body["settings"]["reverb_mix"]["value"] == 0.4
    assert setting("delay_time") == 320.0


def test_load_is_exact(fake: FakeFpga) -> None:
    """A loaded preset gives back the very register values saved, not rounded neighbours."""
    # 8: a raw value that the page's decimal places don't give back (e.g. a
    # delay of 8 samples is 0.1667 ms, "0.2" ms would load as 10 samples).
    for name in server.PRESET_SETTINGS:
        fake.regs[server.fx.REGISTERS[name].addr] = 8
    saved = dict(fake.regs)
    client.put("/api/presets/Odd")
    for name in server.PRESET_SETTINGS:
        fake.regs[server.fx.REGISTERS[name].addr] = 0x0800
    client.post("/api/presets/Odd/load")
    for name in server.PRESET_SETTINGS:
        addr = server.fx.REGISTERS[name].addr
        assert fake.regs[addr] == saved[addr], name


def test_load_leaves_out_gain_alone() -> None:
    """Q10.1: out_gain is about what the output feeds, not the sound."""
    put("out_gain", "0.5")
    client.put("/api/presets/Quiet")
    put("out_gain", "1.0")
    client.post("/api/presets/Quiet/load")
    assert setting("out_gain") == 1.0


def test_load_writes_settings_then_control(monkeypatch: pytest.MonkeyPatch) -> None:
    """Q10.6: every setting first, the control register (the switches) last."""
    client.put("/api/presets/Order")
    written: list[int] = []
    real_write = server.fx.write_reg

    def recording_write(port: object, reg: int, value: int) -> None:
        written.append(reg)
        real_write(port, reg, value)

    monkeypatch.setattr(server.fx, "write_reg", recording_write)
    client.post("/api/presets/Order/load")
    control = server.fx.REGISTERS["control"].addr
    assert written[-1] == control
    assert written.count(control) == 1
    assert len(written) == len(server.PRESET_SETTINGS) + 1


def test_bad_value_in_file_changes_nothing(presets_file: Path) -> None:
    """A value fx.py refuses stops the load before the board is touched."""
    switch("pc_control", True)
    put("delay_time", "200")
    preset = client.put("/api/presets/Broken").json()
    preset["effects"]["reverb"] = True
    preset["settings"]["delay_time"] = "250"
    preset["settings"]["reverb_mix"] = "7"  # past 1.0
    write_file(presets_file, [preset])

    reply = client.post("/api/presets/Broken/load")
    assert reply.status_code == 400
    detail = reply.json()["detail"]
    assert detail["register"] == "reverb_mix"
    assert detail["value"] == "7"
    assert "presets.json" in detail["hint"]
    assert setting("delay_time") == 200.0  # nothing written
    assert client.get("/api/status").json()["control"]["reverb"] is False


def test_missing_settings_left_as_they_are(presets_file: Path) -> None:
    """Q10.3: a preset saved before a setting existed leaves it as the board has it."""
    switch("pc_control", True)
    switch("tremolo", True)
    preset = client.put("/api/presets/Old").json()
    del preset["settings"]["delay_time"]
    del preset["effects"]["tremolo"]
    write_file(presets_file, [preset])
    put("delay_time", "333")

    body = client.post("/api/presets/Old/load").json()
    assert body["not_in_preset"] == ["delay_time", "tremolo"]
    assert setting("delay_time") == 333.0
    assert body["control"]["tremolo"] is True  # left on


def test_settings_the_board_lacks_are_skipped(presets_file: Path, fake: FakeFpga) -> None:
    """Q10.3: one fx.py doesn't know, or the board NAKs (an older bitstream): skipped, listed."""
    preset = client.put("/api/presets/Newer").json()
    # A later version's setting and effect (made up: the gate and then the
    # compressor, the old examples, now exist).
    preset["settings"]["phaser_rate"] = "4"
    preset["effects"]["phaser"] = True
    write_file(presets_file, [preset])
    del fake.regs[server.fx.REGISTERS["reverb_mix"].addr]  # this "bitstream" has no reverb_mix

    reply = client.post("/api/presets/Newer/load")
    assert reply.status_code == 200, reply.text
    body = reply.json()
    assert sorted(body["not_on_board"]) == ["phaser", "phaser_rate", "reverb_mix"]
    assert body["settings"]["reverb_mix"] is None  # status says so too
    assert body["control"]["pc_control"] is True  # the rest still loaded


def test_saving_skips_settings_the_board_lacks(fake: FakeFpga) -> None:
    """An older bitstream: the preset just doesn't have that setting."""
    del fake.regs[server.fx.REGISTERS["reverb_mix"].addr]
    preset = client.put("/api/presets/Older").json()
    assert "reverb_mix" not in preset["settings"]
    assert "reverb_damp" in preset["settings"]


# --- Deleting ----------------------------------------------------------------


def test_delete() -> None:
    """Deleting one leaves the others, in order; the name's case doesn't matter."""
    for name in ["One", "Two", "Three"]:
        client.put(f"/api/presets/{name}")
    reply = client.delete("/api/presets/two")
    assert reply.status_code == 200
    assert reply.json() == {"deleted": "Two"}
    assert preset_names() == ["One", "Three"]
    assert client.get("/api/presets/Two").status_code == 404


# --- Default (every setting back to its power-on value) ----------------------


def top_generic(text: str, name: str) -> float:
    """Read one generic's default from rtl/top.vhd.

    Args:
        text: the file.
        name: the generic, e.g. "g_delay_ms".

    Returns:
        Its value; VHDL's 2 ** n is the same in Python.
    """
    found = re.search(rf"^\s*{name}\s*:[^:]*:=\s*([-0-9.* ]+?)\s*(;|--|$)", text, re.MULTILINE)
    assert found, name
    base, _, power = found[1].partition("**")
    return float(base) ** int(power) if power else float(base)


def test_defaults_match_top() -> None:
    """fx.DEFAULTS is what top.vhd powers up with: every setting, same register value."""
    text = (Path(__file__).parents[1] / "rtl" / "top.vhd").read_text(encoding="utf-8")
    fx = server.fx
    in_units = {
        "tremolo_rate": "g_tremolo_rate_hz",
        "tremolo_depth": "g_tremolo_depth",
        "delay_time": "g_delay_ms",
        "delay_feedback": "g_delay_feedback",
        "delay_mix": "g_delay_mix",
        "mod_rate": "g_mod_rate_hz",
        "mod_base": "g_mod_base_ms",
        "mod_depth": "g_mod_depth_ms",
        "mod_feedback": "g_mod_feedback",
        "mod_mix": "g_mod_mix",
        "reverb_feedback": "g_reverb_feedback",
        "reverb_damp": "g_reverb_damp",
        "reverb_mix": "g_reverb_mix",
        "gate_threshold": "g_gate_threshold_dbfs",
        "gate_fade": "g_gate_fade_ms",
        "comp_threshold": "g_comp_threshold_dbfs",
        "comp_ratio": "g_comp_ratio",
        "comp_makeup": "g_comp_makeup_db",
    }
    expected = {
        name: fx.to_raw(fx.REGISTERS[name].fmt, str(top_generic(text, generic)))
        for name, generic in in_units.items()
    }
    expected["out_gain"] = round(top_generic(text, "g_gain")) >> 2  # Q3.15 -> Q3.13
    expected["drive_gain"] = round(top_generic(text, "g_drive_gain")) >> 2
    expected["threshold"] = round(top_generic(text, "g_threshold")) >> 7  # Q0.23 -> Q0.16
    expected["comp_attack"] = round(top_generic(text, "g_comp_attack_shift"))
    expected["tone_cutoff"] = round(top_generic(text, "g_tone_cutoff_row"))
    assert set(fx.DEFAULTS) == set(fx.SETTINGS)
    raws = {name: fx.to_raw(fx.REGISTERS[name].fmt, text) for name, text in fx.DEFAULTS.items()}
    assert raws == expected


def test_the_fake_powers_up_with_the_defaults() -> None:
    """A new fake FPGA holds the same settings as the real pedal at power-on."""
    fake = FakeFpga()
    for name, text in server.fx.DEFAULTS.items():
        register = server.fx.REGISTERS[name]
        assert fake.regs[register.addr] == server.fx.to_raw(register.fmt, text), name


def test_defaults_put_everything_back() -> None:
    """Every setting (out_gain too) back to its default, every effect off, PC control on."""
    for bit in server.fx.CONTROL_BITS:
        switch(bit, True)
    changed = {"out_gain": "0.02", "delay_time": "300", "comp_attack": "0.33", "reverb_mix": "0.5"}
    for name, value in changed.items():
        put(name, value)

    reply = client.post("/api/defaults")
    assert reply.status_code == 200, reply.text
    body = reply.json()
    assert body["not_on_board"] == []
    for name, text in server.fx.DEFAULTS.items():
        raw = server.fx.to_raw(server.fx.REGISTERS[name].fmt, text)
        assert body["settings"][name]["raw"] == raw, name
    assert [bit for bit, on in body["control"].items() if on] == ["pc_control"]
    assert preset_names() == []  # not a preset: nothing saved


def test_defaults_on_an_older_board(fake: FakeFpga) -> None:
    """A setting the board doesn't have is skipped and listed; the rest go back."""
    del fake.regs[server.fx.REGISTERS["comp_attack"].addr]
    put("delay_time", "300")
    body = client.post("/api/defaults").json()
    assert body["not_on_board"] == ["comp_attack"]
    assert body["settings"]["delay_time"]["value"] == 250.0


# --- The committed starter presets -------------------------------------------


def test_committed_presets_all_load(monkeypatch: pytest.MonkeyPatch) -> None:
    """Every preset in webapp/presets.json loads: names fine, values fx.py accepts.

    Catches a starter preset broken by a hand edit, or by a change to
    fx.py's ranges. Only loads, so the committed file is never written.
    """
    monkeypatch.setattr(server, "PRESETS_FILE", COMMITTED_FILE)
    names = preset_names()
    assert len(names) >= 5
    assert len({name.casefold() for name in names}) == len(names)  # no two the same
    for name in names:
        assert server.PRESET_NAME.fullmatch(name), name
        reply = client.post(f"/api/presets/{name}/load")
        assert reply.status_code == 200, (name, reply.text)
        assert reply.json()["not_on_board"] == [], name


def test_committed_groups_are_whole() -> None:
    """A preset in a group has every setting and every effect but the hum notch.

    The hum notch is for the room, not the sound, so these leave it as it is.
    """
    presets = json.loads(COMMITTED_FILE.read_text(encoding="utf-8"))["presets"]
    grouped = [preset for preset in presets if "group" in preset]
    assert {preset["group"] for preset in grouped} == {"Clean", "Crunch", "Heavy", "Space"}
    for preset in grouped:
        assert list(preset["settings"]) == server.PRESET_SETTINGS, preset["name"]
        assert set(server.PRESET_BITS) - set(preset["effects"]) <= {"hum_notch"}, preset["name"]
