# B · Engine remote mode: `form/server.py` answers the LAN with a token

Delivers: the server the iPad talks to. Loopback behaviour is unchanged by default; remote mode is an explicit
opt-in with the security model `form/http_api.py` already has. Depends on A (to run on). Unblocks C, D, G, H.

## 1. Current code (as of `1a0ae20a`)

| Where | What |
|---|---|
| `form/server.py:82 make_handler(st)` | builds the request handler class over a `Studio`; used by `serve()` and by the desktop app (`form/app/main.py:35`, in-process, loopback) |
| `form/server.py:122 _body` | reads `Content-Length`; over 300 000 000 bytes → `StudioError("Upload too large.")`; JSON or raw bytes |
| `form/server.py:134 _guard` | **refuses** any `Host` that is not `127.0.0.1`/`localhost`/`[::1]` (403) and any `Origin` that is not loopback or `"null"` (403); then wraps `StudioError` → JSON, `ConnectionError` → silence, anything else → 500 + `crash.record_exception` |
| `form/server.py:703 _static` | serves `form/web/` (`/` → `index.html`), path-confined to `WEB`, `.js` as `text/javascript` |
| `form/server.py:109 _send` | bytes + content type + extra headers (`Content-Disposition` for downloads, `_attachment` at `:57`) |
| `form/server.py:1288 EngineServer` | `ThreadingHTTPServer`, `request_queue_size = 128`, quiet on dropped connections |
| `form/server.py:1358 serve()` | refuses a non-loopback `host` (`SystemExit`), tries `port..port+9`, "already running" detection, warms the kernel, starts the backup scheduler, opens a browser (`_open`, `:1351`), `serve_forever` |
| `form/http_api.py:370 token_path`, `:376 load_or_create_token` | the bearer token: `<data>/http_api_token`, 256 bits, 0600, tightened if readable by others |
| `form/http_api.py:406 Api` (`__init__` at `:407`) | refuses a non-loopback bind without `allow_remote`; requires a token of at least 32 characters |
| `form/http_api.py:522 _check_host`, `:530 _auth` | Host must name loopback unless `allow_remote`; `Authorization: Bearer` compared with `hmac.compare_digest`; 401 carries `WWW-Authenticate` |
| `form/http_api.py:187 Jobs`, `:350 /healthz`, `:597` | background jobs kept (`JOBS_KEPT`); a liveness route that needs no token |
| `form/http_api.py:707 main` | `--host`, `--port`, `--allow-remote`, `--cors-origin`, `--max-body` |
| `form/__main__.py:436`, `:1028` | `form serve` parser and dispatch |
| `form/config.py` `DEFAULTS["server"]` | `host`, `port` only |
| `form/app/bridge.py:32 HTTP_TIMEOUT_S`, `:41 _QUICK` | the desktop app's client: 900 s timeout, a quick lane of threads for screen reads |
| routes | 86 patterns in `server.py`; `/api/*` about 40 (studio, boot, activity, projects, chat, conversations, import, setup, updates, …), `/api/projects/<id>/<rest>` for the per-design work, `/file/(exports|slice|side|motion|releases|references|share)/…` and `/api/conversations/<id>/file/<name>` for downloads |

What the iPad needs that is missing: a non-loopback bind, authentication, an origin check that knows the Pi's own
address, a body cap for remote clients, a liveness route, a pairing endpoint, and a way for navigations (downloads)
to authenticate.

## 2. Design

**Remote mode is a property of how the server was started, not of the handler's config file.** `make_handler(st,
remote=None)`: `None` is today's behaviour, always used by the desktop app; `serve()` builds a `Remote` from the
config when `[server] allow_remote` is true and passes it. The desktop app (`form/app/main.py:35`) never passes one,
so a person who turns remote mode on in `studio.toml` does not lock their own app out.

```python
# form/server.py (new, near make_handler)
@dataclass(frozen=True)
class Remote:
    token: str            # from http_api.load_or_create_token(data_dir): one secret per install, both servers
    public_url: str       # the origin the iPad uses, e.g. "https://formstudio.local:8443" ("" = any Host that reaches the bind)
    max_body: int         # bytes; [server] max_body_mb (default 64) for every request while remote mode is on
    secure_cookie: bool   # public_url starts with https://
