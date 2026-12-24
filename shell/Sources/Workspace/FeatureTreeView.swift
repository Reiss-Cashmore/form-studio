import SwiftUI

/// Paginated/bounded feature & parameter inspector synchronized with `DesignViewer` selection.
struct FeatureTreeView: View {
    let designView: DecodedDesignView?
    let projectDetail: ProjectDetail?
    @Binding var selectedFeature: String?
    let hoveredFeature: String?

    @State private var featureDisplayLimit = 50
    @State private var showParameters = false

    private static let pageSize = 50

    private var featureItems: [FeatureRowItem] {
        if let features = designView?.features, !features.isEmpty {
            return features.enumerated().map { idx, mesh in
                FeatureRowItem(
                    id: "\(idx)-\(mesh.feature)",
                    name: mesh.feature,
                    part: mesh.part,
                    triangleCount: mesh.triangleCount,
                    vertexCount: mesh.vertexCount
                )
            }
        }

        let fallbackSource = projectDetail?.project?.features ?? projectDetail?.recipe?.features ?? []
        return fallbackSource.enumerated().compactMap { idx, entry in
            switch entry {
            case .string(let name):
                return FeatureRowItem(id: "\(idx)-\(name)", name: name, part: nil, triangleCount: nil, vertexCount: nil)
            case .object(let dict):
                let name: String
                if case .string(let n)? = dict["name"] {
                    name = n
                } else if case .string(let id)? = dict["id"] {
                    name = id
                } else {
                    name = "feature_\(idx)"
                }
                return FeatureRowItem(id: "\(idx)-\(name)", name: name, part: nil, triangleCount: nil, vertexCount: nil)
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
                      Int(n) == head,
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
                                isHovered: hoveredFeature == item.name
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
        }
    }
}

private struct FeatureRowItem: Identifiable {
    let id: String
    let name: String
    let part: String?
    let triangleCount: Int?
    let vertexCount: Int?
}

private struct FeatureTreeRow: View {
    let item: FeatureRowItem
    let isSelected: Bool
    let isHovered: Bool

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
        }
        .padding(.vertical, 2)
        .listRowBackground(
            isSelected
                ? Color.blue.opacity(0.14)
                : (isHovered ? Color.orange.opacity(0.12) : Color.clear)
        )
    }
}
