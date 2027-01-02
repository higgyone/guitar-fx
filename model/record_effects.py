r"""Records each effect from the board so you can hear it.

Plays a synthetic plucked-guitar riff out of the USB audio adapter into the
board, sets one effect at a time over the UART (fx.py), records the board's
output on the adapter's mic input, and writes one WAV per effect. Needs the
USB audio loopback: adapter out -> preamp / Pmod I2S2 in, Pmod I2S2 out ->
adapter mic in (the setup used for the delay and chorus board tests).

Each WAV is trimmed by the loop latency (~250 ms) and level-matched (same
RMS, peak capped), so the distortions don't sound better just by being
louder. The board's real output levels are printed. At the end the board
is handed back to the switches with its reset settings.

Usage (repo root):
    .venv\Scripts\python model\record_effects.py
    .venv\Scripts\python model\record_effects.py 08_chorus 07_flanger
    .venv\Scripts\python model\record_effects.py 10_small_room 12_hall
    add --port COM15 to pick the Arty's COM port by hand (default: found by its USB IDs)
    .venv\Scripts\python model\record_effects.py --list
    .venv\Scripts\python -m sounddevice      (find the --play / --rec numbers)

Output: sim/out/effects/ (gitignored), 00_source.wav plus one per effect.
"""

import argparse
import subprocess
import sys
from pathlib import Path

import numpy as np
import sounddevice as sd
from numpy.typing import NDArray
from scipy.io import wavfile

import fx

FS = 48000
REPO = Path(__file__).resolve().parent.parent
FX_PY = REPO / "model" / "fx.py"
AMP = 0.3  # playback peak, of full scale
TRIM_S = 0.240  # loop latency is ~252..262 ms; cut a little less
TAIL_S = 3.0  # recorded after the riff, for echoes and reverb tails (as reverb_model.py)
TARGET_RMS = 0.1  # level matching
PEAK_MAX = 0.95

# The pedal's settings at power-on, from fx.py. Written back at the end.
RESTORE = dict(fx.DEFAULTS)

# The settings each effect is recorded with: the same, but out_gain 1.0
# (power-on value 1/32) lifts the recording well above the noise.
BASE = {**fx.DEFAULTS, "out_gain": "1.0"}

CHORUS = {"mod_base": "15", "mod_depth": "5", "mod_feedback": "0", "mod_rate": "0.8"}


def room(size: float, damp: float, mix: float) -> dict[str, str]:
    """Reverb register writes for Freeverb's settings, as reverb_model.py.

    Args:
        size (float): room size 0..1 (comb feedback 0.70..0.98).
        damp (float): damping 0..1 (register 0..0.4).
        mix (float): 0 dry .. 1.0 reverb only.

    Returns:
        dict of str: fx.py register name -> value.
    """
    return {
        "reverb_feedback": f"{0.7 + 0.28 * size:.4f}",
        "reverb_damp": f"{0.4 * damp:.4f}",
        "reverb_mix": f"{mix}",
    }


# name, control register (bit 7 = PC control), extra writes
EFFECTS = [
    ("01_clean", 0x80, {}),
    ("02_hard_clip", 0x81, {}),
    ("03_soft_clip", 0x83, {}),
    ("04_tremolo", 0x84, {}),
    ("05_tone_filter", 0x88, {}),
    ("06_delay", 0x90, {}),
    ("07_flanger", 0xA0, {}),
    ("08_chorus", 0xA0, CHORUS),
    ("09_soft_clip_chorus_delay", 0xB3, CHORUS),
    ("10_small_room", 0xC0, room(0.3, 0.5, 0.3)),  # reverb_model.py's four rooms
    ("11_medium_room", 0xC0, room(0.6, 0.5, 0.33)),
    ("12_hall", 0xC0, room(0.85, 0.3, 0.35)),
    ("13_huge_dark", 0xC0, room(0.95, 0.8, 0.4)),
    ("14_delay_hall", 0xD0, room(0.85, 0.3, 0.35)),  # delay then reverb: each echo gets the room
]


def pluck(freq: float, amp: float, n: int, rng: np.random.Generator) -> NDArray[np.float64]:
    """One plucked string (Karplus-Strong), computed one period at a time.

    A burst of noise circulates in a delay of one period; averaging each
    pair of samples on the way round is a gentle low-pass, so the high
    harmonics die first, like a real string.

    Args:
        freq (float): fundamental frequency in Hz.
        amp (float): peak amplitude, 0.0..1.0 of full scale.
        n (int): length in samples.
        rng (numpy.random.Generator): source of the noise burst.

    Returns:
        numpy.ndarray of float64: the note, n samples, peak equal to amp.
    """
    p = int(round(FS / freq))
    y = np.zeros(n + p + 1)
    y[: p + 1] = rng.uniform(-1, 1, p + 1)
    y[: p + 1] -= y[: p + 1].mean()
    decay = 0.996
    k = p + 1
    while k < len(y):  # each period depends only on the one before
        e = min(k + p, len(y))
        y[k:e] = decay * 0.5 * (y[k - p : e - p] + y[k - p - 1 : e - p - 1])
        k = e
    note = y[:n] * np.minimum(np.arange(n) / (0.003 * FS), 1.0)  # 3 ms attack
    return amp * note / np.max(np.abs(note))


