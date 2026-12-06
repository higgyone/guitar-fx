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
}

// Send one switch to the server: PUT /api/control/{bit} with {"on": true / false}.
// The switch is greyed out ("busy") until the reply; then every switch is set
// from the control value the board really holds (read back by the server).
async function setControlBit(bit, input) {
    const message = document.getElementById("page-message");
    input.dataset.busy = "yes";
    input.disabled = true;
    try {
        const reply = await fetch(`/api/control/${bit}`, {
            method: "PUT",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ on: input.checked }),
        });
        const body = await reply.json();
        input.dataset.busy = "no";
        if (reply.ok) {
            showSwitches(body.control);
            message.textContent = `${bit} ${input.checked ? "on" : "off"}`;
        } else {
            message.textContent = `error ${reply.status}: ${JSON.stringify(body.detail)}`;
        }
    } catch (err) {
        input.dataset.busy = "no";
        message.textContent = `couldn't set ${bit}: ${err}`;
    }
    // The next status refresh puts the switch right if the write failed.
}

// Ask the server for the status once; show it, or say exactly what went wrong.
async function refreshOnce() {
    const message = document.getElementById("page-message");

    // 1. Reach the server at all.
    let reply;
    try {
        reply = await fetch("/api/status");
    } catch (err) {
        clearValues();
        message.textContent = "no answer from the server (is server.py running?)";
        return;
    }

    // 2. Read the reply as JSON. A bare "Internal Server Error" isn't JSON.
    let body;
    try {
        body = await reply.json();
    } catch (err) {
        clearValues();
        message.textContent = `error ${reply.status}: the server's reply wasn't JSON (see the server's window)`;
        return;
    }

    // 3. The server's own verbose error (docs/webapp.md Q4.2): show all of it.
    if (!reply.ok) {
        clearValues();
        message.textContent = `error ${reply.status}: ${JSON.stringify(body.detail)}`;
        return;
    }

    showStatus(body);
    message.textContent = "connected";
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
