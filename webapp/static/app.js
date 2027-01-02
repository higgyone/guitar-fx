// guitar-fx web app: the page's JavaScript (docs/webapp.md section 6).
//
// Keeps a WebSocket open to the server (/ws, docs/webapp.md section 11):
// the server polls the board and pushes the status whenever it changes (and
// at least every 5 s); the page shows it, one card per effect in signal
// order (Q6.1). The switches (each effect on /
// off, and PC control at the top) write with PUT /api/control/{bit}.
//
// Each setting has a slider, a number box and a read-back label. Both write
// with PUT /api/registers/{name}: the slider on every move (Q6.2, the
// "input" event), the number box when you press Enter or leave it. The
// reply (what the board really holds, rounded by the server) only goes in
// the label (Q6.5); the slider and the box move only from the pushed
// status, and not while you are using them.
//
// Each card shows two things for an effect, which can differ:
//   the switch = what the PC asks for (the control register);
//   on / off   = what is really running (the live register). Under
//                "Switches" control, the board's switches decide instead,
//                so the effect switches are greyed out.

// The effects in signal order: the card title, its control bit (the switch;
// null = no switch), the live bit that says it is really on (null = always in
// the chain), its settings (names from fx.py), an optional meter (a
// read-only register from fx.METERS, drawn as a bar), and its help (the
// card's "i" button): what it does, and a line per setting. Taken from rtl/top.vhd's
// header, which says what each effect and setting does in the hardware.
const EFFECTS = [
    {
        title: "Hum notch",
        controlBit: "hum_notch",
        liveBit: "hum_notch_on",
        settings: [],
        help: {
            about:
                "Takes out mains hum: narrow cuts at 50, 100 and 150 Hz. First in the chain, so " +
                "the hum never reaches the other effects. Notes close to a cut get a little quieter: " +
                "low G (6th string, 3rd fret) by about 4 dB, open D by about 2. Fixed, so no settings.",
            settings: {},
        },
    },
    {
        title: "Noise gate",
        controlBit: "gate",
        liveBit: "gate_on",
        settings: ["gate_threshold", "gate_fade"],
        help: {
            about: "Mutes the hiss between notes. Before the other effects, so it listens to the guitar itself.",
            settings: {
                gate_threshold:
                    "Below this the gate shuts. Set it just above the hiss with nothing played; " +
                    "too high cuts off quiet notes.",
                gate_fade:
                    "How long it takes to go quiet once a note has died (after a 50 ms hold). " +
                    "Short: a hard cut; long: a natural fade.",
            },
        },
    },
    {
        title: "Compressor",
        controlBit: "compressor",
        liveBit: "compressor_on",
        settings: ["comp_threshold", "comp_ratio", "comp_makeup", "comp_attack"],
        meter: { name: "comp_reduction", label: "Gain reduction", max: 24 },
        help: {
            about:
                "Evens out the level: turns loud notes down, so quiet ones sit closer to them " +
                "and notes sustain longer. After the gate, before the distortion. The bar " +
                "shows how much it is turning down right now.",
            settings: {
                comp_threshold:
                    "Above this level it starts turning down. Lower: more of the playing is " +
                    "compressed. Its level never goes above about -6 dBFS.",
                comp_ratio:
                    "How hard it turns down above the threshold: 4 means 4 dB in gives 1 dB out. " +
                    "1: none; 20: almost a limiter.",
                comp_makeup: "Gain added after, to win back the level it took off.",
                comp_attack:
                    "How quickly it turns down when a note starts. Long: the pick click comes " +
                    "through; short: the click is caught too, but very short can distort low " +
                    "notes. Five settings only; the box takes the nearest.",
            },
        },
    },
    {
        title: "Distortion",
        controlBit: "distortion",
        liveBit: "distortion_on",
        settings: ["drive_gain", "threshold"],
        help: {
            about:
                "Hard clip: flat-topped and buzzy. Soft clip: rounder, like an overdriven amp. " +
                "The soft clip has its own fixed drive: these two settings only change the hard clip.",
            settings: {
                drive_gain: "How hard the guitar is pushed into the clipper. More: more distortion.",
                threshold:
                    "Where the wave is flattened (0 .. 1 of full scale). Lower: more distortion, " +
                    "and quieter.",
            },
        },
    },
    {
        title: "Tremolo",
        controlBit: "tremolo",
        liveBit: "tremolo_on",
        settings: ["tremolo_depth", "tremolo_rate"],
        help: {
            about: "Turns the volume up and down, like an old amp's tremolo.",
            settings: {
                tremolo_depth: "How far the volume dips: 0 not at all, 1 to silence.",
                tremolo_rate: "Dips per second.",
            },
        },
    },
    {
        title: "Tone",
        controlBit: "tone",
        liveBit: "tone_on",
        settings: ["tone_cutoff"],
        help: {
            about: "Cuts the treble, like a guitar's tone knob turned down: tames the fizz of the distortion.",
            settings: {
                tone_cutoff:
                    "Where the treble starts to drop. Lower: darker; higher: brighter. " +
                    "About 3000 Hz takes the edge off a distortion.",
            },
        },
    },
    {
        title: "Chorus / flanger",
        controlBit: "mod_delay",
        liveBit: "mod_delay_on",
        settings: ["mod_rate", "mod_base", "mod_depth", "mod_feedback", "mod_mix"],
        help: {
            about:
                "One effect, two sounds: a short delay sweeping up and down, mixed with the dry " +
                "sound. Flanger (a jet-plane whoosh): base about 1 ms, feedback 0.5. Chorus (a " +
                "shimmer, like two guitars): base 15 .. 25 ms, feedback 0. The Flanger and " +
                "Chorus presets set them up.",
            settings: {
                mod_rate: "How fast it sweeps. Flanger about 0.25 Hz, chorus about 0.8.",
                mod_base: "The shortest delay. Under 5 ms: flanger; 10 .. 30 ms: chorus.",
                mod_depth: "How far it sweeps above the base. More: more swirl and pitch wobble.",
                mod_feedback: "Feeds the output back in: a sharper, ringing flanger. 0 for a chorus.",
                mod_mix: "Dry to effect. 0.5 gives the strongest sweep.",
            },
        },
    },
    {
        title: "Delay",
        controlBit: "delay",
        liveBit: "delay_on",
        settings: ["delay_time", "delay_feedback", "delay_mix"],
        help: {
            about: "Echoes that repeat and fade. After the other effects, so it repeats the finished sound.",
            settings: {
                delay_time: "Time between echoes, up to 680 ms. About 100 ms: slapback; 300 .. 500 ms: clear echoes.",
                delay_feedback: "How long the echoes go on: 0 one echo, 0.9 many.",
                delay_mix: "Echo level against the dry sound.",
            },
        },
    },
    {
        title: "Reverb",
        controlBit: "reverb",
        liveBit: "reverb_on",
        settings: ["reverb_feedback", "reverb_damp", "reverb_mix"],
        help: {
            about: "The sound of a room. Last, so the echoes get the room too.",
            settings: {
                reverb_feedback: "Room size: how long the tail lasts. 0.70 small .. 0.98 huge.",
                reverb_damp: "How fast the treble dies in the tail: 0 bright, 0.4 dark.",
                reverb_mix: "Reverb level against the dry sound.",
            },
        },
    },
    {
        title: "Output",
        controlBit: null,
        liveBit: null,
        settings: ["out_gain"],
        help: {
            about: "The level out to the PC or amp, after every effect. Not saved in presets; Default resets it.",
            settings: {
                out_gain: "0 .. 1. Kept low at start-up, so nothing is too loud.",
            },
        },
    },
];

// Every switch on the page: the PC control one at the top, one per effect,
// and soft clip (in the distortion card).
const SWITCH_BITS = ["pc_control", "soft_clip", ...EFFECTS.map((e) => e.controlBit).filter((b) => b !== null)];

// Settings that only the hard clip uses: hidden while the soft clip is on.
const HARD_CLIP_SETTINGS = ["drive_gain", "threshold"];

const REFRESH_MS = 1000; // retry the register list this often (x3) until the server answers

// The live WebSocket (section 11). The server pushes at least every 5 s
// (Q11.7); this long with nothing means the connection is lost (a phone
// asleep, out of Wi-Fi range): drop it and connect again, waiting 1 s, then
// 2, 4, up to RETRY_MAX_MS between tries.
const LOST_MS = 10000;
const RETRY_MAX_MS = 10000;
const CLOSE_WRONG_TOKEN = 4401; // server.py: wrong, missing or late token

// How long to wait for the server before giving up on a request. Over the
// Wi-Fi (server.py --lan) a reply can go missing (phone asleep, out of
// range); without a limit a switch would stay greyed out for minutes.
const TIMEOUT_MS = 5000;

// Known and accepted for now (code review 2026-12-06): after an error the
// switches keep their last positions, greyed out, while the values show "?".

// The token (server.py --lan): kept in sessionStorage under this name.
// sessionStorage belongs to this one browser tab and is forgotten when the
// tab closes (docs/webapp.md Q5.1); localStorage would keep it for anyone
// who later uses this browser.
const TOKEN_KEY = "guitar-fx-token";

// Element ids are prefixed so names can't clash: "live-tremolo_on" for a
// live bit, "setting-delay_time" for a setting's read-back label,
// "slider-..." and "box-..." for its slider and number box, "switch-tremolo"
// for a switch, "page-..." for the header.

