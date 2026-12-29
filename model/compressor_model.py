r"""Model of the compressor (effect #10, spec effect #8), mono, at 48 kHz.

    x --+--------------------------------------------------------> x g --> y
        |                                                             ^
        +--> abs --> envelope --> log2 --> gain curve --> exp2 -------+
                                                  |
                                                  +--> gain reduction (meter)

Design: docs/progress.md, "Effect #10: compressor" (QC.1 .. QC.10).

Per sample, in this order (the hardware will do the same, so the testbench
can compare bit for bit):
    1. a     = abs(x)
    2. env   = env + (a - env) >> 8    if a > env   (attack, 5.3 ms)
       env   = env + (a - env) >> 13   otherwise    (release, 171 ms)
       In comp_fixed, env carries ENV_FRAC_BITS extra fraction bits (a is
       shifted up by them first, and env shifted back down for the log2):
       without them the >> rounding down makes a quiet envelope fall too
       fast, up to 0.5 dB low at -40 .. -50 dBFS.
    3. level = log2 of env, in "log2 units" (1 unit = 6.02 dB), 0 = full
       scale, so a level is 0 or below.
    4. over  = level - threshold, or 0 if that is below 0 (hard knee)
       red   = over * slope          (slope = 1 - 1/ratio: the gain reduction)
       gain  = makeup - red          (log2 units: + louder, - quieter)
    5. g     = exp2(gain)            (a linear gain, 1.0 = no change)
       y     = x * g                 (round, saturate)
Everything starts at zero: env 0 (so the level is the lowest there is).

Why log2: a ratio R means "for every R dB in, 1 dB out" above the
threshold. In dB that's a subtract and a multiply; in linear terms it's a
power (x ** (1/R)), which hardware can't do cheaply. log2 is the cheap log
in binary: the position of the highest 1 bit is its whole part.

Steps (the TODOs, in order):
    A. comp_float: the compressor in floating point and real dB; hear it,
       choose the defaults, look at the static curve.
    B. The integer log2 / exp2: LOG2_TABLE / EXP2_TABLE, log2_fixed,
       exp2_fixed (each checked against math.log2 / 2 ** x by check_tables).
    C. The register conversions: threshold_reg, slope_reg, makeup_reg.
    D. comp_fixed: the same as A in integers, bit-exact to the hardware:
       the testbench's golden model. Compared with A (within ~0.1 dB).

Usage (repo root):
    .venv\Scripts\python model\compressor_model.py
Writes sim/out/compressor/*.wav (the riff with soft and loud notes, and a
single dying note, compressor off and on), compressor.png (envelope,
gain reduction, output) and static_curve.png (output level against input
level for steady tones: the compressor's curve). Parts not written yet are
skipped with a note, so it runs at every stage.

Skeleton, plumbing and test signals by Claude; the DSP (the TODOs) by the
user (mentor mode, CLAUDE.md).
"""

import math
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
from numpy.typing import NDArray
from scipy.io import wavfile

from record_effects import level_match, riff

FS = 48000

# ---- Fixed design values (generics in the VHDL) ---------------------------
ATTACK_SHIFT = 8  # default attack: envelope rises 1/256 per sample, 5.3 ms
RELEASE_SHIFT = 13  # falls 1/8192 per sample: 171 ms
ENV_FRAC_BITS = 8  # extra fraction bits in the fixed-point envelope: 32 bits, not 24

# ---- Fixed-point formats ----------------------------------------------------
Q23_MAX = 2**23 - 1
Q23_MIN = -(2**23)
FULL_SCALE_BIT = 23  # env = 2**23 is full scale (0 dBFS, level 0)
LOG_FRAC_BITS = 10  # log2 units in 1/1024ths: 1 LSB = 0.0059 dB
LOG_ONE = 2**LOG_FRAC_BITS  # 1.0 log2 unit = 6.02 dB
TABLE_BITS = 6  # 64-entry log2 and exp2 tables (progress.md QC.4)
SLOPE_ONE = 2**16  # slope register: Q0.16, 65536 would be 1.0 (ratio infinity)
G_ONE = 2**15  # g in Q.15 units: 32768 = 1.0; can go above (make-up gain)
DB_PER_UNIT = 20 * math.log10(2)  # 6.0206 dB per log2 unit

# ---- Settings (ctrl_regs registers 0x16 .. 0x18) and their defaults --------
# Starting points for the riff (peaks about -10 dBFS): tune them by ear in A.
THRESHOLD_DB = -24.0  # compress above this
RATIO = 4.0  # 4:1: 4 dB more in, 1 dB more out
MAKEUP_DB = 6.0  # turn the result back up (0 .. +24 dB)

