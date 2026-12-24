import Foundation
import SwiftUI

/// Print Setup view for a design.
/// Strictly enforces `purpose == "print"` vs `purpose == "model"`:
/// for `model` designs, all printer, slicer, filament, and orientation controls are hidden.
/// Never triggers printing or third-party uploads.
struct PrintSetupView: View {
    @ObservedObject var appState: AppState
    let projectDetail: ProjectDetail?

    var body: some View {
        if isPrintDesign {
            printConfigurationList
        } else {
            modelNoticeView
        }
    }

    // MARK: - Purpose Guard

    /// Fails closed: print controls are only shown when the design's purpose is explicitly `"print"`.
    private var resolvedPurposeKind: String? {
        if let purpose = projectDetail?.purpose {
            if purpose.isModel == true {
                return "model"
            }
            if let kind = purpose.effectiveKind, !kind.isEmpty {
                return kind
            }
        }
        let projectID = projectDetail?.project?.id ?? appState.selectedProjectID
        if let projectID,
           let summary = appState.studio?.projects.first(where: { $0.id == projectID }),
           let summaryPurpose = summary.purpose,
           !summaryPurpose.isEmpty {
            return summaryPurpose
        }
        return nil
    }

    private var isPrintDesign: Bool {
        resolvedPurposeKind == "print"
    }

    private var modelNoticeView: some View {
        ContentUnavailableView {
            Label(
                resolvedPurposeKind == nil ? "Print Setup Unavailable" : "3D Model Design",
                systemImage: "cube"
            )
        } description: {
            Text(verbatim: modelNoticeDescription)
        }
        .navigationTitle("Print Setup")
    }

    private var modelNoticeDescription: String {
        guard let kind = resolvedPurposeKind else {
            return "Design purpose is not confirmed as print. Printer, filament, slicer, and print orientation controls are hidden."
        }
        if let process = projectDetail?.purpose?.process, !process.isEmpty {
            return "This design's purpose is \(kind) (\(process)). Printer, filament, slicer, and print orientation controls do not apply."
        }
        return "This design's purpose is \(kind). Printer, filament, slicer, and print orientation controls do not apply."
    }

    // MARK: - Print Setup (purpose == "print")

    private var printConfigurationList: some View {
        List {
            presetsSection
            sliceStatusSection
            designOverridesSection
        }
        .navigationTitle("Print Setup")
    }

