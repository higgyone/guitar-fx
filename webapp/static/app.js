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
// {name: {slider, unit, decimals}}.
const REGISTERS = {};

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

// A register or bit name as the page shows it: "drive_gain" -> "drive gain".
// Only on the page: the server and fx.py keep the underscores.
function pretty(name) {
    return name.replaceAll("_", " ");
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
    SENDING[name] = { inFlight: false, waiting: null, dragging: false, lastWrites: 0 };

    const block = document.createElement("div");
    const line = makeElement("label", `${pretty(name)}${unit}: `);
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
    slider.setAttribute("aria-label", pretty(name));

    const box = document.createElement("input");
    box.type = "number";
    box.id = `box-${name}`;
    box.step = "any"; // the number box takes anything fx.py accepts, not just slider steps
    box.inputMode = "decimal"; // the iPhone shows a number pad with a "." key
    box.disabled = true;
    box.setAttribute("aria-label", `${pretty(name)} value`);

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
    } else {
        action.textContent = `Last change FAILED: ${pretty(name)} = ${text}: ${result.error}`;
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
        slider.disabled = true;
        box.disabled = true;
        return;
    }
    slider.disabled = false;
    box.disabled = false;
    if (settingBusy(name) || writes < SENDING[name].lastWrites) {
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

// Put one status (pushed, or a preset load's reply) on the page.
function showStatus(status) {
    lastStatus = status;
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
            showSetting(name, status.settings[name], status.writes);
        }
    }
    const clipping = status.live.soft_clip ? "soft" : "hard";
    document.getElementById("live-soft_clip").textContent = `clipping: ${clipping}`;
}

// After an error, put "?" back in every value, so old numbers don't look
// current, and grey out the switches (they can't work without the board).
function clearValues() {
    lastStatus = null; // old: not to be shown again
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
// The result goes on its own line ("page-action"), which a pushed status
// doesn't touch, so an error stays up until the next click.
async function setControlBit(bit, input) {
    markPresetChanged();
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
        action.textContent = `Last change: ${pretty(bit)} ${wanted}`;
    } else {
        action.textContent = `Last change FAILED: ${pretty(bit)} ${wanted}: ${result.error}`;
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
            return;
        }
        showStatus(status);
        message.textContent = "connected";
        if (presetNames === null) {
            await loadPresetNames();
        }
    };
    socket.onclose = (event) => {
        clearTimeout(watchdog);
        if (event.code === CLOSE_WRONG_TOKEN) {
            askForToken();
            lostLive("the server wants its token (scan the QR code, or type it in)");
        } else {
            lostLive("lost the server (is server.py still running?)");
        }
    };
}

// The connection has gone: say why, "?" everywhere, try again later.
function lostLive(why) {
    liveSocket = null;
    clearValues();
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
let presetNames = null; // null until the first GET /api/presets has worked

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

// Grey out the bar's buttons while one of them is waiting for the server,
// so a second press can't land in the middle.
function presetButtonsBusy(busy) {
    const empty = presetNames === null || presetNames.length === 0;
    document.getElementById("preset-select").disabled = busy || empty;
    document.getElementById("preset-load").disabled = busy || empty;
    document.getElementById("preset-delete").disabled = busy || empty;
    document.getElementById("preset-save").disabled = busy || presetNames === null;
}

// Fill the drop-down from GET /api/presets, keeping the choice (or picking
// `choose`). Returns true if it worked.
async function loadPresetNames(choose) {
    const result = await askServer("/api/presets");
    if (!result.ok) {
        return false;
    }
    presetNames = result.body;
    const select = document.getElementById("preset-select");
    const keep = choose || select.value;
    select.replaceChildren(...presetNames.map((name) => makeElement("option", name)));
    if (presetNames.includes(keep)) {
        select.value = keep;
    }
    presetButtonsBusy(false);
    return true;
}

// The path for one preset. encodeURIComponent: a space in a name goes as %20.
function presetUrl(name) {
    return `/api/presets/${encodeURIComponent(name)}`;
}

// Load: write the chosen preset to the board; the reply is a full status,
// so the page redraws at once (Q10.7).
async function loadPreset() {
    const name = document.getElementById("preset-select").value;
    const action = document.getElementById("page-action");
    presetButtonsBusy(true);
    const result = await askServer(`${presetUrl(name)}/load`, { method: "POST" });
    presetButtonsBusy(false);
    if (!result.ok) {
        action.textContent = `Loading preset ${name} FAILED: ${result.error}`;
        return;
    }
    const body = result.body;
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
    action.textContent = `Loaded preset ${body.preset}.${note}`;
}

// Save as...: ask for a name, then the server saves what the board holds
// now (Q10.8). Ask first before replacing a preset (Q10.9: "Hall" and
// "hall" are the same name).
async function savePreset() {
    const action = document.getElementById("page-action");
    const typed = window.prompt("Save the sound on the board now as:", currentPreset || "");
    if (typed === null) {
        return; // Cancel
    }
    const name = typed.trim();
    const same = presetNames.find((other) => other.toLowerCase() === name.toLowerCase());
    if (same !== undefined && !window.confirm(`Replace the preset "${same}"?`)) {
        return;
    }
    presetButtonsBusy(true);
    const result = await askServer(presetUrl(name), { method: "PUT" });
    presetButtonsBusy(false);
    if (!result.ok) {
        action.textContent = `Saving preset ${name} FAILED: ${result.error}`;
        return;
    }
    currentPreset = result.body.name;
    presetChanged = false;
    showPresetState();
    await loadPresetNames(result.body.name);
    action.textContent = `Saved preset ${result.body.name} (commit webapp/presets.json to keep it in git).`;
}

// Delete: ask to be sure, then delete the chosen preset.
async function deletePreset() {
    const name = document.getElementById("preset-select").value;
    const action = document.getElementById("page-action");
    if (!window.confirm(`Delete the preset "${name}"?`)) {
        return;
    }
    presetButtonsBusy(true);
    const result = await askServer(presetUrl(name), { method: "DELETE" });
    presetButtonsBusy(false);
    if (!result.ok) {
        action.textContent = `Deleting preset ${name} FAILED: ${result.error}`;
        return;
    }
    if (currentPreset !== null && currentPreset.toLowerCase() === name.toLowerCase()) {
        currentPreset = null; // the loaded one has gone
        showPresetState();
    }
    await loadPresetNames();
    action.textContent = `Deleted preset ${result.body.deleted}.`;
}

// Wire up the bar's buttons; the names come with the first good status.
// The "i" button next to PC control: show or hide what it means.
function setUpPcInfo() {
    const button = document.getElementById("pc-info");
    const help = document.getElementById("pc-help");
    button.addEventListener("click", () => {
        help.hidden = !help.hidden;
        button.setAttribute("aria-expanded", String(!help.hidden));
    });
}

function setUpPresets() {
    document.getElementById("preset-load").addEventListener("click", loadPreset);
    document.getElementById("preset-save").addEventListener("click", savePreset);
    document.getElementById("preset-delete").addEventListener("click", deletePreset);
    presetButtonsBusy(false);
    showPresetState();
}

async function start() {
    takeTokenFromAddress();
    setUpTokenForm();
    while (!(await loadRegisters())) {
        await new Promise((resolve) => setTimeout(resolve, 3 * REFRESH_MS));
    }
    buildCards();
    setUpPcInfo();
    setUpPresets();
    connectLive();
}

start();
