import Foundation
import SwiftUI

/// Compact floating read-out for the two-point measurement, always badged `computed`.
struct MeasureHUD: View {
    @ObservedObject var controller: MeasureController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow
            content
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("measure-hud")
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text(verbatim: "Measure")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.primary)

            Text(verbatim: "computed")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .foregroundStyle(Color.orange)
                .background(Color.orange.opacity(0.16), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(Color.orange.opacity(0.4), lineWidth: 0.5)
                }
                .accessibilityIdentifier("measure-evidence-computed")

            Spacer(minLength: 8)

            if controller.points.count == 2 {
                Button("Swap") {
                    controller.swap()
                }
                .font(.caption2)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityIdentifier("measure-swap")
            }

            Button("Clear") {
                controller.clear()
            }
            .font(.caption2)
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(controller.points.isEmpty)
            .accessibilityIdentifier("measure-clear")
        }
    }

    @ViewBuilder
    private var content: some View {
        if controller.points.isEmpty {
            Text(verbatim: "Tap two points on the part")
                .font(.caption)
                .foregroundStyle(Color.secondary)
        } else if controller.points.count == 1 {
            if let point = controller.pointA {
                Text(verbatim: "A: \(formatVector(point.position))")
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.primary)
                if let feature = point.feature, !feature.isEmpty {
                    Text(verbatim: feature)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
            Text(verbatim: "Tap point B to measure")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        } else {
            measurements
        }
    }

    @ViewBuilder
    private var measurements: some View {
        if let distance = controller.distanceMM {
            HStack(spacing: 8) {
                Text(verbatim: String(format: "%.2f mm", distance))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .accessibilityIdentifier("measure-distance")

                if let angle = controller.angleDegrees {
                    Text(verbatim: String(format: "%.1f°", angle))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .accessibilityIdentifier("measure-angle")
                }
            }
        }

        VStack(alignment: .leading, spacing: 3) {
            deltaRow(label: "ΔX", value: controller.deltaXMM, identifier: "measure-dx")
            deltaRow(label: "ΔY", value: controller.deltaYMM, identifier: "measure-dy")
            deltaRow(label: "ΔZ", value: controller.deltaZMM, identifier: "measure-dz")
        }

        if controller.angleDegrees == nil {
            Text(verbatim: "No pair of face normals for an angle")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    private func deltaRow(label: String, value: Double?, identifier: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: label)
                .font(.caption2.monospaced())
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 8)
            Text(verbatim: formatSignedMM(value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.primary)
                .accessibilityIdentifier(identifier)
        }
    }

    private func formatSignedMM(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        let sign = value > 0 ? "+" : ""
        return "\(sign)\(String(format: "%.2f", value)) mm"
    }

    private func formatVector(_ point: SIMD3<Float>) -> String {
        String(
            format: "(%.2f, %.2f, %.2f) mm",
            Double(point.x),
            Double(point.y),
            Double(point.z)
        )
    }
}