# ---- Test signals ------------------------------------------------------------
SOFT_DB = -12.0  # the quieter parts of the riff
TONE_HZ = 220.0  # steady tones for the static curve
TONE_LEVELS_DB = np.arange(-48.0, 0.1, 2.0)  # -48 .. 0 dBFS
TONE_S = 1.0  # each tone this long; measured over its last half


def db_to_linear(db: float) -> float:
    """Converts dBFS to a linear level (0 dBFS = 1.0).

    Args:
        db (float): level in dBFS, e.g. -24.0.

    Returns:
        float: linear level, e.g. 0.063.
    """
    return 10 ** (db / 20)


# =============================================================================
# A. Floating point
# =============================================================================


def comp_float(
    x: NDArray[np.float64], threshold_db: float, ratio: float, makeup_db: float
) -> tuple[NDArray[np.float64], NDArray[np.float64], NDArray[np.float64]]:
    """The compressor in floating point and real dB, one sample at a time.

    Per sample s of x:
        1. a = abs(s)
        2. env: the gate's peak follower (noise_gate_model.gate_float),
           with ATTACK_SHIFT and RELEASE_SHIFT: / 2**shift as a float.
        3. level_db = 20 * log10(env)   (env 0: use a very low level,
           e.g. -200 dB, so log10 doesn't fail)
        4. over = max(level_db - threshold_db, 0)
           red  = over * (1 - 1 / ratio)       gain reduction, dB
           gain_db = makeup_db - red
        5. y = s * 10 ** (gain_db / 20)
    Keep env and red for each sample too (the plots and the meter).

    Args:
        x (numpy.ndarray of float64): input, -1.0 .. +1.0.
        threshold_db (float): threshold, dBFS.
        ratio (float): ratio, 1.0 (none) .. math.inf (a limiter).
        makeup_db (float): make-up gain, dB.

    Returns:
        tuple of three numpy.ndarray of float64: (y the output, env the
        envelope (full scale 1.0), red the gain reduction in dB, 0 or
        more), one value per input sample.
    """
    env = 0.0
    y = np.zeros(len(x))
    env_out = np.zeros(len(x))
    red_out = np.zeros(len(x))
    for i, s in enumerate(x):
        # Steps 1 and 2: the peak follower (noise_gate_model.gate_float's),
        # with the compressor's slower attack and release.
        a = abs(s)
        if a > env:
            env += (a - env) / 2**ATTACK_SHIFT
        else:
            env += (a - env) / 2**RELEASE_SHIFT

        # Steps 3 to 5: the level in dB, the gain reduction, the gain on s.
        if env > 0:
            level_db = 20 * math.log10(env)
        else:
            level_db = -200.0  # very low, so log10 doesn't fail
        over = max(level_db - threshold_db, 0.0)
        red = over * (1 - 1 / ratio)
        gain_db = makeup_db - red
        s *= 10 ** (gain_db / 20)
        y[i] = s
        env_out[i] = env
        red_out[i] = red
    return y, env_out, red_out


# =============================================================================
# B. Integer log2 and exp2
# =============================================================================
#
# log2 of a positive integer n, in log2 units with LOG_FRAC_BITS fraction:
#     p    = position of n's highest 1 bit (n.bit_length() - 1): log2's whole part
#     the TABLE_BITS bits just below that 1 bit say where n sits between
#     2**p and 2**(p + 1): index i = 0 .. 63, n ~ 2**p * (1 + i/64)
#     log2(n) ~ p + log2(1 + (i + 0.5)/64)
#     (the middle of slot i: n is anywhere from 2**p * (1 + i/64) to just
#     under 2**p * (1 + (i+1)/64), so the middle halves the worst error,
#     0.068 dB instead of 0.135 at the slot's bottom)
# The hardware: a leading-one search (a priority encoder) and a 64-entry ROM.
#
# exp2 of v (log2 units, may be negative): split v into a whole part w
# (v >> LOG_FRAC_BITS: rounds down, so a negative v gives w <= -1) and a
# fraction f (v - w * LOG_ONE, 0 .. LOG_ONE - 1). Then
#     2**v = 2**w * 2**f: 2**f from a 64-entry table on f's top TABLE_BITS
#     bits (again the middle of each slot), 2**w as a shift (left if w > 0,
#     right if w < 0).

