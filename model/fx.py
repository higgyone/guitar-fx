r"""Controls the guitar-fx pedal from the PC over the Arty's USB-UART.

Protocol (docs/uart.md section 5): every command is 3 bytes,
    write: [ register ]        [ value high ] [ value low ]  -> reply ACK
    read:  [ 0x80 | register ] [ 0x00 ]       [ 0x00 ]       -> reply ACK, high, low
    NAK  = unknown register, or a write to a read-only one: don't resend
    CAN  = the command arrived broken: resend
    no reply within the timeout: resend (the command or its reply was lost)

Usage (repo root):
    .venv\Scripts\python model\fx.py write out_gain 0.5
    .venv\Scripts\python model\fx.py write tremolo_rate 6.5
    .venv\Scripts\python model\fx.py write delay_time 300
    .venv\Scripts\python model\fx.py write control 0x90   (PC control, delay on)
    .venv\Scripts\python model\fx.py write mod_base 15
    .venv\Scripts\python model\fx.py write control 0xA0   (PC control, mod delay on)
    .venv\Scripts\python model\fx.py write reverb_feedback 0.9
    .venv\Scripts\python model\fx.py write control 0xC0   (PC control, reverb on)
    .venv\Scripts\python model\fx.py write gate_threshold -55
    .venv\Scripts\python model\fx.py write control 0x180  (PC control, noise gate on)
    .venv\Scripts\python model\fx.py write comp_threshold -30
    .venv\Scripts\python model\fx.py write comp_ratio 6
    .venv\Scripts\python model\fx.py write comp_attack 1.3
    .venv\Scripts\python model\fx.py write tone_cutoff 1500
    .venv\Scripts\python model\fx.py write control 0x88   (PC control, tone filter on)
    .venv\Scripts\python model\fx.py write control 0x280  (PC control, compressor on)
    .venv\Scripts\python model\fx.py write control 0x480  (PC control, hum notch on)
    .venv\Scripts\python model\fx.py read comp_reduction   (the gain reduction now, dB)
    .venv\Scripts\python model\fx.py read out_gain
    .venv\Scripts\python model\fx.py status
    the Arty's COM port is found by its USB IDs; --port COM5 picks one by
    hand, --fake tests without a board

Steps 1..3 (conversions, send_command, write_reg / read_reg) user-written;
step 4 (command line) and fake_fpga.py by Claude. Stage 2 (tremolo
registers): conversions user-written, the rest by Claude. Stage 3 (delay
registers) and stage 4 (mod delay registers): the same split. Stage 5
(reverb registers): all by Claude (the user asked). Stage 6 (noise gate
registers): conversions user-written, the rest by Claude. Stage 7
(compressor registers), stage 8 (compressor attack), stage 9 (hum notch
bits) and stage 10 (tone cutoff): all by Claude (the user asked). No arguments: self-test.
"""

import argparse
import math
import sys
from dataclasses import dataclass
from typing import Protocol

# --- Protocol constants ------------------------------------------------------

ACK = 0x06  # done
NAK = 0x15  # unknown register / read-only: don't resend
CAN = 0x18  # command broken: resend
READ_FLAG = 0x80  # byte 1 bit 7: this command is a read

FAST_BAUD = 921600  # bits a second, from version 12
SLOW_BAUD = 115200  # version 11 and before
BAUDS = (FAST_BAUD, SLOW_BAUD)  # open_port tries them in this order
REPLY_TIMEOUT_S = 0.1  # wait this long for a reply before resending
TRIES = 3  # attempts per command
SAMPLE_RATE = 48000  # Hz: the LFO phase steps and the delay times are worked out for this
DELAY_MAX = 0x7FFF  # samples: the longest delay (15 bits, about 682.6 ms)
MOD_FRAC = 32  # mod delay base / depth are UQ11.5: samples x 2**5
REVERB_FEEDBACK_MAX = 0.98  # reverb_stage clamps the comb feedback here (1.0 never fades)
REVERB_DAMP_MAX = 0.4  # reverb_stage clamps the damping here (Freeverb's damp x 0.4)
GATE_THRESHOLD_SHIFT = 2  # noise_gate opens at register << 2 (2**23 = full scale)
GATE_ONE = 2**15  # the gate's gain g at 1.0 (Q.15): the fade step takes g from here to 0
DB_PER_OCTAVE = 20 * math.log10(2)  # 6.0206 dB: the compressor works in log2 units (octaves)
COMP_UNIT = 1024  # the compressor's log2 values are log2 x 1024
COMP_MAKEUP_MAX = 0xFFF  # make-up is 12 bits (+24.07 dB); ctrl_regs clamps above
COMP_SLOPE_ONE = 2**16  # the compressor's slope is Q0.16: 1 - 1/ratio, x 65536
COMP_ATTACK_MIN = 4  # fastest attack shift: 2**4 samples, 0.33 ms; ctrl_regs clamps below
COMP_ATTACK_MAX = 8  # slowest attack shift: 2**8 samples, 5.3 ms; ctrl_regs clamps above
TONE_LOWEST_HZ = 500  # row 0 of tone_stage's table of cutoffs
TONE_HIGHEST_HZ = 8000  # its last row
TONE_LAST_ROW = 63  # ctrl_regs clamps above
# Sample capture, for the spectrum (docs/uart.md section 5, v10). A
# board older than version 10 answers NAK. Not in REGISTERS: these aren't
# settings.
CAPTURE_REG = 0x1B  # write 1: capture a block now; read: bit 0 = the block is ready
SAMPLES_REG = 0x1C  # read, with a chunk number as the value: that chunk's samples
CAPTURE_SAMPLES = 4096  # samples in a block
CHUNK_SAMPLES = 256  # samples in one reply: 513 bytes, 5.6 ms at 921600 baud (45 at 115200)
EXPECTED_VERSION = 12  # ctrl_regs version (register 0x7F) this map is for: bump together

# --- Register map (docs/uart.md, ctrl_regs) ---------------------------------
# name: Register(register number, format, read_only).
# Formats: "bits", "q3_13", "q0_16", "q1_15", "rate", "delay", "feedback", "mod_ms",
# "reverb_fb", "reverb_damp", "gate_db", "gate_ms", "comp_dbfs", "comp_ratio",
# "comp_makeup", "comp_red", "comp_ms", "raw".


@dataclass(frozen=True)
class Register:
    """One ctrl_regs register: where it is, how to convert it, and whether it can be written.

    Attributes:
        addr: the register number on the board (docs/uart.md), e.g. 0x06.
        fmt: the format name for to_raw / from_raw, e.g. "delay" or "q1_15".
        read_only: True for registers the board only reports (live, version);
            fx.py and the web app refuse writes to them before sending.
    """

    addr: int
    fmt: str
    read_only: bool = False


REGISTERS = {
    # control: bit 0 distortion, 1 soft, 2 tremolo, 3 tone, 4 delay, 5 mod delay,
    # 6 reverb, 7 PC, 8 noise gate, 9 compressor, 10 hum notch
    "control": Register(0x00, "bits"),
    "out_gain": Register(0x01, "q3_13"),
    "drive_gain": Register(0x02, "q3_13"),
    "threshold": Register(0x03, "q0_16"),
    "tremolo_depth": Register(0x04, "q1_15"),  # 0.0 .. 1.0
    "tremolo_rate": Register(0x05, "rate"),  # Hz; register = phase step / 256
    "delay_time": Register(0x06, "delay"),  # ms; register = samples, 1 .. 0x7FFF
    "delay_feedback": Register(0x07, "feedback"),  # 0.0 .. below 1.0 (Q1.15)
    "delay_mix": Register(0x08, "q1_15"),  # 0.0 dry .. 1.0 echo only: the depth's format
    "mod_rate": Register(0x09, "rate"),  # Hz: the tremolo rate's format
    "mod_base": Register(0x0A, "mod_ms"),  # ms; register = samples x 32 (UQ11.5)
    "mod_depth": Register(0x0B, "mod_ms"),  # ms; the sweep above the base, same format
    "mod_feedback": Register(0x0C, "feedback"),  # 0.0 .. below 1.0: the delay feedback's format
    "mod_mix": Register(0x0D, "q1_15"),  # 0.0 dry .. 1.0 wet only
    "live": Register(0x10, "bits", read_only=True),  # what is really running (switches or PC)
    "reverb_feedback": Register(0x11, "reverb_fb"),  # 0.0 .. 0.98 (room size; Q1.15)
    "reverb_damp": Register(0x12, "reverb_damp"),  # 0.0 .. 0.4 (darker tail; Q1.15)
    "reverb_mix": Register(0x13, "q1_15"),  # 0.0 dry .. 1.0 reverb only
    "gate_threshold": Register(0x14, "gate_db"),  # dBFS it opens at; register = open level / 4
    "gate_fade": Register(0x15, "gate_ms"),  # ms from 1.0 to 0 once shut; register = g step
    "comp_threshold": Register(0x16, "comp_dbfs"),  # dBFS; register = log2 x 1024, signed
    "comp_ratio": Register(0x17, "comp_ratio"),  # 4.0 = 4:1; register = (1 - 1/ratio) x 65536
    "comp_makeup": Register(0x18, "comp_makeup"),  # dB added after; register = log2 x 1024
    "comp_reduction": Register(0x19, "comp_red", read_only=True),  # dB taken off now: the meter
    "comp_attack": Register(0x1A, "comp_ms"),  # ms; register = shift n, 4 .. 8: 2**n samples
    "tone_cutoff": Register(0x1D, "tone_hz"),  # Hz; register = a row of the table, 0 .. 63
    "version": Register(0x7F, "raw", read_only=True),  # ctrl_regs version, fixed in the bitstream
}