```

### 2.1 Bind (`serve()`, `form/server.py:1358`)

`host` may be anything only when `cfg["server"]["allow_remote"]` is true; otherwise the existing `SystemExit`
stands. Print the bind and the public URL in the start line. Recommended deployment keeps `host = "127.0.0.1"`
with Caddy in front (module C); `0.0.0.0` is the plain-HTTP bring-up mode and the start line says so.

### 2.2 The guard (`_guard`, `form/server.py:134`), with `remote` set

1. `Host` (host part, port stripped, `[::1]` handled as today) must be loopback **or** equal to the host of
   `remote.public_url` (when `public_url` is empty, any Host is accepted: bring-up mode, logged at start as a
   warning). Otherwise 403 `{"error": {"code": "bad_host", …}}` — keep `server.py`'s error shape
   (`{"error": {...}}`, `StudioError.public()`), add `code` like `http_api`.
2. `Origin`, when present and not `"null"`, must be loopback or exactly `remote.public_url`; otherwise 403.
   This is the rule that keeps other websites from driving the engine (the comment at `:139` says why).
3. **Authentication** for every `/api/*` and `/file/*` request, from either `Authorization: Bearer <token>` or the
   cookie `form_session` (§2.4), compared with `hmac.compare_digest`. Missing or wrong → 401 with
   `WWW-Authenticate: Bearer realm="form"`. Exempt, because they hold no design data: everything `_static` serves
   (`/`, `/pair`, `/manifest.webmanifest`, `/sw.js`, `/assets/*`), `GET /healthz`, `POST /api/pair`, `POST /api/unpair`.
4. Rate limit (in memory, per peer address as `X-Forwarded-For` names it when present, else the socket peer):
   more than 10 failed authentications in a minute → 429 for that peer until the minute passes. `07-security-privacy.md` §3.
5. **Body cap**: `_body()` (`:122`) takes the cap from the handler: 300 000 000 as today without `remote`;
   `remote.max_body` with it (default 64 MiB: an iPad photo is 3–5 MB, a camera scan tens; a 500 MB scan goes by
   the laptop and the tunnel, or by the chunked route of `04-web-client.md` §3.3 later). Over the cap → 413 with
   the limit in the message.

Without `remote`, `_guard` is byte-for-byte today's.

### 2.3 Liveness and version

`GET /healthz` (no token, like `http_api`'s): `{"ok": true, "version": <form.shown_version()>, "remote": bool,
"kernel": st.kernel.status() if available, "uptime_s": …}`. It is what `deploy.sh` smokes (module H) and what the
page's pairing screen shows ("Form Studio 1.2.1 on formstudio.local").

### 2.4 Pairing (`POST /api/pair`, `POST /api/unpair`)

- `POST /api/pair` with `Authorization: Bearer <token>` (the page sends it from the `#token=` fragment it was
  opened with, module D §2): valid → `200 {"ok": true, "version": …, "hint": "<first 4 chars>…"}` and
  `Set-Cookie: form_session=<token>; Path=/; HttpOnly; SameSite=Strict; Max-Age=31536000` plus `Secure` when
  `remote.secure_cookie`. Wrong → 401 (counted by the rate limit).
- `POST /api/unpair` (authenticated by header or cookie) → `Set-Cookie: form_session=; Max-Age=0`.
- The cookie exists for one reason: Safari cannot attach a header to a link the person taps, and outputs are
  downloads (`/file/exports/…`, `Content-Disposition`, rule 9: whole paths under `outputs/`). `SameSite=Strict`
  plus the Origin check is the CSRF story (`07-security-privacy.md` §2).

### 2.5 CLI (`form/__main__.py:436`)

`form serve` gains `--allow-remote`, `--public-url URL`, `--print-token` (prints the pairing link
`<public_url>/pair#token=<token>` and the plain token, then exits), mirroring `serve-api --print-token`. Flags
override `studio.toml` for that run only.

### 2.6 Config keys (`form/config.py` `DEFAULTS["server"]`)

```toml
[server]
host = "127.0.0.1"
port = 4173
allow_remote = false          # true: the token is required on every /api and /file request; Host/Origin may be public_url
public_url = ""               # the origin the iPad is opened with, e.g. "https://formstudio.local:8443"
max_body_mb = 64              # request body cap while remote mode is on (loopback keeps 300 MB)
```

They must be in `DEFAULTS`: `load()` (`form/config.py:194`) drops unknown sections and keys silently — the trap
`05-kernel-performance.md` §4 records for `[kernel]`.

### 2.7 Logging

With `remote` on, one access line per request at INFO: peer, method, path **without the query string** (queries
carry names and tokens must never appear anywhere), status, milliseconds. `FORM_API_LOG=1` keeps `http_api`'s
meaning (method and path only). Errors keep `_log_error` + `crash.record_exception(e, "engine", st.root)`.

## 3. What the start line prints on the Pi

```
Form Studio 1.2.1 → http://127.0.0.1:4173  (remote mode: public https://formstudio.local:8443, token file ~/FORM/http_api_token)
Pair on the iPad:  https://formstudio.local:8443/pair#token=<token>     (form serve --print-token prints this again)
```

## 4. Rules that bind

- Rule 6: no *agent* approves a release. **Amended 2026-12-20 (README D11, `12-native-client.md`)**: a paired,
  authenticated client is the person — the native app's Make mode — so the guard does **not** refuse `approve` paths
  any more; the route runs with every gate of `Studio.approve` holding, and an unauthenticated asker is 401 like any
  other route. Unit E2 of `12-native-client.md` §5 makes the code so (until it lands, the code still refuses with
  403, as built). `form serve-api`'s `/v1` keeps `http_api.FORBIDDEN` untouched.
- Rule 7: no route sends anything to a printer or a service; nothing here adds one.
- Rule 9: downloads stay whole paths under `outputs/` at head; the cookie changes who may fetch them, not what.
- "Project mutations take `Studio.lock`": unchanged; the handler already goes through `Studio`.
- "Nothing given is dropped": the three new keys go into `DEFAULTS`; a test reads them back through `config.read_file`.

## 5. Tests — `tests/test_server_remote.py` (new)

Modelled on `tests/test_http_api.py` (module-level server on port 0, a `req()` helper that sets `Host`) and
`tests/test_server_drops.py` (a `Studio` in a temporary data folder). Build `st = Studio(cfg)` with a temp
`data.dir`, then `EngineServer(("127.0.0.1", 0), make_handler(st, remote=Remote(token="t"*32,
public_url="https://formstudio.local:8443", max_body=64<<20, secure_cookie=True)))`.

| Case | Expect |
|---|---|
| no `remote`: `GET /api/studio` with `Host: 192.168.1.10` | 403 (today's behaviour, unchanged) |
| no `remote`: `GET /api/studio` with loopback Host | 200 |
| `remote`: `/api/studio` without credentials | 401 + `WWW-Authenticate` |
| `remote`: wrong token | 401; after 11 wrong tokens from one peer | 429 |
| `remote`: `Authorization: Bearer` right | 200 |
| `remote`: cookie `form_session` right | 200 |
| `remote`: `Host: formstudio.local`, `Origin: https://formstudio.local:8443` | 200 |
| `remote`: `Host: formstudio.local`, `Origin: https://evil.example` | 403 |
| `remote`: `Host: pi.hole` (neither loopback nor public) | 403 |
| `remote`: `POST /api/projects/<unknown>/approve` with the bearer (E2) | 404 from the route, never the guard's 403; 401 without credentials |
| `remote`: `GET /`, `GET /healthz` without credentials | 200, 200 |
| `remote`: `POST /api/pair` with the right bearer | 200 and `Set-Cookie` with `HttpOnly`, `SameSite=Strict`, `Secure` |
| `remote`: `POST /api/pair` with a wrong bearer | 401, no cookie |
| `remote`: a 65 MiB body | 413; the same body without `remote` is read (as today) |
| `serve()` with `host = "0.0.0.0"` and `allow_remote = false` | `SystemExit` (today's message) |
| `config.read_file()` on a toml with the three keys | they come back (`load()` keeps them) |
| `form/app/main.py`'s handler (no `remote`) with `allow_remote = true` in cfg | still loopback-only behaviour, no 401 |

`tests/test_no_silent_keys.py` is about MCP tool arguments; nothing to add there. `scripts/premerge.sh` runs
`ruff check` and `tests.test_neutral_names`: the new test module imports siblings through `sys.path` as the others
do (`docs/WORKFLOW.md` *Tests required before a merge*).

## 6. Acceptance

- From a second machine on the LAN, `curl -H "Host: formstudio.local" http://pi:4173/api/studio` → 401; with the
  bearer → 200 JSON; `curl http://pi:4173/healthz` → 200 without a token.
- `form serve` without flags on a laptop behaves exactly as before (the desktop app's own tests still pass).
- `docs/HTTP_API.md`'s security model and `packaging/pi/README.md` describe the same thing in the same words.

## 7. Risks and open questions

- `public_url` empty accepts any Host: convenient for bring-up, weaker; the start line warns, and module C makes it
  unnecessary. Decide whether to refuse an empty `public_url` when `secure_cookie` is false and `host` is `0.0.0.0`.
- The 64 MiB cap is a judgement; measure real attachments from the iPad (photos, scans) in module D and adjust.
- `request_queue_size = 128` is plenty for one iPad; the throttle of the `ThreadingHTTPServer` is the GIL-bound
  `Studio` work, which already runs on jobs.
