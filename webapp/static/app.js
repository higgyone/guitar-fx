// guitar-fx web app: the page's JavaScript (docs/webapp.md section 6).
//
// Asks the server for /api/status about once a second (Q6.3) and shows it,
// one card per effect in signal order (Q6.1). The switches (each effect on /
// off, and PC control at the top) write with PUT /api/control/{bit}.
//
// Each setting has a slider, a number box and a read-back label. Both write
// with PUT /api/registers/{name}: the slider on every move (Q6.2, the
// "input" event), the number box when you press Enter or leave it. The
// reply (what the board really holds, rounded by the server) only goes in
// the label (Q6.5); the slider and the box move only from the status
// refresh, and not while you are using them.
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
        title: "Noise gate",
        controlBit: "gate",
        liveBit: "gate_on",
        settings: ["gate_threshold", "gate_fade"],
    },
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
    {
        title: "Reverb",
        controlBit: "reverb",
        liveBit: "reverb_on",
        settings: ["reverb_feedback", "reverb_damp", "reverb_mix"],
    },
    { title: "Output", controlBit: null, liveBit: null, settings: ["out_gain"] },
];

// Every switch on the page: the PC control one at the top, one per effect,
// and soft clip (in the distortion card).
const SWITCH_BITS = ["pc_control", "soft_clip", ...EFFECTS.map((e) => e.controlBit).filter((b) => b !== null)];

const REFRESH_MS = 1000; // wait this long after one status reply before asking again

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
// {name: {slider, unit, decimals}}.
const REGISTERS = {};

// Per setting: is a PUT on its way, and the newest value waiting to go
// after it. A slider fires dozens of "input" events a second; sending one at
// a time and only the newest of those that piled up keeps the writes in
// order and skips the in-between values (docs/webapp.md Q5.2, Q6.2).
// lastReply: when its last PUT reply came back (performance.now()), so a
// status asked for before that can't put the old value back (it may have
// read the board before the write).
// {name: {inFlight, waiting: "text" or null, dragging, lastReply: ms}}
const SENDING = {};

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

// Make one setting: its name and read-back label on one line, then the
// slider and the number box. Both start greyed out until the first status.
function makeSetting(name) {
    const info = REGISTERS[name];
    const unit = info.unit ? ` (${info.unit})` : "";
    SENDING[name] = { inFlight: false, waiting: null, dragging: false, lastReply: 0 };

    const block = document.createElement("div");
    const line = makeElement("label", `${name}${unit}: `);
    line.appendChild(makeElement("strong", "?", `setting-${name}`));
    block.appendChild(line);

    const row = document.createElement("div");
    row.setAttribute("role", "group"); // Pico puts a group's children side by side

    const slider = document.createElement("input");
    slider.type = "range";
    slider.id = `slider-${name}`;
    slider.min = info.slider.min;
    slider.max = info.slider.max;
    slider.step = info.slider.step;
    slider.disabled = true;
    slider.setAttribute("aria-label", name);

    const box = document.createElement("input");
    box.type = "number";
    box.id = `box-${name}`;
    box.step = "any"; // the number box takes anything fx.py accepts, not just slider steps
    box.inputMode = "decimal"; // the iPhone shows a number pad with a "." key
    box.disabled = true;
    box.setAttribute("aria-label", `${name} value`);

    // Slider: send on every move, and copy the value into the box as you go.
    // dragging: set on press; cleared on "change" (fires on release), on
    // lostpointercapture, and by the page-wide pointerup / pointercancel
    // listeners in buildCards (the pointer can leave the slider while dragging).
    slider.addEventListener("pointerdown", () => (SENDING[name].dragging = true));
    slider.addEventListener("change", () => (SENDING[name].dragging = false));
    slider.addEventListener("lostpointercapture", () => (SENDING[name].dragging = false));
    slider.addEventListener("input", () => {
        box.value = fixed(name, slider.value);
        sendSetting(name, slider.value);
    });
    // Number box: "change" fires on Enter or when the box loses focus.
    box.addEventListener("change", () => {
        if (box.value !== "") {
            sendSetting(name, box.value);
        }
    });

    row.appendChild(slider);
    row.appendChild(box);
    block.appendChild(row);
    return block;
}

// A setting's value as text with its format's decimal places (fx.FORMATS),
// so the number box matches the label: 3.00, not 3, for a 2-place format.
function fixed(name, value) {
    return Number(value).toFixed(REGISTERS[name].decimals);
}

