r"""Model of the reverb (effect #7): Schroeder / Freeverb, mono, floating point.

    input -> x gain -> 8 comb filters in parallel (summed)
                    -> 4 all-pass filters in series -> wet
    output = dry x (1 - mix) + wet x mix

Comb filter (one of 8): a delay of N samples with feedback, and a one-pole
low-pass inside the loop ("damping": treble dies away faster, like a room):
    out      = buf[n - N]
    store    = out x (1 - damp) + store x damp
    buf[n]   = in + store x feedback
All-pass filter (one of 4): smears each echo into many, flat in level:
    bufout   = buf[n - N]
    out      = bufout - in
    buf[n]   = in + bufout x 0.5

Freeverb's delay lengths are for 44.1 kHz; here they are scaled to 48 kHz
and kept free of common factors, so the echoes of the 8 combs never line
up (a shared factor makes a metallic ring).

Steps:
    A. this float model: hear it, choose room size / damping / mix.
    B. reverb_fixed: the same in integers with the hardware's word widths and
       rounding (gain_stage's), the testbench's golden model; compared
       with A to see what fixed point costs.

Usage (repo root):
    .venv\Scripts\python model\reverb_model.py
Writes sim/out/reverb/*.wav (the riff from record_effects.py through a few
settings, plus impulse responses) and prints the decay times and the block
RAM budget.
"""

from pathlib import Path

import numpy as np
from numpy.typing import NDArray
from scipy import signal
from scipy.io import wavfile

from record_effects import level_match, riff

FS = 48000

# Freeverb's lengths at 44.1 kHz, scaled to 48 kHz and rounded.
COMB_44K = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
ALLPASS_44K = [556, 441, 341, 225]
COMB_N = [round(n * FS / 44100) for n in COMB_44K]
ALLPASS_N = [round(n * FS / 44100) for n in ALLPASS_44K]

# Freeverb's "fixedgain" is 0.015 (8 combs summed, each can ring up); the
# hardware uses 1/64 = 0.0156, a shift right by 6 (no multiplier).
INPUT_SHIFT = 6
INPUT_GAIN = 1 / 2**INPUT_SHIFT
ALLPASS_FB = 0.5


def room_to_feedback(room: float) -> float:
    """Freeverb's room size (0..1) to the comb feedback (0.70..0.98).

    Args:
        room (float): room size, 0.0 (small) .. 1.0 (huge).

    Returns:
        float: comb feedback gain.
    """
    return 0.7 + 0.28 * room


def reverb_loop(
    x: NDArray[np.float64], room: float, damp: float, mix: float
) -> NDArray[np.float64]:
    """Runs the reverb one sample at a time, the way the hardware will.

    Slow (pure Python); the reference that reverb() is checked against.

    Args:
        x (numpy.ndarray of float64): input, -1.0..+1.0.
        room (float): room size 0..1 (comb feedback 0.70..0.98).
        damp (float): damping 0..1 (0 = bright, 1 = dark); Freeverb scales
            it by 0.4, so the low-pass coefficient is 0..0.4.
        mix (float): 0 = dry only, 1 = reverb only.

    Returns:
        numpy.ndarray of float64: the output, same length as x.
    """
    fb = room_to_feedback(room)
    d = 0.4 * damp
    combs = [np.zeros(n) for n in COMB_N]
    store = [0.0] * len(COMB_N)
    aps = [np.zeros(n) for n in ALLPASS_N]
    ci = [0] * len(COMB_N)  # each buffer's own position
    ai = [0] * len(ALLPASS_N)
    y = np.zeros_like(x)
    for k, s in enumerate(x):
        inp = s * INPUT_GAIN
        acc = 0.0
        for c in range(len(COMB_N)):
            out = combs[c][ci[c]]
            store[c] = out * (1 - d) + store[c] * d
            combs[c][ci[c]] = inp + store[c] * fb
            ci[c] = (ci[c] + 1) % COMB_N[c]
            acc += out
        for a in range(len(ALLPASS_N)):
            bufout = aps[a][ai[a]]
            out = bufout - acc
            aps[a][ai[a]] = acc + bufout * ALLPASS_FB
            ai[a] = (ai[a] + 1) % ALLPASS_N[a]
            acc = out
        y[k] = s * (1 - mix) + acc * mix
    return y


