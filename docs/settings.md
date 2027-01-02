# A guide to the settings

What each control on the web page does to the sound, in signal order. Names
in **bold** are as they appear on the page.

**Reading the graphs:** each panel changes one setting and leaves the others
at their power-on values. Darker to lighter blue is low to high. Orange is
the sound going in. They are drawn from the same models the testbenches use,
or from each effect's own formula (`model/settings_graphs.py`). Two are
measured on the real pedal, and say so.

The "try" values are starting points, not rules.

## The chain

```
guitar -> Hum notch -> Noise gate -> Compressor -> Distortion -> Tremolo
       -> Tone -> Chorus / flanger -> Delay -> Reverb -> Output -> amp
```

The order matters: each effect works on what the one before it made. So
Tone tames the fizz of the distortion, and every echo gets the reverb.

**Two words used all through this:**

- **dB** compares two levels. 6 dB down is half the signal. 20 dB down is a
  tenth.
- **dBFS** is a level below the loudest the pedal can hold. 0 dBFS is the
  top, so real sounds are negative: -10 dBFS is loud, -70 dBFS is hiss.

## Hum notch

Takes out mains hum with three very narrow cuts. It only has a switch.

![Hum notch](img/settings_hum_notch.png)

Notes close to a cut get a little quieter: low G (6th string, 3rd fret) by
about 4 dB and open D by about 2 dB. Low E and A hardly change.

- **Try:** on if you can hear hum, off if you can't.

Measured on the real pedal, with tones played in at the three hum
frequencies and at 440 and 1000 Hz. Only the hum goes:

![Hum notch, measured](img/hum_notch_bench.png)

## Noise gate

Mutes the hiss when you stop playing.

![Noise gate](img/settings_gate.png)

- **Threshold** is how loud a note must be to open the gate. The gate waits
  until the note has fallen 6 dB below that, holds for 50 ms, then shuts. In
  the graph the same dying note is cut off at 1.2 s, 0.9 s or 0.6 s. Too low
  and the hiss holds it open; too high and it chops your notes short.
- **Fade** is how long it takes to shut. Short is a hard cut. Long sounds
  more natural. The longest fades only come in big steps (152, 171, 228,
  341 ms), so the value may jump to the nearest.
- **Try:** play nothing, and raise **Threshold** until the hiss stops. Then
  let a note ring, and lower it a little if the end is cut off.

## Compressor

Turns loud notes down, then turns everything up. Quiet picking comes up and
notes seem to ring longer.

![Compressor](img/settings_compressor.png)

In the first three panels, follow a level along the bottom and read off what
comes out. Above the orange line is louder than before, below it is quieter.

- **Threshold** is where it starts. Below the bend nothing is held back.
  Lower means more of your playing is compressed.
- **Ratio** is how hard it holds back above the threshold. At 4, a note 4 dB
  louder comes out only 1 dB louder. 1 does nothing, and 20 is almost a flat
  ceiling.
- **Makeup** turns everything up by the same amount, to win back the level
  it took off. It turns the hiss up too, which is why the gate comes first.
- **Attack** is how quickly it reacts when a loud note starts. Long lets the
  click of the pick through. Short catches it, but a very short one can
  distort low notes. There are five settings: 0.33, 0.67, 1.33, 2.67 and
  5.33 ms.

**Worked example** at the power-on settings: a loud note at -10 dBFS comes
out at -14, and a quiet one at -40 comes out at -33. They were 30 dB apart
and are now 19 dB apart.

- **Try:** watch **Gain reduction** while you play. If it never moves, lower
  **Threshold**. For more sustain, raise **Ratio** and then **Makeup**.

## Distortion

Pushes the note into a limit, so its top and bottom are flattened. That adds
the extra overtones you hear as grit.

**The note is boosted first, then clipped**, so it can come out louder than
it went in. The dotted lines show the boosted note: anything beyond the blue
line is what the clip cuts off or squashes.

![Distortion](img/settings_distortion.png)

- **Soft clip** chooses the kind. Off is a hard clip: flat tops and sharp
  corners, so it's buzzy. On bends smoothly, like an overdriven amp. It
  has a fixed boost of about 3 times, so it's louder than the clean sound,
  and the two settings below disappear.
- **Drive gain** is how hard the note is pushed into the limit. Higher gives
  steeper sides and more distortion, and keeps quieter notes distorted for
  longer as they die away. It hardly changes the loudness.
- **Threshold** is the limit itself. Lower means more distortion, but also
  quieter, because nothing can get past it.
