import SwiftUI

// MARK: - Layout (pure geometry, no availability needed)

/// Where the four segments of the Pencil Pro squeeze palette sit (docs/plans/ipad/14-native-client-phase3-pencil.md
/// §3A.4): a ring of four equal sectors around the hover point, Select at the top, Feature right, Orbit at the bottom,
/// Measure left, with a hub in the middle for the current tool. Pure functions, so a test can place a point.
enum PencilRadialPaletteLayout: Equatable {
    /// The first sector starts at the top (−90°) and the sectors run clockwise.
    static let startAngle = Angle.degrees(-90)

    static func sectorAngle(count: Int) -> Angle {
        .degrees(360.0 / Double(max(1, count)))
    }

    /// The ring's outer radius for a container of `size`: about a fifth of the short side, within thumb's reach.
    static func outerRadius(for size: CGSize) -> CGFloat {
        let short = min(size.width, size.height)
        return max(88.0, min(140.0, short * 0.21))
    }

    static func innerRadius(outer: CGFloat) -> CGFloat {
        outer * 0.42
    }

    /// The ring's centre: the anchor, moved in so the whole ring stays inside `size`.
    static func center(anchor: CGPoint, in size: CGSize, outer: CGFloat) -> CGPoint {
        let pad = outer + 16
        guard size.width > pad * 2, size.height > pad * 2 else {
            return CGPoint(x: size.width / 2, y: size.height / 2)
        }
        let x = max(pad, min(size.width - pad, anchor.x))
        let y = max(pad, min(size.height - pad, anchor.y))
        return CGPoint(x: x, y: y)
    }

    static func sectorRange(index: Int, count: Int) -> (start: Angle, end: Angle) {
        let step = sectorAngle(count: count)
        let start = startAngle + step * Double(index)
        return (start, start + step)
    }

    /// The point at the middle of a sector's ring, where its icon goes.
    static func iconPoint(index: Int, count: Int, center: CGPoint, outer: CGFloat) -> CGPoint {
        let (start, end) = sectorRange(index: index, count: count)
        let mid = start + (end - start) / 2
        let radius = (innerRadius(outer: outer) + outer) / 2
        return CGPoint(x: center.x + cos(mid.radians) * radius, y: center.y + sin(mid.radians) * radius)
    }

    /// The sector a point lies in, by the ring's own centre: `nil` outside the ring (the hub or beyond it).
    static func sectorIndex(at point: CGPoint, center: CGPoint, outer: CGFloat, count: Int) -> Int? {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let distance = hypot(dx, dy)
        guard distance >= innerRadius(outer: outer), distance <= outer else { return nil }
        // SwiftUI's angles run clockwise from +x (y is down); atan2 gives the same sense here.
        let twoPi = Double.pi * 2
        var theta = atan2(dy, dx) - startAngle.radians
        theta = theta.truncatingRemainder(dividingBy: twoPi)
        if theta < 0 { theta += twoPi }
        let step = sectorAngle(count: count).radians
        return min(count - 1, Int(theta / step))
    }
}