# The live register (0x10, read only), bit by bit: name -> bit number.
# "_on" bits say what is really running, after the switches / PC choice;
# "sw" bits are the board's switches. Used by show_status and the web app.
# sw3 is bit 8: added after bits 0..7 were taken.
LIVE_BITS = {
    "distortion_on": 0,
    "soft_clip": 1,  # 1 = soft clip, 0 = hard clip
    "tremolo_on": 2,
    "tone_on": 3,
    "sw0": 4,
    "sw1": 5,
    "sw2": 6,
    "pc_control": 7,  # 1 = the PC decides, 0 = the switches decide
    "sw3": 8,
    "delay_on": 9,
    "mod_delay_on": 10,
    "reverb_on": 11,
    "gate_on": 12,
    "compressor_on": 13,
    "hum_notch_on": 14,
}

# The control register (0x00, written by the PC), bit by bit: name -> bit
# number. What the PC asks for; the board only follows it while pc_control
# is 1. Not the live layout (delay is bit 4 here, bit 9 there).
# delay, mod_delay, reverb, gate, compressor and hum_notch have no board
# switch, so they only run under PC control. gate is bit 8: added after bits 0..7 were taken.
# Used by the web app (PUT /api/control/{bit}).
CONTROL_BITS = {
    "distortion": 0,
    "soft_clip": 1,  # 1 = soft clip, 0 = hard clip
    "tremolo": 2,
    "tone": 3,
    "delay": 4,  # PC only: no switch
    "mod_delay": 5,  # PC only: no switch
    "reverb": 6,  # PC only: no switch
    "pc_control": 7,  # 1 = the PC decides, 0 = the board's switches decide
    "gate": 8,  # PC only: no switch
    "compressor": 9,  # PC only: no switch
    "hum_notch": 10,  # PC only: no switch; no settings either
}

# The settings, in signal order (gate, compressor, gain, tremolo, tone, mod
# delay, delay, reverb): the order fx.py status and the web page show them in. A
# list, not a tuple: a test compares it with == to a list.
SETTINGS = [
    "gate_threshold",
    "gate_fade",
    "comp_threshold",
    "comp_ratio",
    "comp_makeup",
    "comp_attack",
    "out_gain",
    "drive_gain",
    "threshold",
    "tremolo_depth",
    "tremolo_rate",
    "tone_cutoff",
    "mod_rate",
    "mod_base",
    "mod_depth",
    "mod_feedback",
    "mod_mix",
    "delay_time",
    "delay_feedback",
    "delay_mix",
    "reverb_feedback",
    "reverb_damp",
    "reverb_mix",
]

# What every setting is at power-up, in its unit as to_raw takes it: top's
# generics (rtl/top.vhd), so change both together (a web app test compares
# them). out_gain first: writing them in this order goes quiet before
# anything else changes. Used by the web app's "Default".
DEFAULTS = {
    "out_gain": "0.03125",  # 1/32: quiet
    "gate_threshold": "-60.0",
    "gate_fade": "48.8",
    "comp_threshold": "-24.5",
    "comp_ratio": "4.1",
    "comp_makeup": "6.9",
    "comp_attack": "1.33",
    "drive_gain": "2.0",
    "threshold": "0.125",
    "tremolo_depth": "0.5",
    "tremolo_rate": "5.0",
    "tone_cutoff": "3038",  # row 41
    "mod_rate": "0.25",
    "mod_base": "1.0",
    "mod_depth": "5.0",
    "mod_feedback": "0.5",
    "mod_mix": "0.5",
    "delay_time": "250.0",
    "delay_feedback": "0.5",
    "delay_mix": "0.5",
    "reverb_feedback": "0.84",
    "reverb_damp": "0.2",
    "reverb_mix": "0.25",
}

# Read-only values that change all the time (not settings: no slider, not in
# a preset): fx.py status prints them after the settings, the web app polls
# them with the live bits and draws them as meters.
METERS = ["comp_reduction"]


# --- Formats: unit and decimal places (docs/webapp.md Q4.3) -----------------
# One entry per format name used in REGISTERS. from_raw formats its text from
# here, and the web app sends the unit and the rounded number from here, so
# the command line and the page round the same way.
# A new format needs an entry here and a branch in raw_to_number; the
# self-test checks every REGISTERS format is here.


@dataclass(frozen=True)
class Format:
    """How one register format is shown: its unit and how many decimal places.

    Attributes:
        unit: the unit after the number, e.g. "Hz" or "ms"; "" for none.
        decimals: decimal places to round to; not used by "bits" and "raw",
            which aren't decimal numbers.
    """

    unit: str
    decimals: int


# name: Format(unit, decimals). Decimals are what can be set or heard, not
# the register's full precision (Q4.3: 8.00 Hz, not 7.9994 Hz); the raw
# value is still there for debugging.
FORMATS = {
    "bits": Format("", 0),  # printed in binary, 15 digits: decimals unused
    "q3_13": Format("", 4),  # out_gain, drive_gain: 0.0312 (out_gain is small: -60 dB is 0.0010)
    "q0_16": Format("", 4),  # threshold: 0.1250 (low thresholds go below 0.001)
    "q1_15": Format("", 2),  # tremolo_depth, delay_mix, mod_mix: 0.50
    "rate": Format("Hz", 2),  # tremolo_rate, mod_rate: 5.00 Hz (a step is ~0.003 Hz)
    "delay": Format("ms", 1),  # delay_time: 250.0 ms (a sample is ~0.021 ms)
    # delay_feedback, mod_feedback: 0.500. Three places, not two: fx.py takes
    # up to 0.99997, and two places would show 0.995 and above as "1.00",
    # the never-fading value it refuses.
    "feedback": Format("", 3),
    "mod_ms": Format("ms", 2),  # mod_base, mod_depth: 1.00 ms (flanger bases go below 1 ms)
    "reverb_fb": Format("", 2),  # reverb_feedback: 0.84
    "reverb_damp": Format("", 2),  # reverb_damp: 0.20
    "gate_db": Format("dBFS", 1),  # gate_threshold: -60.0 dBFS
    "gate_ms": Format("ms", 1),  # gate_fade: 48.8 ms (14 reads back as 48.76)
    "comp_dbfs": Format("dBFS", 1),  # comp_threshold: -24.0 dBFS (a step is 0.006 dB)
    "comp_ratio": Format("", 1),  # comp_ratio: 4.0 (4:1); no unit, it reads "4.0"
    "comp_makeup": Format("dB", 1),  # comp_makeup: 6.0 dB
    "comp_red": Format("dB", 1),  # comp_reduction: 3.5 dB
    "comp_ms": Format("ms", 2),  # comp_attack: 0.33, 0.67, 1.33, 2.67 or 5.33 ms, nothing between
    "tone_hz": Format("Hz", 0),  # tone_cutoff: 3038 Hz (64 settings, each 4.5 % above the last)
    "raw": Format("", 0),  # printed as an integer: decimals unused
}


class Port(Protocol):
    """Anything that can send and receive bytes: a pyserial Serial or the fake FPGA."""

    def write(self, data: bytes) -> int | None:
        """Send bytes."""
        ...

    def read(self, size: int) -> bytes:
        """Receive up to size bytes; fewer (maybe none) if the timeout runs out."""
        ...

    def reset_input_buffer(self) -> None:
        """Throw away any received bytes not read yet (e.g. a reply that came too late)."""
        ...


# --- Step 1: conversions -----------------------------------------------------


def gain_to_q3_13(gain: float) -> int:
    """Convert a gain to the 16-bit Q3.13 value for registers 0x01 / 0x02.

    Args:
        gain: the gain, -4.0 <= gain < 4.0 (1.0 = unchanged).

    Returns:
        The 16-bit value to send, 0 .. 0xFFFF (negative gains in two's
        complement).

    Raises:
        ValueError: gain is outside the Q3.13 range. This includes gains just
            under 4.0 (above 4 - 2**-14) that round up to 4.0, which Q3.13
            cannot hold.
    """
    k = round(gain * 2**13)
    if k < -4 * 2**13 or k >= 4 * 2**13:
        raise ValueError(f"gain {gain} is outside -4.0 .. just under 4.0")
    return k & 0xFFFF


def q3_13_to_gain(value: int) -> float:
    """Convert a 16-bit Q3.13 value read back from the FPGA to a gain.

    Args:
        value: the 16-bit value, 0 .. 0xFFFF (0x8000 and up are negative).

    Returns:
        The gain, -4.0 .. just under 4.0.
    """
    if value & 0x8000:  # negative
        value -= 0x10000
    return value / (2**13)


def threshold_to_q0_16(threshold: float) -> int:
    """Convert a clip threshold to the 16-bit Q0.16 value for register 0x03.

    Args:
        threshold: fraction of full scale, 0.0 <= threshold < 1.0.

    Returns:
        The 16-bit value to send, 0 .. 0xFFFF.

    Raises:
        ValueError: threshold is outside the Q0.16 range.
    """
    thres = round(threshold * 2**16)
    if thres < 0 or thres >= 2**16:
        raise ValueError(f"threshold {threshold} is outside 0.0 to just under 1.0")
    return thres  # unsigned and range-checked: already 0 .. 0xFFFF


def q0_16_to_threshold(value: int) -> float:
    """Convert a 16-bit Q0.16 value read back from the FPGA to a threshold.

    Args:
        value: the 16-bit value, 0 .. 0xFFFF.

    Returns:
        The threshold, 0.0 .. just under 1.0.
    """
    return value / (2**16)


# --- Stage 2 conversions: tremolo depth and rate (user to write) -----------


