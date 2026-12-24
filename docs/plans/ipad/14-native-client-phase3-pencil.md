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
Create `form/view_picking.py` (import-safe without OCCT: pure Python/NumPy serialization & validation, with any OCCT helpers strictly inside worker-only functions—never import `OCP` or `build123d` at module top level in anything reachable by server/CLI/MCP). Wire it into `op_view` (`form/kernel.py`, inside the OCCT worker), `Studio.view` / `_view_cache_file` (`form/studio.py`), and `GET /api/projects/<id>/view` (`form/server.py`) **additively**:

- **Strict `?pick=` gating & cache key**: `server.py` parses `?pick=` strictly (`"1"` or `"true"`, case-insensitive; all other values or omission mean `pick=False`). `Studio.view(..., pick=False)` threads `pick` into `_view_cache_file` so default `/view` and `?pick=1` never collide in the disk cache. Default `/view` (without `?pick=1`) is **completely unchanged** (no `face_ids`, no `picking`). Only `?pick=1` / `?pick=true` emits `face_ids` and `picking`.

1. **Per-feature triangle-to-face map (`mesh[i].face_ids`)**:
   - `face_ids`: optional `base64_u32` array of length `triangleCount` (`len(indices) // 3`), mapping SceneKit `hit.faceIndex` directly to the OCCT face index `f["index"]` from `model["faces"]`.
   - **Assembly designs**: `asm.mesh` groups by `(feature, part)`, producing multiple mesh entries that can share a `feature` name. Build `face_ids` in the same loop for each mesh path where exact OCCT face mapping exists, and identify hits by `(meshIndex, part, feature)`.
   - **Mesh-textured designs**: `meshtex` replaces `out["mesh"]` without a 1:1 OCCT face map; omit `face_ids` explicitly on those entries. Client fallback MUST handle `face_ids == nil` even when `picking` is present (falling back to triangle/vertex normal).
2. **Picking metadata (`picking`, included only when `pick=True`)**:
   - `picking.faces`: **JSON object keyed by string OCCT face id** (e.g. `"12": {...}`), because `model["faces"]` filters out unattributed faces so `f["index"]` can be sparse/non-contiguous. Never represent or index `picking.faces` as a dense array by raw OCCT id.
     ```json
     {"12": {"id": 12, "feature": "body", "part": null, "normal": [0.0, 0.0, 1.0], "center": [21.0, 21.0, 46.0], "kind": "plane"}}
     ```
     (`normal` and `center` are in design mm. `normal` is exact for `kind == "plane"` and representative at `center` for curved faces such as `cylinder`/`torus`/`bspline`; for non-planar faces the client computes the local hit-point normal from the hit triangle/vertex normals.)
   - `picking.edges`: list of B-rep edge records in design mm (`id` is the 0-based B-rep edge index from `model["shape"].edges()`, distinct from face ids; closed curves such as circles have `p0 == p1`, making `mid` the primary snap point):
     ```json
     {"id": 4, "feature": "body", "part": null, "p0": [0.0, 0.0, 46.0], "p1": [42.0, 0.0, 46.0], "mid": [21.0, 0.0, 46.0], "kind": "line"}
     ```
   - **Assembly payload (`view.assembly`)**: already returned by `op_view` for assemblies (`assembly.parts[]` with `id`, `placement` `{t, q, m}`, `bbox`, `print_bbox`; `assembly.joints[]` with `id`, `part`, `kind`, `axis`, `origin`, `range`, `range2`, `parent`, `step`, `moves`). Note `view.mesh` for assemblies is in **print-frame**, while moved part placements live in `view.assembly.parts[].placement`.
3. **Existing Route Alignment (No New Mutation Endpoints Required)**:
   - **Feature operations**: `POST /api/projects/<id>/model` (`form/modelling_api.py:72`) accepts `kind` (`"fillet"`, `"chamfer"`, `"hole"`, `"pattern"`, `"shell"`), `picks: [{"at": [x, y, z]}]`, options (`radius`, `length`, `standard`, `size`, `style`, `depth`, etc.), `expect_head`, and `preview: true|false`. Built-in / non-`FeatureDesign` recipes are refused with **409** by `_canonical`.
   - **Transform / joint drag**: `POST /api/projects/<id>/place` (`form/server.py:1294` -> `stagetools.place` / `stagetools.place_joint`) accepts `part`, `move: [dx, dy, dz]`, `rotate: {axis, deg, about}`, `joint: float`, and `expect_head`. Note: `/place` always commits a revision (no server `preview` flag).
   - **Sketch inspection**: `GET /api/projects/<id>/sketch?feature=<fid>` (`form/modelling_api.py:45` -> `modelling.get_sketch`) returns `{project, head, feature, kind, sketch, solved, values, evidence}`.

---

