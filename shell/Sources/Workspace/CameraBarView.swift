import SwiftUI

/// Floating/overlay camera & unified Apple Pencil tool bar (`Front`, `Top`, `Iso`, `Fit`,
/// the 4 unified tools `Select`, `Orbit`, `Measure`, `Feature`, and Gizmo toggle).
struct CameraBarView: View {
    @Binding var cameraTrigger: WorkspaceCameraTrigger
    @Binding var activeTool: PenPointerTool
    let hoveredFeature: String?
    @Binding var selectedFeature: String?
    @Binding var isGizmoActive: Bool
    var canShowGizmo: Bool = true
    var onOpenPalette: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                ForEach(WorkspaceCameraPreset.allCases) { preset in
                    let isActive = cameraTrigger.preset == preset && preset != .fit
                    Button {
                        cameraTrigger = WorkspaceCameraTrigger(
                            preset: preset,
                            sequence: cameraTrigger.sequence + 1
                        )
                    } label: {
                        Label(preset.label, systemImage: preset.systemImage)
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(isActive ? Color.accentColor : Color.secondary.opacity(0.55))
                    .accessibilityIdentifier("camera-\(preset.rawValue)")
                }
            }

            Spacer(minLength: 8)

            if let hoveredFeature, hoveredFeature != selectedFeature {
                Label {
                    Text(verbatim: hoveredFeature)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "hand.point.up.left")
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.2), in: Capsule())
                .overlay { Capsule().strokeBorder(Color.orange.opacity(0.5), lineWidth: 1) }
                .foregroundStyle(Color.orange)
            }

            if let selectedFeature {
                HStack(spacing: 5) {
                    Image(systemName: "scope")
                    Text(verbatim: selectedFeature)
                        .lineLimit(1)
                    Button {
                        self.selectedFeature = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear selection")
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(Color.blue.opacity(0.5), lineWidth: 1) }
            }

            HStack(spacing: 4) {
                ForEach(PenPointerTool.allCases) { tool in
                    let isSelected = activeTool == tool
                    Button {
                        activeTool = tool
                    } label: {
                        Label(tool.label, systemImage: tool.systemImage)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? Color.accentColor : Color.clear,
                                in: Capsule()
                            )
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pen-tool-\(tool.rawValue)")
                }
                if let onOpenPalette {
                    Button {
                        onOpenPalette()
                    } label: {
                        Image(systemName: "circle.grid.2x2")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tool palette")
                    .accessibilityIdentifier("pen-tool-palette-button")
                }
            }
            .padding(3)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5) }
            .accessibilityIdentifier("pen-tool-pill")

            Button {
                isGizmoActive.toggle()
            } label: {
                Label("Gizmo", systemImage: "move.3d")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(isGizmoActive ? Color.accentColor : Color.secondary.opacity(0.55))
            .disabled(!canShowGizmo)
            .accessibilityIdentifier("gizmo-toggle-button")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