def depth_to_q1_15(depth: float) -> int:
    """Convert a tremolo depth to the 16-bit Q1.15 value for register 0x04.

    Args:
        depth: 0.0 (no tremolo) .. 1.0 (dips to silence).

    Returns:
        The 16-bit value to send, 0 .. 0x8000.

    Raises:
        ValueError: depth is outside 0.0 .. 1.0 (above 1.0 the FPGA's gain
            would go negative).
    """
    q = round(depth * 2**15)  # Q1.15: 1.0 = 2**15 = 0x8000
    # Range check on the scaled value. Q1.15 has an integer bit, so 1.0
    # (0x8000) fits; only values above it are refused.
    if q < 0 or q > 2**15:
        raise ValueError(f"depth {depth} is outside 0.0 to 1.0")
    return q  # 0 .. 0x8000: positive, so already a 16-bit value


def q1_15_to_depth(value: int) -> float:
    """Convert a 16-bit Q1.15 value read back from the FPGA to a depth.

    Args:
        value: the 16-bit value, 0 .. 0xFFFF (unsigned).

    Returns:
        The depth (0.0 .. 1.0 when written by depth_to_q1_15).
    """
    return value / 2**15  # the reverse of the scaling (unsigned: no negative case)


def rate_to_reg(rate_hz: float) -> int:
    """Convert a tremolo rate to the 16-bit value for register 0x05.

    The FPGA's phase step is rate_hz * 2**32 / SAMPLE_RATE; the register
    holds it / 256 (the FPGA adds 8 zeros at the bottom).

    Args:
        rate_hz: the rate in Hz, 0.0 .. about 187 Hz.

    Returns:
        The 16-bit value to send, 0 .. 0xFFFF.

    Raises:
        ValueError: the rate doesn't fit in 16 bits after rounding.
    """
    step = (
        rate_hz * 2**32 / SAMPLE_RATE
    )  # the FPGA's 32-bit phase step (rate * 2**32 / SAMPLE_RATE)
    reg = round(step / 256)  # step / 256, rounded to a whole number
    if reg < 0 or reg >= 2**16:  # outside 0 .. 0xFFFF (16 bits)
        raise ValueError(f"rate {rate_hz} Hz doesn't fit register 0x05 (max about 187 Hz)")
    return reg


def reg_to_rate(value: int) -> float:
    """Convert register 0x05's 16-bit value read back from the FPGA to Hz.

    Args:
        value: the 16-bit value, 0 .. 0xFFFF.

    Returns:
        The rate in Hz.
    """
    return value * 256 * SAMPLE_RATE / 2**32


# --- Stage 3 conversions: delay time and feedback (user to write) ----------
# The mix needs no new functions: it is Q1.15, 0.0 .. 1.0 like the tremolo
# depth, so depth_to_q1_15 / q1_15_to_depth already do it.


def delay_to_reg(delay_ms: float) -> int:
    """Convert a delay time to the 16-bit value for register 0x06.

    The register holds the delay in samples: SAMPLE_RATE samples a second,
    so delay_ms / 1000 seconds is that many samples.

    Args:
        delay_ms: the delay in milliseconds, about 0.02 .. 682.6.

    Returns:
        The number of samples, 1 .. DELAY_MAX (0x7FFF).

    Raises:
        ValueError: fewer than 1 sample after rounding (0 would read the
            oldest sample in the buffer, not a short delay), or more than
            DELAY_MAX (the FPGA would clamp it; refuse it here with a clear
            error instead).
    """
    delay_sec = delay_ms / 1000
    samples = SAMPLE_RATE * delay_sec  # seconds x samples a second
    samples = round(samples)  # a whole number of samples
    # Range check on the rounded value: 0 is refused (the oldest sample, not
    # a short delay), and so is anything above DELAY_MAX (the FPGA clamps it).
    if samples < 1 or samples > DELAY_MAX:
        raise ValueError(f"delay {delay_ms} ms is {samples} samples: outside 1 .. {DELAY_MAX}")
    return samples


def reg_to_delay(value: int) -> float:
    """Convert register 0x06's value read back from the FPGA to milliseconds.

    Args:
        value: the 16-bit value, 0 .. 0xFFFF.

    Returns:
        The delay in ms that the FPGA really uses.
    """
    if value > DELAY_MAX:  # bit 15 set: the FPGA uses the longest delay
        value = DELAY_MAX
    return value * 1000 / SAMPLE_RATE  # samples / (samples a second) = seconds; x 1000 = ms


def feedback_to_q1_15(feedback: float) -> int:
    """Convert a delay feedback to the 16-bit Q1.15 value for register 0x07.

    Args:
        feedback: how much of each echo repeats, 0.0 (one echo) .. below
            1.0 (each repeat almost as loud as the last).

    Returns:
        The 16-bit value to send, 0 .. 0x7FFF.

    Raises:
        ValueError: feedback is negative, or 1.0 or more after rounding (at
            1.0 the echoes never fade; above it they grow until they clip).
            The FPGA clamps these too; refusing here gives a clear error.
    """
    q = round(feedback * 2**15)  # Q1.15: 1.0 = 2**15 = 0x8000
    # Range check on the rounded value. Q1.15 could hold 1.0 (0x8000), but a
    # feedback of 1.0 never fades, so it is refused along with anything above.
    if q < 0 or q >= 2**15:
        raise ValueError(f"feedback {feedback} is outside 0.0 to below 1.0")
    return q  # 0 .. 0x7FFF: positive, so already a 16-bit value


# --- Stage 4 conversions: mod delay base and depth (user to write) ---------
# Rate, feedback and mix need no new functions: the rate is the tremolo
# rate's format (rate_to_reg / reg_to_rate), the feedback the delay
# feedback's (feedback_to_q1_15), the mix Q1.15 0.0 .. 1.0 like the depth.
# Base and depth share one format, so one pair of functions does both.


def mod_ms_to_reg(ms: float) -> int:
    """Convert a mod delay base or depth to the 16-bit value for 0x0A / 0x0B.

    The registers are UQ11.5: a number of samples with 5 fraction bits, so
    the integer sent is samples x MOD_FRAC (32). 1 ms = 48 samples = 1536.

    Args:
        ms: the time in milliseconds, 0.0 .. about 42.67 (0xFFFF = 2047.97
            samples). The FPGA clamps base + depth to 1 .. 2047 samples,
            so a 0 base is allowed (it clamps to 1 sample at the bottom of
            the sweep) and so is a 0 depth (no sweep).

    Returns:
        The 16-bit value to send, 0 .. 0xFFFF.

    Raises:
        ValueError: negative, or more than 0xFFFF after rounding (it
            doesn't fit the 16-bit register).
    """
    samples = SAMPLE_RATE * ms / 1000  # seconds x samples a second
    reg = round(samples * MOD_FRAC)  # UQ11.5; rounded once, so the fraction bits survive
    # Range check on the rounded value: 0 is fine (no sweep, or a base the
    # FPGA clamps to 1 sample); above 0xFFFF doesn't fit the register.
    if reg < 0 or reg > 0xFFFF:
        max_ms = 0xFFFF / MOD_FRAC / SAMPLE_RATE * 1000
        raise ValueError(f"mod time {ms} ms is outside 0 .. {max_ms:.3f} ms (register 0 .. 0xFFFF)")
    return reg  # 0 .. 0xFFFF: positive, so already a 16-bit value


def reg_to_mod_ms(value: int) -> float:
    """Convert register 0x0A / 0x0B's value read back from the FPGA to ms.

    Args:
        value: the 16-bit value, 0 .. 0xFFFF.

    Returns:
        The time in ms.
    """
    # No clamp: every 16-bit value is a valid UQ11.5 time (unlike the delay
    # time, whose bit 15 means "clamped").
    samples = value / MOD_FRAC  # UQ11.5 -> samples
    return samples / SAMPLE_RATE * 1000  # samples / (samples a second) = seconds; x 1000 = ms


# --- Step 2: one command, with retries ---------------------------------------


def send_command(port: Port, byte1: int, value: int, data_bytes: int = 2) -> bytes:
    r"""Send one 3-byte command and return the reply, resending if needed.

    Sends byte1, value high byte, value low byte. Reads one reply byte:
    ACK -> done (for a read, read data_bytes more: the value); NAK -> give up;
    CAN or nothing within the timeout -> send again, up to TRIES times.

    Args:
        port: where to send (a pyserial Serial, or the fake FPGA).
        byte1: register number, with READ_FLAG added for a read.
        value: 16-bit value to write (0 for a read; read_samples sends the chunk number).
        data_bytes: how many bytes follow the ACK of a read.

    Returns:
        The reply: b"\x06" for a write, b"\x06" + data_bytes bytes for a read.

    Raises:
        RuntimeError: NAK, or no good reply after TRIES attempts.
    """
    packet = bytes([byte1, (value >> 8) & 0xFF, value & 0xFF])  # value high byte, value low byte
    for _attempt in range(TRIES):
        # Throw away anything already waiting: a reply that came after an
        # earlier read gave up (even this command's last try) would
        # otherwise be taken as this answer, and every later read would be
        # one reply behind. Before every try, not once per command.
        # It narrows the problem, it doesn't close it: a late reply that
        # lands after this line and before read(1) is still taken, but only
        # for this one answer (the next command clears it again).
        port.reset_input_buffer()
        port.write(packet)
        reply = port.read(1)  # one byte, or b"" if nothing came in time
        if not reply:  # b"": nothing within the timeout
            continue  # go round again: send it again
        code = reply[0]  # the byte as a number 0..255
        if code == NAK:
            # Unknown register, or a write to a read-only one: resending won't help.
            raise NakError(f"0x{byte1:02X}: NAK, unknown or read-only register")
        if code == CAN:
            continue  # the FPGA says "broken, resend"
        if code == ACK:
            if byte1 & READ_FLAG:  # a read: the value follows
                data = port.read(data_bytes)
                if len(data) == data_bytes:
                    return reply + data  # ACK + high + low (+ high + low ...)
                continue  # value cut short: try again
            return reply  # a write: ACK is everything
        # anything else is a byte we don't understand: try again.
    raise RuntimeError(f"no reply after {TRIES} tries (register 0x{byte1:02X})")