// Is this setting being used right now? Then the status refresh leaves its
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
    state.lastReply = performance.now();

    const action = document.getElementById("page-action");
    if (result.ok) {
        // The read-back goes in the label only (Q6.5), never the slider.
        document.getElementById(`setting-${name}`).textContent = result.body.text;
        action.textContent = `Last change: ${name} ${result.body.text}`;
    } else {
        action.textContent = `Last change FAILED: ${name} = ${text}: ${result.error}`;
    }

    if (state.waiting !== null) {
        const next = state.waiting;
        state.waiting = null;
        sendSetting(name, next);
    }
}

// Put a setting's value from the status on the page: the label, slider and
// box (setting null: the board doesn't have it, so they are greyed out),
// unless someone is using the setting, or its last PUT reply came back
// after this status was asked for (askedAt): then the status may hold the
// value from before the write, and would pull everything back for a second.
// The next refresh brings it.
function showSetting(name, setting, askedAt) {
    const slider = document.getElementById(`slider-${name}`);
    const box = document.getElementById(`box-${name}`);
    if (setting === null) {
        // The board doesn't have this register (an older bitstream: the
        // version warning at the top says so). Nothing to show or set.
        document.getElementById(`setting-${name}`).textContent = "not on this board";
        slider.disabled = true;
        box.disabled = true;
        return;
    }
    slider.disabled = false;
    box.disabled = false;
    if (settingBusy(name) || SENDING[name].lastReply > askedAt) {
        return;
    }
    document.getElementById(`setting-${name}`).textContent = setting.text;
    slider.value = setting.value; // a value past the slider's ends sits at the end
    box.value = fixed(name, setting.value);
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
// askedAt: when this status was asked for (performance.now()).
function showStatus(status, askedAt) {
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
            showSetting(name, status.settings[name], askedAt);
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
            document.getElementById(`slider-${name}`).disabled = true;
            document.getElementById(`box-${name}`).disabled = true;
        }
    }
    document.getElementById("live-soft_clip").textContent = "clipping: ?";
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
// have capitalised it) and hide the box. The refresh loop (or the start-up
// retry) uses it on its next request.
function setUpTokenForm() {
    const form = document.getElementById("page-token-form");
    form.addEventListener("submit", (event) => {
        event.preventDefault(); // stay on the page (a form would normally load a new one)
        const input = document.getElementById("page-token-input");
        sessionStorage.setItem(TOKEN_KEY, input.value.trim().toLowerCase());
        input.value = "";
        form.hidden = true;
        document.getElementById("page-message").textContent = "trying the token…";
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
    // a timed-out PUT may still have changed the setting.
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
    const request = { ...options, headers: headers, signal: controller.signal };

    let reply;
    try {
        reply = await fetch(url, request);
    } catch (err) {
        if (err.name === "AbortError") {
            const maybe = request.method === "PUT" ? " It may still have been applied: check the value." : "";
            return {
                ok: false,
                error:
                    `no answer from the server within ${TIMEOUT_MS / 1000} s ` +
                    `(Wi-Fi? is server.py still running?).${maybe}`,
            };
        }
        return { ok: false, error: "no answer from the server (is server.py running? same Wi-Fi?)" };
    } finally {
        clearTimeout(timer); // answered (or failed) in time: the timer isn't needed
    }
    if (reply.status === 401) {
        askForToken();
    }

    let body;
    try {
        body = await reply.json();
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
    const askedAt = performance.now();
    const result = await askServer("/api/status");
    if (result.ok) {
        showStatus(result.body, askedAt);
        message.textContent = "connected";
    } else {
        clearValues();
        message.textContent = result.error;
    }
}

// Refresh, then wait, then refresh again. A new request only starts after the
// last one has finished or timed out (TIMEOUT_MS), so a slow board can't make
// requests pile up (setInterval would fire every second whether or not the
// last one was done). A timed-out one may still be queued on the server for
// the port; at most one every TIMEOUT_MS + REFRESH_MS, so a few at worst.
async function refreshForever() {
    await refreshOnce();
    setTimeout(refreshForever, REFRESH_MS);
}

// Get the slider ranges and units (GET /api/registers) once at the start;
// try again every few seconds until the server answers, since the cards
// can't be built without them.
async function loadRegisters() {
    const result = await askServer("/api/registers");
    if (!result.ok) {
        document.getElementById("page-message").textContent = result.error;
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

async function start() {
    takeTokenFromAddress();
    setUpTokenForm();
    while (!(await loadRegisters())) {
        await new Promise((resolve) => setTimeout(resolve, 3 * REFRESH_MS));
    }
    buildCards();
    refreshForever();
}

start();
