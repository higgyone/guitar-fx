"""Model of the hum notch: biquad notches in a chain, at 50 Hz and its harmonics.

Each notch is the tone control's biquad (biquad_model.py) with other
coefficients:

    y[n] = b0*x[n] + b1*x[n-1] + b2*x[n-2] - a1*y[n-1] - a2*y[n-2]

The b half (the zeros) cancels f0 completely. The a half (the poles, just
inside the zeros) undoes the b half everywhere else, so the notch is narrow.

At 50 Hz the filter needs more precision than the tone control's Q2.16
coefficients and Q1.23 state:

    - Coefficients Q2.23 (25 bits, a DSP slice's wider input). In Q2.16 the
      50 Hz notch lands at 59.7 Hz.
    - State with 12 more fraction bits than the samples, Q3.35 (38 bits).
      With Q1.23 state the rounding noise, amplified by the feedback, is
      -77 dBFS; with Q3.35 the output is within a few LSB of exact.

Steps:
    A. notch_coeffs: frequency, width, sample rate -> five float coefficients.
    B. quantise: floats -> Q2.23 integers.
    C. notch_fixed: one notch, bit-exact; hum_notch_fixed: the chain.
    D. plot_response: the chain's frequency response.
"""

import math

import matplotlib.pyplot as plt
import numpy as np
from scipy import signal

SAMPLE_RATE = 48000.0  # Hz
HUM_FREQS = (50.0, 100.0, 150.0)  # Hz: UK mains and its first two harmonics
NOTCH_WIDTH = 5.0  # Hz, between the -3 dB points

COEFF_FRAC_BITS = 23  # Q2.23, 25 bits: 1.0 = 2**23
STATE_EXTRA_BITS = 12  # fraction bits the state has beyond a sample's 23
STATE_BITS = 38  # Q3.35: +/-4, room for the chain's worst-case gain of 2.85

Coeffs = tuple[float, float, float, float, float]  # b0, b1, b2, a1, a2


def notch_coeffs(f0: float, width: float, fs: float) -> Coeffs:
    """Cookbook notch biquad coefficients, normalised by a0.

    Args:
        f0: the frequency to remove, Hz.
        width: width of the notch between its -3 dB points, Hz.
        fs: sample rate, Hz.

    Returns:
        (b0, b1, b2, a1, a2).
    """
    q = f0 / width
    w0 = 2 * math.pi * f0 / fs
    alpha = math.sin(w0) / (2 * q)

    b0 = 1.0
    b1 = -2 * math.cos(w0)
    b2 = 1.0
    a0 = 1 + alpha
    a1 = -2 * math.cos(w0)
    a2 = 1 - alpha

    return b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0


def quantise(coeffs: Coeffs) -> list[int]:
    """Round the coefficients to Q2.23 integers, keeping the gain at DC exactly 1.

    A notch has only two different numbers: b2 = b0, b1 = a1, and
    a2 = 2*b0 - 1. Rounding b0 and a1 and working out the rest from them
    keeps those relations exact, so the b and a halves still add up to the
    same total (the gain at DC is the ratio of the two totals).

    Args:
        coeffs: (b0, b1, b2, a1, a2).

    Returns:
        The same five as Q2.23 integers.
    """
    one = 2**COEFF_FRAC_BITS
    b0 = round(coeffs[0] * one)
    a1 = round(coeffs[3] * one)
    integers = [b0, a1, b0, a1, 2 * b0 - one]
    for n in integers:
        if not -2 * one <= n < 2 * one:
            raise ValueError(f"Quantised coefficient {n} out of range for Q2.23")
    return integers


def notch_fixed(x: list[int], coeffs_q23: list[int]) -> list[int]:
    """Bit-exact model of one notch (Direct Form I), one sample at a time.

    Args:
        x: input samples, Q3.35 integers.
        coeffs_q23: (b0, b1, b2, a1, a2) as Q2.23 integers.

    Returns:
        Output samples, Q3.35 integers, one per input.
    """
    b0, b1, b2, a1, a2 = coeffs_q23
    half = 1 << (COEFF_FRAC_BITS - 1)  # half an output LSB: round to nearest
    limit = 1 << (STATE_BITS - 1)
    x1 = x2 = y1 = y2 = 0  # state: x[n-1], x[n-2], y[n-1], y[n-2]
    y_out = []

    for xn in x:
        acc = b0 * xn + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        y = (acc + half) >> COEFF_FRAC_BITS
        if not -limit <= y < limit:  # can't happen from Q1.23 input: see STATE_BITS
            raise OverflowError(f"notch state {y} doesn't fit {STATE_BITS} bits")

        x2, x1 = x1, xn
        y2, y1 = y1, y
        y_out.append(y)

    return y_out


def hum_notch_fixed(
    x: list[int], freqs: tuple[float, ...] = HUM_FREQS, width: float = NOTCH_WIDTH
) -> list[int]:
    """Bit-exact model of the whole effect: the notches in a chain.

    The extra fraction bits are kept from one notch to the next. Only the
    end of the chain rounds to Q1.23 and saturates.

    Args:
        x: input samples, Q1.23 integers (-2**23 .. 2**23 - 1).
        freqs: the notch frequencies, Hz, in chain order.
        width: width of every notch, Hz.

    Returns:
        Output samples, Q1.23 integers, one per input.
    """
    wide = [xn << STATE_EXTRA_BITS for xn in x]
    for f0 in freqs:
        wide = notch_fixed(wide, quantise(notch_coeffs(f0, width, SAMPLE_RATE)))
    half = 1 << (STATE_EXTRA_BITS - 1)
    return [max(-(2**23), min(2**23 - 1, (y + half) >> STATE_EXTRA_BITS)) for y in wide]


