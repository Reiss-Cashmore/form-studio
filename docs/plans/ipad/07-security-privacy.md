# G · Security and privacy on a LAN deployment

Delivers: the threat model the remote mode is judged against, the token's life cycle, the limits, the privacy
switches for a headless Pi, secrets handling, and what the audit trail holds. Depends on B and C. Binds D and H.

## 1. What is being protected, from whom

| Asset | Where | Who may read it |
|---|---|---|
| Designs, conversations, attachments, outputs | `~/FORM` on the Pi | the owner, from a paired device |
| The pairing token | `~/FORM/http_api_token` (0600) | the Pi's user; the owner, when printed |
| The session cookie | the iPad's cookie jar | the iPad |
| The agent's key (the LLM CLI) | `~/.config/form-studio/agent.env` (0600) | the Pi's user; the agent process |
| Caddy's root key | `/var/lib/caddy/…` | the `caddy` user |
| Telemetry and metrics | `<data>/.metrics/` | local; never sent from the Pi (§4) |

The network is a home LAN: family, guests on the Wi-Fi, every device the router lets reach the Pi. The threat is
not a nation state; it is a curious device, a leaked URL, a reused token after an iPad is sold, and the owner's
own mistakes (a token pasted into a chat). The design answers each: TLS on the LAN (Caddy), a token in a URL
fragment that never reaches a server log, rotation by deleting one file, and bodies capped.

## 2. The token and the cookie (module B §2.4, repeated here as the policy)

- **One token per install**, `<data>/http_api_token`, 256 bits, shared with `form serve-api` if that is ever run
  on the Pi: one secret to rotate, not two.
- **Pairing** hands the token to a device over TLS once; the device keeps a `SameSite=Strict; HttpOnly; Secure`
  cookie for a year and the bearer in `localStorage`. There is no device list: a cookie is the token. Revoking one
  device means rotating the token and re-pairing the others — acceptable for a household; say so on the page.
- **Rotation**: `rm ~/FORM/http_api_token && systemctl --user restart form-studio`, then `form serve --print-token`
  for each device. `setup.sh` prints these two lines under "If an iPad is lost".
- **The pairing link** is `https://formstudio.local:8443/pair#token=<t>`: the fragment is never sent in a request,
  so it is in no log, ever — Caddy's, the engine's, a proxy's. The engine's access log drops query strings
  (module B §2.7) for the same reason: queries carry names.
- **CSRF**: the cookie is `SameSite=Strict`, and the Origin guard refuses any `Origin` that is not the public URL
  or loopback; a page on another site cannot make the iPad's browser drive the engine with the cookie attached.