LOG2_TABLE: list[int] = [
    round(math.log2(1 + (i + 0.5) / 2**TABLE_BITS) * LOG_ONE) for i in range(2**TABLE_BITS)
]
"""64 entries, log2 of the middle of slot i, in log2 units x LOG_ONE: 11 .. 1018."""


EXP2_TABLE: list[int] = [
    round(2 ** ((i + 0.5) / 2**TABLE_BITS) * G_ONE) for i in range(2**TABLE_BITS)
]
"""64 entries, 2 to the power of the middle of slot i, in Q.15 units: 32946 .. 65182."""


def log2_fixed(env: int) -> int:
    """log2 of the envelope, in log2 units below full scale (0 = full scale).

    How:
        env == 0: return the lowest level, -FULL_SCALE_BIT * LOG_ONE (as if
            env were 1: nothing is quieter in 24 bits).
        p = env.bit_length() - 1                     (0 .. 23, or 24 for 2**23 + more)
        i = the TABLE_BITS bits below the leading 1: ((env << TABLE_BITS) >> p) & 63
            (shift left first, so a small env (p < 6) still gives its bits)
        return (p - FULL_SCALE_BIT) * LOG_ONE + LOG2_TABLE[i]

    Args:
        env (int): the envelope, 0 .. 2**23.

    Returns:
        int: level in log2 units x LOG_ONE, -23 * 1024 .. 0.
    """
    if env == 0:
        return -FULL_SCALE_BIT * LOG_ONE  # no leading 1: the lowest level
    p = env.bit_length() - 1  # position of the leading 1: log2's whole part
    # The TABLE_BITS bits just below the leading 1 (shift left first, so a
    # small env keeps its bits; & drops the leading 1 itself).
    i = ((env << TABLE_BITS) >> p) & (2**TABLE_BITS - 1)
    return (p - FULL_SCALE_BIT) * LOG_ONE + LOG2_TABLE[i]


def exp2_fixed(v: int) -> int:
    """2 ** (v / LOG_ONE) as a gain in Q.15 units (32768 = 1.0).

    How:
        w = v >> LOG_FRAC_BITS                      (whole part, rounds down)
        f = v & (LOG_ONE - 1)                       (fraction, 0 .. 1023)
        m = EXP2_TABLE[f >> (LOG_FRAC_BITS - TABLE_BITS)]   (Q.15, 1.0 .. ~2.0)
        return m << w if w >= 0 else m >> -w

    Args:
        v (int): log2 units x LOG_ONE; make-up minus reduction.

    Returns:
        int: the gain, Q.15 units (0 .. 2**15 * 2**4 for +24 dB).
    """
    w = v >> LOG_FRAC_BITS  # whole part: rounds down, so -0.3 gives -1
    f = v & (LOG_ONE - 1)  # fraction, 0 .. LOG_ONE - 1: always 0 or more
    m = EXP2_TABLE[f >> (LOG_FRAC_BITS - TABLE_BITS)]  # 2**f, Q.15: 1.0 .. ~2.0
    return m << w if w >= 0 else m >> -w  # times 2**w: a shift


def check_tables() -> None:
    """Prints the worst error of log2_fixed and exp2_fixed against the real thing (dB).

    Plumbing (Claude): log2_fixed over envelopes from 1 to 2**23 in steps
    (only above -60 dBFS counts: below that a 24-bit envelope has too few
    bits for any table); exp2_fixed over -6 .. +4 log2 units (-36 .. +24
    dB: the gains the compressor really makes. Much below that, g in Q.15
    runs out of bits: -60 dB is g = 33).
    """
    worst_log = 0.0
    for env in range(2**13, 2**23 + 1, 997):  # 2**13: -60 dBFS
        real = math.log2(env / 2**FULL_SCALE_BIT)
        worst_log = max(worst_log, abs(log2_fixed(env) / LOG_ONE - real))
    worst_exp = 0.0
    for v in range(-6 * LOG_ONE, 4 * LOG_ONE):
        real = 2 ** (v / LOG_ONE)
        worst_exp = max(worst_exp, abs(math.log2(exp2_fixed(v) / G_ONE / real)))
    print(
        f"B. log2_fixed worst {worst_log * DB_PER_UNIT:.3f} dB (above -60 dBFS), "
        f"exp2_fixed worst {worst_exp * DB_PER_UNIT:.3f} dB (-36 .. +24 dB)"
    )


# =============================================================================
# C. Register conversions (fx.py will use the same)
# =============================================================================