def chain_response(
    at: np.ndarray, coeff_frac_bits: int | None = None, width: float = NOTCH_WIDTH
) -> np.ndarray:
    """The chain's gain in dB at some frequencies.

    Args:
        at: frequencies, Hz.
        coeff_frac_bits: round each coefficient to this many fraction bits,
            as biquad_model does; None = the Q2.23 integers the hardware uses.
        width: width of every notch, Hz.

    Returns:
        Gain in dB at each frequency (-200 at the lowest).
    """
    total = np.ones(len(at), dtype=complex)
    for f0 in HUM_FREQS:
        coeffs = notch_coeffs(f0, width, SAMPLE_RATE)
        if coeff_frac_bits is None:
            c = [n / 2**COEFF_FRAC_BITS for n in quantise(coeffs)]
        else:
            c = [round(v * 2**coeff_frac_bits) / 2**coeff_frac_bits for v in coeffs]
        _, h = signal.freqz(c[:3], [1.0, c[3], c[4]], worN=at, fs=SAMPLE_RATE)
        total *= h
    return 20 * np.log10(np.maximum(np.abs(total), 1e-10))


def plot_response() -> None:
    """Plot the chain's gain against frequency: Q2.23, and Q2.16 to compare."""
    f = np.arange(20.0, 400.0, 0.05)
    plt.plot(f, chain_response(f), label="Q2.23 (used)")
    plt.plot(f, chain_response(f, 16), "--", label="Q2.16 (the tone control's)")
    plt.axvline(82.41, color="grey", linestyle=":", label="low E, 82.4 Hz")
    plt.ylim(-60, 6)
    plt.xlabel("frequency (Hz)")
    plt.ylabel("gain (dB)")
    plt.title(
        f"Hum notch at {', '.join(f'{f0:.0f}' for f0 in HUM_FREQS)} Hz, {NOTCH_WIDTH} Hz wide"
    )
    plt.grid(True)
    plt.legend()
    plt.show()


def sine(freq: float, level: float, n: int) -> list[int]:
    """A sine as Q1.23 samples.

    Args:
        freq: frequency, Hz.
        level: peak level, 1.0 = full scale.
        n: number of samples.

    Returns:
        The samples.
    """
    t = np.arange(n) / SAMPLE_RATE
    return [int(v) for v in np.round(level * (2**23 - 1) * np.sin(2 * np.pi * freq * t))]


if __name__ == "__main__":
    # Step A: the coefficients.
    for f0 in HUM_FREQS:
        coeffs = notch_coeffs(f0, NOTCH_WIDTH, SAMPLE_RATE)
        print(f"{f0:5.0f} Hz:", [f"{c:.6f}" for c in coeffs], quantise(coeffs))

    # Step B: the quantised chain still cuts the hum and leaves the notes.
    print("\ngain of the Q2.23 chain:")
    for name, f in (
        ("hum 50", 50.0),
        ("hum 100", 100.0),
        ("hum 150", 150.0),
        ("hum 49.8 (mains drift)", 49.8),
        ("low E", 82.41),
        ("low G", 98.0),
        ("A string", 110.0),
        ("D string", 146.83),
        ("G string", 196.0),
        ("1 kHz", 1000.0),
    ):
        gain = chain_response(np.array([f]))[0]
        print(f"  {name:23} {f:7.2f} Hz  {gain:+6.1f} dB")
        if name in ("hum 50", "hum 100", "hum 150"):
            assert gain < -30, f"{name}: only {gain:.1f} dB"

    # Step C: the bit-exact chain against scipy's float filters with the same
    # coefficients: half a second of a note plus hum.
    n = 24000
    x = [
        a + b + c
        for a, b, c in zip(sine(196, 0.3, n), sine(50, 0.01, n), sine(150, 0.01, n), strict=True)
    ]
    exact = np.array(x, dtype=float)
    for f0 in HUM_FREQS:
        c = [k / 2**COEFF_FRAC_BITS for k in quantise(notch_coeffs(f0, NOTCH_WIDTH, SAMPLE_RATE))]
        exact = signal.lfilter(c[:3], [1.0, c[3], c[4]], exact)
    err = np.max(np.abs(np.array(hum_notch_fixed(x)) - exact))
    assert err <= 3, f"model differs from float by {err:.2f} LSB"
    print(f"\nwithin {err:.2f} LSB of float")

    # A steady level passes with gain 1, once the notches settle (~1 s).
    # Rounding in the loop leaves it up to 3 LSB off (deadband), -129 dBFS.
    settled = hum_notch_fixed([2**22] * 2 * n)[-1]
    assert abs(settled - 2**22) <= 4, f"step settled at {settled}, input {2**22}"

    # The worst input for the chain (full scale, each sample's sign
    # picked to add up at the end): saturates, and never overflows the state.
    impulse = np.zeros(n)
    impulse[0] = 1.0
    for f0 in HUM_FREQS:
        c = notch_coeffs(f0, NOTCH_WIDTH, SAMPLE_RATE)
        impulse = signal.lfilter(c[:3], [1.0, c[3], c[4]], impulse)
    worst = [2**23 - 1 if h >= 0 else -(2**23) for h in impulse[::-1]]
    assert hum_notch_fixed(worst)[-1] == 2**23 - 1
    print(f"worst-case gain {np.abs(impulse).sum():.2f}: fits the state, output saturates")

    print("model checks ok")

    # Last: the window waits until it is closed.
    plot_response()