class NakError(RuntimeError):
    """The board answered NAK: it has no such register, or it is read-only.

    A RuntimeError like "no reply", so callers that catch RuntimeError still
    catch it; the web app tells them apart (a NAK means the board is there,
    with a different register map: an older bitstream, say).
    """


# --- Step 3: write and read a register ---------------------------------------


def write_reg(port: Port, reg: int, value: int) -> None:
    """Write a 16-bit value to a register.

    Args:
        port: where to send.
        reg: register number, 0x00 .. 0x7F.
        value: 16-bit value, 0 .. 0xFFFF.
    """
    send_command(port, reg, value)


def read_reg(port: Port, reg: int) -> int:
    """Read a register's 16-bit value.

    Args:
        port: where to send.
        reg: register number, 0x00 .. 0x7F.

    Returns:
        The value, 0 .. 0xFFFF.
    """
    reply = send_command(port, reg | READ_FLAG, 0)  # ACK, value high, value low
    return (reply[1] << 8) | reply[2]  # rebuild the 16-bit value (ACK not part of it)


# --- Sample capture, for the spectrum (docs/uart.md section 5, v10) ---


def start_capture(port: Port) -> None:
    """Tell the FPGA to store the next CAPTURE_SAMPLES output samples.

    Args:
        port: where to send.
    """
    write_reg(port, CAPTURE_REG, 1)


def capture_ready(port: Port) -> bool:
    """Ask whether the block is complete (it takes 4096 / 48000 = 85 ms).

    Args:
        port: where to send.

    Returns:
        True once every sample is stored.
    """
    return bool(read_reg(port, CAPTURE_REG) & 1)


def read_samples(port: Port, chunk: int) -> list[int]:
    """Read one chunk of the captured block.

    Args:
        port: where to send.
        chunk: 0 .. CAPTURE_SAMPLES / CHUNK_SAMPLES - 1; chunk 1 starts at sample 256.

    Returns:
        CHUNK_SAMPLES samples, -32768 .. 32767 (the output's top 16 bits).
    """
    reply = send_command(port, SAMPLES_REG | READ_FLAG, chunk, 2 * CHUNK_SAMPLES)
    data = reply[1:]  # without the ACK
    pairs = range(0, len(data), 2)  # high byte first, two's complement
    return [int.from_bytes(data[i : i + 2], "big", signed=True) for i in pairs]


# --- Stage 5 conversions: the reverb (Claude) --------------------------------
# The mix is Q1.15 0.0 .. 1.0 like the depth. Feedback and damping are
# Q1.15 too, but reverb_stage clamps them (0.98, 0.4), so they get their
# own range check: a value the FPGA would quietly change is refused here.


def limited_q1_15(x: float, top: float, what: str) -> int:
    """Convert 0.0 .. top to a 16-bit Q1.15 value, refusing anything outside.

    Args:
        x: the setting.
        top: the largest value the FPGA uses (it clamps above this).
        what: the setting's name, for the error message.

    Returns:
        The 16-bit value to send, 0 .. round(top x 2**15).

    Raises:
        ValueError: x is negative or above top.
    """
    q = round(x * 2**15)
    if q < 0 or q > round(top * 2**15):  # checked after rounding, as feedback_to_q1_15
        raise ValueError(f"{what} {x} is outside 0.0 to {top}")
    return q


# --- Stage 6 conversions: the noise gate (user to write) --------------------
# The same maths as top's generics (g_gate_threshold_dbfs, g_gate_fade_ms),
# in Python, plus the way back. Check: -60 dBFS -> 2097,
# 42.7 ms -> 16 (and top_tb's -40 dBFS -> 20972, 10 ms -> 68).
# 0 is refused both ways in (a threshold of 0 never shuts, a step of 0
# never fades: turn the gate off with control bit 8 instead), and a 0 read
# back is shown as the nearest real setting, so a read-back never raises.


def db_to_gate_reg(db: float) -> int:
    """Convert a gate threshold in dBFS to the 16-bit value for register 0x14.

    The gate opens when its envelope passes the register << 2
    (GATE_THRESHOLD_SHIFT), in units where 2**23 is full scale.

    Args:
        db: the open level in dBFS, e.g. -60.0 (0 dBFS = full scale).

    Returns:
        The 16-bit value to send.

    Raises:
        ValueError: the register would be outside 1 .. 0xFFFF: above about
            -30.1 dBFS it doesn't fit in 16 bits, and below about -132.4
            dBFS it rounds to 0, which opens on any signal (the gate would
            never shut: turn it off with control bit 8 instead).
    """
    q = round(10 ** (db / 20) * 2**23 / 2**GATE_THRESHOLD_SHIFT)  # level x 2**23 / 4, rounded once
    if q < 1 or q > 0xFFFF:  # checked after rounding
        raise ValueError(f"gate threshold {db} dBFS is outside -132 .. -30 dBFS")
    return q


def gate_reg_to_db(value: int) -> float:
    """Convert a 16-bit gate threshold read back from the FPGA to dBFS.

    Args:
        value: the 16-bit value, 0 .. 0xFFFF.

    Returns:
        The open level in dBFS (2097 -> about -60.0). 0 (which fx.py never
        writes: it opens on any signal) is shown as 1 is, about -126.4
        dBFS, the lowest real setting: a read-back never raises, so one odd
        register can't stop fx.py status or the web page's status.
    """
    value = max(value, 1)  # 0: log10(0) has no answer; report the lowest setting
    fraction = value * 2**GATE_THRESHOLD_SHIFT / 2**23  # 2097 -> 0.0009999
    return 20 * math.log10(fraction)  # -> -60.0006


def fade_ms_to_reg(ms: float) -> int:
    """Convert a gate fade time in ms to the 16-bit step for register 0x15.

    Once the gate shuts, its gain g falls from 1.0 (GATE_ONE = 32768) by
    this step every sample, so the step is 32768 / (the fade in samples).

    Args:
        ms: the fade from 1.0 to 0, in ms, e.g. 42.7.

    Returns:
        The 16-bit value to send.

    Raises:
        ValueError: ms is 0 or negative, or the step would be outside
            1 .. 0xFFFF: below about 0.0104 ms it doesn't fit in 16 bits,
            and above about 1365 ms it rounds to 0, which never fades. As
            the threshold, the rule is on the rounded step, so 682.7 ..
            1365 ms are sent as 1 and read back as 682.7 ms.
    """
    if ms <= 0:  # first: 0 would divide by zero below
        raise ValueError(f"gate fade {ms} ms is not above 0")
    samples = ms / 1000 * SAMPLE_RATE  # 42.7 ms -> 2049.6
    step = round(GATE_ONE / samples)  # -> 15.99, rounded once: 16
    if step < 1 or step > 0xFFFF:  # checked after rounding
        raise ValueError(f"gate fade {ms} ms is outside 0.0105 .. 1365 ms")
    return step


def reg_to_fade_ms(value: int) -> float:
    """Convert a 16-bit gate fade step read back from the FPGA to ms.

    Args:
        value: the 16-bit step, 0 .. 0xFFFF.

    Returns:
        The fade in ms (16 -> about 42.67). 0 (which fx.py never writes: it
        never fades) is shown as 1 is, about 682.7 ms, the longest real
        fade: a read-back never raises, as gate_reg_to_db.
    """
    value = max(value, 1)  # 0: an endless fade; report the longest setting
    samples = GATE_ONE / value  # 16 -> 2048
    return samples / SAMPLE_RATE * 1000  # -> 42.667 ms


# --- Stage 7 conversions: the compressor (Claude, the user asked) ----------
# The same maths as top's generics (g_comp_threshold_dbfs, g_comp_ratio,
# g_comp_makeup_db), in Python, plus the way back. The compressor works in
# log2 units x 1024 (COMP_UNIT): one octave (a doubling) is 6.0206 dB
# (DB_PER_OCTAVE), so dB -> register is dB / 6.0206 x 1024, rounded.
# Check: -24 dBFS -> -4082, 4:1 -> 49152, +6 dB -> 1020 (and
# top_tb's -40 dBFS -> -6803, 8:1 -> 57344, +3 dB -> 510).


def dbfs_to_comp_threshold(db: float) -> int:
    """Convert a compressor threshold in dBFS to the 16-bit value for register 0x16.

    The register is signed (two's complement), log2 units x 1024: 0 is full
    scale, -1024 is 6.02 dB below it.

    Args:
        db: the level it starts compressing at, in dBFS, e.g. -24.0.

    Returns:
        The 16-bit value to send (-4082 -> 0xF00E).

    Above about -6 dBFS the compressor never compresses (its level stops
    just short of full scale), but any 16-bit value is safe, so fx.py takes
    them all: a preset saved from any register value loads back.

    Raises:
        ValueError: outside the 16 bits signed: below about -192.66 dBFS
            (-32768) or above about +192.65 dBFS (32767).
    """
    q = round(db / DB_PER_OCTAVE * COMP_UNIT)  # -24 dBFS -> -4081.9 -> -4082
    if q < -0x8000 or q > 0x7FFF:  # checked after rounding
        raise ValueError(f"compressor threshold {db} dBFS is outside -192.66 .. 192.65 dBFS")
    return q & 0xFFFF  # two's complement in 16 bits: -4082 -> 0xF00E


def comp_threshold_to_dbfs(value: int) -> float:
    """Convert a 16-bit compressor threshold read back from the FPGA to dBFS.

    Args:
        value: the 16-bit value, two's complement.

    Returns:
        The threshold in dBFS (0xF00E -> about -24.0).
    """
    signed = value - 0x10000 if value & 0x8000 else value  # 0xF00E -> -4082
    return signed / COMP_UNIT * DB_PER_OCTAVE


