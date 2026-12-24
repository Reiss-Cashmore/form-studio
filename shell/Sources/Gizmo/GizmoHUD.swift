import SwiftUI

/// Compact floating HUD for 3D gizmo transform & joint drag, displaying live preview delta,
/// mode selector, Apply (`POST /place`), Cancel, and error/conflict banners.
struct GizmoHUD: View {
    @ObservedObject var controller: GizmoDragController
    let engine: Engine
    let projectID: String
    let expectHead: Int?
    var onCancel: (() -> Void)? = nil

    var body: some View {
        if controller.hasTarget {
            VStack(alignment: .leading, spacing: 8) {
                headerRow
                modePickerRow
                deltaReadoutRow

                if let errorMessage = controller.errorMessage {
                    errorBanner(errorMessage)
                }

                actionRow
            }
            .padding(12)
            .frame(maxWidth: 340)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "move.3d")
                .foregroundStyle(Color.accentColor)
            Text(verbatim: controller.targetLabel.isEmpty ? "Body" : controller.targetLabel)
                .font(.caption.weight(.semibold))
                .lineLimit(1)

            Spacer(minLength: 4)

            if let joint = controller.joint {
                Text(verbatim: joint.canDrag ? joint.kind.displayName : "\(joint.kind.displayName) (read-only)")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (joint.canDrag ? Color.orange : Color.secondary).opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(joint.canDrag ? Color.orange : Color.secondary)
            }
        }
    }

    private var modePickerRow: some View {
        HStack(spacing: 6) {
            ForEach(availableModes) { mode in
                let isSelected = controller.mode == mode
                Button {
                    controller.mode = mode
                } label: {
                    Label(mode.label, systemImage: mode.systemImage)
                        .font(.caption2.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                        .background(
                            (isSelected ? Color.accentColor : Color.secondary).opacity(isSelected ? 0.22 : 0.1),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
                .disabled(controller.isCommitting)
            }
        }
    }

    private var availableModes: [GizmoMode] {
        if controller.canDragJoint {
            return [.translate, .rotate, .joint]
        }
        return [.translate, .rotate]
    }

    private var deltaReadoutRow: some View {
        HStack(spacing: 8) {
            Text(verbatim: controller.formattedDelta)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(controller.hasPendingChange ? Color.primary : Color.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Text(verbatim: "preview")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.16), in: Capsule())
                .foregroundStyle(Color.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: controller.isConflictError ? "exclamationmark.arrow.triangle.2.circlepath" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(controller.isConflictError ? Color.orange : Color.red)

            Text(verbatim: message)
                .font(.caption2)
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button {
                controller.errorMessage = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(8)
        .background(
            (controller.isConflictError ? Color.orange : Color.red).opacity(0.14),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder((controller.isConflictError ? Color.orange : Color.red).opacity(0.4), lineWidth: 1)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                controller.resetPreview()
                onCancel?()
            } label: {
                Text(verbatim: "Cancel")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(controller.isCommitting)

            Button {
                Task {
                    await controller.commit(
                        engine: engine,
                        projectID: projectID,
                        expectHead: expectHead
                    )
                }
            } label: {
                HStack(spacing: 6) {
                    if controller.isCommitting {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(verbatim: "Apply")
                        .font(.caption.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!controller.hasPendingChange || controller.isCommitting || controller.isDragging)
        }
    }
}