// Each setting's slider range, unit and decimal places, from GET
// /api/registers (filled in by loadRegisters before the cards are built):
// {name: {slider, unit, decimals}}. slider is {min, max, step}, in the unit;
// a setting that only takes certain values also has stops: [values].
const REGISTERS = {};
const MOST_MARKS = 10; // a slider with more stops than this has no mark under each

// Per setting: is a PUT on its way, and the newest value waiting to go
// after it. A slider fires dozens of "input" events a second; sending one at
// a time and only the newest of those that piled up keeps the writes in
// order and skips the in-between values (docs/webapp.md Q5.2, Q6.2).
// lastWrites: the server's write count in its last PUT reply (Q11.8). A
// status with a lower count was read before that write, so its value for
// this setting is the old one: it is ignored, not put back for a moment.
// {name: {inFlight, waiting: "text" or null, dragging, lastWrites: n}}
const SENDING = {};

// The newest status shown. A push can come in while a setting's own PUT is
// still on its way (the WebSocket is quicker than the PUT's reply): the
// setting is busy then and skips it, and nothing more may come until the
// 5 s keep-alive. So when the reply is in, the setting is shown from this.
let lastStatus = null;

// The same check for the switches as lastWrites makes for a setting: the
// server's write count when the switches now on the page were read. Anything
// with a lower count is older, and is not shown.
let switchesWrites = 0;

// A register or bit name as the page shows it: "drive_gain" -> "drive gain".
// Only on the page: the server and fx.py keep the underscores.
function pretty(name) {
    return name.replaceAll("_", " ");
}

// What the settings' names start with to say which effect they belong to.
const EFFECT_PREFIXES = ["gate_", "comp_", "tremolo_", "tone_", "mod_", "delay_", "reverb_", "out_"];

// A setting's name on its own effect's card, where the effect's name needn't
// be said again, with a capital: "reverb_mix" -> "Mix". Away from the card (the "Last change"
// line, errors, screen readers) the full name from pretty() is still used.
function shortName(name) {
    for (const prefix of EFFECT_PREFIXES) {
        if (name.startsWith(prefix)) {
            return withCapital(pretty(name.slice(prefix.length)));
        }
    }
    return withCapital(pretty(name)); // no effect in it: "drive_gain" -> "Drive gain"
}

// Text with its first letter a capital: "drive gain" -> "Drive gain".
function withCapital(text) {
    return text.charAt(0).toUpperCase() + text.slice(1);
}

// Read something out to screen readers: they speak whatever is put in
// "page-announce". For news that doesn't come from the control being used:
// errors, presets, the connection. Not for every slider move or meter
// change, which would never stop talking. Things said close together go in one go,
// so the second doesn't replace the first; emptying the line first makes the
// same words twice count as news.
let toAnnounce = [];

function announce(text) {
    const line = document.getElementById("page-announce");
    toAnnounce.push(text);
    if (toAnnounce.length > 1) {
        return; // the timer below is already set
    }
    line.textContent = "";
    setTimeout(() => {
        line.textContent = toAnnounce.join(" ");
        toAnnounce = [];
    }, 100);
}

// Show why a control was refused, in the line beside it, and mark the control
// as wrong for screen readers. "" clears both. name: a setting or a switch's bit.
function showError(name, text) {
    const line = document.getElementById(`error-${name}`);
    const control = document.getElementById(`box-${name}`) || document.getElementById(`switch-${name}`);
    line.textContent = text;
    if (text) {
        control.setAttribute("aria-describedby", line.id);
    } else {
        control.removeAttribute("aria-describedby");
        control.removeAttribute("aria-invalid");
    }
}

// Every old error gone: a preset has just set everything.
function clearErrors() {
    for (const name of [...Object.keys(SENDING), ...SWITCH_BITS]) {
        showError(name, "");
    }
}

// Grey a control out, or bring it back. The browser takes the focus off a
// control that is greyed out: remember which one it was, so giveFocusBack can
// return it when the board answers again.
let lostFocus = null;

function setDisabled(control, off) {
    if (off && !control.disabled && document.activeElement === control) {
        lostFocus = control;
    }
    control.disabled = off;
}

// Only if nothing else has been picked since (the focus is on the page itself).
function giveFocusBack() {
    const control = lostFocus;
    lostFocus = null;
    const nowhere = document.activeElement === document.body || document.activeElement === control;
    if (control !== null && !control.disabled && nowhere) {
        control.focus({ preventScroll: true });
    }
}

// Make one element with some text in it. textContent (not innerHTML) puts
// the text in as plain text, so nothing in it can be taken as HTML.
function makeElement(tag, text, id) {
    const element = document.createElement(tag);
    element.textContent = text;
    if (id) {
        element.id = id;
    }
    return element;
}

// Make one switch (Pico draws a checkbox with role="switch" as a toggle),
// inside a <label> with its text. Clicking it calls setControlBit.
function makeSwitch(bit, text) {
    const label = document.createElement("label");
    const input = document.createElement("input");
    input.type = "checkbox";
    input.setAttribute("role", "switch");
    input.id = `switch-${bit}`;
    input.disabled = true; // until the first status says what it should show
    // Waiting for the last press's reply: ignore this one.
    input.addEventListener("click", (event) => {
        if (input.dataset.busy === "yes") {
            event.preventDefault();
        }
    });
    input.addEventListener("change", () => setControlBit(bit, input));
    label.appendChild(input);
    label.appendChild(document.createTextNode(` ${text}`));
    return label;
}

// Build the cards once: an <article> per effect, a line per setting.
// The values start as "?"; showStatus fills them in.
function buildCards() {
    document.getElementById("page-pc-switch").appendChild(makeSwitch("pc_control", "PC control"));

    const cards = document.getElementById("cards");
    for (const effect of EFFECTS) {
        const article = document.createElement("article");

        const header = document.createElement("header");
        const row = document.createElement("div");
        row.className = "switch-row";
        const help = makeHelp(effect);
        // The title is a heading, so screen readers can jump between effects.
        const title = makeElement("h2", "", help.id.replace("help-", "title-"));
        title.className = "card-title";
        if (effect.controlBit !== null) {
            title.appendChild(makeSwitch(effect.controlBit, effect.title));
        } else {
            title.appendChild(makeElement("strong", effect.title));
        }
        row.appendChild(title);
        article.setAttribute("aria-labelledby", title.id);
        row.appendChild(makeInfoButton(help, `What does ${effect.title} do?`));
        header.appendChild(row);
        if (effect.liveBit !== null) {
            header.appendChild(makeElement("small", "Running: ?", `live-${effect.liveBit}`));
        }
        if (effect.controlBit !== null) {
            header.appendChild(makeErrorLine(effect.controlBit));
        }
        header.appendChild(help); // under "running", so that stays by its switch
        article.appendChild(header);

        if (effect.controlBit === "distortion") {
            article.appendChild(makeSwitch("soft_clip", "Soft clip (off = hard clip)"));
            article.appendChild(makeErrorLine("soft_clip"));
            // What really clips: under Switches control the board's switch
            // decides, whatever the (greyed-out) soft clip switch shows.
            article.appendChild(makeElement("p", "Clipping: ?", "live-soft_clip"));
        }

        if (effect.meter) {
            article.appendChild(makeMeter(effect.meter));
        }
        for (const name of effect.settings) {
            article.appendChild(makeSetting(name));
        }
        cards.appendChild(article);
    }

    // A release anywhere on the page ends any slider drag. So does a
    // cancelled pointer: on a touch screen the browser can take a drag over
    // to scroll the page, and then sends pointercancel, not pointerup.
    const endDrags = () => {
        for (const state of Object.values(SENDING)) {
            state.dragging = false;
        }
    };
    window.addEventListener("pointerup", endDrags);
    window.addEventListener("pointercancel", endDrags);
}

// The line beside a switch or a setting for its error; not there while empty.
function makeErrorLine(name) {
    const line = makeElement("small", "", `error-${name}`);
    line.className = "control-error";
    return line;
}

// Make one meter: its label and value on one line, then a bar (a
// <progress>, which Pico draws) from 0 to meter.max in the register's unit.
// No slider: the value is read only, and changes as you play.
function makeMeter(meter) {
    const block = document.createElement("div");
    const line = makeElement("label", `${meter.label}: `);
    line.appendChild(makeElement("strong", "?", `meter-${meter.name}`));
    block.appendChild(line);
    const bar = document.createElement("progress");
    bar.id = `bar-${meter.name}`;
    bar.max = meter.max;
    bar.value = 0;
    bar.setAttribute("aria-label", meter.label);
    block.appendChild(bar);
    return block;
}

// Show one meter from a status: its text, and the bar (capped at its max).
// null: the board doesn't have it (an older bitstream).
function showMeter(meter, shown) {
    const text = document.getElementById(`meter-${meter.name}`);
    const bar = document.getElementById(`bar-${meter.name}`);
    if (shown === null || shown === undefined) {
        text.textContent = "not on this board";
        bar.value = 0;
        return;
    }
    text.textContent = shown.text;
    bar.value = Math.min(shown.value, meter.max);
}

