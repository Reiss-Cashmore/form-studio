import SwiftUI

/// Compact overlay selector pill bar and colormap legend card for study result fields.
struct OverlayPickerBar: View {
    @ObservedObject var appState: AppState
    let projectID: String
    @Binding var selectedOverlayID: String?
    let onOverlayLoaded: ((OverlayFieldPayload?) -> Void)?

    @State private var overlays: [OverlaySummary] = []
    @State private var isLoadingList = false
    @State private var isLoadingPayload = false
    @State private var loadedPayload: OverlayFieldPayload?
    @State private var statusMessage: String?
    @State private var payloadCache: [String: OverlayFieldPayload] = [:]
    @State private var loadedProjectID: String?

    init(
        appState: AppState,
        projectID: String,
        selectedOverlayID: Binding<String?>,
        onOverlayLoaded: ((OverlayFieldPayload?) -> Void)? = nil
    ) {
        self.appState = appState
        self.projectID = projectID
        self._selectedOverlayID = selectedOverlayID
        self.onOverlayLoaded = onOverlayLoaded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            pickerRow

            if let activeSummary = activeSummary {
                let matchingPayload = loadedPayload?.id == activeSummary.id ? loadedPayload : nil
                legendCard(for: activeSummary, payload: matchingPayload)
                if let statusMessage {
                    Text(verbatim: statusMessage)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            } else if let statusMessage {
                Text(verbatim: statusMessage)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: projectID) {
            if loadedProjectID != nil && loadedProjectID != projectID {
                selectedOverlayID = nil
                loadedPayload = nil
                payloadCache = [:]
                statusMessage = nil
                onOverlayLoaded?(nil)
            }
            loadedProjectID = projectID
            await loadOverlayList(for: projectID)
        }
    }

    private var activeSummary: OverlaySummary? {
        guard let selectedOverlayID else { return nil }
        return overlays.first(where: { $0.id == selectedOverlayID })
    }

    @ViewBuilder
    private var pickerRow: some View {
        if isLoadingList {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking overlays…")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        } else if overlays.isEmpty {
            Label("No study overlays available", systemImage: "square.stack.3d.up.slash")
                .font(.caption)
                .foregroundStyle(Color.secondary)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    pillButton(
                        title: "Shaded",
                        isSelected: selectedOverlayID == nil,
                        accessibilityID: "overlay-pill-shaded"
                    ) {
                        selectShaded()
                    }

                    ForEach(overlays) { item in
                        pillButton(
                            title: item.displayTitle,
                            isSelected: selectedOverlayID == item.id,
                            accessibilityID: "overlay-pill-\(item.id)"
                        ) {
                            Task {
                                await selectOverlay(item)
                            }
                        }
                    }

                    if isLoadingPayload {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.leading, 4)
                    }
                }
            }
        }
    }

    private func pillButton(
        title: String,
        isSelected: Bool,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .background(
                    isSelected ? Color.accentColor : Color.secondary.opacity(0.16),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityID)
    }

    private func legendCard(for summary: OverlaySummary, payload: OverlayFieldPayload?) -> some View {
        let legend = payload?.legend ?? summary.legend
        let stops = payload?.effectiveLegendStops ?? summary.effectiveLegendStops
        let minVal = payload?.min ?? summary.min
        let maxVal = payload?.max ?? summary.max
        let unit = legend?.unit ?? payload?.unit ?? summary.unit
        let evidenceClass = payload?.evidenceClass ?? summary.evidenceClass
        let evidenceNote = legend?.evidence ?? payload?.evidence ?? summary.evidence
        let whatText = legend?.what
        let notText = legend?.not
        let colormapKind = payload?.colormapKind ?? summary.colormapKind
        let colors = OverlayColormap.swiftUIColors(legendStops: stops, fallbackKind: colormapKind)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(verbatim: legend?.title ?? payload?.displayTitle ?? summary.displayTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if let evidenceClass, !evidenceClass.isEmpty {
                    Text(verbatim: evidenceClass)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .foregroundStyle(Color.secondary)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
                        }
                }
            }

            LinearGradient(
                colors: colors,
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 8)
            .clipShape(Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
            }

            HStack {
                Text(verbatim: formatBound(minVal, unit: unit))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)

                Spacer()

                Text(verbatim: formatBound(maxVal, unit: unit))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }

            if let whatText, !whatText.isEmpty {
                Text(verbatim: whatText)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let notText, !notText.isEmpty {
                Text(verbatim: notText)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let evidenceNote, !evidenceNote.isEmpty, evidenceNote != evidenceClass {
                Text(verbatim: evidenceNote)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func formatBound(_ value: Double?, unit: String?) -> String {
        guard let value, value.isFinite else {
            return "—"
        }
        let formatted: String
        if abs(value) >= 100 || value == 0 {
            formatted = String(format: "%.1f", value)
        } else if abs(value) >= 1 {
            formatted = String(format: "%.2f", value)
        } else {
            formatted = String(format: "%.3f", value)
        }
        if let unit, !unit.isEmpty {
            return "\(formatted) \(unit)"
        }
        return formatted
    }

    private func selectShaded() {
        selectedOverlayID = nil
        loadedPayload = nil
        statusMessage = nil
        onOverlayLoaded?(nil)
    }

    private func loadOverlayList(for targetProjectID: String) async {
        guard !appState.isSmokeMode else {
            overlays = []
            statusMessage = nil
            return
        }

        isLoadingList = true
        statusMessage = nil
        defer {
            if targetProjectID == projectID {
                isLoadingList = false
            }
        }

        do {
            let encodedProject = Self.encodePathSegment(targetProjectID)
            let res = try await appState.engine.rawRequest("/api/projects/\(encodedProject)/overlays")
            guard targetProjectID == projectID else { return }

            if res.response.statusCode == 404 {
                overlays = []
                return
            }
            guard (200...299).contains(res.response.statusCode) else {
                overlays = []
                statusMessage = "Failed to load overlays (HTTP \(res.response.statusCode))."
                ProbeLog.shared.log(
                    "overlays",
                    "GET /api/projects/\(encodedProject)/overlays returned HTTP \(res.response.statusCode)"
                )
                return
            }
            let decoded = try JSONDecoder().decode(OverlayListResponse.self, from: res.data)
            overlays = decoded.overlays

            if let initialID = selectedOverlayID,
               let match = overlays.first(where: { $0.id == initialID }) {
                await selectOverlay(match)
            }
        } catch {
            guard targetProjectID == projectID else { return }
            overlays = []
            statusMessage = "Failed to load overlays."
            ProbeLog.shared.log(
                "overlays",
                "Failed to load overlays for \(targetProjectID): \(error.localizedDescription)"
            )
        }
    }

    private func selectOverlay(_ summary: OverlaySummary) async {
        selectedOverlayID = summary.id
        statusMessage = nil

        if let cached = payloadCache[summary.id] {
            loadedPayload = cached
            onOverlayLoaded?(cached)
            return
        }

        loadedPayload = nil
        onOverlayLoaded?(nil)

        guard !appState.isSmokeMode else { return }

        isLoadingPayload = true
        let targetProjectID = projectID
        defer {
            if targetProjectID == projectID && selectedOverlayID == summary.id {
                isLoadingPayload = false
            }
        }

        do {
            let encodedProject = Self.encodePathSegment(targetProjectID)
            let encodedOverlay = Self.encodePathSegment(summary.id)
            let res = try await appState.engine.rawRequest(
                "/api/projects/\(encodedProject)/overlays/\(encodedOverlay)"
            )
            guard targetProjectID == projectID, selectedOverlayID == summary.id else { return }

            guard (200...299).contains(res.response.statusCode) else {
                loadedPayload = nil
                statusMessage = "Overlay \(summary.displayTitle) unavailable (HTTP \(res.response.statusCode))."
                ProbeLog.shared.log(
                    "overlays",
                    "GET /api/projects/\(encodedProject)/overlays/\(encodedOverlay) returned HTTP \(res.response.statusCode)"
                )
                onOverlayLoaded?(nil)
                return
            }

            let payload = try JSONDecoder().decode(OverlayFieldPayload.self, from: res.data)
            payloadCache[summary.id] = payload
            loadedPayload = payload
            onOverlayLoaded?(payload)
        } catch {
            guard targetProjectID == projectID, selectedOverlayID == summary.id else { return }
            loadedPayload = nil
            statusMessage = "Failed to load overlay \(summary.displayTitle)."
            ProbeLog.shared.log(
                "overlays",
                "Failed to decode overlay \(summary.id): \(error.localizedDescription)"
            )
            onOverlayLoaded?(nil)
        }
    }

    private static func encodePathSegment(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
