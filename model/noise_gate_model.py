r"""Model of the noise gate (effect #9, spec effect #8), mono, at 48 kHz.

    x --+------------------------------------------------> x g --> y
        |                                                    ^
        +--> abs --> envelope --> state machine --> gain ramp +

Per sample, in this order (the hardware will do the same, so the testbench
can compare bit for bit):
    1. a   = abs(x)
    2. env = env + (a - env) >> 6    if a > env   (attack, 1.33 ms)
       env = env + (a - env) >> 10   otherwise    (release, 21.3 ms)
    3. state, with the NEW env:
         CLOSED: env > open                -> OPEN
         OPEN:   env < close               -> HOLD (hold count starts at 0)
         HOLD:   env > open                -> OPEN
                 else, after 2400 samples  -> CLOSED
       open = threshold register << 2; close = open >> 1 (6 dB lower).
    4. g, with the NEW state: OPEN or HOLD -> g = min(g + 512, 32768)
                              CLOSED       -> g = max(g - fade_step, 0)
    5. y = x * g (gain_stage: round, saturate), with the NEW g.
Everything starts at zero: env 0, state CLOSED, g 0 (the gate starts shut).

Steps:
    A. gate_float: the gate in floating point; hear it on a noisy riff and
       choose the threshold and fade-out.
    B. gate_fixed: the same in integers (the hardware's shifts, steps and
       rounding); the testbench's golden model. Compared with A.

Usage (repo root):
    .venv\Scripts\python model\noise_gate_model.py
Writes sim/out/noise_gate/*.wav (the riff with hiss, gate off and on, clean
and through a distortion) and noise_gate.png (env, thresholds and g).
"""

from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
from numpy.typing import NDArray
from scipy.io import wavfile

from record_effects import level_match, riff

FS = 48000

# ---- Fixed design values (generics in the VHDL) ---------------------------
ATTACK_SHIFT = 6  # envelope rises 1/64 of the way per sample: 64 samples = 1.33 ms
RELEASE_SHIFT = 10  # falls 1/1024 per sample: 1024 samples = 21.3 ms
THRESHOLD_SHIFT = 2  # open threshold = register << 2: -126 .. -30 dBFS
HOLD_SAMPLES = 2400  # 50 ms
RAMP_UP_STEP = 512  # g 0 -> 32768 in 64 samples = 1.33 ms

# ---- Settings (ctrl_regs registers) and their defaults ---------------------
THRESHOLD_DB = -60.0  # default open threshold
FADE_STEP = 16  # default: g 32768 -> 0 in 2048 samples = 42.7 ms

# ---- Formats, as everywhere else -------------------------------------------
Q23_MAX = 2**23 - 1
Q23_MIN = -(2**23)
ONE_Q15 = 32768  # g = 1.0

# State names (an int each; the VHDL will use an enumerated type).
CLOSED, OPEN, HOLD = 0, 1, 2

# ---- Test signal ------------------------------------------------------------
HISS_DB = -75.0  # rms of the added hiss, dBFS (preamp + ADC noise stand-in)
DRIVE = 30.0  # distortion drive for the "through a distortion" WAVs


def db_to_linear(db: float) -> float:
    """Converts dBFS to a linear level (0 dBFS = 1.0).

    Args:
        db (float): level in dBFS, e.g. -60.0.

    Returns:
        float: linear level, e.g. 0.001.
    """
    return 10 ** (db / 20)


def threshold_reg(db: float) -> int:
    """The threshold register value for an open threshold in dBFS.

    The hardware compares env (Q1.23 units, full scale 2**23) with reg << 2.

    Args:
        db (float): open threshold in dBFS, e.g. -60.0.

    Returns:
        int: register value, 0 .. 65535 (e.g. about 2097 for -60 dBFS).
    """
    reg = round(db_to_linear(db) * (2**23) / (2**THRESHOLD_SHIFT))
    return max(0, min(65535, reg))


