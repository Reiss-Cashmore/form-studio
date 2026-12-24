# Native Client Phase 1 — Vertical Slice & Parallel Dispatch Spec

Status: **authoritative dispatch spec** (2026-12-23), written against `form/server.py`, `form/studio.py`, `form/web/*.js`, `shell/Sources/**`, and `docs/plans/ipad/RESULTS.md` (build 8 & build 10).

Phase 1 delivers the first real vertical slice of the native iPad app (`FormShell` -> Form Studio) by wiring the proven probe building blocks (`FormEngine`, `DesignViewer`, `PenPointer`, `ChatClient`, `EngineUploader`, `FilesInInbox`, `ServerSheet`) into a cohesive SwiftUI app. It is structured into three disjoint feature units (**P1-A**, **P1-B**, **P1-C**) that execute in parallel with zero merge conflicts, followed by one integration unit (**P1-I**).

---

## 1. Goal & Scope of Phase 1

Phase 1 implements a complete end-to-end user loop on iPadOS 17+ (targeted at iPad Pro 13-inch M4, iPadOS 27):

1. **Pair & Connect** (`ServerSheet` / `Keychain` / `FormEngine`):
   - Paste a pairing link (`https://formstudio.local:8443/pair#token=...`) or enter URL + bearer token.
   - Call `POST /api/pair` with `Authorization: Bearer <token>` to receive the `form_session` cookie (`HttpOnly; Secure; SameSite=Strict; Max-Age=31536000`).
   - Verify connectivity via `GET /healthz` and `GET /api/studio`.
2. **Home (`ProjectsSidebarView`)**:
   - Paginated/virtualized list of projects from `GET /api/studio` (`projects`).
   - Create a new project (`POST /api/projects`) or open an existing project (`GET /api/projects/<id>`).
   - Display head revision (`rNN`), recipe/design title, last updated timestamp, and error state if a project failed to load.
3. **Workspace & 3D Viewer (`WorkspaceView`, `ViewerContainerView`, `FeatureTreeView`, `CameraBarView`)**:
   - Load `GET /api/projects/<id>/view` into `DesignViewer` (SceneKit `SCNView` at 120 fps).
   - Feature tree listing `recipe.features` (or `decodedView.features`) with tap-to-select + highlight synchronization.
   - Named camera bar (`front`, `top`, `isometric`) wired to `DesignViewer.setNamedView(_:)`.
   - Apple Pencil pointer wired via `PenPointer`: hover highlights features (`UIColor.systemOrange`), pencil tap selects (`UIColor.systemBlue`), finger/pencil pan orbits, Pencil Pro squeeze / double-tap switches tool (`select` <-> `orbit`).
4. **Talk & Uploads (`TalkView`, `ConversationListView`, `MessageBubbleView`, `ComposerView`, `AttachmentPicker`)**:
   - List conversations (`GET /api/conversations`), open a conversation (`GET /api/conversations/<id>?from=0`), start a new conversation or send a message (`POST /api/chat` + `GET /api/chat/<job>?from=<n>`, or `POST /api/conversations/<id>/send` when attachments are staged, `POST /api/chat/<job>/stop` to cancel).
   - Stream live agent chunks (`ChatClient`) and render Markdown replies with `AttributedString(markdown:)`.
   - Stage & upload attachments from Files / Photo Library / drag-and-drop (`EngineUploader.attachToConversation` -> `POST /api/conversations/<id>/attach?name=<encoded>`) and handle `.onOpenURL` via `FilesInInbox`.