def ratio_to_comp_slope(ratio: float) -> int:
    """Convert a compressor ratio to the 16-bit slope for register 0x17.

    Above the threshold, the output rises 1 dB for every `ratio` dB in. The
    compressor takes off (1 - 1/ratio) of the level over the threshold,
    so the register is that, Q0.16. 1:1 is 0 (no compression); a ratio
    past 65536 would need 65536, one more than 16 bits, so it is capped at
    65535 (as top does): that is a limiter (65536:1).

    Args:
        ratio: e.g. 4.0 for 4:1; 1.0 or more.

    Returns:
        The 16-bit value to send (4.0 -> 49152).

    Raises:
        ValueError: ratio below 1 (that would be an expander, which the
            compressor can't do).
    """
    if ratio < 1:
        raise ValueError(f"compressor ratio {ratio} is below 1 (1 = no compression)")
    return min(0xFFFF, round((1 - 1 / ratio) * COMP_SLOPE_ONE))  # 4:1 -> 0.75 x 65536


def comp_slope_to_ratio(value: int) -> float:
    """Convert a 16-bit compressor slope read back from the FPGA to a ratio.

    Args:
        value: the 16-bit slope, Q0.16.

    Returns:
        The ratio (49152 -> 4.0; 0 -> 1.0; 65535, the most, -> 65536.0).
    """
    return 1 / (1 - value / COMP_SLOPE_ONE)  # 1 - 0.75 = 0.25 -> 4.0


def db_to_comp_makeup(db: float) -> int:
    """Convert a compressor make-up gain in dB to the 16-bit value for register 0x18.

    Args:
        db: the gain added after the compression, in dB, e.g. 6.0.

    Returns:
        The 16-bit value to send (6.0 -> 1020).

    Raises:
        ValueError: below 0 dB, or above about +24.07 dB (12 bits:
            COMP_MAKEUP_MAX = 4095; ctrl_regs would clamp it there).
    """
    q = round(db / DB_PER_OCTAVE * COMP_UNIT)  # +6 dB -> 1020.5 -> 1020
    if q < 0 or q > COMP_MAKEUP_MAX:  # checked after rounding
        raise ValueError(f"compressor make-up {db} dB is outside 0 .. 24.0 dB")
    return q


def comp_makeup_to_db(value: int) -> float:
    """Convert a 16-bit compressor make-up read back from the FPGA to dB.

    Args:
        value: the 16-bit value. Above 4095 (fx.py never writes that)
            ctrl_regs sends the compressor 4095, so that is what is shown.

    Returns:
        The make-up gain in dB (1020 -> about 5.997).
    """
    return min(value, COMP_MAKEUP_MAX) / COMP_UNIT * DB_PER_OCTAVE


def comp_reduction_to_db(value: int) -> float:
    """Convert the compressor's gain reduction (register 0x19, read only) to dB.

    The value the compressor worked out for its latest sample: how far it
    is turning the level down, before the make-up gain.

    Args:
        value: the 16-bit value, log2 units x 1024 (0 = none).

    Returns:
        The gain reduction in dB (1024 -> about 6.02).
    """
    return value / COMP_UNIT * DB_PER_OCTAVE


# --- Stage 8 conversions: the compressor's attack (Claude, the user asked) --
# The register is a shift n: each sample the envelope closes 1/2**n of the
# gap to a louder input, a time constant of 2**n samples. So shift -> ms is
# a power of two, and ms -> shift is its inverse, a log2. Only five settings:
#   n    4     5     6     7     8
#   ms   0.33  0.67  1.33  2.67  5.33


def ms_to_comp_attack(ms: float) -> int:
    """Convert a compressor attack time in ms to the shift for register 0x1A.

    Picks the nearest of the five settings, nearest as a ratio (the rounding
    is on the log2): the change-over between 1.33 and 2.67 ms is at 1.89 ms,
    1.41 times each way.

    Args:
        ms: the attack time constant, in ms, e.g. 1.3.

    Returns:
        The shift to send, COMP_ATTACK_MIN .. COMP_ATTACK_MAX (1.3 -> 6).

    Raises:
        ValueError: ms is 0 or negative, or the nearest shift is outside
            4 .. 8: below about 0.236 ms or above about 7.54 ms.
    """
    if ms <= 0:  # first: log2 of 0 or less has no answer
        raise ValueError(f"compressor attack {ms} ms is not above 0")
    samples = ms / 1000 * SAMPLE_RATE  # 1.3 ms -> 62.4
    shift = round(math.log2(samples))  # -> 5.96 -> 6: 2**6 = 64 is the nearest
    if shift < COMP_ATTACK_MIN or shift > COMP_ATTACK_MAX:  # checked after rounding
        raise ValueError(f"compressor attack {ms} ms is outside 0.24 .. 7.5 ms")
    return shift


def comp_attack_to_ms(value: int) -> float:
    """Convert a compressor attack shift read back from the FPGA to ms.

    Args:
        value: the 16-bit value. Outside 4 .. 8 (fx.py never writes that)
            ctrl_regs sends the compressor 4 or 8, so that is what is shown.

    Returns:
        The attack time constant in ms (6 -> about 1.33).
    """
    shift = min(max(value, COMP_ATTACK_MIN), COMP_ATTACK_MAX)  # as ctrl_regs clamps
    samples = 2**shift  # 6 -> 64
    return samples / SAMPLE_RATE * 1000  # -> 1.333 ms


# --- Stage 10 conversions: the tone cutoff (Claude, the user asked) ---------
# The register is a row of tone_stage's table, 0 .. 63. Each row's cutoff is
# the same ratio above the one before, as we hear pitch:
#   cutoff = 500 Hz x (8000 / 500) ** (row / 63)
# So Hz -> row is a log. model/tone_table_model.py has the same table.


def hz_to_tone_row(hz: float) -> int:
    """Convert a tone cutoff in Hz to the table row for register 0x1D.

    Picks the nearest of the 64 rows, nearest as a ratio (the rounding is on
    the log).

    Args:
        hz: the cutoff (-3 dB point), in Hz, e.g. 3000.

    Returns:
        The row to send, 0 .. TONE_LAST_ROW (3000 -> 41).

    Raises:
        ValueError: hz is 0 or negative, or the nearest row is outside the
            table: below about 489 Hz or above about 8178 Hz.
    """
    if hz <= 0:  # first: log of 0 or less has no answer
        raise ValueError(f"tone cutoff {hz} Hz is not above 0")
    whole_range = math.log(TONE_HIGHEST_HZ / TONE_LOWEST_HZ)  # row 0 to the last row
    how_far_up = math.log(hz / TONE_LOWEST_HZ) / whole_range  # 0.0 = row 0, 1.0 = the last
    row = round(how_far_up * TONE_LAST_ROW)
    if row < 0 or row > TONE_LAST_ROW:  # checked after rounding
        raise ValueError(f"tone cutoff {hz} Hz is outside {TONE_LOWEST_HZ} .. {TONE_HIGHEST_HZ} Hz")
    return row


def tone_row_to_hz(value: int) -> float:
    """Convert a tone cutoff row read back from the FPGA to Hz.

    Args:
        value: the 16-bit value. Above the last row (fx.py never writes that)
            ctrl_regs sends the filter the last row, so that is what is shown.

    Returns:
        The cutoff in Hz (41 -> about 3038).
    """
    row = min(value, TONE_LAST_ROW)  # as ctrl_regs clamps
    how_far_up = row / TONE_LAST_ROW
    return TONE_LOWEST_HZ * (TONE_HIGHEST_HZ / TONE_LOWEST_HZ) ** how_far_up


# --- Step 4: the command line (written by Claude: plumbing, not DSP) ---------


def to_raw(fmt: str, text: str) -> int:
    """Convert a value typed on the command line to the register's 16 bits.

    Args:
        fmt: the register's format from REGISTERS ("q3_13", "q0_16", "bits", "raw").
        text: the value as typed, e.g. "0.5" for a gain, "0x85" for control.

    Returns:
        The 16-bit value to write.

    Raises:
        ValueError: the value does not fit the format, or isn't a finite
            number ("inf", "nan", "1e400").
    """
    if fmt not in ("bits", "raw"):
        # float() accepts "inf" and "nan"; the conversions' round() would then
        # raise OverflowError (not ValueError), which callers don't catch.
        number = float(text)
        if not math.isfinite(number):
            raise ValueError(f"{text} is not a finite number")
    if fmt == "q3_13":
        return gain_to_q3_13(float(text))
    if fmt == "q0_16":
        return threshold_to_q0_16(float(text))
    if fmt == "q1_15":
        return depth_to_q1_15(float(text))
    if fmt == "rate":
        return rate_to_reg(float(text))
    if fmt == "delay":
        return delay_to_reg(float(text))
    if fmt == "feedback":
        return feedback_to_q1_15(float(text))
    if fmt == "mod_ms":
        return mod_ms_to_reg(float(text))
    if fmt == "reverb_fb":
        return limited_q1_15(float(text), REVERB_FEEDBACK_MAX, "reverb feedback")
    if fmt == "reverb_damp":
        return limited_q1_15(float(text), REVERB_DAMP_MAX, "reverb damping")
    if fmt == "gate_db":
        return db_to_gate_reg(float(text))
    if fmt == "gate_ms":
        return fade_ms_to_reg(float(text))
    if fmt == "comp_dbfs":
        return dbfs_to_comp_threshold(float(text))
    if fmt == "comp_ratio":
        return ratio_to_comp_slope(float(text))
    if fmt == "comp_makeup":
        return db_to_comp_makeup(float(text))
    if fmt == "comp_ms":
        return ms_to_comp_attack(float(text))
    if fmt == "tone_hz":
        return hz_to_tone_row(float(text))
    value = int(text, 0)  # base from the prefix: 0x.. hex, 0b.. binary, else decimal
    if not 0 <= value <= 0xFFFF:
        raise ValueError(f"{text} is not a 16-bit value")
    return value


