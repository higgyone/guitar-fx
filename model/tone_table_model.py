r"""Model of the adjustable tone control: a table of filter coefficients.

The tone filter (rtl/tone_stage.vhd, model/biquad_model.py) has one fixed
cutoff. To move it while playing, the FPGA stores the coefficients of 64
cutoffs, worked out when the design is built, and a register picks the row.

Each row's cutoff is the same ratio above the row before, as we hear pitch:

    cutoff = 500 Hz * 16 ** (row / 63)        row 0: 500 Hz, row 63: 8 kHz

Run from the repo root to check every row:

    .venv\Scripts\python model\tone_table_model.py

Add --plot to draw some of the rows as well (docs/img/tone_table.png).
"""

import math
import sys

import matplotlib.pyplot as plt
import numpy as np
from scipy import signal

from biquad_model import COEFF_FRAC_BITS, SAMPLE_RATE, lowpass_coeffs, quantise

ROWS = 64  # one LUT stores 64 bits, so 64 rows cost no more than 33
LOWEST_HZ = 500.0  # row 0
HIGHEST_HZ = 8000.0  # row 63
TONE_Q = 0.707  # smooth (Butterworth), as top's g_tone_q
DEFAULT_ROW = 41  # the nearest to the fixed filter's 3 kHz

FULL_SCALE = 2**23  # 1.0 in Q1.23


def row_cutoff(row: int) -> float:
    """Works out the cutoff of one row of the table.

    Args:
        row (int): row number, 0 .. 63.

    Returns:
        float: the cutoff (-3 dB point), Hz.
    """
    how_far_up = row / (ROWS - 1)  # 0.0 at the first row, 1.0 at the last
    return LOWEST_HZ * (HIGHEST_HZ / LOWEST_HZ) ** how_far_up


def make_table() -> list[list[int]]:
    """Works out the whole table, as the VHDL will when the design is built.

    Returns:
        list of list of int: for each row, b0, b1, b2, a1 and a2 in Q2.16.
    """
    table = []
    for row in range(ROWS):
        exact = lowpass_coeffs(row_cutoff(row), TONE_Q, SAMPLE_RATE)
        table.append(quantise(exact))  # an error here: it doesn't fit 18 bits
    return table


def response_db(coeffs: tuple[float, ...] | list[float], freqs: np.ndarray) -> np.ndarray:
    """Works out a filter's gain at each frequency.

    Args:
        coeffs (tuple or list of float): b0, b1, b2, a1, a2.
        freqs (np.ndarray): the frequencies, Hz.

    Returns:
        np.ndarray: the gain at each, dB.
    """
    b0, b1, b2, a1, a2 = coeffs
    _, response = signal.freqz([b0, b1, b2], [1.0, a1, a2], worN=freqs, fs=SAMPLE_RATE)
    return 20 * np.log10(np.abs(response))


def to_floats(row_coeffs: list[int]) -> list[float]:
    """Turns Q2.16 integers back into the numbers they stand for.

    Args:
        row_coeffs (list of int): one row of the table.

    Returns:
        list of float: the same coefficients.
    """
    return [value / 2**COEFF_FRAC_BITS for value in row_coeffs]


def filter_with_rows(x: list[int], rows: list[int], table: list[list[int]]) -> list[int]:
    """Runs the hardware's filter, bit for bit, with a row number for each sample.

    The same sums as biquad_model.biquad_q. All five products of a sample use
    one row, and the remembered samples stay as they are when the row changes.

    Args:
        x (list of int): input samples, Q1.23.
        rows (list of int): the table row in use at each sample.
        table (list of list of int): from make_table.

    Returns:
        list of int: output samples, Q1.23.
    """
    x1 = x2 = y1 = y2 = 0
    out = []
    for sample, row in zip(x, rows, strict=True):
        b0, b1, b2, a1, a2 = table[row]
        total = b0 * sample + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        y = (total + 2**15) >> 16  # round to nearest, back to Q1.23
        y = max(-FULL_SCALE, min(FULL_SCALE - 1, y))  # full scale if it doesn't fit
        x2 = x1
        x1 = sample
        y2 = y1
        y1 = y
        out.append(y)
    return out