5. **Checks, Outputs & Make Mode (`ChecksView`, `OutputsView`, `RevisionsView`, `PipelineRunBar`, `ReleaseApprovalSheet`)**:
   - Display `checks` (`PASS` / `WARN` / `FAIL`, evidence tags `computed` / `heuristic` / `model` / `simulated` / `physical`), `done` / `open` status, and `gate` readiness (`gate.ready`, `gate.reasons`, `gate.warnings`, `gate.failures`, `gate.can_override`).
   - Trigger pipeline runs (`POST /api/projects/<id>/run`), poll `GET /api/projects/<id>/job/<job>` every 250–500 ms until terminal state, and fire a local `UNUserNotificationCenter` notification if the app is backgrounded or when a long run completes.
   - View revision history (`GET /api/projects/<id>/revisions`), download head `outputs/` files (`GET /api/projects/<id>/outputs` -> `GET /api/projects/<id>/file/outputs/<file>`), and export via `ShareLink`.
   - **Make mode release approval** (`ReleaseApprovalSheet`): enforce every `Studio.approve` server gate (`POST /api/projects/<id>/approve` with `acknowledged`, `note`, and optional `override_failures`), clearly distinguishing user approval from agent actions.

### Explicit Non-Goals for Phase 1
- Parametric sliders / live `/preview` + `/commit` draft editing (Phase 2).
- Sketch-to-feature, Pencil markup/annotation, or gizmo drag editing (Phase 8 per D10).
- Per-vertex result overlay shaders (blocked on engine serving result buffers per `12-native-client.md` §1).
- G-code / layer 2D canvas inspector (`toggleLayers`).

---

## 2. Constraints Grounded in Build-8 & Build-10 Measurements

Every architectural constraint below is backed by measured device data in `docs/plans/ipad/RESULTS.md`:

| Constraint | Measured Evidence (Build 8 & Build 10, iPad Pro 13″ M4, iPadOS 27.3) | Implementation Rule |
|---|---|---|
| **Renderer: SceneKit at 120 fps** | Build 10: `render-scenekit-view` on `bin` held **119.74 render callbacks/s** (12.91 ms first frame); synthetic 1M/2M/5M held **119.26 / 119.51 / 119.70 callbacks/s**; `camera` views switched in **6.93–7.51 ms**; `pick-real` hit **5/5** features; `pen-pointer` hover-to-highlight median **7.77 ms** (max 8.5 ms). RealityKit capped near 60/s. | Use `DesignViewer` (`SCNView`, `preferredFramesPerSecond = 120`) and `PenPointer` directly. Never use RealityKit or WKWebView for the primary 3D viewport. |
| **Paginated / Bounded Lists** | Build 8 & 10: 5,000-row `List` dropped to **34.49–40.23 callbacks/s** (393–416 dropped frames); `UICollectionView` dropped to **31.31–47.27 callbacks/s** (361–445 dropped frames). | Never render unbounded feeds in `List` or `LazyVStack`. Paginate or window `ConversationListView`, `TalkView` message feed, `ProjectsSidebarView`, and `RevisionsView` (e.g., page size ≤ 50, "Load earlier" button). |
| **HTTP/2 over Caddy TLS (HTTP/3 Off)** | Build 8 earlier `-1202` errors were QUIC/HTTP3 failures on Caddy; Build 10 `tls-detail` & `h3` proved **5/5** engine requests succeeded over **`h2` (TLSv1.3)** with `cached_alt_svc: null` and **0** TLS errors; `resolve` port `8443` ready in **8 ms**. | Keep `FormEngine`'s `URLSessionConfiguration.default` (HTTP/2 over TLSv1.3). Never enable HTTP/3 / QUIC (`assumesHTTP3Capable = false`). |
| **iOS 17.0 Deployment Target** | `shell/project.yml` sets `deploymentTarget.iOS: "17.0"` and `SWIFT_VERSION: "5.10"`. Build 10 `pencil-squeeze` proved 19 double-taps and 15 squeezes. | Gate all iOS 17.5+ APIs (such as `UIPencilInteraction(_:didReceiveTap:)` and `UIPencilInteraction(_:didReceiveSqueeze:)`) behind `@available(iOS 17.5, *)`. |
| **Zero Third-Party Dependencies** | `12-native-client.md` §6 rule 1 & 4; `tests/test_shell_project.py` enforces no `http://` literals and no ATS exceptions in `Sources/`. | Use only Apple SDK frameworks (`SwiftUI`, `SceneKit`, `UIKit`, `UniformTypeIdentifiers`, `UserNotifications`, `Security`, `CryptoKit`). Parse Markdown with Foundation's `AttributedString(markdown:)` (measured 161.72 ms for 1,000 blocks in build 10). |
| **Build-10 Failure Lessons** | Build 10 `upload` failed decoding `POST /api/conversations/<id>/attach` + `GET /api/conversations/<id>` because of strict model assumptions; `talk` failed turn 1 when Claude CLI was not signed in (`state == "failed"` with `error` string). | Decode attachment/conversation payloads defensively (`Decodable` with optional fields or `JSONValue` fallback). Surface `outcome.error` cleanly in `TalkView` without crashing. |
| **AGENTS.md Rules 6–9** | Rule 6 / D11: agents never approve; only a paired human approves via `Studio.approve` gates. Rule 7: no direct printing or third-party uploads; `ShareLink` hands files to iOS/Files. Rule 8: "done" is `state.done` from `verify` (never inferred locally). Rule 9: downloadable files come strictly from `GET /api/projects/<id>/outputs` (`outputs/` at head only). | `ReleaseApprovalSheet` must require explicit user tap + warning acknowledgement (and failure override reason if `can_override`). `OutputsView` must list only `/outputs` `files` and use `ShareLink`. |