def reverb(x: NDArray[np.float64], room: float, damp: float, mix: float) -> NDArray[np.float64]:
    """The same reverb as reverb_loop, as IIR filters (scipy lfilter): fast.

    Comb: out = z^-N (in + fb x store), store = (1 - d) out / (1 - d z^-1),
    so out (1 - d z^-1 - fb (1 - d) z^-N) = z^-N (1 - d z^-1) in.
    All-pass: (-1 + 1.5 z^-N) / (1 - 0.5 z^-N).

    Args:
        x (numpy.ndarray of float64): input, -1.0..+1.0.
        room (float): room size 0..1.
        damp (float): damping 0..1.
        mix (float): 0 = dry only, 1 = reverb only.

    Returns:
        numpy.ndarray of float64: the output, same length as x.
    """
    fb = room_to_feedback(room)
    d = 0.4 * damp
    inp = x * INPUT_GAIN
    acc = np.zeros_like(x)
    for n in COMB_N:
        b = np.zeros(n + 2)
        b[n], b[n + 1] = 1.0, -d
        a = np.zeros(n + 1)
        a[0], a[1] = 1.0, -d
        a[n] += -fb * (1 - d)
        acc += signal.lfilter(b, a, inp)
    for n in ALLPASS_N:
        b = np.zeros(n + 1)
        b[0], b[n] = -1.0, 1.0 + ALLPASS_FB
        a = np.zeros(n + 1)
        a[0], a[n] = 1.0, -ALLPASS_FB
        acc = signal.lfilter(b, a, acc)
    return x * (1 - mix) + acc * mix


def rt60(ir: NDArray[np.float64]) -> float:
    """Decay time: how long the impulse response takes to fall 60 dB.

    Schroeder backward integration, fitted between -5 and -35 dB, then
    extrapolated to -60 dB (the tail usually hits the noise floor first).

    Args:
        ir (numpy.ndarray of float64): impulse response (wet only).

    Returns:
        float: RT60 in seconds.
    """
    e = np.cumsum(ir[::-1] ** 2)[::-1]
    db = 10 * np.log10(e / e[0] + 1e-30)
    i5 = int(np.argmax(db < -5))
    i35 = int(np.argmax(db < -35))
    slope = (db[i35] - db[i5]) / ((i35 - i5) / FS)  # dB per second
    return -60 / slope


def budget() -> None:
    """Prints the delay lines' block RAM needs, at 24 and 18 bits."""
    total = sum(COMB_N) + sum(ALLPASS_N)
    print(f"comb lengths    {COMB_N}  ({sum(COMB_N)} samples)")
    print(f"all-pass lengths {ALLPASS_N}  ({sum(ALLPASS_N)} samples)")
    print(f"total {total} samples = {total / FS * 1000:.0f} ms of delay line")
    for bits in (24, 18):
        kb = total * bits / 1024
        print(f"  at {bits} bits: {kb:.0f} Kb = {kb / 36:.1f} RAMB36 if packed perfectly")


# ---- Step B: fixed point, as the hardware does it -------------------------
#
# Samples are Q1.23 (24-bit signed integers, 1.0 = 2**23); gains are Q.15
# (18-bit signed, 1.0 = 32768), the same as every other stage.
# Each comb: a 2048-sample buffer (11-bit pointer, wraps on its own), read at
# pointer - N. Per sample:
#     out    = buf[ptr - N]                                 (sample_out)
#     store  = sat(gain(out, 1.0 - damp) + gain(store, damp))
#     buf[ptr] = sat(in + gain(store, feedback))
# All-pass: a 1024-sample buffer (10-bit pointer), read at pointer - N:
#     out    = sat(bufout - in);  buf[ptr] = sat(in + bufout >> 1)
# The reverb: in >> 6 into every comb, the 8 comb outputs summed and
# saturated, then the 4 all-passes, then the crossfade mix.

Q23_MAX = 2**23 - 1
Q23_MIN = -(2**23)
ONE_Q15 = 32768
COMB_BUF = 2048  # 2**11, every comb length fits
ALLPASS_BUF = 1024  # 2**10, every all-pass length fits


def sat24(v: int) -> int:
    """Saturates to Q1.23 (what the stages' saturating adds do).

    Args:
        v (int): a wider sum.

    Returns:
        int: v limited to -2**23 .. 2**23 - 1.
    """
    return max(Q23_MIN, min(Q23_MAX, v))


def gain_q15(x: int, g: int) -> int:
    """gain_stage: x x g, round to nearest (ties up), saturate.

    Args:
        x (int): sample, Q1.23.
        g (int): gain, Q.15 (32768 = 1.0).

    Returns:
        int: the product, Q1.23.
    """
    return sat24((x * g + 2**14) >> 15)


def comb_fixed(x: list[int], n: int, fb: int, damp: int) -> list[int]:
    """One comb filter, bit-exact to the hardware.

    Args:
        x (list of int): input samples, Q1.23.
        n (int): delay in samples (< COMB_BUF).
        fb (int): feedback, Q.15.
        damp (int): damping coefficient, Q.15 (0 .. 0.4 x 32768).

    Returns:
        list of int: the comb's output (the sample read N back), Q1.23.
    """
    buf = [0] * COMB_BUF
    store = 0
    ptr = 0
    y = []
    for s in x:
        out = buf[(ptr - n) % COMB_BUF]
        store = sat24(gain_q15(out, ONE_Q15 - damp) + gain_q15(store, damp))
        buf[ptr] = sat24(s + gain_q15(store, fb))
        ptr = (ptr + 1) % COMB_BUF
        y.append(out)
    return y


