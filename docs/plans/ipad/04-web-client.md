# D · The iPad client: `form/web` as a touch-first, installable web app

Delivers: the page the person uses on the iPad — pairing, the viewer, the conversation, checks, outputs, uploads
and downloads — installable to the Home Screen. Depends on B (token) and C (TLS). Unblocks H (deploy target) and
I (the iPad checklist).

## 1. Current code (as of `1a0ae20a`)

`form/web/` is 2 010 lines of plain ES modules with no build step, served by `form/server.py:703 _static`:

| File | Lines | Does |
|---|---|---|
| `index.html` | 33 | the shell: header, `aside.talk`, `nav.rail`, `main.stage` with `#viewport` (three.js), HUDs, `aside.inspector`, `footer.graph`, `#sheet`, `#toasts`. `<meta name="viewport" content="width=device-width,initial-scale=1">`, an import map for `three` |
| `core.js` | 72 | `S` (state), `h()` (DOM builder), `api(path, body, raw)` at `:35` → `fetch('/api' + path)`, `ApiError`, `P(rest, body, raw)` → `/projects/${S.pid}…`, `fmt/trim/dur/ago`, `toast`, `head/spec` |
| `app.js` | 397 | `render` of the stage: project header, HUD, the graph, keyboard shortcuts (3 `keydown` handlers), `localStorage` keys `form.project`, `form.session` |
| `panels.js` | 609 | `renderInspector` (parameters, checks, revisions), `renderDraft`, `openProjects`, `openAlternatives` |
| `talk.js` | 203 | the conversation beside the part: `initTalk`, `agentNow`, `renderTalk`; `poll()` at `:131` every 700 ms while a reply runs (`/chat/<job>?from=`), `pollActivity` every 1200 ms (`/activity?since=`); `localStorage` key `form.talk` |
| `viewer.js` | 375 | `Viewer` over three.js `WebGLRenderer` (`antialias`, `preserveDrawingBuffer`, shadows, local clipping) with `OrbitControls` (vendor); `geometryFrom(base64)`, `thumbnail`; picking on click (`onPick`), hover (`onHover`) |
| `style.css`, `vendor/` | | the look; three.js and OrbitControls (MIT, `vendor/THREE_LICENSE`) |

API surface the page uses: `/api/studio`, `/api/studio/refresh`, `/api/projects`, `/api/projects/<id>/<rest>`,
`/api/activity?since=`, `/api/chat` (POST), `/api/chat/<job>?from=`, `/api/chat/<job>/stop`, `/api/import` (raw).
Downloads: none today (the page shows no `outputs/` list). Uploads: `/api/import` only (a `.formstudio` bundle).
Pointer input: one `pointerdown`, one `pointermove` (the viewer). No service worker, no manifest, no clipboard or
camera API, so the page works over plain HTTP today (module C §1 explains why HTTPS still comes first).

## 2. Changes

### 2.1 Pairing (new `pair.js`, reachable at `/pair`; `index.html` stays the app)

- `/pair#token=<t>`: store `form.token` in `localStorage`, `history.replaceState` to drop the fragment, then
  `POST /api/pair` with `Authorization: Bearer <t>` (module B §2.4) → on 200 show "Paired with formstudio.local ·
  Form Studio 1.2.1" and a button "Open Form Studio" (`/`). On 401: "This pairing link is no longer valid; on the Pi:
  `form serve --print-token`." On a network error: "The engine on <host> is not answering", with the trust steps of
  module C §3.2 when `/healthz` fails with a TLS error and `http://<host>/ca.cer` loads.
- `api()` (`core.js:35`) sends `Authorization: Bearer ${localStorage.form.token}` when present; a 401 from any call
  routes to `/pair` instead of the "not answering" toast. "Unpair" (`POST /api/unpair`, clear `form.token`).
- The server sets the session cookie at pairing (module B §2.4) so that links the person taps — downloads — carry
  their own authentication. The page never needs the cookie itself.

### 2.2 Touch

