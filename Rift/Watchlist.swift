import SwiftUI

struct WatchlistItem: Codable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let query: String
    let year: Int?
    let isDemo: Bool
    let identity: LinkedLibraryMatcher.Identity
    var sources: [WatchBookmark.Source]

    init(_ entry: LibraryEntry) {
        let title = entry.title
        id = UUID()
        name = title.displayName
        query = title.item.type == "episode" ? title.item.series ?? "" : title.item.title
        year = title.item.type == "episode" ? nil : title.item.year
        isDemo = title.library.isDemo
        identity = entry.sources.map { LinkedLibraryMatcher.Identity($0.item, scopeEpisodesBySeries: true) }
            .max { $0.metadataCount < $1.metadataCount } ??
            LinkedLibraryMatcher.Identity(title.item, scopeEpisodesBySeries: true)
        sources = entry.sources.map(WatchBookmark.Source.init)
    }

    var libraryKind: String { identity.type == "movie" ? "movie" : "show" }

    func matches(_ title: MediaTitle) -> Bool {
        guard title.library.isDemo == isDemo, title.item.type == identity.type else { return false }
        return sources.contains(WatchBookmark.Source(title)) ||
            identity.matches(.init(title.item, scopeEpisodesBySeries: true))
    }

    static func supports(_ entry: LibraryEntry) -> Bool {
        ["movie", "show", "episode"].contains(entry.title.item.type)
    }
}

@MainActor @Observable
final class RiftWatchlist {
    private static let storageKey = "riftWatchlist.v1"
    private let defaults: UserDefaults
    private(set) var items: [WatchlistItem]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = RiftDiagnostics.shared.decodeSaved([WatchlistItem].self,
            from: defaults.data(forKey: Self.storageKey), operation: .loadWatchlist) ?? []
    }

    func savedItem(for entry: LibraryEntry) -> WatchlistItem? {
        let sources = Set(entry.sources.map(WatchBookmark.Source.init))
        if let known = items.first(where: { !sources.isDisjoint(with: $0.sources) }) { return known }
        let candidates = items.filter { item in entry.sources.contains(where: item.matches) }
        return candidates.count == 1 ? candidates.first : nil
    }

    func save(_ entry: LibraryEntry) {
        guard WatchlistItem.supports(entry) else { return }
        if let existing = savedItem(for: entry) {
            remember(entry.sources, for: existing.id)
        } else {
            items.insert(WatchlistItem(entry), at: 0)
            persist()
        }
    }

    func remember(_ copies: [MediaTitle], for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var seen = Set(items[index].sources)
        let additions = copies.filter(items[index].matches).map(WatchBookmark.Source.init)
            .filter { seen.insert($0).inserted }
        guard !additions.isEmpty else { return }
        items[index].sources += additions
        persist()
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = RiftDiagnostics.shared.encodeSaved(items, operation: .saveWatchlist) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

struct WatchlistButton: View {
    let entry: LibraryEntry
    let watchlist: RiftWatchlist

    var body: some View {
        let saved = watchlist.savedItem(for: entry)
        Button(saved == nil ? "Save to Watchlist" : "Remove from Watchlist",
               systemImage: saved == nil ? "bookmark" : "bookmark.fill") {
            if let saved { watchlist.remove(saved.id) }
            else { watchlist.save(entry) }
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("rift-watchlist-toggle")
    }
}

struct WatchlistRow: View {
    let item: WatchlistItem
    let catalog: RiftCatalog
    let compact: Bool
    let select: (LibraryEntry, Bool) -> Void

    @Environment(\.riftTheme) private var theme
    @State private var copies: [MediaTitle] = []
    @State private var loading = true
    @State private var attempt = 0

    private var sourceNames: [String] {
        var seen = Set<String>()
        let ordered = catalog.playbackOrder(copies)
        let preferred = ordered.first?.library.serverID
        return ordered.compactMap { copy in
            let library = copy.library
            guard seen.insert(library.serverID).inserted else { return nil }
            return library.serverID == preferred ? "\(library.connectionName) (Preferred)" : library.connectionName
        }
    }

    private var entry: LibraryEntry? {
        let ordered = catalog.playbackOrder(copies)
        return ordered.first.map { LibraryEntry($0, alternates: Array(ordered.dropFirst())) }
    }

    var body: some View {
        let libraries = catalog.watchlistLibraries(for: item)
        let lookup = libraries.map { "\($0.id)@\($0.base)#\(catalog.refreshRevision[$0.provider, default: 0])" }
        HStack(spacing: 18) {
            Button {
                if let entry { select(entry, loading) }
            } label: {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
                        Group {
                            if let entry { MediaPoster(entry: entry, catalog: catalog) }
                            else {
                                RoundedRectangle(cornerRadius: 10).fill(theme.surface)
                                    .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
                                    .overlay { Image(systemName: "bookmark").foregroundStyle(theme.secondary) }
                            }
                        }
                        .accessibilityHidden(true)
                        MediaTileCaption(name: item.name)
                    }
                    .frame(width: MediaTileLayout.posterWidth(compact: compact))
                    VStack(alignment: .leading, spacing: 5) {
                        if let year = item.year {
                            Text(year.formatted(.number.grouping(.never))).font(.subheadline).foregroundStyle(theme.secondary)
                        }
                        if !sourceNames.isEmpty {
                            Text("Available on \(sourceNames.joined(separator: ", "))")
                                .font(.subheadline).foregroundStyle(theme.secondary)
                        } else if !loading {
                            Text("No copies available").font(.subheadline).foregroundStyle(theme.secondary)
                        }
                        if loading { ProgressView("Checking copies…").font(.subheadline) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            #if os(tvOS)
            .buttonStyle(.bordered)
            #else
            .buttonStyle(.plain)
            #endif
            .disabled(entry == nil || (loading && (item.identity.type == "show" ||
                entry?.title.library.serverID != catalog.defaultServerID)))
            .accessibilityIdentifier("rift-watchlist-title")
            .contextMenu {
                if let entry { WatchStatusButton(entry: entry, catalog: catalog) }
            }

            if !loading && copies.isEmpty && !libraries.isEmpty {
                Button("Retry", systemImage: "arrow.clockwise") { attempt += 1 }
                    .buttonStyle(.bordered)
                    .labelStyle(.iconOnly)
            }
            Button("Remove from Watchlist", systemImage: "bookmark.slash") { catalog.watchlist.remove(item.id) }
                .buttonStyle(.bordered)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("rift-watchlist-remove")
        }
        .task(id: lookup + [String(attempt)]) {
            loading = true
            copies = []
            await catalog.resolveWatchlist(item, in: libraries) { copies = $0 }
            if !Task.isCancelled { loading = false }
        }
    }

}