def threshold_reg(db: float) -> int:
    """The threshold register for a threshold in dBFS: log2 units x LOG_ONE, signed 16-bit.

    round(db / DB_PER_UNIT * LOG_ONE): dB -> log2 units -> 1/1024ths. -24 dBFS -> -4082.

    Args:
        db (float): threshold, dBFS (0 or below).

    Returns:
        int: register value (negative: the hardware's register is signed).
    """
    return round(db / DB_PER_UNIT * LOG_ONE)


def slope_reg(ratio: float) -> int:
    """The ratio register: the slope 1 - 1/ratio in Q0.16, so the hardware only multiplies.

    round((1 - 1 / ratio) * SLOPE_ONE), at most 65535
    (ratio = math.inf gives 1.0, which doesn't fit: 65535 is near enough).
    ratio 1 -> 0, 2 -> 32768, 4 -> 49152.

    Args:
        ratio (float): 1.0 .. math.inf.

    Returns:
        int: register value, 0 .. 65535.
    """
    return min(SLOPE_ONE - 1, round((1 - 1 / ratio) * SLOPE_ONE))  # 1/inf is 0.0 in Python


def makeup_reg(db: float) -> int:
    """The make-up gain register: log2 units x LOG_ONE.

    round(db / DB_PER_UNIT * LOG_ONE), as threshold_reg. +6 dB -> 1020.

    Args:
        db (float): make-up gain, 0 .. +24 dB.

    Returns:
        int: register value, 0 .. ~4082.
    """
    return round(db / DB_PER_UNIT * LOG_ONE)


# =============================================================================
# D. Fixed point, bit-exact (the testbench's golden model)
# =============================================================================


def gain_q15(x: int, g: int) -> int:
    """Multiply x by g, round to nearest (ties up), saturate: the gain_stage's rule.

    Args:
        x (int): sample, Q1.23.
        g (int): gain, Q.15 (32768 = 1.0; may be larger).

    Returns:
        int: the product, Q1.23.
    """
    return max(Q23_MIN, min(Q23_MAX, (x * g + 2**14) >> 15))


def comp_fixed(
    x: list[int], thresh: int, slope: int, makeup: int, attack_shift: int = ATTACK_SHIFT
) -> tuple[list[int], list[int], list[int]]:
    """The compressor bit-exact to the hardware.

    Per sample s of x:
        1. a = abs(s) << ENV_FRAC_BITS
        2. env: as noise_gate_model.gate_fixed, with attack_shift / RELEASE_SHIFT
           (env is Q1.23 with ENV_FRAC_BITS more fraction bits: 32 bits)
        3. level = log2_fixed(env >> ENV_FRAC_BITS)
        4. over = max(level - thresh, 0)
           red  = (over * slope) >> 16        (the meter: register 0x19)
           gain = makeup - red
        5. g = exp2_fixed(gain); y = gain_q15(s, g)
    Keep env and red per sample too.

    Args:
        x (list of int): input samples, Q1.23.
        thresh (int): threshold register (threshold_reg).
        slope (int): ratio register (slope_reg).
        makeup (int): make-up register (makeup_reg).
        attack_shift (int): attack register, 4 .. 8 (4 = 0.33 ms, 8 = 5.3 ms);
            ctrl_regs clamps it in the hardware, not here.

    Returns:
        tuple of three lists of int: (y the output Q1.23, env the envelope
        Q1.23 (the extra bits dropped), red the gain reduction in log2 units
        x LOG_ONE), per sample.
    """
    env = 0
    y = []
    env_out = []
    red_out = []
    for s in x:
        # Steps 1 and 2: the peak follower, in integers (gate_fixed's), with
        # ENV_FRAC_BITS extra fraction bits so the rounding down of >> (as
        # VHDL's shift_right on signed) doesn't drag a quiet envelope down.
        a = abs(s) << ENV_FRAC_BITS
        if a > env:
            env += (a - env) >> attack_shift
        else:
            env += (a - env) >> RELEASE_SHIFT

        # Steps 3 and 4: the level and the gain curve, in log2 units x LOG_ONE.
        level = log2_fixed(env >> ENV_FRAC_BITS)  # back to Q1.23
        over = max(level - thresh, 0)  # hard knee
        red = (over * slope) >> 16  # slope in Q0.16; red is the meter
        gain = makeup - red

        # Step 5: back to a linear gain, and onto the sample.
        y.append(gain_q15(s, exp2_fixed(gain)))
        env_out.append(env >> ENV_FRAC_BITS)
        red_out.append(red)
    return y, env_out, red_out


