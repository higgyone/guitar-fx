r"""Draws the graphs in docs/settings.md: what each effect's settings do.

One picture per effect, one panel per setting. In each panel only that
setting changes; the others stay at their power-on values (fx.DEFAULTS). Most
curves come from the same models the testbenches use, so they show what the
pedal does; the rest (tremolo, sweep, echoes, clipping) are each effect's own
formula from the top of its VHDL file. Nothing here is measured on the board.

Usage (repo root):
    .venv\Scripts\python model\settings_graphs.py
Writes docs/img/settings_*.png, and prints the numbers the guide quotes.
"""

from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
from matplotlib.axes import Axes
from matplotlib.figure import Figure
from numpy.typing import NDArray
from scipy import signal

import compressor_model
import fx
import noise_gate_model
import notch_model
import reverb_model

Floats = NDArray[np.float64]

FS = 48000
OUT = Path(__file__).resolve().parent.parent / "docs" / "img"
FULL_SCALE = 2**23

# Low, middle, high setting: one colour, darker to lighter (on a dark page).
LOW, MIDDLE, HIGH = "#3f83d1", "#7db8f7", "#d2e7ff"
INPUT = "#ffb454"  # what goes in, where it is drawn too
BACKGROUND, INK, MUTED, GRID = "#181c25", "#e6edf3", "#969eaf", "#2f3747"

plt.rcParams.update(
    {
        "font.size": 10,
        "text.color": INK,
        "axes.labelcolor": MUTED,
        "xtick.color": MUTED,
        "ytick.color": MUTED,
        "axes.titlecolor": INK,
        "axes.titlesize": 12,
        "axes.titlelocation": "left",
        "axes.facecolor": BACKGROUND,
        "axes.edgecolor": BACKGROUND,
        "axes.grid": True,
        "axes.axisbelow": True,
        "grid.color": GRID,
        "grid.linewidth": 0.8,
        "figure.facecolor": BACKGROUND,
        "legend.frameon": False,
        "legend.fontsize": 9,
        "lines.linewidth": 2,
    }
)


def default(name: str) -> float:
    """A setting's power-on value.

    Args:
        name: the setting, as in fx.py, e.g. "delay_time".

    Returns:
        The value in the setting's unit.
    """
    return float(fx.DEFAULTS[name])


def panels(rows: int, columns: int) -> tuple[Figure, list[Axes]]:
    """Makes a figure with some panels.

    Args:
        rows: rows of panels.
        columns: columns of panels.

    Returns:
        The figure and its panels, left to right then down.
    """
    figure, axes = plt.subplots(
        rows, columns, figsize=(5.2 * columns, 3.9 * rows), dpi=110, squeeze=False
    )
    return figure, list(axes.flat)


def save(figure: Figure, name: str) -> None:
    """Writes a figure to docs/img.

    Args:
        figure: the figure.
        name: the effect, e.g. "gate" for settings_gate.png.
    """
    figure.tight_layout()
    figure.savefig(OUT / f"settings_{name}.png")
    plt.close(figure)


def to_db(x: Floats) -> Floats:
    """Turns levels into dB (1.0 = 0 dB), never lower than -120.

    Args:
        x: levels, 0 or above.

    Returns:
        The same in dB.
    """
    return 20 * np.log10(np.maximum(x, 1e-6))


def to_samples(x: Floats) -> list[int]:
    """Turns -1.0 .. 1.0 into the pedal's 24-bit numbers.

    Args:
        x: the sound.

    Returns:
        The same as Q1.23 integers.
    """
    return [round(float(v) * (FULL_SCALE - 1)) for v in x]


def draw_hum_notch() -> None:
    """The hum notch: how much it takes off each frequency."""
    figure, (ax,) = panels(1, 1)
    figure.set_size_inches(9, 4.2)
    hz = np.arange(30.0, 400.0, 0.05)
    ax.plot(hz, notch_model.chain_response(hz), color=MIDDLE)
    for name, note in (("low E", 82.41), ("low G", 98.0), ("A", 110.0), ("D", 146.83)):
        loss = float(notch_model.chain_response(np.array([note]))[0])
        print(f"hum notch: {name} {note} Hz {loss:.1f} dB")
        ax.plot([note], [loss], "o", color=INPUT, ms=7)
        ax.text(note, loss - 1.2, f"{name} ", ha="right", va="top", color=INPUT)
    ax.set(
        title="Hum notch: cuts at 50, 100 and 150 Hz",
        xlabel="Frequency (Hz)",
        ylabel="Change in level (dB)",
        ylim=(-30, 3),
        xscale="log",
        xlim=(30, 400),
    )
    ax.set_xticks(
        [30, 50, 100, 150, 200, 300, 400], ["30", "50", "100", "150", "200", "300", "400"]
    )
    ax.minorticks_off()
    save(figure, "hum_notch")


