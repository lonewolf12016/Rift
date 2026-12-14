import SwiftUI
import Vision

#if targetEnvironment(macCatalyst)
import UIKit
#endif

struct RiftWordmark: View {
    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var travel: CGFloat = 7
    @State private var elapsed: TimeInterval = 0

    let animatesOnAppear: Bool
    var assembly: CGFloat? = nil
    var pointSize: CGFloat? = nil
    private static let duration: TimeInterval = 0.7

    var body: some View {
        let palette = Self.palette(for: theme)
        let font = pointSize.map { Font.system(size: $0, weight: .bold, design: .monospaced) }
            ?? .system(.title2, design: .monospaced, weight: .bold)
        let spacing = pointSize.map { $0 * 7 / 22 } ?? 7
        Text("RIFT")
            .font(font)
            .tracking(spacing)
            .foregroundStyle(LinearGradient(stops: [
                .init(color: palette[0], location: 0.09),
                .init(color: palette[1], location: 0.34),
                .init(color: palette[2], location: 0.59),
                .init(color: palette[3], location: 0.84)
            ], startPoint: .leading, endPoint: .trailing))
            .textRenderer(RiftWordmarkRenderer(
                elapsed: reduceMotion || !animatesOnAppear ? Self.duration : elapsed,
                assembly: assembly ?? 1, travel: pointSize.map { $0 * 7 / 22 } ?? travel,
                assembles: assembly != nil
            ))
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityLabel("Rift")
            .task(id: reduceMotion) {
                if reduceMotion || !animatesOnAppear {
                    elapsed = Self.duration
                } else if elapsed == 0 {
                    do { try await Task.sleep(for: .milliseconds(40)) }
                    catch { return }
                    withAnimation(.linear(duration: Self.duration)) { elapsed = Self.duration }
                }
            }
    }

    static func palette(for theme: RiftTheme) -> [Color] {
        let hex: [UInt32] = theme == .light
            ? [0x8E5000, 0x6639A7, 0x285AA5, 0x1B693F]
            : [0xFFC451, 0xB990FA, 0x67A8FA, 0x75DE8E]
        return hex.map(Color.init(hex:))
    }
}

private struct RiftWordmarkRenderer: TextRenderer {
    var elapsed: TimeInterval
    var assembly: CGFloat
    let travel: CGFloat
    let assembles: Bool

    var animatableData: AnimatablePair<TimeInterval, CGFloat> {
        get { .init(elapsed, assembly) }
        set { (elapsed, assembly) = (newValue.first, newValue.second) }
    }

    var displayPadding: EdgeInsets {
        assembles
            ? .init(top: travel * 2, leading: travel * 3, bottom: travel, trailing: travel * 3)
            : .init(top: 0, leading: 0, bottom: travel, trailing: 0)
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        var index = 0
        for line in layout {
            for run in line {
                for glyph in run {
                    let progress = min(1, max(0, (elapsed - Double(index) * 0.085) / 0.44))
                    let remainder = 1 - progress
                    let offset = remainder * remainder * remainder
                    let separation = max(0, 1 - assembly)
                    let x = index < 2 ? -1.0 : 1.0
                    let outside = index == 0 || index == 3
                    var glyphContext = context
                    glyphContext.opacity *= (1 - 0.78 * offset) * (1 - 0.62 * separation)
                    glyphContext.translateBy(x: x * travel * (outside ? 2.5 : 0.4) * separation,
                                             y: travel * (CGFloat(offset) + (outside ? 0.75 : -1.5) * separation))
                    glyphContext.draw(glyph, options: .disablesSubpixelQuantization)
                    index += 1
                }
            }
        }
    }
}

enum HomeRecommendationRanking {
    struct Launch: Sendable {
        let previousIDs: [String]
        let seed = UUID()
    }

    struct Seed {
        let item: MediaItem
        let played: Bool
        let rank: Int
    }

    static func picks(from entries: [LibraryEntry], seeds: [Seed], launch: Launch) -> [LibraryEntry] {
        var genreWeights: [String: Int] = [:]
        var kindWeights: [String: Int] = [:]
        var seenSeeds = Set<[String]>()
        let watched = seeds.map { LinkedLibraryMatcher.Identity($0.item, scopeEpisodesBySeries: true) }
        let watchedShows = seeds.compactMap { $0.item.isSeriesChild ? $0.item.series : nil }
        for seed in seeds {
            let item = seed.item
            let television = item.type == "show" || item.isSeriesChild
            let kind = television ? "show" : "movie"
            let name = item.isSeriesChild ? item.series ?? item.title : item.title
            guard seenSeeds.insert([kind, normalized(name)]).inserted else { continue }
            let weight = max(1, 8 - seed.rank / 2) * (seed.played ? 2 : 1)
            kindWeights[kind, default: 0] += weight
            for genre in genres(item.genres) { genreWeights[genre, default: 0] += weight }
        }

        let ranked = entries.enumerated().compactMap { index, entry -> (entry: LibraryEntry, identity: LinkedLibraryMatcher.Identity, score: Int, order: Int)? in
            let item = entry.title.item
            let identity = LinkedLibraryMatcher.Identity(item, scopeEpisodesBySeries: true)
            guard !watched.contains(where: { $0.matches(identity, matchMovieEdition: false) }),
                  !watchedShows.contains(where: { item.type == "show" && LinkedLibraryMatcher.matchesSeriesName(item.title, $0) }) else {
                return nil
            }
            let labels = genres(entry.sources.flatMap(\.item.genres))
            let genreScore = labels.reduce(0) { $0 + genreWeights[$1, default: 0] }
            guard genreScore > 0 else { return nil }
            let affinity = kindWeights[item.type, default: 0]
            return (entry, identity, genreScore * 5 + affinity, index)
        }.sorted { first, second in
            first.score == second.score ? first.order < second.order : first.score > second.score
        }
        var presented: [LinkedLibraryMatcher.Identity] = []
        var pool: [LibraryEntry] = []
        for candidate in ranked {
            guard !presented.contains(where: { $0.matches(candidate.identity, matchMovieEdition: false) }) else { continue }
            presented.append(candidate.identity)
            pool.append(candidate.entry)
            if pool.count == 40 { break }
        }

        let previous = Set(launch.previousIDs)
        let rotation = pool.map { entry in
            var hasher = Hasher()
            hasher.combine(launch.seed)
            hasher.combine(entry.id)
            return (entry: entry, repeated: entry.sources.contains { previous.contains($0.id) },
                    order: hasher.finalize())
        }.sorted { first, second in
            if first.repeated != second.repeated { return !first.repeated }
            return (first.order, first.entry.id) < (second.order, second.entry.id)
        }
        var picks = rotation.prefix(10).map(\.entry)
        if picks.count > 1, let previousLead = launch.previousIDs.first,
           picks[0].sources.contains(where: { $0.id == previousLead }) {
            picks.swapAt(0, 1)
        }
        return picks
    }

    private static func genres(_ labels: [String]) -> Set<String> {
        Set(labels.flatMap { label in
            let name = normalized(label)
            switch name {
            case "action adventure", "action and adventure": return ["action", "adventure"]
            case "sci fi fantasy", "sci fi and fantasy", "science fiction fantasy", "science fiction and fantasy":
                return ["science fiction", "fantasy"]
            case "scifi", "sci fi", "science fiction": return ["science fiction"]
            default: return name.isEmpty ? [] : [name]
            }
        })
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: " ")
    }
}

