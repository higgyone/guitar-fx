r"""Measures the compressor's static curve on the board, over the USB audio loopback.

Plays steady 220 Hz tones, quietest first (-48 .. -1 dBFS peak, 2 dB
apart), out of the USB audio adapter into the board, records the board's
output on the adapter's mic input (the loopback record_effects.py uses:
adapter out -> preamp / Pmod I2S2 in, Pmod I2S2 out -> adapter mic in),
and does it twice: compressor off (PC control, every effect off), then on.
Everything outside the compressor (adapter, preamp, ADC, out_gain, DAC) is
the same both times, so on / off at each level is the compressor's gain
alone. During the "on" pass it also reads the gain-reduction meter (0x19)
once per tone.

What the board's compressor sees is not the level played: the preamp and
ADC add an unknown gain (on the Vivado PC's loopback, 2026-12-17: the
compressor saw 12.7 dB less than was played). That offset is found from
where the knee lands: first by fitting the measured gains to the ideal hard
knee, then corrected for the envelope's sag (a peak follower on a sine sits
a little under the true peak, so comp_fixed's knee is a little to the
right of the ideal one), so the board is compared with comp_fixed fairly.
For more of the curve above the knee, lower the threshold (--threshold).
Then it plots, in the compressor's own dBFS:
    - the measured curve (output against input), the ideal hard knee, and
      model/compressor_model.py's comp_fixed (bit-exact to the hardware) on
      the same tones;
    - the gain reduction three ways: measured (make-up minus the gain),
      the board's meter, and comp_fixed's.

Usage (repo root):
    .venv\Scripts\python model\comp_curve.py
    .venv\Scripts\python model\comp_curve.py --threshold -30 --ratio 8 --makeup 3
    add --port COM15 to pick the Arty's COM port by hand
    .venv\Scripts\python -m sounddevice      (find the --play / --rec numbers)

Output: sim/out/compressor/board_curve.png (gitignored). The board's
settings, control and out_gain are put back at the end, even after an error.

Plumbing, not DSP: written by Claude (the user asked). The compressor maths
is the user's model's (comp_fixed).
"""

import argparse
import sys
import time
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
import sounddevice as sd
from numpy.typing import NDArray

import compressor_model as cm
import fx

FS = 48000
TONE_HZ = 220.0  # the model's static-curve tone
LEVELS_DB = np.arange(-48.0, -0.9, 2.0)  # played peak levels, quietest first, up to -1 dBFS
TONE_S = 1.0  # each tone this long
LEAD_S = 0.5  # silence before the first tone
TAIL_S = 0.5  # silence after the last, so the recording holds the latency
LATENCY_S = 0.255  # adapter out -> board -> adapter in, measured ~252..262 ms
WINDOW = (0.55, 0.90)  # the part of each tone measured (settled, latency-tolerant)
METER_AT = 0.75  # read the meter this far into each tone (as the board hears it)
OUT_GAIN = "1.0"  # lifts the recording well above the noise (reset value 1/32)
OFFSETS_DB = np.arange(-40.0, 40.01, 0.05)  # played -> compressor level offsets tried
OUT = Path(__file__).resolve().parent.parent / "sim" / "out" / "compressor"


def tones() -> NDArray[np.float32]:
    """The test signal: LEAD_S silence, a tone per LEVELS_DB, TAIL_S silence.

    Returns:
        numpy.ndarray of float32: mono, -1.0 .. +1.0.
    """
    t = np.arange(int(TONE_S * FS)) / FS
    tone = np.sin(2 * np.pi * TONE_HZ * t)
    # 5 ms fade in / out on each, so a level step doesn't click
    fade = int(0.005 * FS)
    tone[:fade] *= np.linspace(0, 1, fade)
    tone[-fade:] *= np.linspace(1, 0, fade)
    parts = [np.zeros(int(LEAD_S * FS))]
    parts += [10 ** (db / 20) * tone for db in LEVELS_DB]
    parts.append(np.zeros(int(TAIL_S * FS)))
    return np.concatenate(parts).astype(np.float32)