/// An annular sector of the ring, drawn about an explicit centre in whatever rect it is given.
private struct PencilRingSectorShape: Shape {
    let center: CGPoint
    let start: Angle
    let end: Angle
    let innerRadius: CGFloat
    let outerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addArc(center: center, radius: outerRadius, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: innerRadius, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

// MARK: - The palette (Pencil Pro squeeze, iOS 17.5 and later)

/// The radial tool palette Pencil Pro's squeeze opens: four segments bound to the unified tool (`Select`, `Feature`,
/// `Orbit`, `Measure`) around the hover point, the current tool in the hub. Hold the squeeze and let go over a sector
/// to pick it (`isHeld` going false with `hoverLocation` in a sector calls `onSelect`; over nothing, `onCancel`); or tap
/// a sector with a finger; a tap outside is `onCancel`. The integrator (P8-I) drives it from `PenPointer`'s
/// `UIPencilInteraction(_:didReceiveSqueeze:)` phases (`.began`/`.changed` → `isHeld`, `.ended` → released) and hover
/// location, both in the container's coordinate space, and shows it while the squeeze lasts or until a choice.
@available(iOS 17.5, *)
struct PencilRadialToolPalette: View {
    let currentTool: PencilToolMode
    /// The hover point (or the screen centre when the Pencil is not hovering), to centre the ring on.
    let anchor: CGPoint
    /// The squeeze is held (phase `.began` or `.changed`): the sector under the Pencil is chosen when it is released.
    let isHeld: Bool
    /// Where the Pencil is now, when it hovers; the sector under it is highlighted.
    let hoverLocation: CGPoint?
    let onSelect: (PencilToolMode) -> Void
    let onCancel: () -> Void

    /// The sector a finger tapped, kept lit until the palette goes.
    @State private var tappedIndex: Int?

    private var tools: [PencilToolMode] {
        PencilToolMode.radialOrder
    }

    var body: some View {
        GeometryReader { proxy in
            let outer = PencilRadialPaletteLayout.outerRadius(for: proxy.size)
            let center = PencilRadialPaletteLayout.center(anchor: anchor, in: proxy.size, outer: outer)
            let highlighted = hoverIndex(center: center, outer: outer)
            ZStack {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .allowsHitTesting(!isHeld)
                    .onTapGesture {
                        onCancel()
                    }
                ring(center: center, outer: outer, highlighted: highlighted)
                    .allowsHitTesting(!isHeld)
                caption(center: center, outer: outer, size: proxy.size, highlighted: highlighted)
                    .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.12), value: highlighted)
            .onChange(of: isHeld) { _, held in
                // The squeeze was let go: the lit sector is the choice; none, and the palette just closes.
                guard !held else { return }
                if let highlighted {
                    onSelect(tools[highlighted])
                } else {
                    onCancel()
                }
            }
        }
        .accessibilityIdentifier("pencil-radial-palette")
    }

    private func hoverIndex(center: CGPoint, outer: CGFloat) -> Int? {
        if let hoverLocation {
            return PencilRadialPaletteLayout.sectorIndex(at: hoverLocation, center: center, outer: outer, count: tools.count)
        }
        return tappedIndex
    }

    @ViewBuilder
    private func ring(center: CGPoint, outer: CGFloat, highlighted: Int?) -> some View {
        let inner = PencilRadialPaletteLayout.innerRadius(outer: outer)
        ForEach(Array(tools.enumerated()), id: \.element) { index, tool in
            let (start, end) = PencilRadialPaletteLayout.sectorRange(index: index, count: tools.count)
            let isHighlighted = highlighted == index
            let isCurrent = tool == currentTool
            let sector = PencilRingSectorShape(center: center, start: start, end: end, innerRadius: inner, outerRadius: outer)
            ZStack {
                sector
                    .fill(isHighlighted ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08))
                sector
                    .stroke(isCurrent ? Color.accentColor : Color.primary.opacity(0.18), lineWidth: isCurrent ? 2.5 : 1)
                let icon = PencilRadialPaletteLayout.iconPoint(index: index, count: tools.count, center: center, outer: outer)
                VStack(spacing: 2) {
                    Image(systemName: tool.systemImage)
                        .font(.title3.weight(.semibold))
                    Text(verbatim: tool.label)
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(isHighlighted ? Color.white : (isCurrent ? Color.accentColor : Color.primary))
                .position(icon)
            }
            .contentShape(sector)
            .onTapGesture {
                tappedIndex = index
                onSelect(tool)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tool.label)
            .accessibilityIdentifier("pencil-radial-\(tool.rawValue)")
        }
        hub(center: center, inner: inner)
    }

    @ViewBuilder
    private func hub(center: CGPoint, inner: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(Color.accentColor)
            Circle()
                .strokeBorder(Color.white.opacity(0.6), lineWidth: 1)
            Image(systemName: currentTool.systemImage)
                .font(.title2.weight(.bold))
                .foregroundStyle(Color.white)
        }
        .frame(width: inner * 2 - 10, height: inner * 2 - 10)
        .position(center)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func caption(center: CGPoint, outer: CGFloat, size: CGSize, highlighted: Int?) -> some View {
        let prompt = highlighted.map { "\(tools[$0].label): \(tools[$0].hint)" }
            ?? (isHeld ? "Release to pick a tool" : "Tap a tool, or outside to close")
        VStack(spacing: 2) {
            Text(verbatim: prompt)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.primary)
            Text(verbatim: "Current: \(currentTool.label)")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .position(x: center.x, y: min(center.y + outer + 30, size.height - 24))
    }
}

// MARK: - The iOS 17.0–17.4 fallback

/// The compact strip that stands in for the ring before iOS 17.5 (there is no squeeze there; the person opens it from
/// the tool pill): the four tools side by side, the current one tinted, and a close button.
struct PencilCompactToolStrip: View {
    let currentTool: PencilToolMode
    let onSelect: (PencilToolMode) -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(PencilToolMode.radialOrder) { tool in
                let isActive = tool == currentTool
                Button {
                    onSelect(tool)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: tool.systemImage)
                            .font(.body.weight(.semibold))
                        Text(verbatim: tool.label)
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(isActive ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(isActive ? Color.accentColor : Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pencil-strip-\(tool.rawValue)")
            }
            Button {
                onCancel()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Color.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close tool palette")
        }
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule())
        .accessibilityIdentifier("pencil-tool-strip")
    }
}

// MARK: - The one entry point

/// The ring on iOS 17.5 and later, the compact strip before that; a tap outside either closes it. Present it as an
/// overlay of the workspace: `.overlay { if showPalette { PencilToolPalettePresenter(...) } }`, with `anchor` and
/// `hoverLocation` in the overlay's coordinate space.
struct PencilToolPalettePresenter: View {
    let currentTool: PencilToolMode
    let anchor: CGPoint
    var isHeld: Bool = false
    var hoverLocation: CGPoint? = nil
    let onSelect: (PencilToolMode) -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .allowsHitTesting(!isHeld)
                .onTapGesture {
                    onCancel()
                }
            if #available(iOS 17.5, *) {
                PencilRadialToolPalette(
                    currentTool: currentTool,
                    anchor: anchor,
                    isHeld: isHeld,
                    hoverLocation: hoverLocation,
                    onSelect: onSelect,
                    onCancel: onCancel
                )
                .allowsHitTesting(!isHeld)
            } else {
                PencilCompactToolStrip(currentTool: currentTool, onSelect: onSelect, onCancel: onCancel)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 120)
            }
        }
        .allowsHitTesting(!isHeld)
    }
}