// Make one setting: its name and read-back label on one line, then the
// slider and the number box. Both start greyed out until the first status.
function makeSetting(name) {
    const info = REGISTERS[name];
    const unit = info.unit ? ` (${info.unit})` : ""; // for screen readers: on the page it is in the box
    SENDING[name] = { inFlight: false, waiting: null, dragging: false, lastWrites: 0 };

    const block = document.createElement("div");
    block.id = `block-${name}`; // hidden as a whole when it doesn't apply (soft clip)
    const line = makeElement("label", `${shortName(name)}: `);
    line.appendChild(makeElement("strong", "?", `setting-${name}`));
    block.appendChild(line);

    const row = document.createElement("div");
    row.setAttribute("role", "group"); // Pico puts a group's children side by side

    const slider = document.createElement("input");
    slider.type = "range";
    slider.id = `slider-${name}`;
    if (info.slider.stops) {
        // Only certain values: the slider's own value is the stop's number, 0, 1, ...
        slider.min = 0;
        slider.max = info.slider.stops.length - 1;
        slider.step = 1;
    } else {
        slider.min = info.slider.min;
        slider.max = info.slider.max;
        slider.step = info.slider.step;
    }
    slider.disabled = true;
    slider.setAttribute("aria-label", pretty(name));

    const box = document.createElement("input");
    box.type = "number";
    box.id = `box-${name}`;
    box.step = "any"; // the number box takes anything fx.py accepts, not just slider steps
    box.inputMode = "decimal"; // the iPhone shows a number pad with a "." key
    box.disabled = true;
    box.setAttribute("aria-label", `${pretty(name)} value${unit}`);

    // Slider: send on every move, and copy the value into the box as you go.
    // dragging: set on press; cleared on "change" (fires on release), on
    // lostpointercapture, and by the page-wide pointerup / pointercancel
    // listeners in buildCards (the pointer can leave the slider while dragging).
    slider.addEventListener("pointerdown", () => (SENDING[name].dragging = true));
    slider.addEventListener("change", () => (SENDING[name].dragging = false));
    slider.addEventListener("lostpointercapture", () => (SENDING[name].dragging = false));
    slider.addEventListener("input", () => {
        const value = sliderValue(name);
        box.value = fixed(name, value);
        describeSlider(name);
        sendSetting(name, value);
    });
    // Number box: "change" fires on Enter or when the box loses focus. Also
    // when it is greyed out with a number half typed (the connection went):
    // that number wasn't finished, so it isn't sent.
    box.addEventListener("change", () => {
        if (box.value !== "" && !box.disabled) {
            sendSetting(name, box.value);
        }
    });

    const stops = info.slider.stops;
    if (stops && stops.length <= MOST_MARKS) {
        row.appendChild(withDetents(name, slider));
    } else {
        row.appendChild(slider); // no stops, or too many to mark each one
    }
    row.appendChild(withUnit(box, info.unit));
    block.appendChild(row);
    block.appendChild(makeErrorLine(name));
    return block;
}

// A number box with its unit shown inside, at the right (index.html's .value-box
// styles). A number box can only hold a number, so the unit is laid over it,
// and the box keeps that much room clear. No unit (a ratio, a mix): just the box.
function withUnit(box, unit) {
    const holder = document.createElement("div");
    holder.className = "value-box";
    holder.appendChild(box);
    if (unit) {
        const text = makeElement("span", unit);
        text.setAttribute("aria-hidden", "true"); // the box's aria-label has it
        holder.appendChild(text);
        box.style.paddingRight = `calc(${unit.length}ch + 1.25rem)`;
    }
    return holder;
}

// A slider with stops, plus a mark and its value under each one (index.html's
// .detents styles line them up with the thumb). The marks are only to look at:
// screen readers get the value from the slider itself (describeSlider).
function withDetents(name, slider) {
    const holder = document.createElement("div");
    holder.className = "detents";
    const marks = document.createElement("div");
    marks.className = "detent-marks";
    marks.setAttribute("aria-hidden", "true");
    for (const stop of REGISTERS[name].slider.stops) {
        marks.appendChild(makeElement("span", fixed(name, stop)));
    }
    holder.appendChild(slider);
    holder.appendChild(marks);
    return holder;
}

// A setting's value as text with its format's decimal places (fx.FORMATS),
// so the number box matches the label: 3.00, not 3, for a 2-place format.
function fixed(name, value) {
    return Number(value).toFixed(REGISTERS[name].decimals);
}

// The value a setting's slider stands at, as text in the setting's unit.
function sliderValue(name) {
    const position = document.getElementById(`slider-${name}`).value;
    const stops = REGISTERS[name].slider.stops;
    return stops ? String(stops[position]) : position;
}

// Move a setting's slider to a value in the setting's unit. With stops, to the
// nearest one (the server's values are the stops, so normally exactly).
function moveSlider(name, value) {
    const slider = document.getElementById(`slider-${name}`);
    const stops = REGISTERS[name].slider.stops;
    if (stops) {
        const distances = stops.map((stop) => Math.abs(stop - value));
        slider.value = distances.indexOf(Math.min(...distances));
    } else {
        slider.value = value; // a value past the slider's ends sits at the end
    }
    describeSlider(name);
}

// Tell screen readers the slider's value with its unit ("1.33 ms"): on its own
// a slider says only its number (with stops, the stop's number).
function describeSlider(name) {
    const text = `${fixed(name, sliderValue(name))} ${REGISTERS[name].unit}`.trim();
    document.getElementById(`slider-${name}`).setAttribute("aria-valuetext", text);
}

// Is this setting being used right now? Then a pushed status leaves its
// slider and box alone, so it can't pull them back under your hand.
function settingBusy(name) {
    const state = SENDING[name];
    const box = document.getElementById(`box-${name}`);
    return state.dragging || state.inFlight || state.waiting !== null || document.activeElement === box;
}

// Send one setting: PUT /api/registers/{name} with {"value": "text"}.
// Only one PUT per setting at a time: a value that comes while one is on its
// way waits, and replaces any value already waiting (only the newest goes).
async function sendSetting(name, text) {
    markPresetChanged();
    const state = SENDING[name];
    if (state.inFlight) {
        state.waiting = text;
        return;
    }
    state.inFlight = true;
    const result = await askServer(`/api/registers/${name}`, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ value: text }),
    });
    state.inFlight = false;

    const action = document.getElementById("page-action");
    if (result.ok) {
        state.lastWrites = result.body.writes;
        // The read-back goes in the label only (Q6.5), never the slider.
        document.getElementById(`setting-${name}`).textContent = result.body.text;
        action.textContent = `Last change: ${pretty(name)} ${result.body.text}`;
        showError(name, "");
    } else {
        action.textContent = `Last change FAILED: ${pretty(name)} = ${text}: ${result.error}`;
        showError(name, `${text} was not set: ${result.error}`);
        // The box is only wrong while it still shows the refused number.
        const box = document.getElementById(`box-${name}`);
        if (box.value === text) {
            box.setAttribute("aria-invalid", "true");
        }
        if (!state.dragging && state.waiting === null) {
            announce(`${pretty(name)}: ${text} was not set: ${result.error}`); // once, not all through a drag
        }
    }

    if (state.waiting !== null) {
        const next = state.waiting;
        state.waiting = null;
        sendSetting(name, next);
    } else if (lastStatus !== null) {
        // Catch up with a push skipped while this was busy (see lastStatus).
        // Not if that push was read before this write: showSetting checks.
        showSetting(name, lastStatus.settings[name], lastStatus.writes);
    }
}

// Put a setting's value from the status on the page: the label, slider and
// box (setting null: the board doesn't have it, so they are greyed out),
// unless someone is using the setting, or the status was read before the
// setting's last write (writes, the server's count, is lower: Q11.8): then
// it holds the value from before, and would pull everything back for a
// moment. A later status brings it.
function showSetting(name, setting, writes) {
    const slider = document.getElementById(`slider-${name}`);
    const box = document.getElementById(`box-${name}`);
    if (setting === null) {
        // The board doesn't have this register (an older bitstream: the
        // version warning at the top says so). Nothing to show or set.
        document.getElementById(`setting-${name}`).textContent = "not on this board";
        setDisabled(slider, true);
        setDisabled(box, true);
        return;
    }
    // Just back from being greyed out: anything still in the box is old.
    if (box.disabled && document.activeElement === box) {
        box.blur(); // giveFocusBack returns the focus, after the value is in
    }
    setDisabled(slider, false);
    setDisabled(box, false);
    if (settingBusy(name) || writes < SENDING[name].lastWrites) {
        return;
    }
    document.getElementById(`setting-${name}`).textContent = setting.text;
    moveSlider(name, setting.value);
    box.value = fixed(name, setting.value);
    box.removeAttribute("aria-invalid"); // the board's own value: right again
}

// Set every switch from the control register (what the PC asks for).
// Effect switches only work under PC control, so grey them out otherwise.
// A switch waiting for its own PUT reply is left alone (it is busy).
// writes: the server's write count when control was read. If it is lower than
// the last one shown, this is an old status that arrived late: showing it
// would flip a switch back for a moment.
function showSwitches(control, writes) {
    if (writes < switchesWrites) {
        return;
    }
    switchesWrites = writes;
    for (const bit of SWITCH_BITS) {
        const input = document.getElementById(`switch-${bit}`);
        if (input.dataset.busy === "yes") {
            continue;
        }
        input.checked = control[bit];
        setDisabled(input, bit !== "pc_control" && !control.pc_control);
    }
}