def tone_amplitudes(x: NDArray, offset_s: float) -> NDArray[np.float64]:
    """The 220 Hz amplitude (peak) of each tone in x, over WINDOW of each.

    Correlates with a sine and a cosine at TONE_HZ (one frequency of a
    DFT), so hiss and hum at other frequencies mostly cancel: steadier than
    the peak of the noisy recording, at the quiet end.

    Args:
        x: the recording (or a model output), mono.
        offset_s: where the first tone starts in x, in seconds.

    Returns:
        numpy.ndarray of float64: one amplitude per LEVELS_DB, full scale = 1.0.
    """
    amps = []
    for k in range(len(LEVELS_DB)):
        start = offset_s + k * TONE_S
        a = int((start + WINDOW[0] * TONE_S) * FS)
        b = int((start + WINDOW[1] * TONE_S) * FS)
        t = np.arange(a, b) / FS
        seg = np.asarray(x[a:b], dtype=np.float64)
        c = np.mean(seg * np.exp(-2j * np.pi * TONE_HZ * t))
        amps.append(2 * abs(c))
    return np.array(amps)


def ideal_gain(level_db: NDArray, threshold_db: float, ratio: float, makeup_db: float) -> NDArray:
    """The hard-knee gain (dB) at each input level: make-up, less the reduction above T.

    Args:
        level_db: input levels, dBFS (the compressor's own).
        threshold_db: threshold, dBFS.
        ratio: ratio (4.0 = 4:1).
        makeup_db: make-up gain, dB.

    Returns:
        The gain in dB per level.
    """
    return makeup_db - np.maximum(level_db - threshold_db, 0.0) * (1 - 1 / ratio)


def fit_offset(gain_db: NDArray, threshold_db: float, ratio: float, makeup_db: float) -> float:
    """The played -> compressor level offset that best fits the measured gains.

    Tries every offset in OFFSETS_DB; least squares against ideal_gain.
    Only the knee's position depends on it, so it needs tones on both
    sides of the threshold (a warning is printed if not).

    Args:
        gain_db: measured gain per tone, dB.
        threshold_db: threshold, dBFS.
        ratio: ratio.
        makeup_db: make-up, dB.

    Returns:
        The offset in dB: compressor level = played level + offset.
    """
    errors = [
        np.sum((gain_db - ideal_gain(LEVELS_DB + g, threshold_db, ratio, makeup_db)) ** 2)
        for g in OFFSETS_DB
    ]
    return float(OFFSETS_DB[int(np.argmin(errors))])


def model_run(
    offset_db: float, regs: tuple[int, int, int], attack_shift: int
) -> tuple[NDArray, NDArray]:
    """comp_fixed on the same tones, at the levels the board's compressor saw.

    Args:
        offset_db: from fit_offset.
        regs: (threshold, slope, makeup) register values, signed threshold.
        attack_shift: the board's attack register, 4 .. 8. It matters even on
            a steady tone: a slower attack lets the envelope sit lower.

    Returns:
        (gain in dB per tone, gain reduction in dB per tone at METER_AT).
    """
    x = tones().astype(np.float64) * 10 ** (offset_db / 20)
    q = [int(round(v * 2**23)) for v in np.clip(x, -1.0, 1.0 - 2**-23)]
    y, _env, red = cm.comp_fixed(q, *regs, attack_shift)
    gain_db = 20 * np.log10(
        tone_amplitudes(np.array(y), LEAD_S) / tone_amplitudes(x * 2**23, LEAD_S)
    )
    at = [int((LEAD_S + (k + METER_AT) * TONE_S) * FS) for k in range(len(LEVELS_DB))]
    red_db = np.array([red[i] / fx.COMP_UNIT * fx.DB_PER_OCTAVE for i in at])
    return gain_db, red_db