## 3. Phase 8A — Apple Pencil Pointer, Face/Edge Picker & Quick Feature Actions (`P8-A`)

Owned directory: `shell/Sources/Pencil/`

1. **Hover Highlight & Face Normal Readout (`FaceNormalHUD.swift`, `PencilPickerController.swift`)**:
   - `UIHoverGestureRecognizer` (60 Hz) hit-tests `DesignViewer.scnView`.
   - Resolves `(hit.meshIndex, hit.faceIndex)` -> `features[hit.meshIndex].faceIDs?[hit.faceIndex]` -> `picking.faces["\(id)"]`. When `face_ids` is absent (e.g. mesh-textured design) or `kind != "plane"`, computes the local hit normal from the hit triangle/vertex normals.
   - Highlights the hovered feature/part/face and displays a compact floating HUD pill: feature (and `part` if assembly), OCCT face/edge ID, coordinates `(x, y, z)` mm, and unit normal `(nx, ny, nz)`.
2. **Tap-to-Pick Face / Edge Coordinates (`PencilPickerController.swift`)**:
   - Driven via `PenPointer`'s unified `.pencil` tap dispatch (no duplicate `UITapGestureRecognizer` competing with `PenPointer` or `MeasureController`).
   - When the active `PenPointerTool` is `.select` or `.feature`:
     - If tap hits within a screen-space snap threshold (e.g. 12 pt) of a `picking.edges` segment, snaps to the nearest B-rep edge `mid` `[x, y, z]` and highlights the edge.
     - Otherwise picks the face hit point `(x, y, z)` and face normal `(nx, ny, nz)`.
3. **Quick Feature Popover (`QuickFeaturePopover.swift`)**:
   - Triggered on face/edge pick when `PenPointerTool` is `.feature` (or via a compact action pill on selection).
   - Supports **Fillet** (`radius` mm), **Chamfer** (`length` mm), and **Hole** (`standard`/`size`/`style`/`depth` mm) using `POST /api/projects/<id>/model`:
     - **Preview**: sends `{"kind": ..., "picks": [{"at": [x, y, z]}], ..., "preview": true}`. Inspects `preview.ok`:
       - If `preview.ok == true`, loads `preview.view.mesh` and `preview.view.edges` into `DesignViewer` without saving a revision.
       - If `preview.ok == false` (or `preview.view` is absent), surfaces `preview.refused` and `preview.next` in `QuickFeaturePopover` and keeps the head view.
     - **Commit**: sends the same payload with `"preview": false, "expect_head": currentHead`, updates `head` and calls `AppState.reloadSelectedProject()`.
     - **Cancel / Errors**: discards the draft and restores the head `/view` mesh; surfaces **409** cleanly (built-in / non-`FeatureDesign` recipe or stale `expect_head`).
4. **Pencil Pro Squeeze Radial Tool Palette (`RadialToolPalette.swift`)**:
   - Wrapped in `@available(iOS 17.5, *)` via `PenPointer`'s `UIPencilInteraction(_:didReceiveSqueeze:)` (`phase == .began` / `.changed` / `.ended`), anchored near the hover location (or screen center if hover is absent).
   - Four radial segments bound to the unified `PenPointerTool` enum: **`.select`**, **`.orbit`**, **`.measure`**, **`.feature`**.
   - Double-tap (`UIPencilInteraction(_:didReceiveTap:)` on iOS 17.5+, and `pencilInteractionDidTap(_:)` on iOS 17.0–17.4) cycles `.select` <-> `.orbit` (or last two used tools).

---

## 4. Phase 8B — 3D Transform Gizmo & Joint Drag (`P8-B`)

Owned directory: `shell/Sources/Gizmo/`

1. **SceneKit Gizmo Overlay (`TransformGizmoNode.swift`)**:
   - Renders a lightweight `SCNNode` gizmo anchored at the selected assembly part's origin (from `view.assembly.parts[].placement` + `DesignHitResult.part`, or body center for single-body designs):
     - **Translate**: X (red), Y (green), Z (blue) axis arrows.
     - **Rotate**: X, Y, Z orthogonal arc rings.
     - **Joint**: when the selected part has a literal `hinge`, `slide`/`slider`, or `cylindrical` joint in `view.assembly.joints[]`, renders a dedicated joint handle (linear arrow for `slide`/`slider`, arc for `hinge`/`cylindrical`) clamped to `joint.range`. (`ball` joints and non-literal joint expressions are not draggable; show a read-only badge.)
   - Uses `renderingOrder` / `readsFromDepthBuffer = false` on handles so the gizmo stays pickable inside or behind geometry.