- `#viewport`: `touch-action: none` so OrbitControls owns the gestures (one finger orbits, two pinch and pan —
  three.js OrbitControls supports them). Picking on `pointerup` with a movement threshold, not on hover; the
  hover affordances (`onHover`) become tap-to-select with a visible selection and a "Deselect" affordance.
- Controls: hit targets of at least 44 × 44 pt; `touch-action: manipulation` on buttons to suppress double-tap zoom;
  `:hover` styles gated behind `@media (hover: hover)`.
- Layout: iPad portrait and landscape; the inspector and the talk panel become sheets (`#sheet` exists); safe areas
  with `env(safe-area-inset-*)` and `viewport-fit=cover`; the `footer.graph` collapses to a chip that opens a sheet.
- Keyboard: the three `keydown` shortcuts (read them in `app.js`; they concern the draft and the sheet) get
  on-screen equivalents or are removed; the talk composer is a `textarea` that grows, sends from a button (never
  Enter+modifier, which the on-screen keyboard does not have).
- The desktop layout is kept as is behind the same breakpoints; the laptop-over-the-tunnel case still works.

### 2.3 Uploads (from the Files app and the camera)

- A "+" menu in the talk panel: *Photo* (`<input type="file" accept="image/*" capture="environment">`), *File*
  (`accept` from the formats table in `form/formats.py`: STL/OBJ/3MF/STEP/PDF/PNG/JPG …), *Scan* (same, no capture).
- The bytes go raw to the existing attach route (`server.py`, `verb == "attach"`, `isinstance(body, bytes)` with
  `?name=`): `POST /api/conversations/<cid>/attach?name=<file>`, `Content-Type: application/octet-stream`. Over
  the cap (module B: 64 MiB) the engine answers 413; the page says so and names the laptop route.
- Progress: `fetch` has no upload progress; use `XMLHttpRequest` for uploads only (`upload.onprogress`), wrapped in
  `core.js` as `api.upload(path, bytes, name, onProgress)`.
- Pre-flight: a mesh attachment's preflight and display proxy already exist (`server.py` `/api/conversations/<id>/preflight/<name>`
  and the mesh `?m=` routes) — show its result under the attachment.
- Chunked/resumable uploads for 500 MB scans: **not in this phase**; recorded in §7.

### 2.4 Downloads

- A new "Outputs" sheet listing the head revision's `output_files` (the design state already carries them; rule 9:
  whole paths under `outputs/`) with links to `/file/exports/<id>/<name>`; the cookie authenticates the navigation,
  Safari downloads to the Files app, and from there AirDrop/share/print (by the person; rule 7: the engine sends
  nothing anywhere).
- `navigator.share({ files })` where available (secure context) as a second affordance.

### 2.5 Read-only panels from existing routes

| Panel | Route(s) (server.py) | Shows |
|---|---|---|
| Design state | `GET /api/projects/<id>` | `done`, `open` items (rule 8: the page says "done" only when the server does), revision, purpose |
| Checks | `GET /api/projects/<id>/features/check`, the `open` rows of the state | FAIL / not run / UNPROVEN, each with its evidence class |
| Bench | `GET /api/projects/<id>/bench` | studies with state, newest result per study; "run" stays on the laptop for now |
| Revisions | `GET /api/projects/<id>/revisions`, `/diff` | the list; a geometry diff image (`/api/projects/<id>/diff` → PNG) |
| Layers | `GET /api/projects/<id>/layers` | the slice's layer canvas (`#layers` exists in `index.html`) |
| Photos | `GET /api/photos` | Blender renders, when the Pi has Blender (it will not: optional) |

Nothing on the iPad approves a release (rule 6); the panel says the approval happens on the Pi's own screen.

### 2.6 The conversation over a LAN

The polls are already short and stateless (`talk.js:131`, `:154`). Keep them; add: exponential back-off when a poll
fails (1.5 s → 30 s) and a visible "reconnecting" chip; stop polling when `document.hidden`; resume on `visibilitychange`.
`ask_user` cards and `ask_measurement` prompts already render from the conversation's events; make their controls
touch-sized. The plan ticks from the stream contract (`form/chat.py`), never from a guess — unchanged.

## 3. Interfaces