// Put one status (pushed, or a preset load's reply) on the page.
function showStatus(status) {
    lastStatus = status;
    document.getElementById("page-version").textContent = status.version;
    // The board and fx.py must agree on the register map (version 0x7F).
    const warning = document.getElementById("page-version-warning");
    const wrongVersion = status.version_ok
        ? ""
        : `WARNING: the board is version ${status.version}, fx.py expects ${status.version_expected}. ` +
          "Settings may go to the wrong registers: re-flash the board, or update fx.py.";
    if (warning.textContent !== wrongVersion) {
        warning.textContent = wrongVersion;
        if (wrongVersion) {
            announce(wrongVersion);
        }
    }
    document.getElementById("page-control").textContent = status.live.pc_control ? "PC" : "Switches";
    showSwitches(status.control, status.writes);
    for (const effect of EFFECTS) {
        if (effect.liveBit !== null) {
            const running = status.live[effect.liveBit] ? "on" : "off";
            document.getElementById(`live-${effect.liveBit}`).textContent = ` Running: ${running}`;
            showInSideBar(effect.title, running);
        }
        if (effect.meter) {
            showMeter(effect.meter, (status.meters || {})[effect.meter.name]);
        }
        for (const name of effect.settings) {
            showSetting(name, status.settings[name], status.writes);
        }
    }
    const soft = status.live.soft_clip;
    document.getElementById("live-soft_clip").textContent = soft
        ? "Clipping: soft (fixed drive, no settings)"
        : "Clipping: hard";
    // The soft clip has its own fixed drive (rtl/top.vhd): drive gain and
    // threshold only reach the hard clip, so hide them while the soft clip
    // is what really clips (the live bit, so the board's switch counts too).
    // They come back, with their values, when it's hard again.
    for (const name of HARD_CLIP_SETTINGS) {
        document.getElementById(`block-${name}`).hidden = soft;
    }
    giveFocusBack();
}

// After an error, put "?" back in every value, so old numbers don't look
// current, and grey out the switches (they can't work without the board).
function clearValues() {
    lastStatus = null; // old: not to be shown again
    for (const bit of SWITCH_BITS) {
        setDisabled(document.getElementById(`switch-${bit}`), true);
    }
    document.getElementById("page-version").textContent = "?";
    document.getElementById("page-control").textContent = "?";
    for (const effect of EFFECTS) {
        if (effect.liveBit !== null) {
            document.getElementById(`live-${effect.liveBit}`).textContent = " Running: ?";
            showInSideBar(effect.title, "?");
        }
        if (effect.meter) {
            document.getElementById(`meter-${effect.meter.name}`).textContent = "?";
            document.getElementById(`bar-${effect.meter.name}`).value = 0;
        }
        for (const name of effect.settings) {
            document.getElementById(`setting-${name}`).textContent = "?";
            setDisabled(document.getElementById(`slider-${name}`), true);
            setDisabled(document.getElementById(`box-${name}`), true);
        }
    }
    document.getElementById("live-soft_clip").textContent = "Clipping: ?";
}

// The QR code the server prints opens the page as
// http://192.168.1.20:8000/#token=k7mq2xh9ta. The part after "#" (the
// "fragment") stays in the browser: it is never sent to the server, so the
// token doesn't end up in any log. Keep the token, then take it out of the
// address bar, so it isn't on show or shared with a copied link.
function takeTokenFromAddress() {
    const match = window.location.hash.match(/^#token=([a-z0-9]+)$/);
    if (match) {
        sessionStorage.setItem(TOKEN_KEY, match[1]);
        history.replaceState(null, "", window.location.pathname); // same page, no "#token=..."
    }
}

// Show the token box (the server said 401: no token, or a wrong one).
function askForToken() {
    document.getElementById("page-token-form").hidden = false;
}

// The token box: keep what was typed (trimmed, lower case: the iPhone may
// have capitalised it) and hide the box, then connect again at once with it
// (the requests and the start-up retry use it too).
function setUpTokenForm() {
    const form = document.getElementById("page-token-form");
    form.addEventListener("submit", (event) => {
        event.preventDefault(); // stay on the page (a form would normally load a new one)
        const input = document.getElementById("page-token-input");
        sessionStorage.setItem(TOKEN_KEY, input.value.trim().toLowerCase());
        input.value = "";
        form.hidden = true;
        document.getElementById("page-message").textContent = "trying the token…";
        reconnectNow();
    });
}

// Ask the server something and get back either its JSON reply or a clear
// error message. Used by every request, so they all report errors the same
// three ways (docs/webapp.md Q4.2):
//   1. the server can't be reached at all;
//   2. the reply isn't JSON (e.g. a bare "Internal Server Error");
//   3. the server's own verbose error (status 4xx / 5xx, with "detail").
// Returns { ok: true, body } or { ok: false, error: "text to show" }.
// With --lan, every request carries the token in an "Authorization: Bearer
// <token>" header (the standard header for this); a 401 reply shows the token box.
async function askServer(url, options = {}) {
    const headers = { ...options.headers }; // a copy, plus the token if there is one
    const token = sessionStorage.getItem(TOKEN_KEY);
    if (token) {
        headers.Authorization = `Bearer ${token}`;
    }
    // The timeout: an AbortController can cancel the fetch; a timer does
    // that after TIMEOUT_MS. (Works in every Safari; AbortSignal.timeout is
    // shorter but only in Safari 16 and later.) Cancelling only stops the
    // page waiting: a request that reached the server still runs there, so
    // anything but a plain read (GET) may still have been done.
    // The time covers the whole reply, not only its start: the connection
    // can also be lost part-way through.
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
    const request = { ...options, headers: headers, signal: controller.signal };

    const onlyReads = request.method === undefined || request.method === "GET";
    const maybe = onlyReads ? "" : " It may still have been done: check before trying again.";

    let reply; // stays undefined if the server never answered
    let text; // the reply's words, turned into JSON below
    try {
        reply = await fetch(url, request);
        text = await reply.text();
    } catch (err) {
        if (controller.signal.aborted) {
            return {
                ok: false,
                error:
                    `no full answer from the server within ${TIMEOUT_MS / 1000} s ` +
                    `(Wi-Fi? is server.py still running?).${maybe}`,
            };
        }
        if (reply !== undefined) {
            return { ok: false, error: `the connection was lost part-way through the server's reply.${maybe}` };
        }
        return { ok: false, error: "no answer from the server (is server.py running? same Wi-Fi?)" };
    } finally {
        clearTimeout(timer); // the whole reply is in (or it failed): the timer isn't needed
    }
    if (reply.status === 401) {
        askForToken();
    }

    let body;
    try {
        body = JSON.parse(text);
    } catch (err) {
        return { ok: false, error: `error ${reply.status}: the server's reply wasn't JSON (see the server's window)` };
    }

    if (!reply.ok) {
        // Our own errors have "error" and "hint" (Q4.2): show those as words.
        // FastAPI's 422 (a list) or anything else: show it as it came.
        const detail = body.detail;
        if (detail && typeof detail.error === "string") {
            const hint = detail.hint ? ` (${detail.hint})` : "";
            return { ok: false, error: `error ${reply.status}: ${detail.error}${hint}` };
        }
        return { ok: false, error: `error ${reply.status}: ${JSON.stringify(detail)}` };
    }
    return { ok: true, body: body };
}

// Send one switch to the server: PUT /api/control/{bit} with {"on": true / false}.
// The switch looks greyed out and ignores presses ("busy") until the reply, but
// isn't disabled, which would take the keyboard's focus off it; then every switch is set
// from the control value the board really holds (read back by the server).
// The result goes on its own line ("page-action"), which a pushed status
// doesn't touch, so an error stays up until the next click.
async function setControlBit(bit, input) {
    markPresetChanged();
    const action = document.getElementById("page-action");
    const wanted = input.checked ? "on" : "off";
    input.dataset.busy = "yes";
    input.setAttribute("aria-disabled", "true");

    const result = await askServer(`/api/control/${bit}`, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ on: input.checked }),
    });

    input.dataset.busy = "no";
    input.removeAttribute("aria-disabled");
    if (liveSocket === null) {
        setDisabled(input, true); // the connection went while this waited
    }
    if (result.ok) {
        showSwitches(result.body.control, result.body.writes);
        action.textContent = `Last change: ${pretty(bit)} ${wanted}`;
        showError(bit, "");
    } else {
        action.textContent = `Last change FAILED: ${pretty(bit)} ${wanted}: ${result.error}`;
        showError(bit, `Not switched ${wanted}: ${result.error}`);
        announce(`${pretty(bit)} was not switched ${wanted}: ${result.error}`);
    }
    // If it failed, the next pushed status puts the switch back to the board's value.
}

// The live connection (section 11): open it, send the token as the first
// message (Q11.6), then show every status the server pushes. Lost or
// closed: "?" everywhere, and connect again after a wait that doubles each
// time (RETRY_MAX_MS at most). The line "page-message" is about the
// connection only.
let liveSocket = null; // the open (or opening) WebSocket, or null
let retryMs = 1000; // the wait before the next try
let retryTimer = null; // the timer for that try, or null

// Read the connection out when it changes, not at every retry or push.
let connectionSaid = "connected"; // nothing to say when the page first connects

function sayConnection(now, text) {
    if (now !== connectionSaid) {
        connectionSaid = now;
        announce(text);
    }
}

