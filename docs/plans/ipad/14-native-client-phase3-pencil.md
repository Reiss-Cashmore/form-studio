# Native Client Phase 8 — Apple Pencil, Face/Edge Picking, 3D Gizmo & Measurement Spec

Status: **authoritative dispatch spec** (2026-12-24), written against `form/server.py`, `form/modelling_api.py`, `form/modelling.py`, `form/stagetools.py`, `form/kernel.py`, `shell/Sources/Rendering/DesignViewer.swift`, `shell/Sources/Pen/PenPointer.swift`, `shell/Sources/Workspace/ViewerContainerView.swift`, and measured device baselines in `docs/plans/ipad/RESULTS.md` (build 8 & build 10).

Phase 8 implements Apple Pencil direct manipulation on the iPad native client (`FormShell`) across one minimal backend prerequisite (**P8-BE**) and three disjoint client units (**P8-A**, **P8-B**, **P8-C**), followed by one integration unit (**P8-I**).

---

## 1. Measured Grounding & Constraints (Build 8 & Build 10)

Every interaction budget below is grounded in `docs/plans/ipad/RESULTS.md` (iPad Pro 13-inch M4, `iPad16,6`, iPadOS 27.3):

| Signal | Measured Baseline | Design Rule |
|---|---|---|
| **Hover (`pen-hover`, `pen-pointer`)** | **58.24–59.91 events/s**; hover-to-highlight median **7.77 ms** (p95 **7.97 ms**, max **8.5 ms**); `zOffset` 0–0.99; hand-off gap −2.06 ms. | Keep hover hit-testing O(1) on SceneKit's `hitTest(_:options:)` + local `face_ids` lookup; never block hover on HTTP round-trips. |
| **Sampling & Latency (`pen-sampling`, `pen-latency`)** | **119.2–120.2 callbacks/s** (~240 coalesced touches/s); software pipeline latency median **10.99–12.38 ms**, p95 **14.15–15.01 ms** (`touch_to_photon_ms` missing). | Update 3D gizmo transforms and measurement overlays directly on `SCNNode` at 120 fps (`preferredFramesPerSecond = 120`). |
| **Squeeze & Double-Tap (`pencil-squeeze`, `pen-pointer`)** | **15 squeezes** (`preferred_squeeze_actions: [rawValue: 5]`), **19 double-taps** (`duplicate_tap_callbacks: 0`), `roll_readable: true`, callback-to-next-frame median **−0.15 ms**. | Wrap `UIPencilInteraction(_:didReceiveSqueeze:)` and `UIPencilInteraction(_:didReceiveTap:)` in `@available(iOS 17.5, *)` (deployment target remains **17.0**); keep `pencilInteractionDidTap(_:)` fallback. |
| **Palm Rejection (`pen-palm`)** | **0** finger touches during pencil stroke (`finger_touches_total: 1`, `finger_touches_cancelled: 1`). | Separate recognizers by `allowedTouchTypes`: `.pencil` drives picking/gizmo/measurement; `.direct` (finger) drives camera orbit simultaneously. |
| **SceneKit Viewport (`viewer`, `pick-real`)** | **119.74 render callbacks/s** on `bin` (12.91 ms first frame), **5/5** `pick-real` hits across unique features. | Extend `DesignViewer` additively; preserve `SCNView` 120 fps and HTTP/2 over Caddy TLS (`h2`, TLSv1.3). |

---

## 2. Backend Prerequisites (`P8-BE` · `form/`)

### Current Gap
`GET /api/projects/<id>/view` (`form/server.py:598` -> `Studio.view` in `form/studio.py:1862` -> `op_view` in `form/kernel.py:1116`) currently returns:
```json
{
  "mesh": [{"feature": "body", "positions": "<base64_f32>", "indices": "<base64_u32>"}],
  "edges": "<base64_f32>"
}
```
`DesignViewer.hitTestFeature(at:)` already obtains `hit.faceIndex` (the triangle index within a feature node) and `hit.localCoordinates` / `hit.worldCoordinates`, but `/view` does not yet carry per-triangle OCCT face IDs, exact B-rep face normals/centers, or edge segment IDs/midpoints.