def draw_gate() -> None:
    """The noise gate: a note dying away, for three thresholds and three fades."""
    figure, (left, right) = panels(1, 2)
    t = np.arange(int(1.6 * FS)) / FS
    level_in = 0.3 * np.exp(-t / 0.18)
    hiss = np.random.default_rng(2).normal(0, 10 ** (-75 / 20), len(t))
    note = to_samples(level_in * np.sin(2 * np.pi * 110 * t) + hiss)

    def gate_gain(threshold_db: float, fade_ms: float) -> Floats:
        """Returns the gate's gain, 0 .. 1, all through the note."""
        threshold = fx.to_raw("gate_db", str(threshold_db))
        step = fx.to_raw("gate_ms", str(fade_ms))
        gain = noise_gate_model.gate_fixed(note, threshold, step)[2]
        return np.array(gain) / 32768

    left.plot(t, to_db(level_in), color=INPUT, lw=1.5, ls="--", label="the note going in")
    for threshold, colour in ((-60.0, LOW), (-45.0, MIDDLE), (-32.0, HIGH)):
        gain = gate_gain(threshold, default("gate_fade"))
        left.plot(t, to_db(level_in * gain), color=colour, label=f"{threshold:.0f} dBFS")
        shuts_at = t[np.argmax((t > 0.1) & (gain < 1))]
        print(f"gate: threshold {threshold} starts shutting at {shuts_at:.2f} s")
    left.set(
        title="Threshold: when it cuts the note off",
        xlabel="Time (s)",
        ylabel="Level of the note (dBFS)",
        ylim=(-85, 0),
    )
    left.legend(loc="lower left")

    # 228 and not 300: the longest fades only come in big steps (152, 171, 228, 341 ms).
    for fade, colour in ((10.0, LOW), (48.8, MIDDLE), (228.0, HIGH)):
        gain = gate_gain(default("gate_threshold"), fade)
        shut = int(np.argmax((t > 0.1) & (gain < 1)))
        right.plot((t - t[shut]) * 1000, gain, color=colour, label=f"{fade:g} ms")
    right.set(
        title="Fade: how gently it shuts",
        xlabel="Time since it started to shut (ms)",
        ylabel="Gate (1 = open, 0 = shut)",
        xlim=(-50, 300),
    )
    right.legend(loc="upper right")
    save(figure, "gate")


def compressed(level: Floats, threshold: float, ratio: float, makeup: float) -> Floats:
    """The level a steady note comes out of the compressor at.

    Args:
        level: levels going in, dBFS.
        threshold: dBFS.
        ratio: e.g. 4 for 4:1.
        makeup: dB.

    Returns:
        Levels coming out, dBFS.
    """
    over = np.maximum(level - threshold, 0)  # how far above the threshold
    return level - over * (1 - 1 / ratio) + makeup