def gate_float(
    x: NDArray[np.float64], threshold_db: float, fade_step: int
) -> tuple[NDArray[np.float64], NDArray[np.float64], NDArray[np.float64]]:
    """The noise gate in floating point, one sample at a time.

    Same steps as the module docstring, with x, env and the thresholds as
    floats (full scale 1.0) and g as a float 0.0 .. 1.0:
        attack / release coefficient = 1 / 2**shift
        ramp up per sample            = RAMP_UP_STEP / ONE_Q15
        fade down per sample          = fade_step / ONE_Q15

    Args:
        x (numpy.ndarray of float64): input, -1.0 .. +1.0.
        threshold_db (float): open threshold, dBFS.
        fade_step (int): fade-out step, Q.15 units per sample.

    Returns:
        tuple of three numpy.ndarray of float64: (y the output, env the
        envelope, g the gain), one value per input sample.
    """
    open_th = db_to_linear(threshold_db)
    close_th = open_th / 2
    up = RAMP_UP_STEP / ONE_Q15
    down = fade_step / ONE_Q15

    env = 0.0
    state = CLOSED
    count = 0
    g = 0.0
    y = np.zeros(len(x))
    env_out = np.zeros(len(x))
    g_out = np.zeros(len(x))
    for i, s in enumerate(x):
        a = abs(s)
        if a > env:
            env += (a - env) / 2**ATTACK_SHIFT
        else:
            env += (a - env) / 2**RELEASE_SHIFT

        if state == CLOSED:
            if env > open_th:
                state = OPEN
        elif state == OPEN:
            if env < close_th:
                state = HOLD
                count = 0
        else:  # HOLD
            if env > open_th:  # 1. the note came back
                state = OPEN
            elif count == HOLD_SAMPLES - 1:  # 2. time is up
                state = CLOSED
            else:  # 3. keep waiting
                count += 1

        # Step 4: the gain ramp, with the new state.
        if state == CLOSED:
            g = max(g - down, 0.0)
        else:  # OPEN or HOLD
            g = min(g + up, 1.0)

        # Step 5: the output, with the new g.
        y[i] = s * g

        env_out[i] = env
        g_out[i] = g
    return y, env_out, g_out


def gain_q15(x: int, g: int) -> int:
    """gain_stage: x x g, round to nearest (ties up), saturate.

    Args:
        x (int): sample, Q1.23.
        g (int): gain, Q.15 (32768 = 1.0).

    Returns:
        int: the product, Q1.23.
    """
    return max(Q23_MIN, min(Q23_MAX, (x * g + 2**14) >> 15))


def gate_fixed(x: list[int], thresh: int, fade_step: int) -> tuple[list[int], list[int], list[int]]:
    """The noise gate bit-exact to the hardware (the testbench's golden model).

    Same steps as gate_float, all in integers:
        a = abs(x) fits in 24 bits unsigned (abs(-2**23) = 2**23).
        (a - env) >> shift: Python's >> on a negative int rounds down
            (towards minus infinity), the same as VHDL's shift_right on
            signed, so the release can always reach 0.
        open = thresh << THRESHOLD_SHIFT; close = open >> 1.
        g: integer, 0 .. ONE_Q15.

    Args:
        x (list of int): input samples, Q1.23.
        thresh (int): threshold register, 0 .. 65535.
        fade_step (int): fade-out step, Q.15 units per sample.

    Returns:
        tuple of three lists of int: (y the output Q1.23, env the envelope,
        g the gain Q.15), one value per input sample.
    """
    open_th = thresh << THRESHOLD_SHIFT
    close_th = open_th >> 1

    env = 0
    state = CLOSED
    count = 0
    g = 0
    y = []
    env_out = []
    g_out = []
    for s in x:
        a = abs(s)
        if a > env:
            env += (a - env) >> ATTACK_SHIFT
        else:
            env += (a - env) >> RELEASE_SHIFT

        if state == CLOSED:
            if env > open_th:
                state = OPEN
        elif state == OPEN:
            if env < close_th:
                state = HOLD
                count = 0
        else:  # HOLD
            if env > open_th:  # 1. the note came back
                state = OPEN
            elif count == HOLD_SAMPLES - 1:  # 2. time is up
                state = CLOSED
            else:  # 3. keep waiting
                count += 1

        # Step 4: the gain ramp, with the new state.
        if state == CLOSED:
            g = max(g - fade_step, 0)
        else:  # OPEN or HOLD
            g = min(g + RAMP_UP_STEP, ONE_Q15)

        # Step 5: the output, with the new g.
        y.append(gain_q15(s, g))

        env_out.append(env)
        g_out.append(g)
    return y, env_out, g_out