function connectLive() {
    retryTimer = null;
    const message = document.getElementById("page-message");
    // ws: for a page on http:, wss: (encrypted) for one on https:.
    const scheme = window.location.protocol === "https:" ? "wss" : "ws";
    const socket = new WebSocket(`${scheme}://${window.location.host}/ws`);
    liveSocket = socket;
    let watchdog = null;
    // Nothing for LOST_MS (the server sends at least every 5 s): give up on
    // this connection. Its handlers are taken off first, so a close that
    // comes much later can't start a second reconnect.
    const feedWatchdog = () => {
        clearTimeout(watchdog);
        watchdog = setTimeout(() => {
            socket.onclose = null;
            socket.onmessage = null;
            socket.close();
            lostLive("no word from the server for 10 s (Wi-Fi? is server.py still running?)");
        }, LOST_MS);
    };

    socket.onopen = () => {
        // The token as the first message: a WebSocket can't carry an
        // Authorization header. "" without --lan (the server needs a first
        // message either way).
        socket.send(JSON.stringify({ token: sessionStorage.getItem(TOKEN_KEY) || "" }));
        // A new connection may be a restarted server, whose write count
        // starts again at 0: forget the old counts (Q11.8).
        for (const state of Object.values(SENDING)) {
            state.lastWrites = 0;
        }
        switchesWrites = 0;
        feedWatchdog();
    };
    socket.onmessage = async (event) => {
        feedWatchdog();
        retryMs = 1000; // it works: the next loss starts with a short wait again
        const status = JSON.parse(event.data);
        if (status.error !== undefined) {
            // The board failed (Q11.9): the server's own words, as a failed GET did.
            clearValues();
            message.textContent = `error: ${status.error} (${status.hint})`;
            sayConnection("error", message.textContent);
            return;
        }
        showStatus(status);
        message.textContent = "connected";
        sayConnection("connected", "connected again");
        if (presetNames === null) {
            await loadPresetNames();
        }
    };
    socket.onclose = (event) => {
        clearTimeout(watchdog);
        if (event.code === CLOSE_WRONG_TOKEN) {
            askForToken();
            lostLive("the server wants its token (scan the QR code, or type it in)", "token");
        } else {
            lostLive("lost the server (is server.py still running?)");
        }
    };
}

// The connection has gone: say why, "?" everywhere, try again later.
// kind: only a new kind of loss is read out (sayConnection).
function lostLive(why, kind = "lost") {
    liveSocket = null;
    clearValues();
    sayConnection(kind, why);
    document.getElementById("page-message").textContent = `${why}; trying again in ${retryMs / 1000} s`;
    retryTimer = setTimeout(connectLive, retryMs);
    retryMs = Math.min(retryMs * 2, RETRY_MAX_MS);
}

// Connect again now, not at the next retry (a token was just typed in).
function reconnectNow() {
    if (retryTimer !== null) {
        clearTimeout(retryTimer);
        retryMs = 1000;
        connectLive();
    }
}

// Get the slider ranges and units (GET /api/registers) once at the start;
// try again every few seconds until the server answers, since the cards
// can't be built without them.
async function loadRegisters() {
    const result = await askServer("/api/registers");
    if (!result.ok) {
        document.getElementById("page-message").textContent = result.error;
        sayConnection("lost", result.error);
        return false;
    }
    for (const register of result.body) {
        REGISTERS[register.name] = {
            slider: register.slider,
            unit: register.unit,
            decimals: register.decimals,
        };
    }
    return true;
}

// --- Presets (docs/webapp.md section 10, Q10.10) ----------------------------
// A bar under PC control: a drop-down of the presets, Load, Save as... and
// Delete. The server keeps them (webapp/presets.json); the page only shows
// the names. Below the bar: the loaded preset's name, then "(changed)" once
// a switch or a setting is moved by hand.

// The preset loaded (or saved) last, as the server spells it; null = none.
let currentPreset = null;
let presetChanged = false; // moved anything by hand since?
// The drop-down's first entry: every setting back to its power-on value
// (POST /api/defaults). Built in, not a preset: no Delete. The brackets
// can't be in a preset's name (Q10.9), so no preset can be called this.
const DEFAULT_LABEL = "Default (power-on)";
let presetNames = null; // null until the first GET /api/presets has worked
let presetList = []; // the same presets with their groups, as the server lists them
let presetsUntested = []; // the names of those not yet tried with a guitar
const NO_GROUP_LABEL = "Other presets"; // the drop-down's heading for those without a group
// The values of the choices in the Save as... form's list of groups.
const NO_GROUP = "none";
const NEW_GROUP = "new";
const GROUP_PREFIX = "group:"; // then the group's name
let saveGroupChosen = false; // has a group been picked by hand since the form opened?

// Show the loaded preset's name, and whether it has been changed since.
function showPresetState() {
    const state = document.getElementById("preset-state");
    if (currentPreset === null) {
        state.textContent = "Preset: none loaded";
    } else {
        state.textContent = `Preset: ${currentPreset}${presetChanged ? " (changed)" : ""}`;
    }
}

// A switch or a setting was moved by hand: the sound is no longer the preset.
function markPresetChanged() {
    if (currentPreset !== null && !presetChanged) {
        presetChanged = true;
        showPresetState();
    }
}

// Is one of the bar's buttons waiting for the server? Then the buttons look
// greyed out and ignore presses (setUpPresets), so a second press can't land in
// the middle. Not disabled: that would take the keyboard's focus off them.
let presetBusy = false;

function presetButtonsBusy(busy) {
    presetBusy = busy;
    const off = presetNames === null;
    const select = document.getElementById("preset-select");
    select.disabled = off;
    for (const id of ["preset-load", "preset-save", "preset-delete"]) {
        const button = document.getElementById(id);
        button.disabled = off || (id === "preset-delete" && select.value === DEFAULT_LABEL);
        if (busy) {
            button.setAttribute("aria-disabled", "true");
        } else {
            button.removeAttribute("aria-disabled");
        }
    }
}

// How a preset button's work went: on the page, and read out.
function showPresetResult(text) {
    document.getElementById("page-action").textContent = text;
    announce(text);
}

// Fill the drop-down from GET /api/presets, keeping the choice (or picking
// `choose`). Returns true if it worked.
async function loadPresetNames(choose) {
    const result = await askServer("/api/presets");
    if (!result.ok) {
        return false;
    }
    const presets = result.body;
    presetList = presets;
    presetNames = presets.map((preset) => preset.name);
    presetsUntested = presets.filter((preset) => preset.untested).map((preset) => preset.name);
    const select = document.getElementById("preset-select");
    const keep = choose || select.value;
    select.replaceChildren(makeElement("option", DEFAULT_LABEL), ...makePresetGroups(presets));
    if (presetNames.includes(keep)) {
        select.value = keep;
    }
    presetButtonsBusy(false);
    showPresetHelp();
    return true;
}

// The drop-down's presets under a heading per group, in the file's order, and
// those without a group last.
function makePresetGroups(presets) {
    const headings = [];
    for (const preset of presets) {
        if (preset.group !== null && !headings.includes(preset.group)) {
            headings.push(preset.group);
        }
    }
    headings.push(null); // no group
    const groups = [];
    for (const heading of headings) {
        const members = presets.filter((preset) => preset.group === heading);
        if (members.length > 0) {
            const group = document.createElement("optgroup");
            group.label = heading === null ? NO_GROUP_LABEL : heading;
            group.append(...members.map(makePresetOption));
            groups.push(group);
        }
    }
    return groups;
}

// One preset in the drop-down: "Warm: jazz (untested)". Its value is the name alone.
function makePresetOption(preset) {
    let text = preset.name;
    if (preset.about !== null) {
        text += `: ${preset.about}`;
    }
    if (preset.untested) {
        text += " (untested)";
    }
    const option = makeElement("option", text);
    option.value = preset.name;
    return option;
}

// The path for one preset. encodeURIComponent: a space in a name goes as %20.
function presetUrl(name) {
    return `/api/presets/${encodeURIComponent(name)}`;
}

// Default: every setting back to its power-on value, every effect off.
async function loadDefaults() {
    presetButtonsBusy(true);
    const result = await askServer("/api/defaults", { method: "POST" });
    presetButtonsBusy(false);
    if (!result.ok) {
        showPresetResult(`Going back to the defaults FAILED: ${result.error}`);
        return;
    }
    clearErrors();
    showStatus(result.body);
    currentPreset = DEFAULT_LABEL;
    presetChanged = false;
    showPresetState();
    let note = "";
    if (result.body.not_on_board.length > 0) {
        note = ` Not on this board (skipped): ${result.body.not_on_board.map(pretty).join(", ")}.`;
    }
    showPresetResult(`Every setting is back to its default (output level too) and every effect is off.${note}`);
}

// Load: write the chosen preset to the board; the reply is a full status,
// so the page redraws at once (Q10.7).
async function loadPreset() {
    const name = document.getElementById("preset-select").value;
    if (name === DEFAULT_LABEL) {
        await loadDefaults();
        return;
    }
    presetButtonsBusy(true);
    const result = await askServer(`${presetUrl(name)}/load`, { method: "POST" });
    presetButtonsBusy(false);
    if (!result.ok) {
        showPresetResult(`Loading preset ${name} FAILED: ${result.error}`);
        return;
    }
    const body = result.body;
    clearErrors();
    showStatus(body);
    currentPreset = body.preset;
    presetChanged = false;
    showPresetState();
    // Q10.3: say what the preset left alone, or the board didn't take.
    let note = "";
    if (body.not_in_preset.length > 0) {
        note += ` Not in this preset (left as they were): ${body.not_in_preset.map(pretty).join(", ")}.`;
    }
    if (body.not_on_board.length > 0) {
        note += ` Not on this board (skipped): ${body.not_on_board.map(pretty).join(", ")}.`;
    }
    if (presetsUntested.includes(body.preset)) {
        note += " Untested: adjust it by ear, then Save as the same name to keep your version.";
    }
    showPresetResult(`Loaded preset ${body.preset}.${note}`);
}