---

## 3. Exact API Contract Table (Verified Against `form/server.py`)

All `/api/*` routes (except `/api/pair` and `/api/unpair`) require either `Authorization: Bearer <token>` or the `form_session` cookie in remote mode (`_authenticate`, `form/server.py:250`). Errors return `{"error": {"code": ..., "message": ..., "hint": ...}}` with HTTP 4xx/5xx.

| Endpoint | Method | Request Body / Query | Response JSON Fields (`form/server.py`) |
|---|---|---|---|
| `/healthz` | `GET` | — (no auth required) | `{"ok": bool, "version": str, "remote": bool, "uptime_s": int, "kernel": {...}?}` |
| `/api/pair` | `POST` | Header `Authorization: Bearer <token>` | `200 {"ok": true, "version": str, "hint": str, "public_url": str}` + `Set-Cookie: form_session=...; Path=/; HttpOnly; SameSite=Strict; Max-Age=31536000; Secure` |
| `/api/studio` | `GET` | — | `{"env": {...}, "projects": [{id, name, recipe, head, revisions, updated, error?}], "chat": {available, label?, model?, default?, agents?}, "trash": int, "recipes": [...], "recipe_titles": {...}, "assistant": {...}, "feature_kinds": [...]}` |
| `/api/projects` | `POST` | `{"name": str, "recipe": str, "brief"?: str, "values"?: {...}, "purpose"?: "print"\|"model", "process"?: str}` | `{"id": str, "job": str}` |
| `/api/projects/<id>` | `GET` | — | `st.state(pid)`: `{"purpose": {...}, "project": {id, name, recipe, head, revisions, brief, orientation, ...}, "recipe": {id, title, features, params, ...}, "status": {node: {state, key, ...}}, "approval": {state, rev?, release?, ts?, changed?}, "gate": {ready, reasons, warnings, failures, can_override, evidence_level}, "checks": {rev, checks: [{id, label, status, value, detail, evidence, feature?, at?, to?}], rollup: {PASS, WARN, FAIL}}?, "slice": {...}?, "exports": {...}?, "releases": [str], "fit": {...}?, "done"?: bool, "open"?: [...]}` |
| `/api/projects/<id>/view` | `GET` | Optional `?rev=<int>` | `{"mesh": [{"feature": str?, "part": str?, "positions": base64_f32, "indices": base64_u32}], "edges": base64_f32?}` |
| `/api/projects/<id>/outputs` | `GET` | — | `{"folder": str, "revision": int, "files": [{"file": str, "kind": str, "bytes": int?, "url": "/api/projects/<id>/file/outputs/<file>"}], "history"?: [...]}` |
| `/api/projects/<id>/file/outputs/<path>` | `GET` | — (accepts cookie or bearer) | Raw file bytes (`Content-Type` guessed, `Content-Disposition: attachment` for non-images). |
| `/api/projects/<id>/run` | `POST` | `{"nodes"?: [str], "force"?: bool}` | `{"job": str}` |
| `/api/projects/<id>/job/<job>` | `GET` | — | `{"id": str, "state": "running"\|"done"\|"failed", "steps": [{"node": str, "label": str, "state": str, "error"?: {message, hint?}}], "error"?: {message, hint?}}` |
| `/api/projects/<id>/revisions` | `GET` | — | `{"head": int, "revisions": [{n, note, ts, origin, parent?, ...}]}` |
| `/api/projects/<id>/approve` | `POST` | `{"acknowledged": [str], "note"?: str, "override_failures"?: [str]}` | `200 {"release": str, ...}` or `409` if gate fails / warnings unacknowledged / override note `< 3` chars. |
| `/api/conversations` | `GET` | Optional `?project=<id>&q=<str>&involving=<id>` | `{"conversations": [{id, title, project?, updated?, pinned?, ...}], "running": int}` |
| `/api/conversations` | `POST` | `{"project"?: str, "agent"?: str, "model"?: str, "effort"?: str, "title"?: str, "draft"?: bool}` | Conversation metadata object (`{"id": "<12-hex>", ...}`). |
| `/api/conversations/<id>` | `GET` | Optional `?from=<int>` | Conversation object with `id`, metadata, and `events` array (`from` cursor). |
| `/api/conversations/<id>/attach` | `POST` | Query `?name=<url-encoded filename>`, body `application/octet-stream` raw bytes | `{"attachments": [{"id": str, "name": str, ...}]}` |
| `/api/conversations/<id>/send` | `POST` | `{"message": str, "attachments"?: [str], "project"?: str, "agent"?: str, "model"?: str, "purpose"?: str}` | `{"id": "<10-hex job>", "conversation": "<12-hex>", "meta": {...}}` |
| `/api/chat` | `POST` | `{"message": str, "project"?: str, "session"?: str}` | `{"id": "<10-hex job>"}` |
| `/api/chat/<job>?from=<n>` | `GET` | `from=<int>` (start at `1`) | `{"id": str?, "state": "running"\|"done"\|"failed", "session"?: str, "conversation"?: str, "agent"?: str, "model"?: str, "events": [ev], "next": int, "error"?: str, "live"?: {"kind": str, "text"?: str, "name"?: str, "chars"?: int}}` |
| `/api/chat/<job>/stop` | `POST` | `{}` | `{"ok": true}` |

