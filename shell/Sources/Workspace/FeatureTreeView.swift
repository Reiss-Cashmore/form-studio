import SwiftUI

/// Paginated/bounded feature & parameter inspector synchronized with `DesignViewer` selection.
struct FeatureTreeView: View {
    @ObservedObject var appState: AppState
    let projectID: String
    let designView: DecodedDesignView?
    let projectDetail: ProjectDetail?
    @Binding var selectedFeature: String?
    let hoveredFeature: String?

    @State private var featureDisplayLimit = 50
    @State private var showParameters = false
    @State private var actionFeatureItem: FeatureRowItem?
    @State private var sketchFeatureItem: FeatureRowItem?

    private static let pageSize = 50

    private var featureKindMap: [String: String] {
        guard let features = projectDetail?.project?.features else { return [:] }
        var map: [String: String] = [:]
        for entry in features {
            guard case .object(let dict) = entry else { continue }
            let kind: String?
            if case .string(let k)? = dict["kind"] {
                kind = k
            } else if case .string(let t)? = dict["type"] {
                kind = t
            } else {
                kind = nil
            }
            guard let kind, !kind.isEmpty else { continue }
            if case .string(let id)? = dict["id"], !id.isEmpty {
                map[id] = kind
            }
            if case .string(let name)? = dict["name"], !name.isEmpty {
                map[name] = kind
            }
        }
        return map
    }

    private var suppressedFeatureIDs: Set<String> {
        guard let features = projectDetail?.project?.features else { return [] }
        var result = Set<String>()
        for entry in features {
            guard case .object(let dict) = entry,
                  case .bool(true)? = dict["suppressed"] else {
                continue
            }
            if case .string(let name)? = dict["name"] {
                result.insert(name)
            } else if case .string(let id)? = dict["id"] {
                result.insert(id)
            }
        }
        return result
    }

    private var featureItems: [FeatureRowItem] {
        let suppressed = suppressedFeatureIDs
        let kindMap = featureKindMap
        if let features = designView?.features, !features.isEmpty {
            return features.enumerated().map { idx, mesh in
                FeatureRowItem(
                    id: "\(idx)-\(mesh.feature)",
                    name: mesh.feature,
                    kind: kindMap[mesh.feature],
                    part: mesh.part,
                    triangleCount: mesh.triangleCount,
                    vertexCount: mesh.vertexCount,
                    isSuppressed: suppressed.contains(mesh.feature)
                )
            }
        }

        let fallbackSource = projectDetail?.project?.features ?? projectDetail?.recipe?.features ?? []
        return fallbackSource.enumerated().compactMap { idx, entry in
            switch entry {
            case .string(let name):
                return FeatureRowItem(
                    id: "\(idx)-\(name)",
                    name: name,
                    kind: kindMap[name],
                    part: nil,
                    triangleCount: nil,
                    vertexCount: nil,
                    isSuppressed: suppressed.contains(name)
                )
            case .object(let dict):
                let name: String
                if case .string(let n)? = dict["name"] {
                    name = n
                } else if case .string(let id)? = dict["id"] {
                    name = id
                } else {
                    name = "feature_\(idx)"
                }
                let kind: String?
                if case .string(let k)? = dict["kind"] {
                    kind = k
                } else {
                    kind = kindMap[name]
                }
                return FeatureRowItem(
                    id: "\(idx)-\(name)",
                    name: name,
                    kind: kind,
                    part: nil,
                    triangleCount: nil,
                    vertexCount: nil,
                    isSuppressed: suppressed.contains(name)
                )
            default:
                return nil
            }
        }
    }

    private var visibleFeatures: [FeatureRowItem] {
        Array(featureItems.prefix(featureDisplayLimit))
    }

