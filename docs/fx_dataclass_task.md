# Laptop task: the fx.py half of the `Register` dataclass change

Written 2026-12-06 (on the phone, with Claude) so this can be done alone at
the laptop. Background and the reasons: [webapp.md](webapp.md) sections 3,
4 and 8. Claude has already changed `webapp/server.py`, `conftest.py` and
`test_server.py` to use the new fx.py; **you write fx.py** (and one method
in `model/fake_fpga.py`).

## 0. Start

```powershell
git fetch
git checkout webapp-dataclass
git pull
.venv\Scripts\python -m pip install -r model\requirements.txt
.venv\Scripts\python -m pytest webapp -q
```

**Expect it to fail now**, before running a single test: `AttributeError:
'tuple' object has no attribute 'read_only'` (from `webapp/conftest.py`).
That is the point: the web app already uses the new fx.py, which doesn't
exist yet. GitHub's "Python checks" is red on this branch for the same
reason. Each step below gets further.

## 1. The dataclasses and `REGISTERS`

- A `Register` dataclass, `@dataclass(frozen=True)`, with exactly these
  field names (the server uses them): `addr` (int), `fmt` (str),
  `read_only` (bool, default `False`).
- `REGISTERS` keeps its keys and its order; each value becomes a
  `Register`. Only `live` and `version` are `read_only=True`. The `fmt`
  strings stay as they are (`"delay"`, `"rate"`, ...): a test checks
  `delay_time` is `0x06` / `"delay"`.
- Fix the **5 places in fx.py** that still use the old tuples: they fail
  loudly ("cannot unpack" / "not subscriptable"). Today they are in
  `show_status` (2 lines with `[0]`, 1 unpack) and `main` (2 unpacks).
- `fx.py write version 1` should now refuse a read-only register itself,
  with a clear message, before sending anything.

Check: `.venv\Scripts\python model\fx.py` (the self-test) passes. pytest
now runs but still fails: **23 failed, 13 passed, 1 xfailed** (the tables
in step 2 are missing; the failures say `module 'fx' has no attribute
'SETTINGS'` and similar).

## 2. Move the three tables into fx.py

Put these in fx.py, **with these names, keys and order** (they were in
server.py at commit `db13cff`). `SETTINGS` must be a **list** (a test
compares it with `==` to a list), in this order:

```python
LIVE_BITS = {
    "distortion_on": 0,
    "soft_clip": 1,  # 1 = soft clip, 0 = hard clip
    "tremolo_on": 2,
    "tone_on": 3,
    "sw0": 4,
    "sw1": 5,
    "sw2": 6,
    "pc_control": 7,  # 1 = the PC decides, 0 = the switches decide
    "sw3": 8,
    "delay_on": 9,
    "mod_delay_on": 10,
}
SETTINGS = [
    "out_gain",
    "drive_gain",
    "threshold",
    "tremolo_depth",
    "tremolo_rate",
    "mod_rate",
    "mod_base",
    "mod_depth",
    "mod_feedback",
    "mod_mix",
    "delay_time",
    "delay_feedback",
    "delay_mix",
]
CONTROL_BITS = {
    "distortion": 0,
    "soft_clip": 1,  # 1 = soft clip, 0 = hard clip
    "tremolo": 2,
    "tone": 3,
    "delay": 4,
    "mod_delay": 5,
    "pc_control": 7,  # 1 = the PC decides, 0 = the board's switches decide
}
```

Then make `show_status` use `LIVE_BITS` and `SETTINGS` instead of its own
bit numbers and its own list of names.

**Don't rename the keys.** Besides the tests, the page
(`webapp/static/app.js`) uses the `LIVE_BITS` and `CONTROL_BITS` names
(`tremolo_on`, `soft_clip`, `pc_control`, ...), and no test covers the
page: a renamed key would quietly break it.

Check: `.venv\Scripts\python -m pytest webapp -q` → **36 passed, 1
xfailed**. Also start `webapp\server.py --fake` and look at the page.

## 3. The format table (unit, decimal places)

One entry per format name used in `REGISTERS` (`"q3_13"`, `"rate"`,
`"delay"`, ...), each with a unit (text; `""` for none) and a number of
decimal places. Your design and your names: **nothing uses or checks it
yet.** The next step (the sliders, Claude) will use it for the numbers +
units the page shows (webapp.md Q4.3), so tell Claude the names when you
push. Ideally `from_raw` uses it too, so the command line and the page
round the same way.

## 4. Clear the receive buffer (the late-reply bug)

- In `send_command`, before sending: `port.reset_input_buffer()` (throws
  away any late reply still waiting). pyserial's `Serial` already has it.
- Add `reset_input_buffer(self) -> None` to the `Port` Protocol in fx.py
  and to `FakeFpga` in **model/fake_fpga.py** (empty the reply bytes
  waiting, `self._tx`). The test stubs in `webapp/test_server.py` already
  have it.

Check: pytest now reports **1 failed, 36 passed**, the failure being
`XPASS(strict)` on `test_late_reply_does_not_shift_later_reads`. **That means your fix
works**: the test was marked "expected to fail" (`@pytest.mark.xfail`),
and strict mode turns an unexpected pass into a failure as a reminder.
Delete the `@pytest.mark.xfail(...)` lines above that test (and the
"Expected to FAIL" sentences in its docstring). Then: **37 passed.**

## 5. Finish

```powershell
.venv\Scripts\ruff check --fix model webapp
.venv\Scripts\ruff format model webapp
.venv\Scripts\python model\fx.py
.venv\Scripts\python -m pytest webapp -v          # 37 passed
git add -A; git commit -m "fx.py: Register dataclass, ..."; git push
```

GitHub's "Python checks" should go green on `webapp-dataclass`. Then merge
it into `webapp-spec`:

```powershell
git checkout webapp-spec
git pull
git merge webapp-dataclass
git push
```

Optional, on the Vivado PC with the board: `pytest webapp -v --board COMx`
→ 27 passed, 10 skipped.

Not part of this task: `EXPECTED_VERSION` stays 4 (no ctrl_regs change).