### Minimal Additive Contract (`form/view_picking.py`)
Create `form/view_picking.py` (plain Python + NumPy, importable without OCCT; worker-safe) and wire it into `op_view` (`form/kernel.py`) and `GET /api/projects/<id>/view` (`form/server.py`) **additively** so existing `DesignViewPayload` decoders are unaffected:

1. **Per-feature triangle-to-face map (`mesh[i].face_ids`)**:
   - `face_ids`: optional `base64_u32` array of length `triangleCount` (`len(indices) // 3`), mapping SceneKit `hit.faceIndex` directly to the OCCT face index `f["index"]` from `model["faces"]`.
2. **Picking metadata (`picking`, included when `?pick=1` or cached in `op_view`)**:
   - `picking.faces`: list of face records keyed/indexed by OCCT face `id`:
     ```json
     {"id": 12, "feature": "body", "part": null, "normal": [0.0, 0.0, 1.0], "center": [21.0, 21.0, 46.0], "kind": "plane"}
     ```
     (Normal `(nx, ny, nz)` and center `(x, y, z)` are in design millimetres, matching `modelling.plan` and `stagetools.place`.)
   - `picking.edges`: list of B-rep edge records for crisp edge snapping (`fillet`, `chamfer`, `measure`):
     ```json
     {"id": 4, "feature": "body", "part": null, "p0": [0.0, 0.0, 46.0], "p1": [42.0, 0.0, 46.0], "mid": [21.0, 0.0, 46.0], "kind": "line"}
     ```
3. **Existing Route Alignment (No New Mutation Endpoints Required)**:
   - **Feature operations**: `POST /api/projects/<id>/model` (`form/modelling_api.py:72`) already accepts `kind` (`"fillet"`, `"chamfer"`, `"hole"`, `"pattern"`, `"shell"`), `picks: [{"at": [x, y, z]}]`, options (`radius`, `length`, `standard`, `size`, `style`, `depth`, etc.), `expect_head`, and `preview: true|false`.
   - **Transform / joint drag**: `POST /api/projects/<id>/place` (`form/server.py:1294` -> `stagetools.place` / `stagetools.place_joint`) already accepts `part`, `move: [dx, dy, dz]`, `rotate: {axis, deg, about}`, `joint: float`, and `expect_head`. Note: `/place` always commits a revision (no server `preview` flag).
   - **Sketch inspection**: `GET /api/projects/<id>/sketch?feature=<fid>` (`form/modelling_api.py:45` -> `modelling.get_sketch`) already returns `{project, head, feature, kind, sketch, solved, values, evidence}`.

---

## 3. Phase 8A — Apple Pencil Pointer, Face/Edge Picker & Quick Feature Actions (`P8-A`)

Owned directory: `shell/Sources/Pencil/`

1. **Hover Highlight & Face Normal Readout (`FaceNormalHUD.swift`, `PencilPickerController.swift`)**:
   - `UIHoverGestureRecognizer` (60 Hz) hit-tests `DesignViewer.scnView`.
   - Resolves `hit.faceIndex` -> `face_ids[hit.faceIndex]` -> `picking.faces[id]` (or falls back to triangle normal if `picking` is absent).
   - Highlights the hovered feature/face and displays a compact floating HUD pill: feature name, OCCT face/edge ID, coordinates `(x, y, z)` mm, and unit normal `(nx, ny, nz)`.
2. **Tap-to-Pick Face / Edge Coordinates (`PencilPickerController.swift`)**:
   - `UITapGestureRecognizer` with `allowedTouchTypes = [.pencil]`.
   - When the active tool is `Select` or `Feature`:
     - If tap hits within a screen-space snap threshold (e.g. 12 pt) of a `picking.edges` segment, snaps to the nearest B-rep edge `mid` `[x, y, z]` and highlights the edge.
     - Otherwise picks the face hit point `(x, y, z)` and face normal `(nx, ny, nz)`.
3. **Quick Feature Popover (`QuickFeaturePopover.swift`)**:
   - Triggered on face/edge pick when `Feature` tool is active (or via a compact action pill on selection).
   - Supports **Fillet** (`radius` mm), **Chamfer** (`length` mm), and **Hole** (`standard`/`size`/`style`/`depth` mm) using `POST /api/projects/<id>/model`:
     - **Preview**: sends `{"kind": ..., "picks": [{"at": [x, y, z]}], ..., "preview": true}` and loads the returned `preview.mesh` draft into `DesignViewer` without saving a revision.
     - **Commit**: sends the same payload with `"preview": false, "expect_head": currentHead`, updates `head` and triggers pipeline refresh.
     - **Cancel**: discards the draft and restores the head `/view` mesh.