struct HomeRecommendationHero<FirstShelf: View>: View {
    let entries: [LibraryEntry]
    let reservesSpace: Bool
    let catalog: RiftCatalog
    let compact: Bool
    let usesDuoLayout: Bool
    let active: Bool
    let isScrolling: () -> Bool
    let rowSpacing: CGFloat
    let contentInsets: EdgeInsets
    let select: (LibraryEntry) -> Void
    @ViewBuilder let firstShelf: () -> FirstShelf

    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var compactHeight: CGFloat = 314
    @ScaledMetric(relativeTo: .body) private var regularHeight: CGFloat = 344
    @ScaledMetric(relativeTo: .body) private var duoHeight: CGFloat = 232
    @State private var requestedID: String?
    @State private var displayed: Slide?
    @State private var prepared: Slide?
    @State private var visible = false
    @State private var paused = false
    @State private var hovered = false
    @State private var headerHeight: CGFloat = 0
    @FocusState private var focus: Control?

    private enum Control: Hashable { case details, previous, pause, next }

    private struct Slide {
        let entry: LibraryEntry
        var backdrop: UIImage?
        var faces: CGRect?
        var logo: UIImage?
        var details: MediaItem?
    }

    private struct Rotation: Equatable {
        let id: String?
        let enabled: Bool
    }

    var body: some View {
        let target = entries.first(where: { $0.id == requestedID }) ?? entries.first
        let slide = displayed.flatMap { visible in
            entries.first(where: { $0.id == visible.entry.id }).map {
                Slide(entry: $0, backdrop: visible.backdrop, faces: visible.faces,
                      logo: visible.logo, details: visible.details)
            }
        }
        let showsSlot = reservesSpace || target != nil
        VStack(alignment: .leading, spacing: shelfSpacing) {
            if showsSlot {
                artworkHero(slide, target: target)
            }
            firstShelf()
        }
        .anchorPreference(key: HomeRecommendationArtworkKey.self, value: .bounds) { bounds in
            HomeRecommendationArtworkLayout(artwork: showsSlot ?
                HomeRecommendationArtwork(id: slide?.entry.id ?? "loading", image: slide?.backdrop,
                                          faces: slide?.faces, bounds: bounds,
                                          headerHeight: headerHeight > 0 ? headerHeight : height,
                                          shelfSpacing: shelfSpacing, compact: compact) : nil)
        }
    }

    private func artworkHero(_ slide: Slide?, target: LibraryEntry?) -> some View {
        let artworkRevision = target.map { entry in
            let request = catalog.artworkRequest(for: entry)
            return [[entry.id]] + request.revision(for: .detailBackdrop) + request.revision(for: .titleLogo)
        }
        let targetID = target.map(\.id)
        let automatic = active && !isScrolling() && visible && !paused && !hovered && focus == nil && !reduceMotion && !voiceOver &&
            entries.count > 1 && slide?.entry.id == targetID

        return heroSlot(slide)
            .onScrollVisibilityChange(threshold: 0.55) { visible = $0 }
            #if os(tvOS)
            .focusSection()
            #else
            .onHover { hovered = $0 }
            #endif
            .accessibilityIdentifier("rift-home-recommendations")
            .task(id: artworkRevision) {
                guard let target else {
                    displayed = nil
                    prepared = nil
                    return
                }
                let incoming: Slide
                if let prepared, prepared.entry.id == target.id {
                    incoming = Slide(entry: target, backdrop: prepared.backdrop, faces: prepared.faces,
                                     logo: prepared.logo, details: prepared.details)
                } else {
                    incoming = await load(target)
                }
                guard !Task.isCancelled else { return }
                displayed = incoming
                if let upcoming = entry(after: incoming.entry.id, offset: 1) {
                    let nextSlide = await load(upcoming)
                    if !Task.isCancelled { prepared = nextSlide }
                }
            }
            .task(id: Rotation(id: targetID, enabled: automatic)) {
                guard automatic, let slide else { return }
                do { try await Task.sleep(for: .seconds(10)) }
                catch { return }
                if !Task.isCancelled { advance(from: slide.entry.id, offset: 1) }
            }
    }

    private var height: CGFloat {
        #if os(tvOS)
        464
        #else
        shortensHero ? duoHeight : (compact ? compactHeight : regularHeight)
        #endif
    }

    private var shortensHero: Bool { usesDuoLayout && !dynamicTypeSize.isAccessibilitySize }

    private var shelfSpacing: CGFloat { rowSpacing + (theme == .light ? 26 : 0) - (shortensHero ? 6 : 0) }

    private func heroSlot(_ slide: Slide?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Picked for You")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(hex: 0xE1CCFF))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: shortensHero ? 8 : (compact ? 38 : 18))
            ZStack(alignment: .bottomLeading) {
                if let slide {
                    VStack(alignment: .leading, spacing: shortensHero ? 8 : 12) {
                        information(slide)
                            .id(slide.entry.id)
                            .transition(.opacity)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 16) {
                                detailsButton(slide.entry)
                                Spacer(minLength: 16)
                                controls(slide.entry.id)
                            }
                            VStack(alignment: .leading, spacing: 12) {
                                detailsButton(slide.entry)
                                controls(slide.entry.id)
                            }
                        }
                    }
                    .transition(.opacity)
                    .zIndex(1)
                } else {
                    VStack(alignment: .leading, spacing: 9) {
                        placeholderBar(width: compact ? 156 : 218, height: 24)
                        placeholderBar(width: compact ? 118 : 168, height: 9)
                        placeholderBar(width: compact ? 210 : 300, height: 9)
                        placeholderBar(width: 104, height: 25)
                            .padding(.top, 4)
                    }
                    .accessibilityHidden(true)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: slide?.entry.id)
        }
        .padding(.top, shortensHero ? 4 : (compact ? 8 : 14))
        .padding(.bottom, shortensHero || compact ? 8 : 12)
        .padding(.leading, contentInsets.leading + 4)
        .padding(.trailing, contentInsets.trailing + 4)
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : height,
               alignment: .leading)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
    }

    private func placeholderBar(width: CGFloat, height: CGFloat) -> some View {
        Capsule().fill(.white.opacity(0.12)).frame(maxWidth: width).frame(height: height)
    }

    private func information(_ slide: Slide) -> some View {
        let item = slide.details ?? slide.entry.title.item
        let format = item.type == "show" ? "TV Series" : "Film"
        let year = item.year.map { String($0) }
        let metadata = ([format, year].compactMap { $0 } + Array(item.genres.prefix(2)))
            .joined(separator: " · ")
        return VStack(alignment: .leading, spacing: shortensHero ? 5 : 8) {
            Group {
                if let logo = slide.logo {
                    Image(uiImage: logo).resizable().scaledToFit()
                        .frame(maxWidth: compact ? 210 : 365,
                               maxHeight: shortensHero ? 52 : (compact ? 60 : 88), alignment: .leading)
                        .accessibilityLabel(item.title)
                } else {
                    Text(item.title).font(compact || shortensHero ? .title.bold() : .largeTitle.bold()).lineLimit(2)
                }
            }
            .accessibilityAddTraits(.isHeader)
            MediaRatingMetadata(text: metadata, contentRating: item.contentRating ?? slide.entry.title.item.contentRating)
                .font(.subheadline.weight(.medium)).foregroundStyle(.white.opacity(0.82))
                .lineLimit(shortensHero ? 1 : 2)
            if let summary = item.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(summary).font(.callout).lineLimit(shortensHero ? (compact ? 1 : 2) : 3)
                    .foregroundStyle(.white.opacity(0.94))
            }
        }
        .frame(maxWidth: 530, alignment: .leading)
        .shadow(color: .black.opacity(0.65), radius: 5, y: 2)
    }

    private func detailsButton(_ entry: LibraryEntry) -> some View {
        Button { select(entry) } label: {
            Label(entry.title.item.type == "show" ? "View Series" : "View Details", systemImage: "arrow.right")
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(hex: 0x7650B5))
        .focused($focus, equals: .details)
        .accessibilityIdentifier("rift-recommendation-details")
    }

    @ViewBuilder private func controls(_ id: String) -> some View {
        if entries.count > 1 {
            HStack(spacing: 7) {
                Button { advance(from: id, offset: -1) } label: {
                    Image(systemName: "chevron.backward").accessibilityLabel("Previous recommendation")
                }
                .focused($focus, equals: .previous)
                if !reduceMotion && !voiceOver {
                    Button { paused.toggle() } label: {
                        Image(systemName: paused ? "play.fill" : "pause.fill")
                            .accessibilityLabel(paused ? "Resume automatic rotation" : "Pause automatic rotation")
                    }
                    .focused($focus, equals: .pause)
                }
                Button { advance(from: id, offset: 1) } label: {
                    Image(systemName: "chevron.forward").accessibilityLabel("Next recommendation")
                }
                .focused($focus, equals: .next)
            }
            .buttonStyle(.bordered)
            .tint(.white)
            .fixedSize()
        }
    }

    private func entry(after id: String, offset: Int) -> LibraryEntry? {
        guard entries.count > 1, let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        return entries[(index + offset + entries.count) % entries.count]
    }

    private func advance(from id: String, offset: Int) {
        let current = entries.contains { $0.id == requestedID } ? requestedID ?? id : id
        requestedID = entry(after: current, offset: offset)?.id
    }

    private func load(_ entry: LibraryEntry) async -> Slide {
        let original = catalog.artworkRequest(for: entry)
        let needsLogo = original.sources.allSatisfy { $0.item.artworkPaths(for: .titleLogo).isEmpty }
        let item = entry.title.item
        let hasBackdrop = original.sources.first?.item.backdrops.isEmpty == false
        async let listedBackdrop = hasBackdrop ? catalog.artwork(for: original, kind: .detailBackdrop) : nil
        let details = needsLogo || item.summary?.isEmpty != false || item.backdrops.isEmpty
            ? try? await catalog.details(for: entry.title) : nil
        let request = catalog.artworkRequest(for: entry, item: details)
        async let logo = catalog.titleLogo(for: request, resolveShowMetadata: false)
        let sameBackdrop = request.revision(for: .detailBackdrop) == original.revision(for: .detailBackdrop)
        let backdrop = hasBackdrop && sameBackdrop ? await listedBackdrop : await catalog.artwork(for: request, kind: .detailBackdrop)
        let faces = await RecommendationFaceAnalysis.shared.headBounds(in: backdrop)
        return await Slide(entry: entry, backdrop: backdrop, faces: faces, logo: logo, details: details)
    }
}