2. **Simultaneous Pencil Drag & Finger Orbit (`GizmoDragController.swift`)**:
   - Pencil `UIPanGestureRecognizer` (`allowedTouchTypes = [.pencil]`) hits gizmo handles and projects screen-space drag deltas onto the active axis/plane/arc in design millimetres or degrees.
   - **Gesture arbitration**: when `GizmoDragController` begins a drag on a gizmo handle, `PenPointer`'s `.pencil` orbit pan MUST yield (via `shouldRequireFailureOf` / `gestureRecognizerShouldBegin` in `PenPointer`, or `PenPointer` routing `.pencil` pan to orbit only when `currentTool == .orbit` and no gizmo handle is hit).
   - Finger `UIPanGestureRecognizer` (`allowedTouchTypes = [.direct]`) remains bound to `DesignViewer.orbitBy(deltaX:deltaY:)` so the user can orbit with one hand while dragging with the Pencil.
3. **Live 120 fps Preview -> `expect_head` Commit (`GizmoHUD.swift`)**:
   - Because `POST /api/projects/<id>/place` always commits a revision (no server `preview` mode), drag updates the target part/node transform locally at 120 fps and displays live delta readout (`+dx, +dy, +dz mm` or `+deg°`) in `GizmoHUD`.
   - On drag end (or Apply tap), sends `POST /api/projects/<id>/place` with `expect_head`:
     - Body/part move/rotate: `{"part": partID, "move": [dx, dy, dz], "rotate": {"axis": [...], "deg": deg, "about": [...]}, "expect_head": head}`.
     - Joint drag: `{"part": partID, "joint": value, "expect_head": head}` where `value` is an **absolute pose value** (not a delta). Skip/clamp commit if `abs(value) < 1e-9` (server refuses zero-delta joint calls), and note that on commit the server rewrites part placement and shifts `joint.range` by `-value` so the part rests at `0` on reload.
   - Calls `AppState.reloadSelectedProject()` on `200` (re-reading `view.assembly.parts[].placement` and shifted `view.assembly.joints[].range`); surfaces **409** (built-in recipe or stale `expect_head`) and all other non-2xx errors (e.g. joint expression/range/zero errors) cleanly.

---

## 5. Phase 8C — On-Part Measurement & Read-Only Sketch Viewer (`P8-C`)

Owned directory: `shell/Sources/Measure/`

1. **Two-Point Face / Vertex Measurement HUD (`MeasureController.swift`, `MeasureHUD.swift`)**:
   - Active when the unified `PenPointerTool` is `.measure`; receives `.pencil` taps routed from `PenPointer` (no competing tap recognizer).
   - Picks point A and point B on the mesh (snapping to `picking.edges` endpoints/midpoints or `picking.faces` hit points, with triangle-normal fallback when `face_ids` is absent).
   - Draws a SceneKit line + endpoint spheres between A and B and computes:
     - Euclidean distance `d` (mm), axis deltas `ΔX, ΔY, ΔZ` (mm), and angle `θ` (degrees) between face normals when both picks hit faces.
   - **Provenance Rule (`AGENTS.md` rules 3 & 5)**: Every readout in `MeasureHUD` MUST be badged **`computed`** (from the B-rep/view mesh). Never label CAD viewport measurements as `measured` (which is reserved strictly for physical measurements reported by the user).
2. **Read-Only 2D Sketch Viewer (`SketchPreviewView.swift`)**:
   - Entry point: `FeatureTreeView.swift` (P8-I) adds a "View Sketch" action on sketch-based features (`extrude`, `cut`, `revolve`, `groove`), and `FaceNormalHUD.swift` (P8-A) optionally offers a "Sketch" button when hovering/selecting a sketch-based feature; both present `SketchPreviewView(projectID:featureID:engine:)`.
   - Fetches `GET /api/projects/<id>/sketch?feature=<fid>` (`form/modelling_api.py:45`), returning `{project, head, feature, kind, sketch, solved, values, evidence}` (`evidence == "solved by form.sketch2d"`).
   - Decodes `sketch.entities` (canonical `{"k": "line"|"circle"|"arc", "p": [...], ...}` with optional `r`/`construction`), `sketch.constraints` (geometric constraints), `solved` (`{ok, points, edges, dof, fully_constrained, dims, closed, loops, polygons?, open?, solve_ms}` where `solved.dims` holds dimensional constraints), and `values` (keys prefixed `<fid>_`) in a SwiftUI `Canvas` with pan/zoom. Read-only in Phase 8 (no `POST /sketch` editing).

---

## 6. Disjoint File Ownership & Parallel Dispatch Table