- **Clickjacking**: the engine's pages send `Content-Security-Policy: frame-ancestors 'none'` and `X-Frame-Options:
  DENY` from `_static` (one line each; add in module B).

## 3. Limits (module B implements; this is why)

| Limit | Value | Against |
|---|---|---|
| Failed authentications per peer | 10 per minute, then 429 | token guessing (256 bits makes it moot; the limit is for the log) |
| Request body while remote mode is on | `[server] max_body_mb`, 64 MiB default | memory and disk exhaustion from a paired device |
| Concurrent jobs | the Studio's job model (unchanged) | one iPad cannot start the same build twice (`KernelPool` single flight) |
| Session lifetime | one year, sliding on use (the page re-pairs on 401) | stale devices |
| Host/Origin | loopback or `public_url` only | DNS rebinding and other sites (the existing rule, extended) |

Peer address: `X-Forwarded-For` as Caddy sets it; a direct (no-Caddy) bind uses the socket peer. Document that the
limit trusts Caddy to set the header: never expose the engine's port directly while Caddy runs.

## 4. Privacy on a headless Pi

- Consent today is given in the QML app's card (`form/app/qml/Form/ConsentCard.qml`); `form/web` has none. **Until a consent path
  exists in the page, the unit sets the senders off**: `FORM_NO_TELEMETRY=1` (`form/telemetry.py:131`),
  `FORM_NO_TUNING=1` (`form/tuning.py:66`), `FORM_NO_METRICS=1` (`form/usage_log.py:80`, which also empties the
  local summary). Crash records stay on: they are local (`form/crash.py:70`) and are how a Pi problem is diagnosed.
- When module D adds a consent card (the same questions, the same `DATA_KINDS`, `AGENTS.md` *Usage statistics*),
  the switches come out of the unit and `[stats] share` is asked on the page. Until then nothing leaves the Pi
  except what the person asks for (module F's remote slicer, if enabled, to their own machine).
- `form/ping.py` (the anonymous daily count) never sends from a headless copy: its first count waits until the
  consent card on Home has been shown once or Settings › Privacy was opened (`form/ping.py:17`), which never
  happens on the Pi; `FORM_NO_TELEMETRY=1` (`:22`) stops it regardless. The unit sets it as belt-and-braces, and
  `[stats] count = false` in `studio.toml.example` says the same in settings.
- The agent CLI (Claude Code or another) has its own telemetry under the agent vendor's policy; the plan does not
  change it and the README says so once, in *Privacy*.
- Backups (`form backup`) copy `~/FORM`, which includes `http_api_token`: a backup is a secret store; the backup
  folder's permissions follow the data folder's (check `form/backup.py` and tighten if it creates world-readable
  archives).

## 5. Secrets handling

- `agent.env` is read by the unit through `EnvironmentFile=`; it is never in `studio.toml`, never in a unit file,
  never printed. `setup.sh` creates it with 0600 if missing and tells the person to fill it.
- The token file is created 0600 by `http_api.load_or_create_token`; `setup.sh` checks it after the first start.
- Caddy's log and the engine's trace file contain addresses and paths, not secrets; both are pruned (modules A, C).

## 6. What is never allowed (unchanged, stated for the remote surface)

- No *agent* approves a release (rule 6). Amended 2026-12-20 (README D11): a paired, authenticated client is the
  person — the native app's Make mode approves with every gate of `Studio.approve` holding (warnings acknowledged,
  failures blocking, the reason written). The threat this adds is a paired device approving; a paired device is
  already the owner by §2, and revoking one is the rotation of §2. `form serve-api`'s `/v1` keeps its refusal.
- No route sends a file to a printer or a service (rule 7): outputs are downloads; the person does the rest.
- No physical result is recorded from the iPad except by the person through the existing tools (`record_physical_result`
  is an MCP tool; the page does not add a shortcut).

## 7. The audit trail

- Engine access lines (module B §2.7): peer, method, path (no query), status, ms — in the journal.
- Caddy's JSON log: the TLS side of the same requests, 7 days.
- `st.activity(...)` (the engine's own activity feed, `/api/activity`) already records what was asked and by whom
  (`by="you"`/agent); the page shows it; nothing new to add.
- Rotation events: the start line says "token file was created" on first start; after a rotation the same line
  appears again — enough for a household.

## 8. Tests

Module B's table covers auth, Host/Origin, body cap and rate limit. Add here: `tests/test_security_headers.py`
— `/` carries `Content-Security-Policy: frame-ancestors 'none'` and `X-Frame-Options: DENY`; `/api/*` carries
`Cache-Control: no-store` (design data must not land in a browser cache or a service worker); the cookie attributes
on `/api/pair`. And a test that the unit file (`packaging/pi/form-studio.service`) names the three privacy switches
(`tests/test_packaging_pi.py`): the policy is checked where it is written, not only where it is read.

## 9. Risks and open questions

- A lost iPad keeps a valid cookie until the token is rotated; the page's "Unpair" only helps if the person does it
  before losing the device. State it on the pairing screen.
- No per-device sessions: a household is the design assumption; a shared workshop would need device list and
  per-device tokens (a later change in `form/server.py`, not a rewrite: the guard would accept a set of tokens).
- Full-disk encryption on the SSD (LUKS) is the person's call; it makes headless reboots need a passphrase unless
  a TPM or dropbear unlock is set up. Mentioned, not planned.