- **Try:** turn up **Drive gain** for more grit. If it's too quiet, turn up
  **Gain** on the Output card rather than **Threshold**.

## Tremolo

Turns the volume up and down smoothly.

![Tremolo](img/settings_tremolo.png)

- **Depth** is how far it dips. 0.2 is a gentle 2 dB, 0.5 dips to half
  (6 dB), and 1 dips to silence.
- **Rate** is how many dips a second.
- **Try:** 5 Hz at 0.5 for a classic amp tremolo. Depth 1 gives a choppy
  sound.

## Tone

Cuts the treble, like the tone knob on a guitar. This is measured on the
real pedal:

![Tone, measured](img/tone_real.png)

- **Cutoff** is where the treble starts to drop. At the cutoff the sound is
  3 dB down; an octave higher it is about 12 dB down, and it keeps falling.
  Lower is darker, higher is brighter.
- **Try:** about 3000 Hz to take the edge off a distortion, 1000 Hz or less
  for a dark, jazzy sound, 8000 Hz for barely any change.

Each step of the slider moves the cutoff by about 4.5 %. The filter glides
to the new value, so moving it shouldn't click.

## Chorus / flanger

Adds a copy of your sound that is slightly late, and keeps changing how
late. Where the two line up the sound gets stronger; where they're opposite
it cancels. One effect makes two sounds, depending mostly on **Base**.

![Chorus / flanger](img/settings_chorus_flanger.png)

- **Base** is the shortest delay, where each sweep starts. Changing it slides
  the whole bar left or right. Under 5 ms is a flanger, a jet-plane whoosh.
  10 to 30 ms is a chorus, like two guitars together.
- **Depth** is how far it sweeps above the base: the length of the bar. More gives more swirl, and
  more wobble in the pitch.
- **Rate** is how many sweeps a second, out and back. At 0.25 Hz each one
  takes 4 s. Faster also adds pitch wobble.
- **Feedback** sends the late copy round again, so you get copies of copies,
  each quieter than the last. They're only a few ms apart, so you don't hear
  them as echoes but as a ringing, metallic sound. Use 0 for a chorus.
- **Mix** goes from your sound only (0) to the late copy only (1). 0.5 is
  the strongest, because the two can cancel completely.

| | Rate | Base | Depth | Feedback | Mix |
|---|---|---|---|---|---|
| Flanger preset | 0.25 Hz | 1 ms | 5 ms | 0.5 | 0.5 |
| Chorus preset | 0.8 Hz | 15 ms | 5 ms | 0 | 0.5 |

## Delay

Echoes. Each bar below is the note or one of its echoes.

![Delay](img/settings_delay.png)

- **Time** is the gap between echoes, up to 680 ms.
- **Feedback** is how much of each echo goes round again. 0 gives one echo.
  At 0.5 each is half the last. At a 250 ms **Time**, they take about 2.5 s
  to die away at 0.5, and about 8 s at 0.8.
- **Mix** goes from your note only (0) to echoes only (1). It turns your
  note down as it turns the echoes up, so a high mix sounds further away.
- **Try:** 100 ms with **Feedback** 0 for a quick slapback, or 300 to 500 ms
  with 0.4 for clear repeats.

To match a song, **Time** = 60 000 / beats per minute gives one echo a beat:
at 120 that's 500 ms.

## Reverb

The sound of a room: thousands of echoes too close together to hear one by
one.

![Reverb](img/settings_reverb.png)

- **Feedback** is the size of the room, as how long the tail lasts. From
  loud to silent (60 dB) takes about 0.5 s at 0.7, 1.1 s at 0.84 and over
  9 s at 0.98. Most of the change is near the top, so move it slowly there.
- **Damp** is how quickly the treble dies. 0 is bright, like tiles. 0.4 is
  dark, like a room with curtains.
- **Mix** goes from your sound only (0) to reverb only (1). Like the delay,
  it turns your own note down as it goes up.

| | Feedback | Damp | Mix |
|---|---|---|---|
| Small room preset | 0.784 | 0.20 | 0.30 |
| Hall preset | 0.938 | 0.12 | 0.35 |

## Output

**Gain** is the level sent to the amp or PC, after every effect. It changes
the loudness only, never the tone.

| Gain | Level |
|---|---|
| 1.0 | full |
| 0.5 | 6 dB down |
| 0.1 | 20 dB down |
| 0.031 | 30 dB down (power-on) |

It starts low so nothing is too loud, and presets don't change it. Turn it
up a little at a time.

## More detail

- Every register and its limits: [uart.md](uart.md) section 5.
- How each effect works inside: the comment at the top of its file in `rtl/`.