# =============================================================================
# Test signals, plots, comparison (plumbing, Claude)
# =============================================================================


def dynamic_riff() -> NDArray[np.float64]:
    """The riff with its second and fourth quarters played softer (SOFT_DB), then 1 s silence.

    Returns:
        numpy.ndarray of float64: about 10.5 s, -1.0 .. +1.0.
    """
    r = riff()
    quarter = len(r) // 4
    level = np.ones(len(r))
    level[quarter : 2 * quarter] = db_to_linear(SOFT_DB)
    level[3 * quarter :] = db_to_linear(SOFT_DB)
    # 10 ms ramps between the parts, so the level change itself doesn't click
    ramp = int(0.01 * FS)
    level = np.convolve(level, np.ones(ramp) / ramp, mode="same")
    return np.concatenate([r * level, np.zeros(FS)])


def dying_note() -> NDArray[np.float64]:
    """One A2 (110 Hz) plucked at -10 dBFS and left to die away over 4 s: the sustain test.

    Returns:
        numpy.ndarray of float64: 4 s.
    """
    t = np.arange(4 * FS) / FS
    tone = np.sin(2 * np.pi * 110.0 * t) + 0.3 * np.sin(2 * np.pi * 220.0 * t)
    return db_to_linear(-10.0) * tone / 1.3 * np.exp(-t / 0.6)


def steady_tones() -> NDArray[np.float64]:
    """TONE_S of a TONE_HZ sine at each of TONE_LEVELS_DB (peak level), one after another.

    Returns:
        numpy.ndarray of float64: the tones end to end.
    """
    t = np.arange(int(TONE_S * FS)) / FS
    tone = np.sin(2 * np.pi * TONE_HZ * t)
    return np.concatenate([db_to_linear(db) * tone for db in TONE_LEVELS_DB])


