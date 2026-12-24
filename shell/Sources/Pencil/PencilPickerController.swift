import Combine
import Foundation
import simd
import UIKit

/// Hover and tap resolution for the Pencil on `DesignViewer` (docs/plans/ipad/14-native-client-phase3-pencil.md §3A.1–2).
///
/// The integrator (P8-I) owns the recognizers: `PenPointer`'s `.pencil` tap and hover are handed here as a raw hit
/// `(meshIndex, part, feature, triangle, world point, world normal)`, and this object turns it into a `PencilHitInfo`
/// by way of the head's `face_ids` (triangle → OCCT face) and `picking` payload (face → kind, exact plane normal, centre,
/// area), falling back to the hit triangle's normal whenever the mesh carries no face map (a mesh-textured design) or
/// the face is curved. A tap within `snapThresholdPoints` of a projected B-rep edge snaps to that edge instead.
///
/// Nothing here talks to the engine: hover stays O(1) on the lookup tables (the measured 7.77 ms hover-to-highlight
/// budget in RESULTS.md, build 8), and edge snapping runs on a tap only.
@MainActor
final class PencilPickerController: ObservableObject {
    /// The face under the Pencil as it hovers, at the hover rate; `nil` when it leaves the mesh.
    @Published private(set) var hovered: PencilHitInfo?
    /// The last face or edge a tap picked; kept until cleared, a miss, or a reload.
    @Published private(set) var picked: PencilHitInfo?
    /// The active unified tool: only Select and Feature pick on tap.
    @Published private(set) var tool: PencilToolMode = .select

    /// The head's `picking` object (`GET /view?pick=1`), or `nil` for a plain `/view`.
    private(set) var picking: PencilPickingPayload?
    /// Per mesh node (in `DecodedDesignView.features` order), `face_ids` as decoded, or `nil` where absent.
    private(set) var faceIDs: [[UInt32]?] = []

    /// A tap this close (in points) to a projected B-rep edge snaps to the edge.
    var snapThresholdPoints: CGFloat = 12

    var onHoverChanged: ((PencilHitInfo?) -> Void)?
    var onPickChanged: ((PencilHitInfo?) -> Void)?

    // MARK: - State the integrator feeds

    /// Installs the head's picking metadata. Called by P8-I after `/view?pick=1` decodes; a reload passes both anew
    /// (both `nil`/empty for a design whose view carries none). A changed table clears hover and the pick, since the
    /// triangles they name are gone.
    func update(picking: PencilPickingPayload?, faceIDs: [[UInt32]?]) {
        let changed = self.picking != picking || self.faceIDs.count != faceIDs.count
        self.picking = picking
        self.faceIDs = faceIDs
        if changed {
            setHovered(nil)
            setPicked(nil)
        }
        ProbeLog.shared.log(
            "pencil-pick",
            "Picking metadata: faces=\(picking?.faces.count ?? 0) edges=\(picking?.edges.count ?? 0) "
                + "meshes=\(faceIDs.count) with_face_ids=\(faceIDs.filter { $0 != nil }.count)"
        )
    }

    func setTool(_ tool: PencilToolMode) {
        guard self.tool != tool else { return }
        self.tool = tool
        ProbeLog.shared.log("pencil-pick", "Tool -> \(tool.rawValue)")
        if !tool.picksOnTap {
            // Orbit and Measure own the tap; the stale face pick goes so the HUD does not offer a feature on it.
            setPicked(nil)
        }
    }

    func clearPick() {
        setPicked(nil)
    }

    // MARK: - Hit resolution