    private var parameterPairs: [(key: String, value: String)] {
        let project = projectDetail?.project
        var params: [String: JSONValue]?
        if let revisions = project?.revisions, let head = project?.head {
            for entry in revisions {
                guard case .object(let dict) = entry,
                      case .number(let n)? = dict["n"],
                      Int(exactly: n) == head,
                      case .object(let values)? = dict["values"] else {
                    continue
                }
                params = values
                break
            }
        }
        if params == nil {
            params = project?.parameters
        }
        guard let params else { return [] }
        return params.keys.sorted().prefix(50).compactMap { key in
            guard let val = params[key] else { return nil }
            return (key: key, value: val.displayText)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    if featureItems.isEmpty {
                        Text("No features in current view")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(visibleFeatures) { item in
                            FeatureTreeRow(
                                item: item,
                                isSelected: selectedFeature == item.name,
                                isHovered: hoveredFeature == item.name,
                                onViewSketch: item.isSketchBased && !appState.isSmokeMode
                                    ? { sketchFeatureItem = item }
                                    : nil,
                                onActions: projectDetail?.project?.head != nil && !appState.isSmokeMode
                                    ? { actionFeatureItem = item }
                                    : nil
                            )
                            .id(item.name)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectedFeature == item.name {
                                    selectedFeature = nil
                                } else {
                                    selectedFeature = item.name
                                }
                            }
                            .contextMenu {
                                if item.isSketchBased, !appState.isSmokeMode {
                                    Button {
                                        sketchFeatureItem = item
                                    } label: {
                                        Label("View Sketch", systemImage: "square.on.pencil")
                                    }
                                }
                                if projectDetail?.project?.head != nil, !appState.isSmokeMode {
                                    Button {
                                        actionFeatureItem = item
                                    } label: {
                                        Label("Feature Actions…", systemImage: "slider.horizontal.3")
                                    }
                                }
                            }
                        }

                        if featureItems.count > featureDisplayLimit {
                            Button {
                                featureDisplayLimit += Self.pageSize
                            } label: {
                                Text(verbatim: "Show more (\(featureItems.count - featureDisplayLimit) remaining)")
                                    .font(.caption.weight(.medium))
                            }
                        }
                    }
                } header: {
                    Text(verbatim: "Features (\(featureItems.count))")
                }

                if !parameterPairs.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: $showParameters) {
                            ForEach(parameterPairs, id: \.key) { pair in
                                HStack {
                                    Text(verbatim: pair.key)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(verbatim: pair.value)
                                        .font(.caption.monospaced())
                                }
                            }
                        } label: {
                            Text(verbatim: "Parameters (\(parameterPairs.count))")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .onChange(of: selectedFeature) { _, newValue in
                guard let newValue else { return }
                if let index = featureItems.firstIndex(where: { $0.name == newValue }),
                   index >= featureDisplayLimit {
                    featureDisplayLimit = min(featureItems.count, index + Self.pageSize)
                }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(newValue, anchor: .center)
                }
            }
            .sheet(item: $actionFeatureItem) { item in
                if let expectHead = projectDetail?.project?.head {
                    FeatureActionsSheet(
                        appState: appState,
                        projectID: projectID,
                        featureID: item.name,
                        featureLabel: item.name,
                        isSuppressed: item.isSuppressed,
                        expectHead: expectHead
                    ) { _ in
                        selectedFeature = nil
                    }
                }
            }
            .sheet(item: $sketchFeatureItem) { item in
                NavigationStack {
                    SketchPreviewView(
                        appState: appState,
                        projectID: projectID,
                        featureID: item.name
                    )
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { sketchFeatureItem = nil }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }
}

private struct FeatureRowItem: Identifiable {
    let id: String
    let name: String
    let kind: String?
    let part: String?
    let triangleCount: Int?
    let vertexCount: Int?
    let isSuppressed: Bool

    var isSketchBased: Bool {
        if let kind {
            return PencilHitInfo.sketchKinds.contains(kind.lowercased())
        }
        let lower = name.lowercased()
        return PencilHitInfo.sketchKinds.contains { lower == $0 || lower.hasPrefix($0 + "_") }
    }
}

private struct FeatureTreeRow: View {
    let item: FeatureRowItem
    let isSelected: Bool
    let isHovered: Bool
    let onViewSketch: (() -> Void)?
    let onActions: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "cube")
                .font(.caption)
                .foregroundStyle(isSelected ? Color.blue : (isHovered ? Color.orange : Color.secondary))

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)

                if let tri = item.triangleCount {
                    Text(verbatim: "\(tri) tris")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else if let part = item.part, !part.isEmpty {
                    Text(verbatim: part)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 4)

            if let onViewSketch {
                Button(action: onViewSketch) {
                    Image(systemName: "square.on.pencil")
                        .font(.subheadline)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("View Sketch")
                .accessibilityIdentifier("feature-sketch-\(item.name)")
            }

            if let onActions {
                Button(action: onActions) {
                    Image(systemName: "ellipsis.circle")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Feature Actions")
                .accessibilityIdentifier("feature-actions-\(item.name)")
            }
        }
        .padding(.vertical, 2)
        .listRowBackground(
            isSelected
                ? Color.blue.opacity(0.14)
                : (isHovered ? Color.orange.opacity(0.12) : Color.clear)
        )
    }
}
