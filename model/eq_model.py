r"""Model of the three-band EQ: bass, middle and treble, each -12 to +12 dB.

Three biquad filters in a chain, from the Audio EQ Cookbook:

    bass    low shelf,  120 Hz    everything below it up or down
    middle  peak,       650 Hz    a hump or a dip round it
    treble  high shelf, 3000 Hz   everything above it up or down

Each filter has a table of coefficients with one row for each dB, worked out
when the design is built, and a register picks the row, as in the tone control
(tone_table_model.py). One multiplier does all three filters in turn, as in
hum_notch.

Run from the repo root to settle the number of bits and check every row:

    .venv\Scripts\python model\eq_model.py

Add --plot to draw the curves as well (docs/img/eq_curves.png).
"""

import itertools
import math
import sys

import matplotlib.pyplot as plt
import numpy as np
from scipy import signal

SAMPLE_RATE = 48000.0  # Hz
FULL_SCALE = 2**23  # 1.0 in Q1.23

LOWEST_DB = -12  # row 0
HIGHEST_DB = 12  # row 24
ROWS = HIGHEST_DB - LOWEST_DB + 1  # 25: one for each dB
FLAT_ROW = 12  # 0 dB: the sound is left alone

# Name, kind of filter, frequency in Hz, Q (how wide; 0.707 is a smooth shelf).
BANDS = (
    ("bass", "low shelf", 120.0, 0.707),
    ("middle", "peak", 650.0, 0.7),
    ("treble", "high shelf", 3000.0, 0.707),
)

# What the comparisons below settle on.
COEFF_FRAC_BITS = 21  # Q4.21, 25 bits: -8 .. +8
STATE_FRAC_BITS = 30  # Q5.30, 35 bits: the samples inside the filters, -16 .. +16
STATE_LIMIT = 2 ** (STATE_FRAC_BITS + 4)  # 16.0 in Q5.30

type Coeffs = list[float]  # b0, b1, b2, a1, a2
type Table = list[list[list[int]]]  # table[band][row] = b0, b1, b2, a1, a2


def row_to_db(row: int) -> int:
    """Gives the gain of one row of the table.

    Args:
        row (int): row number, 0 .. 24.

    Returns:
        int: the gain, dB.
    """
    return LOWEST_DB + row


def band_coeffs(band: int, gain_db: float) -> Coeffs:
    """Works out one filter's exact coefficients (Audio EQ Cookbook).

    Args:
        band (int): 0 = bass, 1 = middle, 2 = treble.
        gain_db (float): how much to turn the band up or down, dB.

    Returns:
        Coeffs: b0, b1, b2, a1, a2, already divided by a0.
    """
    _, kind, freq, q = BANDS[band]
    amp = 10 ** (gain_db / 40)  # the cookbook's A: the square root of the gain
    w0 = 2 * math.pi * freq / SAMPLE_RATE
    cos_w0 = math.cos(w0)
    alpha = math.sin(w0) / (2 * q)

    if kind == "peak":
        b0 = 1 + alpha * amp
        b1 = -2 * cos_w0
        b2 = 1 - alpha * amp
        a0 = 1 + alpha / amp
        a1 = -2 * cos_w0
        a2 = 1 - alpha / amp
    else:
        # The two shelves are mirror images: the sign of cos_w0 changes, and so
        # do the signs of b1 and a1.
        side = 1 if kind == "low shelf" else -1
        c = side * cos_w0
        root = 2 * math.sqrt(amp) * alpha
        b0 = amp * ((amp + 1) - (amp - 1) * c + root)
        b1 = side * 2 * amp * ((amp - 1) - (amp + 1) * c)
        b2 = amp * ((amp + 1) - (amp - 1) * c - root)
        a0 = (amp + 1) + (amp - 1) * c + root
        a1 = side * -2 * ((amp - 1) + (amp + 1) * c)
        a2 = (amp + 1) + (amp - 1) * c - root
    return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]


def make_table(frac_bits: int = COEFF_FRAC_BITS) -> Table:
    """Works out the whole table, as the VHDL will when the design is built.

    Args:
        frac_bits (int): fraction bits of each coefficient.

    Returns:
        Table: table[band][row] = b0, b1, b2, a1, a2 as integers.
    """
    table = []
    for band in range(len(BANDS)):
        rows = []
        for row in range(ROWS):
            exact = band_coeffs(band, row_to_db(row))
            rows.append([round(value * 2**frac_bits) for value in exact])
        table.append(rows)
    return table