def raw_to_number(fmt: str, value: int) -> float:
    """Convert a register's 16 bits to its number in the format's unit, not rounded.

    The scaling half of from_raw, on its own: the web app needs the number
    (Q4.3: {"value": 8.0, "unit": "Hz"}), not text.

    Args:
        fmt: the register's format from REGISTERS; not "bits" or "raw".
        value: the 16-bit value read back.

    Returns:
        The value in the format's unit, e.g. 7.9994 for "rate" (Hz).

    Raises:
        ValueError: for a format with no number ("bits", "raw", or unknown).
    """
    if fmt == "q3_13":
        return q3_13_to_gain(value)
    if fmt == "q0_16":
        return q0_16_to_threshold(value)
    if fmt == "q1_15":
        return q1_15_to_depth(value)
    if fmt == "rate":
        return reg_to_rate(value)
    if fmt == "delay":
        return reg_to_delay(value)
    if fmt in ("feedback", "reverb_fb", "reverb_damp"):
        return q1_15_to_depth(value)  # same scaling as the depth
    if fmt == "mod_ms":
        return reg_to_mod_ms(value)
    if fmt == "gate_db":
        return gate_reg_to_db(value)
    if fmt == "gate_ms":
        return reg_to_fade_ms(value)
    if fmt == "comp_dbfs":
        return comp_threshold_to_dbfs(value)
    if fmt == "comp_ratio":
        return comp_slope_to_ratio(value)
    if fmt == "comp_makeup":
        return comp_makeup_to_db(value)
    if fmt == "comp_red":
        return comp_reduction_to_db(value)
    if fmt == "comp_ms":
        return comp_attack_to_ms(value)
    if fmt == "tone_hz":
        return tone_row_to_hz(value)
    raise ValueError(f"no number for format {fmt!r}")  # bits, raw, or a typo


def from_raw(fmt: str, value: int) -> str:
    """Convert a register's 16 bits to text to print.

    Args:
        fmt: the register's format from REGISTERS.
        value: the 16-bit value read back.

    Returns:
        The value as text: bits in binary, raw as an integer, everything else
        as a number rounded to FORMATS' decimal places, then its unit if any.

    Raises:
        ValueError: for a format that isn't in FORMATS (from raw_to_number).
    """
    # Not decimal numbers: FORMATS' decimals don't apply.
    if fmt == "bits":
        return f"0b{value:015b}"  # 15 binary digits (bits 0..14): easy to see which are on
    if fmt == "raw":
        return str(value)

    number = raw_to_number(fmt, value)  # the scaling, e.g. 7.9994 (Hz)
    shown = FORMATS[fmt]
    text = f"{number:.{shown.decimals}f}"  # e.g. .2f for "rate"
    return f"{text} {shown.unit}" if shown.unit else text


def show_status(port: Port) -> None:
    """Print what the pedal is doing: version, live state and the settings.

    Reads 0x7F (version) and 0x10 (live state, decoded bit by bit with
    LIVE_BITS), then every register in SETTINGS, in that order.

    Args:
        port: where to send.
    """
    version = read_reg(port, REGISTERS["version"].addr)
    live = read_reg(port, REGISTERS["live"].addr)

    def is_set(name: str) -> bool:
        """Return True if the live bit called name (a key of LIVE_BITS) is 1."""
        bit = LIVE_BITS[name]  # e.g. "tremolo_on" -> 2
        return bool(live & (1 << bit))  # live & 0b100 is 0 or 4: bool makes it False / True

    def on(name: str) -> str:
        """Return "on" or "off" for one live bit, by name (a key of LIVE_BITS)."""
        return "on" if is_set(name) else "off"

    print(f"guitar-fx version {version}")
    print(f"control:    {'PC' if is_set('pc_control') else 'switches'}")
    print(f"hum notch:  {on('hum_notch_on')} (PC only)")
    print(f"gate:       {on('gate_on')} (PC only)")
    print(f"compressor: {on('compressor_on')} (PC only)")
    kind = "soft" if is_set("soft_clip") else "hard"
    print(f"distortion: {on('distortion_on')} ({kind} clip)")
    print(f"tremolo:    {on('tremolo_on')}")
    print(f"tone:       {on('tone_on')}")
    print(f"mod delay:  {on('mod_delay_on')} (PC only)")
    print(f"delay:      {on('delay_on')} (PC only)")
    print(f"reverb:     {on('reverb_on')} (PC only)")
    sw = [int(is_set(name)) for name in ("sw0", "sw1", "sw2", "sw3")]  # 0 / 1, not False / True
    print(f"switches:   SW0 {sw[0]}  SW1 {sw[1]}  SW2 {sw[2]}  SW3 {sw[3]}")
    for name in SETTINGS:
        register = REGISTERS[name]
        print(f"{name + ':':<16} {from_raw(register.fmt, read_reg(port, register.addr))}")
    for name in METERS:  # read last: the value now
        register = REGISTERS[name]
        print(f"{name + ':':<16} {from_raw(register.fmt, read_reg(port, register.addr))}")


# The Arty's USB-UART: an FTDI FT2232 (one half JTAG, the other the COM
# port). Seen on both PCs (Q3.2, 2026-12-11). Other Digilent boards (the
# Nexys A7) use the same chip and IDs, and on Linux both halves are ports,
# so the IDs only pick the candidates: open_port then asks each one for its
# version, and only a board running guitar-fx answers.
ARTY_VID = 0x0403
ARTY_PID = 0x6010


def find_speed(port: "serial.Serial") -> bool:  # noqa: F821 (imported in open_port)
    """Find the speed the pedal behind a port talks at, by asking for its version.

    At the wrong speed the question reaches the pedal as a glitch or a broken
    byte, never as a command that changes something.

    Args:
        port: an open port. It is left at the speed that worked.

    Returns:
        True if guitar-fx answered at one of BAUDS.
    """
    for baud in BAUDS:
        try:
            port.baudrate = baud
            read_reg(port, REGISTERS["version"].addr)
            return True
        except (RuntimeError, OSError):  # no reply, NAK, or the port failed
            continue
    return False


def open_port(name: str | None) -> "serial.Serial":  # noqa: F821 (imported inside)
    """Open the pedal's COM port: the one named, or the one that answers as guitar-fx.

    With no name: every port with the FT2232's USB IDs is opened in turn and
    asked for register 0x7F (version). The one port that answers is kept
    open and returned; the others are closed. Each port is asked at the fast
    speed, then the slow one (find_speed), so an older bitstream still works.

    Args:
        name: a port such as "COM15", or None to look for the pedal.

    Returns:
        The open pyserial port, at the pedal's speed, with the reply timeout.

    Raises:
        SystemExit: no port answered (or several did), or the named port
            won't open or has no guitar-fx behind it. The message lists the
            ports on this PC.
    """
    import serial
    from serial.tools import list_ports

    ports = list_ports.comports()
    listed = ", ".join(f"{p.device} ({p.description})" for p in ports) or "none"
    hint = f"Ports on this PC: {listed}. Pick one with --port, or use --fake."
    if name is not None:
        try:
            named = serial.Serial(name, FAST_BAUD, timeout=REPLY_TIMEOUT_S)
        except serial.SerialException as err:
            raise SystemExit(f"error: can't open {name}. {hint}") from err
        if find_speed(named):
            return named
        named.close()
        raise SystemExit(f"error: nothing answered as guitar-fx on {name}. {hint}")

    candidates = [p.device for p in ports if (p.vid, p.pid) == (ARTY_VID, ARTY_PID)]
    answered = []  # (device, open port) for each one that read back a version
    for device in candidates:
        try:
            candidate = serial.Serial(device, FAST_BAUD, timeout=REPLY_TIMEOUT_S)
        except serial.SerialException:
            continue  # in use by another program, or gone: not ours to take
        if find_speed(candidate):
            answered.append((device, candidate))
        else:
            candidate.close()
    if len(answered) == 1:
        return answered[0][1]
    for _device, candidate in answered:
        candidate.close()
    if answered:
        devices = ", ".join(device for device, _ in answered)
        problem = f"{len(answered)} boards answered as guitar-fx ({devices})"
    elif candidates:
        problem = (
            f"no board answered as guitar-fx on {', '.join(candidates)} "
            "(is the guitar-fx bitstream loaded? another program using the port?)"
        )
    else:
        problem = f"no Arty found (USB {ARTY_VID:04X}:{ARTY_PID:04X})"
    raise SystemExit(f"error: {problem}. {hint}")


def main() -> None:
    """Parse the command line and run write / read / status."""
    parser = argparse.ArgumentParser(description="Control the guitar-fx pedal.")
    parser.add_argument("--port", help="the Arty's COM port (default: found by its USB IDs)")
    parser.add_argument("--fake", action="store_true", help="use the fake FPGA (no board)")
    sub = parser.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("write", help="write a register")
    w.add_argument("name", choices=REGISTERS)
    w.add_argument(
        "value",
        help="e.g. 0.5 (gain, threshold, depth, feedback, mix), 5 (rate, Hz), "
        "300 (delay, ms), 15 (mod base / depth, ms), 0.9 (reverb feedback), "
        "0x85 (control)",
    )
    r = sub.add_parser("read", help="read a register")
    r.add_argument("name", choices=REGISTERS)
    sub.add_parser("status", help="show what the pedal is doing")
    args = parser.parse_args()

    if args.fake:
        from fake_fpga import FakeFpga  # a new fake each run: writes are not kept

        port: Port = FakeFpga()
    else:
        port = open_port(args.port)

    try:
        if args.cmd == "write":
            register = REGISTERS[args.name]
            if register.read_only:
                raise ValueError(f"{args.name} is read-only: use read {args.name}")
            write_reg(port, register.addr, to_raw(register.fmt, args.value))
            print("ok")
        elif args.cmd == "read":
            register = REGISTERS[args.name]
            print(f"{args.name} = {from_raw(register.fmt, read_reg(port, register.addr))}")
        else:
            show_status(port)
    except (RuntimeError, ValueError) as err:
        raise SystemExit(f"error: {err}") from err
    except OSError as err:  # pyserial's SerialException: the port itself failed (cable pulled)
        raise SystemExit(f"error: the COM port stopped working: {err}") from err