def test_signal() -> NDArray[np.float64]:
    """The riff, then 2 s of silence, with hiss added all the way through.

    Returns:
        numpy.ndarray of float64: about 11.5 s, -1.0 .. +1.0.
    """
    rng = np.random.default_rng(2)  # same hiss every run
    sig = np.concatenate([riff(), np.zeros(2 * FS)])
    return sig + rng.normal(0.0, db_to_linear(HISS_DB), len(sig))


def drive(x: NDArray[np.float64]) -> NDArray[np.float64]:
    """A stand-in distortion (tanh soft clip), to make the hiss audible.

    Args:
        x (numpy.ndarray of float64): input, -1.0 .. +1.0.

    Returns:
        numpy.ndarray of float64: driven output, -1.0 .. +1.0.
    """
    return np.tanh(DRIVE * x)


def plot(path: Path, x: NDArray, env: NDArray, g: NDArray, threshold_db: float) -> None:
    """Plots |x|, the envelope and the thresholds (dBFS) above g.

    Args:
        path (pathlib.Path): PNG file to write.
        x (numpy.ndarray): input, full scale 1.0.
        env (numpy.ndarray): envelope, full scale 1.0.
        g (numpy.ndarray): gain, 0 .. 1.
        threshold_db (float): open threshold, dBFS.
    """
    t = np.arange(len(x)) / FS
    tiny = 1e-9  # keeps log10 away from 0
    fig, (top, bottom) = plt.subplots(2, 1, sharex=True, figsize=(12, 6))
    top.plot(t, 20 * np.log10(np.abs(x) + tiny), lw=0.3, color="0.7", label="|x|")
    top.plot(t, 20 * np.log10(env + tiny), lw=1, label="env")
    top.axhline(threshold_db, color="g", ls="--", label="open")
    top.axhline(threshold_db - 6.02, color="r", ls="--", label="close")
    top.set_ylim(-100, 0)
    top.set_ylabel("dBFS")
    top.legend(loc="upper right")
    bottom.plot(t, g)
    bottom.set_ylabel("g")
    bottom.set_xlabel("time (s)")
    fig.tight_layout()
    fig.savefig(path, dpi=120)
    plt.close(fig)


def compare_fixed(x: NDArray[np.float64], threshold_db: float, fade_step: int) -> None:
    """Runs both models and prints how far the fixed-point output is off.

    Args:
        x (numpy.ndarray of float64): input, -1.0 .. +1.0.
        threshold_db (float): open threshold, dBFS.
        fade_step (int): fade-out step, Q.15 units per sample.
    """
    reg = threshold_reg(threshold_db)
    xq = [int(v) for v in np.round(x * 2**23)]
    yq, _, _ = gate_fixed(xq, reg, fade_step)
    yf, _, _ = gate_float(x, threshold_db, fade_step)
    err = np.array(yq) - yf * 2**23
    print(
        f"fixed vs float ({threshold_db} dBFS = reg {reg}, fade step {fade_step}):"
        f" worst error {np.max(np.abs(err)):.0f} LSB"
    )


def main() -> None:
    """Gates the noisy riff and writes the WAVs and the plot."""
    out = Path(__file__).resolve().parent.parent / "sim" / "out" / "noise_gate"
    out.mkdir(parents=True, exist_ok=True)

    x = test_signal()
    y, env, g = gate_float(x, THRESHOLD_DB, FADE_STEP)
    for name, sig in [
        ("clean_off", x),
        ("clean_gated", y),
        ("driven_off", drive(x)),
        ("driven_gated", drive(y)),
    ]:
        wavfile.write(out / f"{name}.wav", FS, level_match(sig.astype(np.float32)))
    plot(out / "noise_gate.png", x, env, g, THRESHOLD_DB)
    print(f"gate open {100 * np.mean(g > 0):.0f} % of the time")
    compare_fixed(x, THRESHOLD_DB, FADE_STEP)
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