// Save as...: open the form with the loaded preset's name and group filled in.
// The server then saves what the board holds (Q10.8).
function openSaveForm() {
    const nothingLoaded = currentPreset === null || currentPreset === DEFAULT_LABEL;
    document.getElementById("save-name").value = nothingLoaded ? "" : currentPreset;
    document.getElementById("save-new-group").value = "";
    document.getElementById("save-error").textContent = "";

    // The groups in use, then none, then a new one. An option's value says
    // which kind it is, so a group can have any name.
    const groups = [];
    for (const preset of presetList) {
        if (preset.group !== null && !groups.includes(preset.group)) {
            groups.push(preset.group);
        }
    }
    const select = document.getElementById("save-group");
    select.replaceChildren(...groups.map((group) => makeGroupOption(group, GROUP_PREFIX + group)));
    select.append(makeGroupOption(`No group (under "${NO_GROUP_LABEL}")`, NO_GROUP));
    select.append(makeGroupOption("New group…", NEW_GROUP));

    saveGroupChosen = false;
    showSaveChoices();
    document.getElementById("save-dialog").showModal();
}

function makeGroupOption(text, value) {
    const option = makeElement("option", text);
    option.value = value;
    return option;
}

// The preset the form would replace, or undefined. Q10.9: "Hall" and "hall"
// are the same name.
function presetToReplace() {
    const name = document.getElementById("save-name").value.trim().toLowerCase();
    return presetList.find((preset) => preset.name.toLowerCase() === name);
}

// Keep the form in step with what is typed: the group of the preset being
// replaced (until a group is chosen by hand), a box for a new group's name, and
// a warning that a preset will be replaced.
function showSaveChoices() {
    const same = presetToReplace();
    const select = document.getElementById("save-group");
    if (!saveGroupChosen) {
        const inGroup = same !== undefined && same.group !== null;
        select.value = inGroup ? GROUP_PREFIX + same.group : NO_GROUP;
    }
    const isNew = select.value === NEW_GROUP;
    document.getElementById("save-new-group-row").hidden = !isNew;
    document.getElementById("save-new-group").required = isNew;
    const note = same === undefined ? "" : `This replaces the preset "${same.name}".`;
    const noteLine = document.getElementById("save-note");
    if (noteLine.textContent !== note) {
        noteLine.textContent = note; // only when it changes: a screen reader reads it out
    }
    document.getElementById("save-confirm").textContent = same === undefined ? "Save" : "Replace";
}

// The group the form asks for, or null for none.
function chosenGroup() {
    const choice = document.getElementById("save-group").value;
    if (choice === NO_GROUP) {
        return null;
    }
    if (choice === NEW_GROUP) {
        const typed = document.getElementById("save-new-group").value.trim();
        // The heading for presets without a group: the same thing as no group.
        return typed.toLowerCase() === NO_GROUP_LABEL.toLowerCase() ? null : typed;
    }
    return choice.slice(GROUP_PREFIX.length);
}

// The form's Save button. If the server refuses, the form stays open and says why.
async function savePreset() {
    const name = document.getElementById("save-name").value.trim();
    const errorLine = document.getElementById("save-error");
    const confirm = document.getElementById("save-confirm");
    errorLine.textContent = "";
    if (name === "") {
        errorLine.textContent = "Type a name first."; // only spaces: "required" lets those through
        return;
    }
    presetButtonsBusy(true);
    confirm.setAttribute("aria-disabled", "true");
    const result = await askServer(presetUrl(name), {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ group: chosenGroup() }),
    });
    presetButtonsBusy(false);
    confirm.removeAttribute("aria-disabled");
    if (!result.ok) {
        const text = `Saving preset ${name} FAILED: ${result.error}`;
        errorLine.textContent = text;
        showPresetResult(text); // on the page too, if the form was closed meanwhile
        return;
    }
    document.getElementById("save-dialog").close();
    currentPreset = result.body.name;
    presetChanged = false;
    showPresetState();
    await loadPresetNames(result.body.name);
    const group = result.body.group === undefined ? "" : ` in the group ${result.body.group}`;
    showPresetResult(`Saved preset ${result.body.name}${group} (commit webapp/presets.json to keep it in git).`);
}

// Wire up the Save as... form.
function setUpSaveForm() {
    document.getElementById("save-name").addEventListener("input", showSaveChoices);
    document.getElementById("save-group").addEventListener("change", () => {
        saveGroupChosen = true;
        showSaveChoices();
        if (document.getElementById("save-group").value === NEW_GROUP) {
            document.getElementById("save-new-group").focus();
        }
    });
    document.getElementById("save-cancel").addEventListener("click", () => {
        document.getElementById("save-dialog").close();
    });
    document.getElementById("save-form").addEventListener("submit", (event) => {
        event.preventDefault(); // or the browser would load a new page
        if (!presetBusy) {
            savePreset();
        }
    });
}

// Delete: ask to be sure, then delete the chosen preset.
async function deletePreset() {
    const name = document.getElementById("preset-select").value;
    if (!window.confirm(`Delete the preset "${name}"?`)) {
        return;
    }
    presetButtonsBusy(true);
    const result = await askServer(presetUrl(name), { method: "DELETE" });
    presetButtonsBusy(false);
    if (!result.ok) {
        showPresetResult(`Deleting preset ${name} FAILED: ${result.error}`);
        return;
    }
    if (currentPreset !== null && currentPreset.toLowerCase() === name.toLowerCase()) {
        currentPreset = null; // the loaded one has gone
        showPresetState();
    }
    await loadPresetNames();
    document.getElementById("preset-select").focus(); // back on Default, which has no Delete
    showPresetResult(`Deleted preset ${result.body.deleted}.`);
}

// The side bar: one button per card, in the page's order. Each has a light and
// "on" / "off" for what is really running, and jumps to its card when pressed.
// Top comes first: back to the presets and PC control.
function buildSideBar() {
    const bar = document.getElementById("side-bar");
    bar.appendChild(makeSideBarButton("Top", "none", goToTop)); // no light: not an effect
    bar.appendChild(makeSideBarButton(SPECTRUM_HELP.title, "off"));
    for (const effect of EFFECTS) {
        // No live bit (the output gain): always in the chain, so no light.
        bar.appendChild(makeSideBarButton(effect.title, effect.liveBit === null ? "none" : "?"));
    }
}

// `action` is what a press does; left out, it goes to the card with this title.
function makeSideBarButton(title, state, action = () => goToCard(title)) {
    const button = document.createElement("button");
    button.type = "button";
    button.id = sideBarId(title);
    const light = document.createElement("span");
    light.className = "light";
    const word = document.createElement("span");
    word.className = "state";
    button.append(light, makeElement("span", title), word);
    button.addEventListener("click", action);
    setSideBarState(button, state);
    return button;
}

// A button's id, from its card's title with only the letters kept, as the
// title's own id is: "Noise gate" -> "side-Noisegate" (its title: "title-Noisegate").
function sideBarId(title) {
    return `side-${title.replaceAll(/[^A-Za-z]/g, "")}`;
}

// Show one effect as "on", "off" or "?" (not known) in the side bar.
function showInSideBar(title, state) {
    setSideBarState(document.getElementById(sideBarId(title)), state);
}

function setSideBarState(button, state) {
    button.dataset.state = state; // index.html's .side-bar styles light it from this
    button.querySelector(".state").textContent = state === "none" ? "" : state;
}

// Scroll to a card and put the keyboard's place on its title, so the next Tab
// goes to that card's controls and a screen reader says where you are.
function goToCard(title) {
    const heading = document.getElementById(sideBarId(title).replace("side-", "title-"));
    heading.tabIndex = -1; // can be given the focus, but Tab doesn't stop here
    heading.focus({ preventScroll: true });
    heading.closest("article").scrollIntoView({ block: "start" });
}

// The "i" button by the preset list: what the chosen preset sets, loaded or not.
// Asks the server each time, so a preset just saved shows its new values.
async function showPresetHelp() {
    const help = document.getElementById("preset-help");
    if (help.hidden) {
        return;
    }
    const name = document.getElementById("preset-select").value;
    if (name === DEFAULT_LABEL) {
        help.replaceChildren(
            makeElement("p", `${name}: every effect off, and every setting back to its power-on value, the output gain too.`),
        );
        return;
    }
    const result = await askServer(presetUrl(name));
    if (document.getElementById("preset-select").value !== name) {
        return; // another one was chosen meanwhile: its own call fills this in
    }
    if (!result.ok) {
        help.replaceChildren(makeElement("p", `${name}: couldn't be read: ${result.error}`));
        return;
    }
    // {}: a preset written by hand may have no effects or no settings.
    help.replaceChildren(...describePreset({ effects: {}, settings: {}, ...result.body }));
}

// A preset in words: a line for each effect it turns on, with its settings,
// then the effects it turns off and any it leaves alone.
function describePreset(preset) {
    const list = document.createElement("ul");
    const turnedOff = [];
    const leftAlone = [];
    for (const effect of EFFECTS) {
        if (effect.controlBit === null) {
            continue; // the output gain: never in a preset
        }
        const on = preset.effects[effect.controlBit];
        if (on === undefined) {
            leftAlone.push(effect.title);
        } else if (on) {
            const item = document.createElement("li");
            item.appendChild(makeElement("strong", effect.title));
            const words = presetSettings(effect, preset);
            item.appendChild(document.createTextNode(words === "" ? "" : `: ${words}`));
            list.appendChild(item);
        } else {
            turnedOff.push(effect.title);
        }
    }
    const lines = [makeElement("p", `${preset.name} turns on:`), list];
    if (list.children.length === 0) {
        lines[0].textContent = `${preset.name} turns no effects on.`;
        lines.pop();
    }
    if (turnedOff.length > 0) {
        lines.push(makeElement("p", `Turns off: ${turnedOff.join(", ")}.`));
    }
    const left = [...leftAlone, "Output gain"];
    lines.push(makeElement("p", `Leaves as it is: ${left.join(", ")}.`));
    return lines;
}

