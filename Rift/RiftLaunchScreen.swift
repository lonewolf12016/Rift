import SwiftUI

struct RiftLaunchWordmarkAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct RiftLaunchScreen: View {
    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assembled = false
    @State private var docked = false
    @State private var canRevealHome = false
    @State private var loadingDeadlineReached = false
    @State private var isRevealingHome = false
    @State private var dockTarget: CGRect?

    let ready: Bool
    let size: CGSize
    let wordmarkTarget: CGRect?
    let prepareHome: () -> Void
    let finish: () -> Void

    var body: some View {
        let typeSize = min(size.width * 0.175, size.height * 0.24, 184)
        let palette = RiftWordmark.palette(for: theme)
        let settled = assembled || reduceMotion
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let wordmarkCenter = CGPoint(x: center.x, y: center.y - typeSize * 0.295)
        let destination = reduceMotion ? nil : dockTarget

        ZStack {
            ZStack {
                theme.background
                RadialGradient(
                    colors: [palette[1].opacity(theme == .light ? 0.07 : 0.13), .clear],
                    center: .center, startRadius: 0, endRadius: typeSize * 3.6
                )

                ribbons(typeSize: typeSize, settled: settled)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .environment(\.layoutDirection, .leftToRight)
                    .opacity(docked ? 0 : 1)
                    .animation(.easeOut(duration: 0.42), value: docked)
            }
            .opacity(isRevealingHome ? 0 : 1)

            RiftWordmark(animatesOnAppear: false, assembly: settled ? 1 : 0, pointSize: typeSize * 0.75)
                .fixedSize()
                .modifier(RiftLaunchWordmarkMotion(progress: docked ? 1 : 0, start: wordmarkCenter,
                                                   target: destination))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .environment(\.layoutDirection, .leftToRight)
                .opacity(isRevealingHome && destination == nil ? 0 : 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading Rift")
        .accessibilityAddTraits(.isModal)
        .onChange(of: wordmarkTarget, initial: true) { _, target in
            if !docked { dockTarget = target }
        }
        .task {
            let clock = ContinuousClock()
            let start = clock.now
            do {
                if !reduceMotion {
                    try await clock.sleep(until: start + .milliseconds(120))
                    withAnimation(.easeInOut(duration: 1.25)) { assembled = true }
                    try await clock.sleep(until: start + .milliseconds(1370))
                }
                prepareHome()
                try await clock.sleep(until: start + .milliseconds(2600))
                withAnimation(.timingCurve(0.38, 0, 0.22, 1, duration: 1.25)) { docked = true }
                try await clock.sleep(until: start + .milliseconds(3390))
                canRevealHome = true
                try await clock.sleep(until: start + .milliseconds(4600))
                loadingDeadlineReached = true
            } catch { return }
        }
        .onChange(of: canRevealHome && (ready || loadingDeadlineReached), initial: true) { _, shouldReveal in
            guard shouldReveal, !isRevealingHome else { return }
            withAnimation(.easeInOut(duration: 0.52)) { isRevealingHome = true }
        }
        .task(id: isRevealingHome) {
            guard isRevealingHome else { return }
            do { try await Task.sleep(for: .milliseconds(540)) }
            catch { return }
            finish()
        }
    }

    private func ribbons(typeSize: CGFloat, settled: Bool) -> some View {
        let progress: CGFloat = settled ? 1 : 0
        return ZStack {
            ribbon(.plex, progress: progress, typeSize: typeSize, colors: [Color(hex: 0xF5CC64), Color(hex: 0xD98212)])
            ribbon(.jellyfin, progress: progress, typeSize: typeSize, colors: [Color(hex: 0x49BDDB), Color(hex: 0x8752CB)])
            ribbon(.emby, progress: progress, typeSize: typeSize, colors: [Color(hex: 0x92E384), Color(hex: 0x318A52)])
            Circle()
                .fill(theme == .light ? Color(hex: 0x584367) : Color(hex: 0xF2E9FF))
                .frame(width: typeSize * 0.037, height: typeSize * 0.037)
                .offset(y: typeSize * RiftLaunchRibbon.junctionOffset)
                .opacity(settled ? 1 : 0)
        }
    }

    private func ribbon(_ provider: MediaProvider, progress: CGFloat, typeSize: CGFloat, colors: [Color]) -> some View {
        RiftLaunchRibbon(provider: provider, progress: progress, typeSize: typeSize)
            .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
            .overlay {
                RiftLaunchRibbon(provider: provider, progress: progress, typeSize: typeSize, fold: true)
                    .fill(LinearGradient(colors: [.white.opacity(0.48), .white.opacity(0.06)],
                                         startPoint: .top, endPoint: .bottom))
            }
    }
}

private struct RiftLaunchWordmarkMotion: GeometryEffect {
    var progress: CGFloat
    let start: CGPoint
    let target: CGRect?

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let targetScale = target.map { $0.width / max(1, size.width) } ?? 1
        let horizontal = progress * (0.58 + 0.42 * progress)
        let vertical = progress * (1.30 - 0.30 * progress)
        let x = start.x + ((target?.midX ?? start.x) - start.x) * horizontal
        let y = start.y + ((target?.midY ?? start.y) - start.y) * vertical
        let scale = pow(max(0.01, targetScale), progress)
        return ProjectionTransform(CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                      tx: x - size.width * scale / 2,
                                                      ty: y - size.height * scale / 2))
    }
}