---

## 4. Parallel Dispatch Units & Disjoint File Ownership

Each unit edits **only** its owned directory/files. No two parallel units touch the same file. Existing probe files (`Sources/Experiments/*`, `Sources/App/DiagnosticsView.swift`, etc.) remain untouched so the probe harness continues to compile.

| Unit | Scope | Owned Files (Disjoint) | Shared / Existing Dependencies Read (Do Not Edit) |
|---|---|---|---|
| **P1-A** | Home & Workspace / 3D Viewer | `shell/Sources/Workspace/ProjectsSidebarView.swift`<br>`shell/Sources/Workspace/WorkspaceView.swift`<br>`shell/Sources/Workspace/FeatureTreeView.swift`<br>`shell/Sources/Workspace/CameraBarView.swift`<br>`shell/Sources/Workspace/ViewerContainerView.swift` | `Core/Engine.swift`, `Core/JSONValue.swift`, `Rendering/DesignViewer.swift`, `Pen/PenPointer.swift` |
| **P1-B** | Talk & Uploads | `shell/Sources/Talk/TalkView.swift`<br>`shell/Sources/Talk/ConversationListView.swift`<br>`shell/Sources/Talk/MessageBubbleView.swift`<br>`shell/Sources/Talk/ComposerView.swift`<br>`shell/Sources/Talk/AttachmentPicker.swift` | `Core/Engine.swift`, `Core/Chat.swift`, `Core/Upload.swift`, `Core/JSONValue.swift`, `Experiments/Platform.swift` (`FilesInInbox`) |
| **P1-C** | Checks, Outputs, Run & Make Mode | `shell/Sources/Make/ChecksView.swift`<br>`shell/Sources/Make/OutputsView.swift`<br>`shell/Sources/Make/RevisionsView.swift`<br>`shell/Sources/Make/PipelineRunBar.swift`<br>`shell/Sources/Make/ReleaseApprovalSheet.swift` | `Core/Engine.swift`, `Core/JSONValue.swift` |
| **P1-I** | Integration & Pre-Push Review | `shell/Sources/App/AppState.swift`<br>`shell/Sources/App/ContentView.swift`<br>`shell/Sources/FormShellApp.swift` (if needed)<br>`shell/project.yml` (if needed) | Integrates P1-A, P1-B, P1-C; runs Neon compile-check & single Xcode Cloud push |