// One effect's settings in a preset: "Cutoff 1502 Hz, ...".
function presetSettings(effect, preset) {
    const words = [];
    let names = effect.settings;
    if (effect.controlBit === "distortion") {
        const soft = preset.effects.soft_clip;
        words.push(soft ? "Soft clip" : "Hard clip");
        if (soft) {
            names = names.filter((name) => !HARD_CLIP_SETTINGS.includes(name)); // they do nothing then
        }
    }
    for (const name of names) {
        if (preset.settings[name] !== undefined) {
            const value = `${fixed(name, preset.settings[name])} ${REGISTERS[name].unit}`.trim();
            words.push(`${shortName(name)} ${value}`);
        }
    }
    return words.join(", ");
}

// Back to the top of the page, with the keyboard's place on its title, so the
// next Tab goes to PC control and then the presets.
function goToTop() {
    const heading = document.querySelector("h1");
    heading.tabIndex = -1; // as in goToCard
    heading.focus({ preventScroll: true });
    window.scrollTo({ top: 0 });
}

// Make a card's help, hidden until its "i" is pressed: what the effect does,
// then each setting's line.
function makeHelp(effect) {
    const help = document.createElement("small");
    help.className = "card-help";
    help.id = `help-${effect.title.replaceAll(/[^A-Za-z]/g, "")}`;
    help.hidden = true;
    help.appendChild(makeElement("p", effect.help.about));
    const names = Object.keys(effect.help.settings);
    if (names.length > 0) {
        const list = document.createElement("ul");
        for (const name of names) {
            const item = document.createElement("li");
            item.appendChild(makeElement("strong", shortName(name)));
            item.appendChild(document.createTextNode(`: ${effect.help.settings[name]}`));
            list.appendChild(item);
        }
        help.appendChild(list);
    }
    return help;
}

// Make a round "i" button that shows or hides `help`.
function makeInfoButton(help, title) {
    const button = makeElement("button", "i");
    button.type = "button";
    button.className = "info-button secondary outline";
    button.title = title;
    button.setAttribute("aria-label", title);
    button.setAttribute("aria-expanded", "false");
    button.setAttribute("aria-controls", help.id);
    wireInfoButton(button, help);
    return button;
}

// Pressing the button shows the help, pressing again hides it.
function wireInfoButton(button, help) {
    button.addEventListener("click", () => {
        help.hidden = !help.hidden;
        button.setAttribute("aria-expanded", String(!help.hidden));
    });
}

// The "i" button next to PC control (in index.html).
function setUpPcInfo() {
    wireInfoButton(document.getElementById("pc-info"), document.getElementById("pc-help"));
}

// Wire up the bar's buttons; the names come with the first good status.
function setUpPresets() {
    // Delete is greyed out while Default is chosen.
    const info = document.getElementById("preset-info");
    wireInfoButton(info, document.getElementById("preset-help"));
    info.addEventListener("click", showPresetHelp); // after wireInfoButton's, which shows or hides it
    document.getElementById("preset-select").addEventListener("change", () => {
        presetButtonsBusy(presetBusy);
        showPresetHelp();
    });
    const actions = { "preset-load": loadPreset, "preset-save": openSaveForm, "preset-delete": deletePreset };
    for (const [id, action] of Object.entries(actions)) {
        document.getElementById(id).addEventListener("click", () => {
            if (!presetBusy) {
                action();
            }
        });
    }
    setUpSaveForm();
    presetButtonsBusy(false);
    showPresetState();
}

// --- Spectrum (docs/webapp.md section 12) ------------------------------------
// A live graph of the sound: how loud each frequency is. While the switch is
// on, the page asks for one spectrum after another (GET /api/spectrum: the FPGA
// captures 4096 samples, the server does the maths).

const SPECTRUM_GAP_MS = 50; // between one graph and the next
const SPECTRUM_LOW_HZ = 20; // the graph's left and right edges (what can be heard)
const SPECTRUM_HIGH_HZ = 20000;
const SPECTRUM_FLOOR = -120; // dBFS at the bottom; 0 at the top
const SPECTRUM_BARS = 30; // bars across the graph: 10 octaves, 3 to each
const SPECTRUM_PEAK_MS = 5000; // how long a bar's peak marker stays (a new graph takes about 0.3 s)
const SPECTRUM_VIEW_KEY = "guitar-fx-spectrum-view"; // this browser remembers Line or Bars
const SPECTRUM_HELP = {
    title: "Spectrum",
    help: {
        about:
            "How loud each frequency in the sound is, low notes on the left. Measured after " +
            "the effects, just before the output level. 0 dBFS is the loudest the pedal can " +
            "go. Point at the graph to read a level.",
        settings: {
            "line or bars": "the line shows every detail. Each bar shows the loudest level in a third of an octave.",
            "peak markers": "the mark above each bar is the loudest it has been in the last 5 seconds.",
            hum: "mains hum is at 50, 100 and 150 Hz: watch these drop with the hum notch on.",
        },
    },
};

let spectrumShown = null; // the last reply drawn
let spectrumRunning = false; // is runSpectrum's loop going?
let spectrumView = localStorage.getItem(SPECTRUM_VIEW_KEY) === "bars" ? "bars" : "line";
let spectrumRecent = []; // the bars of the last few seconds, for the peaks: { time, levels }
let spectrumPointer = null; // where the pointer is on the graph (px from its left), or null

function buildSpectrumCard() {
    const article = document.createElement("article");
    const header = document.createElement("header");
    const row = document.createElement("div");
    row.className = "switch-row";

    const label = document.createElement("label");
    const input = document.createElement("input");
    input.type = "checkbox";
    input.setAttribute("role", "switch");
    input.id = "spectrum-on";
    input.addEventListener("change", runSpectrum);
    label.append(input, " Spectrum");
    const title = makeElement("h2", "", "title-Spectrum");
    title.className = "card-title";
    title.appendChild(label);
    const help = makeHelp(SPECTRUM_HELP);
    row.append(title, makeInfoButton(help, "What does Spectrum show?"));

    const error = makeElement("small", "", "spectrum-error");
    error.className = "control-error";
    header.append(row, error, help);

    const body = document.createElement("div");
    body.id = "spectrum-body";
    body.hidden = true; // until there is something to show
    const graph = svgElement("svg", { id: "spectrum-graph", role: "img" });
    graph.setAttribute("aria-label", "Level against frequency, 20 Hz to 20 kHz. The main levels are below.");
    const point = (event) => {
        spectrumPointer = event.clientX - graph.getBoundingClientRect().left;
        drawSpectrum();
    };
    graph.addEventListener("pointermove", point);
    graph.addEventListener("pointerdown", point);
    graph.addEventListener("pointerleave", () => {
        spectrumPointer = null;
        drawSpectrum();
    });
    window.addEventListener("resize", drawSpectrum);
    body.append(makeSpectrumChoice(), graph, makeElement("p", "", "spectrum-levels"), makeElement("small", "", "spectrum-made-up"));

    article.setAttribute("aria-labelledby", title.id);
    article.append(header, body);
    document.getElementById("cards").prepend(article);
}

// The choice of Line or Bars, above the graph.
function makeSpectrumChoice() {
    const choice = document.createElement("fieldset");
    choice.id = "spectrum-view";
    const legend = makeElement("legend", "Show as");
    legend.className = "visually-hidden"; // the two words are clear enough to see
    choice.appendChild(legend);
    for (const view of ["line", "bars"]) {
        const label = document.createElement("label");
        const input = document.createElement("input");
        input.type = "radio";
        input.name = "spectrum-view";
        input.value = view;
        input.checked = view === spectrumView;
        input.addEventListener("change", () => {
            spectrumView = view;
            localStorage.setItem(SPECTRUM_VIEW_KEY, view);
            drawSpectrum(); // the last sound again, without waiting for the next
        });
        label.append(input, view === "line" ? " Line" : " Bars");
        choice.appendChild(label);
    }
    return choice;
}

// Make one SVG element. (createElement only makes HTML ones.)
function svgElement(tag, attributes, text) {
    const element = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (const [name, value] of Object.entries(attributes)) {
        element.setAttribute(name, value);
    }
    if (text !== undefined) {
        element.textContent = text;
    }
    return element;
}

// Ask, draw, and again, while the switch is on. Not while the page can't be
// seen (another tab, the phone locked): the UART has better things to do.
async function runSpectrum() {
    const input = document.getElementById("spectrum-on");
    const error = document.getElementById("spectrum-error");
    showInSideBar(SPECTRUM_HELP.title, input.checked ? "on" : "off");
    if (spectrumRunning) {
        return; // the loop below sees the switch for itself
    }
    spectrumRunning = true;
    while (input.checked) {
        if (!document.hidden) {
            const result = await askServer("/api/spectrum");
            if (!result.ok) {
                input.checked = false;
                showInSideBar(SPECTRUM_HELP.title, "off");
                error.textContent = `Spectrum stopped: ${result.error}`;
                announce(error.textContent);
                break;
            }
            error.textContent = "";
            spectrumShown = result.body;
            rememberForPeaks();
            document.getElementById("spectrum-body").hidden = false;
            drawSpectrum();
        }
        await new Promise((resolve) => setTimeout(resolve, SPECTRUM_GAP_MS));
    }
    spectrumRunning = false;
}