    @ViewBuilder
    private var presetsSection: some View {
        Section {
            if let profile = activeProfileName {
                PrintSetupRow(title: "Active Profile", value: profile)
            }
            if let machine = presetName(for: "machine") ?? studioPrinterName {
                PrintSetupRow(title: "Printer", value: machine)
            }
            if let filament = presetName(for: "filament") {
                PrintSetupRow(title: "Filament", value: filament)
            }
            if let process = presetName(for: "process") {
                PrintSetupRow(title: "Process", value: process)
            }
            if let slicerKind = studioSlicerKind {
                PrintSetupRow(title: "Slicer", value: slicerKind)
            }
            if activeProfileName == nil,
               presetName(for: "machine") == nil,
               studioPrinterName == nil,
               presetName(for: "filament") == nil,
               presetName(for: "process") == nil {
                Text("No printer or filament presets configured.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Configured Presets")
        } footer: {
            Text("Read-only view of configured presets. Form Studio never sends files to a printer or upload service.")
        }
    }

    @ViewBuilder
    private var sliceStatusSection: some View {
        Section("Slice Status") {
            if let node = projectDetail?.status?["slice"] {
                PrintSetupRow(title: "Pipeline State", value: node.state.capitalized)
                if let rev = node.lastRev {
                    PrintSetupRow(title: "Sliced Revision", value: "r\(rev)")
                }
                if let unavailable = node.unavailable, !unavailable.isEmpty {
                    Text(verbatim: unavailable)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Slice status unavailable.")
                    .foregroundStyle(.secondary)
            }

            if case .object(let sliceObj)? = projectDetail?.slice {
                ForEach(sliceSummaryRows(from: sliceObj), id: \.title) { row in
                    PrintSetupRow(title: row.title, value: row.value)
                }
            }
        }
    }

    @ViewBuilder
    private var designOverridesSection: some View {
        let layerPreset = presetLayerNow
        let exportPreset = presetExportNow
        if layerPreset != nil || exportPreset != nil || orientationSummary != nil {
            Section("Design Setup") {
                if let layerPreset {
                    PrintSetupRow(title: "Layer Height", value: layerPreset)
                }
                if let exportPreset {
                    PrintSetupRow(title: "Export Quality", value: exportPreset)
                }
                if let orientationSummary {
                    PrintSetupRow(title: "Orientation", value: orientationSummary)
                }
            }
        }
    }

    // MARK: - Payload Extraction

    private var envDict: [String: JSONValue] {
        appState.studio?.env ?? [:]
    }

    private var studioSlicerDict: [String: JSONValue] {
        if case .object(let dict)? = envDict["slicer"] {
            return dict
        }
        return [:]
    }

    private var studioSlicerKind: String? {
        if case .string(let kind)? = studioSlicerDict["kind"], !kind.isEmpty {
            return kind
        }
        if case .string(let slicing)? = envDict["slicing"], !slicing.isEmpty {
            return slicing
        }
        return nil
    }

    private var studioPrinterName: String? {
        if case .object(let printer)? = envDict["printer"],
           case .string(let name)? = printer["name"], !name.isEmpty {
            return name
        }
        if case .object(let printer)? = projectDetail?.printer {
            if case .object(let env)? = printer["env"],
               case .string(let name)? = env["name"], !name.isEmpty {
                return name
            }
            if case .object(let slicer)? = printer["slicer"],
               case .object(let presets)? = slicer["presets"],
               case .object(let machine)? = presets["machine"],
               case .string(let name)? = machine["name"], !name.isEmpty {
                return name
            }
        }
        return nil
    }

    private var activeProfileName: String? {
        if case .object(let cal)? = projectDetail?.calibration,
           case .string(let profile)? = cal["profile"], !profile.isEmpty {
            return profile
        }
        if case .string(let profile)? = envDict["profile"], !profile.isEmpty {
            return profile
        }
        return nil
    }

    private func presetName(for key: String) -> String? {
        if case .object(let printer)? = projectDetail?.printer,
           case .object(let slicer)? = printer["slicer"],
           case .object(let presets)? = slicer["presets"],
           case .object(let entry)? = presets[key],
           case .string(let name)? = entry["name"], !name.isEmpty {
            return name
        }
        if case .object(let presets)? = studioSlicerDict["presets"],
           case .object(let entry)? = presets[key],
           case .string(let name)? = entry["name"], !name.isEmpty {
            return name
        }
        return nil
    }

    private var presetLayerNow: String? {
        guard case .object(let presets)? = projectDetail?.presets,
              let layerNow = presets["layer_now"],
              layerNow != .null else {
            return nil
        }
        return "\(layerNow.displayText) mm"
    }

    private var presetExportNow: String? {
        guard case .object(let presets)? = projectDetail?.presets,
              case .string(let exportNow)? = presets["export_now"],
              !exportNow.isEmpty else {
            return nil
        }
        return exportNow
    }

    private var orientationSummary: String? {
        guard case .object(let sliceObj)? = projectDetail?.slice,
              let orient = sliceObj["orientation"],
              orient != .null else {
            return nil
        }
        return orient.displayText
    }

    private func sliceSummaryRows(from sliceObj: [String: JSONValue]) -> [PrintSetupItem] {
        var rows: [PrintSetupItem] = []
        let keys: [(key: String, label: String, suffix: String)] = [
            ("time_s", "Estimated Time", "s"),
            ("time_text", "Estimated Time", ""),
            ("filament_g", "Estimated Filament", " g"),
            ("mass_g", "Estimated Mass", " g"),
            ("layers", "Layers", ""),
            ("layer_count", "Layers", ""),
            ("plate_count", "Plates", "")
        ]
        var seenLabels: Set<String> = []
        for entry in keys {
            guard !seenLabels.contains(entry.label),
                  let val = sliceObj[entry.key],
                  val != .null else {
                continue
            }
            seenLabels.insert(entry.label)
            rows.append(PrintSetupItem(title: entry.label, value: "\(val.displayText)\(entry.suffix)"))
        }
        if !seenLabels.contains("Plates"),
           case .array(let plates)? = sliceObj["plates"] {
            rows.append(PrintSetupItem(title: "Plates", value: "\(plates.count)"))
        }
        return rows
    }
}

// MARK: - Private Helpers

private struct PrintSetupItem {
    let title: String
    let value: String
}

private struct PrintSetupRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(verbatim: title)
            Spacer()
            Text(verbatim: value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