4. **Pencil Pro Squeeze Radial Tool Palette (`RadialToolPalette.swift`)**:
   - Wrapped in `@available(iOS 17.5, *)` via `UIPencilInteraction(_:didReceiveSqueeze:)` (`phase == .began` / `.changed` / `.ended`), anchored near the hover location (or screen center if hover is absent).
   - Four radial segments: **`Select`**, **`Orbit`**, **`Measure`**, **`Feature`**.
   - Double-tap (`UIPencilInteraction(_:didReceiveTap:)` on iOS 17.5+, and `pencilInteractionDidTap(_:)` on iOS 17.0–17.4) cycles `Select` <-> `Orbit` (or last two used tools).

---

## 4. Phase 8B — 3D Transform Gizmo & Joint Drag (`P8-B`)

Owned directory: `shell/Sources/Gizmo/`

1. **SceneKit Gizmo Overlay (`TransformGizmoNode.swift`)**:
   - Renders a lightweight `SCNNode` gizmo anchored at the selected assembly part's origin (or body center for single-body designs):
     - **Translate**: X (red), Y (green), Z (blue) axis arrows.
     - **Rotate**: X, Y, Z orthogonal arc rings.
     - **Joint**: when the selected part has a joint declaration in `view.assembly`, renders a dedicated joint handle (linear arrow for `slide`/`slider`, arc for `hinge`/`cylindrical`) clamped to the joint's travel range.
   - Uses `renderingOrder` / `readsFromDepthBuffer = false` on handles so the gizmo stays pickable inside or behind geometry.
2. **Simultaneous Pencil Drag & Finger Orbit (`GizmoDragController.swift`)**:
   - Pencil `UIPanGestureRecognizer` (`allowedTouchTypes = [.pencil]`) hits gizmo handles and projects screen-space drag deltas onto the active axis/plane/arc in design millimetres or degrees.
   - Finger `UIPanGestureRecognizer` (`allowedTouchTypes = [.direct]`) remains bound to `DesignViewer.orbitBy(deltaX:deltaY:)` so the user can orbit with one hand while dragging with the Pencil.
3. **Live 120 fps Preview -> `expect_head` Commit (`GizmoHUD.swift`)**:
   - Because `POST /api/projects/<id>/place` always commits a revision (no server `preview` mode), drag updates the target `SCNNode` transform locally at 120 fps and displays live delta readout (`+dx, +dy, +dz mm` or `+deg°`) in `GizmoHUD`.
   - On drag end (or Apply tap), sends `POST /api/projects/<id>/place` with `expect_head`:
     - Body/part move/rotate: `{"part": partID, "move": [dx, dy, dz], "rotate": {"axis": [...], "deg": deg, "about": [...]}, "expect_head": head}`.
     - Joint drag: `{"part": partID, "joint": value, "expect_head": head}`.
   - Reloads `/view` on `200`; surfaces `409` cleanly if the design is a built-in recipe (non-editable source) or if `expect_head` is stale.

---

## 5. Phase 8C — On-Part Measurement & Read-Only Sketch Viewer (`P8-C`)

Owned directory: `shell/Sources/Measure/`

1. **Two-Point Face / Vertex Measurement HUD (`MeasureController.swift`, `MeasureHUD.swift`)**:
   - Active when the radial palette tool is `Measure`.
   - Pencil taps pick point A and point B on the mesh (snapping to `picking.edges` endpoints/midpoints or `picking.faces` hit points).
   - Draws a SceneKit line + endpoint spheres between A and B and computes:
     - Euclidean distance `d` (mm), axis deltas `ΔX, ΔY, ΔZ` (mm), and angle `θ` (degrees) between face normals when both picks hit faces.
   - **Provenance Rule (`AGENTS.md` rules 3 & 5)**: Every readout in `MeasureHUD` MUST be badged **`computed`** (from the B-rep/view mesh). Never label CAD viewport measurements as `measured` (which is reserved strictly for physical measurements reported by the user).