def self_test() -> None:
    """Run the step 1..3 checks against the fake FPGA (no board needed)."""
    from fake_fpga import FakeFpga

    # Step 1: conversions.
    assert gain_to_q3_13(2.0) == 0x4000
    assert gain_to_q3_13(1 / 32) == 256
    assert gain_to_q3_13(-0.5) == 0xF000  # -4096 in 16-bit two's complement
    assert q3_13_to_gain(0xF000) == -0.5
    assert threshold_to_q0_16(0.125) == 0x2000
    print("conversions ok")

    # Step 2: send_command.
    fake = FakeFpga()
    assert send_command(fake, 0x01, 0x1000) == bytes([ACK])  # write out_gain 0.5
    assert send_command(fake, 0x81, 0) == bytes([ACK, 0x10, 0x00])  # read it back
    fake.lose_next_byte()  # a byte goes missing...
    assert send_command(fake, 0x02, 0x4000) == bytes([ACK])  # ...the retry still works
    fake.lose_next_reply()  # the reply goes missing...
    assert send_command(fake, 0x02, 0x4000) == bytes([ACK])  # ...still works
    try:
        send_command(fake, 0x10, 0x1234)  # write to read-only: NAK
        raise AssertionError("NAK did not raise")
    except RuntimeError:
        pass
    print("send_command ok")

    # Step 3: write_reg / read_reg.
    write_reg(fake, 0x03, 0x1234)
    assert read_reg(fake, 0x03) == 0x1234
    assert read_reg(fake, 0x01) == 0x1000  # out_gain written above
    assert read_reg(fake, 0x7F) == EXPECTED_VERSION  # version (12: faster UART)
    print("write_reg / read_reg ok")

    # Step 4: helpers.
    assert to_raw("q3_13", "0.5") == 0x1000
    assert to_raw("bits", "0x85") == 0x85
    assert from_raw("q0_16", 0x2000) == "0.1250"
    # Every format in REGISTERS has an entry in FORMATS (else from_raw: KeyError).
    assert {register.fmt for register in REGISTERS.values()} <= set(FORMATS)
    print("to_raw / from_raw ok")

    # Stage 2: tremolo depth and rate.
    assert depth_to_q1_15(0.5) == 0x4000
    assert depth_to_q1_15(1.0) == 0x8000
    assert depth_to_q1_15(0.0) == 0
    assert q1_15_to_depth(0x8000) == 1.0
    for bad in (-0.1, 1.01):
        try:
            depth_to_q1_15(bad)
            raise AssertionError(f"depth {bad} did not raise")
        except ValueError:
            pass
    assert rate_to_reg(5.0) == 1748  # 1747.6 rounded
    assert abs(reg_to_rate(1748) - 5.0011) < 1e-4
    assert rate_to_reg(150.0) == 0xCCCD  # top_tb's rate
    assert reg_to_rate(0xFFFF) < 188
    try:
        rate_to_reg(200.0)
        raise AssertionError("rate 200 Hz did not raise")
    except ValueError:
        pass
    fake = FakeFpga()
    assert read_reg(fake, 0x04) == 0x4000  # default depth 0.5
    assert read_reg(fake, 0x05) == 1748  # default rate 5 Hz
    write_reg(fake, 0x05, to_raw("rate", "6.5"))
    assert from_raw("rate", read_reg(fake, 0x05)) == "6.50 Hz"
    fake.switches = 0b1000  # SW3 up
    assert read_reg(fake, 0x10) == 0x108  # tone on (bit 3), SW3 (bit 8)
    write_reg(fake, 0x00, 0x82)  # PC control, soft clip only
    assert read_reg(fake, 0x10) == 0x182  # tone off, SW3 still shown
    print("tremolo depth / rate ok")

    # Stage 3: delay time, feedback and mix.
    assert delay_to_reg(250.0) == 12000  # top's default
    assert delay_to_reg(682.6) == 32765  # 32764.8, rounded
    assert delay_to_reg(682.65) == 0x7FFF  # 32767.2: the longest delay
    assert reg_to_delay(12000) == 250.0
    assert reg_to_delay(0x8000) == reg_to_delay(0x7FFF)  # the FPGA clamps: report that
    for bad in (0.0, -5.0, 683.0):
        try:
            delay_to_reg(bad)
            raise AssertionError(f"delay {bad} ms did not raise")
        except ValueError:
            pass
    assert feedback_to_q1_15(0.5) == 0x4000
    assert feedback_to_q1_15(0.0) == 0
    assert feedback_to_q1_15(0.99) == 32440  # 32440.32
    for bad in (1.0, 0.99999, 1.5, -0.1):
        try:
            feedback_to_q1_15(bad)
            raise AssertionError(f"feedback {bad} did not raise")
        except ValueError:
            pass
    assert to_raw("q1_15", "1.0") == 0x8000  # mix 1.0 is fine (echo only)
    fake = FakeFpga()
    assert read_reg(fake, 0x06) == 12000  # default 250 ms
    assert read_reg(fake, 0x07) == 0x4000  # default feedback 0.5
    assert read_reg(fake, 0x08) == 0x4000  # default mix 0.5
    write_reg(fake, 0x00, 0x10)  # delay bit without PC control: still off
    assert read_reg(fake, 0x10) & 0x200 == 0
    write_reg(fake, 0x00, 0x90)  # PC control + delay
    assert read_reg(fake, 0x10) == 0x280  # delay on (bit 9), PC (bit 7); bits 4..6 = SW0..SW2, off
    write_reg(fake, 0x06, to_raw("delay", "300"))
    assert from_raw("delay", read_reg(fake, 0x06)) == "300.0 ms"
    print("delay time / feedback / mix ok")

    # Stage 4: the mod delay (chorus / flanger).
    assert mod_ms_to_reg(1.0) == 1536  # top's default base: 48 samples x 32
    assert mod_ms_to_reg(5.0) == 0x1E00  # top's default depth: 240 samples
    assert mod_ms_to_reg(15.0) == 0x5A00  # a chorus base: 720 samples
    assert mod_ms_to_reg(0.0) == 0  # no sweep (depth) / bottom of the clamp (base)
    assert mod_ms_to_reg(2.5 / 48) == 80  # 2.5 samples: a fraction survives (top_tb's base)
    assert mod_ms_to_reg(42.66) == 65526  # 65525.76, rounded
    for bad in (42.67, 50.0, -0.1):  # 42.67 ms = 65541: over 16 bits
        try:
            mod_ms_to_reg(bad)
            raise AssertionError(f"mod time {bad} ms did not raise")
        except ValueError:
            pass
    assert reg_to_mod_ms(1536) == 1.0
    assert reg_to_mod_ms(0x1E00) == 5.0
    assert reg_to_mod_ms(0xFFFF) == 0xFFFF / 32 * 1000 / SAMPLE_RATE  # the longest, ~42.666 ms
    assert to_raw("rate", "0.25") == 87  # top's default mod rate: the tremolo's format
    assert to_raw("feedback", "0.5") == 0x4000
    fake = FakeFpga()
    assert [read_reg(fake, r) for r in range(0x09, 0x0E)] == [87, 1536, 7680, 16384, 16384]
    write_reg(fake, 0x00, 0x20)  # mod delay bit without PC control: still off
    assert read_reg(fake, 0x10) & 0x400 == 0
    write_reg(fake, 0x00, 0xA0)  # PC control + mod delay
    assert read_reg(fake, 0x10) == 0x480  # mod delay on (bit 10), PC (bit 7)
    write_reg(fake, 0x0A, to_raw("mod_ms", "15"))
    assert from_raw("mod_ms", read_reg(fake, 0x0A)) == "15.00 ms"
    print("mod delay base / depth / rate / feedback / mix ok")

    # Stage 5: the reverb.
    assert to_raw("reverb_fb", "0.84") == 27525  # top's default
    assert to_raw("reverb_fb", "0.98") == 32113  # reverb_stage's clamp: still allowed
    assert to_raw("reverb_damp", "0.2") == 6554  # top's default
    assert to_raw("reverb_damp", "0.4") == 13107  # reverb_stage's clamp
    assert to_raw("q1_15", "0.25") == 8192  # top's default mix
    for fmt, bad in (("reverb_fb", "0.99"), ("reverb_fb", "-0.1"), ("reverb_damp", "0.41")):
        try:
            to_raw(fmt, bad)
            raise AssertionError(f"{fmt} {bad} did not raise")
        except ValueError:
            pass
    assert from_raw("reverb_fb", 27525) == "0.84"  # FORMATS: 2 places
    fake = FakeFpga()
    assert [read_reg(fake, r) for r in range(0x11, 0x14)] == [27525, 6554, 8192]
    for unused in (0x0E, 0x0F):  # kept free so the reverb's three stay together
        try:
            read_reg(fake, unused)
            raise AssertionError(f"register 0x{unused:02X} did not NAK")
        except RuntimeError:
            pass
    write_reg(fake, 0x00, 0x40)  # reverb bit without PC control: still off
    assert read_reg(fake, 0x10) & 0x800 == 0
    write_reg(fake, 0x00, 0xC0)  # PC control + reverb
    assert read_reg(fake, 0x10) == 0x880  # reverb on (bit 11), PC (bit 7)
    write_reg(fake, 0x11, to_raw("reverb_fb", "0.9"))
    assert from_raw("reverb_fb", read_reg(fake, 0x11)) == "0.90"  # 29491 / 32768 = 0.89999
    print("reverb feedback / damp / mix ok")

    # Stage 6: the noise gate. The plumbing first (no conversions needed).
    fake = FakeFpga()
    assert [read_reg(fake, r) for r in (0x14, 0x15)] == [2097, 14]  # top's defaults
    write_reg(fake, 0x00, 0x100)  # gate bit without PC control: still off
    assert read_reg(fake, 0x10) & 0x1000 == 0
    write_reg(fake, 0x00, 0x180)  # PC control + gate
    assert read_reg(fake, 0x10) == 0x1080  # gate on (bit 12), PC (bit 7)
    assert from_raw("bits", 0x1080) == "0b001000010000000"  # 15 digits: bits 12 to 14 show
    print("noise gate registers / bits ok")
    # The conversions (user's): top's numbers both ways.
    assert db_to_gate_reg(-60.0) == 2097  # top's default
    assert db_to_gate_reg(-40.0) == 20972  # top_tb's
    assert abs(gate_reg_to_db(2097) - -60.0) < 0.01
    assert fade_ms_to_reg(48.8) == 14  # top's default
    assert fade_ms_to_reg(42.7) == 16
    assert fade_ms_to_reg(10.0) == 68  # top_tb's
    assert abs(reg_to_fade_ms(16) - 42.667) < 0.001
    assert from_raw("gate_db", 2097) == "-60.0 dBFS"
    assert from_raw("gate_ms", 16) == "42.7 ms"
    for fmt, bad in (("gate_db", "-30"), ("gate_db", "0"), ("gate_ms", "0.01"), ("gate_ms", "-5")):
        try:
            to_raw(fmt, bad)  # over 16 bits (-30 dBFS: 66 318; 0.01 ms: 68 267), or negative
            raise AssertionError(f"{fmt} {bad} did not raise")
        except ValueError:
            pass
    # 0 is refused (it would never shut / never fade), and a 0 read back is
    # shown as the lowest real setting.
    for bad in (-133.0, -200.0):  # rounds to 0
        try:
            db_to_gate_reg(bad)
            raise AssertionError(f"gate threshold {bad} dBFS did not raise")
        except ValueError:
            pass
    assert gate_reg_to_db(0) == gate_reg_to_db(1)
    for bad in (0.0, 5000.0):  # divides by 0 / rounds to a step of 0
        try:
            fade_ms_to_reg(bad)
            raise AssertionError(f"gate fade {bad} ms did not raise")
        except ValueError:
            pass
    assert fade_ms_to_reg(1000.0) == 1  # 0.68 rounds to 1: read back as 682.7 ms
    assert reg_to_fade_ms(0) == reg_to_fade_ms(1)
    print("noise gate threshold / fade ok")

    # Stage 7: the compressor. Registers and bits first, then the conversions.
    fake = FakeFpga()
    assert [read_reg(fake, r) for r in (0x16, 0x17, 0x18, 0x19)] == [0xEFB9, 49552, 1174, 0]
    try:
        read_reg(fake, 0x1E)  # the first unused register
        raise AssertionError("register 0x1E did not NAK")
    except RuntimeError:
        pass
    try:
        write_reg(fake, 0x19, 5)  # the gain reduction is read only
        raise AssertionError("write to 0x19 did not NAK")
    except RuntimeError:
        pass
    write_reg(fake, 0x00, 0x200)  # compressor bit without PC control: still off
    assert read_reg(fake, 0x10) & 0x2000 == 0
    write_reg(fake, 0x00, 0x280)  # PC control + compressor
    assert read_reg(fake, 0x10) == 0x2080  # compressor on (bit 13), PC (bit 7)
    assert from_raw("bits", 0x2080) == "0b010000010000000"
    print("compressor registers / bits ok")
    # Round numbers and top_tb's, both ways.
    assert dbfs_to_comp_threshold(-24.0) == 0xF00E  # -4082
    assert dbfs_to_comp_threshold(-40.0) == (-6803) & 0xFFFF  # top_tb's
    assert dbfs_to_comp_threshold(0.0) == 0
    assert dbfs_to_comp_threshold(-192.66) == 0x8000  # -32768, the lowest
    assert abs(comp_threshold_to_dbfs(0xF00E) - -24.0) < 0.01
    assert ratio_to_comp_slope(4.0) == 49152
    assert ratio_to_comp_slope(8.0) == 57344  # top_tb's
    assert ratio_to_comp_slope(1.0) == 0
    assert ratio_to_comp_slope(1e9) == 0xFFFF  # capped: a limiter
    assert comp_slope_to_ratio(49152) == 4.0
    assert comp_slope_to_ratio(0) == 1.0
    assert db_to_comp_makeup(6.0) == 1020
    assert db_to_comp_makeup(3.0) == 510  # top_tb's
    assert db_to_comp_makeup(24.0) == 4082
    assert comp_makeup_to_db(0xFFFF) == comp_makeup_to_db(COMP_MAKEUP_MAX)  # ctrl_regs clamps
    assert abs(comp_reduction_to_db(1024) - 6.0206) < 1e-4
    assert from_raw("comp_dbfs", 0xF00E) == "-24.0 dBFS"
    assert from_raw("comp_ratio", 49152) == "4.0"
    assert from_raw("comp_makeup", 1020) == "6.0 dB"
    assert from_raw("comp_red", 2048) == "12.0 dB"
    for fmt, bad in (
        ("comp_dbfs", "193"),  # over 32767
        ("comp_dbfs", "-193"),  # under -32768
        ("comp_ratio", "0.5"),  # an expander
        ("comp_makeup", "-1"),
        ("comp_makeup", "24.1"),  # 4099: over 12 bits
    ):
        try:
            to_raw(fmt, bad)
            raise AssertionError(f"{fmt} {bad} did not raise")
        except ValueError:
            pass
    fake.comp_reduction = 1532  # what the board might report mid-note
    write_reg(fake, 0x16, to_raw("comp_dbfs", "-30"))
    assert from_raw("comp_dbfs", read_reg(fake, 0x16)) == "-30.0 dBFS"
    assert from_raw("comp_red", read_reg(fake, 0x19)) == "9.0 dB"
    print("compressor threshold / ratio / make-up / reduction ok")

    # Stage 8: the compressor's attack.
    fake = FakeFpga()
    assert read_reg(fake, 0x1A) == 6  # the default, 1.33 ms
    for shift, text in ((4, "0.33"), (5, "0.67"), (6, "1.33"), (7, "2.67"), (8, "5.33")):
        assert from_raw("comp_ms", shift) == f"{text} ms"
        assert to_raw("comp_ms", text) == shift  # what is shown loads back (presets)
        assert ms_to_comp_attack(comp_attack_to_ms(shift)) == shift
    for ms, shift in ((0.24, 4), (1.0, 6), (1.88, 6), (1.89, 7), (4.0, 8), (7.5, 8)):
        assert ms_to_comp_attack(ms) == shift  # the nearest setting
    for value, shift in ((0, 4), (3, 4), (9, 8), (20, 8), (0xFFFF, 8)):
        assert comp_attack_to_ms(value) == comp_attack_to_ms(shift)  # ctrl_regs clamps
    for bad in ("0", "-1", "0.23", "7.6", "inf"):
        try:
            to_raw("comp_ms", bad)
            raise AssertionError(f"compressor attack {bad} ms did not raise")
        except ValueError:
            pass
    write_reg(fake, 0x1A, to_raw("comp_ms", "1.3"))
    assert from_raw("comp_ms", read_reg(fake, 0x1A)) == "1.33 ms"
    print("compressor attack ok")

    # Stage 9: the hum notch: two bits, no registers of its own.
    fake = FakeFpga()
    assert read_reg(fake, 0x7F) == EXPECTED_VERSION  # ctrl_regs version
    write_reg(fake, 0x00, 0x400)  # hum notch bit without PC control: still off
    assert read_reg(fake, 0x10) == 0
    write_reg(fake, 0x00, 0x480)  # PC control + hum notch
    assert read_reg(fake, 0x10) == 0x4080  # hum notch on (bit 14), PC (bit 7)
    assert (CONTROL_BITS["hum_notch"], LIVE_BITS["hum_notch_on"]) == (10, 14)
    print("hum notch bits ok")

    # Stage 10: the tone cutoff.
    fake = FakeFpga()
    assert from_raw("tone_hz", read_reg(fake, 0x1D)) == "3038 Hz"  # the default, row 41
    for hz, row in ((500, 0), (3000, 41), (8000, 63), (490, 0), (8170, 63)):
        assert hz_to_tone_row(hz) == row  # the nearest row
    for row in range(TONE_LAST_ROW + 1):
        shown = from_raw("tone_hz", row).removesuffix(" Hz")
        assert to_raw("tone_hz", shown) == row  # what is shown loads back (presets)
    assert tone_row_to_hz(64) == tone_row_to_hz(0xFFFF) == TONE_HIGHEST_HZ  # ctrl_regs clamps
    for bad in ("0", "-500", "480", "8200", "nan"):
        try:
            to_raw("tone_hz", bad)
            raise AssertionError(f"tone cutoff {bad} Hz did not raise")
        except ValueError:
            pass
    write_reg(fake, 0x1D, to_raw("tone_hz", "1500"))
    assert from_raw("tone_hz", read_reg(fake, 0x1D)) == "1502 Hz"  # row 25
    print("tone cutoff ok")


if __name__ == "__main__":
    # No arguments: run the self-test. With arguments: the command line.
    if len(sys.argv) > 1:
        main()
    else:
        self_test()