    /// Maps a viewport hit onto the head. `worldNormal` is the hit triangle's (or the mesh's interpolated) unit normal
    /// at the point, in the same frame as `worldPoint`; pass `nil` to use only what the payload knows.
    func resolve(
        meshIndex: Int,
        part: String?,
        feature: String,
        faceIndex: Int,
        worldPoint: SIMD3<Float>,
        worldNormal: SIMD3<Float>?
    ) -> PencilHitInfo {
        let point = PencilVec3(worldPoint)
        let faceID: [UInt32]? = faceIDs.indices.contains(meshIndex) ? faceIDs[meshIndex] : nil
        var occtFaceID: Int?
        if let faceID, faceID.indices.contains(faceIndex) {
            occtFaceID = Int(faceID[faceIndex])
        }
        let face = occtFaceID.flatMap { picking?.face(id: $0) }

        let normal: PencilVec3?
        let source: PencilNormalSource
        if let face, face.isPlanar, let exact = face.normal {
            // Exact for a plane: the B-rep normal holds at every point of the face.
            normal = exact.normalized
            source = .brepExact
        } else if let worldNormal, simd_length(worldNormal) > 1e-6 {
            // A curved face (the local normal at this point) or an unattributed mesh: the hit triangle's own.
            normal = PencilVec3(worldNormal).normalized
            source = .hitTriangle
        } else if let face, let representative = face.normal {
            normal = representative.normalized
            source = .brepCenter
        } else {
            normal = nil
            source = .none
        }

        return PencilHitInfo(
            meshIndex: meshIndex,
            part: part ?? face?.part,
            feature: face?.feature ?? feature,
            faceIndex: faceIndex,
            occtFaceID: occtFaceID,
            worldPoint: point,
            normal: normal,
            faceKind: face?.kind,
            area: face?.area,
            edge: nil,
            normalSource: source
        )
    }

    /// The geometric normal of one triangle of a decoded feature mesh (counter-clockwise winding as the engine writes
    /// it), for an integrator that prefers it to SceneKit's interpolated `worldNormal`. Unit length, or `nil` when the
    /// index is out of range or the triangle is degenerate.
    nonisolated static func triangleNormal(mesh: DecodedFeatureMesh, faceIndex: Int) -> SIMD3<Float>? {
        let base = faceIndex * 3
        guard faceIndex >= 0, base + 2 < mesh.indices.count else { return nil }
        let i0 = Int(mesh.indices[base])
        let i1 = Int(mesh.indices[base + 1])
        let i2 = Int(mesh.indices[base + 2])
        guard i0 < mesh.vertexCount, i1 < mesh.vertexCount, i2 < mesh.vertexCount else { return nil }
        let e1 = mesh.positions[i1] - mesh.positions[i0]
        let e2 = mesh.positions[i2] - mesh.positions[i0]
        let n = simd_cross(e1, e2)
        let len = simd_length(n)
        guard len > 1e-9 else { return nil }
        return n / len
    }

    // MARK: - Edge snapping

    /// The B-rep edge a tap snapped to, and the point on it (design mm) the pick will name.
    struct EdgeSnap: Equatable {
        let edge: PencilPickedEdge
        let point: PencilVec3
        /// Screen distance in points, for diagnostics.
        let distance: CGFloat
    }

    /// The closest projected B-rep edge to a tap within `snapThresholdPoints`, if any. `project` maps a design point to
    /// the viewport's coordinate space (the integrator's `scnView.projectPoint`), returning `nil` for a point behind the
    /// camera. Each point is projected on its own, so an edge with one end behind the camera still snaps on the points
    /// that are in front. A straight edge with both ends visible snaps to the nearest point along it; otherwise it snaps
    /// like a curve, to whichever of its start, end and mid points is nearest (the only points the payload vouches for).
    func nearestEdge(to point: CGPoint, project: (PencilVec3) -> CGPoint?) -> EdgeSnap? {
        guard let edges = picking?.edges, !edges.isEmpty else { return nil }
        var best: EdgeSnap?
        func offer(_ edge: PencilPickedEdge, at world: PencilVec3, screen: CGPoint) {
            let distance = hypot(point.x - screen.x, point.y - screen.y)
            guard distance <= snapThresholdPoints, distance < (best?.distance ?? .greatestFiniteMagnitude) else { return }
            best = EdgeSnap(edge: edge, point: world, distance: distance)
        }
        for edge in edges {
            // Mid first: a closed curve's p0 == p1, so mid is the point that is surely on it.
            let samples: [PencilVec3] = edge.isLine ? [edge.p0, edge.p1] : [edge.mid, edge.p0, edge.p1]
            let projected: [(world: PencilVec3, screen: CGPoint)] = samples.compactMap { world in
                project(world).map { (world: world, screen: $0) }
            }
            guard !projected.isEmpty else { continue }
            if edge.isLine, projected.count == 2 {
                let a = projected[0]
                let b = projected[1]
                let (t, distance) = Self.distanceToSegment(point, a.screen, b.screen)
                if distance <= snapThresholdPoints, distance < (best?.distance ?? .greatestFiniteMagnitude) {
                    best = EdgeSnap(edge: edge, point: PencilVec3.lerp(a.world, b.world, t: Double(t)), distance: distance)
                }
            } else {
                for sample in projected {
                    offer(edge, at: sample.world, screen: sample.screen)
                }
            }
        }
        return best
    }

