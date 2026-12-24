import SwiftUI

/// The compact floating pill under the Pencil (docs/plans/ipad/14-native-client-phase3-pencil.md §3A.1): the hovered
/// or picked feature (and its part, in an assembly), the B-rep face or edge it landed on and the surface kind, the
/// point `(x, y, z)` mm, and the unit normal `(nx, ny, nz)` with where it came from. Every number is `computed` from
/// the head's B-rep or view mesh (AGENTS.md rules 3 and 5), never `measured`. A pick also carries the quick actions:
/// Add Feature (the `QuickFeaturePopover`) and, for a sketch-based feature, View Sketch.
struct FaceNormalHUD: View {
    /// The face or edge the last tap picked (kept until cleared).
    let pick: PencilHitInfo?
    /// What the Pencil is over right now; shown in preference to the pick while it hovers.
    let hovered: PencilHitInfo?
    /// Whether the design has several parts, so the part name is worth a word.
    var isAssembly: Bool = false
    /// Opens the quick feature popover on the pick.
    var onAddFeature: (() -> Void)? = nil
    /// Opens the read-only sketch of a sketch-based feature (`GET /sketch?feature=<fid>`), by feature id.
    var onViewSketch: ((String) -> Void)? = nil
    /// Dismisses the pick.
    var onClear: (() -> Void)? = nil

    private var shown: PencilHitInfo? {
        hovered ?? pick
    }

    private var showsHover: Bool {
        hovered != nil
    }

    var body: some View {
        if let info = shown {
            VStack(alignment: .leading, spacing: 6) {
                header(info)
                readout(info)
                if let pick, hovered == nil {
                    actions(pick)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(info.isEdge ? Color.orange.opacity(0.5) : Color.blue.opacity(0.5), lineWidth: 1)
            }
            .accessibilityIdentifier("pencil-hud")
            .accessibilityElement(children: .contain)
        }
    }

    // MARK: - Header

    @ViewBuilder
    private func header(_ info: PencilHitInfo) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: showsHover ? "hand.point.up.left" : "scope")
                .foregroundStyle(showsHover ? Color.orange : Color.blue)
            Text(verbatim: info.feature)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            if isAssembly, let part = info.part, !part.isEmpty {
                Text(verbatim: "· \(part)")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            Text(verbatim: targetKind(info))
                .font(.caption.weight(.medium))
                .foregroundStyle(info.isEdge ? Color.orange : Color.blue)
                .lineLimit(1)
                .padding(.leading, 4)
        }
    }

    private func targetKind(_ info: PencilHitInfo) -> String {
        if let edge = info.edge {
            if let kind = edge.kind, !kind.isEmpty {
                return "\(info.targetLabel) · \(kind)"
            }
            return info.targetLabel
        }
        if let kind = info.faceKind, !kind.isEmpty {
            return "\(info.targetLabel) · \(kind)"
        }
        return info.targetLabel
    }

    // MARK: - Readout

    @ViewBuilder
    private func readout(_ info: PencilHitInfo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: "(\(PencilHUDFormat.coordinate(info.worldPoint))) mm")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.primary)
                evidenceBadge
            }
            if let normal = info.normal {
                Text(verbatim: "n (\(PencilHUDFormat.normal(normal)))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                if let source = PencilHUDFormat.normalSource(info.normalSource) {
                    Text(verbatim: source)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            } else if let edge = info.edge {
                Text(verbatim: "Edge \(edge.id) · \(edge.kind ?? "curve") · an edge has no normal")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            if let area = info.area, !info.isEdge {
                Text(verbatim: "\(PencilHUDFormat.trim(area)) mm²")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    private var evidenceBadge: some View {
        Text(verbatim: "computed")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(HierarchicalShapeStyle.quaternary.opacity(0.5), in: Capsule())
    }

    // MARK: - Actions

    @ViewBuilder
    private func actions(_ pick: PencilHitInfo) -> some View {
        HStack(spacing: 8) {
            if let onAddFeature {
                Button {
                    onAddFeature()
                } label: {
                    Label("Add Feature", systemImage: "wand.and.stars")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("pencil-hud-add-feature")
            }
            if let onViewSketch, pick.isSketchBasedFeature {
                Button {
                    onViewSketch(pick.feature)
                } label: {
                    Label("Sketch", systemImage: "square.on.pencil")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("pencil-hud-sketch")
            }
            if let onClear {
                Button {
                    onClear()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear pick")
                .accessibilityIdentifier("pencil-hud-clear")
            }
        }
        .padding(.top, 2)
    }
}

// MARK: - Number formats

/// Fixed formats for the readout: two decimals for millimetres, three for a unit normal.
private enum PencilHUDFormat {
    static func coordinate(_ v: PencilVec3) -> String {
        "(\(two(v.x)), \(two(v.y)), \(two(v.z)))"
    }

    static func normal(_ v: PencilVec3) -> String {
        "(\(three(v.x)), \(three(v.y)), \(three(v.z)))"
    }

    static func two(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    static func three(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    static func trim(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// The words under the normal that say which one it is.
    static func normalSource(_ source: PencilNormalSource) -> String? {
        switch source {
        case .brepExact:
            return "plane normal, exact"
        case .brepCenter:
            return "face normal at its centre"
        case .hitTriangle:
            return "from the mesh at this point"
        case .none:
            return nil
        }
    }
}