private actor RecommendationFaceAnalysis {
    static let shared = RecommendationFaceAnalysis()
    private let cache = NSMapTable<UIImage, NSValue>(keyOptions: [.weakMemory, .objectPointerPersonality],
                                                   valueOptions: .strongMemory)

    func headBounds(in image: UIImage?) -> CGRect? {
        guard !Task.isCancelled, let image, let pixels = image.cgImage else { return nil }
        if let cached = cache.object(forKey: image) {
            let rect = cached.cgRectValue
            return rect.isEmpty ? nil : rect
        }

        let request = VNDetectFaceRectanglesRequest()
        let observations: [VNFaceObservation]
        do {
            try VNImageRequestHandler(cgImage: pixels, options: [:]).perform([request])
            observations = request.results ?? []
        } catch {
            observations = []
        }
        let faces = observations.filter { $0.confidence >= 0.5 }.map(\.boundingBox)
        let largest = faces.map { $0.width * $0.height }.max() ?? 0
        let bounds = faces.filter { $0.width * $0.height >= largest * 0.18 }.reduce(CGRect.null) { combined, face in
            // Vision measures from the bottom. Add room above the face for hair and hats.
            let head = CGRect(x: face.minX - face.width * 0.18, y: 1 - face.maxY - face.height * 0.32,
                              width: face.width * 1.36, height: face.height * 1.44)
            return combined.union(head)
        }.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        cache.setObject(NSValue(cgRect: bounds.isEmpty ? .zero : bounds), forKey: image)
        return bounds.isEmpty ? nil : bounds
    }
}

struct RecommendationImageFraming {
    let frame: CGRect

    init(image: CGSize, viewport: CGSize, heroHeight: CGFloat, headerInset: CGFloat, faces: CGRect?) {
        let heroHeight = min(viewport.height, max(1, heroHeight))
        let top = min(headerInset * 0.5 + 8, heroHeight * 0.15)
        let safe = CGRect(x: viewport.width * 0.04, y: top, width: viewport.width * 0.92,
                          height: max(1, heroHeight * 0.93 - top))
        let cover = max(viewport.width / image.width, viewport.height / image.height)
        // Use the same starting crop for every image, including artwork without faces.
        // Extra-wide windows can extend the image without forcing an oversized close-up.
        let regularZoom = min(cover, heroHeight / (image.height * 0.54))
        let zoom: CGFloat
        if let faces {
            zoom = min(regularZoom, safe.width / (faces.width * image.width), safe.height / (faces.height * image.height))
        } else {
            zoom = regularZoom
        }
        let drawn = CGSize(width: image.width * zoom, height: image.height * zoom)
        let x: CGFloat
        let y: CGFloat
        if let faces {
            let targetX = viewport.width * (viewport.width > heroHeight * 1.6 ? 0.62 : 0.5)
            x = Self.offset(length: drawn.width, viewport: viewport.width, focus: targetX - faces.midX * drawn.width,
                            minimum: safe.minX - faces.minX * drawn.width, maximum: safe.maxX - faces.maxX * drawn.width)
            y = Self.offset(length: drawn.height, viewport: viewport.height, focus: safe.midY - faces.midY * drawn.height,
                            minimum: safe.minY - faces.minY * drawn.height, maximum: safe.maxY - faces.maxY * drawn.height)
        } else {
            let spareWidth = viewport.width - drawn.width
            x = spareWidth > 0 ? spareWidth * 0.78 : spareWidth / 2
            y = -max(0, drawn.height - viewport.height) * 0.4
        }
        frame = CGRect(origin: CGPoint(x: x, y: y), size: drawn)
    }

    private static func offset(length: CGFloat, viewport: CGFloat, focus: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        let difference = viewport - length
        let lower = max(min(0, difference), minimum)
        let upper = min(max(0, difference), maximum)
        if lower <= upper { return min(max(focus, lower), upper) }
        // Allow a blended edge when extending the crop would cut into the protected area.
        let filled = min(max(focus, min(0, difference)), max(0, difference))
        return min(max(filled, minimum), maximum)
    }
}

struct HomeRecommendationArtwork {
    let id: String
    let image: UIImage?
    let faces: CGRect?
    let bounds: Anchor<CGRect>
    let headerHeight: CGFloat
    let shelfSpacing: CGFloat
    let compact: Bool
}

struct HomeRecommendationArtworkLayout {
    var artwork: HomeRecommendationArtwork?
    var navigation: Anchor<CGRect>?
    var contentTop: Anchor<CGPoint>?
}

struct HomeRecommendationArtworkKey: PreferenceKey {
    static var defaultValue: HomeRecommendationArtworkLayout { .init() }

    static func reduce(value: inout HomeRecommendationArtworkLayout, nextValue: () -> HomeRecommendationArtworkLayout) {
        let next = nextValue()
        if let artwork = next.artwork { value.artwork = artwork }
        if let navigation = next.navigation { value.navigation = navigation }
        if let contentTop = next.contentTop { value.contentTop = contentTop }
    }
}