| Unit | Scope | Owned Files (Disjoint) | Shared Dependencies Read (Do Not Edit) |
|---|---|---|---|
| **P8-BE** | Backend `/view?pick=1` picking metadata & cache key | `form/view_picking.py`<br>`form/kernel.py` (minimal `op_view` OCCT extraction hook)<br>`form/studio.py` (`Studio.view(..., pick=False)` + `_view_cache_file` key)<br>`form/server.py` (strict `/view?pick=1\|true` pass-through)<br>`tests/test_view_picking.py` | `form/modelling_api.py`, `form/stagetools.py` |
| **P8-A** | Pencil pointer HUD, face/edge picker, quick features, radial palette | `shell/Sources/Pencil/PencilPickerController.swift`<br>`shell/Sources/Pencil/FaceNormalHUD.swift`<br>`shell/Sources/Pencil/QuickFeaturePopover.swift`<br>`shell/Sources/Pencil/RadialToolPalette.swift` | `Rendering/DesignViewer.swift`, `Pen/PenPointer.swift`, `Core/Engine.swift` |
| **P8-B** | 3D transform gizmo & joint drag | `shell/Sources/Gizmo/TransformGizmoNode.swift`<br>`shell/Sources/Gizmo/GizmoDragController.swift`<br>`shell/Sources/Gizmo/GizmoHUD.swift` | `Rendering/DesignViewer.swift`, `Pen/PenPointer.swift`, `Core/Engine.swift` |
| **P8-C** | Two-point measurement HUD & read-only sketch viewer | `shell/Sources/Measure/MeasureController.swift`<br>`shell/Sources/Measure/MeasureHUD.swift`<br>`shell/Sources/Measure/SketchPreviewView.swift` | `Rendering/DesignViewer.swift`, `Pen/PenPointer.swift`, `Core/Engine.swift` |
| **P8-I** | Integration, gesture arbitration, assembly/picking decode & reload wiring | `shell/Sources/Rendering/DesignViewer.swift` (`?pick=1`, `faceIDs`, `picking`, `assembly` decode + part placement transforms + `part`/`meshIndex` on `DesignHitResult`)<br>`shell/Sources/Pen/PenPointer.swift` (unified `PenPointerTool` `.select/.orbit/.measure/.feature`, pencil-vs-finger & gizmo arbitration)<br>`shell/Sources/App/AppState.swift` (`reloadSelectedProject()`)<br>`shell/Sources/Workspace/ViewerContainerView.swift` (injects `engine`, `projectID`, `currentHead`, `onReload`)<br>`shell/Sources/Workspace/WorkspaceView.swift`<br>`shell/Sources/Workspace/CameraBarView.swift`<br>`shell/Sources/Workspace/FeatureTreeView.swift` (`SketchPreviewView` entry point)<br>`shell/project.yml` (if needed) | Integrates P8-BE, P8-A, P8-B, P8-C; runs pre-push checks |

---

## 7. Verification Checklist

- [ ] **Backend (`P8-BE`)**: `GET /api/projects/<id>/view?pick=1` returns `face_ids` (on B-rep/assembly meshes; omitted on mesh-textured designs) and `picking.{faces, edges}` with `picking.faces` keyed by string OCCT face id; default `/view` (without `?pick=1`) is unchanged and uses a separate `_view_cache_file` key; `tests.test_view_picking` passes (single-body, assembly, and textured/mesh designs; no OCCT import in server test process).
- [ ] **Phase 8A (`P8-A`)**: Pencil hover updates `FaceNormalHUD` at ~60 Hz; tap picks exact `(x, y, z)` and `(nx, ny, nz)` (or local hit normal on curved/textured faces); Fillet/Chamfer/Hole popover previews via `POST /model` (`preview: true`), checks `preview.ok`, renders `preview.view.mesh`/`edges` or surfaces `preview.refused`/`preview.next`, commits with `expect_head`, and surfaces 409 on built-in recipes; Pencil Pro squeeze opens `RadialToolPalette` under `@available(iOS 17.5, *)`.
- [ ] **Phase 8B (`P8-B`)**: Gizmo drag moves/rotates parts or literal `hinge`/`slide`/`cylindrical` joints at 120 fps while finger pan simultaneously orbits (and `PenPointer` yields); drag end commits via `POST /place` with `expect_head` (clamping/skipping `abs(joint) < 1e-9`) and reloads `view.assembly` placements/ranges.
- [ ] **Phase 8C (`P8-C`)**: Two-point measurement displays mm/deg badged `computed` (never `measured`); `SketchPreviewView` renders `GET /sketch?feature=<fid>` (`sketch.entities`, `sketch.constraints`, `solved.dims`, `values`, `evidence`) read-only from `FeatureTreeView` / `FaceNormalHUD`.
- [ ] **Integration (`P8-I`) & Repo Checks**: `DesignViewer` decodes `face_ids`, `picking`, and `assembly` placements; `PenPointerTool` arbitrates all 4 tools without duplicate recognizers; `/home/pi/form-studio/.venv/bin/python -m unittest tests.test_shell_project tests.test_neutral_names` passes with zero `http://` literals or ATS exceptions in `shell/Sources/`.