def to_floats(row_coeffs: list[int], frac_bits: int = COEFF_FRAC_BITS) -> Coeffs:
    """Turns a row's integers back into the numbers they stand for.

    Args:
        row_coeffs (list of int): one row of the table.
        frac_bits (int): fraction bits of each coefficient.

    Returns:
        Coeffs: the same coefficients.
    """
    return [value / 2**frac_bits for value in row_coeffs]


def response_db(coeffs: Coeffs, freqs: np.ndarray) -> np.ndarray:
    """Works out a filter's gain at each frequency.

    Args:
        coeffs (Coeffs): b0, b1, b2, a1, a2.
        freqs (np.ndarray): the frequencies, Hz.

    Returns:
        np.ndarray: the gain at each, dB.
    """
    b0, b1, b2, a1, a2 = coeffs
    _, response = signal.freqz([b0, b1, b2], [1.0, a1, a2], worN=freqs, fs=SAMPLE_RATE)
    return 20 * np.log10(np.abs(response))


def eq_fixed(
    x: list[int],
    rows: list[tuple[int, int, int]],
    table: Table,
    coeff_bits: int = COEFF_FRAC_BITS,
    state_bits: int = STATE_FRAC_BITS,
) -> tuple[list[int], int]:
    """Runs the hardware's EQ, bit for bit, with three row numbers for each sample.

    Args:
        x (list of int): input samples, Q1.23.
        rows (list of tuple): the bass, middle and treble row at each sample.
        table (Table): from make_table.
        coeff_bits (int): fraction bits of the coefficients in the table.
        state_bits (int): fraction bits of the samples inside the filters.

    Returns:
        tuple: the output samples, Q1.23, and the biggest sample seen inside
        the filters (as an integer with state_bits fraction bits).
    """
    extra = state_bits - 23  # fraction bits beyond a sample's
    history = [[0, 0, 0, 0] for _ in BANDS]  # x1, x2, y1, y2 of each filter
    biggest = 0
    out = []
    for sample, sample_rows in zip(x, rows, strict=True):
        value = sample << extra
        for band, row in enumerate(sample_rows):
            b0, b1, b2, a1, a2 = table[band][row]
            x1, x2, y1, y2 = history[band]
            total = b0 * value + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            y = (total + 2 ** (coeff_bits - 1)) >> coeff_bits  # round to nearest
            history[band] = [value, x1, y, y1]
            biggest = max(biggest, abs(y))
            value = y  # this filter's output is the next one's input
        # Only the end comes back to Q1.23: rounded, then full scale if too big.
        rounded = (value + 2 ** (extra - 1)) >> extra if extra > 0 else value
        out.append(max(-FULL_SCALE, min(FULL_SCALE - 1, rounded)))
    return out, biggest


def compare_coeff_bits() -> None:
    """Shows how far each number of fraction bits moves the curves."""
    freqs = np.geomspace(20, 20000, 400)
    print("coefficients: the most that rounding them moves a curve, 20 Hz .. 20 kHz")
    print("   fraction bits     bass   middle   treble")
    for frac_bits in (14, 16, 18, 21):
        table = make_table(frac_bits)
        errors = []
        for band in range(len(BANDS)):
            worst = 0.0
            for row in range(ROWS):
                exact = response_db(band_coeffs(band, row_to_db(row)), freqs)
                rounded = response_db(to_floats(table[band][row], frac_bits), freqs)
                worst = max(worst, float(np.max(np.abs(exact - rounded))))
            errors.append(worst)
        bass, middle, treble = errors
        print(f"   {frac_bits:13} {bass:8.3f} {middle:8.3f} {treble:8.3f} dB")
        if frac_bits == COEFF_FRAC_BITS:
            assert max(errors) < 0.1

    biggest = max(
        abs(value)
        for band in range(len(BANDS))
        for row in range(ROWS)
        for value in band_coeffs(band, row_to_db(row))
    )
    print(f"   the biggest coefficient is {biggest:.3f}, so 4 whole bits (-8 .. +8)")
    assert biggest < 8


