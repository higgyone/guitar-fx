# Lesson 2 — The web app on the phone

How `webapp/server.py --lan` lets the iPhone open the page over the home
Wi-Fi, one idea at a time. The decisions behind it are in
[webapp.md](../webapp.md) Q1.2 and Q5.1 (2026-12-06); this is the "how"
and "why". Code: `open_to_lan`, `check_request`, `lan_addresses` in
`webapp/server.py`; `takeTokenFromAddress`, `askServer` in
`webapp/static/app.js`; tests in `webapp/test_lan.py`.

```
iPhone (Safari)  --Wi-Fi-->  router  --Wi-Fi/Ethernet-->  PC: server.py --lan  --USB-UART-->  Arty
   192.168.1.34                                            192.168.1.20:8000
```

The phone never talks to the FPGA. It talks HTTP to the PC; the PC talks
UART to the Arty, exactly as before. Only the first hop is new.

## 1. Addresses: 127.0.0.1 and 0.0.0.0

Every device on a network has an **IP address**. A PC has (at least) two:

| Address | Who can use it |
|---------|----------------|
| `127.0.0.1` (`localhost`, "loopback") | this PC only: packets to it never leave the PC |
| `192.168.1.20` (example) | anyone on the home network: the router handed it out (DHCP) |

A server **listens** on an address + a **port** (a number, 8000 here, so
several servers can share one PC). Listening on `127.0.0.1:8000` means only
requests that start on the PC arrive. Listening on `0.0.0.0:8000` is a
wildcard: "every address this PC has", so the Wi-Fi one too.

`--lan` changes one argument: `uvicorn.run(app, host="0.0.0.0", ...)`.
Everything else in this lesson is about doing that safely.

**Which address does the phone use?** The server works it out
(`lan_addresses`) and prints it. Trick used: a UDP socket "connected" to
an outside address makes Windows pick the network card it would send
from, without sending anything (UDP has no handshake). A PC with a VPN,
WSL or Hyper-V has more than one, so the server sorts them: home router
ranges first (`192.168.x.x`, then `10.x.x.x`), virtual adapters
(`172.16 .. 172.31`) and anything else (a VPN) last, and leaves out
`169.254.x.x` (an adapter no router gave an address to). All are
printed; the QR code holds the first. If the phone can't connect, try
the others, or compare with `ipconfig`.

Check it yourself: `ipconfig` in PowerShell, "IPv4 Address" under your
Wi-Fi or Ethernet adapter.

## 2. The front door: what `0.0.0.0` exposes

Anything on the home Wi-Fi (phones, TVs, a guest's laptop, a smart plug
with old firmware) can now send requests to port 8000. The server only
answers our endpoints and the files in `webapp/static/`, so the worst
case is someone changing the pedal's settings. Small, but no reason to
leave it open, hence three rules (Q5.1):

1. **Off by default.** Without `--lan` nothing changes: `127.0.0.1` only.
2. **A token** (section 3).
3. **A Host check** (section 4), on all the time.

Plus two outside the code: the Windows firewall (section 6), and **never
port-forward** port 8000 on the router (that would put it on the internet).

## 3. The token: a password for one run

**HTTP basics.** A browser and a server talk in **requests** and
**replies**. A request is a method (`GET` = read, `PUT` = set), a path
(`/api/status`), **headers** (named lines of extra information:
`Host: 192.168.1.20:8000`, `Content-Type: application/json`) and maybe a
body. A reply has a **status code** (200 OK, 404 Not Found, ...),
headers and a body.

**The token.** At start-up the server makes up a random 10-character
token (`make_token`, Python's `secrets`, which can't be predicted, unlike
`random`). The page sends it on every request in a standard header:

    Authorization: Bearer k7mq2xh9ta

"Bearer" means "whoever holds this token may come in". No token or a
wrong one: **401 Unauthorized** (with a `WWW-Authenticate: Bearer`
header, which HTTP asks for on a 401). The reply is verbose, as with the
other errors: what was wrong and what to do.

- **New every start.** Nothing stored on the PC to steal; restart the
  server and every old token is dead.
- **Alphabet** without `0 o 1 l i` (easy to misread) and lower case only
  (the page lowers what you type, since the iPhone capitalises the first
  letter). 31^10 ≈ 8 × 10^14 tokens: guessing over Wi-Fi would take
  thousands of years.
- **`secrets.compare_digest`**, not `==`: `==` stops at the first wrong
  character, so a near miss answers a few nanoseconds later than a far
  one, and a patient guesser could use that to find the token a
  character at a time. `compare_digest` takes the same time either way.
- **The page and its files need no token** (`needs_token`): they hold
  nothing secret, and the page must load before it can ask for the token.
  Everything else does, `/docs` too (it can call the API). So `/docs`
  only works without `--lan`: a browser can't add the header by itself.
- **The request log is off with `--lan`**: uvicorn normally prints a line
  per request, and the page's once-a-second status would push the token
  and QR code off the screen.

**Middleware.** Rather than add a check to every endpoint (and one day
forget one), `check_request` is a FastAPI **middleware**: a function that
every request passes through before it reaches its endpoint. It answers
the refusal itself or hands the request on (`call_next`). It can't raise
`HTTPException` (nothing catches it there), so it returns a
`JSONResponse` of the same shape (`refuse`).

## 4. The Host check (DNS rebinding)

Every request says who it was sent to: the `Host` header. Typed
`http://192.168.1.20:8000` → `Host: 192.168.1.20:8000`.

