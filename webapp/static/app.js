// guitar-fx web app: the page's JavaScript (docs/webapp.md section 6).
//
// First version: asks the server for /api/status about once a second (Q6.3)
// and shows it, one card per effect in signal order (Q6.1). Read-only for
// now; sliders and switches come with PUT /api/registers/{name}.

// The effects in signal order: the card title, the live bit that says it is
// on (null = always in the chain), and its settings (names from fx.py).
const EFFECTS = [
    { title: "Distortion", liveBit: "distortion_on", settings: ["drive_gain", "threshold"] },
    { title: "Tremolo", liveBit: "tremolo_on", settings: ["tremolo_depth", "tremolo_rate"] },
    { title: "Tone", liveBit: "tone_on", settings: [] },
    {
        title: "Chorus / flanger",
        liveBit: "mod_delay_on",
        settings: ["mod_rate", "mod_base", "mod_depth", "mod_feedback", "mod_mix"],
    },
    { title: "Delay", liveBit: "delay_on", settings: ["delay_time", "delay_feedback", "delay_mix"] },
    { title: "Output", liveBit: null, settings: ["out_gain"] },
];

const REFRESH_MS = 1000; // wait this long after one status reply before asking again

// Element ids are prefixed so names can't clash: "live-tremolo_on" for a
// live bit, "setting-delay_time" for a setting, "page-..." for the header.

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

// Build the cards once: an <article> per effect, a line per setting.
// The values start as "?"; showStatus fills them in.
function buildCards() {
    const cards = document.getElementById("cards");
    for (const effect of EFFECTS) {
        const article = document.createElement("article");

        const header = document.createElement("header");
        header.appendChild(makeElement("strong", effect.title));
        if (effect.liveBit !== null) {
            header.appendChild(document.createTextNode(" · "));
            header.appendChild(makeElement("span", "?", `live-${effect.liveBit}`));
        }
        article.appendChild(header);

        for (const name of effect.settings) {
            const line = makeElement("p", `${name}: `);
            line.appendChild(makeElement("strong", "?", `setting-${name}`));
            article.appendChild(line);
        }
        cards.appendChild(article);
    }
}

// Put one status reply on the page.
function showStatus(status) {
    document.getElementById("page-version").textContent = status.version;
    document.getElementById("page-control").textContent = status.live.pc_control ? "PC" : "Switches";
    for (const effect of EFFECTS) {
        if (effect.liveBit !== null) {
            document.getElementById(`live-${effect.liveBit}`).textContent = status.live[effect.liveBit] ? "on" : "off";
        }
        for (const name of effect.settings) {
            document.getElementById(`setting-${name}`).textContent = status.settings[name].text;
        }
    }
}

// After an error, put "?" back in every value, so old numbers don't look current.
function clearValues() {
    document.getElementById("page-version").textContent = "?";
    document.getElementById("page-control").textContent = "?";
    for (const effect of EFFECTS) {
        if (effect.liveBit !== null) {
            document.getElementById(`live-${effect.liveBit}`).textContent = "?";
        }
        for (const name of effect.settings) {
            document.getElementById(`setting-${name}`).textContent = "?";
        }
    }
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
