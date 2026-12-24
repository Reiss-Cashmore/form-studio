import SwiftUI

/// Floating/overlay camera & Apple Pencil pointer control bar (`Front`, `Top`, `Iso`, `Fit`, tool indicator,
/// and hovered/selected feature pills).
struct CameraBarView: View {
    @Binding var cameraTrigger: WorkspaceCameraTrigger
    @Binding var activeTool: PenPointerTool
    let hoveredFeature: String?
    @Binding var selectedFeature: String?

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
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.2), in: Capsule())
                .overlay { Capsule().strokeBorder(Color.orange.opacity(0.5), lineWidth: 1) }
                .foregroundStyle(.orange)
            }

            if let selectedFeature {
                HStack(spacing: 6) {
                    Image(systemName: "scope")
                    Text(verbatim: selectedFeature)
                        .lineLimit(1)
                    Button {
                        self.selectedFeature = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear selection")
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(Color.blue.opacity(0.5), lineWidth: 1) }
            }

            Button {
                activeTool.toggle()
            } label: {
                Label(
                    activeTool == .select ? "Select" : "Orbit",
                    systemImage: activeTool == .select ? "pencil.tip" : "rotate.3d"
                )
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pen-tool-pill")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