    /// Distance from `point` to the segment `a`→`b` and the parameter (0...1) of the closest point on it.
    nonisolated static func distanceToSegment(_ point: CGPoint, _ a: CGPoint, _ b: CGPoint) -> (t: CGFloat, distance: CGFloat) {
        let ab = CGPoint(x: b.x - a.x, y: b.y - a.y)
        let lengthSquared = ab.x * ab.x + ab.y * ab.y
        guard lengthSquared > 1e-9 else {
            let d = hypot(point.x - a.x, point.y - a.y)
            return (0, d)
        }
        let ap = CGPoint(x: point.x - a.x, y: point.y - a.y)
        let raw = (ap.x * ab.x + ap.y * ab.y) / lengthSquared
        let t = max(0, min(1, raw))
        let closest = CGPoint(x: a.x + ab.x * t, y: a.y + ab.y * t)
        return (t, hypot(point.x - closest.x, point.y - closest.y))
    }

    // MARK: - Events from the gesture layer

    /// A hover moved onto a hit or off the mesh. The integrator calls this from the hover recognizer with the
    /// resolved hit; it never snaps to edges (hover stays O(1)).
    func handleHover(hit: PencilHitInfo?) {
        setHovered(hit)
    }

    /// A `.pencil` tap at `point` (the viewport's coordinates). Under Select or Feature the tap snaps to a B-rep edge
    /// within `snapThresholdPoints` (through `project`), or picks the face it hit; a miss clears the pick. Under Orbit
    /// and Measure this returns `nil` and changes nothing: those tools own the tap.
    @discardableResult
    func handleTap(
        at point: CGPoint,
        hit rawHit: PencilHitInfo?,
        project: ((PencilVec3) -> CGPoint?)? = nil
    ) -> PencilHitInfo? {
        guard tool.picksOnTap else { return nil }
        guard let rawHit else {
            setPicked(nil)
            ProbeLog.shared.log("pencil-pick", "Tap missed mesh (tool \(tool.rawValue))")
            return nil
        }
        if let project, let snap = nearestEdge(to: point, project: project) {
            let edgePick = PencilHitInfo(
                meshIndex: rawHit.meshIndex,
                part: snap.edge.part ?? rawHit.part,
                feature: snap.edge.feature ?? rawHit.feature,
                faceIndex: rawHit.faceIndex,
                occtFaceID: nil,
                worldPoint: snap.point,
                normal: nil,
                faceKind: nil,
                area: nil,
                edge: snap.edge,
                normalSource: .none
            )
            setPicked(edgePick)
            ProbeLog.shared.log(
                "pencil-pick",
                "Tap snapped to edge \(snap.edge.id) (\(snap.edge.kind ?? "?")) of \(edgePick.feature), "
                    + "\(String(format: "%.2f", snap.distance)) pt away"
            )
            return edgePick
        }
        setPicked(rawHit)
        ProbeLog.shared.log(
            "pencil-pick",
            "Tap picked \(rawHit.targetLabel) of \(rawHit.feature) (kind \(rawHit.faceKind ?? "unattributed"), "
                + "normal \(rawHit.normalSource.rawValue))"
        )
        return rawHit
    }

    // MARK: - Private

    private func setHovered(_ value: PencilHitInfo?) {
        if hovered == value { return }
        hovered = value
        onHoverChanged?(value)
    }

    private func setPicked(_ value: PencilHitInfo?) {
        if picked == value { return }
        picked = value
        onPickChanged?(value)
    }
}

// MARK: - Bridging to PenPointerTool (P8-I unifies the enum; this stays compile-safe as it grows)

extension PencilToolMode {
    /// The palette's mode for the pointer's current tool. Measure and Feature are not `PenPointerTool` cases before
    /// P8-I lands them, so anything else reads as Select.
    init(penPointerTool: PenPointerTool) {
        switch penPointerTool {
        case .select:
            self = .select
        case .orbit:
            self = .orbit
        default:
            self = .select
        }
    }

    /// The pointer tool for a Select or Orbit mode, or `nil` for Measure and Feature until P8-I adds those cases.
    var penPointerTool: PenPointerTool? {
        switch self {
        case .select:
            return .select
        case .orbit:
            return .orbit
        case .measure, .feature:
            return nil
        }
    }
}