The attack it stops: a web page you visit on another site
(`evil.example.com`) runs JavaScript in your browser. The browser
normally stops that script reading replies from other sites. But the
attacker controls the DNS for their own name (DNS turns names into
addresses), and can switch it to `127.0.0.1` after the page has loaded
("rebinding"). The browser then thinks `evil.example.com` *is* your PC
and lets the script talk to our server, with `Host: evil.example.com`.

So the server only answers requests addressed to names it knows
(`allowed_hosts`): `127.0.0.1`, `localhost`, and with `--lan` the PC's own
addresses and its name (`yoga-laptop.local`). Anything else: **400**,
before any endpoint runs, page included. A token doesn't get round it.
(The tests use `base_url="http://127.0.0.1:8000"` for this reason:
TestClient's own default host, `testserver`, is now refused.)

## 5. Getting the token onto the phone: the QR code

Typing 10 characters on a phone is a chore, so the server prints a QR
code of the page address **with the token in it**:

    http://192.168.1.20:8000/#token=k7mq2xh9ta

The part after `#` is the **fragment**. The browser keeps it to itself:
it is never sent to the server, so the token isn't in any request line
or log. The page (`takeTokenFromAddress`) reads it, keeps it in
**`sessionStorage`**, then removes it from the address bar
(`history.replaceState`), so a screenshot or a shared link doesn't carry
it.

`sessionStorage` belongs to that one browser tab and is forgotten when
the tab closes (Q5.1). `localStorage` would keep it for anyone who
picks up the phone later. If the server restarts (new token), the page
gets a 401, shows the token box, and you scan the new QR code or type
the token.

## 6. Windows firewall

The first time `python.exe` listens on `0.0.0.0`, Windows asks whether
to allow it on **Private** and/or **Public** networks. Tick **Private
only**. Then check your Wi-Fi is set as Private (Settings → Network &
internet → Wi-Fi → your network → Network profile type → Private).
If it is Public, the rule doesn't apply and the phone gets no answer
(Safari: "could not connect to the server").

## 7. iPhone Safari

What the page needed for a phone:

- `<meta name="viewport" content="width=device-width, ...">`: without it
  Safari draws the page at desktop width and shrinks it to fit. (Was
  already there.)
- `inputmode="decimal"` on the number boxes: the iPhone shows a number
  pad with a "." key instead of the full keyboard. Safari's keyboard bar
  has "Done", which counts as leaving the box, so the value is sent.
- `autocapitalize="none" autocorrect="off"` on the token box, so iOS
  doesn't "correct" the token.
- A **5 s timeout** on every request: an `AbortController` (it can cancel
  a `fetch`) and a `setTimeout` that cancels it. On the PC a hung request
  was unlikely; over Wi-Fi a reply can go missing (the phone dozes,
  walks out of range), and without a limit a switch would stay greyed
  out for minutes. Cancelling only stops the *page* waiting: a request
  that reached the server still runs, so a timed-out change says it "may
  still have been applied".
- Slider drags that the phone turns into a page scroll end on
  `pointercancel` (added in the 2026-12-11 review).
- Nothing needs Web Serial or USB on the phone: those don't exist in iOS
  Safari, which is why the PC stays the one talking to the board
  (progress.md, Later list: the ESP32 bridge is the no-PC option).

## 8. Try it

PowerShell, repo root, on the PC (board plugged in, or `--fake`):

    .venv\Scripts\python -m pip install -r model\requirements.txt   (adds qrcode)
    .venv\Scripts\python webapp\server.py --fake --lan

1. Allow Python on **Private** networks if Windows asks.

   **Blank page on the phone, nothing in the PC's window?** Windows
   probably has an old **Block** rule for Python (from a firewall pop-up
   closed or cancelled earlier) and won't ask again. The phone's request
   is dropped, so Safari waits on a blank page instead of showing an
   error. Check (any PowerShell):

       Get-NetFirewallApplicationFilter | Where-Object { $_.Program -like '*python*' } | ForEach-Object { $r = $_ | Get-NetFirewallRule; "$($_.Program) $($r.Action) $($r.Profile)" }

   The program is the base Python the venv runs (e.g.
   `...\Python314\python.exe`), not `.venv\Scripts\python.exe`. If
   it says `Block Private`, switch it to Allow in an **administrator**
   PowerShell (else "Access is denied"), with your path:

       Get-NetFirewallApplicationFilter -Program 'C:\...\Python314\python.exe' | Get-NetFirewallRule | Where-Object { $_.Action -eq 'Block' -and $_.Direction -eq 'Inbound' } | Set-NetFirewallRule -Action Allow

   Or: Windows Defender Firewall with Advanced Security, Inbound Rules,
   the Python rules with the red icon, Allow the connection. Private
   only: public Wi-Fi stays blocked. Then reload the page; the server
   can keep running.
2. Phone on the same Wi-Fi; open the Camera, point it at the QR code,
   tap the yellow link. The page should say "connected".
3. Close the tab, open the address without `#token=...`: the token box
   appears. Type the token. Connected again.
4. Stop the server (Ctrl+C) and start it again: the phone's page now
   shows a 401 and the box (new token).

**Questions to check your understanding:**

1. Why can't the phone reach a server listening on `127.0.0.1`, even on
   the same Wi-Fi?
2. The token check lets `/static/app.js` through. Why is that safe? Why
   can't it let `/api/registers` through?
3. If you started the server with `--lan` and opened
   `http://127.0.0.1:8000` on the PC, would you need the token? Why does
   that make sense?
4. Why put the token after `#` rather than `?token=...` in the QR code?