// Draw the last spectrum: the grid, the line or the bars, and the words.
function drawSpectrum() {
    if (spectrumShown === null) {
        return;
    }
    const graph = document.getElementById("spectrum-graph");
    const place = spectrumPlaces(graph);

    let sound;
    if (spectrumView === "bars") {
        sound = spectrumBars(place);
    } else {
        sound = spectrumLine(place);
    }
    graph.replaceChildren(...spectrumGrid(place), ...sound);
    showSpectrumWords();
}

// Where things go on the graph, in pixels. Across: frequency on a log scale,
// as we hear it (each octave the same width). Up: dBFS.
function spectrumPlaces(graph) {
    const width = graph.clientWidth;
    const height = graph.clientHeight;
    const left = 36; // room for the level numbers
    const right = width - 8;
    const top = 10;
    const bottom = height - 22; // room for the frequency numbers
    const octavesShown = Math.log2(SPECTRUM_HIGH_HZ / SPECTRUM_LOW_HZ);

    function across(hz) {
        const octavesUp = Math.log2(hz / SPECTRUM_LOW_HZ);
        return left + ((right - left) * octavesUp) / octavesShown;
    }
    function up(level) {
        return top + ((bottom - top) * level) / SPECTRUM_FLOOR;
    }
    return { width, height, left, right, top, bottom, across, up };
}

// The grid lines and their numbers.
function spectrumGrid(place) {
    const parts = [];
    for (let level = 0; level >= SPECTRUM_FLOOR; level -= 20) {
        const y = place.up(level);
        parts.push(svgElement("line", { class: "grid", x1: place.left, x2: place.right, y1: y, y2: y }));
        parts.push(svgElement("text", { x: place.left - 6, y: y + 4, "text-anchor": "end" }, level));
    }
    for (const hz of [50, 100, 200, 500, 1000, 2000, 5000, 10000]) {
        const x = place.across(hz);
        const text = hz < 1000 ? hz : `${hz / 1000}k`;
        parts.push(svgElement("line", { class: "grid", x1: x, x2: x, y1: place.top, y2: place.bottom }));
        parts.push(svgElement("text", { x: x, y: place.height - 5, "text-anchor": "middle" }, text));
    }
    return parts;
}

// The line. High up, many levels share one pixel: the loudest of them is drawn,
// so no peak goes missing.
function spectrumLine(place) {
    const step = spectrumShown.step_hz;
    const levels = spectrumShown.levels;

    const loudestAtPixel = new Map(); // pixel -> { x, hz, level }
    const first = Math.ceil(SPECTRUM_LOW_HZ / step);
    const last = Math.floor(SPECTRUM_HIGH_HZ / step);
    for (let k = first; k <= last; k += 1) {
        const point = { x: place.across(k * step), hz: k * step, level: levels[k] };
        const pixel = Math.round(point.x);
        const already = loudestAtPixel.get(pixel);
        if (already === undefined || point.level > already.level) {
            loudestAtPixel.set(pixel, point);
        }
    }
    const points = [...loudestAtPixel.values()];

    const corners = points.map((point) => `${point.x.toFixed(1)},${place.up(point.level).toFixed(1)}`);
    const parts = [svgElement("polyline", { class: "line", points: corners.join(" ") })];

    if (spectrumPointer !== null) {
        let nearest = points[0];
        for (const point of points) {
            if (Math.abs(point.x - spectrumPointer) < Math.abs(nearest.x - spectrumPointer)) {
                nearest = point;
            }
        }
        const x = nearest.x;
        parts.push(svgElement("line", { class: "cursor", x1: x, x2: x, y1: place.top, y2: place.bottom }));
        parts.push(spectrumReading(place, x, `${Math.round(nearest.hz)} Hz: ${nearest.level.toFixed(1)} dBFS`));
    }
    return parts;
}

// The bars, all the same width on the graph. Above each is a marker at its peak:
// the loudest it has been in the last few seconds.
function spectrumBars(place) {
    const parts = [];
    const bars = spectrumBarLevels();
    const peaks = spectrumPeaks();
    const barWidth = (place.right - place.left) / SPECTRUM_BARS;

    let pointedAt = null; // the number of the bar under the pointer
    if (spectrumPointer !== null) {
        pointedAt = Math.floor((spectrumPointer - place.left) / barWidth);
        pointedAt = Math.max(0, Math.min(SPECTRUM_BARS - 1, pointedAt));
    }

    for (let number = 0; number < SPECTRUM_BARS; number += 1) {
        // 2 pixels narrower than its share: the gap between bars.
        const x = place.left + number * barWidth + 1;
        const width = barWidth - 2;
        const className = number === pointedAt ? "bar pointed-at" : "bar";
        const shape = barShape(x, width, place.up(bars[number].level), place.bottom);
        parts.push(svgElement("path", { class: className, d: shape }));

        if (peaks[number] > SPECTRUM_FLOOR) {
            const y = place.up(peaks[number]);
            parts.push(svgElement("line", { class: "peak", x1: x, x2: x + width, y1: y, y2: y }));
        }
    }

    if (pointedAt !== null) {
        const { fromHz, toHz, level } = bars[pointedAt];
        const middle = place.left + (pointedAt + 0.5) * barWidth;
        const now = `${Math.round(fromHz)} to ${Math.round(toHz)} Hz: ${level.toFixed(1)} dBFS`;
        const peak = `Peak: ${peaks[pointedAt].toFixed(1)} dBFS`;
        parts.push(spectrumReading(place, middle, now), spectrumReading(place, middle, peak, 2));
    }
    return parts;
}

// Each bar's part of the sound and its level. A bar is about a third of an
// octave. Its level is the loudest in its part, as the line's peaks are, so the
// two views agree.
function spectrumBarLevels() {
    const pitchStep = (SPECTRUM_HIGH_HZ / SPECTRUM_LOW_HZ) ** (1 / SPECTRUM_BARS); // from one bar to the next
    const bars = [];
    for (let number = 0; number < SPECTRUM_BARS; number += 1) {
        const fromHz = SPECTRUM_LOW_HZ * pitchStep ** number;
        const toHz = fromHz * pitchStep;
        bars.push({ fromHz, toHz, level: loudestBetween(fromHz, toHz) });
    }
    return bars;
}

// Remember the bars of the spectrum that has just arrived, and forget those too
// old to count. Done for the line too, so the peaks are ready when Bars is chosen.
function rememberForPeaks() {
    const now = performance.now();
    spectrumRecent.push({ time: now, levels: spectrumBarLevels().map((bar) => bar.level) });
    spectrumRecent = spectrumRecent.filter((spectrum) => now - spectrum.time <= SPECTRUM_PEAK_MS);
}

// Each bar's loudest level in the spectra remembered.
function spectrumPeaks() {
    const peaks = [];
    for (let number = 0; number < SPECTRUM_BARS; number += 1) {
        const recentLevels = spectrumRecent.map((spectrum) => spectrum.levels[number]);
        peaks.push(Math.max(...recentLevels));
    }
    return peaks;
}

// The loudest level from one frequency up to another. The levels are 11.7 Hz
// apart, so a narrow bar at the low end can have none of its own: it takes the
// nearest one.
function loudestBetween(fromHz, toHz) {
    const step = spectrumShown.step_hz;
    const levels = spectrumShown.levels;
    const first = Math.ceil(fromHz / step);
    const last = Math.ceil(toHz / step) - 1; // toHz itself belongs to the next bar
    if (last < first) {
        const middleHz = (fromHz + toHz) / 2;
        return levels[Math.round(middleHz / step)];
    }
    return Math.max(...levels.slice(first, last + 1));
}

// A bar's outline as an SVG path: square at the bottom, rounded at the top.
function barShape(x, width, top, bottom) {
    const y = Math.min(top, bottom); // quieter than the graph's bottom: no height
    const corner = Math.min(4, width / 2, bottom - y);
    return [
        `M ${x} ${bottom}`, // start at the bottom left
        `V ${y + corner}`, // up the left side
        `q 0 ${-corner} ${corner} ${-corner}`, // round the top left corner
        `H ${x + width - corner}`, // along the top
        `q ${corner} 0 ${corner} ${corner}`, // round the top right corner
        `V ${bottom}`, // down the right side
        "Z",
    ].join(" ");
}

// Words by the pointer, on the side of it that has room. row: 1 is the top row.
function spectrumReading(place, x, text, row = 1) {
    const onLeft = x < place.width / 2;
    return svgElement(
        "text",
        {
            class: "reading",
            x: onLeft ? x + 8 : x - 8,
            y: place.top + 14 * row,
            "text-anchor": onLeft ? "start" : "end",
        },
        text,
    );
}

// The main levels in words, under the graph (the same for both views).
function showSpectrumWords() {
    const say = (tone) => `${tone.hz} Hz ${tone.level.toFixed(1)}`;
    const loudest = say(spectrumShown.loudest);
    const hum = spectrumShown.hum.map(say).join(", ");
    document.getElementById("spectrum-levels").textContent = `Loudest: ${loudest} dBFS · Hum: ${hum} dBFS`;
    document.getElementById("spectrum-made-up").textContent = spectrumShown.made_up
        ? "Made-up sound from the pretend pedal, not your guitar."
        : "";
}

async function start() {
    takeTokenFromAddress();
    setUpTokenForm();
    while (!(await loadRegisters())) {
        await new Promise((resolve) => setTimeout(resolve, 3 * REFRESH_MS));
    }
    buildCards();
    buildSpectrumCard();
    buildSideBar();
    setUpPcInfo();
    setUpPresets();
    connectLive();
}

start();