### Unit Details

#### P1-A · Home & Workspace / 3D Viewer (`shell/Sources/Workspace/`)
- `ProjectsSidebarView`: Displays paginated project rows from `/api/studio`, search/filter, "New Project" sheet (`POST /api/projects` with recipe picker from `/api/studio`), and selection binding `selectedProjectID: String?`.
- `WorkspaceView`: Hosts `ViewerContainerView` with floating/docked `CameraBarView` and collapsible `FeatureTreeView` inspector. Triggers `DesignViewLoader.load(projectID:engine:)` when `selectedProjectID` or head revision changes.
- `ViewerContainerView`: `UIViewRepresentable` wrapping `DesignViewer` and attaching `PenPointer` (`onStateChanged` updates selected feature & current tool badge). Syncs `selectedFeature` bidirectionally with `FeatureTreeView`.
- `FeatureTreeView`: Lists `features` from the loaded `DecodedDesignView` / project state; tapping a row calls `viewer.highlight(feature:color:)` and updates `selectedFeature`.
- `CameraBarView`: Segmented/pill bar for `NamedCameraView.allCases` (`front`, `top`, `isometric`) + active `PenPointerTool` indicator (`select` / `orbit`).

#### P1-B · Talk & Uploads (`shell/Sources/Talk/`)
- `TalkView`: Main Talk container with `ConversationListView` (paginated, max 50 rows per page), active message feed (paginated/windowed), streaming `live` indicator, Stop button (`POST /api/chat/<job>/stop`), and `ComposerView`.
- `MessageBubbleView`: Renders user bubbles, agent Markdown replies via `AttributedString(markdown:)` (with plain-text fallback on parse error), tool-call status rows, and error banners.
- `ComposerView`: Multiline `TextField(..., axis: .vertical)` (respecting build-10 `keyboard` safe-area measurements), staged attachment chips with remove button, `AttachmentPicker` triggers, and Send action. If `stagedAttachments` is non-empty, creates a draft conversation (`POST /api/conversations` with `draft: true`) if needed, uploads via `EngineUploader.attachToConversation`, and sends via `POST /api/conversations/<id>/send`; otherwise uses `ChatClient.send`.
- `AttachmentPicker`: Wraps SwiftUI `.fileImporter` (STEP, STL, 3MF, images, PDFs) and `PhotosPicker` (`PhotosUI`), plus consumes `FilesInInbox.shared` URLs delivered via `.onOpenURL` with security-scoped resource access.