def rounding_noise_db(rows: tuple[int, int, int], table: Table, state_bits: int) -> float:
    """Measures the noise that rounding inside the filters adds.

    Args:
        rows (tuple): the bass, middle and treble rows.
        table (Table): from make_table.
        state_bits (int): fraction bits of the samples inside the filters.

    Returns:
        float: the noise, dB below full scale (rms), without the last rounding
        to Q1.23, which every effect has (-149 dB).
    """
    random = np.random.default_rng(1)
    sound = [int(v) for v in random.integers(-FULL_SCALE // 64, FULL_SCALE // 64, 12000)]
    # The input as if its bits were all fraction bits of the state, so that
    # the output isn't rounded again.
    extra = state_bits - 23
    exact = np.array(sound, dtype=float)
    value = [sample << extra for sample in sound]
    for band, row in enumerate(rows):
        b0, b1, b2, a1, a2 = to_floats(table[band][row])
        exact = signal.lfilter([b0, b1, b2], [1.0, a1, a2], exact)
        b0, b1, b2, a1, a2 = table[band][row]
        x1 = x2 = y1 = y2 = 0
        filtered = []
        for x in value:
            total = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            y = (total + 2 ** (COEFF_FRAC_BITS - 1)) >> COEFF_FRAC_BITS
            x2, x1, y2, y1 = x1, x, y1, y
            filtered.append(y)
        value = filtered
    error = np.array(value, dtype=float) / 2**extra - exact
    rms = math.sqrt(np.mean(error[2000:] ** 2))
    return 20 * math.log10(rms / FULL_SCALE)


def compare_state_bits(table: Table) -> None:
    """Shows the noise for each number of fraction bits inside the filters.

    Args:
        table (Table): from make_table.
    """
    print("samples inside the filters: noise from rounding them")
    print("   fraction bits  all at -12   all flat-ish (+1)  all at +12")
    for state_bits in (23, 26, 30, 34):
        cut, near_flat, boost = (
            rounding_noise_db((row, row, row), table, state_bits) for row in (0, 13, 24)
        )
        print(f"   {state_bits:13} {cut:9.0f} {near_flat:16.0f} {boost:13.0f} dBFS")
        if state_bits == STATE_FRAC_BITS:
            assert max(cut, near_flat, boost) < -120


def check_room(table: Table) -> None:
    """Works out the loudest any input could make a sample inside the filters.

    Adding up the sizes of an impulse response gives the output for the worst
    possible input: full scale, with its signs chosen to add up every time.

    Args:
        table (Table): from make_table.
    """
    impulse = np.zeros(8000)
    impulse[0] = 1.0
    worst = 0.0
    worst_rows = (0, 0, 0)
    for rows in itertools.product(range(0, ROWS, 3), repeat=3):
        response = impulse
        for band, row in enumerate(rows):
            b0, b1, b2, a1, a2 = to_floats(table[band][row])
            response = signal.lfilter([b0, b1, b2], [1.0, a1, a2], response)
            size = float(np.sum(np.abs(response)))
            if size > worst:
                worst = size
                worst_rows = rows
    shown = ", ".join(f"{row_to_db(row):+} dB" for row in worst_rows)
    print(f"room: the worst possible input reaches {worst:.2f} ({shown}); the limit is 16")
    assert worst < 16


def check_every_row_is_stable(table: Table) -> None:
    """Checks that every filter settles: its poles are inside the unit circle.

    Args:
        table (Table): from make_table.
    """
    worst = 0.0
    for band_rows in table:
        for row_coeffs in band_rows:
            _, _, _, a1, a2 = to_floats(row_coeffs)
            worst = max(worst, float(np.max(np.abs(np.roots([1.0, a1, a2])))))
    print(f"every row is stable: the worst pole is at {worst:.4f} (must be below 1)")
    assert worst < 1


def check_flat_changes_nothing(table: Table) -> None:
    """Checks that with every knob at 0 dB the output is the input, bit for bit.

    Args:
        table (Table): from make_table.
    """
    random = np.random.default_rng(2)
    sound = [int(v) for v in random.integers(-FULL_SCALE, FULL_SCALE, 5000)]
    out, _ = eq_fixed(sound, [(FLAT_ROW,) * 3] * len(sound), table)
    assert out == sound
    print("all at 0 dB: the output is exactly the input")


def check_against_exact(table: Table) -> None:
    """Checks the whole fixed-point EQ against the exact curves, with sines.

    Args:
        table (Table): from make_table.
    """
    rows = (18, 3, 18)  # a metal scoop: +6, -9, +6 dB
    worst = 0.0
    for freq in (80.0, 120.0, 648.0, 3000.0, 8000.0):
        n = np.arange(12000)
        sine = [round(v) for v in FULL_SCALE / 8 * np.sin(2 * np.pi * freq * n / SAMPLE_RATE)]
        out, _ = eq_fixed(sine, [rows] * len(sine), table)
        # Compare the sizes over the last 6000 samples. Multiples of 8 Hz fit
        # whole cycles into that, or the size measured would be a little wrong.
        wanted = sum(
            response_db(band_coeffs(band, row_to_db(row)), np.array([freq]))[0]
            for band, row in enumerate(rows)
        )
        wave = np.exp(-2j * np.pi * freq * n[6000:] / SAMPLE_RATE)
        size_in = abs(np.dot(np.array(sine[6000:], dtype=float), wave))
        size_out = abs(np.dot(np.array(out[6000:], dtype=float), wave))
        worst = max(worst, abs(20 * math.log10(size_out / size_in) - wanted))
    print(f"sines through a +6 / -9 / +6 dB setting: within {worst:.3f} dB of the exact curve")
    assert worst < 0.1


def click_size(rows: list[tuple[int, int, int]], table: Table) -> float:
    """Measures the click when the knobs move during a steady 220 Hz note.

    The note has nothing above 2 kHz, so whatever is there came from the
    change. It depends on where in the note's cycle the change comes, so this
    tries four places and keeps the worst.

    Args:
        rows (list of tuple): the bass, middle and treble row at each sample.
        table (Table): from make_table.

    Returns:
        float: the loudest sound above 2 kHz, dB below the note's peak.
    """
    above_2k = signal.butter(4, 2000, "highpass", fs=SAMPLE_RATE, output="sos")
    n = np.arange(len(rows))
    loudest = 0.0
    for quarter in range(4):
        angle = 2 * np.pi * (220 * n / SAMPLE_RATE + quarter / 8)
        note = [round(v) for v in FULL_SCALE / 8 * np.sin(angle)]  # +12 dB still fits
        out, biggest = eq_fixed(note, rows, table)
        assert biggest < STATE_LIMIT
        click = signal.sosfilt(above_2k, np.array(out, dtype=float))[3000:]  # not the start
        loudest = max(loudest, float(np.max(np.abs(click))))
    return 20 * math.log10(loudest / (FULL_SCALE / 8))


def check_moving(table: Table) -> None:
    """Compares ways of moving a knob from one end to the other.

    Args:
        table (Table): from make_table.
    """
    print("click when a knob goes from -12 to +12 dB during a 220 Hz note (dB below it):")
    print("                                bass   middle   treble")
    length = 9000
    last = ROWS - 1
    for samples_per_row in (0, 4, 16, 64):
        sizes = []
        for band in range(len(BANDS)):
            one_band = [0] * 4000
            if samples_per_row > 0:
                for row in range(ROWS):
                    one_band += [row] * samples_per_row
            one_band += [last] * (length - len(one_band))
            rows = []
            for row in one_band:
                knobs = [FLAT_ROW] * 3
                knobs[band] = row
                rows.append(tuple(knobs))
            sizes.append(click_size(rows, table))
        if samples_per_row == 0:
            name = "one jump"
        else:
            ms = 1000 * samples_per_row * last / SAMPLE_RATE
            name = f"a dB every {samples_per_row} samples ({ms:.0f} ms)"
        bass, middle, treble = sizes
        print(f"   {name:28} {bass:5.0f} {middle:8.0f} {treble:8.0f}")


def plot_curves(table: Table) -> None:
    """Draws every other row of each band.

    Args:
        table (Table): from make_table.
    """
    freqs = np.geomspace(20, 20000, 600)
    plt.figure(figsize=(9, 5))
    for band, colours in enumerate((plt.cm.Blues, plt.cm.Oranges, plt.cm.Greens)):
        for row in range(0, ROWS, 3):
            curve = response_db(to_floats(table[band][row]), freqs)
            label = f"{BANDS[band][0]}, {BANDS[band][2]:.0f} Hz" if row == ROWS - 1 else None
            plt.semilogx(freqs, curve, color=colours(0.4 + 0.5 * row / ROWS), label=label)
    plt.xlim(20, 20000)
    plt.ylim(-14, 14)
    plt.xlabel("frequency (Hz)")
    plt.ylabel("gain (dB)")
    plt.title("Three-band EQ: each knob alone, every 3 dB")
    plt.grid(True, alpha=0.3)
    plt.legend()
    plt.savefig("docs/img/eq_curves.png", dpi=110, bbox_inches="tight")
    print("saved docs/img/eq_curves.png")


if __name__ == "__main__":
    compare_coeff_bits()
    eq_table = make_table()
    compare_state_bits(eq_table)
    check_room(eq_table)
    check_every_row_is_stable(eq_table)
    check_flat_changes_nothing(eq_table)
    check_against_exact(eq_table)
    check_moving(eq_table)
    print("model checks ok")

    if "--plot" in sys.argv:
        plot_curves(eq_table)