def draw_compressor() -> None:
    """The compressor: threshold, ratio and make-up as level curves, attack against time."""
    figure, axes = panels(2, 2)
    level = np.linspace(-60, -6, 200)
    threshold, ratio = default("comp_threshold"), default("comp_ratio")
    makeup = default("comp_makeup")
    curves = (
        (
            axes[0],
            "Threshold: where it starts",
            "{:g} dBFS",
            [(-40.0, ratio, makeup), (threshold, ratio, makeup), (-12.0, ratio, makeup)],
            0,
        ),
        (
            axes[1],
            "Ratio: how hard it holds loud notes back",
            "{:g}",
            [(threshold, 2.0, makeup), (threshold, ratio, makeup), (threshold, 20.0, makeup)],
            1,
        ),
        (
            axes[2],
            "Makeup: everything louder",
            "{:g} dB",
            [(threshold, ratio, 0.0), (threshold, ratio, makeup), (threshold, ratio, 12.0)],
            2,
        ),
    )
    for ax, title, label, settings, which in curves:
        ax.plot(level, level, color=INPUT, lw=1.5, ls="--", label="compressor off")
        for setting, colour in zip(settings, (LOW, MIDDLE, HIGH), strict=True):
            ax.plot(
                level, compressed(level, *setting), color=colour, label=label.format(setting[which])
            )
        ax.set(title=title, xlabel="Level in (dBFS)", ylabel="Level out (dBFS)", ylim=(-60, 5))
        ax.legend(loc="lower right")

    # Attack: a quiet note, then a loud one. The gain reduction, bit for bit.
    ax = axes[3]
    t = np.arange(int(0.10 * FS)) / FS - 0.03
    loudness = np.where(t < 0, 0.02, 0.4)
    note = to_samples(loudness * np.sin(2 * np.pi * 440 * t))
    regs = (fx.to_raw("comp_dbfs", str(threshold)), fx.to_raw("comp_ratio", str(ratio)))
    signed_threshold = regs[0] - 0x10000 if regs[0] & 0x8000 else regs[0]
    for shift, colour in ((4, LOW), (6, MIDDLE), (8, HIGH)):
        reduction = compressor_model.comp_fixed(note, signed_threshold, regs[1], 0, shift)[2]
        db = -np.array(reduction) / 1024 * fx.DB_PER_OCTAVE
        ax.plot(t * 1000, db, color=colour, label=f"{fx.comp_attack_to_ms(shift):.2f} ms")
        print(f"compressor: attack shift {shift}: most {db.min():.1f} dB")
    ax.set(
        title="Attack: how fast it reacts to a loud note",
        xlabel="Time since the loud note started (ms)",
        ylabel="Turned down by (dB)",
        xlim=(-5, 40),
    )
    ax.legend(loc="upper right")
    save(figure, "compressor")


def soft_clip(x: Floats) -> Floats:
    """The soft clip's curve: tanh with its fixed drive of 3.

    Args:
        x: samples, -1.0 .. 1.0.

    Returns:
        The clipped samples.
    """
    return np.tanh(3 * x) / np.tanh(3)


def draw_distortion() -> None:
    """Distortion: two cycles of a strong note, clipped hard and soft."""
    figure, (kind_ax, drive_ax, threshold_ax) = panels(1, 3)  # the guide's order
    ms = np.linspace(0, 2 / 220 * 1000, 2000)
    note = 0.3 * np.sin(2 * np.pi * 220 * ms / 1000)  # about a hard strum
    drive, threshold = default("drive_gain"), default("threshold")

    def hard_clip(drive: float, threshold: float) -> Floats:
        """Returns the note driven, held to full scale, then clipped."""
        return np.clip(np.clip(note * drive, -1, 1), -threshold, threshold)

    for ax in (drive_ax, threshold_ax, kind_ax):
        ax.plot(ms, note, color=INPUT, lw=1.5, ls="--", label="the note going in")
        ax.set(xlabel="Time (ms)", ylabel="Level (1 = full scale)", ylim=(-1.3, 1.0))
    # Both clips boost the note first: the hard one by the drive gain, the soft
    # one by its curve's slope at zero (about 3). Dotted: the boosted note, so
    # the graph shows what the clip then cuts off.
    boosted = {"color": INPUT, "lw": 1.5, "ls": ":"}
    soft_boost = 3 / np.tanh(3)
    threshold_ax.plot(ms, note * drive, **boosted, label=f"after the drive (x {drive:g})")
    kind_ax.plot(ms, note * soft_boost, **boosted, label=f"soft clip's boost (x {soft_boost:.0f})")
    for value, colour in ((0.5, LOW), (drive, MIDDLE), (3.9, HIGH)):
        drive_ax.plot(ms, hard_clip(value, threshold), color=colour, label=f"{value:g}")
    for value, colour in ((0.05, LOW), (threshold, MIDDLE), (0.4, HIGH)):
        threshold_ax.plot(ms, hard_clip(drive, value), color=colour, label=f"{value:g}")
    kind_ax.plot(ms, hard_clip(drive, threshold), color=MIDDLE, label="hard clip")
    kind_ax.plot(ms, soft_clip(note), color=HIGH, label="soft clip")
    drive_ax.set_title("Drive gain: how steep the sides are")
    threshold_ax.set_title("Threshold: where it goes flat")
    kind_ax.set_title("Hard or soft clip: corners or curves")
    for ax in (drive_ax, threshold_ax, kind_ax):
        ax.legend(loc="lower left", ncols=2)
    save(figure, "distortion")


