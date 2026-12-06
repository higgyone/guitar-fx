// guitar-fx web app: the page's JavaScript (docs/webapp.md section 6).
//
// Asks the server for /api/status about once a second (Q6.3) and shows it,
// one card per effect in signal order (Q6.1). The switches (each effect on /
// off, and PC control at the top) write with PUT /api/control/{bit}. The
// sliders come with PUT /api/registers/{name}.
//
// Each card shows two things for an effect, which can differ:
//   the switch = what the PC asks for (the control register);
//   on / off   = what is really running (the live register). Under
//                "Switches" control, the board's switches decide instead,
//                so the effect switches are greyed out.

// The effects in signal order: the card title, its control bit (the switch;
// null = no switch), the live bit that says it is really on (null = always in
// the chain), and its settings (names from fx.py).
const EFFECTS = [
    {
        title: "Distortion",
        controlBit: "distortion",
        liveBit: "distortion_on",
        settings: ["drive_gain", "threshold"],
    },
    { title: "Tremolo", controlBit: "tremolo", liveBit: "tremolo_on", settings: ["tremolo_depth", "tremolo_rate"] },
    { title: "Tone", controlBit: "tone", liveBit: "tone_on", settings: [] },
    {
        title: "Chorus / flanger",
        controlBit: "mod_delay",
        liveBit: "mod_delay_on",
        settings: ["mod_rate", "mod_base", "mod_depth", "mod_feedback", "mod_mix"],
    },
    { title: "Delay", controlBit: "delay", liveBit: "delay_on", settings: ["delay_time", "delay_feedback", "delay_mix"] },
    { title: "Output", controlBit: null, liveBit: null, settings: ["out_gain"] },
];

// Every switch on the page: the PC control one at the top, one per effect,
// and soft clip (in the distortion card).
const SWITCH_BITS = ["pc_control", "soft_clip", ...EFFECTS.map((e) => e.controlBit).filter((b) => b !== null)];

const REFRESH_MS = 1000; // wait this long after one status reply before asking again

// Known and accepted for now (code review 2026-12-06): fetch has no timeout,
// so a server that hangs leaves a switch greyed out until it answers (unlikely
// on localhost); after an error the switches keep their last positions, greyed
// out, while the values show "?".

// Element ids are prefixed so names can't clash: "live-tremolo_on" for a
// live bit, "setting-delay_time" for a setting, "switch-tremolo" for a
// switch, "page-..." for the header.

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
        if (effect.controlBit !== null) {
            header.appendChild(makeSwitch(effect.controlBit, effect.title));
        } else {
            header.appendChild(makeElement("strong", effect.title));
        }
        if (effect.liveBit !== null) {
            header.appendChild(makeElement("small", "running: ?", `live-${effect.liveBit}`));
        }
        article.appendChild(header);

        if (effect.controlBit === "distortion") {
            article.appendChild(makeSwitch("soft_clip", "Soft clip (off = hard clip)"));
            // What really clips: under Switches control the board's switch
            // decides, whatever the (greyed-out) soft clip switch shows.
            article.appendChild(makeElement("p", "clipping: ?", "live-soft_clip"));
        }

        for (const name of effect.settings) {
            const line = makeElement("p", `${name}: `);
            line.appendChild(makeElement("strong", "?", `setting-${name}`));
            article.appendChild(line);
        }
        cards.appendChild(article);
    }
}

// Set every switch from the control register (what the PC asks for).
// Effect switches only work under PC control, so grey them out otherwise.
// A switch waiting for its own PUT reply is left alone (it is busy).
function showSwitches(control) {
    for (const bit of SWITCH_BITS) {
        const input = document.getElementById(`switch-${bit}`);
        if (input.dataset.busy === "yes") {
            continue;
        }
        input.checked = control[bit];
        input.disabled = bit !== "pc_control" && !control.pc_control;
    }
}