#### P1-C · Checks, Outputs, Run & Make Mode (`shell/Sources/Make/`)
- `PipelineRunBar`: Shows current pipeline `status` summary, "Run Pipeline" button (`POST /api/projects/<id>/run`), live step progress polled from `GET /api/projects/<id>/job/<job>`, and schedules a local `UNUserNotificationCenter` notification on job completion when backgrounded.
- `ChecksView`: Displays `state.done` / `state.open` banner (Rule 8), check rows (`PASS` / `WARN` / `FAIL`) with evidence badge (`computed`, `heuristic`, `model`, `simulated`, `physical`), and tapping a check with `feature` notifies Workspace selection.
- `OutputsView`: Fetches `GET /api/projects/<id>/outputs` (Rule 9: head `outputs/` only), downloads bytes via `engine.download(file.url)` to a temporary file URL, and presents SwiftUI `ShareLink(item: tempURL)` for Save to Files / AirDrop.
- `RevisionsView`: Fetches `GET /api/projects/<id>/revisions`, renders paginated revision timeline with `rNN` badge, note, origin, and timestamp.
- `ReleaseApprovalSheet`: Enforces `Studio.approve` gates (`gate.ready`, `gate.reasons`, `gate.warnings` checkboxes, `gate.failures` + `gate.can_override` + mandatory `note.count >= 3` when overriding). Submits `POST /api/projects/<id>/approve` only on explicit user tap.

#### P1-I · Integration & Pre-Push Review (`shell/Sources/App/`)
- `AppState.swift`: `@MainActor final class AppState: ObservableObject` holding `engine: FormEngine`, `studioSnapshot`, `selectedProjectID`, `projectState`, `selectedFeature`, `isPaired`, and refresh triggers.
- `ContentView.swift`: `NavigationSplitView` (3-column / adaptive on iPad) connecting `ProjectsSidebarView` (sidebar), `WorkspaceView` (detail), and a mode switcher for `TalkView` and Make/Prove (`ChecksView`, `OutputsView`, `RevisionsView`), plus `ServerSheet` for pairing and a link/toggle to the existing Probe Harness (`DiagnosticsView` / Experiments) during transition.
- **Pre-push gate:** Run `tests/test_shell_project.py` + `tests/test_neutral_names.py`, verify zero `http://` literals or ATS exceptions, run Neon Swift type-check if available, then perform **one** authorised push to `pi-shell-spike` for Xcode Cloud -> TestFlight.

---

## 5. Acceptance Checklist for the First Phase 1 TestFlight Build

- [ ] **Pair & Auth:** Pasting `https://formstudio.local:8443/pair#token=...` in `ServerSheet` pairs via `POST /api/pair`, persists token in `Keychain`, and loads `/api/studio` over `h2` (TLSv1.3) with zero `-1202` errors.
- [ ] **Home:** Project list loads from `/api/studio`; user can create a new project and open `coupon` or `bin`.
- [ ] **3D Viewer & Pen:** `DesignViewer` renders `bin` at ~120 fps; `CameraBarView` switches `front` / `top` / `isometric`; Apple Pencil hover highlights features, pencil tap selects them in both the 3D view and `FeatureTreeView`, and Pencil Pro squeeze / double-tap toggles `select` <-> `orbit`.
- [ ] **Talk & Uploads:** User can list conversations, send a message, watch streaming Markdown chunks arrive, stop an active job, and attach a file from Files / `PhotosPicker` / `.onOpenURL` via `EngineUploader`.
- [ ] **Checks & Pipeline:** `ChecksView` shows `done` / `open` and per-check evidence badges; `PipelineRunBar` runs `/run`, polls `/job/<id>`, refreshes state, and fires a local notification on completion.
- [ ] **Outputs & Make Mode:** `OutputsView` downloads head `outputs/` files and exports via `ShareLink`; `ReleaseApprovalSheet` approves `coupon` (`200`) and blocks `bin` (`409` or requires explicit failure override + note) per `Studio.approve` gates.
- [ ] **Repo Checks:** `/home/pi/form-studio/.venv/bin/python -m unittest tests.test_shell_project tests.test_neutral_names` passes.