- New static files: `pair.js`, `manifest.webmanifest`, `sw.js`, icons under `assets/` (`apple-touch-icon.png` 180 px,
  `icon-192.png`, `icon-512.png`; draw them from `brand/`, no new tooling).
- `index.html`: `<meta name="apple-mobile-web-app-capable" content="yes">`, `apple-mobile-web-app-status-bar-style`,
  `apple-mobile-web-app-title`, `<link rel="manifest">`, `<link rel="apple-touch-icon">`, `theme-color`.
- `core.js`: `api()` gains the bearer header and the 401 → `/pair` route; `api.upload()`.
- `localStorage`: `form.token` (new, beside `form.project`, `form.session`, `form.talk`).
- Engine: the pairing routes and the cookie (module B); `Cache-Control` for `/sw.js` (module C §4).

## 4. Rules that bind

- Rule 8: "done is the server's answer": the page shows `done`/`open` from `GET /api/projects/<id>` verbatim.
- Rule 9: downloads name the whole paths under `outputs/`; the sheet lists `output_files` as given.
- Rule 5: evidence classes appear as the engine labels them (computed, heuristic, model, simulation).
- `form/app/qml/CONTRIBUTING-UI.md` is for the QML app; its spirit applies: shared pieces, theme tokens, no
  ad-hoc colours. The web page has `style.css` tokens; extend them, do not inline.
- "The site's only third-party request is the Cloudflare beacon" concerns the website; the web app makes **no**
  third-party request at all (check with the iPad's content blocker list or Safari's privacy report in I).

## 5. The installable app

- `manifest.webmanifest`: `name` "Form Studio", `start_url` `/`, `scope` `/`, `display` `standalone`,
  `background_color`/`theme_color` from `style.css`'s tokens, the icons above.
- `sw.js`: **network-only** for `/api/*`, `/file/*`, `/healthz` (never cache design data, never cache a response with
  `Set-Cookie`); **cache-first, version-keyed** for everything else the page loads same-origin, where the version is
  `healthz.version` (a new version purges the cache and the page offers a reload); the navigation fallback to the
  cached shell so the installed app opens offline with the "engine not answering" state. Registered only when
  `isSecureContext`; over plain HTTP the page runs as before, no worker.
- Engine: `_static` sends `Cache-Control: no-cache` for `/sw.js` and `manifest.webmanifest`, `max-age=3600` for
  `/vendor/*`.

## 6. Tests — `tests/test_web_client.py` (new, Python; no JS toolchain introduced)

- `node --check` every `.js` under `form/web` when `node` is on PATH; skip otherwise.
- The manifest parses; every icon it names exists; `start_url` is `/`.
- `sw.js` source contains the network-only rule for `/api/` and `/file/` (a literal check on the source, cheap and
  honest about what it is).
- Through the engine with `remote` set (module B's test server): `GET /`, `/pair`, `/manifest.webmanifest`,
  `/sw.js` → 200 without credentials; the manifest is `application/manifest+json`, `sw.js` is `text/javascript` with
  `Cache-Control: no-cache`.
- `api()`'s bearer header: a static check that `core.js` reads `form.token` (the behaviour itself is the iPad
  checklist in `09-testing.md` §3).
- `tests/test_neutral_names.py` scans QML/JS strings for the project-name pattern; keep new strings clean (say
  "the slicer", not a product name).

## 7. Risks and open questions

- No browser automation exists in the repo; the touch pass is verified by hand on the iPad (`09-testing.md` §3).
  If the agent on the Pi can run Chromium under Xvfb with Playwright from pip (`playwright` is not in the lock), a
  smoke journey is worth adding; it is optional and must not become a dependency of the merge.
- 500 MB scans from the iPad: a chunked upload route (`POST /api/conversations/<cid>/attach?name=&chunk=i&total=n`,
  assembled server-side under the conversation folder) is a later change; the laptop and the tunnel cover it now.
- Safari's memory ceiling for a WebGL canvas: the viewer decodes base64 into typed arrays; large meshes (millions of
  triangles) may need the LOD/proxy route (`?m=` display proxy) the page already has for attachments.