// Put one status reply on the page.
function showStatus(status) {
    document.getElementById("page-version").textContent = status.version;
    // The board and fx.py must agree on the register map (version 0x7F).
    const warning = document.getElementById("page-version-warning");
    if (status.version_ok) {
        warning.textContent = "";
    } else {
        warning.textContent =
            `WARNING: the board is version ${status.version}, fx.py expects ${status.version_expected}. ` +
            "Settings may go to the wrong registers: re-flash the board, or update fx.py.";
    }
    document.getElementById("page-control").textContent = status.live.pc_control ? "PC" : "Switches";
    showSwitches(status.control);
    for (const effect of EFFECTS) {
        if (effect.liveBit !== null) {
            const running = status.live[effect.liveBit] ? "on" : "off";
            document.getElementById(`live-${effect.liveBit}`).textContent = ` running: ${running}`;
        }
        for (const name of effect.settings) {
            document.getElementById(`setting-${name}`).textContent = status.settings[name].text;
        }
    }
    const clipping = status.live.soft_clip ? "soft" : "hard";
    document.getElementById("live-soft_clip").textContent = `clipping: ${clipping}`;
}

// After an error, put "?" back in every value, so old numbers don't look
// current, and grey out the switches (they can't work without the board).
function clearValues() {
    for (const bit of SWITCH_BITS) {
        document.getElementById(`switch-${bit}`).disabled = true;
    }
    document.getElementById("page-version").textContent = "?";
    document.getElementById("page-control").textContent = "?";
    for (const effect of EFFECTS) {
        if (effect.liveBit !== null) {
            document.getElementById(`live-${effect.liveBit}`).textContent = " running: ?";
        }
        for (const name of effect.settings) {
            document.getElementById(`setting-${name}`).textContent = "?";
        }
    }
    document.getElementById("live-soft_clip").textContent = "clipping: ?";
}

// Ask the server something and get back either its JSON reply or a clear
// error message. Used by every request, so they all report errors the same
// three ways (docs/webapp.md Q4.2):
//   1. the server can't be reached at all;
//   2. the reply isn't JSON (e.g. a bare "Internal Server Error");
//   3. the server's own verbose error (status 4xx / 5xx, with "detail").
// Returns { ok: true, body } or { ok: false, error: "text to show" }.
async function askServer(url, options) {
    let reply;
    try {
        reply = await fetch(url, options);
    } catch (err) {
        return { ok: false, error: "no answer from the server (is server.py running?)" };
    }

    let body;
    try {
        body = await reply.json();
    } catch (err) {
        return { ok: false, error: `error ${reply.status}: the server's reply wasn't JSON (see the server's window)` };
    }

    if (!reply.ok) {
        return { ok: false, error: `error ${reply.status}: ${JSON.stringify(body.detail)}` };
    }
    return { ok: true, body: body };
}

// Send one switch to the server: PUT /api/control/{bit} with {"on": true / false}.
// The switch is greyed out ("busy") until the reply; then every switch is set
// from the control value the board really holds (read back by the server).
// The result goes on its own line ("page-action"), which the once-a-second
// refresh doesn't touch, so an error stays up until the next click.
async function setControlBit(bit, input) {
    const action = document.getElementById("page-action");
    const wanted = input.checked ? "on" : "off";
    input.dataset.busy = "yes";
    input.disabled = true;

    const result = await askServer(`/api/control/${bit}`, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ on: input.checked }),
    });

    input.dataset.busy = "no";
    if (result.ok) {
        showSwitches(result.body.control);
        action.textContent = `Last change: ${bit} ${wanted}`;
    } else {
        action.textContent = `Last change FAILED: ${bit} ${wanted}: ${result.error}`;
    }
    // If it failed, the next status refresh puts the switch back to the board's value.
}

// Ask the server for the status once; show it, or say exactly what went wrong.
// This line ("page-message") is about the connection only.
async function refreshOnce() {
    const message = document.getElementById("page-message");
    const result = await askServer("/api/status");
    if (result.ok) {
        showStatus(result.body);
        message.textContent = "connected";
    } else {
        clearValues();
        message.textContent = result.error;
    }
}

// Refresh, then wait, then refresh again. A new request only starts after the
// last one has finished, so a slow board can't make requests pile up
// (setInterval would fire every second whether or not the last one was done).
async function refreshForever() {
    await refreshOnce();
    setTimeout(refreshForever, REFRESH_MS);
}

buildCards();
refreshForever();
