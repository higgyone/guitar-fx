// guitar-fx web app: the page's JavaScript (docs/webapp.md section 6).
//
// First version: asks the server for /api/status once a second (Q6.3) and
// shows it, one card per effect in signal order (Q6.1). Read-only for now;
// sliders and switches come with PUT /api/registers/{name}.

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

// Build the cards once: an <article> per effect, a line per setting.
// Each value goes in a <span> with an id, so showStatus can fill it in.
function buildCards() {
    const cards = document.getElementById("cards");
    for (const effect of EFFECTS) {
        const article = document.createElement("article");
        let html = `<header><strong>${effect.title}</strong>`;
        if (effect.liveBit !== null) {
            html += ` · <span id="${effect.liveBit}">?</span>`;
        }
        html += "</header>";
        for (const name of effect.settings) {
            html += `<p>${name}: <strong id="${name}">?</strong></p>`;
        }
        article.innerHTML = html;
        cards.appendChild(article);
    }
}

// Put one status reply on the page.
function showStatus(status) {
    document.getElementById("version").textContent = status.version;
    document.getElementById("control").textContent = status.live.pc_control ? "PC" : "Switches";
    for (const effect of EFFECTS) {
        if (effect.liveBit !== null) {
            document.getElementById(effect.liveBit).textContent = status.live[effect.liveBit] ? "on" : "off";
        }
        for (const name of effect.settings) {
            document.getElementById(name).textContent = status.settings[name].text;
        }
    }
}

// Ask the server for the status; show it, or show what went wrong.
async function refresh() {
    const message = document.getElementById("message");
    try {
        const reply = await fetch("/api/status");
        const body = await reply.json();
        if (reply.ok) {
            showStatus(body);
            message.textContent = "connected";
        } else {
            // The server's verbose error (docs/webapp.md Q4.2): show all of it.
            message.textContent = `error ${reply.status}: ${JSON.stringify(body.detail)}`;
        }
    } catch (err) {
        message.textContent = "no answer from the server (is server.py running?)";
    }
}

buildCards();
refresh();
setInterval(refresh, 1000); // once a second (Q6.3)