def static_curve(y: NDArray[np.float64]) -> NDArray[np.float64]:
    """The output peak level (dBFS) of each steady tone, measured over its last half.

    Args:
        y (numpy.ndarray of float64): the compressor's output for steady_tones().

    Returns:
        numpy.ndarray of float64: one level per tone in TONE_LEVELS_DB.
    """
    n = int(TONE_S * FS)
    peaks = [np.max(np.abs(y[k * n + n // 2 : (k + 1) * n])) for k in range(len(TONE_LEVELS_DB))]
    return 20 * np.log10(np.maximum(peaks, 1e-12))


def ideal_curve(threshold_db: float, ratio: float, makeup_db: float) -> NDArray[np.float64]:
    """The textbook hard-knee curve for TONE_LEVELS_DB, to draw next to the measured one.

    Args:
        threshold_db (float): threshold, dBFS.
        ratio (float): ratio.
        makeup_db (float): make-up gain, dB.

    Returns:
        numpy.ndarray of float64: output level per input level, dBFS.
    """
    over = np.maximum(TONE_LEVELS_DB - threshold_db, 0.0)
    return TONE_LEVELS_DB - over * (1 - 1 / ratio) + makeup_db


def plot_run(
    path: Path, x: NDArray, env: NDArray, red_db: NDArray, y: NDArray, threshold_db: float
) -> None:
    """Plots |x| and env (dBFS) with the threshold, the gain reduction, and |y|.

    Args:
        path (pathlib.Path): PNG file to write.
        x (numpy.ndarray): input, full scale 1.0.
        env (numpy.ndarray): envelope, full scale 1.0.
        red_db (numpy.ndarray): gain reduction, dB.
        y (numpy.ndarray): output, full scale 1.0.
        threshold_db (float): threshold, dBFS.
    """
    t = np.arange(len(x)) / FS
    tiny = 1e-9  # keeps log10 away from 0
    fig, (top, mid, bottom) = plt.subplots(3, 1, sharex=True, figsize=(12, 8))
    top.plot(t, 20 * np.log10(np.abs(x) + tiny), lw=0.3, color="0.7", label="|x|")
    top.plot(t, 20 * np.log10(env + tiny), lw=1, label="env")
    top.axhline(threshold_db, color="r", ls="--", label="threshold")
    top.set_ylim(-60, 0)
    top.set_ylabel("in, dBFS")
    top.legend(loc="upper right")
    mid.plot(t, -red_db)
    mid.set_ylabel("gain reduction, dB")
    bottom.plot(t, 20 * np.log10(np.abs(y) + tiny), lw=0.3, color="0.4")
    bottom.set_ylim(-60, 0)
    bottom.set_ylabel("out, dBFS")
    bottom.set_xlabel("time (s)")
    fig.tight_layout()
    fig.savefig(path, dpi=120)
    plt.close(fig)


def plot_curve(path: Path, measured: NDArray, ideal: NDArray, threshold_db: float) -> None:
    """Plots output level against input level: measured, ideal, and no compression.

    Args:
        path (pathlib.Path): PNG file to write.
        measured (numpy.ndarray): from static_curve.
        ideal (numpy.ndarray): from ideal_curve.
        threshold_db (float): threshold, dBFS.
    """
    fig, ax = plt.subplots(figsize=(6, 6))
    ax.plot(TONE_LEVELS_DB, TONE_LEVELS_DB, color="0.7", ls=":", label="no compression")
    ax.plot(TONE_LEVELS_DB, ideal, ls="--", label="ideal")
    ax.plot(TONE_LEVELS_DB, measured, "o-", ms=3, label="comp_float")
    ax.axvline(threshold_db, color="r", ls="--", lw=0.8, label="threshold")
    ax.set_xlabel("input, dBFS (peak)")
    ax.set_ylabel("output, dBFS (peak)")
    ax.set_aspect("equal")
    ax.grid(True, lw=0.3)
    ax.legend(loc="upper left")
    fig.tight_layout()
    fig.savefig(path, dpi=120)
    plt.close(fig)


def compare_fixed(x: NDArray[np.float64]) -> None:
    """Runs both models on x and prints how far the fixed-point output is off, in dB.

    Args:
        x (numpy.ndarray of float64): input, -1.0 .. +1.0.
    """
    regs = threshold_reg(THRESHOLD_DB), slope_reg(RATIO), makeup_reg(MAKEUP_DB)
    xq = [int(v) for v in np.round(x * 2**23)]
    yq, _, red_q = comp_fixed(xq, *regs)
    yf, _, red_f = comp_float(x, THRESHOLD_DB, RATIO, MAKEUP_DB)
    red_err = np.abs(np.array(red_q) / LOG_ONE * DB_PER_UNIT - red_f)
    # The output in dB, where it is loud enough to matter (above -40 dBFS):
    # in LSB the make-up gain would make every small difference look large.
    loud = np.abs(yf) > db_to_linear(-40.0)
    out_err = np.abs(20 * np.log10(np.abs(np.array(yq)[loud] / 2**23 / yf[loud])))
    print(
        f"D. fixed vs float (regs {regs}): gain reduction worst {np.max(red_err):.3f} dB, "
        f"output worst {np.max(out_err):.3f} dB (above -40 dBFS)"
    )


def main() -> None:
    """Runs every part that is written; skips the rest with a note."""
    out = Path(__file__).resolve().parent.parent / "sim" / "out" / "compressor"
    out.mkdir(parents=True, exist_ok=True)
    riff_in, note_in = dynamic_riff(), dying_note()
    for name, sig in [("riff_off", riff_in), ("note_off", note_in)]:
        wavfile.write(out / f"{name}.wav", FS, level_match(sig.astype(np.float32)))

    try:
        y, env, red = comp_float(riff_in, THRESHOLD_DB, RATIO, MAKEUP_DB)
        wavfile.write(out / "riff_on.wav", FS, level_match(y.astype(np.float32)))
        plot_run(out / "compressor.png", riff_in, env, red, y, THRESHOLD_DB)
        y_note, _, _ = comp_float(note_in, THRESHOLD_DB, RATIO, MAKEUP_DB)
        wavfile.write(out / "note_on.wav", FS, level_match(y_note.astype(np.float32)))
        y_tones, _, _ = comp_float(steady_tones(), THRESHOLD_DB, RATIO, MAKEUP_DB)
        measured = static_curve(y_tones)
        plot_curve(
            out / "static_curve.png",
            measured,
            ideal_curve(THRESHOLD_DB, RATIO, MAKEUP_DB),
            THRESHOLD_DB,
        )
        print(f"A. comp_float: most gain reduction {np.max(red):.1f} dB on the riff")
    except NotImplementedError as todo:
        print(f"A. skipped: {todo}")

    try:
        check_tables()
    except (NotImplementedError, IndexError) as todo:  # IndexError: a table still empty
        print(f"B. skipped: {todo or 'LOG2_TABLE / EXP2_TABLE still empty'}")

    try:
        compare_fixed(riff_in)
    except NotImplementedError as todo:
        print(f"C / D. skipped: {todo}")
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