def draw_tremolo() -> None:
    """Tremolo: the volume over one second."""
    figure, (depth_ax, rate_ax) = panels(1, 2)
    t = np.linspace(0, 1, 2000)

    def volume(depth: float, rate: float) -> Floats:
        """Returns the volume, 0 .. 1, as tremolo_stage works it out."""
        return 1 - depth * (1 + np.sin(2 * np.pi * rate * t)) / 2

    for depth, colour in ((0.2, LOW), (default("tremolo_depth"), MIDDLE), (1.0, HIGH)):
        depth_ax.plot(t, volume(depth, default("tremolo_rate")), color=colour, label=f"{depth:g}")
        if depth < 1:
            print(f"tremolo: depth {depth}: dips by {20 * np.log10(1 - depth):.1f} dB")
    for rate, colour in ((2.0, LOW), (default("tremolo_rate"), MIDDLE)):
        rate_ax.plot(t, volume(default("tremolo_depth"), rate), color=colour, label=f"{rate:g} Hz")
    depth_ax.set_title("Depth: how far the volume dips")
    rate_ax.set_title("Rate: how often it dips")
    for ax in (depth_ax, rate_ax):
        ax.set(xlabel="Time (s)", ylabel="Volume (1 = full)", ylim=(-0.05, 1.3))
        ax.legend(loc="upper right", ncols=3)
    save(figure, "tremolo")


def draw_mod_delay() -> None:
    """Chorus / flanger: where the sweep is, how long it takes, and the repeated copies."""
    figure, (base_ax, depth_ax, rate_ax, feedback_ax) = panels(2, 2)  # the guide's order
    rate, base, depth = default("mod_rate"), default("mod_base"), default("mod_depth")

    def sweep_bar(ax: Axes, row: int, base: float, depth: float, colour: str, name: str) -> None:
        """Draws the range of delays swept through as a bar, with a dot at its base."""
        ax.barh(row, depth, left=base, height=0.22, color=colour)
        ax.plot([base], [row], "o", ms=11, color=INPUT)
        ax.text(base, row + 0.2, name, color=INK, va="bottom")
        swept = f"sweeps {base:g} to {base + depth:g} ms and back"
        ax.text(base, row - 0.17, swept, color=MUTED, va="top")

    sweep_bar(base_ax, 1, base, depth, LOW, f"Flanger: base {base:g} ms")
    sweep_bar(base_ax, 0, 15.0, depth, HIGH, "Chorus: base 15 ms")
    base_ax.set_title("Base (orange dot): where the sweep starts")
    base_ax.set(xlim=(-0.8, 30), ylim=(-0.6, 1.6))

    for row, value, colour in ((2, 1.0, LOW), (1, depth, MIDDLE), (0, 10.0, HIGH)):
        sweep_bar(depth_ax, row, base, value, colour, f"Depth {value:g} ms")
    depth_ax.set_title("Depth (length of the bar): how far it sweeps")
    depth_ax.set(xlim=(-0.4, 15), ylim=(-0.6, 2.6))
    for ax in (base_ax, depth_ax):
        ax.set_xlabel("How late the copy is (ms)")

    # One block is one whole sweep, out and back.
    shown = 8.0  # seconds
    for row, value, colour in ((1, rate, LOW), (0, 0.8, HIGH)):
        takes = 1 / value
        starts = np.arange(0, shown, takes)
        widths = np.minimum(takes, shown - starts) - 0.08  # the gap shows where one ends
        rate_ax.barh(row, widths, left=starts, height=0.22, color=colour)
        name = f"Rate {value:g} Hz: each sweep takes {takes:g} s"
        rate_ax.text(0, row + 0.2, name, color=INK, va="bottom")
    rate_ax.set_title("Rate: each block is one sweep, out and back")
    rate_ax.set(xlabel="Time (s)", xlim=(-0.2, shown + 0.1), ylim=(-0.6, 1.6))

    # The copy, then the copy of the copy, ... each feedback times the last.
    copies = np.arange(1, 13)
    for row, value, colour, words in (
        (2, 0.0, LOW, "one copy"),
        (1, default("mod_feedback"), MIDDLE, "each copy half the last"),
        (0, 0.9, HIGH, "many copies, so it rings"),
    ):
        size = value ** (copies - 1.0)  # 0 ** 0 = 1: with no feedback, just the first
        feedback_ax.bar(copies, size * 0.55, bottom=row, width=0.6, color=colour)
        feedback_ax.text(12.4, row + 0.68, f"Feedback {value:g}: {words}", ha="right", color=INK)
    feedback_ax.set_title("Feedback: how many copies you hear")
    feedback_ax.set(xlabel="Copy number (the height is how loud)", ylim=(-0.05, 2.95))
    feedback_ax.set_xticks(copies)
    for ax in (base_ax, depth_ax, rate_ax, feedback_ax):
        ax.set_yticks([])
    save(figure, "chorus_flanger")


