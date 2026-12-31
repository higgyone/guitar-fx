r"""Spectrum of a block of audio samples: level (dBFS) against frequency.

For the real-time spectrum in the web app (webapp/server.py uses these
functions): the FPGA will capture 4096 samples in a row and send them over
the UART, and this does the maths. Run by itself, it uses a made-up
test signal: a 440 Hz note plus mains hum at 50, 100 and 150 Hz.

    samples -> window -> FFT -> amplitude per frequency -> dBFS

N samples at 48 kHz give steps ("bins") of 48000 / N: 11.7 Hz for 4096.

Usage (repo root):
    .venv\Scripts\python model\spectrum.py

Checks each step in turn and stops at the first one not done or not right.
When all are, it plots the test signal in sim/out/spectrum.png (gitignored).

All by Claude, at the user's request (the VHDL side is the user's).
"""

from pathlib import Path

import numpy as np
from numpy.typing import NDArray

FS = 48000  # samples per second
N = 4096  # samples in a block (2 Block RAMs at 16 bits)
FLOOR = 1e-6  # smallest amplitude shown: -120 dBFS (log10 of 0 is minus infinity)
OUT = Path(__file__).resolve().parent.parent / "sim" / "out" / "spectrum.png"


def window(n: int) -> NDArray[np.float64]:
    """Step 1: the Hann window, which fades a block in and out.

    w[k] = 0.5 - 0.5 * cos(2 * pi * k / n), for k = 0 .. n - 1

    Args:
        n: the number of samples in the block.

    Returns:
        n values, 0.0 at the start, 1.0 in the middle, nearly 0.0 at the end.
    """
    k = np.arange(n)  # 0, 1, 2 .. n - 1
    return 0.5 - 0.5 * np.cos(2 * np.pi * k / n)


def amplitudes(samples: NDArray[np.float64]) -> NDArray[np.float64]:
    """Step 2: how much of each frequency is in the block.

    Args:
        samples: the block, -1.0 .. 1.0 (1.0 = full scale).

    Returns:
        One amplitude per bin, len(samples) / 2 + 1 of them, from 0 Hz to
        FS / 2: a sine of amplitude 0.5 gives 0.5 in its bin.
    """
    w = window(len(samples))
    spectrum = np.fft.rfft(samples * w)  # complex: size and phase per bin
    return 2 * np.abs(spectrum) / np.sum(w)  # 2: rfft gives only the positive half


def to_dbfs(amplitude: NDArray[np.float64]) -> NDArray[np.float64]:
    """Step 3: amplitude to dBFS (1.0 = 0 dBFS, 0.5 = -6 dBFS).

    Args:
        amplitude: 0.0 .. 1.0; anything under FLOOR counts as FLOOR.

    Returns:
        The same in dBFS, never below -120.
    """
    return 20 * np.log10(np.maximum(amplitude, FLOOR))


def test_signal(n: int) -> NDArray[np.float64]:
    """A 440 Hz note at -12 dBFS, with hum at 50, 100 and 150 Hz.

    Args:
        n: how many samples.

    Returns:
        The samples, -1.0 .. 1.0.
    """
    t = np.arange(n) / FS
    parts = ((440, 0.25), (50, 0.01), (100, 0.004), (150, 0.006))  # Hz, amplitude
    return sum(a * np.sin(2 * np.pi * f * t) for f, a in parts)


def check(step: str, got: object, want: list[float]) -> None:
    """Compare a step's answer with the right one, and stop if it isn't.

    Args:
        step: what to call it.
        got: the answer (... if the step isn't written yet).
        want: the right numbers.

    Raises:
        SystemExit: not written yet, or wrong.
    """
    if got is ...:
        raise SystemExit(f"{step}: not written yet")
    values = np.asarray(got, dtype=float)
    if values.shape != (len(want),) or not np.allclose(values, want, atol=1e-3):
        raise SystemExit(f"{step}: got {values.round(4).tolist()}, expected {want}")
    print(f"{step}: ok")


def main() -> None:
    """Check the three steps, then plot the test signal's spectrum."""
    check("step 1, window", window(8), [0, 0.1464, 0.5, 0.8536, 1, 0.8536, 0.5, 0.1464])

    # Exactly 5 cycles in 64 samples, amplitude 0.5: bin 5. The window
    # spreads it into the bins either side, at half the level.
    tone = amplitudes(0.5 * np.sin(2 * np.pi * 5 * np.arange(64) / 64))
    if tone is not ... and np.shape(tone) != (33,):
        raise SystemExit(f"step 2, amplitudes: {np.shape(tone)} values, expected 33 (64 / 2 + 1)")
    check("step 2, amplitudes", tone if tone is ... else tone[3:8], [0, 0.25, 0.5, 0.25, 0])

    check("step 3, to_dbfs", to_dbfs(np.array([1, 0.5, 0.001, 0])), [0, -6.0206, -60, -120])

    freq = np.arange(N // 2 + 1) * FS / N
    level = to_dbfs(amplitudes(test_signal(N)))
    for f in (50, 100, 150, 440):
        k = round(f * N / FS)  # the nearest bin
        print(f"  {f:3d} Hz: bin {k} ({freq[k]:.1f} Hz), {level[k]:.1f} dBFS")

    # Only needed here: the web app uses the maths above without the plotting.
    import matplotlib

    matplotlib.use("Agg")  # draw to a file, no window
    import matplotlib.pyplot as plt

    OUT.parent.mkdir(parents=True, exist_ok=True)
    fig, ax = plt.subplots(figsize=(9, 4))
    ax.semilogx(freq[1:], level[1:])  # no 0 Hz on a log scale
    ax.set(xlim=(20, FS / 2), ylim=(-120, 0), xlabel="Hz", ylabel="dBFS")
    ax.grid(True, which="both", alpha=0.3)
    fig.tight_layout()
    fig.savefig(OUT, dpi=110)
    print(f"plot: {OUT}")


if __name__ == "__main__":
    main()