private struct RiftLaunchRibbon: Shape {
    static let junctionOffset: CGFloat = 0.46

    let provider: MediaProvider
    var progress: CGFloat
    let typeSize: CGFloat
    var fold = false

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let junction = CGPoint(x: rect.midX, y: rect.midY + typeSize * Self.junctionOffset)
        let overscan = typeSize * 0.08
        let center: [CGPoint]
        switch provider {
        case .plex:
            center = [
                CGPoint(x: rect.minX - overscan, y: junction.y + typeSize * 0.27),
                CGPoint(x: rect.minX + rect.width * 0.19, y: junction.y + typeSize * 0.67),
                CGPoint(x: rect.minX + rect.width * 0.31, y: junction.y - typeSize * 0.08),
                junction
            ]
        case .jellyfin:
            let span = rect.maxY - junction.y
            center = [
                CGPoint(x: rect.midX, y: rect.maxY + overscan),
                CGPoint(x: rect.midX, y: rect.maxY - span * 0.43),
                CGPoint(x: rect.midX - rect.width * 0.19, y: junction.y + span * 0.38),
                junction
            ]
        case .emby:
            center = [
                CGPoint(x: rect.maxX + overscan, y: junction.y + typeSize * 0.22),
                CGPoint(x: rect.maxX - rect.width * 0.19, y: junction.y + typeSize * 0.54),
                CGPoint(x: rect.maxX - rect.width * 0.30, y: junction.y - typeSize * 0.10),
                junction
            ]
        }
        let halfWidths: [CGFloat] = [0.034, 0.088, 0.066, 0.007]
        let normals = center.indices.map { index in
            let before = center[max(0, index - 1)]
            let after = center[min(center.count - 1, index + 1)]
            let dx = after.x - before.x
            let dy = after.y - before.y
            let length = max(1, hypot(dx, dy))
            let direction: CGFloat = provider == .emby ? -1 : 1
            return CGPoint(x: -dy * direction / length, y: dx * direction / length)
        }
        func edge(_ direction: CGFloat) -> [CGPoint] {
            let points = center.indices.map { index in
                let point = center[index]
                let normal = normals[index]
                let offset = direction * halfWidths[index] * typeSize
                return CGPoint(x: point.x + normal.x * offset, y: point.y + normal.y * offset)
            }
            // Split each cubic at the same progress so the ribbon grows along its curve.
            let t = min(1, max(0, progress))
            func between(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
                CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            let a = between(points[0], points[1])
            let b = between(points[1], points[2])
            let c = between(points[2], points[3])
            let d = between(a, b)
            return [points[0], a, d, between(d, between(b, c))]
        }
        let upper = edge(-1)
        let lower = edge(fold ? -0.25 : 1)
        var path = Path()
        path.move(to: upper[0])
        path.addCurve(to: upper[3], control1: upper[1], control2: upper[2])
        path.addLine(to: lower[3])
        path.addCurve(to: lower[0], control1: lower[2], control2: lower[1])
        path.closeSubpath()
        return path
    }
}
