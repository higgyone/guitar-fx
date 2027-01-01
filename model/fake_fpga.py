"""A fake guitar-fx FPGA for testing model/fx.py without a board.

Behaves like cmd_decoder + ctrl_regs (docs/uart.md section 5): the same
registers, defaults and replies. Use it where fx.py would use a pyserial
Serial: it has write(bytes) and read(size).

Differences from the hardware, on purpose:
- No real time. A command left incomplete is treated as timed out the next
  time read() is called: it is discarded and CAN is replied (the FPGA does
  this after 1 ms of silence).
- lose_next_byte(): the next byte written is dropped, as if it never
  arrived, to test fx.py's retry logic. lose_next_reply(): the next reply
  is swallowed, as if lost on the way back.
- For the web app tests: ignore_next_write() ACKs the next register write
  but doesn't store it (so a read-back shows the old value, not what was
  sent); nak_next_write() answers the next write with NAK;
  inject_late_reply() leaves reply bytes waiting, as a reply that came in
  after fx.py stopped waiting would.

The sample capture (registers 0x1B, 0x1C) is the one in docs/uart.md section 5
(v10). There is no audio here, so the samples are made up (_made_up_samples).

Not a DSP model: test plumbing, written by Claude.
"""

import numpy as np

ACK = 0x06
NAK = 0x15
CAN = 0x18

# The effects with no switch on the board, so only the PC can turn them on:
# (bit in the control register 0x00, bit in the live state 0x10).
PC_ONLY_EFFECTS = (
    (4, 9),  # delay
    (5, 10),  # mod delay (chorus / flanger)
    (6, 11),  # reverb
    (8, 12),  # noise gate
    (9, 13),  # compressor
    (10, 14),  # hum notch
)


def bit_is_set(value: int, bit: int) -> bool:
    """Tell whether one bit of a value is 1.

    Args:
        value: e.g. a register's value.
        bit: which bit, 0 = the lowest.

    Returns:
        True if that bit is 1.
    """
    return (value >> bit) & 1 == 1