def check_rows(table: list[list[int]]) -> None:
    """Checks each row's filter against the exact one: stable, and the same sound.

    Args:
        table (list of list of int): from make_table.
    """
    freqs = np.geomspace(20, 20000, 400)
    worst_error = 0.0  # dB, anywhere the exact filter lets through more than -60 dB
    worst_pole = 0.0  # the nearest to 1.0: at 1.0 the filter would never settle
    worst_noise = 0.0  # LSB rms, what rounding each output sample adds
    random = np.random.default_rng(1)
    sound = [int(v) for v in random.integers(-FULL_SCALE // 4, FULL_SCALE // 4, 6000)]

    for row, row_coeffs in enumerate(table):
        exact = response_db(lowpass_coeffs(row_cutoff(row), TONE_Q, SAMPLE_RATE), freqs)
        rounded = response_db(to_floats(row_coeffs), freqs)
        audible = exact > -60
        worst_error = max(worst_error, np.max(np.abs(exact - rounded)[audible]))

        _, _, _, a1, a2 = to_floats(row_coeffs)
        worst_pole = max(worst_pole, np.max(np.abs(np.roots([1.0, a1, a2]))))

        # The same filter without rounding its output: the difference is noise.
        floats = to_floats(row_coeffs)
        unrounded = signal.lfilter(floats[:3], [1.0, a1, a2], sound)
        hardware = np.array(filter_with_rows(sound, [row] * len(sound), table))
        noise = float(np.sqrt(np.mean((hardware - unrounded)[1000:] ** 2)))
        worst_noise = max(worst_noise, noise)

    print(f"rounding to Q2.16 changes the response by at most {worst_error:.3f} dB")
    print(f"every row is stable: the worst pole is at {worst_pole:.4f} (must be below 1)")
    noise_db = 20 * math.log10(worst_noise / FULL_SCALE)
    print(
        f"noise from rounding the output: at most {worst_noise:.0f} LSB rms ({noise_db:.0f} dBFS)"
    )
    assert worst_error < 0.1
    assert worst_pole < 1.0
    assert noise_db < -100  # far below the bench's -75 dBFS hiss


def check_which_to_store(table: list[list[int]]) -> None:
    """Checks which coefficients can be worked out from another instead of stored.

    Args:
        table (list of list of int): from make_table.
    """
    b2_same = sum(b2 == b0 for b0, _, b2, _, _ in table)
    b1_double = sum(b1 == 2 * b0 for b0, b1, _, _, _ in table)
    print(f"b2 = b0 in {b2_same} of {ROWS} rows; b1 = 2 x b0 in {b1_double} of {ROWS}")

    # What if b1 is taken as 2 x b0 anyway?
    worst = 0.0
    for b0, b1, b2, a1, a2 in table:
        stored_gain = (b0 + b1 + b2) / (2**16 + a1 + a2)  # gain for a steady input
        short_cut_gain = (4 * b0) / (2**16 + a1 + a2)
        worst = max(worst, abs(20 * math.log10(short_cut_gain / stored_gain)))
    print(f"   using 2 x b0 anyway changes the level by at most {worst:.3f} dB")
    assert b2_same == ROWS


def click_size(rows: list[int], table: list[list[int]]) -> float:
    """Measures the click when the row changes during a steady 220 Hz note.

    The note has nothing up at 2 kHz, so whatever is there came from the change.
    How big it is depends on where in the note's cycle the change comes, so this
    tries eight places and keeps the worst.

    Args:
        rows (list of int): the row in use at each sample.
        table (list of list of int): from make_table.

    Returns:
        float: the loudest sound above 2 kHz, dB below the note's peak.
    """
    above_2k = signal.butter(4, 2000, "highpass", fs=SAMPLE_RATE, output="sos")
    n = np.arange(len(rows))
    loudest = 0.0
    for eighth in range(8):
        angle = 2 * np.pi * (220 * n / SAMPLE_RATE + eighth / 8)
        note = [round(v) for v in FULL_SCALE / 2 * np.sin(angle)]
        out = np.array(filter_with_rows(note, rows, table), dtype=float)
        click = signal.sosfilt(above_2k, out)[2000:]  # without the note's own start
        loudest = max(loudest, float(np.max(np.abs(click))))
    return 20 * math.log10(loudest / (FULL_SCALE / 2))


def check_moving(table: list[list[int]]) -> None:
    """Compares ways of moving the slider from one end to the other.

    Args:
        table (list of list of int): from make_table.
    """
    print("click when the cutoff moves during a 220 Hz note (dB below the note):")
    length = 12000
    last = ROWS - 1
    print(f"   not moving:                     {click_size([DEFAULT_ROW] * length, table):6.1f} dB")

    for start, end, name in ((0, last, "up"), (last, 0, "down")):
        jump = [start] * 4000 + [end] * (length - 4000)
        print(f"   {name:4} in one jump:               {click_size(jump, table):6.1f} dB")
        for samples_per_row in (1, 4, 16, 64):
            direction = 1 if end > start else -1
            walk = [start] * 4000
            for row in range(start, end + direction, direction):
                walk += [row] * samples_per_row
            walk += [end] * (length - len(walk))
            ms = 1000 * samples_per_row * last / SAMPLE_RATE
            print(
                f"   {name:4} a row every {samples_per_row:2} samples "
                f"({ms:4.1f} ms): {click_size(walk, table):6.1f} dB"
            )


def plot_rows(table: list[list[int]]) -> None:
    """Draws the response of some of the rows, dark to bright.

    Args:
        table (list of list of int): from make_table.
    """
    freqs = np.geomspace(20, 20000, 600)
    shown = [0, 9, 18, 27, 36, 45, 54, 63]
    plt.figure(figsize=(9, 5))
    for number, row in enumerate(shown):
        shade = plt.cm.Blues(0.35 + 0.6 * number / (len(shown) - 1))
        label = f"row {row}: {row_cutoff(row):.0f} Hz"
        plt.semilogx(freqs, response_db(to_floats(table[row]), freqs), color=shade, label=label)
    plt.axhline(-3, color="grey", linewidth=0.8)
    plt.xlim(20, 20000)
    plt.ylim(-60, 6)
    plt.xlabel("frequency (Hz)")
    plt.ylabel("gain (dB)")
    plt.title("Tone control: 8 of the 64 rows (grey line: -3 dB)")
    plt.grid(True, alpha=0.3)
    plt.legend()
    plt.savefig("docs/img/tone_table.png", dpi=110, bbox_inches="tight")
    print("saved docs/img/tone_table.png")


if __name__ == "__main__":
    coeff_table = make_table()
    print("row  cutoff      b0      b1      b2       a1      a2")
    for shown_row in (0, 1, DEFAULT_ROW, 62, 63):
        b0, b1, b2, a1, a2 = coeff_table[shown_row]
        hz = row_cutoff(shown_row)
        print(f"{shown_row:3}  {hz:6.0f} {b0:7} {b1:7} {b2:7} {a1:8} {a2:7}")
    step = row_cutoff(1) / row_cutoff(0)
    print(f"from row to row: x {step:.4f} ({12 * math.log2(step):.2f} semitones)")

    check_rows(coeff_table)
    check_which_to_store(coeff_table)
    check_moving(coeff_table)
    print("model checks ok")

    if "--plot" in sys.argv:
        plot_rows(coeff_table)