def main() -> None:
    """Measures off and on, fits the offset, plots, and puts the board back."""
    ap = argparse.ArgumentParser(description="Measure the compressor's static curve on the board.")
    ap.add_argument("--port", help="the Arty's COM port (default: found by its USB IDs)")
    defaults = fx.DEFAULTS  # the board's power-on settings
    # WDM-KS: no Windows mixer or level changes in the way. Numbers differ per PC.
    ap.add_argument("--play", type=int, default=19, help="output device (adapter out, WDM-KS)")
    ap.add_argument("--rec", type=int, default=20, help="input device (adapter mic, WDM-KS)")
    ap.add_argument(
        "--threshold", default=defaults["comp_threshold"], help="dBFS (default: power-on value)"
    )
    ap.add_argument(
        "--ratio", default=defaults["comp_ratio"], help="e.g. 4 for 4:1 (default: power-on value)"
    )
    ap.add_argument(
        "--makeup", default=defaults["comp_makeup"], help="dB (default: power-on value)"
    )
    args = ap.parse_args()

    port = fx.open_port(args.port)
    if fx.read_reg(port, fx.REGISTERS["version"].addr) < 8:
        sys.exit(
            "the board has no compressor attack setting (version below 8): flash the new bitstream"
        )
    names = ["control", "out_gain", "comp_threshold", "comp_ratio", "comp_makeup"]
    saved = {n: fx.read_reg(port, fx.REGISTERS[n].addr) for n in names}

    def write(name: str, text: str) -> int:
        """Convert and write one setting; return its raw value."""
        reg = fx.REGISTERS[name]
        raw = fx.to_raw(reg.fmt, text)
        fx.write_reg(port, reg.addr, raw)
        return raw

    play = tones()
    try:
        write("out_gain", OUT_GAIN)
        t_raw = write("comp_threshold", args.threshold)
        s_raw = write("comp_ratio", args.ratio)
        m_raw = write("comp_makeup", args.makeup)
        # The settings as the board holds them (rounded), for the fit and the model.
        threshold_db = fx.comp_threshold_to_dbfs(t_raw)
        ratio = fx.comp_slope_to_ratio(s_raw)
        makeup_db = fx.comp_makeup_to_db(m_raw)
        regs = (t_raw - 0x10000 if t_raw & 0x8000 else t_raw, s_raw, m_raw)
        # The attack is left as it is; the model is given the same one.
        attack_shift = fx.read_reg(port, fx.REGISTERS["comp_attack"].addr)

        amps = {}
        meter = []
        for name, control in (("off", 0x80), ("on", 0x280)):  # PC control; + compressor
            fx.write_reg(port, fx.REGISTERS["control"].addr, control)
            rec = sd.playrec(play, FS, channels=1, device=(args.rec, args.play), dtype="float32")
            t0 = time.monotonic()
            if name == "on":
                for k in range(len(LEVELS_DB)):  # the meter, mid-tone, as the board hears it
                    due = t0 + LATENCY_S + LEAD_S + (k + METER_AT) * TONE_S
                    time.sleep(max(0.0, due - time.monotonic()))
                    raw = fx.read_reg(port, fx.REGISTERS["comp_reduction"].addr)
                    meter.append(fx.comp_reduction_to_db(raw))
            sd.wait()
            x = rec[:, 0]
            peak = float(np.max(np.abs(x)))
            if peak > 0.95:
                print(f"WARNING: the {name} recording peaks at {peak:.2f}: clipped?")
            amps[name] = tone_amplitudes(x, LATENCY_S + LEAD_S)
    finally:  # put the board back, even after an error or Ctrl+C
        for n in reversed(names):  # control last, so effects come back with their settings
            fx.write_reg(port, fx.REGISTERS[n].addr, saved[n])
        port.close()

    gain_db = 20 * np.log10(amps["on"] / amps["off"])
    offset = fit_offset(gain_db, threshold_db, ratio, makeup_db)
    level = LEVELS_DB + offset  # what the compressor saw, its own dBFS
    if not (level.min() < threshold_db < level.max()):
        print("WARNING: every tone is on one side of the threshold: the offset fit is a guess")
    # The board follows comp_fixed, not the ideal: its reduction above the
    # knee is the ideal's at a level `sag` dB lower. The ideal fit put that
    # sag into the offset; take it back out, then run the model again.
    model_gain, model_red = model_run(offset, regs, attack_shift)
    slope_set = 1 - 1 / ratio
    over = (LEVELS_DB + offset > threshold_db + 1) & (slope_set > 0)
    if np.any(over):
        ideal_red = makeup_db - ideal_gain(LEVELS_DB + offset, threshold_db, ratio, makeup_db)
        sag = float(np.mean((ideal_red[over] - model_red[over]) / slope_set))
        offset += sag
        model_gain, model_red = model_run(offset, regs, attack_shift)
        print(f"envelope sag: {sag:.2f} dB (offset corrected by it)")
    level = LEVELS_DB + offset  # again, corrected
    measured_red = makeup_db - gain_db
    ideal = ideal_gain(level, threshold_db, ratio, makeup_db)

    # Ratio from the slope above the knee: gain falls (1 - 1/R) dB per dB in.
    above = level > threshold_db + 1
    if np.count_nonzero(above) >= 3:
        slope = -np.polyfit(level[above], gain_db[above], 1)[0]
        ratio_text = f"{1 / (1 - slope):.2f}:1" if slope < 1 else "inf"
    else:
        ratio_text = "? (too few tones above the threshold)"
    below = level < threshold_db - 3
    makeup_text = f"{np.mean(gain_db[below]):.2f} dB" if np.any(below) else "?"

    print(f"settings: {threshold_db:.1f} dBFS, ratio {ratio:.2f}, make-up {makeup_db:.2f} dB")
    print(f"attack: {fx.from_raw('comp_ms', attack_shift)}")
    print(f"offset: the compressor sees the played level {offset:+.1f} dB")
    print(f"measured: make-up {makeup_text} (below the knee), ratio {ratio_text} (above it)")
    print(f"gain vs ideal: worst {np.max(np.abs(gain_db - ideal)):.2f} dB")
    print(f"gain vs comp_fixed: worst {np.max(np.abs(gain_db - model_gain)):.2f} dB")
    worst_meter = np.max(np.abs(np.array(meter) - measured_red))
    print(f"meter vs measured reduction: worst {worst_meter:.2f} dB")
    print(" played  comp in   gain  ideal  model | reduction: measured  meter  model")
    for k in range(len(LEVELS_DB)):
        print(
            f"{LEVELS_DB[k]:7.1f} {level[k]:8.1f} {gain_db[k]:6.2f} {ideal[k]:6.2f} "
            f"{model_gain[k]:6.2f} |            {measured_red[k]:6.2f} {meter[k]:6.2f} "
            f"{model_red[k]:6.2f}"
        )

    OUT.mkdir(parents=True, exist_ok=True)
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(12, 5.5))
    ax1.plot(level, level, ":", color="0.6", label="no compression")
    ax1.plot(level, level + ideal, "--", label="ideal hard knee")
    ax1.plot(level, level + model_gain, "-", label="comp_fixed (model)")
    ax1.plot(level, level + gain_db, "o", label="board (measured)")
    ax1.axvline(threshold_db, color="r", ls="--", lw=0.8, label="threshold")
    ax1.set_xlabel("compressor input, dBFS (peak)")
    ax1.set_ylabel("compressor output, dBFS (peak)")
    ax1.set_title(f"static curve: {threshold_db:.0f} dBFS, {ratio:.1f}:1, +{makeup_db:.1f} dB")
    ax1.grid(alpha=0.4)
    ax1.legend()
    ax2.plot(level, makeup_db - ideal, "--", label="ideal")
    ax2.plot(level, model_red, "-", label="comp_fixed (model)")
    ax2.plot(level, measured_red, "o", label="board: make-up - gain")
    ax2.plot(level, meter, "x", ms=8, label="board: meter (0x19)")
    ax2.axvline(threshold_db, color="r", ls="--", lw=0.8)
    ax2.set_xlabel("compressor input, dBFS (peak)")
    ax2.set_ylabel("gain reduction, dB")
    ax2.set_title("gain reduction")
    ax2.grid(alpha=0.4)
    ax2.legend()
    fig.tight_layout()
    fig.savefig(OUT / "board_curve.png", dpi=100)
    print(f"wrote {OUT / 'board_curve.png'}")


if __name__ == "__main__":
    main()