2. **Read-Only 2D Sketch Viewer (`SketchPreviewView.swift`)**:
   - Invoked from `FeatureTreeView` or `FaceNormalHUD` when the selected feature is a sketch-based feature (`extrude`, `cut`, `revolve`, `groove`).
   - Fetches `GET /api/projects/<id>/sketch?feature=<fid>` (`form/modelling_api.py:45`).
   - Renders the 2D `sketch` entities (lines, arcs, circles) and `solved` dimensions/constraints in a SwiftUI `Canvas` with pan/zoom, displaying parameter bindings (`values`) and the server's `evidence` tag (`solved by form.sketch2d`). Read-only in Phase 8 (no `POST /sketch` editing).

---

## 6. Disjoint File Ownership & Parallel Dispatch Table

| Unit | Scope | Owned Files (Disjoint) | Shared Dependencies Read (Do Not Edit) |
|---|---|---|---|
| **P8-BE** | Backend `/view` picking metadata | `form/view_picking.py`<br>`form/kernel.py` (minimal `op_view` hook)<br>`form/server.py` (minimal `/view?pick=` query pass-through)<br>`tests/test_view_picking.py` | `form/modelling_api.py`, `form/stagetools.py` |
| **P8-A** | Pencil pointer, face/edge picker, quick features, radial palette | `shell/Sources/Pencil/PencilPickerController.swift`<br>`shell/Sources/Pencil/FaceNormalHUD.swift`<br>`shell/Sources/Pencil/QuickFeaturePopover.swift`<br>`shell/Sources/Pencil/RadialToolPalette.swift` | `Rendering/DesignViewer.swift`, `Core/Engine.swift` |
| **P8-B** | 3D transform gizmo & joint drag | `shell/Sources/Gizmo/TransformGizmoNode.swift`<br>`shell/Sources/Gizmo/GizmoDragController.swift`<br>`shell/Sources/Gizmo/GizmoHUD.swift` | `Rendering/DesignViewer.swift`, `Core/Engine.swift` |
| **P8-C** | Two-point measurement HUD & read-only sketch viewer | `shell/Sources/Measure/MeasureController.swift`<br>`shell/Sources/Measure/MeasureHUD.swift`<br>`shell/Sources/Measure/SketchPreviewView.swift` | `Rendering/DesignViewer.swift`, `Core/Engine.swift` |
| **P8-I** | Integration & Xcode Cloud push | `shell/Sources/Workspace/ViewerContainerView.swift`<br>`shell/Sources/Workspace/WorkspaceView.swift`<br>`shell/Sources/Rendering/DesignViewer.swift` (if `face_ids` decode is added)<br>`shell/project.yml` (if needed) | Integrates P8-BE, P8-A, P8-B, P8-C; runs pre-push checks |

---

## 7. Verification Checklist

- [ ] **Backend (`P8-BE`)**: `GET /api/projects/<id>/view?pick=1` returns `face_ids` per feature mesh and `picking.{faces, edges}`; existing `/view` callers without `face_ids` decode cleanly; `tests.test_view_picking` passes.
- [ ] **Phase 8A (`P8-A`)**: Pencil hover updates `FaceNormalHUD` at ~60 Hz; tap picks exact `(x, y, z)` and `(nx, ny, nz)`; Fillet/Chamfer/Hole popover previews via `POST /model` (`preview: true`) and commits with `expect_head`; Pencil Pro squeeze opens `RadialToolPalette` under `@available(iOS 17.5, *)`.
- [ ] **Phase 8B (`P8-B`)**: Gizmo drag moves/rotates parts or joints at 120 fps while finger pan simultaneously orbits; drag end commits via `POST /place` with `expect_head`.
- [ ] **Phase 8C (`P8-C`)**: Two-point measurement displays mm/deg badged `computed` (never `measured`); `SketchPreviewView` renders `GET /sketch?feature=<fid>` read-only.
- [ ] **Repo Checks**: `/home/pi/form-studio/.venv/bin/python -m unittest tests.test_shell_project tests.test_neutral_names` passes with zero `http://` literals or ATS exceptions in `shell/Sources/`.