struct HomeRecommendationBackdrop: View {
    let artwork: HomeRecommendationArtwork
    let navigationHeight: CGFloat
    var navigationBounds: Anchor<CGRect>? = nil
    let contentTop: Anchor<CGPoint>?

    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented: ArtworkLayer?
    @State private var incoming: ArtworkLayer?
    @State private var transitionEnd: ContinuousClock.Instant?

    private struct ArtworkRevision: Equatable {
        let artworkID: String
        let imageID: ObjectIdentifier?
        let faces: CGRect?
    }

    private struct RasterGeometry: Equatable {
        let size: CGSize
        let topExtension: CGFloat
        let headerHeight: CGFloat
    }

    private struct ArtworkLayer {
        let revision: ArtworkRevision
        let image: UIImage
        var raster: UIImage?
    }

    private struct SurfaceUpdate: Equatable {
        let artwork: ArtworkRevision
        let raster: RasterGeometry?
        let reduceMotion: Bool
    }

    var body: some View {
        GeometryReader { geometry in
            backdrop(topSafeArea: geometry.safeAreaInsets.top)
                .ignoresSafeArea(.container, edges: [.top, .horizontal])
        }
    }

    private func backdrop(topSafeArea: CGFloat) -> some View {
        GeometryReader { geometry in
            let bounds = geometry[artwork.bounds]
            let navigationBottom = navigationBounds.map { geometry[$0].maxY } ?? (navigationHeight + topSafeArea)
            let spaceBeforeHero = contentTop.map { max(0, bounds.minY - geometry[$0].y) } ?? 0
            let topExtension = navigationBottom + spaceBeforeHero
            let width = geometry.size.width
            let centerX = width / 2
            let size = CGSize(width: width, height: max(1, bounds.height + topExtension))

            ZStack(alignment: .topLeading) {
                if bounds.maxY > 0 && bounds.minY - topExtension < geometry.size.height {
                    surface(size: size, topExtension: topExtension)
                        .position(x: centerX, y: bounds.minY - topExtension + size.height / 2)
                }
                if navigationBottom > 0 {
                    navigationScrim(width: width, centerX: centerX, navigationBottom: navigationBottom,
                                    scrollDistance: topExtension - bounds.minY,
                                    artworkBottom: bounds.maxY)
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func navigationScrim(width: CGFloat, centerX: CGFloat, navigationBottom: CGFloat, scrollDistance: CGFloat,
                                 artworkBottom: CGFloat) -> some View {
        let light = theme == .light
        let scrimHeight = navigationBottom + (light ? 50 : 30)
        let progress = Self.navigationFade(scrollDistance: scrollDistance, navigationHeight: navigationHeight)
        return ZStack {
            LinearGradient(stops: [
                .init(color: theme.background.opacity(light ? 0.78 : 0.52), location: 0),
                .init(color: theme.background.opacity(light ? 0.70 : 0.34),
                      location: navigationBottom * 0.56 / scrimHeight),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
            .opacity(min(1, max(0, artworkBottom / navigationBottom)))

            LinearGradient(stops: [
                .init(color: theme.background, location: 0),
                .init(color: theme.background, location: navigationBottom / scrimHeight),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
            .opacity(progress)
        }
        .frame(width: width, height: scrimHeight)
        .position(x: centerX, y: scrimHeight / 2)
    }

    static func navigationFade(scrollDistance: CGFloat, navigationHeight: CGFloat) -> Double {
        #if os(tvOS)
        let fadeDistance = max(60, navigationHeight)
        #else
        let fadeDistance = max(132, 2.6 * navigationHeight)
        #endif
        let progress = Double(min(1, max(0, scrollDistance / fadeDistance)))
        return progress * progress * (3 - 2 * progress)
    }

    private func surface(size: CGSize, topExtension: CGFloat) -> some View {
        let revision = ArtworkRevision(artworkID: artwork.id, imageID: artwork.image.map(ObjectIdentifier.init),
                                       faces: artwork.faces)
        let raster = rasterGeometry(size: size, topExtension: topExtension)
        return artworkSurface(size: size, topExtension: topExtension)
            .task(id: SurfaceUpdate(artwork: revision, raster: raster, reduceMotion: reduceMotion)) {
                await presentArtwork(revision, image: artwork.image, raster: raster)
            }
    }

    private func rasterGeometry(size: CGSize, topExtension: CGFloat) -> RasterGeometry? {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if UIDevice.current.userInterfaceIdiom == .pad, size.width > 0 {
            return RasterGeometry(size: CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded())),
                                  topExtension: topExtension.rounded(), headerHeight: artwork.headerHeight.rounded())
        }
        #endif
        return nil
    }

    private func presentArtwork(_ revision: ArtworkRevision, image: UIImage?, raster: RasterGeometry?) async {
        guard let image else {
            // A loading placeholder leaves the last complete composition visible.
            return
        }
        if let transitionEnd, !reduceMotion {
            do { try await ContinuousClock().sleep(until: transitionEnd) }
            catch { return }
        }
        guard !Task.isCancelled else { return }
        if let incoming {
            presented = incoming
            self.incoming = nil
        }
        var next = ArtworkLayer(revision: revision, image: image)
        if let raster {
            let renderer = ImageRenderer(content: framedArtwork(next, size: raster.size,
                heroHeight: raster.headerHeight + raster.topExtension, topExtension: raster.topExtension))
            renderer.scale = min(2, 1920 / raster.size.width)
            next.raster = renderer.uiImage
        }
        if reduceMotion || presented?.revision == revision {
            presented = next
            incoming = nil
            transitionEnd = nil
            return
        }
        // Keep the old composition opaque underneath the incoming one.
        let duration = 0.65
        transitionEnd = ContinuousClock.now + .seconds(duration)
        withAnimation(.easeInOut(duration: duration), completionCriteria: .removed) {
            incoming = next
        } completion: {
            guard let incoming, incoming.revision == revision else { return }
            presented = incoming
            self.incoming = nil
            transitionEnd = nil
        }
    }

    private func artworkSurface(size: CGSize, topExtension: CGFloat) -> some View {
        let headerEnd = min(1, (artwork.headerHeight + topExtension) / size.height)
        let shelfStart = min(1, headerEnd + artwork.shelfSpacing / size.height)
        #if os(tvOS)
        let fadeEnd = shelfStart + (1 - shelfStart) * (theme == .light ? 0.48 : 0.62)
        #else
        let fadeEnd = theme == .light ? shelfStart + (1 - shelfStart) * 0.78 : 1
        #endif
        let fade: [Gradient.Stop] = [.init(color: .black, location: 0)]
            + Self.easedStops(from: headerEnd * 0.73, to: fadeEnd, opacity: 1, endOpacity: 0)
        let shadeStart = headerEnd * 0.38
        let shading = Array(Self.easedStops(from: 0, to: shadeStart, opacity: 0.37, endOpacity: 0.10).dropLast())
            + Self.easedStops(from: shadeStart, to: fadeEnd, opacity: 0.10, endOpacity: artwork.compact ? 0.81 : 0.67)
        return ZStack {
            LinearGradient(colors: [Color(hex: 0x271B45), Color(hex: 0x100E18)],
                           startPoint: .topTrailing, endPoint: .bottomLeading)
            ZStack {
                if let presented {
                    renderArtwork(presented, size: size, topExtension: topExtension)
                }
                if let incoming {
                    renderArtwork(incoming, size: size, topExtension: topExtension)
                        .transition(.opacity)
                        .zIndex(1)
                }
            }
            .zIndex(1)
            LinearGradient(stops: shading, startPoint: .top, endPoint: .bottom)
            .zIndex(2)
            if !artwork.compact {
                LinearGradient(colors: [.black.opacity(0.64), .black.opacity(0.20), .clear],
                               startPoint: .leading, endPoint: .trailing)
                .zIndex(3)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .mask {
            LinearGradient(stops: fade, startPoint: .top, endPoint: .bottom)
        }
    }

    @ViewBuilder private func renderArtwork(_ layer: ArtworkLayer, size: CGSize, topExtension: CGFloat) -> some View {
        if let raster = layer.raster {
            Image(uiImage: raster).resizable().frame(width: size.width, height: size.height)
        } else {
            framedArtwork(layer, size: size, heroHeight: artwork.headerHeight + topExtension, topExtension: topExtension)
        }
    }

    private func framedArtwork(_ layer: ArtworkLayer, size: CGSize, heroHeight: CGFloat, topExtension: CGFloat) -> some View {
        let image = layer.image
        let frame = RecommendationImageFraming(image: image.size, viewport: size, heroHeight: heroHeight,
                                               headerInset: topExtension, faces: layer.revision.faces).frame
        return ZStack(alignment: .topLeading) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height, alignment: .top)
                .clipped()
                .blur(radius: min(46, max(24, size.width * 0.032)))
                .saturation(0.78)
                .opacity(0.62)
            Image(uiImage: image)
                .resizable()
                .frame(width: frame.width, height: frame.height)
                .mask {
                    LinearGradient(stops: [
                        .init(color: frame.minX > 0 ? .clear : .black.opacity(0.78), location: 0),
                        .init(color: .black, location: 0.19),
                        .init(color: .black, location: 0.81),
                        .init(color: frame.maxX < size.width ? .clear : .black.opacity(0.78), location: 1)
                    ], startPoint: .leading, endPoint: .trailing)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: frame.minY > 0 ? .clear : .black, location: 0),
                            .init(color: .black, location: 0.14),
                            .init(color: .black, location: 0.75),
                            .init(color: frame.maxY < size.height ? .clear : .black, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
                }
                .position(x: frame.midX, y: frame.midY)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .background(Color(hex: 0x15101F))
    }

    private static func easedStops(from start: CGFloat, to end: CGFloat, opacity: Double,
                                   endOpacity: Double) -> [Gradient.Stop] {
        // Ease through the hero and shelf boundary instead of placing a stop on it.
        (0...12).map { step in
            let progress = Double(step) / 12
            let eased = progress * progress * (3 - 2 * progress)
            return .init(color: .black.opacity(opacity + (endOpacity - opacity) * eased),
                         location: start + (end - start) * progress)
        }
    }
}

struct HomeSectionIcon: View {
    let symbol: String
    let highlight: UInt32
    let shadow: UInt32
    @ScaledMetric(relativeTo: .title3) private var size: CGFloat = 30

    init(symbol: String, highlight: UInt32, shadow: UInt32) {
        self.symbol = symbol
        self.highlight = highlight
        self.shadow = shadow
    }

    var body: some View {
        let plate = RoundedRectangle(cornerRadius: size * 0.29)
        Image(systemName: symbol)
            .font(.system(size: size * 0.49, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background {
                plate.fill(LinearGradient(colors: [Color(hex: highlight), Color(hex: shadow)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay { plate.strokeBorder(.white.opacity(0.24)) }
            .accessibilityHidden(true)
    }

    static let resume = Self(symbol: "play.circle.fill", highlight: 0xA45DDB, shadow: 0x6327A1)
    static let movies = Self(symbol: "film.fill", highlight: 0xCF6047, shadow: 0x952B46)
    static let television = Self(symbol: "tv", highlight: 0x168AA9, shadow: 0x24509C)
    static let collections = Self(symbol: "square.stack.fill", highlight: 0x328C71, shadow: 0x156457)
    static let pins = Self(symbol: "pin.fill", highlight: 0xC3862B, shadow: 0x975016)
    static let movieDownloads = Self(symbol: "arrow.down.to.line", highlight: 0xBF5766, shadow: 0x8A304C)
    static let televisionDownloads = Self(symbol: "arrow.down.to.line", highlight: 0x378CB6, shadow: 0x294E8D)
    static let ultraHD = Self(symbol: "4k.tv.fill", highlight: 0xAE7830, shadow: 0x805020)

    static func library(_ library: LibraryDestination) -> Self {
        let words = library.name.lowercased().split { !$0.isLetter && !$0.isNumber }
        if words.contains("4k") || words.contains("uhd") { return .ultraHD }
        return library.kind == "show" ? .television : .movies
    }
}

struct HomeSectionHeading: View {
    let title: String
    let icon: HomeSectionIcon
    var identifier = ""

    var body: some View {
        HStack(spacing: 9) {
            icon
            Text(title)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(identifier)
        }
    }
}

enum SeasonalHomeTheme: Hashable {
    case seasonal, spring, summer, autumn, winter
    case christmas, halloween, awards, valentine, thanksgiving, newYear, lunarNewYear, easter
    case hanukkah, pride, diwali

    static func resolve(hubNames: [String], date: Date = .now) -> Self {
        let themes = Set(hubNames.compactMap(match))
        if themes.count == 1, let theme = themes.first { return theme }
        if themes.count > 1 { return .seasonal }

        // Give generic hub names a seasonal palette based on the month.
        switch Calendar(identifier: .gregorian).component(.month, from: date) {
        case 3...5: return .spring
        case 6...8: return .summer
        case 9...11: return .autumn
        default: return .winter
        }
    }

    private static func match(_ name: String) -> Self? {
        let words = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
        let phrase = words.joined(separator: " ")
        switch true {
        case words.contains("halloween"), words.contains("spooky"), phrase.contains("the upside down"),
             phrase.contains("fright night"), phrase.contains("trick or treat"): return .halloween
        case words.contains("hanukkah"), words.contains("chanukah"): return .hanukkah
        case phrase.contains("lunar new year"), phrase.contains("chinese new year"): return .lunarNewYear
        case words.contains("christmas"), words.contains("xmas"), phrase == "tis the season": return .christmas
        case words.contains("oscars"), words.contains("bafta"), words.contains("nominees"),
             phrase.contains("best picture"), phrase.contains("academy award"), phrase.contains("awards season"): return .awards
        case words.contains("valentine"), words.contains("valentines"), phrase.contains("love is in the air"): return .valentine
        case words.contains("thanksgiving"): return .thanksgiving
        case phrase.contains("new year"), words.contains("newyear"): return .newYear
        case words.contains("easter"): return .easter
        case words.contains("pride"), words.contains("lgbtq"), words.contains("lgbtqia"): return .pride
        case words.contains("diwali"), words.contains("deepavali"): return .diwali
        case words.contains("spring"): return .spring
        case words.contains("summer"): return .summer
        case words.contains("autumn"), words.contains("fall"): return .autumn
        case words.contains("winter"): return .winter
        default: return nil
        }
    }

    var icon: HomeSectionIcon {
        switch self {
        case .seasonal: .init(symbol: "calendar", highlight: 0x8D68C6, shadow: 0x613E97)
        case .spring: .init(symbol: "camera.macro", highlight: 0x478F60, shadow: 0x23714F)
        case .summer: .init(symbol: "sun.max.fill", highlight: 0xBF8C24, shadow: 0xA2550F)
        case .autumn: .init(symbol: "leaf.fill", highlight: 0xBF663A, shadow: 0x9A3F2F)
        case .winter: .init(symbol: "snowflake", highlight: 0x458DBF, shadow: 0x355BA5)
        case .christmas: .init(symbol: "gift.fill", highlight: 0x3D9864, shadow: 0x146045)
        case .halloween: .init(symbol: "moon.stars.fill", highlight: 0xC66A29, shadow: 0x96394D)
        case .awards: .init(symbol: "trophy.fill", highlight: 0xBB8B32, shadow: 0x80521B)
        case .valentine: .init(symbol: "heart.fill", highlight: 0xDD568C, shadow: 0xA82C64)
        case .thanksgiving: .init(symbol: "fork.knife", highlight: 0xB46F37, shadow: 0x864629)
        case .newYear: .init(symbol: "party.popper.fill", highlight: 0x8170E8, shadow: 0x4E3BA9)
        case .lunarNewYear: .init(symbol: "sparkle", highlight: 0xDB5341, shadow: 0x942739)
        case .easter: .init(symbol: "hare.fill", highlight: 0x8B75C8, shadow: 0x63519B)
        case .hanukkah: .init(symbol: "flame.fill", highlight: 0x4A86CB, shadow: 0x35499B)
        case .pride: .init(symbol: "rainbow", highlight: 0xBC5798, shadow: 0x5B46A5)
        case .diwali: .init(symbol: "flame.fill", highlight: 0xC17933, shadow: 0x9F3652)
        }
    }
}

enum HomeDashboardSection: Identifiable {
    case seasonalMovies(String)
    case recentCollections
    case recentLibrary(LibraryDestination)
    case pinnedLibraries

    var id: String {
        switch self {
        case .seasonalMovies: "seasonal-movies"
        case .recentCollections: "recent-collections"
        case .recentLibrary(let library): "recent-library/\(library.id)"
        case .pinnedLibraries: "pinned-libraries"
        }
    }

    var title: String {
        switch self {
        case .seasonalMovies(let title): title
        case .recentCollections: "Recently Added · Collections"
        case .recentLibrary(let library): "Recently Added · \(library.name)"
        case .pinnedLibraries: "Pinned Libraries"
        }
    }
}

struct HomeLayoutControls: View {
    let sections: [HomeDashboardSection]
    let hasCustomOrder: Bool
    let move: (String, Int) -> Void
    let reset: () -> Void
    @Environment(\.riftTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Continue Watching stays above the rows you can reorder.").foregroundStyle(theme.secondary)
            ForEach(sections) { section in
                HStack(spacing: 8) {
                    Text(section.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("rift-home-layout-row-\(section.id)")
                    moveButton(section, offset: -1)
                        .disabled(section.id == sections.first?.id)
                    moveButton(section, offset: 1)
                        .disabled(section.id == sections.last?.id)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.surface, in: .rect(cornerRadius: 12))
            }
            Button("Reset to Default", systemImage: "arrow.counterclockwise", action: reset)
                .disabled(!hasCustomOrder)
                .accessibilityIdentifier("rift-home-layout-reset")
        }
    }

    private func moveButton(_ section: HomeDashboardSection, offset: Int) -> some View {
        let up = offset < 0
        let direction = up ? "up" : "down"
        return Button {
            move(section.id, offset)
        } label: {
            Image(systemName: up ? "chevron.up" : "chevron.down")
                .frame(minWidth: 31, minHeight: 31)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Move \(section.title) \(direction)")
        .accessibilityIdentifier("rift-home-layout-\(direction)-\(section.id)")
    }
}

struct DashboardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct DashboardNavigationLabelStyle: LabelStyle {
    let iconsOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
            if !iconsOnly { configuration.title }
        }
        .fixedSize()
    }
}

struct SettingsCogAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct SettingsBackButton: View {
    let action: () -> Void
    @Environment(\.riftTheme) private var theme

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.backward")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 32, height: 32)
                .background(theme.surface, in: .circle)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        #if os(tvOS)
        .buttonStyle(MediaGridButtonStyle())
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityLabel("Back")
        .accessibilityIdentifier("rift-settings-back")
    }
}

#if os(tvOS)
struct CloseSettingsAction {
    let perform: () -> Void
}

extension EnvironmentValues {
    @Entry var closeSettings: CloseSettingsAction? = nil
}

struct SettingsCloseButton: View {
    @Environment(\.closeSettings) private var closeSettings
    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .callout) private var labelSize = 24.0

    var body: some View {
        if let closeSettings {
            Button(action: closeSettings.perform) {
                HStack(spacing: 9) {
                    Image(systemName: "xmark")
                        .font(.system(size: labelSize * 0.75, weight: .semibold))
                    Text("Close")
                        .font(.system(size: labelSize, weight: .semibold))
                }
                    .foregroundStyle(focused ? theme.background : theme.accent)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 52)
                    .fixedSize()
                    .background(focused ? theme.accent : theme.accent.opacity(0.16), in: .capsule)
                    .overlay {
                        Capsule()
                            .strokeBorder(theme.accent.opacity(0.24))
                            .allowsHitTesting(false)
                    }
                    .contentShape(.capsule)
            }
            .buttonStyle(DashboardButtonStyle())
            .focused($focused)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
            .accessibilityLabel("Close Settings")
            .accessibilityIdentifier("rift-close-settings")
        }
    }
}
#endif

struct SettingsPageHeader: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(tvOS)
    @Environment(\.closeSettings) private var closeSettings
    #endif
    let title: String
    var back: (() -> Void)? = nil

    private var titleFont: Font {
        #if os(tvOS)
        closeSettings == nil ? .largeTitle.bold() : .title2.bold()
        #else
        back != nil && horizontalSizeClass == .compact ? .title.bold() : .largeTitle.bold()
        #endif
    }

    var body: some View {
        HStack(spacing: 8) {
            if let back { SettingsBackButton(action: back) }
            Text(title)
                .font(titleFont)
                .accessibilityAddTraits(.isHeader)
            #if os(tvOS)
            if closeSettings != nil {
                Spacer(minLength: 12)
                SettingsCloseButton()
            }
            #endif
        }
        #if os(tvOS)
        .focusSection()
        #elseif os(iOS)
        .padding(.trailing, back == nil ? 0 : 32)
        #endif
    }
}

#if !os(tvOS)
struct PanelCloseButton: View {
    let accessibilityLabel: String
    let identifier: String
    let close: () -> Void
    @Environment(\.riftTheme) private var theme

    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.secondary)
                .frame(width: 32, height: 32)
                .background(theme.surface, in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(identifier)
    }
}
#endif

struct SettingsPanel<Content: View>: View {
    let anchor: Anchor<CGRect>?
    let isPresented: Bool
    var navigationHeight: CGFloat = 0
    var sidebarWidth: CGFloat = 0
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.riftTheme) private var theme

    var body: some View {
        GeometryReader { geometry in
            if let anchor {
                let cog = geometry[anchor]
                #if os(tvOS)
                let margin: CGFloat = 28
                let maximumSize = CGSize(width: 760, height: 900)
                #else
                let margin: CGFloat = 16
                let maximumSize = CGSize(width: 540, height: 650)
                #endif
                let leftLimit = margin + (layoutDirection == .leftToRight ? sidebarWidth : 0)
                let rightLimit = geometry.size.width - margin - (layoutDirection == .rightToLeft ? sidebarWidth : 0)
                let width = max(1, min(maximumSize.width, rightLimit - leftLimit))
                let top = max(navigationHeight, cog.maxY + 12)
                let height = max(1, min(maximumSize.height, geometry.size.height - top - margin))
                let left = min(max(leftLimit, cog.midX - width + 32), rightLimit - width)
                let origin = UnitPoint(x: (cog.midX - left) / width, y: 0)
                let transition: AnyTransition = reduceMotion ? .opacity :
                    .scale(scale: 0.08, anchor: origin)
                    .combined(with: .offset(x: 0, y: cog.midY - top))
                    .combined(with: .opacity)

                ZStack(alignment: .topLeading) {
                    if isPresented {
                        let scrim = SettingsScrim(cog: navigationHeight == 0 ? cog : nil)
                        scrim
                            .fill(.black.opacity(0.23), style: FillStyle(eoFill: true))
                            #if os(tvOS)
                            .allowsHitTesting(false)
                            #else
                            .contentShape(scrim, eoFill: true)
                            .onTapGesture(perform: close)
                            #endif
                            .padding(.top, navigationHeight)
                            #if os(tvOS)
                            .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
                            #endif
                            .accessibilityHidden(true)
                            .transition(.opacity)
                    }
                    // Keep the panel's window position outside the transition's scale transform.
                    ZStack {
                        if isPresented {
                            panel
                                .frame(width: width, height: height)
                                .transition(transition)
                        }
                    }
                    .frame(width: width, height: height)
                    .position(x: left + width / 2, y: top + height / 2)
                    .allowsHitTesting(isPresented)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.3), value: isPresented)
            }
        }
    }

    private var panel: some View {
        ZStack(alignment: .topTrailing) {
            content()
                .background(theme.background)
                #if os(tvOS)
                .environment(\.closeSettings, CloseSettingsAction(perform: close))
                #endif
            #if !os(tvOS)
            // Keep the control above the hosted navigation pages in the panel.
            PanelCloseButton(accessibilityLabel: "Close Settings", identifier: "rift-close-settings", close: close)
                .padding(8)
                .zIndex(1)
            #endif
        }
        .clipShape(.rect(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(theme.accent.opacity(0.25))
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.36), radius: 22, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private struct SettingsScrim: Shape {
        let cog: CGRect?

        func path(in rect: CGRect) -> Path {
            var path = Path(rect)
            if let cog {
                path.addPath(Path(ellipseIn: cog).intersection(Path(rect)))
            }
            return path
        }
    }
}

struct DashboardBackdrop: View {
    let entry: LibraryEntry?
    let catalog: RiftCatalog
    var artworkBlur: CGFloat = 0
    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artwork: Artwork?

    private struct Artwork {
        let revision: [[String]]
        let image: UIImage
    }

    var body: some View {
        let request = entry.map { catalog.artworkRequest(for: $0) }
        let revision = request?.revision(for: .backdrop)
        GeometryReader { geometry in
            let height = geometry.size.height
            let artHeight = height * 0.76
            ZStack(alignment: .top) {
                if let artwork {
                    Image(uiImage: artwork.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: artHeight, alignment: .top)
                        .blur(radius: artworkBlur)
                        .clipped()
                        .overlay {
                            LinearGradient(stops: [
                                .init(color: theme.background, location: 0),
                                .init(color: theme.background.opacity(0.92), location: 0.18),
                                .init(color: theme.background.opacity(0.73), location: 0.37),
                                .init(color: theme.background.opacity(theme == .light ? 0.82 : 0.38), location: 0.82)
                            ], startPoint: .leading, endPoint: .trailing)
                        }
                        .mask {
                            LinearGradient(stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: 0.55),
                                .init(color: .clear, location: 1)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                        .id(artwork.revision)
                        .transition(.opacity)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: revision) {
            var nextArtwork: Artwork?
            if let request, let revision {
                do { try await Task.sleep(for: .milliseconds(120)) }
                catch { return }
                if let image = await catalog.artwork(for: request, kind: .backdrop) {
                    nextArtwork = Artwork(revision: revision, image: image)
                }
            }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { artwork = nextArtwork }
        }
    }
}

enum RiftBackgroundColour: String, CaseIterable, Identifiable {
    case matchTheme = "Match Theme"
    case violet = "Violet"
    case blue = "Blue"
    case teal = "Teal"
    case amber = "Amber"
    case rose = "Rose"

    static let storageKey = "riftBackgroundColour"

    var id: Self { self }

    func tint(for theme: RiftTheme) -> Color {
        switch self {
        case .matchTheme: theme.accent
        case .violet: .purple
        case .blue: .blue
        case .teal: .teal
        case .amber: .orange
        case .rose: .pink
        }
    }
}

struct RiftWaveBackdrop: View {
    @Environment(\.riftTheme) private var theme
    @AppStorage(RiftBackgroundColour.storageKey) private var backgroundColour = RiftBackgroundColour.matchTheme

    var body: some View {
        let tint = backgroundColour.tint(for: theme)
        let wave = backgroundColour == .matchTheme ? theme.mark : AnyShapeStyle(tint)
        GeometryReader { geometry in
            let size = geometry.size
            let artworkHeight = size.height * 0.82
            ZStack(alignment: .top) {
                theme.background
                if backgroundColour != .matchTheme {
                    tint.opacity(theme == .light ? 0.07 : 0.13)
                }
                RadialGradient(
                    colors: [tint.opacity(theme == .light ? 0.12 : 0.18), .clear],
                    center: .topTrailing,
                    startRadius: 0,
                    endRadius: max(size.width, size.height) * 0.84
                )
                Rectangle()
                    .fill(wave)
                    .opacity(theme == .light ? 0.42 : 0.66)
                    .frame(width: size.width, height: artworkHeight)
                    .mask {
                        Image("DashboardBackground")
                            .resizable()
                            .scaledToFill()
                            .frame(width: size.width, height: artworkHeight, alignment: .trailing)
                            .clipped()
                            .luminanceToAlpha()
                    }
                    .mask {
                        LinearGradient(
                            stops: [.init(color: .black, location: 0.25), .init(color: .clear, location: 1)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: artworkHeight)
                        .frame(maxHeight: .infinity, alignment: .top)
                    }
            }
            .frame(width: size.width, height: size.height)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
struct DuoBookRecommendations: View {
    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedID: String?

    let entries: [LibraryEntry]
    let loading: Bool
    let catalog: RiftCatalog
    let height: CGFloat

    var body: some View {
        let entry = entries.first { $0.id == selectedID } ?? entries.first
        let rotation = reduceMotion || voiceOver || scenePhase != .active ? [] : entries.map(\.id)
        let contentHeight = max(0, height - 24)
        VStack(alignment: .leading, spacing: 8) {
            Text("Picked for You")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            if let item = entry?.title.item {
                Text(item.title)
                    .font(.largeTitle.bold())
                    .lineLimit(2)
                if let summary = item.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.callout)
                        .lineLimit(3)
                        .foregroundStyle(.white.opacity(0.88))
                }
            } else {
                Text(loading ? "Finding recommendations…" : "No recommendations yet")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondary)
            }
        }
        .foregroundStyle(entry == nil ? Color.primary : .white)
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: contentHeight)
        .background {
            if let entry {
                MediaBackdrop(color: .black, catalog: catalog, entry: entry, sharpHeight: contentHeight)
                    .id(entry.id)
                    .background(.black)
            } else {
                RiftWaveBackdrop()
            }
        }
        .clipShape(.rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(theme.secondary.opacity(0.24)) }
        .padding(.horizontal, 16)
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("rift-duo-picked-for-you")
        .task(id: rotation) {
            guard rotation.count > 1 else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(12)) }
                catch { return }
                guard !Task.isCancelled else { return }
                let index = rotation.firstIndex { $0 == selectedID } ?? 0
                selectedID = rotation[(index + 1) % rotation.count]
            }
        }
    }
}
#endif

struct DashboardHorizontalScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.horizontal) {
            content()
                #if targetEnvironment(macCatalyst)
                .dashboardMouseDrag(.horizontal)
                #endif
        }
        .scrollIndicators(.never, axes: .horizontal)
    }
}

#if targetEnvironment(macCatalyst)
extension View {
    func dashboardMouseDrag(_ axis: Axis, enabled: Bool = true, onDragChanged: ((Bool) -> Void)? = nil) -> some View {
        background {
            if enabled {
                DashboardMouseDrag(axis: axis, onDragChanged: onDragChanged)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct DashboardMouseDrag: UIViewRepresentable {
    let axis: Axis
    let onDragChanged: ((Bool) -> Void)?

    func makeUIView(context: Context) -> ScrollAttachment {
        ScrollAttachment(axis: axis, onDragChanged: onDragChanged)
    }

    func updateUIView(_ view: ScrollAttachment, context: Context) {
        view.onDragChanged = onDragChanged
    }

    static func dismantleUIView(_ view: ScrollAttachment, coordinator: ()) {
        view.detach()
    }

    final class ScrollAttachment: UIView, UIGestureRecognizerDelegate {
        private let axis: Axis
        var onDragChanged: ((Bool) -> Void)?
        private weak var scrollView: UIScrollView?
        private var startOffset = CGPoint.zero
        private lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
            pan.delegate = self
            pan.allowedTouchTypes = [UITouch.TouchType.direct, .indirectPointer].map { NSNumber(value: $0.rawValue) }
            pan.allowedScrollTypesMask = []
            return pan
        }()

        init(axis: Axis, onDragChanged: ((Bool) -> Void)?) {
            self.axis = axis
            self.onDragChanged = onDragChanged
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { return nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            attach()
        }

        private func attach() {
            var ancestor = window == nil ? nil : superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            let scroll = ancestor as? UIScrollView
            guard scrollView !== scroll else { return }
            detach()
            scrollView = scroll
            if axis == .horizontal { scroll?.showsHorizontalScrollIndicator = false }
            scroll?.addGestureRecognizer(pan)
            // Prefer the pointer drag when it applies. Touch and trackpad scrolling
            // still use the scroll view's recognizer.
            scroll?.panGestureRecognizer.require(toFail: pan)
        }

        func detach() {
            scrollView?.removeGestureRecognizer(pan)
            scrollView = nil
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let scroll = scrollView else { return false }
            let movement = pan.translation(in: scroll)
            let direction = movement == .zero ? pan.velocity(in: scroll) : movement
            let horizontal = abs(direction.x) >= abs(direction.y)
            guard horizontal == (axis == .horizontal) else { return false }
            let limits = scrollLimits(in: scroll)
            return limits.upperBound > limits.lowerBound
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view, current !== scrollView {
                if current is UITextField || current is UITextView || current is UISlider { return false }
                view = current.superview
            }
            return true
        }

        private func scrollLimits(in scroll: UIScrollView) -> ClosedRange<CGFloat> {
            let inset = scroll.adjustedContentInset
            if axis == .horizontal {
                let lower = -inset.left
                return lower...max(lower, scroll.contentSize.width - scroll.bounds.width + inset.right)
            }
            let lower = -inset.top
            return lower...max(lower, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
        }

        @objc private func drag(_ recognizer: UIPanGestureRecognizer) {
            guard let scroll = scrollView else { return }
            switch recognizer.state {
            case .began:
                startOffset = scroll.contentOffset
                onDragChanged?(true)
            case .changed, .ended:
                break
            case .cancelled, .failed:
                onDragChanged?(false)
                return
            default:
                return
            }
            let translation = recognizer.translation(in: scroll)
            let limits = scrollLimits(in: scroll)
            var offset = scroll.contentOffset
            if axis == .horizontal {
                offset.x = min(limits.upperBound, max(limits.lowerBound, startOffset.x - translation.x))
            } else {
                offset.y = min(limits.upperBound, max(limits.lowerBound, startOffset.y - translation.y))
            }
            scroll.setContentOffset(offset, animated: false)
            if recognizer.state == .ended { onDragChanged?(false) }
        }
    }
}
#endif

struct DashboardPosterShelf<Content: View>: View {
    enum LoadingCard {
        case poster, continueWatching
    }

    let compact: Bool
    var itemIDs: [String] = []
    var loadingCard: LoadingCard?
    @ViewBuilder let content: (CGFloat) -> Content
    @Environment(\.duoMediaScrollInsets) private var duoMediaScrollInsets
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let width = MediaTileLayout.posterWidth(compact: compact)
        #if os(tvOS)
        let gap: CGFloat = 22
        let padding: CGFloat = 14
        #elseif targetEnvironment(macCatalyst)
        let gap: CGFloat = 16
        let padding: CGFloat = 9
        #else
        let gap: CGFloat = compact ? 12 : 16
        let padding: CGFloat = 5
        #endif
        return DashboardHorizontalScroll {
            LazyHStack(alignment: .top, spacing: gap) {
                if let loadingCard {
                    ForEach(0..<6) { _ in
                        loadingSlot(loadingCard, width: width)
                    }
                } else {
                    content(width)
                }
            }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: itemIDs)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: loadingCard != nil)
                .padding(.vertical, padding)
                .padding(.leading, duoMediaScrollInsets.leading)
                .padding(.trailing, duoMediaScrollInsets.trailing)
                #if os(tvOS) || targetEnvironment(macCatalyst)
                .padding(.horizontal, 9)
                #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func loadingSlot(_ card: LoadingCard, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
            PosterLoadingGlow()
                .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
            MediaTileCaption(name: " ").hidden()
            if card == .continueWatching {
                ProgressView(value: 0).hidden()
                Text(" ").font(.caption).hidden()
            }
        }
        .frame(width: width)
        .accessibilityHidden(true)
        .transition(.opacity)
    }
}

struct PosterLoadingGlow: View {
    @Environment(\.riftTheme) private var theme

    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(theme.surface.gradient)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .fill(RadialGradient(colors: [theme.accent.opacity(0.29), .clear],
                                         center: .topLeading, startRadius: 0, endRadius: 200))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(theme.accent.opacity(0.25))
            }
            .accessibilityHidden(true)
    }
}

struct MediaCopyCard<Content: View>: View {
    let entry: LibraryEntry
    let catalog: RiftCatalog
    let shelfID: String?
    @ViewBuilder let content: (LibraryEntry) -> Content

    @State private var checked: Lookup?
    @State private var copies: [MediaTitle] = []
    @State private var visible = false

    private struct Lookup: Equatable {
        let entryIDs: [String]
        let sources: [String]
    }

    var body: some View {
        let sources = catalog.missingLibrarySources(for: entry)
        let lookup = Lookup(entryIDs: entry.sources.map(\.id), sources: sources.map {
            "\($0.id)@\($0.base)#\(catalog.refreshRevision[$0.provider, default: 0])"
        })
        let retained = copies.filter { copy in
            sources.contains { $0.id == copy.library.id && $0.hasSameConnection(as: copy.library) }
        }
        content(entry.addingCopies(retained))
            .onScrollVisibilityChange(threshold: 0.3) { visible = $0 }
            .task(id: visible ? lookup : nil) {
                guard visible, checked != lookup, !sources.isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(180)) }
                catch { return }
                copies = retained
                checked = lookup
                await catalog.resolveShelfCopies(of: entry, sources: sources, shelfID: shelfID, retaining: retained) { copies = $0 }
                // A disappearing card can be checked again when it comes back into view.
                if Task.isCancelled, checked == lookup { checked = nil }
            }
    }
}

struct DashboardPoster: View {
    let entry: LibraryEntry
    let catalog: RiftCatalog
    let width: CGFloat
    let focused: Bool
    @Environment(\.riftTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
            MediaPoster(entry: entry, catalog: catalog, glowsWhileLoading: true)
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(theme.accent, lineWidth: focused ? 4 : 0)
                        .allowsHitTesting(false)
                }
            MediaTileCaption(name: entry.title.displayName)
        }
        .frame(width: width)
        .scaleEffect(focused ? 1.055 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
    }
}