def allpass_fixed(x: list[int], n: int) -> list[int]:
    """One all-pass filter, bit-exact to the hardware.

    Args:
        x (list of int): input samples, Q1.23.
        n (int): delay in samples (< ALLPASS_BUF).

    Returns:
        list of int: output samples, Q1.23.
    """
    buf = [0] * ALLPASS_BUF
    ptr = 0
    y = []
    for s in x:
        bufout = buf[(ptr - n) % ALLPASS_BUF]
        buf[ptr] = sat24(s + (bufout >> 1))
        ptr = (ptr + 1) % ALLPASS_BUF
        y.append(sat24(bufout - s))
    return y


def reverb_fixed(x: list[int], fb: int, damp: int, mix: int) -> list[int]:
    """The whole reverb in fixed point (the testbench's golden model).

    Args:
        x (list of int): input samples, Q1.23.
        fb (int): comb feedback, Q.15.
        damp (int): damping, Q.15.
        mix (int): 0 dry only .. 32768 reverb only, Q.15.

    Returns:
        list of int: output samples, Q1.23.
    """
    inp = [s >> INPUT_SHIFT for s in x]
    outs = [comb_fixed(inp, n, fb, damp) for n in COMB_N]
    wet = [sat24(sum(col)) for col in zip(*outs, strict=True)]
    for n in ALLPASS_N:
        wet = allpass_fixed(wet, n)
    return [
        sat24(gain_q15(d, ONE_Q15 - mix) + gain_q15(w, mix)) for d, w in zip(x, wet, strict=True)
    ]


def compare_fixed(room: float, damp: float) -> None:
    """Runs the riff through both models (reverb only) and prints the error.

    Args:
        room (float): room size 0..1.
        damp (float): damping 0..1.
    """
    fb = round(room_to_feedback(room) * ONE_Q15)
    d = round(0.4 * damp * ONE_Q15)
    src = np.concatenate([riff(), np.zeros(3 * FS)])
    xq = [int(v) for v in np.round(src * 2**23)]
    yq = np.array(reverb_fixed(xq, fb, d, ONE_Q15)) / 2**23
    yf = reverb(src, room, damp, mix=1.0)
    err = yq - yf
    snr = 10 * np.log10(np.sum(yf**2) / np.sum(err**2))
    print(
        f"fixed vs float, room {room} damp {damp} (fb {fb}, damp {d}):"
        f" error {snr:.1f} dB below the reverb, worst {np.max(np.abs(err)) * 2**23:.0f} LSB"
    )


def main() -> None:
    """Renders the riff through a few settings, plus impulse responses."""
    out = Path(__file__).resolve().parent.parent / "sim" / "out" / "reverb"
    out.mkdir(parents=True, exist_ok=True)
    budget()

    # The fast version must match the sample-by-sample one.
    rng = np.random.default_rng(0)
    test = rng.uniform(-0.5, 0.5, 4000)
    err = np.max(np.abs(reverb(test, 0.8, 0.5, 0.5) - reverb_loop(test, 0.8, 0.5, 0.5)))
    assert err < 1e-12, f"reverb() and reverb_loop() differ by {err}"
    print(f"lfilter version matches the loop version (max difference {err:.1e})")

    settings = [  # name, room, damp, mix
        ("small_room", 0.3, 0.5, 0.3),
        ("medium_room", 0.6, 0.5, 0.33),
        ("hall", 0.85, 0.3, 0.35),
        ("huge_dark", 0.95, 0.8, 0.4),
    ]
    impulse = np.zeros(6 * FS)
    impulse[0] = 1.0
    src = np.concatenate([riff(), np.zeros(3 * FS)])  # room for the tail
    for name, room, damp, mix in settings:
        ir = reverb(impulse, room, damp, mix=1.0)
        y = reverb(src, room, damp, mix)
        wavfile.write(out / f"{name}.wav", FS, level_match(y.astype(np.float32)))
        wavfile.write(out / f"{name}_impulse.wav", FS, level_match(ir.astype(np.float32)))
        peak = np.max(np.abs(y))
        print(
            f"{name:12s} room {room:.2f} (feedback {room_to_feedback(room):.3f}) damp {damp:.2f}"
            f" mix {mix:.2f}: RT60 {rt60(ir):.2f} s, output peak {peak:.3f}"
        )
    wavfile.write(out / "dry.wav", FS, level_match(src.astype(np.float32)))
    compare_fixed(0.85, 0.3)
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