def riff() -> NDArray[np.float64]:
    """The test riff: an E minor arpeggio twice, then strummed Em, C, G, D.

    Returns:
        numpy.ndarray of float64: about 9.5 s, peak AMP.
    """
    rng = np.random.default_rng(1)  # same riff every run
    e2, a2, b2, d3, e3, g3, b3, e4 = 82.41, 110.0, 123.47, 146.83, 164.81, 196.0, 246.94, 329.63
    notes = []  # (start s, frequency Hz, amplitude)
    t = 0.0
    for _ in range(2):
        for f in (e2, b2, e3, g3, b3, g3, e3, b2):
            notes.append((t, f, 0.5))
            t += 0.25
    chords = [
        (e2, b2, e3, g3, b3, e4),  # Em
        (130.81, 164.81, 196.0, 261.63, 329.63),  # C
        (98.0, b2, d3, g3, b3, 392.0),  # G
        (d3, 2 * a2, 293.66, 369.99),  # D
    ]
    for chord in chords:
        for i, f in enumerate(chord):  # strummed down, 12 ms per string
            notes.append((t + i * 0.012, f, 0.3))
        t += 1.0
    n = int((t + 1.5) * FS)
    sig = np.zeros(n)
    for start, f, a in notes:
        i = int(start * FS)
        sig[i:] += pluck(f, a, n - i, rng)
    return AMP * sig / np.max(np.abs(sig))


def level_match(x: NDArray[np.float32]) -> NDArray[np.float32]:
    """Scales to TARGET_RMS (peak capped at PEAK_MAX), with a 5 ms fade-out.

    Args:
        x (numpy.ndarray of float32): the recording.

    Returns:
        numpy.ndarray of float32: the scaled recording.
    """
    gain = min(TARGET_RMS / np.sqrt(np.mean(x**2)), PEAK_MAX / np.max(np.abs(x)))
    y = (x * gain).astype(np.float32)
    n = int(0.005 * FS)
    y[-n:] *= np.linspace(1, 0, n, dtype=np.float32)
    return y


def main() -> None:
    """Records every effect (or the ones named) and writes the WAVs."""
    ap = argparse.ArgumentParser(description="Record each effect from the board.")
    ap.add_argument("names", nargs="*", help="effects to record (default: all)")
    ap.add_argument("--port", help="the Arty's COM port (default: fx.py finds it)")
    ap.add_argument("--out", type=Path, default=REPO / "sim" / "out" / "effects")
    # The same devices as comp_curve.py. Numbers differ per PC.
    ap.add_argument("--play", type=int, default=19, help="output device (adapter out, WDM-KS)")
    ap.add_argument("--rec", type=int, default=20, help="input device (adapter mic, WDM-KS)")
    ap.add_argument("--list", action="store_true", help="list the effects and stop")
    args = ap.parse_args()

    if args.list:
        for name, control, extra in EFFECTS:
            print(f"{name:28s} control 0x{control:02X} {extra or ''}")
        return
    unknown = set(args.names) - {name for name, _, _ in EFFECTS}
    if unknown:
        ap.error(f"unknown effect(s): {', '.join(sorted(unknown))} (see --list)")

    port_arg = ["--port", args.port] if args.port else []  # none: fx.py finds the Arty

    def write(reg: str, value: str) -> bool:
        """Run fx.py write; True if it worked. Its "ok" is hidden, its errors still show."""
        result = subprocess.run(
            [sys.executable, str(FX_PY), *port_arg, "write", reg, value],
            stdout=subprocess.DEVNULL,
        )
        return result.returncode == 0

    def set_register(reg: str, value: str) -> None:
        """Write a register, or stop: the recordings need every setting in place."""
        if not write(reg, value):
            sys.exit(f"fx.py write {reg} {value} failed: stopped")

    set_register("control", "0")  # checks the board answers before anything else

    args.out.mkdir(parents=True, exist_ok=True)
    src = riff()
    wavfile.write(args.out / "00_source.wav", FS, level_match(src.astype(np.float32)))
    play = np.zeros((len(src) + int((TAIL_S + 0.5) * FS), 2), dtype=np.float32)
    play[: len(src), 0] = src
    play[: len(src), 1] = src

    try:
        for reg, value in BASE.items():  # every setting, whatever it was before
            set_register(reg, value)
        for name, control, extra in EFFECTS:
            if args.names and name not in args.names:
                continue
            for reg, value in extra.items():  # this effect's own settings
                set_register(reg, value)
            set_register("control", hex(control))
            rec = sd.playrec(play, FS, channels=1, device=(args.rec, args.play), dtype="float32")
            sd.wait()
            x = rec[int(TRIM_S * FS) :, 0]
            wavfile.write(args.out / f"{name}.wav", FS, level_match(x))
            rms = np.sqrt(np.mean(x**2))
            for reg in extra:  # the next effect starts from BASE again
                set_register(reg, BASE[reg])
            print(f"{name:28s} board peak {np.max(np.abs(x)):.3f}  rms {rms:.4f}")
    finally:  # hand the board back, even after a recording error or Ctrl+C
        # Every write is tried even if one fails, so one bad write doesn't
        # leave the rest of the board half set up; the failures are listed.
        failed = [
            f"{reg} {value}"
            for reg, value in [*RESTORE.items(), ("control", "0")]
            if not write(reg, value)
        ]
        if failed:
            sys.exit(f"could not put back: {', '.join(failed)} (check with fx.py status)")
    print(f"wrote {args.out}")


if __name__ == "__main__":
    main()