class FakeFpga:
    """Fake cmd_decoder + ctrl_regs, talking bytes like a serial port."""

    def __init__(self) -> None:
        """Start with the ctrl_regs defaults and the switches all off."""
        self.regs = {
            0x00: 0,  # control: everything off, the switches in charge
            0x01: 256,  # output gain 1/32
            0x02: 16384,  # drive gain 2.0
            0x03: 8192,  # clip threshold 0.125
            0x04: 16384,  # tremolo depth 0.5
            0x05: 1748,  # tremolo rate 5 Hz
            0x06: 12000,  # delay 250 ms
            0x07: 16384,  # feedback 0.5
            0x08: 16384,  # mix 0.5
            0x09: 87,  # mod rate 0.25 Hz
            0x0A: 1536,  # mod base 1 ms (UQ11.5)
            0x0B: 7680,  # mod depth 5 ms
            0x0C: 16384,  # mod feedback 0.5
            0x0D: 16384,  # mod mix 0.5
            0x11: 27525,  # reverb feedback 0.84
            0x12: 6554,  # reverb damp 0.2
            0x13: 8192,  # reverb mix 0.25
            0x14: 2097,  # gate threshold -60 dBFS
            0x15: 14,  # gate fade 48.8 ms
            0x16: 0xEFB9,  # compressor threshold -24.5 dBFS (-4167, two's complement)
            0x17: 49552,  # compressor ratio 4.1
            0x18: 1174,  # compressor make-up +6.9 dB
            0x1A: 6,  # compressor attack shift: 1.33 ms
            0x1D: 41,  # tone cutoff, a row of the table: 3038 Hz
        }
        self.version = 11
        # Register 0x19 (read only): no audio here, so tests set it; None
        # makes it NAK, as a board older than version 7 does.
        self.comp_reduction: int | None = 0
        self.has_capture = True  # False: NAK 0x1B and 0x1C, as version 9 does
        self.captures = 0  # blocks captured so far (it moves the made-up sound on)
        self._block = bytes(2 * 4096)  # the captured samples, high byte first
        self.switches = 0b0000  # SW3 SW2 SW1 SW0, as on the board
        self._rx: list[int] = []  # bytes of the command being received
        self._tx = bytearray()  # reply bytes waiting to be read
        self._lose_byte = False
        self._lose_reply = False
        self._ignore_write = False
        self._nak_write = False
        self.commands = 0  # complete commands seen (for tests)

    def lose_next_byte(self) -> None:
        """Drop the next byte written (simulates a byte lost on the line)."""
        self._lose_byte = True

    def lose_next_reply(self) -> None:
        """Swallow the next reply (simulates a reply lost on the way back)."""
        self._lose_reply = True

    def ignore_next_write(self) -> None:
        """ACK the next register write but don't store it (tests the read-back)."""
        self._ignore_write = True

    def nak_next_write(self) -> None:
        """Answer the next register write with NAK (a failure halfway through a PUT)."""
        self._nak_write = True

    def inject_late_reply(self, data: bytes) -> None:
        """Leave reply bytes waiting, as if a reply arrived after the PC gave up on it.

        Args:
            data: the stray reply bytes, e.g. ACK + two value bytes.
        """
        self._tx += data

    def reset_input_buffer(self) -> None:
        """Throw away the reply bytes waiting, as pyserial's reset_input_buffer does.

        Only the replies (the PC's input); a half-received command stays, as
        it would in the FPGA.
        """
        self._tx.clear()

    def _live(self) -> int:
        """Register 0x10: the live state (effects, switches, PC control).

        Bits: effects 0..3, SW0..SW2 4..6, PC 7, SW3 8, delay 9, mod 10, reverb 11,
        gate 12, compressor 13, hum notch 14.

        The delay, the mod delay, the reverb, the gate, the compressor and
        the hum notch have no switch: each is on only under PC control with
        its bit (4, 5, 6, 8, 9, 10) set.

        Returns:
            The 16-bit live-state value.
        """
        control = self.regs[0x00]
        pc_control = bit_is_set(control, 7)

        # The switches always show, whoever is in charge.
        live = 0
        if bit_is_set(self.switches, 0):
            live |= 1 << 4  # SW0
        if bit_is_set(self.switches, 1):
            live |= 1 << 5  # SW1
        if bit_is_set(self.switches, 2):
            live |= 1 << 6  # SW2
        if bit_is_set(self.switches, 3):
            live |= 1 << 8  # SW3 (bit 7 was already PC control)

        if not pc_control:
            return live | (self.switches & 0b1111)  # effects 0..3 follow SW0..SW3

        live |= 1 << 7
        live |= control & 0b1111  # effects 0..3 follow the control bits
        for control_bit, live_bit in PC_ONLY_EFFECTS:
            if bit_is_set(control, control_bit):
                live |= 1 << live_bit
        return live

    def _reply(self, data: bytes) -> None:
        """Queue reply bytes, unless the next reply is to be lost.

        Args:
            data: the reply bytes.
        """
        if self._lose_reply:
            self._lose_reply = False
            return
        self._tx += data

    def _made_up_samples(self) -> bytes:
        """A block of made-up sound: an E string (330 Hz) picked over and over, with mains hum.

        Each block is a quarter of a second after the last: the note dies away
        and is picked again every 8 blocks. The hum notch takes the hum down
        by 32 dB, as the real one does; no other effect changes anything.

        Returns:
            4096 samples, 16 bits each, high byte first.
        """
        time_s = np.arange(4096) / 48000  # when each sample is taken, in seconds

        # The note: 330 Hz and its harmonics, each weaker than the last. It is
        # picked afresh every 8 blocks, and fades a little in each one.
        blocks_since_picked = self.captures % 8
        loudness = 0.3 * np.exp(-0.4 * blocks_since_picked)
        note = np.zeros(4096)
        for harmonic in range(1, 9):
            amplitude = loudness / harmonic**2
            note += amplitude * np.sin(2 * np.pi * 329.63 * harmonic * time_s)

        # The mains hum, turned down when the hum notch is on.
        notch_is_on = bit_is_set(self._live(), 14)
        hum_gain = 10 ** (-32 / 20) if notch_is_on else 1.0  # -32 dB
        hum = np.zeros(4096)
        for frequency, amplitude in ((50, 0.01), (100, 0.004), (150, 0.006)):
            hum += hum_gain * amplitude * np.sin(2 * np.pi * frequency * time_s)

        # A little hiss: random, but the same each time for a given block.
        random_numbers = np.random.default_rng(self.captures)
        hiss = random_numbers.normal(0, 0.0003, 4096)

        # To 16-bit whole numbers; ">i2" is 2 bytes each, high byte first.
        sound = note + hum + hiss
        return np.round(sound * 32767).astype(">i2").tobytes()

    def _capture_command(self, reg: int, read: bool, value: int) -> None:
        """Act on a command to the sample capture (0x1B start / ready, 0x1C samples).

        Args:
            reg: 0x1B or 0x1C.
            read: a read, not a write.
            value: for a read of 0x1C, the chunk number.
        """
        if not self.has_capture or (reg == 0x1C and not read):
            self._reply(bytes([NAK]))
        elif reg == 0x1C:
            start = (value & 0xF) * 512  # 256 samples, 2 bytes each
            self._reply(bytes([ACK]) + self._block[start : start + 512])
        elif read:
            self._reply(bytes([ACK, 0, 1 if self.captures else 0]))  # ready at once
        else:
            if value & 1:  # bit 0 = start; the other bits do nothing yet
                self._block = self._made_up_samples()
                self.captures += 1
            self._reply(bytes([ACK]))

    def _command(self, byte1: int, value: int) -> None:
        """Act on one complete command, as cmd_decoder + ctrl_regs do.

        Args:
            byte1: register number, bit 7 = read.
            value: 16-bit value (ignored for a read).
        """
        self.commands += 1
        reg = byte1 & 0x7F
        read = bool(byte1 & 0x80)
        if reg in (0x1B, 0x1C):
            self._capture_command(reg, read, value)
            return
        readable = {**self.regs, 0x10: self._live(), 0x7F: self.version}
        if self.comp_reduction is not None:  # None: an older board, without 0x19
            readable[0x19] = self.comp_reduction
        if reg not in readable:
            self._reply(bytes([NAK]))
        elif read:
            v = readable[reg]
            self._reply(bytes([ACK, v >> 8, v & 0xFF]))
        elif reg in self.regs and self._nak_write:
            self._nak_write = False
            self._reply(bytes([NAK]))
        elif reg in self.regs:
            if self._ignore_write:
                self._ignore_write = False  # ACK it, but keep the old value
            else:
                self.regs[reg] = value
            self._reply(bytes([ACK]))
        else:
            self._reply(bytes([NAK]))  # write to a read-only register

    def write(self, data: bytes) -> int:
        """Receive bytes from the PC, as the FPGA's uart_rx would.

        Args:
            data: the bytes sent.

        Returns:
            The number of bytes sent (as pyserial's write does).
        """
        for b in data:
            if self._lose_byte:
                self._lose_byte = False
                continue
            self._rx.append(b)
            if len(self._rx) == 3:
                self._command(self._rx[0], (self._rx[1] << 8) | self._rx[2])
                self._rx = []
        return len(data)

    def read(self, size: int) -> bytes:
        """Return up to size reply bytes, as pyserial's read with a timeout does.

        An incomplete command is timed out first: discarded, CAN replied.

        Args:
            size: the most bytes to return.

        Returns:
            Up to size bytes; fewer (maybe none) if no more replies are waiting.
        """
        if self._rx:
            self._rx = []
            self._reply(bytes([CAN]))
        out = bytes(self._tx[:size])
        del self._tx[:size]
        return out