def draw_delay() -> None:
    """Delay: one short note and its echoes."""
    figure, (time_ax, feedback_ax, mix_ax) = panels(1, 3)
    time, feedback, mix = default("delay_time"), default("delay_feedback"), default("delay_mix")

    def echoes(ax: Axes, row: int, label: str, colour: str, setting: tuple) -> None:
        """Draws one setting's note and echoes as bars; row 0, 1, 2 sit side by side."""
        time, feedback, mix = setting
        last = int(2000 // time)
        at = np.arange(last + 1) * time + (row - 1) * 18
        height = [1 - mix] + [mix * feedback ** (k - 1) for k in range(1, last + 1)]
        ax.bar(at, height, width=15, color=colour, label=label)

    colours = (LOW, MIDDLE, HIGH)
    for value, colour in ((350.0, LOW), (500.0, HIGH)):  # row 1: exactly at their times
        echoes(time_ax, 1, f"{value:g} ms", colour, (value, feedback, mix))
    for row, value in enumerate((0.2, feedback, 0.8)):
        echoes(feedback_ax, row, f"{value:g}", colours[row], (time, value, mix))
        needed = np.log(0.001) / np.log(value)
        seconds = needed * time / 1000
        print(f"delay: feedback {value}: 60 dB down after {needed:.1f} echoes, {seconds:.1f} s")
    for row, value in enumerate((0.2, mix, 0.8)):
        echoes(mix_ax, row, f"{value:g}", colours[row], (time, feedback, value))
    time_ax.set_title("Time: the gap between echoes")
    feedback_ax.set_title("Feedback: how slowly they fade")
    mix_ax.set_title("Mix: note (at 0) against echoes")
    for ax in (time_ax, feedback_ax, mix_ax):
        ax.set(xlabel="Time since the note (ms)", ylabel="Level", ylim=(0, 1), xlim=(-60, 1550))
        ax.legend(loc="upper right", ncols=3)
    save(figure, "delay")


def draw_reverb() -> None:
    """Reverb: how the tail dies away after one click."""
    figure, (feedback_ax, damp_ax) = panels(1, 2)
    click = np.zeros(8 * FS)
    click[0] = 1.0
    treble = signal.butter(4, 4000, "highpass", fs=FS, output="sos")
    t = np.arange(len(click)) / FS

    def tail(feedback: float, damp: float) -> Floats:
        """Returns the reverb alone after a click (the model takes 0 .. 1 for both)."""
        return reverb_model.reverb(click, (feedback - 0.7) / 0.28, damp / 0.4, mix=1.0)

    def left_to_come(x: Floats) -> Floats:
        """Returns the sound still to come at each moment, in dB: a smooth decay curve."""
        energy = np.cumsum(x[::-1] ** 2)[::-1]
        return 10 * np.log10(energy / energy[0] + 1e-12)

    feedback, damp = default("reverb_feedback"), default("reverb_damp")
    for value, colour in ((0.7, LOW), (feedback, MIDDLE), (0.98, HIGH)):
        sound = tail(value, damp)
        feedback_ax.plot(t, left_to_come(sound), color=colour, label=f"{value:g}")
        print(f"reverb: feedback {value}: {reverb_model.rt60(sound):.2f} s to fall 60 dB")
    for value, colour in ((0.0, HIGH), (damp, MIDDLE), (0.4, LOW)):
        sound = signal.sosfilt(treble, tail(feedback, value))
        damp_ax.plot(t, left_to_come(sound), color=colour, label=f"{value:g}")
        print(f"reverb: damp {value}: treble {reverb_model.rt60(sound):.2f} s to fall 60 dB")
    feedback_ax.set_title("Feedback: how long the tail lasts")
    damp_ax.set_title("Damp: how fast the treble (above 4 kHz) goes")
    for ax, end in ((feedback_ax, 4), (damp_ax, 2)):
        ax.set(xlabel="Time (s)", ylabel="Tail left (dB)", ylim=(-60, 2), xlim=(0, end))
        ax.legend(loc="upper right", ncols=3)
    save(figure, "reverb")


def main() -> None:
    """Draws every picture."""
    draw_hum_notch()
    draw_gate()
    draw_compressor()
    draw_distortion()
    draw_tremolo()
    draw_mod_delay()
    draw_delay()
    draw_reverb()
    print(f"wrote settings_*.png in {OUT}")


if __name__ == "__main__":
    main()
