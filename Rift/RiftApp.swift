import CoreImage.CIFilterBuiltins
import ImageIO
import SwiftUI
#if os(tvOS)
import TVServices
#elseif os(iOS)
import WidgetKit
#endif

@main
struct RiftApp: App {
    #if os(iOS) && !targetEnvironment(macCatalyst)
    @UIApplicationDelegateAdaptor(OfflineDownloadAppDelegate.self) private var downloadAppDelegate
    #endif
    @State private var catalog = RiftCatalog()
    @State private var launchAnimationPending = true

    init() {
        // Migrate and remove old diagnostic text at launch, even before Settings opens.
        _ = RiftDiagnostics.shared
        #if os(iOS)
        RiftSystemDiagnostics.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RiftHome(catalog: catalog, reset: reset, launchAnimationPending: $launchAnimationPending)
                .id(ObjectIdentifier(catalog))
                .task { await catalog.downloads.restore() }
                #if targetEnvironment(macCatalyst)
                .task(id: catalog.movieThemes.scheduleID(in: catalog.themeMovieLibraries)) {
                    await catalog.movieThemes.runAutomatically(using: catalog)
                }
                .task(id: catalog.themeMovieLibraries.map(\.id)) {
                    catalog.movieThemes.refreshAcceptedMovies(using: catalog)
                }
                #endif
                #if os(tvOS)
                .onOpenURL { url in
                    guard let id = RiftTopShelfStore.bookmarkID(for: url) else { return }
                    RiftResumeRouter.shared.resume(bookmarkID: id)
                }
                #elseif os(iOS)
                .onOpenURL { url in
                    guard let id = ContinueWatchingSnapshot.bookmarkID(for: url) else { return }
                    RiftResumeRouter.shared.resume(bookmarkID: id)
                }
                #endif
        }
    }

    private func reset() throws {
        guard let domain = Bundle.main.bundleIdentifier else { throw CocoaError(.featureUnsupported) }

        try catalog.downloads.clear()
        URLCache.shared.removeAllCachedResponses()
        let files = FileManager.default
        if var caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first {
            #if targetEnvironment(macCatalyst)
            // Scope the cleanup to Rift even when running outside its normal sandbox.
            if !caches.pathComponents.contains(domain) {
                caches.append(path: domain, directoryHint: .isDirectory)
            }
            #endif
            do {
                for entry in try files.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil) {
                    do { try files.removeItem(at: entry) }
                    catch CocoaError.fileNoSuchFile { }
                }
            } catch CocoaError.fileReadNoSuchFile { }
        }
        try PlexClient.removeCachedTrailers()
        try MediaServerAccountStore.removeAllSignIns()
        try MediaServerDiagnostics.shared.clear()
        try catalog.watchHistory.clearStorage()
        #if targetEnvironment(macCatalyst)
        try catalog.movieThemes.clear()
        #endif
        catalog.retire()
        #if os(tvOS)
        if let directory = RiftTopShelfStore.directory,
           (try? RiftTopShelfStore.write([], to: directory)) == true {
            TVTopShelfContentProvider.topShelfContentDidChange()
        }
        #elseif os(iOS)
        if (try? ContinueWatchingSnapshot.write([])) == true {
            WidgetCenter.shared.reloadTimelines(ofKind: ContinueWatchingSnapshot.kind)
        }
        #endif
        RiftDiagnostics.shared.clear()
        PlaybackLog.shared.clear()
        UserDefaults.standard.removePersistentDomain(forName: domain)
        catalog = RiftCatalog()
    }
}

enum RiftTheme: String, CaseIterable, Identifiable {
    case dark = "Dark"
    case light = "Light"
    case midnight = "Midnight"
    case amber = "Amber"
    case ocean = "Ocean"
    case rainbow = "Rainbow"

    var id: Self { self }
    var colorScheme: ColorScheme { self == .light ? .light : .dark }

    private var colors: (background: UInt32, surface: UInt32, accent: UInt32, action: UInt32, secondary: UInt32) {
        switch self {
        case .dark: (0x111018, 0x211C2C, 0xD1B5FF, 0x6943A9, 0xC3B9CE)
        case .light: (0xF7F5FA, 0xEDE8F4, 0x613AA2, 0x653BA3, 0x514761)
        case .midnight: (0x07101C, 0x14243B, 0xA8C9FF, 0x2E59A4, 0xB9C9E3)
        case .amber: (0x190F0A, 0x2D1D15, 0xFFCB84, 0x925119, 0xDFBEA7)
        case .ocean: (0x05171B, 0x142D33, 0x8FEDD9, 0x1A6B62, 0xACCEC9)
        case .rainbow: (0x171124, 0x2A1F3B, 0xFFD2F3, 0x8C3F83, 0xDED0EA)
        }
    }

    var background: Color { Color(hex: colors.background) }
    var surface: Color { Color(hex: colors.surface) }
    var accent: Color { Color(hex: colors.accent) }
    var primaryButton: Color { Color(hex: colors.action) }
    var secondary: Color { Color(hex: colors.secondary) }
    var mark: AnyShapeStyle {
        if self == .rainbow {
            return AnyShapeStyle(LinearGradient(
                colors: [Color(hex: 0xFFC092), Color(hex: 0xF8E99B), Color(hex: 0x9DF2D8),
                         Color(hex: 0xB4C9FF), Color(hex: 0xF9A9E2)],
                startPoint: .leading, endPoint: .trailing
            ))
        }
        return AnyShapeStyle(accent)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

private struct RiftThemeKey: EnvironmentKey {
    static let defaultValue = RiftTheme.dark
}

extension EnvironmentValues {
    var riftTheme: RiftTheme {
        get { self[RiftThemeKey.self] }
        set { self[RiftThemeKey.self] = newValue }
    }
}

actor ArtworkDecoder {
    static let shared = ArtworkDecoder()

    func decode(_ data: Data, maxPixelSize: Int) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
           let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) {
            return UIImage(cgImage: thumbnail)
        }
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }
}

@MainActor
@Observable
final class RiftCatalog {
    private let client: PlexClient
    private let jellyfin: JellyfinClient
    private let emby: EmbyClient
    private var retired = false
    let watchHistory = WatchHistory()
    #if targetEnvironment(macCatalyst)
    let movieThemes = MovieThemeScanner()

    var themeMovieLibraries: [MediaLibrary] {
        libraries.filter { $0.provider != .plex && $0.kind == "movie" && !$0.isDemo }
    }

    func moviesForThemeScan(libraryID: String, path: String? = nil) async throws -> [MovieThemePage.Movie] {
        guard let library = themeMovieLibraries.first(where: { $0.id == libraryID }) else {
            throw LibrarySourceError.unavailable
        }
        var movies: [MovieThemePage.Movie] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            try Task.checkCancellation()
            let page: MovieThemePage
            switch library {
            case .jellyfin(let source): page = try await jellyfin.themeMoviePage(in: source, offset: offset, path: path)
            case .emby(let source): page = try await emby.themeMoviePage(in: source, offset: offset, path: path)
            case .plex: throw LibrarySourceError.unavailable
            }
            guard isAvailable(library) else { throw LibrarySourceError.unavailable }
            let additions = page.items.filter { seen.insert($0.id).inserted }
            movies += additions
            offset += page.items.count
            if additions.isEmpty || !(page.total.map { offset < $0 } ?? (page.items.count >= 200)) { return movies }
        }
    }

    func refreshThemeMovie(libraryID: String, itemID: String) async throws {
        guard let library = themeMovieLibraries.first(where: { $0.id == libraryID }), isAvailable(library) else {
            throw LibrarySourceError.unavailable
        }
        do {
            switch library {
            case .jellyfin(let source): try await jellyfin.refreshThemeMovie(id: itemID, account: source.account)
            case .emby(let source): try await emby.refreshThemeMovie(id: itemID, account: source.account)
            case .plex: throw LibrarySourceError.unavailable
            }
        } catch JellyfinError.http(let status) where status == 401 || status == 403 {
            throw MovieThemeRefreshError.permission
        } catch EmbyError.http(let status) where status == 401 || status == 403 {
            throw MovieThemeRefreshError.permission
        }
    }
    #endif
    let personalFiles = PersonalFilesLibrary()
    let watchlist = RiftWatchlist()
    let libraryBrowseSettings = LibraryBrowseSettings()
    let downloads = OfflineDownloads.shared
    private var watchWriteTask: Task<Void, Never>?
    private var watchRetryAfter: [UUID: Date] = [:]
    private var playingWatchSources: [UUID: Set<WatchBookmark.Source>] = [:]
    private var watchScanOffsets: [WatchFeed: Int] = [:]
    private var watchReadSnapshot: [WatchBookmark.Source: WatchState] = [:]
    private var watchDetailsOffset = 0
    @ObservationIgnored private var watchShelfTitles: [WatchBookmark.Source: MediaTitle] = [:]
    private var plexContinueWatchingRanks: [WatchBookmark.Source: Int] = [:]
    private var unmatchedWatchLibraries: [UUID: [String: Date]] = [:]
    private(set) var plexLinked = PlexToken.load() != nil
    private(set) var plexConnectionRevision = 0
    private(set) var jellyfinAccount = MediaServerAccountStore.jellyfin.load()
    private(set) var embyAccount = MediaServerAccountStore.emby.load()
    private(set) var libraries: [MediaLibrary] = []
    private(set) var titles: [String: [MediaTitle]] = [:]
    private(set) var libraryErrors: [String: String] = [:]
    private(set) var collections: [JoinedCollection] = [] {
        didSet { collectionSnapshotRevision += 1 }
    }
    private(set) var collectionSnapshotRevision = 0
    private(set) var collectionFailures: Set<String> = []
    private(set) var loadingCollections = false
    private(set) var loadedCollections = false
    private(set) var seasonalMovies: [LibraryEntry] = []
    private(set) var seasonalHubNames: [String] = []
    static let seasonalShelfID = "plex-seasonal"
    private(set) var loadedWatchHistory = false
    private var collectionRequest = UUID()
    private var seasonalRequest = UUID()
    @ObservationIgnored private var collectionFeeds: [String: [MediaTitle]] = [:]
    @ObservationIgnored private var seasonalFeeds: [String: PlexClient.SeasonalFeed] = [:]
    @ObservationIgnored private var recentRequests: [String: UUID] = [:]
    @ObservationIgnored private var recommendationRefreshes: [String: Task<Void, Never>] = [:]
    private let homeDiskCache = HomeDiskCache.shared
    struct JoinedShelf {
        let request = UUID()
        var entries: [LibraryEntry] = []
        var loading = true
    }

    private(set) var joinedShelves: [String: JoinedShelf] = [:]
    private struct CachedLinkedLibrary {
        let revision: [Int?]
        let expires: Date
        let page: LinkedLibraryPage
    }

    private var cachedLinkedLibraries: [LinkedLibrary: CachedLinkedLibrary] = [:]
    private var loadingPlex = false
    private var loadingJellyfin = false
    private var loadingEmby = false
    private(set) var refreshRevision: [MediaProvider: Int] = [:]
    private(set) var plexError: String?
    private(set) var plexDiscoveryNeedsRetry = false
    private(set) var jellyfinError: String?
    private(set) var embyError: String?

    var linked: Bool { plexLinked || jellyfinAccount != nil || embyAccount != nil }
    var loading: Bool { loadingPlex || loadingJellyfin || loadingEmby }
    var error: String? { plexError ?? jellyfinError ?? embyError }
    private let defaults = UserDefaults.standard
    private static let homeRecommendationHistoryKey = "riftLastHomeRecommendations"
    private let recommendationLaunch = HomeRecommendationRanking.Launch(
        previousIDs: UserDefaults.standard.stringArray(forKey: RiftCatalog.homeRecommendationHistoryKey) ?? []
    )
    @ObservationIgnored private var publishedRecommendationIDs: [String] = []
    private let artworkCache = NSCache<NSString, UIImage>()
    private let tmdbArtworkMisses = NSCache<NSString, NSDate>()
    @ObservationIgnored private let tmdbImages = MediaServerSession()
    @ObservationIgnored private var artworkFlights: [String: ArtworkFlight] = [:]

    private struct ArtworkFlight {
        let id: UUID
        let provider: MediaProvider?
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<UIImage?, Never>]
    }

    private struct CachedPlexSection: Codable, Sendable {
        let section: PlexClient.Section
        let base: URL
    }

    private struct CachedSeasonalShelf: Codable, Sendable {
        let items: [MediaItem.Record]
        let names: [String]
    }

    private struct CachedLibraryCard: Codable, Sendable {
        struct Copy: Codable, Sendable {
            let libraryID: String
            let item: MediaItem.Record
        }

        let copies: [Copy]
        let shelfID: String

        init(_ entry: LibraryEntry) {
            copies = entry.sources.map { Copy(libraryID: $0.library.id, item: $0.item.record) }
            shelfID = entry.shelfID
        }

        func entry(in libraries: [String: MediaLibrary]) -> LibraryEntry? {
            let titles = copies.compactMap { copy in libraries[copy.libraryID].flatMap { copy.item.title(in: $0) } }
            guard let title = titles.first else { return nil }
            var entry = LibraryEntry(title, alternates: Array(titles.dropFirst()))
            entry.previousShelfID = shelfID
            return entry
        }
    }
    private(set) var preferredArtworkServer = UserDefaults.standard.string(forKey: "riftPreferredArtworkServer") ?? ""
    private(set) var usesTMDBArtwork = UserDefaults.standard.bool(forKey: "riftUsesTMDBArtwork")
    private var tmdbToken = MediaServerAccountStore.trailerToken.loadValue(String.self)
    private var tmdbArtworkRevision = UUID()
    var hasTMDBToken: Bool { tmdbToken != nil }
    private(set) var defaultServerID = UserDefaults.standard.string(forKey: "riftDefaultServer") ?? ""
    private var serverConnectionOrder = (UserDefaults.standard.stringArray(forKey: "riftServerConnectionOrder") ?? [])
        .compactMap(MediaProvider.init(rawValue:))

    private(set) var pinnedIDs: [String]
    private(set) var linkedLibraries: [LinkedLibrary]
    private var excludedLibraryIDs: Set<String>
    private var librarySourcePreferences: [String: LibrarySourcePreferences]

    private struct LibrarySourcePreferences: Codable {
        var included: Bool?
        var home: Bool?
        var pinned: Bool?
    }

    var automaticallyJoinedLibraries: [LinkedLibrary] {
        LinkedLibrary.automaticGroups(from: libraries, saved: resolvedLinkedLibraries)
    }

    var manuallyJoinedLibraries: [LinkedLibrary] { linkedLibraries.filter { !$0.isAutomatic } }

    // Saved groups can outlive a server or section change. Only a live match
    // can claim a source from the standalone library list.
    private var resolvedLinkedLibraries: [LinkedLibrary] {
        var groupIDs = Set<String>()
        var sourceIDs = Set<String>()
        let savedGroups = manuallyJoinedLibraries + linkedLibraries.filter(\.isAutomatic)
        return savedGroups.compactMap { saved in
            guard groupIDs.insert(saved.id).inserted else { return nil }
            var group = saved
            group.sources = saved.sources.compactMap { source in
                guard let library = sourceLibrary(source),
                      sourceIDs.insert(library.id).inserted else { return nil }
                return LinkedLibrary.Source(library)
            }
            return group.isAutomatic || !group.sources.isEmpty ? group : nil
        }
    }

    private var joinedLibraries: [LinkedLibrary] {
        let resolved = resolvedLinkedLibraries
        return resolved.filter { !$0.isAutomatic } + LinkedLibrary.automaticGroups(from: libraries, saved: resolved)
    }

    var libraryDestinations: [LibraryDestination] {
        let joined = joinedLibraries
        let claimed = Set(joined.flatMap(\.sources).map(\.id))
        let groups = joined.filter { !$0.sources.isEmpty }.map(LibraryDestination.linked)
        let separate = libraries.filter { !claimed.contains($0.id) }.map(LibraryDestination.source)
        return (groups + separate).sorted {
            if $0.kind != $1.kind { return $0.kind < $1.kind }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var includedLibraries: [LibraryDestination] {
        libraryDestinations.compactMap { library in
            switch library {
            case .source(let source):
                return isIncluded(source.id, groupID: LinkedLibrary.automaticID(for: source)) ? library : nil
            case .linked(var group):
                let groupID = group.id
                group.sources.removeAll { !isIncluded($0.id, groupID: groupID) }
                return group.sources.isEmpty ? nil : .linked(group)
            }
        }
    }

    var includedLibrarySources: [MediaLibrary] {
        includedLibraries.flatMap { recentSources(for: $0) }
    }

    private func groupID(for library: MediaLibrary) -> String {
        joinedLibraries.first { $0.sources.contains { $0.id == library.id } }?.id
            ?? LinkedLibrary.automaticID(for: library)
    }

    private func isIncluded(_ id: String, groupID: String) -> Bool {
        librarySourcePreferences[id]?.included ?? excludedLibraryIDs.isDisjoint(with: [id, groupID])
    }

    func isIncluded(_ library: MediaLibrary) -> Bool {
        isIncluded(library.id, groupID: groupID(for: library))
    }

    func setIncluded(_ included: Bool, for library: MediaLibrary) {
        librarySourcePreferences[library.id, default: LibrarySourcePreferences()].included = included
        joinedShelves[groupID(for: library)] = nil
        persistLibrarySourcePreferences()
    }

    private func persistLibrarySourcePreferences() {
        if let data = RiftDiagnostics.shared.encodeSaved(librarySourcePreferences, operation: .saveLibraryPreferences) {
            defaults.set(data, forKey: "riftLibrarySourcePreferences")
        }
    }

    var pinnedLibraries: [LibraryDestination] {
        var seen = Set<String>()
        let destinations = includedLibraries.filter { library in
            let groupID = groupID(for: library)
            return recentSources(for: library).contains { isPinned($0.id, groupID: groupID) }
        }
        return pinnedIDs.compactMap { id in
            destinations.first { pinIDs(for: $0).contains(id) }
        }.filter { seen.insert($0.id).inserted }
    }

    private func pinIDs(for library: LibraryDestination) -> [String] {
        switch library {
        case .source(let source): [source.id, LinkedLibrary.automaticID(for: source)]
        case .linked(let group): [group.id] + group.sources.map(\.id)
        }
    }

    private func isPinned(_ id: String, groupID: String) -> Bool {
        librarySourcePreferences[id]?.pinned ?? (pinnedIDs.contains(id) || pinnedIDs.contains(groupID))
    }

    func isPinned(_ library: MediaLibrary) -> Bool {
        isPinned(library.id, groupID: groupID(for: library))
    }

    func togglePin(_ library: MediaLibrary) {
        let pinned = !isPinned(library)
        librarySourcePreferences[library.id, default: LibrarySourcePreferences()].pinned = pinned
        setPinned(pinned, libraryID: library.id)
        persistLibrarySourcePreferences()
    }

    private func groupID(for library: LibraryDestination) -> String {
        switch library {
        case .source(let source): LinkedLibrary.automaticID(for: source)
        case .linked(let group): group.id
        }
    }

    private func homeEnabled(_ id: String, groupID: String) -> Bool {
        librarySourcePreferences[id]?.home ?? hidden.isDisjoint(with: [id, groupID])
    }

    func homeEnabled(_ library: MediaLibrary) -> Bool {
        homeEnabled(library.id, groupID: groupID(for: library))
    }

    func homeSources(for library: LibraryDestination) -> [MediaLibrary] {
        let groupID = groupID(for: library)
        return recentSources(for: library).filter { homeEnabled($0.id, groupID: groupID) }
    }

    func setHomeEnabled(_ enabled: Bool, for library: MediaLibrary) {
        librarySourcePreferences[library.id, default: LibrarySourcePreferences()].home = enabled
        joinedShelves[groupID(for: library)] = nil
        persistLibrarySourcePreferences()
    }

    func explicitlyJoinedSourceIDs(excluding groupID: String) -> Set<String> {
        Set(linkedLibraries.filter { $0.id != groupID }.flatMap(\.sources).map(\.id))
    }

    func libraryDestination(_ id: String) -> LibraryDestination? {
        includedLibraries.first { library in
            if library.id == id { return true }
            if case .linked(let group) = library { return group.sources.contains { $0.id == id } }
            return false
        }
    }

    func saveLinkedLibrary(_ group: LinkedLibrary) {
        let claimed = explicitlyJoinedSourceIDs(excluding: group.id)
        guard group.canSave, group.sources.allSatisfy({ !claimed.contains($0.id) }) else { return }
        var group = group
        group.name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if group.isAutomatic {
            group.sources = group.sources.filter { !group.matchesAutomatically($0) }
        }
        if let index = linkedLibraries.firstIndex(where: { $0.id == group.id }) {
            linkedLibraries[index] = group
        } else {
            linkedLibraries.append(group)
        }
        persistLinkedLibraries()
    }

    func removeLinkedLibrary(_ group: LinkedLibrary) {
        linkedLibraries.removeAll { $0.id == group.id }
        if !group.isAutomatic {
            joinedShelves[group.id] = nil
            setPinned(false, libraryID: group.id)
            hidden.remove(group.id)
            if excludedLibraryIDs.remove(group.id) != nil {
                defaults.set(excludedLibraryIDs.sorted(), forKey: "riftExcludedLibraries")
            }
        }
        persistLinkedLibraries()
    }

    private func persistLinkedLibraries() {
        if let data = RiftDiagnostics.shared.encodeSaved(linkedLibraries, operation: .saveJoinedLibraries) {
            defaults.set(data, forKey: "riftLinkedLibraries")
        }
    }

    private var sharedServerSignIns: Set<String> {
        get { Set(defaults.stringArray(forKey: "riftSharedServerSignIns") ?? []) }
        set { defaults.set(newValue.sorted(), forKey: "riftSharedServerSignIns") }
    }

    func setupForTransfer() throws -> RiftSetupSnapshot {
        guard !retired else { throw CancellationError() }
        var inclusion = librarySourcePreferences.compactMapValues(\.included)
        for library in libraries { inclusion[library.id] = isIncluded(library) }
        let snapshot = RiftSetupSnapshot(plexToken: PlexToken.load(), jellyfin: jellyfinAccount, emby: embyAccount,
                                         joinedLibraries: linkedLibraries, libraryInclusion: inclusion,
                                         defaultServerID: defaultServerID, serverConnectionOrder: serverConnectionOrder)
        do {
            try snapshot.validate()
        } catch {
            RiftDiagnostics.shared.record(.exportSetup, reason: .invalidSetup)
            throw error
        }
        if snapshot.jellyfin != nil { sharedServerSignIns.insert(MediaProvider.jellyfin.rawValue) }
        if snapshot.emby != nil { sharedServerSignIns.insert(MediaProvider.emby.rawValue) }
        return snapshot
    }

    func importSetup(_ snapshot: RiftSetupSnapshot) throws {
        guard !retired else { throw CancellationError() }
        do {
            try snapshot.validate()
        } catch DeviceSyncError.invalidSetup {
            RiftDiagnostics.shared.record(.decodeSetupTransfer, reason: .invalidSetup)
            throw DeviceSyncError.invalidSetup
        }
        let previousImports = Set(defaults.stringArray(forKey: "riftImportedJoinedLibraries") ?? [])
        let incomingIDs = Set(snapshot.joinedLibraries.map(\.id))
        let incomingSources = Set(snapshot.joinedLibraries.flatMap(\.sources).map(\.id))
        let localGroups = linkedLibraries.compactMap { group -> LinkedLibrary? in
            guard !previousImports.contains(group.id), !incomingIDs.contains(group.id) else { return nil }
            var remaining = group
            remaining.sources.removeAll { incomingSources.contains($0.id) }
            return remaining.isAutomatic || remaining.canSave ? remaining : nil
        }
        let groups = snapshot.joinedLibraries + localGroups
        let data: Data
        do {
            data = try JSONEncoder().encode(groups)
        } catch {
            RiftDiagnostics.shared.record(.importSetup, reason: .encodingFailed)
            throw error
        }
        let previousPlex = PlexToken.load()
        var undo: [() throws -> Void] = []

        func replace<Value: Equatable>(_ incoming: Value?, previous: Value?,
                                      store: @escaping (Value) throws -> Void, remove: @escaping () throws -> Void) throws {
            guard let incoming, incoming != previous else { return }
            try store(incoming)
            undo.append {
                if let previous { try store(previous) }
                else { try remove() }
            }
        }

        do {
            try replace(snapshot.plexToken, previous: previousPlex, store: PlexToken.store, remove: PlexToken.remove)
            try replace(snapshot.jellyfin, previous: jellyfinAccount, store: MediaServerAccountStore.jellyfin.store,
                        remove: MediaServerAccountStore.jellyfin.remove)
            try replace(snapshot.emby, previous: embyAccount, store: MediaServerAccountStore.emby.store,
                        remove: MediaServerAccountStore.emby.remove)
        } catch {
            for restore in undo.reversed() {
                do { try restore() }
                catch { RiftDiagnostics.shared.recordLocalError(.restoreSetup, error: error) }
            }
            reloadServerSignIns(previousPlex: previousPlex)
            throw error
        }

        if snapshot.jellyfin != nil { sharedServerSignIns.insert(MediaProvider.jellyfin.rawValue) }
        if snapshot.emby != nil { sharedServerSignIns.insert(MediaProvider.emby.rawValue) }
        linkedLibraries = groups
        defaults.set(data, forKey: "riftLinkedLibraries")
        defaults.set(incomingIDs.sorted(), forKey: "riftImportedJoinedLibraries")
        if let inclusion = snapshot.libraryInclusion {
            for (id, included) in inclusion {
                librarySourcePreferences[id, default: LibrarySourcePreferences()].included = included
            }
            persistLibrarySourcePreferences()
        }
        if let serverID = snapshot.defaultServerID { setDefaultServer(serverID) }
        joinedShelves.removeAll()
        reloadServerSignIns(previousPlex: previousPlex)
        updateServerConnectionOrder(adding: snapshot.serverConnectionOrder ?? [])
    }

    private func reloadServerSignIns(previousPlex: String?) {
        let token = PlexToken.load()
        let jellyfin = MediaServerAccountStore.jellyfin.load()
        let emby = MediaServerAccountStore.emby.load()
        if token != previousPlex {
            plexLinked = token != nil
            plexConnectionRevision += 1
            loadingPlex = false
            plexError = nil
            plexDiscoveryNeedsRetry = false
            replaceLibraries(for: .plex, with: [])
            clearArtwork(for: .plex)
        }
        if jellyfin != jellyfinAccount {
            jellyfinAccount = jellyfin
            loadingJellyfin = false
            jellyfinError = nil
            replaceLibraries(for: .jellyfin, with: [])
            clearArtwork(for: .jellyfin)
        }
        if emby != embyAccount {
            embyAccount = emby
            loadingEmby = false
            embyError = nil
            replaceLibraries(for: .emby, with: [])
            clearArtwork(for: .emby)
        }
    }

    func retire() {
        retired = true
        watchWriteTask?.cancel()
        recommendationRefreshes.values.forEach { $0.cancel() }
        watchHistory.stopPersisting()
        clearArtwork()
        client.cancelRequests()
        jellyfin.cancelRequests()
        emby.cancelRequests()
    }

    func setPinned(_ pinned: Bool, libraryID: String) {
        guard pinned != pinnedIDs.contains(libraryID) else { return }
        if pinned { pinnedIDs.append(libraryID) }
        else { pinnedIDs.removeAll { $0 == libraryID } }
        defaults.set(pinnedIDs, forKey: "riftPinnedLibraries")
    }

    private var hidden: Set<String> {
        didSet { defaults.set(Array(hidden), forKey: "hiddenLibraries") }
    }

    init() {
        let defaults = UserDefaults.standard
        let identifier = defaults.string(forKey: "plexDeviceID") ?? UUID().uuidString
        defaults.set(identifier, forKey: "plexDeviceID")
        client = PlexClient(deviceID: identifier)
        jellyfin = JellyfinClient(deviceID: identifier)
        emby = EmbyClient(deviceID: identifier)
        artworkCache.countLimit = 128
        artworkCache.totalCostLimit = 96 * 1024 * 1024
        tmdbArtworkMisses.countLimit = 256
        hidden = Set(defaults.stringArray(forKey: "hiddenLibraries") ?? [])
        excludedLibraryIDs = Set(defaults.stringArray(forKey: "riftExcludedLibraries") ?? [])
        librarySourcePreferences = RiftDiagnostics.shared.decodeSaved(
            [String: LibrarySourcePreferences].self, from: defaults.data(forKey: "riftLibrarySourcePreferences"),
            operation: .loadLibraryPreferences
        ) ?? [:]
        pinnedIDs = defaults.stringArray(forKey: "riftPinnedLibraries") ?? []
        linkedLibraries = RiftDiagnostics.shared.decodeSaved(
            [LinkedLibrary].self, from: defaults.data(forKey: "riftLinkedLibraries"), operation: .loadJoinedLibraries
        ) ?? []
        // Older installations can recover the order of their non-Plex sign-ins from Keychain.
        let dates = [
            (MediaProvider.jellyfin, jellyfinAccount != nil && !serverConnectionOrder.contains(.jellyfin)
             ? MediaServerAccountStore.jellyfin.creationDate() : nil),
            (MediaProvider.emby, embyAccount != nil && !serverConnectionOrder.contains(.emby)
             ? MediaServerAccountStore.emby.creationDate() : nil)
        ]
        updateServerConnectionOrder(adding: dates.sorted { ($0.1 ?? .distantFuture) < ($1.1 ?? .distantFuture) }.map(\.0))
    }

    func refresh() async {
        async let plex: Void = refreshPlex()
        async let jellyfin: Void = refreshJellyfin()
        async let emby: Void = refreshEmby()
        _ = await (plex, jellyfin, emby)
    }

    func refreshPlex(retrying: Bool = false) async {
        guard !retired, !loadingPlex, let token = PlexToken.load() else { return }
        loadingPlex = true
        defer { if PlexToken.load() == token { loadingPlex = false } }

        do {
            let servers = try await client.servers(token: token)
            let plexScope = HomeDiskCache.namespace([token])
            if !retrying && !libraries.contains(where: { $0.provider == .plex }) {
                let snapshot = await homeDiskCache.read([String: [CachedPlexSection]].self, key: ["plex-sections", plexScope])
                guard !Task.isCancelled, !retired, PlexToken.load() == token else { return }
                let cached = servers.flatMap { server in
                    let routes = Set(server.connections.map(\.uri))
                    return (snapshot?[server.id] ?? []).compactMap { item -> MediaLibrary? in
                        guard let base = routes.contains(item.base) ? item.base : server.connections.first?.uri else { return nil }
                        return .plex(.init(section: item.section, server: server, base: base))
                    }
                }
                if !cached.isEmpty { replaceLibraries(for: .plex, with: cached) }
            }
            var found: [PlexClient.Library] = []
            var successfulIDs = Set<String>()
            var failedServers: [PlexClient.Server] = []
            var deniedIDs = Set<String>()
            let client = self.client
            await withTaskGroup(of: (PlexClient.Server, Result<[PlexClient.Library], Error>).self) { group in
                for server in servers {
                    group.addTask {
                        do { return (server, .success(try await client.libraries(on: server))) }
                        catch { return (server, .failure(error)) }
                    }
                }
                for await (server, result) in group {
                    guard !Task.isCancelled, !retired, PlexToken.load() == token else {
                        group.cancelAll()
                        return
                    }
                    switch result {
                    case .success(let result):
                        successfulIDs.insert(server.id)
                        found += result
                        if !retrying {
                            let known = Set(found.map(\.id))
                            libraries = ordered(found.map(MediaLibrary.plex) + libraries.filter { !known.contains($0.id) })
                        }
                    case .failure(PlexError.http(let status)) where status == 401 || status == 403:
                        deniedIDs.insert(server.id)
                    case .failure:
                        failedServers.append(server)
                    }
                }
            }
            try Task.checkCancellation()
            guard !retired, PlexToken.load() == token else { return }
            let unavailable = failedServers.filter { !successfulIDs.contains($0.id) }
            let unavailableIDs = Set(unavailable.map(\.id))
            let current = libraries.compactMap { library -> PlexClient.Library? in
                if case .plex(let source) = library { return source }
                return nil
            }
            let retained = current.filter { source in
                !deniedIDs.contains(source.server.id) && unavailableIDs.contains(source.server.id) &&
                    unavailable.contains { $0.id == source.server.id && $0.token == source.server.token }
            }
            let refreshed = found + retained
            if !retrying || Set(current.map(\.id)) != Set(refreshed.map(\.id)) ||
                current.contains(where: { !refreshed.contains($0) }) {
                replaceLibraries(for: .plex, with: refreshed.map(MediaLibrary.plex))
            }
            let snapshot = Dictionary(grouping: refreshed, by: \.server.id).mapValues { libraries in
                libraries.map { CachedPlexSection(section: $0.section, base: $0.base) }
            }
            await homeDiskCache.write(snapshot, key: ["plex-sections", plexScope])
            guard !Task.isCancelled, !retired, PlexToken.load() == token else { return }
            plexDiscoveryNeedsRetry = !unavailable.isEmpty
            if servers.isEmpty {
                plexError = "Your Plex account has no accessible media servers."
                MediaServerDiagnostics.shared.record(provider: .plex, activity: .init(.discover), failure: .noServers)
            } else if !unavailable.isEmpty {
                let names = Set(unavailable.map(\.name)).sorted().joined(separator: ", ")
                plexError = "Plex couldn’t reach \(names) over HTTPS. Rift will retry."
            } else if !deniedIDs.subtracting(successfulIDs).isEmpty {
                plexError = "A Plex server denied library access. Check the account’s library permissions."
            } else if found.isEmpty {
                plexError = "Your Plex servers have no accessible movie or TV libraries."
            } else {
                plexError = nil
            }
        } catch {
            if !Task.isCancelled, !retired, PlexToken.load() == token {
                plexError = error.localizedDescription
                plexDiscoveryNeedsRetry = (error as? URLError) != nil
            }
        }
    }

    func refreshJellyfin() async {
        guard !retired, !loadingJellyfin, let account = jellyfinAccount else { return }
        loadingJellyfin = true
        jellyfinError = nil
        defer { if jellyfinAccount == account { loadingJellyfin = false } }
        do {
            let cacheKey = ["jellyfin-sections", account.homeCacheNamespace(for: .jellyfin)]
            if !libraries.contains(where: { $0.provider == .jellyfin }),
               let cached = await homeDiskCache.read([MediaServerAPI.Item].self, key: cacheKey) {
                guard !Task.isCancelled, !retired, account == jellyfinAccount else { return }
                replaceLibraries(for: .jellyfin, with: cached.map { .jellyfin(.init(account: account, item: $0)) })
            }
            let found = try await jellyfin.libraries(account).map(MediaLibrary.jellyfin)
            try Task.checkCancellation()
            guard !retired, account == jellyfinAccount else { return }
            replaceLibraries(for: .jellyfin, with: found)
            await homeDiskCache.write(found.compactMap { if case .jellyfin(let library) = $0 { library.item } else { nil } },
                                      key: cacheKey)
            guard !Task.isCancelled, !retired, account == jellyfinAccount else { return }
            if found.isEmpty {
                jellyfinError = "Jellyfin has no accessible movie or TV libraries."
                MediaServerDiagnostics.shared.record(provider: .jellyfin, serverName: account.serverName, url: account.base,
                                                     activity: .init(.libraryList), failure: .noLibraries)
            }
        } catch {
            if !Task.isCancelled, account == jellyfinAccount {
                switch error {
                case JellyfinError.http(401), JellyfinError.http(403):
                    replaceLibraries(for: .jellyfin, with: [])
                    await homeDiskCache.write([MediaServerAPI.Item](),
                        key: ["jellyfin-sections", account.homeCacheNamespace(for: .jellyfin)])
                default: break
                }
                jellyfinError = error.localizedDescription
            }
        }
    }

    func refreshEmby() async {
        guard !retired, !loadingEmby, let account = embyAccount else { return }
        loadingEmby = true
        embyError = nil
        defer { if embyAccount == account { loadingEmby = false } }
        do {
            let cacheKey = ["emby-sections", account.homeCacheNamespace(for: .emby)]
            if !libraries.contains(where: { $0.provider == .emby }),
               let cached = await homeDiskCache.read([MediaServerAPI.Item].self, key: cacheKey) {
                guard !Task.isCancelled, !retired, account == embyAccount else { return }
                replaceLibraries(for: .emby, with: cached.map { .emby(.init(account: account, item: $0)) })
            }
            let found = try await emby.libraries(account).map(MediaLibrary.emby)
            try Task.checkCancellation()
            guard !retired, account == embyAccount else { return }
            replaceLibraries(for: .emby, with: found)
            await homeDiskCache.write(found.compactMap { if case .emby(let library) = $0 { library.item } else { nil } },
                                      key: cacheKey)
            guard !Task.isCancelled, !retired, account == embyAccount else { return }
            if found.isEmpty {
                embyError = "Emby has no accessible movie or TV libraries."
                MediaServerDiagnostics.shared.record(provider: .emby, serverName: account.serverName, url: account.base,
                                                     activity: .init(.libraryList), failure: .noLibraries)
            }
        } catch {
            if !Task.isCancelled, account == embyAccount {
                switch error {
                case EmbyError.http(401), EmbyError.http(403):
                    replaceLibraries(for: .emby, with: [])
                    await homeDiskCache.write([MediaServerAPI.Item](),
                        key: ["emby-sections", account.homeCacheNamespace(for: .emby)])
                default: break
                }
                embyError = error.localizedDescription
            }
        }
    }

    private func replaceLibraries(for provider: MediaProvider, with found: [MediaLibrary]) {
        let retainedIDs = Set(found.map(\.id))
        let removed = libraries.filter { $0.provider == provider && !retainedIDs.contains($0.id) }
        for library in removed {
            titles[library.id] = nil
            libraryErrors[library.id] = nil
            recentRequests[library.id] = nil
            collectionFeeds[library.id] = nil
            seasonalFeeds[library.id] = nil
            watchReadSnapshot = watchReadSnapshot.filter { $0.key.libraryID != library.id }
            watchScanOffsets = watchScanOffsets.filter { $0.key.libraryID != library.id }
        }
        if provider == .plex, !removed.isEmpty {
            plexContinueWatchingRanks = plexContinueWatchingRanks.filter { retainedIDs.contains($0.key.libraryID) }
        }
        watchShelfTitles = watchShelfTitles.filter {
            $0.value.library.provider != provider || retainedIDs.contains($0.key.libraryID)
        }
        libraries = ordered(libraries.filter { $0.provider != provider } + found)
        if !removed.isEmpty {
            let removedIDs = Set(removed.map(\.id))
            for (id, shelf) in joinedShelves {
                joinedShelves[id]?.entries = shelf.entries.compactMap { entry in
                    let copies = entry.sources.filter { !removedIDs.contains($0.library.id) }
                    guard let primary = copies.first else { return nil }
                    var retained = LibraryEntry(primary, alternates: Array(copies.dropFirst()))
                    retained.previousShelfID = entry.shelfID
                    return retained
                }
            }
            collections = JoinedCollection.join(collectionTitles(from: includedLibrarySources))
            if provider == .plex {
                let sources = includedLibrarySources.compactMap { if case .plex(let source) = $0 { source } else { nil } }
                let (entries, names) = seasonalShelf(from: sources)
                seasonalMovies = preserveShelfIdentity(entries, from: seasonalMovies)
                seasonalHubNames = names
            }
        }
        watchHistory.discoveredLibraries(found.map(\.id))
        refreshRevision[provider, default: 0] += 1
    }

    private func ordered(_ libraries: [MediaLibrary]) -> [MediaLibrary] {
        var seen = Set<String>()
        return libraries.filter { seen.insert($0.id).inserted }.sorted {
            let lhs = "\($0.connectionName) · \($0.name)"
            let rhs = "\($1.connectionName) · \($1.name)"
            let order = lhs.localizedStandardCompare(rhs)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    func loadTitles(in library: MediaLibrary) async {
        guard !Task.isCancelled, isAvailable(library) else { return }
        let request = UUID()
        recentRequests[library.id] = request
        await restoreRecentTitles(in: library)
        guard !Task.isCancelled, recentRequests[library.id] == request, isAvailable(library) else { return }
        do {
            let items: [MediaTitle]
            switch library {
            case .plex(let source):
                items = try await client.titles(in: source).map(MediaTitle.init)
            case .jellyfin(let source):
                let feed = try await library.kind == "show"
                    ? jellyfin.recentTelevision(in: source)
                    : jellyfin.titles(in: source, recent: true, pageSize: 16).items
                items = feed.map { MediaTitle($0, library: source) }
            case .emby(let source):
                let feed = try await library.kind == "show"
                    ? emby.recentTelevision(in: source)
                    : emby.titles(in: source, recent: true, pageSize: 16).items
                items = feed.map { MediaTitle($0, library: source) }
            }
            let previous = titles[library.id] ?? []
            let updated = retainingHomeOrder(items, from: previous, by: \.id)
            let known = Set(previous.map(\.id))
            if !previous.isEmpty {
                await prepareHomePosters(updated.filter { !known.contains($0.id) }.map { LibraryEntry($0) })
            }
            try Task.checkCancellation()
            guard recentRequests[library.id] == request, isAvailable(library) else { return }
            titles[library.id] = updated
            libraryErrors[library.id] = nil
            await saveHomeTitles(updated, feed: "recent", in: library)
        } catch {
            guard !Task.isCancelled, recentRequests[library.id] == request, isAvailable(library) else { return }
            libraryErrors[library.id] = error.localizedDescription
        }
    }

    private func restoreRecentTitles(in library: MediaLibrary) async {
        guard titles[library.id] == nil,
              let saved = await cachedHomeTitles("recent", in: library),
              !Task.isCancelled, isAvailable(library), titles[library.id] == nil else { return }
        titles[library.id] = saved
    }

    private func cachedHomeTitles(_ feed: String, in library: MediaLibrary) async -> [MediaTitle]? {
        await homeDiskCache.read([MediaItem.Record].self, key: [feed, library.homeCacheNamespace])?
            .compactMap { $0.title(in: library) }
    }

    private func saveHomeTitles(_ titles: [MediaTitle], feed: String, in library: MediaLibrary) async {
        await homeDiskCache.write(titles.map(\.item.record), key: [feed, library.homeCacheNamespace])
    }

    func restoreLibraryCards(page: [String], sources: [MediaLibrary]) async -> [LibraryEntry]? {
        let key = ["library-grid"] + page + sources.map(\.homeCacheNamespace).sorted()
        guard let snapshot = await homeDiskCache.read([CachedLibraryCard].self, key: key),
              !Task.isCancelled, sources.allSatisfy(isAvailable) else { return nil }
        let current = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return snapshot.compactMap { $0.entry(in: current) }
    }

    func saveLibraryCards(_ entries: [LibraryEntry], page: [String], sources: [MediaLibrary]) async {
        guard !Task.isCancelled, sources.allSatisfy(isAvailable) else { return }
        let key = ["library-grid"] + page + sources.map(\.homeCacheNamespace).sorted()
        await homeDiskCache.write(entries.prefix(300).map(CachedLibraryCard.init), key: key)
    }

    func prepareHomePosters(_ entries: [LibraryEntry], seriesPosters: Bool = false) async {
        await withTaskGroup(of: Void.self) { tasks in
            var pending = entries.makeIterator()
            for _ in 0..<4 {
                guard let entry = pending.next() else { break }
                tasks.addTask { await self.prepareHomePoster(entry, seriesPosters: seriesPosters) }
            }
            while await tasks.next() != nil, !Task.isCancelled, let entry = pending.next() {
                tasks.addTask { await self.prepareHomePoster(entry, seriesPosters: seriesPosters) }
            }
        }
    }

    func prepareHomeWatchArrivals(_ bookmarks: [WatchBookmark]) async {
        for batchStart in stride(from: 0, to: bookmarks.count, by: 4) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { tasks in
                for bookmark in bookmarks[batchStart..<min(batchStart + 4, bookmarks.count)] {
                    tasks.addTask { await self.prepareHomeWatchArrival(bookmark) }
                }
            }
        }
    }

    private func prepareHomeWatchArrival(_ bookmark: WatchBookmark) async {
        var titles: [MediaTitle] = []
        await resolve(bookmark) { titles = $0 }
        guard !Task.isCancelled, let first = titles.first else { return }
        cacheWatchShelfTitles(titles)
        await prepareHomePoster(LibraryEntry(first, alternates: Array(titles.dropFirst())), seriesPosters: true)
    }

    private func prepareHomePoster(_ entry: LibraryEntry, seriesPosters: Bool) async {
        let request = artworkRequest(for: entry, seriesPoster: seriesPosters && entry.title.item.type == "episode")
        _ = await artwork(for: request, kind: .poster)
    }

    private func isAvailable(_ library: MediaLibrary) -> Bool {
        !retired && libraries.contains { $0.id == library.id && $0.hasSameConnection(as: library) }
    }

    func browse(_ library: MediaLibrary, parent: MediaTitle?, offset: Int, pageSize: Int = 30,
                search: String? = nil, recent: Bool = false, groupRecentSeries: Bool = false) async throws -> MediaPage {
        if let parent, parent.item.isCollection {
            return try await collectionMembers(parent, offset: offset, limit: pageSize)
        }
        switch library {
        case .plex(let source):
            let parent = parent?.item.plex.map { PlexClient.Title(item: $0, library: source) }
            let page = try await client.browse(source, parent: parent, offset: offset, pageSize: pageSize, search: search,
                                               recent: recent, groupRecentSeries: groupRecentSeries)
            return MediaPage(items: page.items.map(MediaTitle.init), nextOffset: page.nextOffset)
        case .jellyfin(let source):
            let page = try await jellyfin.titles(in: source, parent: parent?.item.serverItem, offset: offset, recent: recent,
                                                pageSize: pageSize, search: search, groupRecentSeries: groupRecentSeries)
            let next = offset + page.items.count
            let hasMore = page.total.map { next < $0 } ?? (page.items.count == pageSize)
            return MediaPage(items: page.items.map { MediaTitle($0, library: source) },
                             nextOffset: !page.items.isEmpty && hasMore ? next : nil)
        case .emby(let source):
            let page = try await emby.titles(in: source, parent: parent?.item.serverItem, offset: offset, recent: recent,
                                            pageSize: pageSize, search: search, groupRecentSeries: groupRecentSeries)
            let next = offset + page.items.count
            let hasMore = page.total.map { next < $0 } ?? (page.items.count == pageSize)
            return MediaPage(items: page.items.map { MediaTitle($0, library: source) },
                             nextOffset: !page.items.isEmpty && hasMore ? next : nil)
        }
    }

    func loadCollections() async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        collectionRequest = request
        loadingCollections = true
        defer {
            if collectionRequest == request { loadingCollections = false }
        }

        var servers = Set<String>()
        let sources = includedLibrarySources.filter { $0.provider == .plex || servers.insert($0.serverID).inserted }
        await withTaskGroup(of: (String, [MediaTitle]?).self) { tasks in
            for source in sources where collectionFeeds[source.id] == nil {
                tasks.addTask { (source.id, await self.cachedHomeTitles("collections", in: source)) }
            }
            for await (id, titles) in tasks {
                guard !Task.isCancelled, collectionRequest == request else { return }
                if collectionFeeds[id] == nil, let titles { collectionFeeds[id] = titles }
            }
        }
        guard !Task.isCancelled, collectionRequest == request else { return }
        if collections.isEmpty {
            collections = JoinedCollection.join(collectionTitles(from: sources))
        }
        await withTaskGroup(of: (Int, [MediaTitle]?).self) { tasks in
            for (index, library) in sources.enumerated() {
                tasks.addTask { (index, try? await self.collections(in: library)) }
            }
            var failures = Set<String>()
            for await (index, items) in tasks {
                guard !Task.isCancelled, collectionRequest == request else { return }
                let source = sources[index]
                guard isAvailable(source) else { continue }
                if let items {
                    collectionFeeds[source.id] = items
                    await saveHomeTitles(items, feed: "collections", in: source)
                } else {
                    failures.insert(source.connectionName)
                }
            }
            guard !Task.isCancelled, collectionRequest == request else { return }
            let updated = JoinedCollection.join(collectionTitles(from: sources))
            let known = Set(collections.map(\.id))
            let arrivals = updated.filter { !known.contains($0.id) }
            let recent = arrivals.filter { $0.dateAdded != nil }
                .sorted { ($0.dateAdded ?? .distantPast) > ($1.dateAdded ?? .distantPast) }.prefix(12)
            let first = arrivals.sorted(by: JoinedCollection.alphabetical).prefix(16)
            let prepared = Set(recent.map(\.id))
            if !collections.isEmpty {
                await prepareHomePosters(recent.map(\.entry) + first.filter { !prepared.contains($0.id) }.map(\.entry))
            }
            guard !Task.isCancelled, collectionRequest == request else { return }
            collections = updated
            collectionFailures = failures
            loadedCollections = !sources.isEmpty
        }
    }

    private func collectionTitles(from sources: [MediaLibrary]) -> [MediaTitle] {
        sources.filter(isAvailable).flatMap { source in
            (collectionFeeds[source.id] ?? []).filter { $0.library.hasSameConnection(as: source) }
        }
    }

    private func collections(in library: MediaLibrary) async throws -> [MediaTitle] {
        let pageSize = 100
        var titles: [MediaTitle] = []
        var seen = Set<String>()
        var offset: Int? = 0
        while let start = offset {
            try Task.checkCancellation()
            let page: MediaPage
            switch library {
            case .plex(let source):
                let result = try await client.browse(source, parent: nil, offset: start,
                                                     pageSize: pageSize, collections: true)
                page = MediaPage(items: result.items.map(MediaTitle.init), nextOffset: result.nextOffset)
            case .jellyfin, .emby:
                let result = try await serverCollectionPage(in: library, offset: start, limit: pageSize)
                let items = result.items.map { MediaTitle(item: MediaItem($0), library: library) }
                page = MediaPage(items: items, nextOffset: nextCollectionOffset(result, from: start, limit: pageSize))
            }
            let newItems = page.items.filter { seen.insert($0.id).inserted }
            titles += newItems.filter { $0.item.isCollection }
            if !page.items.isEmpty && newItems.isEmpty { break }
            offset = page.nextOffset
        }
        try Task.checkCancellation()
        return titles
    }

    func loadSeasonalMovies() async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        seasonalRequest = request
        let sources = includedLibrarySources.compactMap { library -> PlexClient.Library? in
            guard case .plex(let source) = library, library.kind == "movie" else { return nil }
            return source
        }
        await withTaskGroup(of: (Int, CachedSeasonalShelf?).self) { tasks in
            for (index, source) in sources.enumerated() where seasonalFeeds[source.id] == nil {
                let key = ["seasonal", MediaLibrary.plex(source).homeCacheNamespace]
                tasks.addTask { (index, await self.homeDiskCache.read(CachedSeasonalShelf.self, key: key)) }
            }
            for await (index, cached) in tasks {
                guard !Task.isCancelled, seasonalRequest == request else { return }
                let source = sources[index]
                if let cached, isAvailable(.plex(source)), seasonalFeeds[source.id] == nil {
                    let titles = cached.items.compactMap { item -> PlexClient.Title? in
                        guard case .plex(let payload) = item else { return nil }
                        return .init(item: payload, library: source)
                    }
                    seasonalFeeds[source.id] = .init(titles: titles, hubNames: cached.names)
                }
            }
        }
        guard !Task.isCancelled, seasonalRequest == request else { return }
        if seasonalMovies.isEmpty {
            let (entries, names) = seasonalShelf(from: sources)
            seasonalMovies = entries
            seasonalHubNames = names
        }
        await withTaskGroup(of: (Int, PlexClient.SeasonalFeed?).self) { tasks in
            for (index, source) in sources.enumerated() {
                tasks.addTask {
                    (index, try? await self.client.seasonalFeed(in: source))
                }
            }
            for await (index, feed) in tasks {
                guard !Task.isCancelled, seasonalRequest == request else { return }
                let source = sources[index]
                if let feed, isAvailable(.plex(source)) {
                    seasonalFeeds[source.id] = feed
                    let cached = CachedSeasonalShelf(items: feed.titles.map { .plex($0.item) }, names: feed.hubNames)
                    await homeDiskCache.write(cached, key: ["seasonal", MediaLibrary.plex(source).homeCacheNamespace])
                }
            }
            guard !Task.isCancelled, seasonalRequest == request else { return }
            let (entries, names) = seasonalShelf(from: sources)
            let updated = preserveShelfIdentity(entries, from: seasonalMovies)
            let known = Set(seasonalMovies.map(\.shelfID))
            if !seasonalMovies.isEmpty {
                await prepareHomePosters(updated.filter { !known.contains($0.shelfID) })
            }
            guard !Task.isCancelled, seasonalRequest == request else { return }
            seasonalMovies = retainingHomeOrder(updated, from: seasonalMovies, by: \.shelfID)
            seasonalHubNames = names
        }
    }

    private func seasonalShelf(from sources: [PlexClient.Library]) -> ([LibraryEntry], [String]) {
        let feeds = sources.compactMap { source -> PlexClient.SeasonalFeed? in
            guard isAvailable(.plex(source)), let feed = seasonalFeeds[source.id], let title = feed.titles.first,
                  MediaLibrary.plex(title.library).hasSameConnection(as: .plex(source)) else { return nil }
            return feed
        }
        let entries = LinkedLibraryMatcher.recentEntries(from: feeds.map { $0.titles.map(MediaTitle.init) },
                                                         preserveServerRank: true)
        return (Array(entries.prefix(20)), feeds.flatMap(\.hubNames))
    }

    func expandedSeasonalMovies() async -> (entries: [LibraryEntry], failures: [String]) {
        let sources = includedLibrarySources.compactMap { library -> PlexClient.Library? in
            guard case .plex(let source) = library, library.kind == "movie" else { return nil }
            return source
        }
        return await withTaskGroup(of: (Int, [MediaTitle]?).self) { tasks in
            for (index, source) in sources.enumerated() {
                tasks.addTask {
                    let feed = try? await self.client.seasonalFeed(in: source, expanded: true)
                    return (index, feed?.titles.map(MediaTitle.init))
                }
            }
            var feeds = sources.map { seasonalFeeds[$0.id]?.titles.map(MediaTitle.init) ?? [] }
            var failures = Set<String>()
            for await (index, titles) in tasks {
                let source = sources[index]
                if let titles, isAvailable(.plex(source)) { feeds[index] = titles }
                else { failures.insert(MediaLibrary.plex(source).connectionName) }
            }
            let entries = LinkedLibraryMatcher.recentEntries(from: feeds, preserveServerRank: true)
            return (entries, failures.sorted())
        }
    }

    private func collectionMembers(_ collection: MediaTitle, offset: Int, limit: Int) async throws -> MediaPage {
        let library = collection.library
        let included = includedLibrarySources.filter { $0.serverID == library.serverID }
        if case .plex(let source) = library, let item = collection.item.plex {
            let page = try await client.browse(source, parent: PlexClient.Title(item: item, library: source),
                                               offset: offset, pageSize: limit)
            let items = page.items.compactMap { title -> MediaTitle? in
                let id = title.item.librarySectionID.map { "\(source.server.id)/\($0)" } ?? library.id
                guard let owner = included.first(where: { $0.id == id }) else { return nil }
                return MediaTitle(item: MediaItem(title.item), library: owner)
            }
            return MediaPage(items: items, nextOffset: page.nextOffset)
        }

        let page = try await serverCollectionPage(in: library, parentID: collection.item.id, offset: offset, limit: limit)
        let serverLibraries = libraries.filter { $0.serverID == library.serverID }
        let includedIDs = Set(included.map(\.id))
        let items = await withTaskGroup(of: (Int, MediaTitle?).self) { tasks in
            for (index, item) in page.items.enumerated() {
                tasks.addTask {
                    let title = await self.collectionTitle(item, on: library, libraries: serverLibraries)
                    return (index, title.flatMap { includedIDs.contains($0.library.id) ? $0 : nil })
                }
            }
            var results = Array<MediaTitle?>(repeating: nil, count: page.items.count)
            for await (index, title) in tasks { results[index] = title }
            return results.compactMap { $0 }
        }
        try Task.checkCancellation()
        return MediaPage(items: items, nextOffset: nextCollectionOffset(page, from: offset, limit: limit))
    }

    private func collectionTitle(_ item: MediaServerAPI.Item, on library: MediaLibrary,
                                 libraries: [MediaLibrary]) async -> MediaTitle? {
        guard ["movie", "show", "season", "episode"].contains(item.kind) else { return nil }
        let candidates = libraries.filter { $0.kind == (item.kind == "movie" ? "movie" : "show") }
        if candidates.count == 1, let owner = candidates.first {
            return MediaTitle(item: MediaItem(item), library: owner)
        }
        guard !candidates.isEmpty else { return nil }

        let ancestors: [MediaServerAPI.ItemReference]?
        switch library {
        case .jellyfin(let source): ancestors = try? await jellyfin.ancestors(of: item, account: source.account)
        case .emby(let source): ancestors = try? await emby.ancestors(of: item, account: source.account)
        case .plex: return nil
        }
        let ancestorIDs = Set((ancestors ?? []).map(\.id))
        let owner = candidates.first { source in
            switch source {
            case .jellyfin(let source): ancestorIDs.contains(source.item.id)
            case .emby(let source): ancestorIDs.contains(source.item.id)
            case .plex: false
            }
        }
        return owner.map { MediaTitle(item: MediaItem(item), library: $0) }
    }

    private func serverCollectionPage(in library: MediaLibrary, parentID: String? = nil,
                                      offset: Int, limit: Int) async throws -> MediaServerAPI.ItemPage {
        switch library {
        case .jellyfin(let source):
            try await jellyfin.collectionPage(source.account, parentID: parentID, offset: offset, limit: limit)
        case .emby(let source):
            try await emby.collectionPage(source.account, parentID: parentID, offset: offset, limit: limit)
        case .plex:
            throw LibrarySourceError.unavailable
        }
    }

    private func nextCollectionOffset(_ page: MediaServerAPI.ItemPage, from offset: Int, limit: Int) -> Int? {
        let next = offset + page.items.count
        let hasMore = page.total.map { next < $0 } ?? (page.items.count >= limit)
        return !page.items.isEmpty && hasMore ? next : nil
    }

    private func sourceLibrary(_ source: LinkedLibrary.Source) -> MediaLibrary? {
        libraries.first { $0.id == source.id && $0.serverID == source.serverID && $0.kind == source.kind }
    }

    func recentSources(for destination: LibraryDestination) -> [MediaLibrary] {
        switch destination {
        case .source(let library): [library]
        case .linked(let group): group.sources.compactMap(sourceLibrary)
        }
    }

    func loadRecentTitles(from sources: [MediaLibrary]) async {
        await withTaskGroup(of: Void.self) { tasks in
            for library in sources {
                tasks.addTask { await self.loadTitles(in: library) }
            }
            await tasks.waitForAll()
        }
    }

    func loadJoinedShelf(_ group: LinkedLibrary) async {
        guard !Task.isCancelled else { return }
        let shelf = JoinedShelf(entries: joinedShelves[group.id]?.entries ?? [])
        joinedShelves[group.id] = shelf
        defer {
            if joinedShelves[group.id]?.request == shelf.request { joinedShelves[group.id]?.loading = false }
        }

        let visible = homeSources(for: .linked(group))
        if shelf.entries.isEmpty {
            await withTaskGroup(of: Void.self) { tasks in
                for source in visible { tasks.addTask { await self.restoreRecentTitles(in: source) } }
            }
            guard !Task.isCancelled, joinedShelves[group.id]?.request == shelf.request else { return }
            let restored = await mergedRecentTitles(from: visible, movies: group.kind == "movie")
            guard !Task.isCancelled, joinedShelves[group.id]?.request == shelf.request else { return }
            joinedShelves[group.id]?.entries = restored
        }
        let movies = group.kind == "movie"
        await loadRecentTitles(from: visible)
        guard !Task.isCancelled, joinedShelves[group.id]?.request == shelf.request else { return }
        let entries = await mergedRecentTitles(from: visible, movies: movies)
        guard !Task.isCancelled, joinedShelves[group.id]?.request == shelf.request else { return }
        let previous = joinedShelves[group.id]?.entries ?? []
        let updated = preserveShelfIdentity(entries, from: previous)
        let known = Set(previous.map(\.shelfID))
        if !previous.isEmpty { await prepareHomePosters(updated.filter { !known.contains($0.shelfID) }) }
        guard !Task.isCancelled, joinedShelves[group.id]?.request == shelf.request else { return }
        joinedShelves[group.id]?.entries = retainingHomeOrder(updated, from: previous, by: \.shelfID)
    }

    private func mergedRecentTitles(from visible: [MediaLibrary], movies: Bool) async -> [LibraryEntry] {
        let feeds = visible.filter(isAvailable).compactMap { titles[$0.id] }
        let matching = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return [LibraryEntry]() }
            return LinkedLibraryMatcher.recentEntries(from: feeds, mergeMovieVersions: movies, preserveServerRank: !movies)
        }
        return await withTaskCancellationHandler { await matching.value } onCancel: { matching.cancel() }
    }

    func preserveShelfIdentity(_ entries: [LibraryEntry], from previous: [LibraryEntry]) -> [LibraryEntry] {
        let identityBySource = Dictionary(previous.flatMap { entry in
            entry.sources.map { ($0.id, entry.shelfID) }
        }, uniquingKeysWith: { first, _ in first })
        // Keep a surviving card's identity when a different copy becomes its primary source.
        let primaryIDs = Set(entries.map(\.id))
        var used = Set<String>()
        return entries.map { entry in
            var entry = entry
            entry.previousShelfID = entry.sources.compactMap { identityBySource[$0.id] }.first {
                ($0 == entry.id || !primaryIDs.contains($0)) && used.insert($0).inserted
            }
            return entry
        }
    }

    func linkedLibraryRevision(_ group: LinkedLibrary) -> [Int?] {
        group.sources.map { source in
            sourceLibrary(source).map { refreshRevision[$0.provider, default: 0] }
        }
    }

    private func cachedLinkedPage(for group: LinkedLibrary) -> LinkedLibraryPage? {
        guard let cached = cachedLinkedLibraries[group], cached.expires > Date(),
              cached.revision == linkedLibraryRevision(group) else { return nil }
        return cached.page
    }

    func browseLinked(_ group: LinkedLibrary, parent: LibraryEntry?, show: LibraryEntry?, refreshing: Bool = false,
                      onProgress: @escaping @MainActor ([LibraryEntry]) -> Void) async throws -> LinkedLibraryPage {
        let revision = linkedLibraryRevision(group)
        let cached = cachedLinkedPage(for: group)
        if !refreshing, parent == nil, let cached { return cached }

        let folder = parent.flatMap { parent in
            cached?.entries.first { $0.sources.contains { $0.id == parent.id } }
        }
        let enclosingShow = show.flatMap { show in
            cached?.entries.first { $0.sources.contains { $0.id == show.id } }
        } ?? show
        let known = (parent?.sources ?? []) + (folder?.sources ?? [])
        var requests: [BrowseRequest] = []
        var unavailable: [String] = []
        for source in group.sources {
            let title = known.first { $0.library.id == source.id }
            if let library = sourceLibrary(source) {
                requests.append(BrowseRequest(library: library, title: title))
            } else {
                unavailable.append(source.connectionName)
            }
        }

        let sourceIDs = Set(group.sources.map(\.id))
        let prefetched = parent?.prefetchedEpisodes.filter { sourceIDs.contains($0.library.id) } ?? []
        let page = try await browseTogether(requests, prefetched: prefetched, parent: parent, show: enclosingShow,
                                            unavailable: unavailable, onProgress: onProgress)
        if parent == nil, page.unavailable.isEmpty, revision == linkedLibraryRevision(group) {
            cachedLinkedLibraries[group] = CachedLinkedLibrary(revision: revision,
                expires: Date().addingTimeInterval(120), page: page)
            if cachedLinkedLibraries.count > 6,
               let oldest = cachedLinkedLibraries.min(by: { $0.value.expires < $1.value.expires })?.key {
                cachedLinkedLibraries[oldest] = nil
            }
        }
        return page
    }

    func browseCollection(_ parent: LibraryEntry, collection: LibraryEntry, show: LibraryEntry?,
                          onProgress: @escaping @MainActor ([LibraryEntry]) -> Void) async throws -> LinkedLibraryPage {
        let available = Set(includedLibrarySources.map(\.id))
        let sources = parent.sources.filter { available.contains($0.library.id) && isAvailable($0.library) }
        let prefetched = parent.prefetchedEpisodes.filter { available.contains($0.library.id) && isAvailable($0.library) }
        let unavailable = parent.sources.filter { source in !sources.contains { $0.id == source.id } }
        var requests = sources.map { BrowseRequest(library: $0.library, title: $0) }
        if parent.title.item.isTelevisionFolder {
            let known = Set(sources.map(\.library.serverID) + prefetched.map(\.library.serverID))
            requests += collection.sources.filter {
                !known.contains($0.library.serverID) && available.contains($0.library.id) && isAvailable($0.library)
            }.map { BrowseRequest(library: $0.library, collection: $0) }
        }
        return try await browseTogether(requests, prefetched: prefetched, parent: parent, show: show,
                                        unavailable: unavailable.map(\.library.connectionName), onProgress: onProgress)
    }

    private struct BrowseRequest: Sendable {
        let library: MediaLibrary
        var title: MediaTitle?
        var collection: MediaTitle?
    }

    private func folderChildren(_ parent: LibraryEntry, show: LibraryEntry?, from request: BrowseRequest,
                                onProgress: @escaping @MainActor ([MediaTitle]) -> Void) async throws -> [MediaTitle] {
        let item = parent.title.item
        let library = request.library
        guard parent.title.library.isDemo == library.isDemo else { return [] }

        let isSeason = item.type == "season"
        let series = isSeason ? item.series : item.title
        guard let series, !series.isEmpty else { return [] }

        let resolvedShow: MediaTitle?
        if let known = show?.sources.first(where: {
            request.collection == nil ? $0.library.id == library.id : $0.library.serverID == library.serverID
        }) {
            resolvedShow = known
        } else {
            let anchor = isSeason ? show?.title.item : item
            let include: @Sendable (MediaTitle) -> Bool = { candidate in
                if candidate.item.type == "show" {
                    if let anchor { return LinkedLibraryMatcher.matchesForWatchSync(anchor, candidate.item) }
                    return LinkedLibraryMatcher.matchesSeriesName(candidate.item.title, series)
                }
                return isSeason && candidate.item.type == "season" &&
                    LinkedLibraryMatcher.matchesForWatchSync(item, candidate.item)
            }
            let candidates: [MediaTitle]
            if let collection = request.collection {
                candidates = try await browseAll(library, parent: collection, include: include)
            } else {
                candidates = try await searchSeries(in: library, series: series, include: include)
            }
            let seasons = candidates.filter { $0.item.type == "season" }
            if let season = seasons.first {
                guard seasons.count == 1 else { return [] }
                return try await browseAll(season.library, parent: season, onProgress: onProgress)
            }
            resolvedShow = candidates.count == 1 ? candidates.first : nil
        }
        guard let resolvedShow else { return [] }
        if !isSeason {
            return try await browseAll(resolvedShow.library, parent: resolvedShow, onProgress: onProgress)
        }

        guard let seasonNumber = item.index else { return [] }
        let children = try await browseAll(resolvedShow.library, parent: resolvedShow)
        let seasons = children.filter { $0.item.type == "season" && $0.item.index == seasonNumber }
        if seasons.count == 1, let season = seasons.first {
            return try await browseAll(season.library, parent: season, onProgress: onProgress)
        }
        guard seasons.isEmpty else { return [] }
        return children.filter { $0.item.type == "episode" && $0.item.parentIndex == seasonNumber }
    }

    private func browseTogether(_ requests: [BrowseRequest], prefetched: [MediaTitle],
                                parent: LibraryEntry?, show: LibraryEntry?, unavailable: [String],
                                onProgress: @escaping @MainActor ([LibraryEntry]) -> Void) async throws -> LinkedLibraryPage {
        var unavailable = unavailable
        var results = Array(repeating: [MediaTitle](), count: requests.count)
        var progressTask: Task<Void, Never>?
        var progressRevision = 0
        defer { progressTask?.cancel() }

        @MainActor func update(_ index: Int, with titles: [MediaTitle]) {
            results[index] = titles
            progressRevision += 1
            guard progressTask == nil else { return }
            progressTask = Task {
                defer { progressTask = nil }
                if parent == nil {
                    do { try await Task.sleep(for: .milliseconds(100)) }
                    catch { return }
                }
                while !Task.isCancelled {
                    let revision = progressRevision
                    let entries = await mergeLinkedEntries(results, prefetched: prefetched, parent: parent)
                    guard !Task.isCancelled else { return }
                    onProgress(entries)
                    if revision == progressRevision { return }
                }
            }
        }

        try await withThrowingTaskGroup(of: (Int, [MediaTitle]?, String?).self) { tasks in
            for (index, request) in requests.enumerated() {
                tasks.addTask {
                    do {
                        let items: [MediaTitle]
                        if let parent, request.title == nil {
                            if prefetched.contains(where: { $0.library.id == request.library.id }) {
                                return (index, [], nil)
                            }
                            items = try await self.folderChildren(parent, show: show, from: request,
                                                                  onProgress: { update(index, with: $0) })
                        } else {
                            items = try await self.browseAll(request.library, parent: request.title,
                                                             onProgress: { update(index, with: $0) })
                        }
                        return (index, items, nil)
                    } catch {
                        try Task.checkCancellation()
                        return (index, nil, request.library.connectionName)
                    }
                }
            }
            for try await (index, items, failure) in tasks {
                if let items { update(index, with: items) }
                if let failure { unavailable.append(failure) }
            }
        }
        progressTask?.cancel()
        await progressTask?.value
        try Task.checkCancellation()
        let entries = await mergeLinkedEntries(results, prefetched: prefetched, parent: parent)
        try Task.checkCancellation()
        return LinkedLibraryPage(entries: entries, unavailable: Set(unavailable).sorted())
    }

    private func mergeLinkedEntries(_ results: [[MediaTitle]], prefetched: [MediaTitle], parent: LibraryEntry?) async -> [LibraryEntry] {
        let merge = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return [LibraryEntry]() }
            return LinkedLibraryMatcher.entries(for: results.flatMap { $0 } + prefetched,
                insideShow: parent?.title.item.type == "show",
                scopeEpisodesBySeries: parent?.title.item.isCollection == true)
        }
        return await withTaskCancellationHandler { await merge.value } onCancel: { merge.cancel() }
    }

    private func browseAll(_ library: MediaLibrary, parent: MediaTitle?,
                           search: String? = nil,
                           onProgress: (@MainActor ([MediaTitle]) -> Void)? = nil,
                           include: @Sendable (MediaTitle) -> Bool = { _ in true }) async throws -> [MediaTitle] {
        var items: [MediaTitle] = []
        var seen = Set<String>()
        var nextOffset: Int? = 0
        var nextUpdateCount = 1
        while let offset = nextOffset {
            try Task.checkCancellation()
            let pageSize = offset == 0 && onProgress != nil ? 40 : 100
            let page = try await browse(library, parent: parent, offset: offset, pageSize: pageSize, search: search)
            try Task.checkCancellation()
            guard isAvailable(library) else { throw LibrarySourceError.unavailable }
            let additions = page.items.filter { seen.insert($0.id).inserted }
            items.append(contentsOf: additions.filter(include))
            // A server that ignores the offset can return the same page repeatedly.
            if !page.items.isEmpty && additions.isEmpty { break }
            nextOffset = page.nextOffset
            if let onProgress, nextOffset != nil, items.count >= nextUpdateCount {
                onProgress(items)
                nextUpdateCount = max(80, items.count * 2)
            }
        }
        guard isAvailable(library) else { throw LibrarySourceError.unavailable }
        return items
    }

    func browseAlphabeticalLibrary(_ library: MediaLibrary,
                                   onProgress: @escaping @MainActor ([MediaTitle]) -> Void) async throws -> [MediaTitle] {
        try await browseAll(library, parent: nil, onProgress: onProgress)
    }

    func search(_ term: String, pages: [(MediaLibrary, Int)],
                onResult: (MediaLibrary, Result<MediaPage, Error>) async -> Void) async {
        await withTaskGroup(of: (MediaLibrary, Result<MediaPage, Error>).self) { tasks in
            for (library, offset) in pages {
                tasks.addTask {
                    do {
                        let page = try await self.browse(library, parent: nil, offset: offset, pageSize: 30, search: term)
                        guard await self.isAvailable(library) else { throw LibrarySourceError.unavailable }
                        return (library, .success(page))
                    } catch {
                        return (library, .failure(error))
                    }
                }
            }
            for await (library, result) in tasks {
                guard !Task.isCancelled else { return }
                await onResult(library, result)
            }
        }
    }

    func searchEntries(_ sources: [[MediaTitle]]) async -> [LibraryEntry] {
        await mergeLinkedEntries(sources, prefetched: [], parent: nil)
    }

    func resolveShelfCopies(of entry: LibraryEntry, sources: [MediaLibrary], shelfID: String?,
                            retaining previous: [MediaTitle]? = nil,
                            onResult: ([MediaTitle]) -> Void) async {
        let anchor = entry.title
        let cached: LibraryEntry?
        if let shelfID, case .linked(let group)? = includedLibraries.first(where: { $0.id == shelfID }) {
            cached = cachedLinkedPage(for: group)?.entries.first { $0.sources.contains { $0.id == anchor.id } }
        } else {
            cached = nil
        }
        let cachedSources = Dictionary((cached?.sources ?? []).map { ($0.library.id, $0) },
                                       uniquingKeysWith: { first, _ in first })
        await withTaskGroup(of: (Int, MediaTitle?).self) { tasks in
            for (index, library) in sources.enumerated() {
                tasks.addTask {
                    if let copy = cachedSources[library.id] { return (index, copy) }
                    do {
                        let matches = try await self.watchCopies(of: anchor, in: library)
                        return (index, matches.count == 1 ? matches.first : nil)
                    } catch {
                        return (index, previous?.first { $0.library.id == library.id })
                    }
                }
            }
            var copies = Array<MediaTitle?>(repeating: nil, count: sources.count)
            func publish() {
                var servers = Set(entry.sources.map(\.library.serverID))
                let additions = copies.compactMap { $0 }.filter {
                    anchor.item.type == "movie" || servers.insert($0.library.serverID).inserted
                }
                let entries = LinkedLibraryMatcher.recentEntries(from: [entry.sources],
                    including: additions, mergeMovieVersions: true)
                let matched = entries.first { $0.sources.contains { $0.id == anchor.id } }
                onResult(matched?.sources.filter { $0.id != anchor.id } ?? [])
            }
            for await (index, copy) in tasks {
                guard !Task.isCancelled else { return }
                guard let copy, isAvailable(copy.library) else { continue }
                copies[index] = copy
                if previous == nil { publish() }
            }
            if previous != nil && !Task.isCancelled { publish() }
        }
    }

    func missingLibrarySources(for entry: LibraryEntry) -> [MediaLibrary] {
        let kind: String
        switch entry.title.item.type {
        case "movie": kind = "movie"
        case "show", "season", "episode": kind = "show"
        default: return []
        }
        let known = Set(entry.availableLibraries.map(\.serverID))
        return includedLibrarySources.filter {
            $0.kind == kind && $0.isDemo == entry.title.library.isDemo && !known.contains($0.serverID)
        }
    }

    func destination(for library: MediaLibrary) -> LibraryDestination? {
        includedLibraries.first { destination in
            recentSources(for: destination).contains { $0.id == library.id }
        }
    }

    func watchlistLibraries(for item: WatchlistItem) -> [MediaLibrary] {
        includedLibrarySources.filter { $0.kind == item.libraryKind && $0.isDemo == item.isDemo }
    }

    func playbackOrder(_ copies: [MediaTitle]) -> [MediaTitle] {
        let providers = [.plex] + serverConnectionOrder.filter { $0 != .plex }
        return copies.filter { isAvailable($0.library) }.enumerated().sorted { lhs, rhs in
            let left = lhs.element.library
            let right = rhs.element.library
            let leftRank = left.serverID == defaultServerID ? -1 : providers.firstIndex(of: left.provider) ?? providers.count
            let rightRank = right.serverID == defaultServerID ? -1 : providers.firstIndex(of: right.provider) ?? providers.count
            return leftRank == rightRank ? lhs.offset < rhs.offset : leftRank < rightRank
        }.map(\.element)
    }

    func resolveWatchlist(_ item: WatchlistItem, in libraries: [MediaLibrary],
                          onResult: ([MediaTitle]) -> Void) async {
        await withTaskGroup(of: (Int, [MediaTitle]).self) { tasks in
            for (index, library) in libraries.enumerated() {
                tasks.addTask {
                    (index, (try? await self.watchlistCopies(of: item, in: library)) ?? [])
                }
            }
            var found = Array(repeating: [MediaTitle](), count: libraries.count)
            for await (index, copies) in tasks {
                guard !Task.isCancelled else { return }
                found[index] = copies.filter { isAvailable($0.library) }
                onResult(found.flatMap { $0 })
            }
            guard !Task.isCancelled else { return }
            watchlist.remember(found.flatMap { $0 }, for: item.id)
        }
    }

    private func watchlistCopies(of item: WatchlistItem, in library: MediaLibrary) async throws -> [MediaTitle] {
        let references = item.sources.filter { $0.libraryID == library.id }
        var known: [MediaTitle] = []
        for reference in references {
            do {
                let copy = try await title(id: reference.itemID, in: library)
                if item.matches(copy) { known.append(copy) }
            } catch {
                try Task.checkCancellation()
                if PlaybackAvailability.isUnreachable(error) { throw error }
            }
        }
        if !known.isEmpty { return known }
        guard !item.query.isEmpty else { return [] }

        let matches: [MediaTitle]
        if item.identity.type == "episode", let season = item.identity.season {
            matches = try await episodeCopies(in: library, series: item.query, season: season, include: { item.matches($0) })
        } else {
            matches = try await browseAll(library, parent: nil, search: item.query, include: { item.matches($0) })
        }
        // Within a library, do not guess between multiple matches for a saved title.
        return matches.count == 1 ? matches : []
    }

    private func bookmarkLibraries(_ bookmark: WatchBookmark) -> [MediaLibrary] {
        let included = includedLibrarySources
        return bookmark.sources.compactMap { reference in included.first { $0.id == reference.libraryID } }
    }

    func continueWatchingLibraries(_ bookmark: WatchBookmark) -> [MediaLibrary] {
        let included = includedLibrarySources
        let savedLibraries = Set(bookmark.sources.map(\.libraryID))
        let libraries = included.filter { savedLibraries.contains($0.id) }
        let kinds = Set(libraries.map(\.kind))
        return included.filter { kinds.contains($0.kind) }
    }

    func resumeTitle(_ source: WatchBookmark.Source) async throws -> MediaTitle {
        guard let library = libraries.first(where: { $0.id == source.libraryID }) else {
            throw LibrarySourceError.unavailable
        }
        if let cached = titles[library.id]?.first(where: { $0.item.id == source.itemID }) {
            return cached
        }
        return try await title(id: source.itemID, in: library)
    }

    func resolve(_ bookmark: WatchBookmark, onResult: ([MediaTitle]) -> Void) async {
        let includedIDs = Set(bookmarkLibraries(bookmark).map(\.id))
        let sources = bookmark.sources.filter { includedIDs.contains($0.libraryID) }
        var known = sources.compactMap { source -> (WatchBookmark.Source, MediaTitle)? in
            guard let title = watchShelfTitles[source], isAvailable(title.library) else { return nil }
            return (source, title)
        }
        for reference in sources where watchShelfTitles[reference] == nil {
            guard let library = libraries.first(where: { $0.id == reference.libraryID }),
                  let record = await homeDiskCache.read(MediaItem.Record.self,
                    key: ["watch-title", library.homeCacheNamespace, reference.itemID]),
                  !Task.isCancelled, isAvailable(library), let title = record.title(in: library) else { continue }
            known.append((reference, title))
        }
        var resolved: [MediaTitle] = []
        await resolve(sources, known: Dictionary(known, uniquingKeysWith: { first, _ in first })) { titles in
            resolved = titles
            if let first = titles.first {
                watchHistory.rememberEpisode(LibraryEntry(first, alternates: Array(titles.dropFirst())))
            }
            onResult(titles)
        }
        guard !Task.isCancelled else { return }
        await persistWatchShelfTitles(resolved)
    }

    private func persistWatchShelfTitles(_ titles: [MediaTitle]) async {
        for title in titles where isAvailable(title.library) {
            await homeDiskCache.write(title.item.record,
                                      key: ["watch-title", title.library.homeCacheNamespace, title.item.id])
        }
    }

    func resolveContinueWatching(_ bookmark: WatchBookmark, onResult: ([MediaTitle]) -> Void) async {
        var known: [MediaTitle] = []
        await resolve(bookmark) {
            known = $0
            onResult($0)
        }
        guard !Task.isCancelled, let anchor = known.first else { return }
        let knownServers = Set(known.map(\.library.serverID))
        let missing = continueWatchingLibraries(bookmark).filter {
            $0.kind == anchor.library.kind && $0.isDemo == anchor.library.isDemo &&
                !knownServers.contains($0.serverID)
        }
        let librariesByServer = Dictionary(grouping: missing, by: \.serverID)
        let serverOrder = librariesByServer.keys.sorted()
        var found: [String: MediaTitle] = [:]
        await withTaskGroup(of: (String, MediaTitle?).self) { tasks in
            for (server, libraries) in librariesByServer {
                tasks.addTask {
                    await (server, self.unambiguousWatchCopy(of: anchor, in: libraries))
                }
            }
            for await (server, copy) in tasks {
                guard !Task.isCancelled else { return }
                guard let copy, isAvailable(copy.library), isIncluded(copy.library) else { continue }
                found[server] = copy
                onResult(known + serverOrder.compactMap { found[$0] })
            }
        }
    }

    private func unambiguousWatchCopy(of anchor: MediaTitle, in libraries: [MediaLibrary]) async -> MediaTitle? {
        await withTaskGroup(of: [MediaTitle]?.self) { tasks in
            for library in libraries {
                tasks.addTask { try? await self.watchCopies(of: anchor, in: library) }
            }
            var copy: MediaTitle?
            for await matches in tasks {
                // Keep a single unambiguous item per server, even when libraries overlap.
                guard let matches else { return nil }
                guard let first = copy ?? matches.first else { continue }
                guard matches.allSatisfy({ $0.item.id == first.item.id }) else { return nil }
                copy = first
            }
            return copy
        }
    }

    func resolve(_ sources: [WatchBookmark.Source], known: [WatchBookmark.Source: MediaTitle] = [:],
                 onResult: ([MediaTitle]) -> Void) async {
        guard !Task.isCancelled else { return }
        var titles = sources.map { known[$0] }
        if !known.isEmpty { onResult(titles.compactMap { $0 }) }
        await withTaskGroup(of: (Int, MediaTitle?).self) { tasks in
            for (index, source) in sources.enumerated() where titles[index] == nil {
                tasks.addTask {
                    (index, try? await self.resumeTitle(source))
                }
            }
            for await (index, title) in tasks {
                guard !Task.isCancelled else { return }
                titles[index] = title
                onResult(titles.compactMap { $0 })
            }
        }
    }

    private func title(id: String, in library: MediaLibrary) async throws -> MediaTitle {
        switch library {
        case .plex(let source):
            let item = try await client.details(id: id, in: source)
            return MediaTitle(PlexClient.Title(item: item, library: source))
        case .jellyfin(let source):
            return MediaTitle(try await jellyfin.details(id: id, account: source.account), library: source)
        case .emby(let source):
            return MediaTitle(try await emby.details(id: id, account: source.account), library: source)
        }
    }

    func parentSeries(of sources: [MediaTitle]) async -> LibraryEntry? {
        let candidates = sources.filter { isAvailable($0.library) && $0.item.isSeriesChild }
        return await withTaskGroup(of: (Int, MediaTitle?).self) { tasks in
            for (index, source) in candidates.enumerated() {
                tasks.addTask { (index, try? await self.resolveParentSeries(of: source)) }
            }
            var titles = [MediaTitle?](repeating: nil, count: candidates.count)
            for await (index, title) in tasks {
                guard !Task.isCancelled else { return nil }
                if let title, isAvailable(title.library) { titles[index] = title }
            }
            let matches = titles.compactMap { $0 }
            guard let primary = matches.first else { return nil }
            return LibraryEntry(primary, alternates: Array(matches.dropFirst()))
        }
    }

    private func resolveParentSeries(of source: MediaTitle) async throws -> MediaTitle? {
        let library = source.library
        var item = source.item
        if item.seriesID?.isEmpty != false, item.series?.isEmpty != false {
            item = try await details(for: source)
        }
        if let id = item.seriesID, !id.isEmpty {
            let series = try await title(id: id, in: library)
            return series.item.type == "show" ? series : nil
        }
        guard let name = item.series, !name.isEmpty else { return nil }
        let matches = try await searchSeries(in: library, series: name, include: {
            $0.item.type == "show" && LinkedLibraryMatcher.matchesSeriesName($0.item.title, name)
        })
        return matches.count == 1 ? matches.first : nil
    }

    func generatePIN() async throws -> PlexClient.PIN { try await client.createPIN() }

    func finishLink(_ pin: PlexClient.PIN) async throws {
        let period = Double(max(1, pin.expiresIn ?? 120))
        let deadline = Date().addingTimeInterval(period)
        while Date() < deadline {
            try await Task.sleep(for: .seconds(1))
            guard !retired else { throw CancellationError() }
            if let token = try await client.check(pin).authToken, !token.isEmpty {
                try Task.checkCancellation()
                guard !retired else { throw CancellationError() }
                try PlexToken.store(token)
                plexLinked = true
                plexConnectionRevision += 1
                updateServerConnectionOrder(adding: [.plex])
                return
            }
        }
        try Task.checkCancellation()
        guard !retired else { throw CancellationError() }
        MediaServerDiagnostics.shared.record(provider: .plex, activity: .init(.pair), failure: .plexLinkExpired)
        throw PlexError.expired
    }

    func disconnectPlex() throws {
        try PlexToken.remove()
        watchHistory.removePlexSources()
        plexLinked = false
        updateServerConnectionOrder()
        plexConnectionRevision += 1
        loadingPlex = false
        replaceLibraries(for: .plex, with: [])
        clearArtwork(for: .plex)
        plexError = nil
        plexDiscoveryNeedsRetry = false
    }

    func connectJellyfin(server: String, username: String, password: String) async throws {
        let account = try await jellyfin.connect(server: server, username: username, password: password)
        do {
            try Task.checkCancellation()
            guard !retired else { throw CancellationError() }
            try MediaServerAccountStore.jellyfin.store(account)
        } catch {
            Task { try? await jellyfin.logout(account) }
            throw error
        }
        if jellyfinAccount != account {
            if jellyfinAccount?.token != account.token { sharedServerSignIns.remove(MediaProvider.jellyfin.rawValue) }
            replaceLibraries(for: .jellyfin, with: [])
            clearArtwork(for: .jellyfin)
        }
        loadingJellyfin = false
        jellyfinAccount = account
        updateServerConnectionOrder(adding: [.jellyfin])
    }

    func disconnectJellyfin() throws {
        let account = jellyfinAccount
        try MediaServerAccountStore.jellyfin.remove()
        let shared = sharedServerSignIns.remove(MediaProvider.jellyfin.rawValue) != nil
        jellyfinAccount = nil
        updateServerConnectionOrder()
        loadingJellyfin = false
        replaceLibraries(for: .jellyfin, with: [])
        clearArtwork(for: .jellyfin)
        jellyfinError = nil
        if let account, !shared { Task { try? await jellyfin.logout(account) } }
    }

    func connectEmby(server: String, username: String, password: String) async throws {
        let account = try await emby.connect(server: server, username: username, password: password)
        do {
            try Task.checkCancellation()
            guard !retired else { throw CancellationError() }
            try MediaServerAccountStore.emby.store(account)
        } catch {
            Task { try? await emby.logout(account) }
            throw error
        }
        if embyAccount != account {
            if embyAccount?.token != account.token { sharedServerSignIns.remove(MediaProvider.emby.rawValue) }
            replaceLibraries(for: .emby, with: [])
            clearArtwork(for: .emby)
        }
        loadingEmby = false
        embyAccount = account
        updateServerConnectionOrder(adding: [.emby])
    }

    func disconnectEmby() throws {
        let account = embyAccount
        try MediaServerAccountStore.emby.remove()
        let shared = sharedServerSignIns.remove(MediaProvider.emby.rawValue) != nil
        embyAccount = nil
        updateServerConnectionOrder()
        loadingEmby = false
        replaceLibraries(for: .emby, with: [])
        clearArtwork(for: .emby)
        embyError = nil
        if let account, !shared { Task { try? await emby.logout(account) } }
    }

    func details(for title: MediaTitle) async throws -> MediaItem {
        switch (title.library, title.item.record) {
        case (.plex(let library), .plex(let item)):
            return MediaItem(try await client.details(for: PlexClient.Title(item: item, library: library)))
        case (.jellyfin(let library), .server(let item)):
            return MediaItem(try await jellyfin.details(item, account: library.account))
        case (.emby(let library), .server(let item)):
            return MediaItem(try await emby.details(item, account: library.account))
        default:
            throw JellyfinError.invalidResponse
        }
    }

    func playThemeMusic(for entry: LibraryEntry, on player: BrowsingThemePlayer) async {
        if await playKnownTheme(for: entry, on: player) { return }
        let item = entry.title.item
        guard !Task.isCancelled, !retired, !entry.title.library.isDemo,
              item.type == "show" || item.isSeriesChild else { return }
        let knownServers = Set(entry.availableLibraries.map(\.serverID))
        let libraries = includedLibrarySources.filter {
            $0.provider == .plex && $0.kind == "show" && !knownServers.contains($0.serverID)
        }
        guard !libraries.isEmpty else { return }
        let series = item.isSeriesChild ? (try? await resolveParentSeries(of: entry.title)) : entry.title
        guard let series, !Task.isCancelled else { return }
        var copies: [MediaTitle] = []
        await resolveShelfCopies(of: LibraryEntry(series), sources: libraries, shelfID: nil) { copies = $0 }
        guard let first = copies.first, !Task.isCancelled else { return }
        _ = await playKnownTheme(for: LibraryEntry(first, alternates: Array(copies.dropFirst())), on: player)
    }

    private func playKnownTheme(for entry: LibraryEntry, on player: BrowsingThemePlayer) async -> Bool {
        for source in playbackOrder(entry.sources) where !source.library.isDemo {
            guard !retired, !Task.isCancelled else { return false }
            let item: MediaItem
            if source.item.isSeriesChild, source.item.seriesID == nil {
                item = (try? await details(for: source)) ?? source.item
            } else {
                item = source.item
            }
            guard !retired, !Task.isCancelled, isAvailable(source.library),
                  let id = item.isSeriesChild ? item.seriesID : item.id else { continue }
            let data: Data?
            switch source.library {
            case .plex(let library):
                let path: String?
                switch item.type {
                case "season": path = item.plex?.parentTheme
                case "episode": path = item.plex?.grandparentTheme
                default: path = item.plex?.theme
                }
                data = try? await client.themeMusic(id: id, preferredPath: path, in: library)
            case .jellyfin(let library):
                data = try? await jellyfin.themeMusic(id: id, account: library.account)
            case .emby(let library):
                data = try? await emby.themeMusic(id: id, account: library.account)
            }
            guard !retired, !Task.isCancelled else { return false }
            if let data, isAvailable(source.library), player.play(data) { return true }
        }
        return false
    }

    func setPreferredArtworkServer(_ serverID: String) {
        preferredArtworkServer = serverID
        defaults.set(serverID, forKey: "riftPreferredArtworkServer")
    }

    func setTMDBArtwork(_ enabled: Bool) {
        guard usesTMDBArtwork != enabled else { return }
        usesTMDBArtwork = enabled
        defaults.set(enabled, forKey: "riftUsesTMDBArtwork")
        invalidateTMDBArtwork()
    }

    func reloadTMDBToken() {
        let saved = MediaServerAccountStore.trailerToken.loadValue(String.self)
        guard saved != tmdbToken else { return }
        tmdbToken = saved
        invalidateTMDBArtwork()
    }

    private func invalidateTMDBArtwork() {
        tmdbArtworkRevision = UUID()
        tmdbArtworkMisses.removeAllObjects()
        cancelArtworkFlights { $0.provider == nil }
    }

    func setDefaultServer(_ serverID: String) {
        defaultServerID = serverID
        defaults.set(serverID, forKey: "riftDefaultServer")
    }

    private func updateServerConnectionOrder(adding providers: [MediaProvider] = []) {
        let connected: Set<MediaProvider> = Set(([plexLinked ? .plex : nil, jellyfinAccount != nil ? .jellyfin : nil,
                                                 embyAccount != nil ? .emby : nil] as [MediaProvider?]).compactMap { $0 })
        var seen = Set<MediaProvider>()
        let order = (serverConnectionOrder + providers + MediaProvider.allCases)
            .filter { connected.contains($0) && seen.insert($0).inserted }
        guard order != serverConnectionOrder else { return }
        serverConnectionOrder = order
        defaults.set(order.map(\.rawValue), forKey: "riftServerConnectionOrder")
    }

    func artworkRequest(for entry: LibraryEntry, item: MediaItem? = nil, seriesPoster: Bool = false) -> MediaArtworkRequest {
        var sources = entry.sources
        let tmdbRevision = usesTMDBArtwork && hasTMDBToken ? tmdbArtworkRevision : nil
        if let item, item.artwork != entry.title.item.artwork || item.backdrops != entry.title.item.backdrops ||
            item.artworkPaths(for: .titleLogo) != entry.title.item.artworkPaths(for: .titleLogo) ||
            (tmdbRevision != nil && LinkedLibraryMatcher.externalIDs(for: item) != LinkedLibraryMatcher.externalIDs(for: entry.title.item)) ||
            (item.type == "episode" && item.seriesID != entry.title.item.seriesID) {
            sources.insert(MediaTitle(item: item, library: entry.title.library), at: 0)
        }
        let artworkServerID = preferredArtworkServer.isEmpty ? defaultServerID : preferredArtworkServer
        let preferred = sources.filter { $0.library.serverID == artworkServerID }
        let others = sources.filter { $0.library.serverID != artworkServerID }
        let seriesLibraries = seriesPoster && preferred.isEmpty && !artworkServerID.isEmpty
            ? includedLibrarySources.filter {
                $0.serverID == artworkServerID && $0.kind == "show" && $0.isDemo == entry.title.library.isDemo
            } : []
        return MediaArtworkRequest(sources: preferred + others.filter { $0.library.provider == .plex }
            + others.filter { $0.library.provider != .plex }, tmdbRevision: tmdbRevision,
            seriesPoster: seriesPoster, preferredSeriesLibraries: seriesLibraries)
    }

    func backdrop(for title: MediaTitle, item: MediaItem) async -> UIImage? {
        await artwork(for: artworkRequest(for: LibraryEntry(title), item: item), kind: .backdrop)
    }

    private func playbackThumbnail(for title: MediaTitle, item: MediaItem) async -> UIImage? {
        if item.isSeriesChild {
            let request = artworkRequest(for: LibraryEntry(title), item: item, seriesPoster: true)
            return await artwork(for: request, kind: .thumbnail)
        }
        let paths = [item.playbackThumbnail, title.item.playbackThumbnail, item.artwork, title.item.artwork]
        var tried = Set<String>()
        for path in paths.compactMap({ $0 }) where !path.isEmpty && tried.insert(path).inserted {
            if Task.isCancelled { return nil }
            if let image = await artwork(for: title.library, path: path, kind: .poster) { return image }
        }
        return nil
    }

    func artwork(for request: MediaArtworkRequest, kind: MediaArtworkKind) async -> UIImage? {
        if request.seriesPoster { return await seriesPoster(for: request, kind: kind) }
        var tried = Set<[String]>()
        for source in request.sources {
            for path in source.item.artworkPaths(for: kind) where !path.isEmpty && tried.insert([source.library.serverID, path]).inserted {
                if Task.isCancelled { return nil }
                if let image = await artwork(for: source.library, path: path, kind: kind) { return image }
            }
        }
        if kind != .titleLogo, let image = await tmdbArtwork(for: request, kind: kind) { return image }
        if kind.isBackdrop { return await artwork(for: request, kind: .poster) }
        return nil
    }

    private func seriesPoster(for request: MediaArtworkRequest, kind: MediaArtworkKind) async -> UIImage? {
        var shows: [MediaTitle] = []
        if !request.preferredSeriesLibraries.isEmpty,
           let known = await parentSeries(of: request.sources) {
            shows = known.sources
            if let preferred = await unambiguousWatchCopy(of: known.title, in: request.preferredSeriesLibraries),
               let path = preferred.item.artwork, !path.isEmpty,
               let image = await artwork(for: preferred.library, path: path, kind: kind) {
                return image
            }
        }
        var tried = Set<[String]>()
        for source in request.sources {
            guard !Task.isCancelled else { return nil }
            let path = source.item.seriesPosterPath
            if let path, tried.insert([source.library.serverID, path]).inserted,
               let image = await artwork(for: source.library, path: path, kind: kind) {
                return image
            }
            // Plex episodes may omit the show poster path. Fetch the show itself in that case.
            guard path == nil || source.library.provider == .plex else { continue }
            let show: MediaTitle?
            if let known = shows.first(where: { $0.library.id == source.library.id && $0.item.id == source.item.seriesID }) {
                show = known
            } else {
                show = try? await resolveParentSeries(of: source)
                if let show { shows.append(show) }
            }
            if let show, let path = show.item.artwork, !path.isEmpty, tried.insert([show.library.serverID, path]).inserted,
               let image = await artwork(for: show.library, path: path, kind: kind) {
                return image
            }
        }
        guard request.tmdbRevision != nil else { return nil }
        if shows.isEmpty { shows = await parentSeries(of: request.sources)?.sources ?? [] }
        return await tmdbArtwork(for: MediaArtworkRequest(sources: shows, tmdbRevision: request.tmdbRevision,
                                                           seriesPoster: false, preferredSeriesLibraries: []), kind: kind)
    }

    func titleLogo(for request: MediaArtworkRequest, resolveShowMetadata: Bool) async -> UIImage? {
        if let image = await artwork(for: request, kind: .titleLogo) { return image }
        var tried = Set<[String]>()
        for source in request.sources {
            guard !Task.isCancelled else { return nil }
            guard case .plex(let library) = source.library else { continue }
            let seriesID = source.item.type == "episode" ? source.item.seriesID : nil
            let showID = resolveShowMetadata && source.item.type == "show" &&
                source.item.artworkPaths(for: .titleLogo).isEmpty ? source.item.id : nil
            guard let id = seriesID ?? showID, tried.insert([library.id, id]).inserted else { continue }
            if let item = try? await client.details(id: id, title: source.item.series ?? source.item.title, in: library),
               let path = item.clearLogo,
               let image = await artwork(for: source.library, path: path, kind: .titleLogo) {
                return image
            }
        }
        return nil
    }

    private func artwork(for library: MediaLibrary, path: String, kind: MediaArtworkKind) async -> UIImage? {
        guard !Task.isCancelled, isAvailable(library) else { return nil }
        if kind == .thumbnail,
           let ready = artworkCache.object(forKey: sourceArtworkKey(library, path: path, kind: .poster) as NSString) {
            return ready
        }
        let key = sourceArtworkKey(library, path: path, kind: kind)
        let image = await loadArtwork(key, provider: library.provider) {
            await self.fetchArtwork(for: library, path: path, kind: kind)
        }
        return !Task.isCancelled && isAvailable(library) ? image : nil
    }

    private func sourceArtworkKey(_ library: MediaLibrary, path: String, kind: MediaArtworkKind) -> String {
        [kind.rawValue, library.id, library.base.absoluteString, path].joined(separator: "\u{0}")
    }

    func preparedHomePoster(for request: MediaArtworkRequest) -> UIImage? {
        for source in request.sources {
            for path in source.item.artworkPaths(for: .poster) {
                let key = sourceArtworkKey(source.library, path: path, kind: .poster)
                if let image = artworkCache.object(forKey: key as NSString) { return image }
            }
        }
        return nil
    }

    private func tmdbArtwork(for request: MediaArtworkRequest, kind: MediaArtworkKind) async -> UIImage? {
        guard !Task.isCancelled, usesTMDBArtwork, request.tmdbRevision == tmdbArtworkRevision,
              let tmdbToken, let lookup = TMDBArtworkLookup(sources: request.sources) else { return nil }
        let sizeKind = kind == .thumbnail ? MediaArtworkKind.poster : kind
        let key = ["tmdb", tmdbArtworkRevision.uuidString, sizeKind.rawValue, lookup.cacheKey].joined(separator: "\u{0}")
        if let retryAfter = tmdbArtworkMisses.object(forKey: key as NSString), retryAfter.timeIntervalSinceNow > 0 { return nil }
        let image = await loadArtwork(key, provider: nil) {
            do {
                if let url = try await lookup.imageURL(using: TMDBAPI(token: tmdbToken), backdrop: sizeKind.isBackdrop,
                                                        large: sizeKind == .detailBackdrop) {
                    let request = URLRequest(url: url, timeoutInterval: 8)
                    let (data, response) = try await self.tmdbImages.data(for: request, maximumBytes: 8 * 1024 * 1024)
                    if (response as? HTTPURLResponse)?.statusCode == 200,
                       let image = await ArtworkDecoder.shared.decode(data, maxPixelSize: max(sizeKind.width, sizeKind.height)) {
                        return image
                    }
                }
            } catch { }
            if !Task.isCancelled {
                self.tmdbArtworkMisses.setObject(Date.now.addingTimeInterval(120) as NSDate, forKey: key as NSString)
            }
            return nil
        }
        return !Task.isCancelled && request.tmdbRevision == tmdbArtworkRevision ? image : nil
    }

    private func loadArtwork(_ key: String, provider: MediaProvider?,
                             fetch: @escaping @MainActor () async -> UIImage?) async -> UIImage? {
        if let cached = artworkCache.object(forKey: key as NSString) { return cached }

        let waiter = UUID()
        let image: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                if artworkFlights[key] != nil {
                    artworkFlights[key]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = Task { [weak self] in
                    guard let self else { return }
                    let image = await fetch()
                    finishArtwork(key, id: id, image: image)
                }
                artworkFlights[key] = ArtworkFlight(id: id, provider: provider, task: task,
                                                    waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { @MainActor in self.cancelArtwork(key, waiter: waiter) }
        }
        return image
    }

    private func fetchArtwork(for library: MediaLibrary, path: String, kind: MediaArtworkKind) async -> UIImage? {
        let cacheKey = ["artwork", library.homeCacheNamespace, kind.rawValue, path]
        let pixelSize = max(kind.width, kind.height)
        var stored = await homeDiskCache.readData(key: cacheKey)
        if stored == nil && kind == .thumbnail {
            stored = await homeDiskCache.readData(key: ["artwork", library.homeCacheNamespace, MediaArtworkKind.poster.rawValue, path])
        }
        if let stored, !Task.isCancelled,
           let image = await ArtworkDecoder.shared.decode(stored, maxPixelSize: pixelSize) {
            return image
        }
        guard !Task.isCancelled, isAvailable(library) else { return nil }
        let data: Data?
        switch library {
        case .plex(let source): data = try? await client.artwork(at: path, in: source, kind: kind)
        case .jellyfin(let source): data = try? await jellyfin.artwork(path, account: source.account, kind: kind)
        case .emby(let source): data = try? await emby.artwork(path, account: source.account, kind: kind)
        }
        guard let data, !Task.isCancelled,
              let image = await ArtworkDecoder.shared.decode(data, maxPixelSize: pixelSize),
              !Task.isCancelled, isAvailable(library) else { return nil }
        await homeDiskCache.writeData(data, key: cacheKey)
        return image
    }

    private func finishArtwork(_ key: String, id: UUID, image: UIImage?) {
        guard artworkFlights[key]?.id == id, let flight = artworkFlights.removeValue(forKey: key) else { return }
        if let image {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            artworkCache.setObject(image, forKey: key as NSString, cost: cost)
        }
        for continuation in flight.waiters.values { continuation.resume(returning: image) }
    }

    private func cancelArtwork(_ key: String, waiter: UUID) {
        guard let continuation = artworkFlights[key]?.waiters.removeValue(forKey: waiter) else { return }
        if artworkFlights[key]?.waiters.isEmpty == true {
            artworkFlights.removeValue(forKey: key)?.task.cancel()
        }
        continuation.resume(returning: nil)
    }

    private func clearArtwork(for provider: MediaProvider? = nil) {
        artworkCache.removeAllObjects()
        cancelArtworkFlights { provider == nil || $0.provider == provider }
    }

    private func cancelArtworkFlights(matching matches: (ArtworkFlight) -> Bool) {
        let affected = artworkFlights.filter { matches($0.value) }
        for (key, flight) in affected {
            artworkFlights[key] = nil
            flight.task.cancel()
            for continuation in flight.waiters.values { continuation.resume(returning: nil) }
        }
    }

    func playback(for title: MediaTitle, details: MediaItem?,
                  preferences: PlaybackPreferences = .init(), applyTrackDefaults: Bool = true) async throws -> Clip {
        guard isAvailable(title.library) else { throw LibrarySourceError.unavailable }
        var preferences = preferences
        if applyTrackDefaults {
            preferences.languages = PlaybackLanguages(defaults: defaults)
            preferences.audioPreset = defaults.string(forKey: PlaybackAudioPreset.defaultsKey)
                .flatMap(PlaybackAudioPreset.init(rawValue:)) ?? .automatic
        }
        #if os(tvOS)
        preferences.avoidTrueHD = defaults.object(forKey: PlaybackAudioPreset.avoidTrueHDKey) as? Bool ?? true
        #endif
        var clip: Clip
        switch (title.library, title.item.record) {
        case (.plex(let library), .plex(let item)):
            clip = try await client.playback(for: PlexClient.Title(item: item, library: library),
                                             details: details?.plex, preferences: preferences)
        case (.jellyfin(let library), .server(let item)):
            clip = try await jellyfin.playback(details?.serverItem ?? item, account: library.account, preferences: preferences)
        case (.emby(let library), .server(let item)):
            clip = try await emby.playback(details?.serverItem ?? item, account: library.account, preferences: preferences)
        default:
            throw JellyfinError.invalidResponse
        }
        clip.information = playbackInformation(for: title, item: details ?? title.item)
        clip.languages = preferences.languages
        if clip.streams.contains(where: { $0.route != nil }) {
            clip.configure = { [weak self] options in
                guard let self else { throw LibrarySourceError.unavailable }
                return try await self.playback(for: title, details: details, preferences: options)
            }
        }
        return clip
    }

    private func playbackInformation(for title: MediaTitle, item: MediaItem) -> PlaybackInformation {
        var metadata: [String] = []
        if item.type == "episode", let season = item.parentIndex, let episode = item.index {
            metadata.append("Season \(season) · Episode \(episode)")
        }
        if let year = item.year { metadata.append(String(year)) }
        metadata += item.genres.prefix(2)
        let duration = item.duration.flatMap { $0 > 0 ? Double($0) / 1_000 : nil }
        return PlaybackInformation(subtitle: metadata.joined(separator: " · "), summary: item.summary,
                                   duration: duration, contentRating: item.contentRating ?? title.item.contentRating,
                                   thumbnail: { [weak self] in
            await self?.playbackThumbnail(for: title, item: item)
        }, backdrop: { [weak self] in
            await self?.backdrop(for: title, item: item)
        })
    }

    func attachWatchPlayback(to clip: inout Clip, for entry: LibraryEntry,
                             resumeSource: WatchBookmark.ResumeSource? = nil) {
        clip.saveProgress = { [weak self] position in
            self?.recordWatchPosition(position, for: entry, resumeSource: resumeSource)
        }
        clip.watchPlayback = { [weak self] id, active in
            self?.setWatchPlayback(active, id: id, for: entry)
        }
        if entry.title.item.type == "episode" {
            clip.findNextEpisode = { [weak self] serverID in
                try await self?.findNextEpisode(after: entry, serverID: serverID)
            }
        }
    }

    private func findNextEpisode(after entry: LibraryEntry, serverID: String?) async throws -> UpNextEpisode? {
        let completedAt = Date()
        let sources = entry.sources.filter { isAvailable($0.library) }
        let preferred = serverID ?? defaultServerID
        let ordered = sources.filter { $0.library.serverID == preferred }
            + sources.filter { $0.library.serverID != preferred }
        var failure: Error?
        var checkedSeries = false
        for current in ordered {
            try Task.checkCancellation()
            do {
                if let next = try await nextUnwatchedEpisode(after: current, alternatives: sources.map(\.library)) {
                    if !retired { watchHistory.suggestNextEpisode(next, at: completedAt) }
                    return UpNextEpisode(title: next.title.displayName, subtitle: next.title.item.episodeNumber?.label) { [weak self] in
                        guard let self else { throw LibrarySourceError.unavailable }
                        return try await self.playEpisode(next)
                    }
                }
                // A reachable copy can have fewer seasons than another copy.
                checkedSeries = true
            } catch {
                try Task.checkCancellation()
                failure = error
            }
        }
        if !checkedSeries, let failure { throw failure }
        return nil
    }

    private func nextUnwatchedEpisode(after current: MediaTitle, alternatives: [MediaLibrary]) async throws -> LibraryEntry? {
        let library = current.library
        guard let number = current.item.episodeNumber else { return nil }
        let show: MediaTitle
        if let seriesID = current.item.seriesID, !seriesID.isEmpty {
            show = try await title(id: seriesID, in: library)
            guard show.item.type == "show" else { return nil }
        } else if let name = current.item.series {
            let matches = try await browseAll(library, parent: nil, search: name, include: {
                $0.item.type == "show" && LinkedLibraryMatcher.matchesSeriesName($0.item.title, name)
            })
            guard matches.count == 1, let matched = matches.first else { return nil }
            show = matched
        } else {
            return nil
        }

        let children = try await browseAll(library, parent: show)
        let flatEpisodes = Dictionary(grouping: children.filter { $0.item.episodeNumber != nil }) {
            $0.item.episodeNumber?.season ?? -1
        }
        let seasonFolders = Dictionary(grouping: children.filter { $0.item.type == "season" && $0.item.index != nil }) {
            $0.item.index ?? -1
        }
        let seasons = Set(flatEpisodes.keys).union(seasonFolders.keys).filter { $0 >= number.season }.sorted()
        for season in seasons {
            var episodes = flatEpisodes[season] ?? []
            for folder in seasonFolders[season] ?? [] {
                episodes += try await browseAll(library, parent: folder)
            }
            var seen = Set<String>()
            let later = episodes.compactMap { episode -> (EpisodeNumber, MediaTitle)? in
                guard let candidate = episode.item.episodeNumber, candidate > number, candidate.season == season,
                      seen.insert(episode.id).inserted else { return nil }
                return (candidate, episode)
            }.sorted { ($0.0, $0.1.id) < ($1.0, $1.1.id) }
            for (_, episode) in later {
                try Task.checkCancellation()
                let primary = LibraryEntry(episode)
                guard !wasWatched(primary) else { continue }
                let otherCopies = await resolveNextEpisodeCopies(of: episode, in: alternatives)
                try Task.checkCancellation()
                let entry = LibraryEntry(episode, alternates: otherCopies)
                if !wasWatched(entry) { return entry }
            }
        }
        return nil
    }

    private func resolveNextEpisodeCopies(of episode: MediaTitle, in libraries: [MediaLibrary]) async -> [MediaTitle] {
        var servers: Set<String> = [episode.library.serverID]
        let alternatives = libraries.filter { isAvailable($0) && servers.insert($0.serverID).inserted }
        return await withTaskGroup(of: (Int, MediaTitle?).self) { tasks in
            for (index, library) in alternatives.enumerated() {
                tasks.addTask {
                    let copies = try? await self.watchCopies(of: episode, in: library)
                    return (index, copies?.count == 1 ? copies?.first : nil)
                }
            }
            var found = Array<MediaTitle?>(repeating: nil, count: alternatives.count)
            for await (index, copy) in tasks { found[index] = copy }
            return found.compactMap { $0 }
        }
    }

    private func wasWatched(_ entry: LibraryEntry) -> Bool {
        isWatched(entry)
    }

    func playContinueWatching(_ bookmark: WatchBookmark) async throws -> Clip {
        // Use an existing download even if the linked server can’t be reached.
        let references = Set(bookmark.sources)
        if let download = downloads.ready.first(where: { !references.isDisjoint(with: $0.sources) }),
           var clip = offlineClip(for: download) {
            clip.resumeAt = bookmark.position.resumeAt
            return clip
        }

        var resolved: [MediaTitle] = []
        await resolve(bookmark) { resolved = $0 }
        try Task.checkCancellation()
        guard let current = continueWatchingBookmarks.first(where: { $0.id == bookmark.id }) else {
            throw LibrarySourceError.unavailable
        }
        let candidates = playbackOrder(resolved)
        let lastSource = current.resumeSource?.source
        guard let first = candidates.first(where: { WatchBookmark.Source($0) == lastSource }) ?? candidates.first else {
            throw LibrarySourceError.unavailable
        }
        let entry = LibraryEntry(first, alternates: candidates.filter { $0.id != first.id })
        let position = latestWatchState(for: entry, bookmark: current)?.position ?? current.position
        guard position.completed != true else { throw LibrarySourceError.unavailable }
        return try await playEpisode(entry, resumeAt: position.resumeAt, tryAlternates: true)
    }

    var externalResumeBookmark: WatchBookmark? {
        let downloads = Set(downloads.ready.flatMap(\.sources))
        let candidates = watchHistory.bookmarks.filter {
            $0.isInContinueWatching && !downloads.isDisjoint(with: $0.sources)
        }
        return (continueWatchingBookmarks + candidates).max { lhs, rhs in
            let left = (lhs.position.resumeAt > 0 ? 1 : 0, lhs.continueWatchingDate)
            let right = (rhs.position.resumeAt > 0 ? 1 : 0, rhs.continueWatchingDate)
            return left < right
        }
    }

    #if os(tvOS)
    func publishTopShelf(_ items: [RiftTopShelfStore.Item]) async {
        guard !Task.isCancelled, let directory = RiftTopShelfStore.directory else { return }
        let changed = (try? RiftTopShelfStore.write(items, to: directory)) == true
        let files = FileManager.default
        let placeholder = RiftTopShelfStore.placeholder(in: directory)
        if !items.isEmpty && !files.fileExists(atPath: placeholder.path()) {
            let size = CGSize(width: 320, height: 480)
            let renderer = UIGraphicsImageRenderer(size: size)
            let image = renderer.image { context in
                UIColor(white: 0.14, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIImage(systemName: "film")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: 128, y: 208, width: 64, height: 64))
            }
            try? image.jpegData(compressionQuality: 0.8)?.write(to: placeholder, options: .atomic)
        }
        if changed { TVTopShelfContentProvider.topShelfContentDidChange() }
        for item in items {
            let poster = RiftTopShelfStore.poster(for: item.id, in: directory)
            guard !Task.isCancelled else { return }
            guard !files.fileExists(atPath: poster.path()),
                  let bookmark = continueWatchingBookmarks.first(where: { $0.id == item.id }) else { continue }
            var titles: [MediaTitle] = []
            await resolve(bookmark) { titles = $0 }
            guard !Task.isCancelled, let first = titles.first else { continue }
            let entry = LibraryEntry(first, alternates: Array(titles.dropFirst()))
            if let image = await artwork(for: artworkRequest(for: entry), kind: .poster),
               !Task.isCancelled, let jpeg = image.jpegData(compressionQuality: 0.82) {
                try? jpeg.write(to: poster, options: .atomic)
                TVTopShelfContentProvider.topShelfContentDidChange()
            }
        }
    }
    #elseif os(iOS)
    func publishContinueWatchingWidget(_ items: [ContinueWatchingSnapshot.Item]) async {
        guard !retired, !Task.isCancelled else { return }
        let previous = ContinueWatchingSnapshot.load()
        var snapshot = items.map { item in
            var item = item
            item.poster = previous.first { $0.id == item.id }?.poster
            return item
        }
        if (try? ContinueWatchingSnapshot.write(snapshot)) == true {
            WidgetCenter.shared.reloadTimelines(ofKind: ContinueWatchingSnapshot.kind)
        }

        let bookmarks = continueWatchingBookmarks
        for index in snapshot.indices where snapshot[index].poster == nil {
            guard !retired, !Task.isCancelled else { return }
            guard let bookmark = bookmarks.first(where: { $0.id == snapshot[index].id }) else { continue }
            var titles: [MediaTitle] = []
            await resolve(bookmark) { titles = $0 }
            guard !retired, !Task.isCancelled else { return }
            guard let primary = titles.first else { continue }
            let entry = LibraryEntry(primary, alternates: Array(titles.dropFirst()))
            guard let image = await artwork(for: artworkRequest(for: entry), kind: .poster) else { continue }
            guard !retired, !Task.isCancelled else { return }
            let scale = min(240 / image.size.width, 360 / image.size.height, 1)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let thumbnail = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            snapshot[index].poster = thumbnail.jpegData(compressionQuality: 0.82)
        }
        if !retired, !Task.isCancelled, (try? ContinueWatchingSnapshot.write(snapshot)) == true {
            WidgetCenter.shared.reloadTimelines(ofKind: ContinueWatchingSnapshot.kind)
        }
    }
    #endif

    private func playEpisode(_ entry: LibraryEntry, resumeAt: Double? = nil, tryAlternates: Bool = false) async throws -> Clip {
        if let download = downloads.item(matching: entry), var local = offlineClip(for: download) {
            if let resumeAt { local.resumeAt = resumeAt }
            local.findNextEpisode = { [weak self] _ in
                try await self?.findNextEpisode(after: entry, serverID: entry.title.library.serverID)
            }
            return local
        }
        let candidates = entry.sources.map { source in
            PlaybackSource(serverID: source.library.serverID, name: source.library.playbackSourceName) {
                try await self.playback(for: source, details: nil)
            }
        }
        var clip = try await PlaybackSource.prepare(candidates, afterFailure: tryAlternates) { _ in }
        if let position = resumeAt ?? watchHistory.bookmark(for: entry)?.position.resumeAt { clip.resumeAt = position }
        let preferred = entry.sources.first { $0.library.serverID == clip.serverID } ?? entry.title
        let selection = WatchBookmark.ResumeSource(source: .init(preferred), selectedAt: .now)
        attachWatchPlayback(to: &clip, for: entry, resumeSource: selection)
        return clip
    }

    private func downloadedEpisodeInfo(_ entry: LibraryEntry, item: MediaItem) -> OfflineDownload.Episode? {
        guard let number = item.episodeNumber else { return nil }
        let series = entry.sources.compactMap { source -> WatchBookmark.Source? in
            let metadata = source.id == entry.title.id ? item : source.item
            guard let id = metadata.seriesID, !id.isEmpty else { return nil }
            return .init(library: source.library, itemID: id)
        }
        guard !series.isEmpty else { return nil }
        return .init(number: number, series: series, wasWatched: wasWatched(entry) || item.watchState?.played == true)
    }

    private func nextDownloadedEpisode(after item: OfflineDownload) -> UpNextEpisode? {
        guard let episode = item.episode else { return nil }
        let series = Set(episode.series)
        let candidates = downloads.ready.compactMap { candidate -> (EpisodeNumber, OfflineDownload)? in
            guard let next = candidate.episode, next.number > episode.number,
                  !series.isDisjoint(with: next.series), downloads.videoURL(for: candidate) != nil else { return nil }
            let watched = watchHistory.bookmark(for: candidate.sources)?.state?.played ?? next.wasWatched
            return watched ? nil : (next.number, candidate)
        }
        guard let (number, next) = candidates.min(by: {
            ($0.0, $0.1.created) < ($1.0, $1.1.created)
        }) else { return nil }
        return UpNextEpisode(title: next.name, subtitle: number.label) { [weak self] in
            guard let clip = self?.offlineClip(for: next) else { throw OfflineDownloadError.missing }
            return clip
        }
    }

    func download(_ entry: LibraryEntry, details: MediaItem? = nil) {
        guard entry.title.item.type == "movie" || entry.title.item.type == "episode",
              downloads.item(matching: entry) == nil else { return }
        let item = details ?? entry.title.item
        let info = playbackInformation(for: entry.title, item: item)
        let download = OfflineDownload(id: UUID(), title: item.title, series: item.series,
                                       isEpisode: item.type == "episode", summary: info.summary,
                                       subtitle: info.subtitle, duration: info.duration, contentRating: info.contentRating,
                                       sources: entry.sources.map(WatchBookmark.Source.init), created: .now,
                                       originalPosition: item.watchState?.position,
                                       episode: downloadedEpisodeInfo(entry, item: item),
                                       sharedPlexServerIDs: Set(entry.availableLibraries.filter(\.isShared).map(\.serverID)))
        downloads.enqueue(download) { [weak self] in
            guard let self else { throw LibrarySourceError.unavailable }
            return try await self.prepareDownload(from: entry.sources, details: details, primaryID: entry.title.id)
        }
    }

    func retryDownload(_ previous: OfflineDownload) {
        guard previous.status == .failed else { return }
        let download = OfflineDownload(id: UUID(), title: previous.title, series: previous.series,
                                       isEpisode: previous.isEpisode, summary: previous.summary, subtitle: previous.subtitle,
                                       duration: previous.duration, contentRating: previous.contentRating,
                                       sources: previous.sources, created: .now, originalPosition: previous.originalPosition,
                                       episode: previous.episode, sharedPlexServerIDs: previous.sharedPlexServerIDs)
        downloads.enqueue(download, replacing: previous) { [weak self] in
            guard let self else { throw LibrarySourceError.unavailable }
            var sources: [MediaTitle] = []
            var failure: Error = LibrarySourceError.unavailable
            for reference in previous.sources {
                do { sources.append(try await self.resumeTitle(reference)) }
                catch { failure = error }
            }
            try Task.checkCancellation()
            guard !sources.isEmpty else { throw failure }
            return try await self.prepareDownload(from: sources)
        }
    }

    private func prepareDownload(from sources: [MediaTitle], details: MediaItem? = nil,
                                 primaryID: String? = nil) async throws -> OfflineDownloads.Candidate {
        let ordered = sources.filter { $0.library.serverID == defaultServerID }
            + sources.filter { $0.library.serverID != defaultServerID }
        var failure: Error = OfflineDownloadError.unsupported
        for source in ordered {
            try Task.checkCancellation()
            do {
                let clip = try await playback(for: source, details: source.id == primaryID ? details : nil,
                                              applyTrackDefaults: false)
                #if os(tvOS) || targetEnvironment(macCatalyst)
                guard clip.streams.contains(where: { $0.mode == .original }) else {
                    throw OfflineDownloadError.unsupported
                }
                #endif
                return .init(clip: clip) { [weak self] in
                    guard let self else { return nil }
                    return await self.artwork(for: self.artworkRequest(for: LibraryEntry(source)), kind: .poster)
                }
            } catch { failure = error }
        }
        throw failure
    }

    func offlineEpisodes(in folder: LibraryEntry) async throws -> [LibraryEntry] {
        var failure: Error = LibrarySourceError.unavailable
        let sources = folder.sources.filter { $0.library.serverID == defaultServerID }
            + folder.sources.filter { $0.library.serverID != defaultServerID }
        for source in sources {
            try Task.checkCancellation()
            do {
                let episodes = try await televisionEpisodes(in: source)
                var seen = Set<String>()
                return episodes.filter { seen.insert($0.id).inserted }.map { LibraryEntry($0) }
            } catch { failure = error }
        }
        throw failure
    }

    private func televisionEpisodes(in folder: MediaTitle) async throws -> [MediaTitle] {
        let children = try await browseAll(folder.library, parent: folder)
        var episodes = children.filter { $0.item.type == "episode" }
        for season in children where season.item.type == "season" {
            episodes += try await browseAll(season.library, parent: season, include: { $0.item.type == "episode" })
        }
        return episodes
    }

    func playTelevisionFolder(_ folder: LibraryEntry) async throws -> Clip {
        let sources = playbackOrder(folder.sources)
        let prefetched = folder.prefetchedEpisodes.filter { isAvailable($0.library) }
        var episodes = Array(repeating: [MediaTitle](), count: sources.count)
        var failure: Error?
        await withTaskGroup(of: (Int, Result<[MediaTitle], Error>).self) { tasks in
            for (index, source) in sources.enumerated() {
                tasks.addTask {
                    do { return (index, .success(try await self.televisionEpisodes(in: source))) }
                    catch { return (index, .failure(error)) }
                }
            }
            for await (index, result) in tasks {
                switch result {
                case .success(let titles): episodes[index] = titles
                case .failure(let error): failure = error
                }
            }
        }
        try Task.checkCancellation()
        let available = (episodes.flatMap { $0 } + prefetched).filter { isAvailable($0.library) }
        let candidates = LinkedLibraryMatcher.watchEntries(for: available).map { entry in
            let bookmark = watchHistory.bookmark(for: entry)
            let state = latestWatchState(for: entry, bookmark: bookmark)
            return FolderPlaybackEpisode(entry: entry, position: state?.position ?? bookmark?.position,
                                         activityDate: state?.date ?? .distantPast,
                                         watched: state?.played ?? isWatched(entry))
        }
        guard let choice = FolderPlaybackEpisode.select(from: candidates, entireShow: folder.title.item.type == "show") else {
            if let failure { throw failure }
            if sources.isEmpty && prefetched.isEmpty { throw LibrarySourceError.unavailable }
            throw LibrarySourceError.noEpisodes
        }
        let ordered = playbackOrder(choice.episode.entry.sources)
        guard let first = ordered.first else { throw LibrarySourceError.unavailable }
        return try await playEpisode(LibraryEntry(first, alternates: Array(ordered.dropFirst())),
                                     resumeAt: choice.resumeAt, tryAlternates: true)
    }

    func offlineClip(for item: OfflineDownload) -> Clip? {
        guard let url = downloads.videoURL(for: item) else {
            downloads.pruneMissing()
            return nil
        }
        let position = watchHistory.bookmark(for: item.sources)?.position ?? item.originalPosition
        var clip = Clip(title: item.name, source: "Downloaded to this device", streams: [.init(url: url, mode: .offline)],
                        codec: nil, resumeAt: position?.resumeAt ?? 0)
        clip.languages = PlaybackLanguages(defaults: defaults)
        clip.saveProgress = { [weak self] position in
            self?.recordWatchPosition(position, sources: item.sources, name: item.name)
        }
        clip.watchPlayback = { [weak self] id, active in
            self?.setWatchPlayback(active, id: id, sources: item.sources)
        }
        if item.isEpisode, item.episode != nil {
            clip.findNextEpisode = { [weak self] _ in self?.nextDownloadedEpisode(after: item) }
        }
        clip.information = PlaybackInformation(subtitle: item.subtitle, summary: item.summary, duration: item.duration,
                                               contentRating: item.contentRating,
                                               thumbnail: { [weak self] in self?.downloads.poster(for: item) },
                                               backdrop: { nil })
        return clip
    }

    func trailer(for entry: LibraryEntry, opening: (String) -> Void) async throws -> Clip {
        let reference = entry.title
        let name = "\(reference.displayName) · Trailer"
        let known = Dictionary(grouping: entry.sources, by: { $0.library.id })
        let eligible = libraries.filter { $0.kind == reference.library.kind && $0.isDemo == reference.library.isDemo }
        let sources = MediaProvider.allCases.flatMap { provider in
            let providerLibraries = eligible.filter { $0.provider == provider }
            return providerLibraries.filter { known[$0.id] != nil } + providerLibraries.filter { known[$0.id] == nil }
        }.map { library in
            PlaybackSource(serverID: library.serverID, name: library.connectionName) {
                let titles: [MediaTitle]
                if let matches = known[library.id] {
                    titles = matches
                } else {
                    titles = try await self.browseAll(library, parent: nil, search: reference.item.title, include: {
                        LinkedLibraryMatcher.matchesForTrailer(reference.item, candidate: $0.item)
                    })
                }
                for title in titles {
                    do {
                        let clip = try await self.trailer(for: title)
                        return Clip(title: name, source: clip.source, streams: clip.streams,
                                    codec: clip.codec, resumeAt: 0, isTrailer: true,
                                    information: PlaybackInformation(subtitle: "", summary: nil, duration: nil,
                                                                   thumbnail: {
                                        await self.playbackThumbnail(for: title, item: title.item)
                                    }, backdrop: {
                                        await self.backdrop(for: title, item: title.item)
                                    }))
                    } catch TrailerError.missing {
                        try Task.checkCancellation()
                    }
                }
                throw TrailerError.missing
            }
        }
        var clip = try await PlaybackSource.prepare(sources, isTrailer: true, opening: opening)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        clip.onlineTrailerEntry = reference.library.isDemo ? nil : entry
        #endif
        return clip
    }

    private func trailer(for title: MediaTitle) async throws -> Clip {
        guard isAvailable(title.library) else { throw LibrarySourceError.unavailable }
        switch (title.library, title.item.record) {
        case (.plex(let library), .plex(let item)):
            do {
                return try await client.trailer(for: PlexClient.Title(item: item, library: library))
            } catch PlexError.http(404) { throw TrailerError.missing }
        case (.jellyfin(let library), .server(let item)):
            return try await serverTrailer(for: title, item: item) {
                try await jellyfin.localTrailers(for: item, account: library.account)
            } play: {
                try await jellyfin.playback($0, account: library.account)
            }
        case (.emby(let library), .server(let item)):
            return try await serverTrailer(for: title, item: item) {
                try await emby.localTrailers(for: item, account: library.account)
            } play: {
                try await emby.playback($0, account: library.account)
            }
        default:
            throw TrailerError.missing
        }
    }

    private func serverTrailer(for title: MediaTitle, item: MediaServerAPI.Item,
                               local: () async throws -> [MediaServerAPI.Item],
                               play: (MediaServerAPI.Item) async throws -> Clip) async throws -> Clip {
        var failure: Error = TrailerError.missing
        do {
            for trailer in try await local() where trailer.id != item.id {
                do { return try await play(trailer) }
                catch {
                    try Task.checkCancellation()
                    failure = error
                }
            }
        } catch {
            try Task.checkCancellation()
            failure = error
        }
        let remote: [MediaServerAPI.RemoteTrailer]
        if let links = item.remoteTrailers, !links.isEmpty {
            remote = links
        } else {
            remote = (try? await details(for: title))?.serverItem?.remoteTrailers ?? []
        }
        let streams = remote.compactMap(\.url).compactMap(MediaServerAPI.remoteTrailerURL).map {
            Clip.Stream(url: $0, mode: .original)
        }
        guard !streams.isEmpty else { throw failure }
        return Clip(title: title.displayName, source: title.library.connectionName, streams: streams,
                    codec: nil, resumeAt: 0)
    }
}

extension RiftCatalog {
    struct RecommendationSignal: Equatable, Sendable {
        let sources: [WatchBookmark.Source]
        let played: Bool
    }

    var recommendationSignals: [RecommendationSignal] {
        let libraries = Set(includedLibrarySources.map(\.id))
        let bookmarks = watchHistory.bookmarks.filter {
            $0.state?.played == true || $0.position.resumeAt >= 5
        }.sorted {
            let first = $0.state?.date ?? .distantPast
            let second = $1.state?.date ?? .distantPast
            return first == second ? $0.id.uuidString < $1.id.uuidString : first > second
        }
        var series = Set<WatchBookmark.Episode.SeriesSource>()
        var signals: [RecommendationSignal] = []
        for bookmark in bookmarks {
            let sources = bookmark.sources.filter { libraries.contains($0.libraryID) }
            guard !sources.isEmpty else { continue }
            if let watchedSeries = bookmark.episode?.series, !watchedSeries.isEmpty {
                let isNew = series.isDisjoint(with: watchedSeries)
                series.formUnion(watchedSeries)
                if !isNew { continue }
            }
            signals.append(RecommendationSignal(sources: sources, played: bookmark.state?.played == true))
            if signals.count == 16 { break }
        }
        return signals
    }

    func homeRecommendations(from signals: [RecommendationSignal]) async -> [LibraryEntry] {
        guard !signals.isEmpty else { return [] }
        let sources = includedLibrarySources
        async let feeds = recommendationFeeds(from: sources)
        let history = await withTaskGroup(of: (Int, MediaTitle?).self) { tasks in
            for (index, signal) in signals.enumerated() {
                tasks.addTask { (index, await self.recommendationSeed(for: signal)) }
            }
            var history: [(Int, MediaTitle)] = []
            for await (index, title) in tasks {
                if let title { history.append((index, title)) }
            }
            return history.sorted { $0.0 < $1.0 }
        }
        let candidates = await feeds
        guard !Task.isCancelled, !retired, !history.isEmpty else { return [] }

        let seeds = history.map { index, title in
            HomeRecommendationRanking.Seed(item: title.item, played: signals[index].played, rank: index)
        }
        let bookmarks = watchHistory.bookmarks.filter { $0.state?.played == true || $0.position.resumeAt > 0 }
        let watched = Set(bookmarks.flatMap(\.sources))
        let watchedSeries = Set(bookmarks.flatMap { $0.episode?.series ?? [] })
        let reset = watchHistory.resetSources
        let launch = recommendationLaunch
        let ranking = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return [LibraryEntry]() }
            let entries = LinkedLibraryMatcher.recentEntries(from: candidates, mergeMovieVersions: true)
            let unseen = entries.filter { entry in
                entry.sources.allSatisfy { source in
                    let reference = WatchBookmark.Source(source)
                    let series = WatchBookmark.Episode.SeriesSource(serverID: source.library.serverID, seriesID: source.item.id)
                    let started = (source.item.viewOffset ?? 0) > 0
                    let seen = source.item.isWatchedInLibrary || started
                    return !watched.contains(reference) && (source.item.type != "show" || !watchedSeries.contains(series)) &&
                        (!seen || reset.contains(reference))
                }
            }
            return HomeRecommendationRanking.picks(from: unseen, seeds: seeds, launch: launch)
        }
        let picks = await withTaskCancellationHandler { await ranking.value } onCancel: { ranking.cancel() }
        return Task.isCancelled ? [] : currentRecommendationCopies(picks)
    }

    func rememberHomeRecommendations(_ entries: [LibraryEntry]) {
        let ids = entries.map(\.id)
        guard !ids.isEmpty, ids != publishedRecommendationIDs else { return }
        publishedRecommendationIDs = ids
        defaults.set(ids, forKey: Self.homeRecommendationHistoryKey)
    }

    func currentRecommendationCopies(_ entries: [LibraryEntry]) -> [LibraryEntry] {
        let enabled = Set(includedLibrarySources.map(\.id))
        return entries.compactMap { entry in
            let sources = entry.sources.filter { enabled.contains($0.library.id) && isAvailable($0.library) }
            guard let primary = sources.first else { return nil }
            return LibraryEntry(primary, alternates: Array(sources.dropFirst()))
        }
    }

    private func recommendationSeed(for signal: RecommendationSignal) async -> MediaTitle? {
        for reference in signal.sources {
            guard !Task.isCancelled else { return nil }
            guard let title = try? await resumeTitle(reference), isAvailable(title.library), isIncluded(title.library) else { continue }
            if title.item.isSeriesChild, let series = try? await resolveParentSeries(of: title) { return series }
            return title
        }
        return nil
    }

    private func recommendationFeeds(from sources: [MediaLibrary]) async -> [[MediaTitle]] {
        await withTaskGroup(of: (Int, [MediaTitle]).self) { tasks in
            for (index, source) in sources.enumerated() {
                tasks.addTask {
                    (index, await self.recommendationCandidates(in: source))
                }
            }
            var feeds = Array(repeating: [MediaTitle](), count: sources.count)
            for await (index, titles) in tasks {
                let source = sources[index]
                if !Task.isCancelled, isAvailable(source), isIncluded(source) { feeds[index] = titles }
            }
            return feeds
        }
    }

    private func recommendationCandidates(in source: MediaLibrary) async -> [MediaTitle] {
        let feed = "recommendation-candidates"
        let scope = source.homeCacheNamespace
        if let cached = await cachedHomeTitles(feed, in: source), !cached.isEmpty {
            if !Task.isCancelled, isAvailable(source), recommendationRefreshes[scope] == nil {
                recommendationRefreshes[scope] = Task(priority: .utility) { [weak self] in
                    guard let self else { return }
                    _ = await refreshRecommendationCandidates(in: source, feed: feed)
                }
            }
            return cached
        }
        return await refreshRecommendationCandidates(in: source, feed: feed)
    }

    private func refreshRecommendationCandidates(in source: MediaLibrary, feed: String) async -> [MediaTitle] {
        var titles: [MediaTitle] = []
        var offset = 0
        for _ in 0..<2 {
            guard !Task.isCancelled,
                  let page = try? await browse(source, parent: nil, offset: offset, pageSize: 50,
                                               recent: true, groupRecentSeries: true) else { return titles }
            titles += page.items
            guard let next = page.nextOffset, next > offset else { break }
            offset = next
        }
        if !Task.isCancelled, isAvailable(source) { await saveHomeTitles(titles, feed: feed, in: source) }
        return titles
    }

    private struct WatchFeed: Hashable, Sendable {
        let libraryID: String
        let resumable: Bool
    }

    private struct PlexWatchFeed: Sendable {
        let libraries: [PlexClient.Library]
        let titles: [PlexClient.Title]
    }

    func isWatched(_ entry: LibraryEntry, item: MediaItem? = nil) -> Bool {
        entry.sources.contains { source in
            let reference = WatchBookmark.Source(source)
            let media = source.id == entry.title.id ? item ?? source.item : source.item
            return !watchHistory.resetSources.contains(reference) &&
                (watchHistory.playedSources.contains(reference) || media.isWatchedInLibrary)
        }
    }

    func latestWatchState(for entry: LibraryEntry, bookmark: WatchBookmark?, details: MediaTitle? = nil) -> WatchState? {
        let serverStates = entry.sources.compactMap { source in
            (source.id == details?.id ? details?.item ?? source.item : source.item).watchState
        }
        return ([bookmark?.state].compactMap { $0 } + serverStates).max { $1.isNewer(than: $0) }
    }

    var continueWatchingBookmarks: [WatchBookmark] {
        let includedIDs = Set(includedLibrarySources.map(\.id))
        let ranked = watchHistory.bookmarks.compactMap { bookmark -> (bookmark: WatchBookmark, rank: Int, restored: Bool)? in
            guard bookmark.isInContinueWatching else { return nil }
            let sources = bookmark.sources.filter { includedIDs.contains($0.libraryID) }
            guard !sources.isEmpty else { return nil }
            let rank = sources.compactMap { plexContinueWatchingRanks[$0] }.min() ?? Int.max
            let restored = bookmark.state?.isUnwatchedReset == true && bookmark.nextEpisodeAt != nil
            return (bookmark, rank, restored)
        }.sorted {
            if $0.restored != $1.restored { return $0.restored }
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.bookmark.continueWatchingDate != $1.bookmark.continueWatchingDate {
                return $0.bookmark.continueWatchingDate > $1.bookmark.continueWatchingDate
            }
            return ($0.bookmark.name, $0.bookmark.id.uuidString) < ($1.bookmark.name, $1.bookmark.id.uuidString)
        }.map(\.bookmark)
        return WatchBookmark.showingNextEpisodePerSeries(ranked)
    }

    func setWatchPlayback(_ active: Bool, id: UUID, for entry: LibraryEntry) {
        setWatchPlayback(active, id: id, sources: entry.sources.map(WatchBookmark.Source.init))
    }

    private func setWatchPlayback(_ active: Bool, id: UUID, sources references: [WatchBookmark.Source]) {
        if active {
            var sources = Set(references)
            if let bookmark = watchHistory.bookmark(for: references) {
                sources.formUnion(bookmark.sources)
            }
            playingWatchSources[id] = sources
        } else {
            playingWatchSources[id] = nil
            scheduleWatchWrites()
        }
    }

    private func hasLiveWatchPlayback(for sources: [WatchBookmark.Source]) -> Bool {
        playingWatchSources.values.contains { !$0.isDisjoint(with: sources) }
    }

    func setWatched(_ played: Bool, for bookmarkID: UUID) {
        guard let bookmark = watchHistory.visibleBookmark(bookmarkID) else { return }
        setWatched(played, sources: bookmark.sources, name: bookmark.name, duration: bookmark.position.duration)
    }

    func setWatched(_ played: Bool, for entry: LibraryEntry) {
        guard entry.title.item.supportsWatchStatus else { return }
        let date = setWatched(played, sources: entry.sources.map(WatchBookmark.Source.init),
                              name: entry.title.displayName, duration: entry.title.item.duration.map { Double($0) / 1_000 })
        if !played, entry.title.item.type == "episode", let date {
            watchHistory.suggestNextEpisode(entry, at: date)
        }
    }

    @discardableResult
    private func setWatched(_ played: Bool, sources: [WatchBookmark.Source], name: String, duration: Double?) -> Date? {
        guard !retired else { return nil }
        let date = Date()
        let position = WatchPosition(seconds: 0, duration: duration, completed: played)
        let state = WatchState(position: position, played: played, date: date, markedUnwatched: played ? nil : true)
        watchHistory.merge(state, sources: sources, name: name, pending: true, preferIncoming: true)
        if let bookmark = watchHistory.bookmark(for: sources) { watchRetryAfter[bookmark.id] = nil }
        scheduleWatchWrites()
        return date
    }

    func recordWatchPosition(_ position: WatchPosition, for entry: LibraryEntry,
                             resumeSource: WatchBookmark.ResumeSource? = nil) {
        recordWatchPosition(position, sources: entry.sources.map(WatchBookmark.Source.init), name: entry.title.displayName,
                            playedOnServer: isWatched(entry),
                            resumeSource: resumeSource, episode: WatchBookmark.Episode(entry))
    }

    private func recordWatchPosition(_ position: WatchPosition, sources: [WatchBookmark.Source], name: String,
                                     playedOnServer: Bool = false, resumeSource: WatchBookmark.ResumeSource? = nil,
                                     episode: WatchBookmark.Episode? = nil) {
        guard !retired else { return }
        let stored = watchHistory.bookmark(for: sources)?.state
        let played = position.completed == true || (stored?.played ?? playedOnServer)
        let state = WatchState(position: position, played: played, date: Date())
        watchHistory.merge(state, sources: sources, name: name, pending: true, preferIncoming: true,
                           resumeSource: resumeSource, episode: episode)
        if let bookmark = watchHistory.bookmark(for: sources) { watchRetryAfter[bookmark.id] = nil }
        scheduleWatchWrites()
    }

    func refreshWatchHistory() async {
        guard !retired, !Task.isCancelled, !libraries.isEmpty else { return }
        async let plexFeed: Void = refreshPlexContinueWatching()
        let limit = 40
        let recentPages = await recentResumePages(limit: limit)
        guard !Task.isCancelled else { return }
        let recent = libraries.flatMap { recentPages[$0.id]?.items ?? [] }
        cacheWatchShelfTitles(recent)
        importWatchTitles(recent)

        var imported = recent
        await withTaskGroup(of: (MediaLibrary, WatchFeed, [MediaTitle], Int?).self) { tasks in
            for library in libraries {
                for resumable in [true, false] {
                    let feed = WatchFeed(libraryID: library.id, resumable: resumable)
                    let olderOffset = watchScanOffsets[feed]
                    tasks.addTask {
                        let first = resumable ? recentPages[library.id]
                            : try? await self.watchPage(in: library, resumable: false, offset: 0, limit: limit)
                        guard let first else {
                            return (library, feed, [], nil)
                        }
                        let firstItems = resumable ? [] : first.items
                        if let olderOffset, olderOffset > 0 {
                            guard let older = try? await self.watchPage(in: library, resumable: resumable,
                                                                        offset: olderOffset, limit: limit) else {
                                return (library, feed, firstItems, nil)
                            }
                            let firstIDs = Set(first.items.map(\.id))
                            let additions = older.items.filter { !firstIDs.contains($0.id) }
                            let next = additions.isEmpty ? 0 : (older.nextOffset ?? 0)
                            return (library, feed, firstItems + additions, next)
                        }
                        return (library, feed, firstItems, olderOffset == nil ? (first.nextOffset ?? 0) : nil)
                    }
                }
            }
            for await (library, feed, titles, nextOffset) in tasks {
                guard !Task.isCancelled else { return }
                guard isAvailable(library) else { continue }
                if let nextOffset { watchScanOffsets[feed] = nextOffset }
                imported += titles
            }
        }
        if !Task.isCancelled {
            importWatchTitles(imported, rechecking: Set(recent.map(WatchBookmark.Source.init)))
            scheduleWatchWrites()
        }
        await plexFeed
        guard !Task.isCancelled else { return }
        loadedWatchHistory = true
        let visibleSources = Set(watchHistory.bookmarks.filter(\.isInContinueWatching).flatMap(\.sources))
        watchShelfTitles = watchShelfTitles.filter { visibleSources.contains($0.key) }
        await refreshTrackedWatchDetails()
    }

    private func recentResumePages(limit: Int) async -> [String: MediaPage] {
        await withTaskGroup(of: (MediaLibrary, MediaPage?).self) { tasks in
            for library in libraries {
                tasks.addTask {
                    (library, try? await self.watchPage(in: library, resumable: true, offset: 0, limit: limit))
                }
            }
            var pages: [String: MediaPage] = [:]
            for await (library, page) in tasks {
                guard !Task.isCancelled else { return [:] }
                if isAvailable(library) { pages[library.id] = page }
            }
            return pages
        }
    }

    private func cacheWatchShelfTitles(_ titles: [MediaTitle]) {
        for title in titles where isAvailable(title.library) && !title.item.artworkPaths(for: .poster).isEmpty {
            watchShelfTitles[WatchBookmark.Source(title)] = title
        }
    }

    private func refreshTrackedWatchDetails() async {
        // Played and resumable feeds omit titles that were reset. Recheck recent records
        // and backfill series metadata in older Continue Watching records.
        let televisionLibraries = Set(libraries.filter { $0.kind == "show" }.map(\.id))
        let tracked = watchHistory.bookmarks.filter { bookmark in
            guard !hasLiveWatchPlayback(for: bookmark.sources) else { return false }
            if let state = bookmark.state, state.played || state.position.resumeAt > 0 { return true }
            return bookmark.episode == nil && bookmark.isInContinueWatching &&
                bookmark.sources.contains { televisionLibraries.contains($0.libraryID) }
        }.sorted {
            ($0.continueWatchingDate, $0.id.uuidString) > ($1.continueWatchingDate, $1.id.uuidString)
        }
        let limit = 8
        let older = tracked.dropFirst(limit)
        if watchDetailsOffset >= older.count { watchDetailsOffset = 0 }
        let batch = Array(tracked.prefix(limit)) + Array(older.dropFirst(watchDetailsOffset).prefix(limit))
        watchDetailsOffset += limit
        let sources = Dictionary(grouping: Set(batch.flatMap(\.sources)), by: \.libraryID)
        let readAt = Date()
        await withTaskGroup(of: [MediaTitle].self) { tasks in
            for library in libraries {
                guard let references = sources[library.id] else { continue }
                if case .plex(let plex) = library {
                    let ids = references.map(\.itemID).sorted()
                    tasks.addTask { [client] in
                        (try? await client.watchDetails(ids: ids, in: plex))?.map(MediaTitle.init) ?? []
                    }
                } else {
                    for reference in references {
                        tasks.addTask {
                            guard let title = try? await self.title(id: reference.itemID, in: library) else { return [] }
                            return [title]
                        }
                    }
                }
            }
            for await details in tasks {
                guard !Task.isCancelled else { return }
                importWatchDetails(details, readAt: readAt)
            }
        }
    }

    func importWatchDetails(_ titles: [MediaTitle], readAt: Date) {
        importWatchTitles(titles)
        watchHistory.batchUpdates {
            for title in titles {
                let entry = LibraryEntry(title)
                watchHistory.rememberEpisode(entry)
                guard title.item.hasServerWatchStatus, title.item.watchState == nil, isAvailable(title.library) else { continue }
                let source = WatchBookmark.Source(title)
                guard !hasLiveWatchPlayback(for: [source]),
                      let bookmark = watchHistory.bookmark(for: [source]), let previous = bookmark.state,
                      previous.played || previous.position.resumeAt > 0, previous.date <= readAt,
                      bookmark.pending != true || watchReadSnapshot[source]?.matches(previous) == true else { continue }
                let position = WatchPosition(seconds: 0, duration: previous.position.duration, completed: false)
                let state = WatchState(position: position, played: false, date: readAt, markedUnwatched: true)
                watchReadSnapshot[source] = state
                watchHistory.merge(state, for: entry, pending: true, preferIncoming: true)
                watchRetryAfter[bookmark.id] = nil
                if previous.played && title.item.type == "episode" {
                    watchHistory.suggestNextEpisode(entry, at: readAt)
                }
            }
        }
        scheduleWatchWrites()
    }

    private func refreshPlexContinueWatching() async {
        let plexLibraries = includedLibrarySources.compactMap { library -> PlexClient.Library? in
            guard case .plex(let source) = library else { return nil }
            return source
        }
        let servers = Dictionary(grouping: plexLibraries, by: \.server.id)
        await withTaskGroup(of: [PlexWatchFeed].self) { tasks in
            for libraries in servers.values {
                tasks.addTask { await self.plexWatchFeeds(in: libraries) }
            }
            for await feeds in tasks {
                guard !Task.isCancelled else { return }
                for feed in feeds { applyPlexWatchFeed(feed) }
            }
        }
    }

    private func plexWatchFeeds(in libraries: [PlexClient.Library]) async -> [PlexWatchFeed] {
        if let titles = try? await client.continueWatching(on: libraries) {
            return [PlexWatchFeed(libraries: libraries, titles: titles)]
        }
        guard !Task.isCancelled else { return [] }
        return await withTaskGroup(of: PlexWatchFeed?.self, returning: [PlexWatchFeed].self) { tasks in
            for library in libraries {
                tasks.addTask { [client] in
                    guard let titles = try? await client.continueWatching(in: library) else { return nil }
                    return PlexWatchFeed(libraries: [library], titles: titles)
                }
            }
            var feeds: [PlexWatchFeed] = []
            for await feed in tasks {
                if let feed { feeds.append(feed) }
            }
            return feeds
        }
    }

    private func applyPlexWatchFeed(_ feed: PlexWatchFeed) {
        let available = feed.libraries.map(MediaLibrary.plex).filter { isAvailable($0) && isIncluded($0) }
        let libraryIDs = Set(available.map(\.id))
        guard !libraryIDs.isEmpty else { return }
        let titles = feed.titles.filter { libraryIDs.contains($0.library.id) }.map(MediaTitle.init)
        var ranks = plexContinueWatchingRanks.filter { !libraryIDs.contains($0.key.libraryID) }
        for (rank, title) in titles.enumerated() {
            ranks[WatchBookmark.Source(title)] = rank
        }
        if plexContinueWatchingRanks != ranks { plexContinueWatchingRanks = ranks }
        cacheWatchShelfTitles(titles)
        importWatchTitles(titles)
        let onDeck = Dictionary(grouping: titles.filter {
            $0.item.type == "episode" && ($0.item.watchState?.played != true) && ($0.item.watchState?.position.resumeAt ?? 0) == 0
        }, by: \.library.id)
        for libraryID in libraryIDs {
            watchHistory.updatePlexOnDeck(onDeck[libraryID] ?? [], libraryID: libraryID)
        }
        scheduleWatchWrites()
    }

    private func importWatchTitles(_ titles: [MediaTitle], rechecking: Set<WatchBookmark.Source> = []) {
        let changed = titles.filter { title in
            guard isAvailable(title.library), let state = title.item.watchState else { return false }
            let source = WatchBookmark.Source(title)
            guard !hasLiveWatchPlayback(for: [source]) else { return false }
            if let previous = watchReadSnapshot[source], previous.matches(state) && previous.date == state.date {
                return false
            }
            watchReadSnapshot[source] = state
            return true
        }
        let relevant = rechecking.union(changed.map(WatchBookmark.Source.init))
        let candidates = rechecking.isEmpty ? changed : titles.filter {
            $0.item.watchState != nil && isAvailable($0.library) &&
                !hasLiveWatchPlayback(for: [WatchBookmark.Source($0)])
        }
        watchHistory.batchUpdates {
            for entry in LinkedLibraryMatcher.watchEntries(for: candidates) {
                guard entry.sources.contains(where: { relevant.contains(WatchBookmark.Source($0)) }) else { continue }
                guard let state = entry.sources.compactMap({ $0.item.watchState }).max(by: { $1.isNewer(than: $0) }) else { continue }
                let existing = watchHistory.bookmark(for: entry)
                if let existing, let previous = existing.state, previous.matches(state) || previous.isNewer(than: state),
                   entry.sources.allSatisfy({ existing.sources.contains(WatchBookmark.Source($0)) }) {
                    continue
                }
                watchHistory.merge(state, for: entry, pending: true)
            }
        }
    }

    private func watchPage(in library: MediaLibrary, resumable: Bool, offset: Int, limit: Int) async throws -> MediaPage {
        let page: MediaServerAPI.ItemPage
        let titles: [MediaTitle]
        switch library {
        case .plex(let source):
            let result = try await client.watchPage(in: source, resumable: resumable, offset: offset, limit: limit)
            return MediaPage(items: result.items.map(MediaTitle.init), nextOffset: result.nextOffset)
        case .jellyfin(let source):
            page = try await jellyfin.watchPage(in: source, resumable: resumable, offset: offset, limit: limit)
            titles = page.items.map { MediaTitle($0, library: source) }
        case .emby(let source):
            page = try await emby.watchPage(in: source, resumable: resumable, offset: offset, limit: limit)
            titles = page.items.map { MediaTitle($0, library: source) }
        }
        let next = offset + page.items.count
        let hasMore = page.total.map { next < $0 } ?? (page.items.count >= limit)
        return MediaPage(items: titles, nextOffset: !page.items.isEmpty && hasMore ? next : nil)
    }

    private func scheduleWatchWrites() {
        guard !retired, watchWriteTask == nil, !libraries.isEmpty else { return }
        watchWriteTask = Task { [weak self] in
            guard let self else { return }
            defer { watchWriteTask = nil }
            while !Task.isCancelled {
                let now = Date()
                let pending = watchHistory.bookmarks.filter {
                    $0.pending == true && $0.state != nil && (self.watchRetryAfter[$0.id] ?? .distantPast) <= now &&
                        !self.hasLiveWatchPlayback(for: $0.sources)
                }
                guard let bookmark = pending.max(by: {
                    ($0.state?.date ?? .distantPast) < ($1.state?.date ?? .distantPast)
                }) else { return }
                await syncWatchBookmark(bookmark)
            }
        }
    }

    private func syncWatchBookmark(_ bookmark: WatchBookmark) async {
        guard let state = bookmark.state else { return }
        let available = libraries
        let known = bookmark.sources.compactMap { reference in
            available.first { $0.id == reference.libraryID }.map { (reference, $0) }
        }
        var copies: [MediaTitle] = []
        var failed = false
        for (reference, library) in known {
            do {
                copies.append(try await title(id: reference.itemID, in: library))
            } catch {
                failed = true
            }
        }
        guard let anchor = copies.first else {
            watchRetryAfter[bookmark.id] = Date().addingTimeInterval(60)
            return
        }
        let kind = anchor.item.type == "movie" ? "movie" : "show"
        let knownServers = Set(known.map { $0.1.serverID })
        let missing = available.filter {
            $0.kind == kind && $0.isDemo == anchor.library.isDemo && !knownServers.contains($0.serverID) &&
                (unmatchedWatchLibraries[bookmark.id]?[$0.id] ?? .distantPast) <= Date()
        }
        var discovered: [String: [MediaTitle]] = [:]
        var unresolvedServers = Set<String>()
        await withTaskGroup(of: (MediaLibrary, Result<[MediaTitle], Error>).self) { tasks in
            for library in missing {
                tasks.addTask {
                    do { return (library, .success(try await self.watchCopies(of: anchor, in: library))) }
                    catch { return (library, .failure(error)) }
                }
            }
            for await (library, result) in tasks {
                switch result {
                case .success(let matches):
                    if matches.isEmpty {
                        unmatchedWatchLibraries[bookmark.id, default: [:]][library.id] = Date().addingTimeInterval(600)
                    } else {
                        discovered[library.serverID, default: []] += matches
                    }
                case .failure:
                    failed = true
                    unresolvedServers.insert(library.serverID)
                }
            }
        }
        for (server, matches) in discovered where !unresolvedServers.contains(server) {
            if let first = matches.first, matches.allSatisfy({ $0.item.id == first.item.id }) {
                copies.append(first)
            }
        }
        copies = copies.filter { isAvailable($0.library) }
        guard isCurrentWatchBookmark(bookmark) else { return }
        guard !copies.isEmpty else {
            watchRetryAfter[bookmark.id] = Date().addingTimeInterval(60)
            return
        }
        let entry = LibraryEntry(copies[0], alternates: Array(copies.dropFirst()))
        if let newer = copies.compactMap({ $0.item.watchState }).filter({ !$0.matches(state) && $0.isNewer(than: state) })
            .max(by: { $1.isNewer(than: $0) }) {
            watchHistory.merge(newer, for: entry, pending: true)
            return
        }
        let aliased = Set(entry.sources.map(WatchBookmark.Source.init))
        if !aliased.isSubset(of: Set(bookmark.sources)) {
            watchHistory.merge(state, for: entry, pending: true)
        }
        var sent = Set<[String]>()
        for copy in copies where sent.insert([copy.library.serverID, copy.item.id]).inserted {
            guard isCurrentWatchBookmark(bookmark) else { return }
            guard isAvailable(copy.library),
                  !(copy.item.hasServerWatchStatus && state.matchesServerState(copy.item.watchState)) else { continue }
            do { try await writeWatchState(state, to: copy) }
            catch { failed = true }
        }
        if failed || !Set(available.map(\.id)).isSuperset(of: bookmark.sources.map(\.libraryID)) {
            watchRetryAfter[bookmark.id] = Date().addingTimeInterval(60)
        } else {
            watchHistory.finishSync(bookmark)
            watchRetryAfter[bookmark.id] = nil
        }
    }

    private func isCurrentWatchBookmark(_ bookmark: WatchBookmark) -> Bool {
        !retired && !Task.isCancelled && !hasLiveWatchPlayback(for: bookmark.sources) &&
            watchHistory.contains(bookmark)
    }

    private func watchCopies(of anchor: MediaTitle, in library: MediaLibrary) async throws -> [MediaTitle] {
        let item = anchor.item
        if item.type == "movie" {
            return try await browseAll(library, parent: nil, search: item.title, include: {
                LinkedLibraryMatcher.matchesForWatchSync(item, $0.item)
            })
        }
        if item.type == "show" {
            return try await searchSeries(in: library, series: item.title, include: {
                $0.item.type == "show" && LinkedLibraryMatcher.matchesForWatchSync(item, $0.item)
            })
        }
        if item.type == "season", let series = item.series {
            let shows = try await searchSeries(in: library, series: series) {
                $0.item.type == "show" && LinkedLibraryMatcher.matchesSeriesName($0.item.title, series)
            }
            guard shows.count == 1, let show = shows.first else { return [] }
            return try await browseAll(library, parent: show, include: {
                LinkedLibraryMatcher.matchesForWatchSync(item, $0.item)
            })
        }
        guard item.type == "episode", let series = item.series, let seasonNumber = item.parentIndex else { return [] }
        return try await episodeCopies(in: library, series: series, season: seasonNumber, include: {
            LinkedLibraryMatcher.matchesForWatchSync(item, $0.item)
        })
    }

    private func searchSeries(in library: MediaLibrary, series: String,
                              include: @Sendable (MediaTitle) -> Bool) async throws -> [MediaTitle] {
        let matches = try await browseAll(library, parent: nil, search: series, include: include)
        guard matches.isEmpty, let alternate = LinkedLibraryMatcher.alternateSeriesSearch(series) else { return matches }
        // Server title searches can treat punctuation differently. Match the results before accepting a copy.
        return try await browseAll(library, parent: nil, search: alternate, include: include)
    }

    private func episodeCopies(in library: MediaLibrary, series: String, season seasonNumber: Int,
                               include: @Sendable (MediaTitle) -> Bool) async throws -> [MediaTitle] {
        let shows = try await searchSeries(in: library, series: series, include: {
            $0.item.type == "show" && LinkedLibraryMatcher.matchesSeriesName($0.item.title, series)
        })
        guard shows.count == 1, let show = shows.first else { return [] }
        let children = try await browseAll(library, parent: show)
        var episodes = children.filter { $0.item.type == "episode" }
        for season in children where season.item.type == "season" && season.item.index == seasonNumber {
            episodes += try await browseAll(library, parent: season)
        }
        var seen = Set<String>()
        return episodes.filter { seen.insert($0.id).inserted && include($0) }
    }

    private func writeWatchState(_ state: WatchState, to title: MediaTitle) async throws {
        switch (title.library, title.item.record) {
        case (.plex(let library), .plex(let item)):
            try await client.syncWatchState(state, for: PlexClient.Title(item: item, library: library))
        case (.jellyfin(let library), .server(let item)):
            try await jellyfin.syncWatchState(state, for: item, account: library.account)
        case (.emby(let library), .server(let item)):
            try await emby.syncWatchState(state, for: item, account: library.account)
        default:
            throw LibrarySourceError.unavailable
        }
    }
}

enum LibrarySourceError: LocalizedError {
    case unavailable
    case noEpisodes

    var errorDescription: String? {
        switch self {
        case .unavailable: "This source is currently unavailable."
        case .noEpisodes: "No playable episodes were found."
        }
    }
}

struct RiftHome: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @AppStorage("riftTheme") private var theme = RiftTheme.dark
    @AppStorage("riftBrowsingLibraryID") private var browsingLibraryID = ""
    @AppStorage("riftHomeDashboardOrder") private var savedHomeOrder = Data()
    @AppStorage("riftSetupStatus") private var setupStatus = SetupStatus.new
    @AppStorage(UpNextEpisode.autoplayKey) private var autoplayNextEpisode = false
    @AppStorage("riftTitleThemeMusic") private var playsTitleThemeMusic = true
    @AppStorage(PlaybackAudioPreset.defaultsKey) private var preferredAudio = PlaybackAudioPreset.automatic
    @AppStorage(PlaybackLanguages.audioKey) private var audioLanguage = PlaybackLanguages.system
    @AppStorage(PlaybackLanguages.subtitlesEnabledKey) private var subtitlesEnabled = false
    @AppStorage(PlaybackLanguages.subtitleKey) private var subtitleLanguage = PlaybackLanguages.system
    #if os(tvOS)
    @AppStorage(PlaybackAudioPreset.avoidTrueHDKey) private var avoidTrueHD = true
    #endif
    let catalog: RiftCatalog
    let reset: () throws -> Void
    @Binding var launchAnimationPending: Bool
    @State private var launchDashboardPrepared = false
    @State private var discoveringAtLaunch = Set(MediaProvider.allCases)
    @State private var showAppearance = false
    @State private var destination = Destination.home
    @State private var recommendations: [LibraryEntry] = []
    @State private var resolvedInitialRecommendations = false
    @State private var homeViewport = HomeViewport()
    @State private var homeWatchOrder: [UUID]?
    @State private var homeCollectionOrder: [String] = []
    @State private var collectionGrid: [JoinedCollection]?
    @State private var pendingCollectionGrid: [JoinedCollection]?
    @State private var collectionScrollAnchor: String?
    @State private var collectionScrollActive = false
    @State private var collectionMouseDragging = false
    @State private var homeShelfRequest = UUID()
    @State private var homeShelfLoadedRequest: UUID?
    @State private var homeShelfPages: [String: HomeRecentSourcePage] = [:]
    @State private var homeShelfFailures: [String] = []
    @State private var expandedSeasonalEntries: [LibraryEntry]?
    @State private var showLink = false
    @State private var showJellyfinLink = false
    @State private var showEmbyLink = false
    @State private var showDiagnostics = false
    @State private var showSetupHelp = false
    @State private var clip: Clip?
    @State private var browsingThemePlayer = BrowsingThemePlayer()
    @State private var resumeRouter = RiftResumeRouter.shared
    @State private var resumeError: String?
    @State private var openingExternalResume: UUID?
    @State private var closingPlayerForResume = false
    @State private var selectedTitle: PresentedTitle?
    @State private var recentTelevisionFolder: LibraryEntry?
    @State private var openedCollection: JoinedCollection?
    @State private var collectionReload = 0
    @State private var watchlistReload = 0
    @State private var libraryParents: [LibraryEntry] = []
    @State private var libraryOrigin = Destination.libraries
    @State private var settingsPath: [SettingsDestination] = []
    @State private var settingsPresented = false
    #if os(tvOS)
    @State private var closeSettingsAfterDismissal = false
    #endif
    @State private var editingJoinedLibrary: LinkedLibrary?
    @State private var managedServerID: String?
    @State private var searchQuery = ""
    @State private var searchBackdropEntry: LibraryEntry?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @FocusState private var focusedNavigation: Destination?
    #if os(tvOS)
    @FocusState private var focusedSettingsMenu: Bool
    @State private var dashboardDefaultFocus = Destination.home
    @FocusState private var focusedPoster: PosterSelection?
    @FocusState private var focusedLibraryOption: String?
    @FocusState private var focusedServerOption: String?
    @State private var focusedWatchEntry: (id: UUID, entry: LibraryEntry)?
    @State private var focusedGridEntry: LibraryEntry?
    #endif
    #if os(iOS) && !targetEnvironment(macCatalyst)
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var hasDuoHinge = false
    @State private var duoLayout = DuoLayout.standard
    @State private var touchHeaderHeight: CGFloat = 0
    @State private var duoRightSafeArea: CGFloat = 0
    @State private var duoRailHeight: CGFloat = 0
    @State private var duoRailEdgeClearance: CGFloat?

    private enum DuoLayout: Equatable {
        case standard, inner, folded, book(navigationWidth: CGFloat, foldWidth: CGFloat)
        case portraitBook(previewHeight: CGFloat, foldHeight: CGFloat)

        var isBook: Bool {
            if case .book = self { return true }
            return false
        }

        var isPortraitBook: Bool {
            if case .portraitBook = self { return true }
            return false
        }
    }
    #endif

    private enum Destination: Hashable {
        case home, libraries, collections, collection, watchlist, search, settings, recentTelevision(String)
        case homeShelf(HomeShelf)
        #if targetEnvironment(macCatalyst)
        case movieThemeReview
        #endif
    }

    private enum HomeShelf: Hashable {
        case continueWatching, seasonalMovies, recentCollections, recentlyAdded(String)
    }

    private struct HomeRecentSourcePage {
        var items: [MediaTitle]
        var nextOffset: Int? = 0
        var lastPageIDs: [String] = []

        mutating func append(_ page: MediaPage, groupedBySeries: Bool) {
            let pageIDs = page.items.map(\.id)
            if nextOffset == 0 && !groupedBySeries { items = [] }
            nextOffset = !pageIDs.isEmpty && pageIDs == lastPageIDs ? nil : page.nextOffset
            lastPageIDs = pageIDs
            func key(_ title: MediaTitle) -> String {
                let item = title.item
                if !groupedBySeries { return item.id }
                return item.seriesID ?? item.id
            }
            var seen = Set(items.map(key))
            items += page.items.filter { seen.insert(key($0)).inserted }
        }
    }

    private enum SetupStatus: String {
        case new, inProgress, complete
    }

    private enum SettingsDestination: Hashable {
        case homeLayout, playback, audioLanguage, subtitleLanguage, artwork, manageLibraries, joinedLibraries, servers, deviceSync, downloads
        #if targetEnvironment(macCatalyst)
        case movieThemes
        #endif
    }

    private struct PresentedTitle: Identifiable {
        let entry: LibraryEntry
        var shelfID: String?
        var liveCopies: LinkedTitleCopies?
        var seriesNavigation: SeriesNavigation?
        var fromWatchlist = false
        var checkingWatchlistCopies = false
        var id: String { entry.id }
    }

    private var compactBrowsing: Bool {
        #if os(tvOS) || targetEnvironment(macCatalyst)
        false
        #else
        horizontalSizeClass == .compact || (duoLayout.isBook && !usesDuoRail)
        #endif
    }

    private var showsSetupWizard: Bool {
        catalog.downloads.ready.isEmpty && (setupStatus == .inProgress || (setupStatus == .new && !catalog.linked))
    }

    private var showsLaunchScreen: Bool {
        launchAnimationPending && !showsSetupWizard && setupStatus != .inProgress
    }

    var body: some View {
        ZStack {
            if showsSetupWizard {
                SetupWizard(catalog: catalog) {
                    launchDashboardPrepared = false
                    launchAnimationPending = true
                    setupStatus = .complete
                }
                .onAppear { setupStatus = .inProgress }
            } else if !showsLaunchScreen || launchDashboardPrepared {
                mainInterface
                    .onAppear {
                        if setupStatus == .new { setupStatus = .complete }
                    }
            } else {
                theme.background.ignoresSafeArea()
            }
        }
        .disabled(showsLaunchScreen)
        .accessibilityHidden(showsLaunchScreen)
        .overlayPreferenceValue(RiftLaunchWordmarkAnchor.self) { anchor in
            if showsLaunchScreen {
                GeometryReader { geometry in
                    RiftLaunchScreen(ready: launchDashboardPrepared && launchContentReady, size: geometry.size,
                                     wordmarkTarget: anchor.map { geometry[$0] },
                                     prepareHome: { launchDashboardPrepared = true }) {
                        launchAnimationPending = false
                    }
                }
                .ignoresSafeArea()
                .transition(.identity)
            }
        }
        .task(id: catalog.plexConnectionRevision) {
            if catalog.plexLinked { await catalog.refreshPlex() }
            if !Task.isCancelled { discoveringAtLaunch.remove(.plex) }
        }
        .task(id: PlexDiscoveryRetry(active: scenePhase == .active, revision: catalog.plexConnectionRevision)) {
            guard scenePhase == .active, catalog.plexLinked else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
                if !discoveringAtLaunch.contains(.plex), catalog.plexDiscoveryNeedsRetry {
                    await catalog.refreshPlex(retrying: true)
                }
            }
        }
        .task(id: catalog.jellyfinAccount) {
            if catalog.jellyfinAccount != nil { await catalog.refreshJellyfin() }
            if !Task.isCancelled { discoveringAtLaunch.remove(.jellyfin) }
        }
        .task(id: catalog.embyAccount) {
            if catalog.embyAccount != nil { await catalog.refreshEmby() }
            if !Task.isCancelled { discoveringAtLaunch.remove(.emby) }
        }
        .onChange(of: savedHomeOrder, initial: true) {
            guard !savedHomeOrder.isEmpty else { return }
            _ = RiftDiagnostics.shared.decodeSaved([String].self, from: savedHomeOrder, operation: .loadHomeLayout)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { catalog.downloads.pruneMissing() }
        }
        .alert("Downloads", isPresented: Binding(
            get: { catalog.downloads.storageError != nil },
            set: { if !$0 { catalog.downloads.storageError = nil } }
        )) {
            Button("OK", role: .cancel) { catalog.downloads.storageError = nil }
        } message: {
            Text(catalog.downloads.storageError ?? "")
        }
        .environment(\.riftTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.accent)
    }

    private var launchContentReady: Bool {
        guard catalog.linked else { return true }
        let shelves = homeLibraries
        guard !shelves.isEmpty || (discoveringAtLaunch.isEmpty && !catalog.loading) else { return false }
        return shelves.allSatisfy { library in
            let feedsReady = catalog.homeSources(for: library).allSatisfy {
                catalog.titles[$0.id] != nil || catalog.libraryErrors[$0.id] != nil
            }
            if case .linked = library, let shelf = catalog.joinedShelves[library.id] {
                return !shelf.entries.isEmpty || (feedsReady && !shelf.loading)
            }
            if case .linked = library { return false }
            return feedsReady
        }
    }

    private var themeMusicEntry: LibraryEntry? {
        guard playsTitleThemeMusic, scenePhase == .active, !settingsPresented, !showsLaunchScreen,
              clip == nil, !closingPlayerForResume, openingExternalResume == nil else { return nil }
        #if os(tvOS)
        guard pendingPlayback == nil else { return nil }
        #endif
        if let selectedTitle {
            return selectedTitle.seriesNavigation?.knownShow ?? selectedTitle.entry
        }
        switch destination {
        case .libraries, .collection:
            return libraryParents.last
        case .recentTelevision:
            return libraryParents.last ?? recentTelevisionFolder
        default:
            return nil
        }
    }

    private struct PlexDiscoveryRetry: Equatable {
        let active: Bool
        let revision: Int
    }

    private var mainInterface: some View {
        let themeEntry = themeMusicEntry.flatMap { entry in
            ["show", "season", "episode", "movie"].contains(entry.title.item.type) ? entry : nil
        }
        let themeID = themeEntry?.sources.map { source in
            "\(source.library.id)/\(source.item.seriesID ?? source.item.id)"
        }
        return dashboardWithSettings
            .onChange(of: themeID) { browsingThemePlayer.stop() }
            .onDisappear { browsingThemePlayer.stop() }
            .task(id: themeID) {
                guard let themeEntry else { return }
                do { try await Task.sleep(for: .milliseconds(350)) }
                catch { return }
                await catalog.playThemeMusic(for: themeEntry, on: browsingThemePlayer)
            }
            .background {
                RiftWaveBackdrop().ignoresSafeArea()
                    .task(id: PersonalFilesRefresh(active: scenePhase == .active, revision: catalog.personalFiles.revision)) {
                        guard scenePhase == .active, catalog.personalFiles.folderName != nil else { return }
                        repeat {
                            await catalog.personalFiles.scan()
                            do { try await Task.sleep(for: .seconds(120)) }
                            catch { return }
                        } while !Task.isCancelled
                    }
            }
            #if !os(tvOS)
            .allowsHitTesting(selectedTitle == nil)
            .accessibilityHidden(selectedTitle != nil)
            .overlay {
                if let selectedTitle { titlePanel(selectedTitle) }
            }
            #endif
            .fullScreenCover(item: $clip, onDismiss: { closingPlayerForResume = false }) { clip in
                #if os(iOS) && !targetEnvironment(macCatalyst)
                if #available(iOS 27.1, *), hasDuoHinge || duoLayout != .standard {
                    PlaybackScreen(clip: clip, duoCatalog: catalog)
                } else {
                    PlaybackScreen(clip: clip)
                }
                #else
                PlaybackScreen(clip: clip)
                #endif
            }
            .sheet(isPresented: $showLink) { PlexLinkScreen(catalog: catalog) }
            .sheet(isPresented: $showJellyfinLink) {
                MediaServerLinkScreen(provider: .jellyfin) { try await catalog.connectJellyfin(server: $0, username: $1, password: $2) }
            }
            .sheet(isPresented: $showEmbyLink) {
                MediaServerLinkScreen(provider: .emby) { try await catalog.connectEmby(server: $0, username: $1, password: $2) }
            }
            #if os(tvOS)
            .sheet(isPresented: $showDiagnostics, onDismiss: closeSettingsIfRequested) {
                DiagnosticsScreen(showsSettingsBack: true)
                    .environment(\.closeSettings, CloseSettingsAction { closeSettingsFromSheet($showDiagnostics) })
            }
            .sheet(isPresented: $showSetupHelp, onDismiss: closeSettingsIfRequested) {
                SetupHelpScreen(showsSettingsBack: true)
                    .environment(\.closeSettings, CloseSettingsAction { closeSettingsFromSheet($showSetupHelp) })
            }
            .fullScreenCover(isPresented: $showAppearance, onDismiss: closeSettingsIfRequested) {
                RiftAppearance(theme: $theme)
                    .environment(\.closeSettings, CloseSettingsAction { closeSettingsFromSheet($showAppearance) })
            }
            #else
            .sheet(isPresented: $showDiagnostics) { DiagnosticsScreen(showsSettingsBack: true) }
            .sheet(isPresented: $showSetupHelp) { SetupHelpScreen(showsSettingsBack: true) }
            .sheet(isPresented: $showAppearance) { RiftAppearance(theme: $theme) }
            #endif
            #if os(tvOS)
            .fullScreenCover(item: $selectedTitle, onDismiss: openPendingPlayback) { title in
                televisionTitlePanel(title)
                    .presentationBackground(.clear)
            }
            #endif
            .onChange(of: resumeRouter.request) { _, request in
                guard let request, clip != nil else { return }
                if request.bookmarkID == nil {
                    resumeRouter.finish(request)
                } else {
                    closingPlayerForResume = true
                    clip = nil
                }
            }
            .task(id: externalResumeRequest) {
                if let request = externalResumeRequest { await resumeFromSystem(request) }
            }
            #if os(tvOS)
            .task(id: topShelfItems) {
                if let items = topShelfItems { await catalog.publishTopShelf(items) }
            }
            #elseif os(iOS)
            .task(id: widgetItems) {
                if let items = widgetItems { await catalog.publishContinueWatchingWidget(items) }
            }
            #endif
            .overlay {
                if openingExternalResume != nil {
                    ProgressView("Opening Continue Watching…").padding(24)
                        .background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .alert("Continue Watching", isPresented: Binding(
                get: { resumeError != nil },
                set: { if !$0 { resumeError = nil } }
            )) {
                Button("OK", role: .cancel) { resumeError = nil }
            } message: {
                Text(resumeError ?? "")
            }
            .task(id: CollectionLoadRevision(sources: revisions(for: catalog.includedLibrarySources),
                                             retry: collectionReload, active: scenePhase == .active)) {
                guard scenePhase == .active else { return }
                repeat {
                    await catalog.loadCollections()
                    do { try await Task.sleep(for: .seconds(120)) }
                    catch { return }
                } while !Task.isCancelled
            }
            .task(id: SeasonalRefreshTrigger(active: scenePhase == .active, sources: revisions(for: seasonalSources))) {
                guard scenePhase == .active else { return }
                await catalog.loadSeasonalMovies()
                while !Task.isCancelled && !seasonalSources.isEmpty {
                    let now = Date.now
                    let untilMidnight = Calendar.current.dateInterval(of: .day, for: now)?.end.timeIntervalSince(now) ?? 300
                    do { try await Task.sleep(for: .seconds(min(300, untilMidnight))) }
                    catch { return }
                    await catalog.loadSeasonalMovies()
                }
            }
            .onChange(of: [seasonalShelfTitle] + catalog.seasonalMovies.map(\.shelfID)) {
                guard destination == .homeShelf(.seasonalMovies) else { return }
                if catalog.seasonalMovies.isEmpty {
                    destination = .home
                } else {
                    expandedSeasonalEntries = nil
                    homeShelfFailures = []
                    homeShelfRequest = UUID()
                }
            }
            .task(id: WatchRefreshTrigger(phase: scenePhase, sources: revisions(for: catalog.libraries))) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await catalog.refreshWatchHistory()
                    do { try await Task.sleep(for: .seconds(30)) }
                    catch { return }
                }
            }
    }

    private var externalResumeRequest: RiftResumeRouter.Request? {
        guard let request = resumeRouter.request, scenePhase == .active, !showsLaunchScreen,
              discoveringAtLaunch.isEmpty, selectedTitle == nil, clip == nil,
              !closingPlayerForResume else { return nil }
        if request.bookmarkID == nil, catalog.externalResumeBookmark == nil,
           !catalog.loadedWatchHistory, !catalog.libraries.isEmpty { return nil }
        return request
    }

    private func resumeFromSystem(_ request: RiftResumeRouter.Request) async {
        openingExternalResume = request.id
        defer {
            if openingExternalResume == request.id { openingExternalResume = nil }
            if !Task.isCancelled { resumeRouter.finish(request) }
        }
        let bookmark: WatchBookmark?
        if let id = request.bookmarkID {
            bookmark = catalog.continueWatchingBookmarks.first { $0.id == id }
        } else {
            bookmark = catalog.externalResumeBookmark
        }
        guard let bookmark else {
            openHomeShelf(.continueWatching)
            return
        }
        do {
            let playback = try await catalog.playContinueWatching(bookmark)
            try Task.checkCancellation()
            guard resumeRouter.request == request else { return }
            resumeRouter.finish(request)
            clip = playback
        } catch {
            guard !Task.isCancelled, resumeRouter.request == request else { return }
            openHomeShelf(.continueWatching)
            resumeError = "Rift couldn’t resume \(bookmark.name)."
        }
    }

    #if os(tvOS)
    private var topShelfItems: [RiftTopShelfStore.Item]? {
        guard discoveringAtLaunch.isEmpty else { return nil }
        return catalog.continueWatchingBookmarks.prefix(RiftTopShelfStore.limit).map { bookmark in
            let progress = bookmark.position.fraction.map { ($0 * 100).rounded(.down) / 100 }
            return RiftTopShelfStore.Item(id: bookmark.id, title: bookmark.name,
                                         progress: progress.flatMap { $0.isFinite ? $0 : nil })
        }
    }
    #elseif os(iOS)
    private var widgetItems: [ContinueWatchingSnapshot.Item]? {
        guard discoveringAtLaunch.isEmpty else { return nil }
        return catalog.continueWatchingBookmarks.prefix(ContinueWatchingSnapshot.limit).map { bookmark in
            let progress = bookmark.position.fraction.flatMap { fraction in
                fraction.isFinite ? (fraction * 20).rounded(.down) / 20 : nil
            }
            return .init(id: bookmark.id, title: bookmark.name, inProgress: bookmark.position.resumeAt > 0,
                         progress: progress)
        }
    }
    #endif

    private func titleScreen(_ title: PresentedTitle, expandedSynopsis: Binding<Bool> = .constant(false),
                             edgeToEdge: Bool = false, sideInsets: EdgeInsets = EdgeInsets()) -> some View {
        let seriesNavigation = SeriesNavigation(knownShow: title.seriesNavigation?.knownShow) { series in
            selectedTitle = nil
            if let navigation = title.seriesNavigation {
                navigation.open(series)
            } else {
                openShow(series, in: title.shelfID ?? series.title.library.id)
            }
        }
        return MediaTitleScreen(entry: title.entry, catalog: catalog, shelfID: title.shelfID,
                                liveCopies: title.liveCopies, compact: compactBrowsing, fromWatchlist: title.fromWatchlist,
                                checkingWatchlistCopies: title.checkingWatchlistCopies, edgeToEdge: edgeToEdge, sideInsets: sideInsets,
                                expandedSynopsis: expandedSynopsis,
                                seriesNavigation: seriesNavigation) { playback in
            selectedTitle = nil
            #if os(tvOS)
            pendingPlayback = playback
            #else
            clip = playback
            #endif
        }
    }

    #if os(tvOS)
    private func televisionTitlePanel(_ title: PresentedTitle) -> some View {
        TelevisionTitlePanel { expandedSynopsis in
            titleScreen(title, expandedSynopsis: expandedSynopsis)
        }
        .id(title.id)
    }
    #else
    @ViewBuilder
    private func titlePanel(_ title: PresentedTitle) -> some View {
        #if !targetEnvironment(macCatalyst)
        if case let .portraitBook(previewHeight, foldHeight) = duoLayout {
            fullScreenTitlePanel(title)
                .clipped()
                .padding(.top, previewHeight + foldHeight)
        } else if UIDevice.current.userInterfaceIdiom == .pad || hasDuoHinge || duoLayout != .standard {
            fullScreenTitlePanel(title)
        } else {
            floatingTitlePanel(title)
        }
        #else
        floatingTitlePanel(title)
        #endif
    }

    private func floatingTitlePanel(_ title: PresentedTitle) -> some View {
        GeometryReader { geometry in
            let wideWindow = geometry.size.width >= 600
            let margin: CGFloat = wideWindow ? 56 : 24
            ZStack {
                Color.black.opacity(0.46)
                    .ignoresSafeArea()
                    .onTapGesture { selectedTitle = nil }
                    .accessibilityHidden(true)
                ZStack(alignment: .topTrailing) {
                    titleScreen(title).id(title.id)
                    PanelCloseButton(accessibilityLabel: "Close details", identifier: "rift-close-title") {
                        selectedTitle = nil
                    }
                    .padding(12)
                    .zIndex(1)
                }
                    .frame(width: min(1040, max(0, geometry.size.width - margin)),
                           height: min(820, max(0, geometry.size.height - margin)))
                    .background(theme.background)
                    .contentShape(.rect)
                    .clipShape(.rect(cornerRadius: 20))
                    .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
                    .accessibilityAddTraits(.isModal)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    #if !targetEnvironment(macCatalyst)
    private func fullScreenTitlePanel(_ title: PresentedTitle) -> some View {
        let back = { selectedTitle = nil }
        let clearance = usesDuoRail ? (duoRailEdgeClearance ?? (Self.duoRailWidth + duoRailRightInset)) : 0
        let insets = EdgeInsets(top: 0, leading: duoRightEdge == .leading ? clearance : 0,
                               bottom: 0, trailing: duoRightEdge == .trailing ? clearance : 0)
        return titleScreen(title, edgeToEdge: true, sideInsets: insets)
            .id(title.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: usesDuoRail ? [.horizontal] : [])
            .safeAreaInset(edge: .top, spacing: 0) {
                if !usesDuoRail {
                    HStack {
                        touchBackButton(action: back).accessibilityIdentifier("rift-close-title")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 4)
                }
            }
            .overlay {
                if #available(iOS 27.1, *), usesDuoRail {
                    GeometryReader { geometry in
                        let rail = duoRailPlacement(in: geometry)
                        touchBackButton(rail: true, action: back)
                            .accessibilityIdentifier("rift-close-title")
                            .position(x: rail.centerX, y: rail.top + 22)
                    }
                    .ignoresSafeArea(.container, edges: duoRightEdge == .trailing ? [.trailing, .bottom] : [.leading, .bottom])
                }
            }
            .background(theme.background.ignoresSafeArea())
            .accessibilityAddTraits(.isModal)
    }
    #endif
    #endif

    private var dashboardWithSettings: some View {
        dashboardLayout
            #if os(tvOS)
            .disabled(settingsPresented)
            .accessibilityHidden(settingsPresented)
            #endif
            .overlayPreferenceValue(SettingsCogAnchor.self) { anchor in
                #if os(tvOS)
                SettingsPanel(anchor: anchor, isPresented: settingsPresented,
                              navigationHeight: Self.topNavigationHeight, close: closeSettingsPanel) {
                    settings
                        .scrollIndicators(.visible, axes: .vertical)
                        .focusSection()
                        .defaultFocus($focusedSettingsMenu, true)
                }
                #elseif targetEnvironment(macCatalyst)
                SettingsPanel(anchor: anchor, isPresented: settingsPresented,
                              navigationHeight: Self.topNavigationHeight, close: closeSettingsPanel) { settings }
                #else
                SettingsPanel(anchor: anchor, isPresented: settingsPresented,
                              sidebarWidth: settingsPanelSidebarWidth, close: closeSettingsPanel) { settings }
                #endif
            }
            #if os(tvOS)
            .onExitCommand(perform: settingsPresented || destination != .home ? goBackOnTV : nil)
            .onChange(of: settingsPresented) { _, presented in
                if !presented { focusedNavigation = .settings }
            }
            #endif
    }

    #if os(tvOS)
    @State private var pendingPlayback: Clip?
    #endif

    private var seasonalSources: [MediaLibrary] {
        catalog.includedLibrarySources.filter { $0.provider == .plex && $0.kind == "movie" }
    }

    private struct SeasonalRefreshTrigger: Equatable {
        let active: Bool
        let sources: [LibraryLoadRevision]
    }

    private struct WatchRefreshTrigger: Equatable {
        let phase: ScenePhase
        let sources: [LibraryLoadRevision]
    }

    #if os(tvOS)
    private func openPendingPlayback() {
        clip = pendingPlayback
        pendingPlayback = nil
    }
    #endif

    private func libraryIcon(_ library: LibraryDestination) -> String {
        library.kind == "show" ? "tv" : "film"
    }

    @ViewBuilder private var screen: some View {
        switch destination {
        case .home: destinationScreen(dashboard)
        case .homeShelf(let shelf): destinationScreen(homeShelfPage(shelf))
        case .libraries: destinationScreen(libraryTab)
        case .collections: destinationScreen(collectionsPage)
        case .collection:
            if let openedCollection {
                let collection = catalog.collections.first { $0.id == openedCollection.id } ?? openedCollection
                destinationScreen(libraryBrowser(.source(collection.entry.title.library), startingAt: collection.entry,
                                                 collectionID: collection.id))
            }
        case .watchlist: destinationScreen(watchlistPage)
        #if targetEnvironment(macCatalyst)
        case .movieThemeReview:
            destinationScreen(page("Movie Themes", browse: true) {
                MovieThemeReviewQueue(catalog: catalog,
                                      isActive: scenePhase == .active && !settingsPresented && clip == nil)
            })
        #endif
        case .search: destinationScreen(searchPage)
        case .settings: destinationScreen(settings)
        case .recentTelevision(let id): destinationScreen(recentTelevision(id))
        }
    }

    #if os(tvOS)
    private func destinationScreen<Content: View>(_ content: Content) -> AnyView {
        // Bound the type depth of the destination switch on the tvOS Swift runtime.
        AnyView(content)
    }
    #else
    private func destinationScreen<Content: View>(_ content: Content) -> Content { content }
    #endif

    private var watchlistPage: some View {
        page("Watchlist", browse: true) {
            if catalog.watchlist.items.isEmpty {
                Text("Save movies, shows, and episodes to find them here.")
                    .foregroundStyle(theme.secondary)
            } else {
                Button("Refresh Availability", systemImage: "arrow.clockwise") { watchlistReload += 1 }
                    .buttonStyle(.bordered)
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(catalog.watchlist.items) { item in
                        WatchlistRow(item: item, catalog: catalog, compact: compactBrowsing) { entry, checkingCopies in
                            if entry.title.item.type == "show" {
                                openShow(entry, in: "watchlist/\(item.id)")
                            } else {
                                selectedTitle = PresentedTitle(entry: entry, fromWatchlist: true,
                                                               checkingWatchlistCopies: checkingCopies)
                            }
                        }
                    }
                }
                .id(watchlistReload)
            }
        }
    }

    private var searchPage: some View {
        RiftSearch(catalog: catalog, compact: compactBrowsing, query: $searchQuery,
                   backdropEntry: $searchBackdropEntry, obscured: settingsPresented) { entry, library in
            if entry.title.item.isTelevisionFolder {
                openShow(entry, in: library.id)
            } else {
                selectedTitle = PresentedTitle(entry: entry)
            }
        }
    }

    private func openShow(_ folder: LibraryEntry, in id: String) {
        libraryOrigin = destination
        libraryParents = []
        recentTelevisionFolder = folder
        destination = .recentTelevision(id)
    }

    private func browseLibrary(_ id: String) {
        browsingLibraryID = id
        libraryParents = []
        destination = .libraries
    }

    private func openCollection(_ collection: JoinedCollection) {
        libraryOrigin = destination
        libraryParents = []
        openedCollection = collection
        destination = .collection
    }

    private func goBackInLibrary() {
        if libraryParents.isEmpty { destination = libraryOrigin }
        else { libraryParents.removeLast() }
    }

    #if os(tvOS)
    private func goBackOnTV() {
        if settingsPresented {
            if !settingsPath.isEmpty { goBackInSettings() }
            else { closeSettingsPanel() }
            return
        }
        switch destination {
        case .home:
            break
        case .recentTelevision, .collection:
            goBackInLibrary()
        case .libraries where !libraryParents.isEmpty:
            goBackInLibrary()
        case .libraries, .collections, .watchlist, .search, .settings, .homeShelf:
            dashboardDefaultFocus = .home
            destination = .home
            focusedNavigation = .home
        }
    }
    #endif

    private var libraryBackLabel: String {
        switch libraryOrigin {
        case .home: "Home"
        case .homeShelf: "See All"
        case .collections: "Collections"
        case .watchlist: "Watchlist"
        case .search: "Search"
        default: "Libraries"
        }
    }

    private func revisions(for libraries: [MediaLibrary]) -> [LibraryLoadRevision] {
        libraries.map { library in
            LibraryLoadRevision(id: library.id, base: library.base,
                                refresh: catalog.refreshRevision[library.provider, default: 0])
        }
    }

    private struct CollectionLoadRevision: Equatable {
        let sources: [LibraryLoadRevision]
        let retry: Int
        let active: Bool
    }

    private var collectionsPage: some View {
        let collections = collectionGrid ?? catalog.collections.sorted(by: JoinedCollection.alphabetical)
        let showsLoadingSlots = collections.isEmpty && (catalog.loading || !catalog.includedLibrarySources.isEmpty) &&
            (catalog.loadingCollections || !catalog.loadedCollections)
        return page("Collections", browse: true, loadingStatus: showsLoadingSlots ? "Loading collections" : nil,
                    scrollAnchor: $collectionScrollAnchor, scrollChanged: { scrolling in
                        collectionScrollActive = scrolling
                        applyCollectionGrid()
                    }, mouseDragChanged: { dragging in
                        collectionMouseDragging = dragging
                        applyCollectionGrid()
                    }) {
            if collections.isEmpty && !showsLoadingSlots && catalog.collectionFailures.isEmpty {
                if catalog.libraries.isEmpty { libraryDiscoveryStatus }
                else { Text("No collections are available from your enabled libraries.").foregroundStyle(theme.secondary) }
            }
            if showsLoadingSlots || !collections.isEmpty {
                LazyVGrid(columns: MediaTileLayout.columns(compact: compactBrowsing), alignment: .leading,
                          spacing: MediaTileLayout.spacing) {
                    if showsLoadingSlots {
                        MediaTileLoadingSlots()
                    } else {
                        ForEach(collections) { collection in
                            collectionButton(collection, inGrid: true)
                                .id(collection.id)
                                .transition(.opacity)
                        }
                    }
                }
                .scrollTargetLayout()
            }
            if collections.isEmpty && !catalog.loadingCollections && !catalog.collectionFailures.isEmpty {
                Text("Couldn’t load collections from \(catalog.collectionFailures.sorted().joined(separator: ", ")).")
                    .foregroundStyle(theme.secondary)
                Button("Retry") { collectionReload += 1 }
            }
        }
        .task(id: catalog.collectionSnapshotRevision) {
            let updated = catalog.collections.sorted(by: JoinedCollection.alphabetical)
            if let collectionGrid, !collectionGrid.isEmpty {
                let known = Set(collectionGrid.map(\.id))
                let start = collectionScrollAnchor.flatMap { anchor in updated.firstIndex { $0.id == anchor } } ?? 0
                let nearby = updated.dropFirst(max(0, start - 8)).prefix(32)
                await catalog.prepareHomePosters(nearby.filter { !known.contains($0.id) }.map(\.entry))
            }
            guard !Task.isCancelled else { return }
            pendingCollectionGrid = updated
            applyCollectionGrid()
        }
        .onDisappear {
            collectionScrollActive = false
            collectionMouseDragging = false
            pendingCollectionGrid = nil
            collectionScrollAnchor = nil
            collectionGrid = nil
        }
    }

    private func applyCollectionGrid() {
        let previous = collectionGrid ?? []
        guard let pendingCollectionGrid, previous.isEmpty || (!collectionScrollActive && !collectionMouseDragging) else { return }
        self.pendingCollectionGrid = nil
        let layoutChanged = !previous.isEmpty && previous.map(\.id) != pendingCollectionGrid.map(\.id)
        withAnimation(layoutChanged && !reduceMotion ? .easeInOut(duration: 0.28) : nil) {
            collectionGrid = pendingCollectionGrid
        }
    }

    @ViewBuilder private func collectionButton(_ collection: JoinedCollection, inGrid: Bool = false) -> some View {
        let button = Button {
            openCollection(collection)
        } label: {
            MediaTile(entry: collection.entry, catalog: catalog, glowsWhileLoading: true)
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #endif
        .accessibilityLabel(collection.name)
        .accessibilityValue(collection.entry.availabilityDescription)
        .accessibilityIdentifier("rift-collection")
        #if os(tvOS)
        button.buttonStyle(MediaGridButtonStyle { focused in
            if inGrid { gridPosterFocusChanged(collection.entry, focused) }
        })
        #else
        button
        #endif
    }

    private var collectionsByDateAdded: [JoinedCollection] {
        catalog.collections.filter { $0.dateAdded != nil }.sorted {
            let left = $0.dateAdded ?? .distantPast
            let right = $1.dateAdded ?? .distantPast
            return left == right ? $0.id < $1.id : left > right
        }
    }

    @ViewBuilder private var recentCollections: some View {
        let recent = Array(collectionsByDateAdded.prefix(12))
        let ids = recent.map(\.id)
        let visible = Dictionary(recent.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let order = retainingHomeOrder(ids, from: homeCollectionOrder, by: \.self)
        let collections = order.compactMap { visible[$0] }
        let loading = collections.isEmpty && !catalog.loadedCollections && !catalog.includedLibrarySources.isEmpty
        if !collections.isEmpty || loading {
            VStack(alignment: .leading, spacing: 12) {
                homeShelfHeader("Recently Added · Collections", icon: .collections, shelf: .recentCollections,
                                showsSeeAll: collectionsByDateAdded.count > collections.count)
                DashboardPosterShelf(compact: compactBrowsing, itemIDs: collections.map(\.id),
                                     loadingCard: loading ? .poster : nil) { width in
                    ForEach(collections) { collection in
                        collectionButton(collection).frame(width: width)
                            .transition(.opacity)
                    }
                }
            }
            .onChange(of: ids, initial: true) { _, ids in
                homeCollectionOrder = retainingHomeOrder(ids, from: homeCollectionOrder, by: \.self)
            }
        }
    }

    private var seasonalShelfTitle: String {
        catalog.seasonalHubNames.first ?? "Seasonal Movies"
    }

    private func seasonalShelf(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            homeShelfHeader(title, icon: SeasonalHomeTheme.resolve(hubNames: catalog.seasonalHubNames).icon,
                            shelf: .seasonalMovies, showsSeeAll: true)
            dashboardPosters(catalog.seasonalMovies, libraryID: RiftCatalog.seasonalShelfID,
                             shelfID: RiftCatalog.seasonalShelfID, loading: false)
        }
    }

    private func homeShelfHeader(_ title: String, icon: HomeSectionIcon, shelf: HomeShelf, showsSeeAll: Bool,
                                 identifier: String = "") -> some View {
        HStack(spacing: 16) {
            HomeSectionHeading(title: title, icon: icon, identifier: identifier)
            Spacer(minLength: 0)
            if showsSeeAll {
                Button("See All") { openHomeShelf(shelf) }
                    .accessibilityLabel("See All \(title)")
                    .accessibilityIdentifier("rift-home-shelf-see-all")
            }
        }
        .padding(.horizontal, 4)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .padding(.leading, duoMediaScrollInsets.leading)
        .padding(.trailing, duoMediaScrollInsets.trailing)
        #endif
    }

    private func openHomeShelf(_ shelf: HomeShelf) {
        homeShelfPages = [:]
        if case .recentlyAdded(let id) = shelf, let library = catalog.libraryDestination(id) {
            for source in catalog.homeSources(for: library) {
                homeShelfPages[source.id] = HomeRecentSourcePage(items: catalog.titles[source.id] ?? [])
            }
        }
        expandedSeasonalEntries = nil
        homeShelfFailures = []
        homeShelfRequest = UUID()
        destination = .homeShelf(shelf)
    }

    @ViewBuilder private func homeShelfPage(_ shelf: HomeShelf) -> some View {
        let close = { destination = .home }
        switch shelf {
        case .continueWatching:
            page("Continue Watching", browse: true, pinsTitle: true, back: close) {
                if catalog.continueWatchingBookmarks.isEmpty {
                    Text("Nothing in progress yet.").foregroundStyle(theme.secondary)
                }
                LazyVGrid(columns: MediaTileLayout.columns(compact: compactBrowsing), alignment: .leading,
                          spacing: MediaTileLayout.spacing) {
                    ForEach(catalog.continueWatchingBookmarks) { bookmark in
                        ContinueWatchingCard(bookmark: bookmark, catalog: catalog, width: nil, select: { entry, copies in
                            selectedTitle = PresentedTitle(entry: entry, liveCopies: copies)
                        }, focusChanged: watchCardFocusChanged)
                    }
                }
            }
        case .recentCollections:
            page("Recently Added · Collections", browse: true, pinsTitle: true, back: close) {
                LazyVGrid(columns: MediaTileLayout.columns(compact: compactBrowsing), alignment: .leading,
                          spacing: MediaTileLayout.spacing) {
                    ForEach(collectionsByDateAdded) { collection in collectionButton(collection, inGrid: true) }
                }
            }
        case .seasonalMovies:
            page(seasonalShelfTitle, browse: true, pinsTitle: true, back: close) {
                homeShelfGrid(expandedSeasonalEntries ?? catalog.seasonalMovies, libraryID: RiftCatalog.seasonalShelfID,
                              shelfID: RiftCatalog.seasonalShelfID)
                homeShelfLoadControls(hasMore: false)
            }
            .task(id: homeShelfRequest) {
                let request = homeShelfRequest
                guard request != homeShelfLoadedRequest else { return }
                let result = await catalog.expandedSeasonalMovies()
                guard !Task.isCancelled, request == homeShelfRequest else { return }
                expandedSeasonalEntries = result.entries
                homeShelfFailures = result.failures
                homeShelfLoadedRequest = request
            }
        case .recentlyAdded(let id):
            if let library = catalog.libraryDestination(id) {
                expandedRecentPage(library, close: close)
            } else {
                page("Library Unavailable", browse: true, pinsTitle: true, back: close) {
                    Text("This library is currently unavailable.").foregroundStyle(theme.secondary)
                }
            }
        }
    }

    private func expandedRecentPage(_ library: LibraryDestination, close: @escaping () -> Void) -> some View {
        let pages = catalog.homeSources(for: library).compactMap { homeShelfPages[$0.id] }
        let entries: [LibraryEntry]
        let joinedID: String?
        switch library {
        case .source:
            entries = pages.flatMap(\.items).map { LibraryEntry($0) }
            joinedID = nil
        case .linked(let group):
            entries = LinkedLibraryMatcher.recentEntries(from: pages.map(\.items), mergeMovieVersions: group.kind == "movie",
                                                        preserveServerRank: group.kind == "show")
            joinedID = group.id
        }
        return page("Recently Added · \(library.name)", browse: true, pinsTitle: true, back: close) {
            if entries.isEmpty && homeShelfLoadedRequest == homeShelfRequest && homeShelfFailures.isEmpty {
                Text("No recently added videos.").foregroundStyle(theme.secondary)
            }
            homeShelfGrid(entries, libraryID: library.id, shelfID: joinedID)
            homeShelfLoadControls(hasMore: pages.contains { $0.nextOffset != nil })
        }
        .task(id: homeShelfRequest) { await loadHomeRecentPage(library) }
    }

    private func loadHomeRecentPage(_ library: LibraryDestination) async {
        let request = homeShelfRequest
        guard request != homeShelfLoadedRequest else { return }
        let sources = catalog.homeSources(for: library)
        let groupedBySeries = library.kind == "show"
        let results = await withTaskGroup(of: (Int, MediaPage?).self) { tasks in
            for (index, source) in sources.enumerated() {
                if let offset = homeShelfPages[source.id]?.nextOffset {
                    tasks.addTask {
                        (index, try? await catalog.browse(source, parent: nil, offset: offset, pageSize: 40, recent: true))
                    }
                }
            }
            var results: [(Int, MediaPage?)] = []
            for await result in tasks { results.append(result) }
            return results
        }
        guard !Task.isCancelled, request == homeShelfRequest else { return }
        var failures = Set<String>()
        for (index, page) in results {
            let source = sources[index]
            if let page { homeShelfPages[source.id]?.append(page, groupedBySeries: groupedBySeries) }
            else { failures.insert(source.connectionName) }
        }
        homeShelfFailures = failures.sorted()
        homeShelfLoadedRequest = request
    }

    @ViewBuilder private func homeShelfLoadControls(hasMore: Bool) -> some View {
        let loading = homeShelfRequest != homeShelfLoadedRequest
        if !homeShelfFailures.isEmpty {
            Text("Couldn’t load titles from \(homeShelfFailures.joined(separator: ", ")).").foregroundStyle(theme.secondary)
        }
        if hasMore || !homeShelfFailures.isEmpty || loading {
            HStack(spacing: 12) {
                if hasMore || !homeShelfFailures.isEmpty {
                    Button(homeShelfFailures.isEmpty ? "Load More" : "Retry") {
                        if !loading { homeShelfRequest = UUID() }
                    }
                    .accessibilityIdentifier("rift-home-shelf-load-more")
                }
                if loading { ProgressView("Loading more titles…") }
            }
        }
    }

    private func homeShelfGrid(_ entries: [LibraryEntry], libraryID: String, shelfID: String? = nil) -> some View {
        LazyVGrid(columns: MediaTileLayout.columns(compact: compactBrowsing), alignment: .leading,
                  spacing: MediaTileLayout.spacing) {
            ForEach(entries) { entry in
                MediaCopyCard(entry: entry, catalog: catalog, shelfID: shelfID) { resolved in
                    let button = Button {
                        openRecent(resolved, libraryID: libraryID, shelfID: shelfID)
                    } label: {
                        MediaTile(entry: resolved, catalog: catalog, glowsWhileLoading: true)
                    }
                    .accessibilityLabel(resolved.title.displayName)
                    .accessibilityValue(homePosterAccessibilityValue(resolved))
                    .watchStatusMenu(resolved, catalog: catalog)
                    #if os(tvOS)
                    button.buttonStyle(MediaGridButtonStyle { gridPosterFocusChanged(resolved, $0) })
                    #else
                    button.buttonStyle(.plain)
                    #endif
                }
            }
        }
    }

    @ViewBuilder private func recentTelevision(_ id: String) -> some View {
        if libraryOrigin == .watchlist, let folder = recentTelevisionFolder {
            var known = Set<String>()
            let sources = folder.sources.map(\.library).filter { known.insert($0.id).inserted }
            let library: LibraryDestination = sources.count > 1
                ? .linked(LinkedLibrary(id: id, name: "Watchlist", sources: sources.map(LinkedLibrary.Source.init)))
                : .source(folder.title.library)
            libraryBrowser(library, startingAt: folder)
        } else if let library = catalog.libraryDestination(id) {
            libraryBrowser(library, startingAt: recentTelevisionFolder)
        } else {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            let showsInlineBack = !usesTouchBack
            #else
            let showsInlineBack = true
            #endif
            page("Library Unavailable") {
                Text(catalog.loading ? "Reconnecting to the server…" : "This library is currently unavailable.")
                if showsInlineBack { Button(libraryBackLabel, action: goBackInLibrary) }
            }
            .onAppear { libraryParents = [] }
        }
    }

    private func libraryBrowser(_ library: LibraryDestination, startingAt folder: LibraryEntry? = nil,
                                collectionID: String? = nil) -> some View {
        let identity = collectionID.map { LibraryBrowserID(id: $0) } ?? libraryBrowserID(library)
        #if os(tvOS)
        let showsParentBackdrop = focusedGridEntry == nil
        #else
        let showsParentBackdrop = true
        #endif
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let usesDuoWidth = usesDuoRail
        let externalBack = usesTouchBack
        #else
        let usesDuoWidth = false
        let externalBack = false
        #endif
        return RiftLibraryBrowser(
            library: library, catalog: catalog, compact: compactBrowsing,
            playTitle: { entry, copies, navigation in
                selectedTitle = PresentedTitle(entry: entry, liveCopies: copies, seriesNavigation: navigation,
                                               fromWatchlist: selectedNavigation == .watchlist)
            },
            playClip: { clip = $0 },
            goBack: goBackInLibrary, initialFolder: folder,
            rootBackLabel: libraryBackLabel, parents: $libraryParents,
            usesDuoWidth: usesDuoWidth, usesExternalBack: externalBack, showsParentBackdrop: showsParentBackdrop,
            posterFocusChanged: gridPosterFocusChanged,
            replaceInitialSeason: { recentTelevisionFolder = $0 }
        )
        .id(identity)
        .id(collectionID ?? folder?.id)
        .onChange(of: identity) { libraryParents = [] }
    }

    private struct LibraryBrowserID: Hashable {
        let id: String
        var group: LinkedLibrary?
        var revision: [Int?] = []
    }

    private func libraryBrowserID(_ library: LibraryDestination) -> LibraryBrowserID {
        switch library {
        case .source: LibraryBrowserID(id: library.id)
        case .linked(let group):
            LibraryBrowserID(id: library.id, group: group, revision: catalog.linkedLibraryRevision(group))
        }
    }

    private var wordmark: some View {
        RiftWordmark(animatesOnAppear: !showsLaunchScreen)
            .opacity(showsLaunchScreen ? 0 : 1)
            .anchorPreference(key: RiftLaunchWordmarkAnchor.self, value: .bounds) { showsLaunchScreen ? $0 : nil }
    }

    @ViewBuilder private var homeStatus: some View {
        if !catalog.linked {
            VStack(alignment: .leading, spacing: 16) {
                Text("Your media, ready to watch")
                    .font(.title2.bold())
                Text("Connect Plex, Jellyfin or Emby to see your movie and TV libraries.")
                    .foregroundStyle(theme.secondary)
                Button("Link Plex", systemImage: "link") { showLink = true }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.primaryButton)
                Button("Connect Jellyfin", systemImage: "server.rack") { showJellyfinLink = true }
                Button("Connect Emby", systemImage: "server.rack") { showEmbyLink = true }
            }
        } else if catalog.loading && catalog.libraries.isEmpty {
            ProgressView("Finding libraries…")
        } else if let error = catalog.error {
            Text(error).foregroundStyle(theme.secondary)
            Button("Refresh Libraries") { Task { await catalog.refresh() } }
        }
    }

    private var continueWatchingShelf: some View {
        let live = catalog.continueWatchingBookmarks
        let ids = live.map(\.id)
        let byID = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let bookmarks = (homeWatchOrder ?? ids).compactMap { byID[$0] }
        let loading = bookmarks.isEmpty && (!catalog.loadedWatchHistory || !live.isEmpty) &&
            (catalog.loading || !catalog.libraries.isEmpty)
        return VStack(alignment: .leading, spacing: 12) {
            homeShelfHeader("Continue Watching", icon: .resume, shelf: .continueWatching, showsSeeAll: !bookmarks.isEmpty,
                            identifier: "rift-home-continue-watching")
            if bookmarks.isEmpty && !loading {
                Text("Nothing in progress yet.").foregroundStyle(theme.secondary)
            } else {
                DashboardPosterShelf(compact: compactBrowsing, itemIDs: bookmarks.map { $0.id.uuidString },
                                     loadingCard: loading ? .continueWatching : nil) { width in
                    ForEach(bookmarks) { bookmark in
                        ContinueWatchingCard(bookmark: bookmark, catalog: catalog, width: width, select: { entry, copies in
                            selectedTitle = PresentedTitle(entry: entry, liveCopies: copies)
                        }, focusChanged: watchCardFocusChanged)
                        .transition(.opacity)
                    }
                }
            }
        }
        .task(id: ids) {
            guard let previous = homeWatchOrder else {
                if !ids.isEmpty { homeWatchOrder = ids }
                return
            }
            let known = Set(previous)
            let arrivals = live.filter { !known.contains($0.id) }
            await catalog.prepareHomeWatchArrivals(arrivals)
            guard !Task.isCancelled else { return }
            homeWatchOrder = retainingHomeOrder(ids, from: previous, by: \.self)
        }
    }

    private func watchCardFocusChanged(_ id: UUID, _ entry: LibraryEntry?) {
        #if os(tvOS)
        if let entry {
            focusedWatchEntry = (id, entry)
        } else if focusedWatchEntry?.id == id {
            focusedWatchEntry = nil
        }
        #endif
    }

    private func gridPosterFocusChanged(_ entry: LibraryEntry, _ focused: Bool) {
        #if os(tvOS)
        if focused {
            focusedGridEntry = entry
        } else if focusedGridEntry?.id == entry.id {
            focusedGridEntry = nil
        }
        #endif
    }

    private var homeLibraries: [LibraryDestination] {
        catalog.includedLibraries.filter { !catalog.homeSources(for: $0).isEmpty }
    }

    @ViewBuilder private var homeLibraryStatus: some View {
        if !catalog.libraries.isEmpty && homeLibraries.isEmpty {
            Text("Choose a library to show on Home.")
                .foregroundStyle(theme.secondary)
            Button("Manage Libraries", action: openLibraryManagement)
        }
        if !catalog.libraries.isEmpty, let error = catalog.plexError {
            Text(error).foregroundStyle(theme.secondary)
        }
    }

    private var homeSections: [HomeDashboardSection] {
        let seasonal: [HomeDashboardSection] = catalog.seasonalMovies.isEmpty ? [] : [.seasonalMovies(seasonalShelfTitle)]
        return seasonal + [.recentCollections]
            + homeLibraries.map(HomeDashboardSection.recentLibrary)
            + [.pinnedLibraries]
    }

    private func homeOrder(in sections: [HomeDashboardSection]) -> [String] {
        let saved = (try? JSONDecoder().decode([String].self, from: savedHomeOrder)) ?? []
        var seen = Set<String>()
        return (saved + sections.map(\.id)).filter { seen.insert($0).inserted }
    }

    private var orderedHomeSections: [HomeDashboardSection] {
        let sections = homeSections
        let byID = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return homeOrder(in: sections).compactMap { byID[$0] }
    }

    private func moveHomeSection(_ id: String, by offset: Int) {
        let sections = orderedHomeSections
        guard let current = sections.firstIndex(where: { $0.id == id }),
              sections.indices.contains(current + offset) else { return }
        var order = homeOrder(in: sections)
        guard let from = order.firstIndex(of: id),
              let to = order.firstIndex(of: sections[current + offset].id) else { return }
        // Keep unavailable shelves in the saved order so they retain their positions when they return.
        order.swapAt(from, to)
        if let encoded = RiftDiagnostics.shared.encodeSaved(order, operation: .saveHomeLayout) {
            savedHomeOrder = encoded
        }
    }

    private func recentEntries(for library: LibraryDestination) -> [LibraryEntry] {
        if case .linked = library { return catalog.joinedShelves[library.id]?.entries ?? [] }
        return (catalog.titles[library.id] ?? []).map { LibraryEntry($0) }
    }

    private func recentlyAdded(_ library: LibraryDestination) -> some View {
        let sources = catalog.recentSources(for: library)
        let homeSourceIDs = Set(catalog.homeSources(for: library).map(\.id))
        let shelf = catalog.joinedShelves[library.id]
        let failures = sources.filter { homeSourceIDs.contains($0.id) && catalog.libraryErrors[$0.id] != nil }
        let entries = recentEntries(for: library)
        let loading: Bool
        let joined: LinkedLibrary?
        switch library {
        case .source:
            loading = catalog.titles[library.id] == nil && catalog.libraryErrors[library.id] == nil
            joined = nil
        case .linked(let group):
            loading = shelf?.loading ?? true
            joined = group
        }
        return VStack(alignment: .leading, spacing: 12) {
            homeShelfHeader("Recently Added · \(library.name)", icon: .library(library),
                            shelf: .recentlyAdded(library.id), showsSeeAll: !entries.isEmpty,
                            identifier: joined == nil ? "rift-home-source-recent" : "rift-home-joined-recent")
            if !entries.isEmpty || loading {
                dashboardPosters(entries, libraryID: library.id, shelfID: joined?.id,
                                 loading: entries.isEmpty && loading)
            } else if failures.isEmpty {
                Text("No recently added videos.").foregroundStyle(theme.secondary)
            }
            if joined != nil {
                Button("Open Library", systemImage: "rectangle.stack") { browseLibrary(library.id) }
                    .accessibilityHint(library.name)
            }
            if !failures.isEmpty && !loading && entries.isEmpty {
                let names = Set(failures.map(\.connectionName)).sorted().joined(separator: ", ")
                Text("Availability is incomplete for \(names).").foregroundStyle(theme.secondary)
                Button("Retry") {
                    Task {
                        if let joined { await catalog.loadJoinedShelf(joined) }
                        else { await catalog.loadRecentTitles(from: failures) }
                    }
                }
            }
        }
    }

    private var homeRecentLoaders: some View {
        ForEach(homeLibraries) { library in
            let sources = catalog.recentSources(for: library)
            let homeSourceIDs = Set(catalog.homeSources(for: library).map(\.id))
            let revision = sources.map { source in
                LibraryLoadRevision(id: source.id, base: source.base,
                                    refresh: catalog.refreshRevision[source.provider, default: 0],
                                    showsOnHome: homeSourceIDs.contains(source.id))
            }
            let visible = sources.filter { homeSourceIDs.contains($0.id) }
            Color.clear.frame(width: 0, height: 0)
                .task(id: HomeRecentLoadTrigger(libraries: revision, phase: scenePhase)) {
                    guard scenePhase == .active else { return }
                    if case .linked(let group) = library { await catalog.loadJoinedShelf(group) }
                    else { await catalog.loadRecentTitles(from: visible) }
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(60)) }
                        catch { return }
                        if case .linked(let group) = library { await catalog.loadJoinedShelf(group) }
                        else { await catalog.loadRecentTitles(from: visible) }
                    }
                }
        }
    }

    private struct HomeRecentLoadTrigger: Equatable {
        let libraries: [LibraryLoadRevision]
        let phase: ScenePhase
    }

    private struct RecommendationLoadTrigger: Equatable {
        let libraries: [LibraryLoadRevision]
        let signals: [RiftCatalog.RecommendationSignal]
        let active: Bool
        let awaitingHistory: Bool
    }

    @Observable fileprivate final class HomeViewport {
        var scrollPhaseActive = false
        var mouseDragging = false
        var isScrolling: Bool { scrollPhaseActive || mouseDragging }
        @ObservationIgnored var nearTop = true
        @ObservationIgnored var pendingRecommendations: [LibraryEntry]?
    }

    private func openRecent(_ entry: LibraryEntry, libraryID: String, shelfID: String?) {
        if entry.title.item.isTelevisionFolder {
            openShow(entry, in: libraryID)
        } else {
            selectedTitle = PresentedTitle(entry: entry, shelfID: shelfID)
        }
    }

    @ViewBuilder private var libraryTab: some View {
        let libraries = catalog.includedLibraries.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        if let library = preferredLibrary(in: libraries) ?? libraries.first {
            VStack(spacing: 0) {
                if libraries.count > 1 {
                    librarySwitcher(libraries, selected: library.id)
                }
                libraryBrowser(library)
                    #if os(tvOS)
                    .focusSection()
                    #endif
            }
        } else {
            page("Libraries", browse: true, loadingStatus: catalog.loading ? "Finding libraries" : nil) {
                if catalog.loading && catalog.libraries.isEmpty {
                    LazyVGrid(columns: MediaTileLayout.columns(compact: compactBrowsing), alignment: .leading,
                              spacing: MediaTileLayout.spacing) {
                        MediaTileLoadingSlots()
                    }
                } else if catalog.libraries.isEmpty {
                    libraryDiscoveryStatus
                } else {
                    Text("No libraries are included in Rift.").foregroundStyle(theme.secondary)
                    Button("Manage Libraries", action: openLibraryManagement)
                }
            }
        }
    }

    private func preferredLibrary(in libraries: [LibraryDestination]) -> LibraryDestination? {
        libraries.first { library in
            if library.id == browsingLibraryID { return true }
            switch library {
            case .source(let source): return LinkedLibrary.automaticID(for: source) == browsingLibraryID
            case .linked(let group): return group.sources.contains { $0.id == browsingLibraryID }
            }
        }
    }

    private func librarySwitcher(_ libraries: [LibraryDestination], selected: String) -> some View {
        browsingSwitcher(selected: selected) {
            ForEach(libraries) { library in
                libraryOption(library, selected: library.id == selected)
                    .id(library.id)
            }
        }
    }

    private func browsingSwitcher<Content: View>(selected: String, @ViewBuilder options: () -> Content) -> some View {
        let inset = MediaTileLayout.inset(compact: compactBrowsing)
        let content = options()
        return ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: compactBrowsing ? 8 : 16) { content }
                    .padding(.vertical, 8)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
            .scrollIndicators(.hidden)
            #if os(tvOS)
            .focusSection()
            #endif
            .onChange(of: selected, initial: true) { scroll.scrollTo(selected, anchor: .center) }
        }
    }

    private func libraryOption(_ library: LibraryDestination, selected: Bool) -> some View {
        #if os(tvOS)
        let focused = focusedLibraryOption == library.id
        #else
        let focused = false
        #endif
        return Button {
            browseLibrary(library.id)
        } label: {
            switcherLabel(library.name, icon: libraryIcon(library), selected: selected, focused: focused)
        }
        .buttonStyle(DashboardButtonStyle())
        #if os(tvOS)
        .focused($focusedLibraryOption, equals: library.id)
        #endif
        .accessibilityIdentifier("rift-library-option")
        .accessibilityValue(library.connectionName)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func switcherLabel(_ title: String, icon: String, selected: Bool, focused: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(focused ? theme.background : selected ? theme.accent : Color.primary)
            .padding(.horizontal, compactBrowsing ? 14 : 20)
            .padding(.vertical, compactBrowsing ? 10 : 13)
            .frame(minHeight: 44)
            .background(focused ? theme.accent : theme.surface, in: .capsule)
            .overlay { Capsule().strokeBorder(selected && !focused ? theme.accent : .clear) }
    }

    @ViewBuilder private var libraryDiscoveryStatus: some View {
        if catalog.loading {
            ProgressView("Finding libraries…")
        } else if let error = catalog.error {
            Text(error).foregroundStyle(theme.secondary)
            Button("Refresh Libraries") { Task { await catalog.refresh() } }
        } else if catalog.linked {
            Text("Your libraries will appear here when available.").foregroundStyle(theme.secondary)
        } else {
            Button("Connect a Server") {
                openSettings(at: .servers)
            }
        }
    }

    private func openLibraryManagement() {
        openSettings(at: .manageLibraries)
    }

    private func openSettings(at page: SettingsDestination? = nil) {
        if !settingsPresented {
            settingsPath = []
            editingJoinedLibrary = nil
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if destination == .search {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
            #endif
        }
        if let page { settingsPath = [page] }
        settingsPresented = true
        #if os(tvOS)
        focusedNavigation = nil
        #endif
    }

    private func closeSettingsPanel() {
        #if os(tvOS)
        dashboardDefaultFocus = .settings
        #endif
        settingsPresented = false
    }

    #if os(tvOS)
    private func closeSettingsFromSheet(_ presentation: Binding<Bool>) {
        closeSettingsAfterDismissal = true
        presentation.wrappedValue = false
    }

    private func closeSettingsIfRequested() {
        guard closeSettingsAfterDismissal else { return }
        closeSettingsAfterDismissal = false
        closeSettingsPanel()
    }
    #endif

    private func goBackInSettings() {
        if editingJoinedLibrary != nil { editingJoinedLibrary = nil }
        else if !settingsPath.isEmpty { settingsPath.removeLast() }
    }

    private func toggleSettingsPanel() {
        if settingsPresented { closeSettingsPanel() }
        else { openSettings() }
    }

    private struct ManagedLibraryServer: Identifiable {
        let source: MediaLibrary
        let libraries: [MediaLibrary]

        var id: String { source.serverID }
    }

    private var managedLibraryServers: [ManagedLibraryServer] {
        Dictionary(grouping: catalog.libraries, by: \.serverID).values.compactMap { libraries in
            libraries.first.map { ManagedLibraryServer(source: $0, libraries: libraries) }
        }.sorted {
            let order = $0.source.connectionName.localizedStandardCompare($1.source.connectionName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    @ViewBuilder private var librarySettings: some View {
        let servers = managedLibraryServers
        if let selected = servers.first(where: { $0.id == managedServerID }) ?? servers.first {
            let inset = MediaTileLayout.inset(compact: compactBrowsing)
            VStack(alignment: .leading, spacing: 8) {
                SettingsPageHeader(title: "Manage Libraries", back: goBackInSettings)
                    .padding(.horizontal, inset)
                if servers.count > 1 {
                    browsingSwitcher(selected: selected.id) {
                        ForEach(servers) { server in
                            let duplicateName = servers.contains { $0.id != server.id && $0.source.serverName == server.source.serverName }
                            managedServerOption(server, selected: selected.id == server.id, duplicateName: duplicateName)
                                .id(server.id)
                        }
                    }
                }
                managedLibraryPages(servers, selected: selected)
            }
            .padding(.top, inset)
            #if os(tvOS)
            .onChange(of: focusedServerOption) { _, serverID in
                if let serverID { managedServerID = serverID }
            }
            #endif
        } else {
            settingsOptionsPage("Manage Libraries", browse: true) { libraryDiscoveryStatus }
        }
    }

    private func managedServerOption(_ server: ManagedLibraryServer, selected: Bool, duplicateName: Bool) -> some View {
        #if os(tvOS)
        let focused = focusedServerOption == server.id
        #else
        let focused = false
        #endif
        return Button {
            managedServerID = server.id
        } label: {
            switcherLabel(duplicateName ? server.source.connectionName : server.source.serverName,
                          icon: "server.rack", selected: selected, focused: focused)
        }
        .buttonStyle(DashboardButtonStyle())
        #if os(tvOS)
        .focused($focusedServerOption, equals: server.id)
        #endif
        .accessibilityIdentifier("rift-manage-server-option")
        .accessibilityValue(server.source.provider.rawValue)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    @ViewBuilder private func managedLibraryPages(_ servers: [ManagedLibraryServer], selected: ManagedLibraryServer) -> some View {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if servers.count > 1 {
            TabView(selection: Binding(get: { selected.id }, set: { managedServerID = $0 })) {
                ForEach(servers) { server in
                    managedLibraryPage(server).tag(server.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        } else {
            managedLibraryPage(selected)
        }
        #else
        managedLibraryPage(selected)
            .id(selected.id)
            #if os(tvOS)
            .focusSection()
            #endif
        #endif
    }

    private func managedLibraryPage(_ server: ManagedLibraryServer) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(server.source.connectionName)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("rift-manage-server-heading")
                    if case .plex(let source) = server.source, source.server.owned == false {
                        Text(source.server.ownerName.map { "Shared by \($0)" } ?? "Shared Plex server")
                            .font(.caption)
                            .foregroundStyle(theme.secondary)
                    }
                }
                ForEach(server.libraries) { library in
                    libraryCard(library)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, MediaTileLayout.inset(compact: compactBrowsing))
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func libraryCard(_ library: MediaLibrary) -> some View {
        let included = catalog.isIncluded(library)
        return VStack(alignment: .leading, spacing: 10) {
            Label(library.name, systemImage: library.kind == "show" ? "tv" : "film")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Toggle("Include in Rift", isOn: Binding(
                get: { catalog.isIncluded(library) },
                set: { catalog.setIncluded($0, for: library) }
            ))
            .accessibilityIdentifier("rift-library-included-\(library.id)")
            Toggle("Show Recently Added on Home", isOn: Binding(
                get: { catalog.homeEnabled(library) },
                set: { catalog.setHomeEnabled($0, for: library) }
            ))
            .disabled(!included)
            let pinned = catalog.isPinned(library)
            Button(pinned ? "Unpin Library" : "Pin Library",
                   systemImage: pinned ? "pin.slash" : "pin") {
                catalog.togglePin(library)
            }
            .disabled(!included)
            .accessibilityHint("\(library.name) on \(library.serverName)")
            .accessibilityIdentifier(pinned ? "rift-library-unpin" : "rift-library-pin")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.surface, in: .rect(cornerRadius: 12))
    }

    private struct LibraryLoadRevision: Equatable {
        let id: String
        let base: URL
        let refresh: Int
        var showsOnHome = false
    }

    @State private var serverError: String?
    @State private var jellyfinConnectionError: String?
    @State private var embyConnectionError: String?
    @State private var showFactoryReset = false
    @State private var factoryResetError: String?

    private var settings: some View {
        NavigationStack(path: $settingsPath) {
            settingsPage { settingsMenu }
                .navigationDestination(for: SettingsDestination.self) { page in
                    settingsPage {
                        switch page {
                        case .homeLayout:
                            settingsOptionsPage("Home Layout") {
                                HomeLayoutControls(sections: orderedHomeSections, hasCustomOrder: !savedHomeOrder.isEmpty,
                                                   move: moveHomeSection, reset: { savedHomeOrder = Data() })
                            }
                        case .playback: playbackSettings
                        case .audioLanguage:
                            PlaybackLanguagePicker(title: "Audio Language", selection: $audioLanguage, back: goBackInSettings)
                        case .subtitleLanguage:
                            PlaybackLanguagePicker(title: "Subtitle Language", selection: $subtitleLanguage, back: goBackInSettings)
                        case .artwork: artworkSettings
                        #if targetEnvironment(macCatalyst)
                        case .movieThemes:
                            settingsOptionsPage("Movie Theme Scanner") { MovieThemeSettings(catalog: catalog) }
                        #endif
                        case .manageLibraries: librarySettings
                        case .joinedLibraries:
                            JoinedLibrarySettings(catalog: catalog, editing: $editingJoinedLibrary, back: goBackInSettings)
                        case .servers: servers
                        case .downloads:
                            settingsOptionsPage("Downloads") {
                                OfflineDownloadSettings(catalog: catalog) { clip = $0 }
                            }
                        case .deviceSync:
                            settingsOptionsPage("Device Sync") { DeviceSyncControls(catalog: catalog) }
                        }
                    }
                    #if os(iOS)
                    .navigationBarBackButtonHidden()
                    #endif
                }
        }
        #if os(iOS)
        // Refresh the hosted pages when Appearance changes the theme from a sheet.
        .id(theme)
        .environment(\.colorScheme, theme.colorScheme)
        #endif
        .alert("Reset Rift to Factory Settings?", isPresented: $showFactoryReset) {
            Button("Cancel", role: .cancel) { }
            Button("Reset Rift", role: .destructive) {
                do { try reset() }
                catch {
                    RiftDiagnostics.shared.recordLocalError(.resetApp, error: error)
                    factoryResetError = error.localizedDescription
                }
            }
        } message: {
            Text("This erases your settings, server sign-ins, local watch history, downloads, cached data, and diagnostic logs on this device. Rift will return to setup.")
        }
        .alert("Reset Didn’t Complete", isPresented: Binding(
            get: { factoryResetError != nil },
            set: { if !$0 { factoryResetError = nil } }
        )) {
            Button("OK", role: .cancel) { factoryResetError = nil }
        } message: {
            if let factoryResetError { Text(factoryResetError) }
        }
    }

    private var settingsMenu: some View {
        page("Settings", pinsTitle: true) {
            NavigationLink(value: SettingsDestination.homeLayout) {
                Label("Home Layout", systemImage: "arrow.up.arrow.down")
            }
            .accessibilityIdentifier("rift-home-layout-settings")
            #if os(tvOS)
            .focused($focusedSettingsMenu)
            .onAppear {
                if settingsPath.isEmpty { focusedSettingsMenu = true }
            }
            #endif
            NavigationLink(value: SettingsDestination.playback) {
                Label("Playback", systemImage: "play.rectangle")
            }
            .accessibilityIdentifier("rift-playback-settings")
            NavigationLink(value: SettingsDestination.downloads) {
                Label("Downloads", systemImage: "arrow.down.circle")
            }
            .accessibilityIdentifier("rift-download-settings")
            NavigationLink(value: SettingsDestination.artwork) {
                Label("Artwork", systemImage: "photo")
            }
            .accessibilityIdentifier("rift-artwork-settings")
            #if targetEnvironment(macCatalyst)
            NavigationLink(value: SettingsDestination.movieThemes) {
                Label("Movie Theme Scanner", systemImage: "waveform")
            }
            .accessibilityIdentifier("rift-movie-theme-scanner")
            #endif
            NavigationLink(value: SettingsDestination.manageLibraries) {
                Label("Manage Libraries", systemImage: "rectangle.stack")
            }
            .accessibilityIdentifier("rift-manage-libraries")
            NavigationLink(value: SettingsDestination.joinedLibraries) {
                Label("Joined Libraries", systemImage: "link")
            }
            .accessibilityIdentifier("rift-joined-library-settings")
            NavigationLink(value: SettingsDestination.servers) {
                Label("Servers", systemImage: "server.rack")
            }
            #if !targetEnvironment(macCatalyst)
            NavigationLink(value: SettingsDestination.deviceSync) {
                Label("Device Sync", systemImage: "arrow.triangle.2.circlepath")
            }
            .accessibilityIdentifier("rift-device-sync")
            #endif
            Button("Appearance", systemImage: "paintpalette") { showAppearance = true }
            Button("Diagnostics", systemImage: "list.bullet.rectangle") { showDiagnostics = true }
            Button("Setup Help", systemImage: "book") { showSetupHelp = true }
                .accessibilityIdentifier("rift-settings-setup-help")
            Button(role: .destructive) { showFactoryReset = true } label: {
                Label("Factory Reset", systemImage: "arrow.counterclockwise")
            }
            .accessibilityIdentifier("rift-factory-reset")
        }
    }

    private func settingsPage<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background { RiftWaveBackdrop().ignoresSafeArea() }
            #if os(iOS)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            #endif
    }

    private func settingsOptionsPage<Content: View>(_ title: String, browse: Bool = false,
                                                    @ViewBuilder content: () -> Content) -> some View {
        page(title, browse: browse, pinsTitle: true, back: goBackInSettings, content: content)
    }

    private var playbackSettings: some View {
        settingsOptionsPage("Playback") {
            Toggle("Theme Music", isOn: $playsTitleThemeMusic)
                .accessibilityIdentifier("rift-title-theme-music")
            Toggle("Autoplay Next Episode", isOn: $autoplayNextEpisode)
                .accessibilityIdentifier("rift-autoplay-next-episode")
            if autoplayNextEpisode {
                Text("Up Next starts after \(UpNextEpisode.countdownSeconds) seconds. You can cancel the countdown.")
                    .foregroundStyle(theme.secondary)
            }
            NavigationLink(value: SettingsDestination.audioLanguage) {
                LabeledContent("Audio Language", value: languageName(for: audioLanguage))
            }
            #if os(tvOS)
            Toggle("Avoid Dolby TrueHD", isOn: $avoidTrueHD)
            Text(LocalMKVPlayback.available
                 ? "Rift prefers a compatible alternate track when available. The hybrid player can decode TrueHD on the device."
                 : "Rift tries a compatible track or asks the server to convert TrueHD audio.")
                .foregroundStyle(theme.secondary)
            #endif
            Picker("Preferred Audio Format", selection: $preferredAudio) {
                ForEach(PlaybackAudioPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            Toggle("Subtitles", isOn: $subtitlesEnabled)
            if subtitlesEnabled {
                NavigationLink(value: SettingsDestination.subtitleLanguage) {
                    LabeledContent("Subtitle Language", value: languageName(for: subtitleLanguage))
                }
            }
        }
    }

    private func languageName(for code: String) -> String {
        code == PlaybackLanguages.system ? "System Language" : locale.localizedString(forLanguageCode: code) ?? code
    }

    private var artworkSettings: some View {
        settingsOptionsPage("Artwork") {
            Text("Choose which server Rift tries first for posters and thumbnails.")
                .foregroundStyle(theme.secondary)
            artworkOption("Automatic (default server, then Plex)", serverID: "")
            ForEach(managedLibraryServers) { server in
                artworkOption(server.source.artworkServerName, serverID: server.id)
            }
            if !catalog.preferredArtworkServer.isEmpty,
               !managedLibraryServers.contains(where: { $0.id == catalog.preferredArtworkServer }) {
                Text("Your preferred server is unavailable. Rift tries Plex first until it returns.")
                    .foregroundStyle(theme.secondary)
            }
            Divider()
            TMDBArtworkSettings(catalog: catalog)
        }
    }

    private func artworkOption(_ name: String, serverID: String) -> some View {
        let isSelected = catalog.preferredArtworkServer == serverID
        return Button {
            catalog.setPreferredArtworkServer(serverID)
        } label: {
            Label(name, systemImage: isSelected ? "checkmark.circle.fill" : "circle")
        }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier(serverID.isEmpty ? "rift-artwork-default" : "rift-artwork-server-\(serverID)")
    }

    private var servers: some View {
        settingsOptionsPage("Servers") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Default Server").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                DefaultServerOptions(catalog: catalog, libraries: catalog.includedLibrarySources)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("Plex").font(.title3.bold())
                if catalog.plexLinked {
                    Text("Account linked")
                    Button("Refresh Plex Libraries") { Task { await catalog.refreshPlex() } }.disabled(catalog.loading)
                    Button("Disconnect Plex", role: .destructive) {
                        do { try catalog.disconnectPlex(); serverError = nil }
                        catch { serverError = error.localizedDescription }
                    }
                } else {
                    Button("Link Plex", systemImage: "link") { showLink = true }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.primaryButton)
                }
                if let error = serverError ?? catalog.plexError {
                    Text(error).foregroundStyle(theme.secondary)
                }
            }
            serverSettings(.jellyfin, account: catalog.jellyfinAccount, showLink: $showJellyfinLink,
                           error: catalog.jellyfinError, connectionError: $jellyfinConnectionError,
                           refresh: catalog.refreshJellyfin, disconnect: catalog.disconnectJellyfin)
            serverSettings(.emby, account: catalog.embyAccount, showLink: $showEmbyLink,
                           error: catalog.embyError, connectionError: $embyConnectionError,
                           refresh: catalog.refreshEmby, disconnect: catalog.disconnectEmby)
            NASPlaybackSettings(library: catalog.personalFiles) { clip = $0 }
        }
    }

    private func serverSettings(_ provider: MediaProvider, account: MediaServerAPI.Account?, showLink: Binding<Bool>,
                                error: String?, connectionError: Binding<String?>,
                                refresh: @escaping () async -> Void, disconnect: @escaping () throws -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(provider.rawValue).font(.title3.bold())
            if let account {
                Text(account.serverName)
                Button("Refresh \(provider.rawValue) Libraries") { Task { await refresh() } }.disabled(catalog.loading)
                Button("Disconnect \(provider.rawValue)", role: .destructive) {
                    do {
                        try disconnect()
                        connectionError.wrappedValue = nil
                    } catch {
                        connectionError.wrappedValue = error.localizedDescription
                    }
                }
            } else {
                Button("Connect \(provider.rawValue)", systemImage: "server.rack") { showLink.wrappedValue = true }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.primaryButton)
            }
            if let message = connectionError.wrappedValue ?? error {
                Text(message).foregroundStyle(theme.secondary)
            }
        }
    }

    private func page<Content: View>(_ title: String, browse: Bool = false, loadingStatus: String? = nil,
                                     pinsTitle: Bool = false, back: (() -> Void)? = nil,
                                     scrollAnchor: Binding<String?>? = nil, scrollChanged: ((Bool) -> Void)? = nil,
                                     mouseDragChanged: ((Bool) -> Void)? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        let inset = MediaTileLayout.inset(compact: compactBrowsing)
        let insets = browse ? MediaTileLayout.browseInsets(compact: compactBrowsing) :
            EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset)
        let heading = Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            .accessibilityValue(loadingStatus ?? "")
        let headingSpacing: CGFloat = 26
        let scrollTop = pinsTitle ? 8 : insets.top
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let headingBack = usesTouchBack ? nil : back
        #else
        let headingBack = back
        #endif
        let scroll = ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if !pinsTitle { heading }
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: scrollTop, leading: insets.leading, bottom: insets.bottom, trailing: insets.trailing))
            #if targetEnvironment(macCatalyst)
            .dashboardMouseDrag(.vertical, enabled: browse, onDragChanged: mouseDragChanged)
            #endif
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .contentMargins(.bottom, browse && duoMediaIsFullWidth ? duoMediaScrollInsets.bottom : 0, for: .scrollContent)
        #endif
        .onScrollPhaseChange { _, phase in scrollChanged?(phase.isScrolling) }
        let positionedScroll = Group {
            if let scrollAnchor { scroll.scrollPosition(id: scrollAnchor) }
            else { scroll }
        }
        return Group {
            if pinsTitle {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsPageHeader(title: title, back: headingBack)
                        .padding(.top, insets.top)
                        .padding(.leading, insets.leading)
                        .padding(.trailing, insets.trailing)
                        .padding(.bottom, headingSpacing - scrollTop)
                    positionedScroll
                }
            } else {
                positionedScroll
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private extension RiftHome {
    #if os(tvOS)
    struct PosterSelection: Hashable {
        let libraryID: String
        let entryID: String
    }
    #endif

    @ViewBuilder var dashboardLayout: some View {
        #if os(tvOS) || targetEnvironment(macCatalyst)
        VStack(spacing: 0) {
            topNavigation
                .anchorPreference(key: HomeRecommendationArtworkKey.self, value: .bounds) {
                    HomeRecommendationArtworkLayout(navigation: $0)
                }
                .zIndex(1)
            dashboardScreen
                .ignoresSafeArea(.container, edges: .trailing)
                #if os(tvOS)
                .focusSection()
                #endif
        }
        .backgroundPreferenceValue(HomeRecommendationArtworkKey.self) { layout in
            if destination == .home, let artwork = layout.artwork {
                HomeRecommendationBackdrop(artwork: artwork, navigationHeight: Self.topNavigationHeight,
                                           navigationBounds: layout.navigation, contentTop: layout.contentTop)
            }
        }
        .background { dashboardArtwork }
        #if os(tvOS)
        .defaultFocus($focusedNavigation, dashboardDefaultFocus)
        .onChange(of: destination) { focusedGridEntry = nil }
        #else
        .defaultFocus($focusedNavigation, .home)
        #endif
        #else
        if #available(iOS 27.1, *) {
            touchLayout
                .onHingeChange { _, context in hasDuoHinge = context.hinge != nil }
                .onGeometryChange(for: DuoLayout.self) { geometry in
                    let divisions = geometry.reservedRegions(kind: .division, options: .includeInactive)
                    if let fold = divisions.first(where: { $0.isActive && $0.frame.height > $0.frame.width }),
                       fold.frame.minX >= 240, geometry.size.width - fold.frame.maxX >= 280 {
                        return .book(navigationWidth: fold.frame.minX, foldWidth: fold.frame.width)
                    }
                    if let fold = divisions.first(where: { $0.isActive && $0.frame.width > $0.frame.height }),
                       fold.frame.minY >= 160, geometry.size.width >= 280 {
                        return .portraitBook(previewHeight: fold.frame.minY, foldHeight: fold.frame.height)
                    }
                    if divisions.contains(where: \.isActive) { return .folded }
                    if !divisions.isEmpty { return .inner }
                    return .standard
                } action: { duoLayout = $0 }
                .onGeometryChange(for: CGFloat.self) { geometry in
                    layoutDirection == .rightToLeft ? geometry.safeAreaInsets.leading : geometry.safeAreaInsets.trailing
                } action: { duoRightSafeArea = $0 }
        } else {
            touchLayout
        }
        #endif
    }

    var dashboardScreen: some View {
        screen.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder var dashboardArtwork: some View {
        switch destination {
        case .home:
            DashboardBackdrop(entry: focusedDashboardEntry, catalog: catalog)
                .ignoresSafeArea()
        case .settings, .watchlist:
            EmptyView()
        #if targetEnvironment(macCatalyst)
        case .movieThemeReview:
            EmptyView()
        #endif
        case .search:
            DashboardBackdrop(entry: searchBackdropEntry, catalog: catalog, artworkBlur: 18)
                .ignoresSafeArea(.container)
        case .libraries, .collections, .collection, .recentTelevision, .homeShelf:
            #if os(tvOS)
            DashboardBackdrop(entry: focusedGridEntry ?? focusedWatchEntry?.entry, catalog: catalog)
                .ignoresSafeArea()
            #else
            EmptyView()
            #endif
        }
    }

    private var selectedNavigation: Destination {
        switch destination {
        case .recentTelevision, .collection:
            if case .homeShelf = libraryOrigin { .home }
            else { libraryOrigin }
        case .homeShelf: .home
        default: destination
        }
    }

    #if os(tvOS) || targetEnvironment(macCatalyst)
    #if os(tvOS)
    private static let topNavigationHeight: CGFloat = 84
    #else
    private static let topNavigationHeight: CGFloat = 58
    #endif

    var topNavigation: some View {
        #if os(tvOS)
        let labelWidth: CGFloat = 144
        let spacing: CGFloat = 20
        let inset: CGFloat = 48
        #else
        let labelWidth: CGFloat = 120
        let spacing: CGFloat = 12
        let inset: CGFloat = 22
        #endif
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) {
                wordmark.fixedSize().frame(width: labelWidth, alignment: .leading)
                Spacer(minLength: 0)
                navigationItems(bottom: false)
                Spacer(minLength: 0)
                Color.clear.frame(width: labelWidth, height: 1).accessibilityHidden(true)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                #if os(tvOS)
                navigationItems(bottom: false)
                #else
                navigationItems(bottom: false, iconsOnly: true)
                #endif
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, inset)
        .frame(height: Self.topNavigationHeight)
        #if os(tvOS)
        .focusSection()
        #endif
    }
    #else
    private var televisionBannerFolder: LibraryEntry? {
        let folder: LibraryEntry?
        switch destination {
        case .libraries, .collection:
            folder = libraryParents.last
        case .recentTelevision:
            folder = libraryParents.last ?? recentTelevisionFolder
        default:
            return nil
        }
        guard let folder, folder.title.item.isTelevisionFolder else { return nil }
        return folder
    }

    private var usesDuoRail: Bool {
        switch duoLayout {
        case .standard: hasDuoHinge
        case .inner: true
        case .book: touchBackAction != nil
        case .folded, .portraitBook: false
        }
    }

    private var floatingNavigationSurface: AnyShapeStyle {
        if hasDuoHinge && duoLayout == .standard {
            return AnyShapeStyle(theme.surface)
        }
        return AnyShapeStyle(.regularMaterial)
    }

    private var duoRightEdge: HorizontalEdge {
        layoutDirection == .rightToLeft ? .leading : .trailing
    }

    private static let duoRailWidth: CGFloat = 62
    private static let duoRailMargin: CGFloat = 8

    private var duoRailRightInset: CGFloat {
        max(Self.duoRailMargin, (duoRightSafeArea - Self.duoRailWidth) / 2)
    }

    private var duoMediaIsFullWidth: Bool {
        guard usesDuoRail else { return false }
        return switch destination {
        case .home, .libraries, .collections, .collection, .recentTelevision: true
        case .watchlist, .search, .settings, .homeShelf: false
        }
    }

    private var duoMediaScrollInsets: EdgeInsets {
        guard duoMediaIsFullWidth else { return EdgeInsets() }
        let edgeClearance = duoRailEdgeClearance ?? (Self.duoRailWidth + duoRailRightInset)
        let horizontal = edgeClearance + Self.duoRailMargin
        return EdgeInsets(top: 0, leading: duoRightEdge == .leading ? horizontal : 0,
                          bottom: duoRailHeight + duoRailRightInset + Self.duoRailMargin,
                          trailing: duoRightEdge == .trailing ? horizontal : 0)
    }

    private var usesTouchBack: Bool { usesDuoRail || UIDevice.current.userInterfaceIdiom == .pad }

    private var touchBackAction: (() -> Void)? {
        return switch destination {
        case .libraries where !libraryParents.isEmpty,
             .collection, .recentTelevision: goBackInLibrary
        case .homeShelf: { destination = .home }
        default: nil
        }
    }

    private var settingsPanelSidebarWidth: CGFloat {
        guard !usesDuoRail, case let .book(navigationWidth, foldWidth) = duoLayout else { return 0 }
        return navigationWidth + foldWidth
    }

    var touchLayout: some View {
        // Stop the dashboard's nested view types from expanding through the navigation modifiers.
        AnyView(dashboardScreen)
            .environment(\.duoMediaScrollInsets, duoMediaScrollInsets)
            .ignoresSafeArea(.container, edges: duoMediaIsFullWidth ? (duoRightEdge == .trailing ? .trailing : .leading) : [])
            .safeAreaInset(edge: .leading, spacing: 0) {
                if !usesDuoRail, case let .book(navigationWidth, foldWidth) = duoLayout {
                    bookNavigation
                        .frame(width: navigationWidth)
                        .padding(.trailing, foldWidth)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if duoLayout.isPortraitBook {
                    portraitBookNavigation
                } else if !duoLayout.isBook && !usesDuoRail {
                    bottomNavigation
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if !usesDuoRail {
                    VStack(spacing: 0) {
                        if case let .portraitBook(previewHeight, foldHeight) = duoLayout {
                            portraitBookRecommendations(height: previewHeight)
                                .padding(.bottom, foldHeight)
                                .background(theme.background)
                        }
                        touchHeader
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { touchHeaderHeight = $0 }
                    }
                }
            }
            .safeAreaInset(edge: duoRightEdge, spacing: 0) {
                if usesDuoRail && !duoMediaIsFullWidth {
                    let inset = Self.duoRailWidth + 2 * Self.duoRailMargin - duoRightSafeArea
                    if inset > 0 { Color.clear.frame(width: inset).allowsHitTesting(false) }
                }
            }
            .overlay {
                if #available(iOS 27.1, *), usesDuoRail {
                    duoNavigation
                        .ignoresSafeArea(.keyboard, edges: .bottom)
                        .ignoresSafeArea(
                            .container, edges: duoRightEdge == .trailing ? [.trailing, .bottom] : [.leading, .bottom]
                        )
                }
            }
            .backgroundPreferenceValue(HomeRecommendationArtworkKey.self) { layout in
                if destination == .home, let artwork = layout.artwork {
                    HomeRecommendationBackdrop(artwork: artwork, navigationHeight: usesDuoRail ? 0 : touchHeaderHeight,
                                               contentTop: layout.contentTop)
                }
            }
            .backgroundPreferenceValue(TelevisionBannerAnchor.self) { anchor in
                if let folder = televisionBannerFolder, let anchor {
                    televisionBanner(folder, top: anchor)
                }
            }
            .background {
                if televisionBannerFolder != nil {
                    theme.background.ignoresSafeArea()
                } else {
                    dashboardArtwork
                }
            }
    }

    private func portraitBookRecommendations(height: CGFloat) -> some View {
        let load = destination == .home ? nil : recommendationLoad
        return DuoBookRecommendations(entries: catalog.currentRecommendationCopies(recommendations),
                                      loading: catalog.linked && !resolvedInitialRecommendations,
                                      catalog: catalog, height: height)
            .task(id: load) {
                if let load { await loadRecommendations(load) }
            }
    }

    private func televisionBanner(_ folder: LibraryEntry, top: Anchor<CGPoint>) -> some View {
        GeometryReader { safeArea in
            let controlsHeight = usesDuoRail ? 0 : touchHeaderHeight
            let extensionHeight = safeArea.safeAreaInsets.top + controlsHeight
            GeometryReader { window in
                let height = (compactBrowsing && !usesDuoRail ? 280 : 450) + extensionHeight
                // Extend behind the top controls without moving the scroll view's content into them.
                let offset = min(0, window[top].y - extensionHeight)
                if offset + height > 0 {
                    MediaBackdrop(color: theme.background, catalog: catalog, entry: folder, sharpHeight: height)
                        .offset(y: offset)
                }
            }
            .ignoresSafeArea(.container, edges: [.top, .horizontal])
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var touchHeader: some View {
        let portraitBook = duoLayout.isPortraitBook
        return HStack {
            if (portraitBook || usesTouchBack), let back = touchBackAction {
                touchBackButton(action: back)
            } else if destination == .home && !duoLayout.isBook && !portraitBook {
                wordmark.accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 0)
            cornerSettingsButton
        }
        .padding(.leading, compactBrowsing ? 20 : 32)
        .padding(.trailing, 16)
        .padding(.vertical, 4)
    }

    @available(iOS 27.1, *)
    private var duoNavigation: some View {
        GeometryReader { geometry in
            let width = Self.duoRailWidth
            let margin = Self.duoRailMargin
            let rightInset = duoRailRightInset
            let rail = duoRailPlacement(in: geometry)

            VStack(spacing: 0) {
                cornerSettingsButton
                if let back = touchBackAction {
                    touchBackButton(rail: true, action: back).padding(.top, margin)
                }
                Spacer(minLength: margin)
                VStack(spacing: 2) {
                    navigationButton("Search", icon: "magnifyingglass", target: .search, bottom: true, minimumHeight: 44)
                    navigationButton("Watchlist", icon: "bookmark", target: .watchlist, bottom: true, minimumHeight: 44)
                    navigationButton("Collections", icon: "rectangle.stack.fill", target: .collections, bottom: true, minimumHeight: 44)
                    navigationButton("Libraries", icon: "rectangle.stack", target: .libraries, bottom: true, minimumHeight: 44)
                    navigationButton("Home", icon: "house", target: .home, bottom: true, minimumHeight: 44)
                }
                .padding(5)
                .background(floatingNavigationSurface, in: .capsule)
                .overlay { Capsule().strokeBorder(theme.secondary.opacity(0.19)).allowsHitTesting(false) }
                .accessibilityIdentifier("rift-duo-navigation")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { duoRailHeight = $0 }
            }
            .padding(.top, rail.top)
            .padding(.bottom, rightInset)
            .frame(width: width, height: geometry.size.height)
            .position(x: rail.centerX, y: geometry.size.height / 2)
            .onChange(of: geometry.size.width - rail.centerX + width / 2, initial: true) { _, clearance in
                duoRailEdgeClearance = clearance
            }
        }
    }

    @available(iOS 27.1, *)
    private func duoRailPlacement(in geometry: GeometryProxy) -> (centerX: CGFloat, top: CGFloat) {
        let width = Self.duoRailWidth
        let right = geometry.size.width - duoRailRightInset
        let statusFrames = geometry.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed)
            .map(\.frame)
            .filter { $0.maxX > right - width && $0.minX < right && $0.minY < geometry.size.height / 2 }
        let statusIndicator = statusFrames.filter { $0.width <= width && $0.height <= width }
            .min { $0.minY < $1.minY }
        return (statusIndicator?.midX ?? right - width / 2,
                (statusFrames.map(\.maxY).max() ?? 0) + Self.duoRailMargin)
    }

    private func touchBackButton(rail: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Back", systemImage: "chevron.backward")
                .labelStyle(DashboardNavigationLabelStyle(iconsOnly: rail))
                .font(.system(size: rail ? 20 : 16, weight: .medium))
                .padding(.horizontal, rail ? 0 : 12)
                .frame(minWidth: 44, minHeight: 44)
                .foregroundStyle(Color.primary)
                .background(floatingNavigationSurface, in: .capsule)
                .overlay { Capsule().strokeBorder(theme.secondary.opacity(0.19)).allowsHitTesting(false) }
                .contentShape(.capsule)
        }
        .buttonStyle(DashboardButtonStyle())
        .accessibilityLabel("Back")
        .accessibilityIdentifier("rift-library-back")
    }

    private var cornerSettingsButton: some View {
        Button(action: toggleSettingsPanel) {
            Label("Settings", systemImage: "gearshape")
                .labelStyle(.iconOnly)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .foregroundStyle(settingsPresented ? theme.accent : Color.primary)
                .background(floatingNavigationSurface, in: .circle)
                .background(settingsPresented ? theme.accent.opacity(0.14) : .clear, in: .circle)
                .overlay { Circle().strokeBorder(theme.secondary.opacity(0.19)).allowsHitTesting(false) }
                .contentShape(.circle)
        }
        .buttonStyle(DashboardButtonStyle())
        .focused($focusedNavigation, equals: .settings)
        .accessibilityAddTraits(settingsPresented ? [.isSelected] : [])
        .accessibilityIdentifier(usesDuoRail ? "rift-duo-settings" : "rift-corner-settings")
        .anchorPreference(key: SettingsCogAnchor.self, value: .bounds) { $0 }
    }

    var bookNavigation: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                wordmark
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 14)
                    .padding(.bottom, 12)
                navigationItems(bottom: false, sidebar: true)
            }
            .padding(16)
        }
        .background(.regularMaterial)
        .accessibilityIdentifier("rift-book-navigation")
    }

    private var portraitBookNavigation: some View {
        HStack(spacing: 4) { navigationItems(bottom: true, minimumHeight: 54) }
            .padding(4)
            .background(floatingNavigationSurface, in: .capsule)
            .overlay { Capsule().strokeBorder(theme.secondary.opacity(0.19)).allowsHitTesting(false) }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .background(theme.background)
            .accessibilityIdentifier("rift-duo-portrait-navigation")
    }

    var bottomNavigation: some View {
        let background = UIDevice.current.userInterfaceIdiom == .pad && destination == .home
            ? AnyShapeStyle(theme.surface) : AnyShapeStyle(.regularMaterial)
        return HStack(spacing: 2) { navigationItems(bottom: true) }
            .padding(5)
            .background(background, in: .capsule)
            .overlay { Capsule().strokeBorder(theme.secondary.opacity(0.19)) }
            .frame(maxWidth: duoLayout == .folded ? 500 : 440)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .accessibilityIdentifier("rift-bottom-navigation")
    }
    #endif

    @ViewBuilder func navigationItems(bottom: Bool, iconsOnly: Bool = false, sidebar: Bool = false,
                                     minimumHeight: CGFloat = 42) -> some View {
        navigationButton("Home", icon: "house", target: .home, bottom: bottom, iconsOnly: iconsOnly,
                         sidebar: sidebar, minimumHeight: minimumHeight)
        navigationButton("Libraries", icon: "rectangle.stack", target: .libraries, bottom: bottom, iconsOnly: iconsOnly,
                         sidebar: sidebar, minimumHeight: minimumHeight)
        navigationButton("Collections", icon: "rectangle.stack.fill", target: .collections, bottom: bottom, iconsOnly: iconsOnly,
                         sidebar: sidebar, minimumHeight: minimumHeight)
        navigationButton("Watchlist", icon: "bookmark", target: .watchlist, bottom: bottom, iconsOnly: iconsOnly,
                         sidebar: sidebar, minimumHeight: minimumHeight)
        navigationButton("Search", icon: "magnifyingglass", target: .search, bottom: bottom, iconsOnly: iconsOnly,
                         sidebar: sidebar, minimumHeight: minimumHeight)
        #if targetEnvironment(macCatalyst)
        if catalog.movieThemes.showsReviewTab || destination == .movieThemeReview {
            navigationButton("Movie Themes", icon: "waveform", target: .movieThemeReview, bottom: bottom,
                             iconsOnly: iconsOnly, sidebar: sidebar)
        }
        #endif
        #if os(tvOS) || targetEnvironment(macCatalyst)
        navigationButton("Settings", icon: "gearshape", target: .settings, bottom: bottom, iconsOnly: iconsOnly,
                         sidebar: sidebar)
        #endif
    }

    private func navigationButton(_ name: String, icon: String, target: Destination,
                                  bottom: Bool, iconsOnly: Bool = false, sidebar: Bool = false,
                                  minimumHeight: CGFloat = 42) -> some View {
        let selected = selectedNavigation == target || (target == .settings && settingsPresented)
        let focused = focusedNavigation == target
        return Button {
            #if os(tvOS) || targetEnvironment(macCatalyst)
            if target == .settings {
                toggleSettingsPanel()
                return
            }
            if settingsPresented { closeSettingsPanel() }
            #if os(tvOS)
            dashboardDefaultFocus = .home
            #endif
            #endif
            if target == .libraries { libraryParents = [] }
            destination = target
        } label: {
            #if os(tvOS)
            topNavigationLabel(name, icon: icon, target: target, selected: selected, focused: focused, iconsOnly: iconsOnly)
            #else
            if bottom {
                let tab = VStack(spacing: 3) {
                    Image(systemName: icon).font(.system(size: 18, weight: .medium))
                    Text(name).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                }
                .frame(maxWidth: .infinity, minHeight: minimumHeight)
                .foregroundStyle(selected ? theme.accent : Color.primary)
                .background(selected ? theme.accent.opacity(0.14) : .clear, in: .capsule)
                #if os(iOS) && !targetEnvironment(macCatalyst)
                if duoLayout.isPortraitBook {
                    tab.contentShape(.rect)
                } else {
                    tab
                }
                #else
                tab
                #endif
            } else if sidebar {
                Label(name, systemImage: icon)
                    .font(.body.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? theme.accent : Color.primary)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
                    .background(selected ? theme.accent.opacity(0.14) : .clear, in: .rect(cornerRadius: 12))
            } else {
                topNavigationLabel(name, icon: icon, target: target, selected: selected, focused: focused, iconsOnly: iconsOnly)
            }
            #endif
        }
        .buttonStyle(DashboardButtonStyle())
        .focused($focusedNavigation, equals: target)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func topNavigationLabel(_ name: String, icon: String, target: Destination,
                                    selected: Bool, focused: Bool, iconsOnly: Bool) -> some View {
        #if os(tvOS)
        let size: CGFloat = 27
        let inset: CGFloat = 20
        let height: CGFloat = 54
        #else
        let size: CGFloat = 16
        let inset: CGFloat = 14
        let height: CGFloat = 38
        #endif
        return Label {
            Text(name)
        } icon: {
            Image(systemName: icon)
                #if os(tvOS) || targetEnvironment(macCatalyst)
                .anchorPreference(key: SettingsCogAnchor.self, value: .bounds) { target == .settings ? $0 : nil }
                #endif
        }
        .labelStyle(DashboardNavigationLabelStyle(iconsOnly: iconsOnly))
        .font(.system(size: size, weight: selected ? .semibold : .medium))
        .foregroundStyle(focused ? theme.background : (selected ? theme.accent : Color.primary))
        .padding(.horizontal, inset)
        .frame(height: height)
        .background(focused ? theme.accent : (selected ? theme.surface.opacity(0.9) : .clear), in: .capsule)
        #if targetEnvironment(macCatalyst)
        .contentShape(.rect)
        #endif
    }

    var focusedDashboardEntry: LibraryEntry? {
        #if os(tvOS)
        if let focusedWatchEntry { return focusedWatchEntry.entry }
        guard let focus = focusedPoster else { return nil }
        if focus.libraryID == RiftCatalog.seasonalShelfID {
            return catalog.seasonalMovies.first(where: { $0.shelfID == focus.entryID })
        }
        guard let library = homeLibraries.first(where: { $0.id == focus.libraryID }) else { return nil }
        return recentEntries(for: library).first(where: { $0.shelfID == focus.entryID })
        #else
        return nil
        #endif
    }

    private var recommendationLoad: RecommendationLoadTrigger {
        let signals = catalog.recommendationSignals
        let awaitingHistory = signals.isEmpty && catalog.linked &&
            (!discoveringAtLaunch.isEmpty || (!catalog.includedLibrarySources.isEmpty && !catalog.loadedWatchHistory))
        return RecommendationLoadTrigger(libraries: revisions(for: catalog.includedLibrarySources),
                                         signals: signals, active: scenePhase == .active,
                                         awaitingHistory: awaitingHistory)
    }

    private func loadRecommendations(_ load: RecommendationLoadTrigger) async {
        homeViewport.pendingRecommendations = nil
        guard load.active, !load.awaitingHistory else { return }
        let entries = await catalog.homeRecommendations(from: load.signals)
        guard !Task.isCancelled else { return }
        homeViewport.pendingRecommendations = entries
        applyPendingHomeRecommendations()
    }

    var dashboard: some View {
        let load = recommendationLoad
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let trailingInset: CGFloat = duoMediaIsFullWidth ? 0 : 16
        let statusInsets = duoMediaScrollInsets
        #else
        let trailingInset: CGFloat = 16
        let statusInsets = EdgeInsets()
        #endif
        #if os(tvOS)
        let gap: CGFloat = 32
        let inset: CGFloat = 48
        #elseif targetEnvironment(macCatalyst)
        let gap: CGFloat = 24
        let inset: CGFloat = 28
        #else
        let gap: CGFloat = 20
        let inset: CGFloat = compactBrowsing ? 20 : 32
        #endif
        return ScrollView {
            Group {
                #if os(tvOS)
                VStack(alignment: .leading, spacing: gap) {
                    homeContent(gap: gap, statusInsets: statusInsets)
                }
                #elseif targetEnvironment(macCatalyst)
                LazyVStack(alignment: .leading, spacing: gap) {
                    homeContent(gap: gap, statusInsets: statusInsets)
                }
                #else
                LazyVStack(alignment: .leading, spacing: gap) {
                    HomeShelves { AnyView(homeContent(gap: gap, statusInsets: statusInsets)) }
                }
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 8, leading: inset, bottom: gap, trailing: trailingInset))
            .transformAnchorPreference(key: HomeRecommendationArtworkKey.self, value: .top) { layout, anchor in
                layout.contentTop = anchor
            }
            #if targetEnvironment(macCatalyst)
            .dashboardMouseDrag(.vertical) { dragging in
                homeViewport.mouseDragging = dragging
                applyPendingHomeRecommendations()
            }
            #endif
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .contentMargins(.bottom, duoMediaScrollInsets.bottom, for: .scrollContent)
        #endif
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top <= 12
        } action: { _, nearTop in
            homeViewport.nearTop = nearTop
            applyPendingHomeRecommendations()
        }
        .onScrollPhaseChange { _, phase in
            guard homeViewport.scrollPhaseActive != phase.isScrolling else { return }
            homeViewport.scrollPhaseActive = phase.isScrolling
            applyPendingHomeRecommendations()
        }
        .onDisappear {
            homeViewport.scrollPhaseActive = false
            homeViewport.mouseDragging = false
            homeViewport.nearTop = true
        }
        .task(id: load) { await loadRecommendations(load) }
        .background {
            // Start each recent feed independently of when its shelf enters the viewport.
            ZStack { homeRecentLoaders }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func applyPendingHomeRecommendations() {
        guard homeViewport.nearTop, !homeViewport.isScrolling,
              let entries = homeViewport.pendingRecommendations else { return }
        homeViewport.pendingRecommendations = nil
        recommendations = entries
        resolvedInitialRecommendations = true
        catalog.rememberHomeRecommendations(entries)
    }

    @ViewBuilder private func homeContent(gap: CGFloat, statusInsets: EdgeInsets) -> some View {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let usesDuoLayout = hasDuoHinge || duoLayout != .standard
        if usesDuoRail { wordmark.accessibilityAddTraits(.isHeader) }
        #else
        let usesDuoLayout = false
        #endif
        let picks = catalog.currentRecommendationCopies(recommendations)
        let ready = catalog.downloads.ready
        let downloads = OfflineDownloadShelf.Kind.allCases.compactMap { kind -> (kind: OfflineDownloadShelf.Kind, items: [OfflineDownload])? in
            let items = kind.items(from: ready)
            return items.isEmpty ? nil : (kind, items)
        }
        // Keep the nested shelf types out of the dashboard's combined view type.
        let watchShelf = AnyView(continueWatchingShelf)
        let firstShelf = downloads.first.map { download in
            AnyView(OfflineDownloadShelf(kind: download.kind, items: download.items, catalog: catalog,
                                         compact: compactBrowsing) { clip = $0 })
        } ?? watchShelf
        let hero = HomeRecommendationHero(entries: picks, reservesSpace: catalog.linked && !resolvedInitialRecommendations,
                                          catalog: catalog, compact: compactBrowsing, usesDuoLayout: usesDuoLayout,
                                          active: scenePhase == .active && !showsLaunchScreen &&
                                              selectedTitle == nil && clip == nil && !settingsPresented,
                                          isScrolling: { homeViewport.isScrolling },
                                          rowSpacing: gap, contentInsets: statusInsets) { entry in
            if let library = catalog.libraryDestination(entry.title.library.id) {
                openRecent(entry, libraryID: library.id, shelfID: nil)
            }
        } firstShelf: { firstShelf }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if !duoLayout.isPortraitBook {
            hero
        } else {
            firstShelf
        }
        #else
        hero
        #endif
        ForEach(downloads.dropFirst(), id: \.kind) { download in
            OfflineDownloadShelf(kind: download.kind, items: download.items, catalog: catalog, compact: compactBrowsing) { clip = $0 }
        }
        if !downloads.isEmpty { watchShelf }
        if !catalog.linked || catalog.libraries.isEmpty {
            homeStatus
                .frame(maxWidth: 800, alignment: .leading)
                .padding(.leading, statusInsets.leading)
                .padding(.trailing, statusInsets.trailing)
                .padding(.vertical, gap)
        }
        if catalog.loading && catalog.libraries.isEmpty {
            DashboardPosterShelf(compact: compactBrowsing, loadingCard: .poster) { _ in EmptyView() }
        }
        homeLibraryStatus
            .padding(.leading, statusInsets.leading)
            .padding(.trailing, statusInsets.trailing)
        ForEach(orderedHomeSections) { section in
            switch section {
            case .seasonalMovies(let title): AnyView(seasonalShelf(title))
            case .recentCollections: AnyView(recentCollections)
            case .recentLibrary(let library): AnyView(recentlyAdded(library))
            case .pinnedLibraries: AnyView(dashboardPins)
            }
        }
        if catalog.personalFiles.folderName != nil {
            PersonalFilesShelf(library: catalog.personalFiles, compact: compactBrowsing) { clip = $0 }
        }
    }

    @ViewBuilder var dashboardPins: some View {
        if !catalog.pinnedLibraries.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HomeSectionHeading(title: "Pinned Libraries", icon: .pins)
                DashboardHorizontalScroll {
                    HStack(spacing: 22) {
                        ForEach(catalog.pinnedLibraries) { library in
                            Button {
                                browseLibrary(library.id)
                            } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(library.name)
                                        Text(library.connectionName).font(.caption).foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    HomeSectionIcon.library(library)
                                }
                            }
                            .accessibilityIdentifier("rift-home-pin")
                        }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: catalog.pinnedLibraries.map(\.id))
                    .padding(12)
                }
                #if os(tvOS)
                .focusSection()
                #endif
            }
        }
    }

    func dashboardPosters(_ entries: [LibraryEntry], libraryID: String, shelfID: String?, loading: Bool) -> some View {
        DashboardPosterShelf(compact: compactBrowsing, itemIDs: entries.map(\.shelfID),
                             loadingCard: loading ? .poster : nil) { width in
            ForEach(entries, id: \.shelfID) { entry in
                #if os(tvOS)
                let focus = PosterSelection(libraryID: libraryID, entryID: entry.shelfID)
                let focused = focusedPoster == focus
                #else
                let focused = false
                #endif
                MediaCopyCard(entry: entry, catalog: catalog, shelfID: shelfID) { resolved in
                    Button {
                        openRecent(resolved, libraryID: libraryID, shelfID: shelfID)
                    } label: {
                        DashboardPoster(entry: resolved, catalog: catalog, width: width, focused: focused)
                    }
                    .buttonStyle(DashboardButtonStyle())
                    #if os(tvOS)
                    .focused($focusedPoster, equals: focus)
                    #endif
                    .accessibilityLabel(resolved.title.displayName)
                    .accessibilityValue(homePosterAccessibilityValue(resolved))
                    .accessibilityIdentifier("plex-recent-title")
                    .watchStatusMenu(resolved, catalog: catalog)
                }
                .transition(.opacity)
            }
        }
    }

    private func homePosterAccessibilityValue(_ entry: LibraryEntry) -> String {
        var details: [String] = []
        if catalog.isWatched(entry) { details.append("Watched.") }
        details.append(entry.availabilityDescription)
        return details.joined(separator: " ")
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
private struct HomeShelves: View {
    // Resolve the shelf view types after the navigation and presentation views have been built.
    let content: () -> AnyView

    var body: some View { content() }
}
#endif

private struct PersonalFilesRefresh: Equatable {
    let active: Bool
    let revision: UUID
}

struct PlexLinkScreen: View {
    @Environment(\.riftTheme) private var theme
    let catalog: RiftCatalog
    @Environment(\.dismiss) private var dismiss
    @State private var pin: PlexClient.PIN?
    @State private var error: String?
    @State private var attempt = 0
    @State private var showsDiagnostics = false

    private func qrImage(for link: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SetupConnectionTitle(provider: .plex, title: "Link Plex")
                if let pin {
                    SetupGuide(symbol: "link", title: "Approve this device in Plex",
                               detail: "Go to plex.tv/link on a phone or computer, sign in to Plex, and enter the code below. Rift continues once Plex approves the link.")
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 22) { linkDetails(pin) }
                        VStack(alignment: .leading, spacing: 16) { linkDetails(pin) }
                    }
                    .modifier(SetupPanel())
                }
                if let error {
                    Text(error).foregroundStyle(theme.secondary)
                    Button("Generate a New Code") { attempt += 1 }
                        .buttonStyle(.borderedProminent)
                    Button("Diagnostics", systemImage: "list.bullet.rectangle") { showsDiagnostics = true }
                        .buttonStyle(.bordered)
                } else {
                    ProgressView(pin == nil ? "Requesting a code from Plex…" : "Waiting for Plex to approve this device…")
                }
                Button("Cancel") { dismiss() }.buttonStyle(.bordered)
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(30)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { RiftWaveBackdrop().ignoresSafeArea() }
        .sheet(isPresented: $showsDiagnostics) { DiagnosticsScreen() }
        .task(id: attempt) {
            pin = nil
            error = nil
            do {
                let generated = try await catalog.generatePIN()
                try Task.checkCancellation()
                pin = generated
                try await catalog.finishLink(generated)
                dismiss()
            } catch PlexError.expired {
                guard !Task.isCancelled else { return }
                let explanation = MediaServerFailure.plexLinkExpired.explanation
                self.error = "\(explanation.code) · \(explanation.title). \(explanation.nextStep)"
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func linkDetails(_ pin: PlexClient.PIN) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Plex link code").font(.callout).foregroundStyle(theme.secondary)
            Text(pin.code).font(.system(.largeTitle, design: .monospaced).bold())
                .foregroundStyle(theme.accent)
                .accessibilityIdentifier("rift-plex-link-code")
        }
        #if os(tvOS)
        if let qrCode = qrImage(for: pin.link) {
            Image(decorative: qrCode, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 142, height: 142)
                .padding(10)
                .background(.white, in: .rect(cornerRadius: 8))
                .accessibilityHidden(true)
        }
        #else
        Link("Open Plex Link", destination: pin.link)
            .buttonStyle(.borderedProminent)
            .tint(theme.primaryButton)
        #endif
    }
}

struct MediaBackdrop: View {
    let color: Color
    let load: @MainActor @Sendable () async -> UIImage?
    private let revision: [[String]]
    private let fillsContainer: Bool
    private let fallbackImage: UIImage?
    private let sharpHeight: CGFloat?
    @State private var image: UIImage?

    init(color: Color, fillsContainer: Bool = false, fallbackImage: UIImage? = nil,
         load: @escaping @MainActor @Sendable () async -> UIImage?) {
        self.color = color
        self.load = load
        self.fillsContainer = fillsContainer
        self.fallbackImage = fallbackImage
        sharpHeight = nil
        revision = []
    }

    init(color: Color, catalog: RiftCatalog, entry: LibraryEntry, item: MediaItem? = nil, sharpHeight: CGFloat? = nil) {
        let request = catalog.artworkRequest(for: entry, item: item)
        let kind: MediaArtworkKind = sharpHeight == nil ? .backdrop : .detailBackdrop
        self.color = color
        self.sharpHeight = sharpHeight
        load = { await catalog.artwork(for: request, kind: kind) }
        fillsContainer = false
        fallbackImage = nil
        revision = request.revision(for: kind)
    }

    var body: some View {
        GeometryReader { geometry in
            if let image = image ?? fallbackImage {
                let width = geometry.size.width
                let height = geometry.size.height
                let overflow: CGFloat = sharpHeight == nil ? 64 : 0
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width + overflow, height: height + overflow)
                    .clipped()
                    .blur(radius: sharpHeight == nil ? 20 : 0)
                    .frame(width: width, height: height)
                    .clipped()
                    .overlay {
                        LinearGradient(stops: [
                            .init(color: color.opacity(sharpHeight == nil ? 0.54 : 0.12), location: 0),
                            .init(color: color.opacity(sharpHeight == nil ? 0.62 : 0.46), location: sharpHeight == nil ? 0.45 : 0.50),
                            .init(color: fillsContainer ? color.opacity(0.9) : color, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
                    .overlay {
                        if sharpHeight != nil {
                            LinearGradient(colors: [color.opacity(0.68), color.opacity(0.12), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                        }
                    }
            }
        }
        #if os(tvOS)
        .frame(height: sharpHeight ?? (fillsContainer ? nil : 410))
        #else
        .frame(height: sharpHeight ?? (fillsContainer ? nil : 280))
        #endif
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: revision) {
            let artwork = await load()
            if !Task.isCancelled { image = artwork }
        }
    }
}

struct MediaPoster: View {
    @Environment(\.riftTheme) private var theme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entry: LibraryEntry
    let catalog: RiftCatalog
    var item: MediaItem? = nil
    var glowsWhileLoading = false
    var showsSources = true
    var seriesPoster = false
    @State private var image: UIImage?
    @State private var kind: MediaArtworkKind?
    @State private var loadedArtwork = false

    private struct ArtworkRevision: Equatable {
        let kind: MediaArtworkKind
        let sources: [[String]]
    }

    var body: some View {
        let item = item ?? entry.title.item
        let request = catalog.artworkRequest(for: entry, item: item, seriesPoster: seriesPoster)
        let visibleImage = image ?? (glowsWhileLoading && !seriesPoster ? catalog.preparedHomePoster(for: request) : nil)
        Rectangle()
            .fill(theme.surface)
            .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
            .overlay {
                ZStack {
                    if glowsWhileLoading && !loadedArtwork && visibleImage == nil {
                        PosterLoadingGlow().transition(.opacity)
                    }
                    if let image = visibleImage {
                        GeometryReader { geometry in
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                        .transition(.opacity)
                        .zIndex(1)
                    } else if !glowsWhileLoading || loadedArtwork {
                        Image(systemName: item.isCollection ? "rectangle.stack" : item.type == "movie" ? "film" : "play.tv")
                            .font(.title)
                            .transition(.opacity)
                    }
                }
            }
            .clipShape(.rect(cornerRadius: 10))
            .overlay(alignment: .topTrailing) {
                if catalog.isWatched(entry, item: item) {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(.black.opacity(0.8), in: .circle)
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .posterSourceBadges(showsSources ? entry.availableLibraries.map(\.sourceBadge) : [])
            .accessibilityHidden(true)
            .onGeometryChange(for: MediaArtworkKind?.self) { geometry in
                let pixelWidth = geometry.size.width * displayScale
                guard pixelWidth > 0 else { return nil }
                return pixelWidth <= CGFloat(MediaArtworkKind.thumbnail.width) ? .thumbnail : .poster
            } action: { kind = $0 }
            .task(id: kind.map { ArtworkRevision(kind: $0, sources: request.revision(for: $0)) }) {
                guard let kind else { return }
                let artwork = await catalog.artwork(for: request, kind: kind)
                guard !Task.isCancelled else { return }
                if glowsWhileLoading {
                    guard artwork != nil || image == nil else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                        image = artwork
                        loadedArtwork = true
                    }
                } else {
                    image = artwork
                }
            }
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
struct DuoPlaybackBrowser: View {
    let catalog: RiftCatalog
    let play: (Clip) -> Void
    @State private var libraryID: String?
    @State private var parents: [LibraryEntry] = []
    @State private var selection: Selection?

    private struct Selection: Identifiable {
        let entry: LibraryEntry
        let copies: LinkedTitleCopies?
        let seriesNavigation: SeriesNavigation
        var id: String { entry.id }
    }

    var body: some View {
        ZStack {
            libraryBrowser
                .opacity(selection == nil ? 1 : 0)
                .allowsHitTesting(selection == nil)
                .accessibilityHidden(selection != nil)
            if let selection {
                VStack(spacing: 0) {
                    Button("Back to Library", systemImage: "chevron.left") { self.selection = nil }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    MediaTitleScreen(entry: selection.entry, catalog: catalog, shelfID: nil,
                                     liveCopies: selection.copies, compact: true, embedded: true,
                                     seriesNavigation: SeriesNavigation(knownShow: selection.seriesNavigation.knownShow) { series in
                        self.selection = nil
                        selection.seriesNavigation.open(series)
                    }) { clip in
                        self.selection = nil
                        play(clip)
                    }
                    .id(selection.id)
                }
            }
        }
    }

    @ViewBuilder private var libraryBrowser: some View {
        let libraries = catalog.includedLibraries
        if let library = libraries.first(where: { $0.id == libraryID }) ?? libraries.first {
            VStack(spacing: 0) {
                if libraries.count > 1 {
                    Menu("Switch Library", systemImage: "rectangle.stack") {
                        ForEach(libraries) { choice in
                            Button {
                                if choice.id != library.id {
                                    parents = []
                                    libraryID = choice.id
                                }
                            } label: {
                                if library.id == choice.id { Label(choice.name, systemImage: "checkmark") }
                                else { Text(choice.name) }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                RiftLibraryBrowser(library: library, catalog: catalog, compact: true, playTitle: { entry, copies, navigation in
                    selection = Selection(entry: entry, copies: copies, seriesNavigation: navigation)
                }, playClip: play, goBack: {
                    if !parents.isEmpty { parents.removeLast() }
                }, initialFolder: nil, rootBackLabel: "Libraries", parents: $parents)
                .id(library.id)
                .onChange(of: library.id) { parents = [] }
            }
        } else {
            ContentUnavailableView("No Libraries", systemImage: "rectangle.stack",
                                   description: Text("Add a media server or include a library in Rift to browse here."))
        }
    }
}
#endif

struct SeriesNavigation {
    let knownShow: LibraryEntry?
    let open: (LibraryEntry) -> Void
}

struct SeriesTitleLink: View {
    let entry: LibraryEntry
    let catalog: RiftCatalog
    var item: MediaItem?
    let wide: Bool
    let navigation: SeriesNavigation
    @State private var resolvedShow: LibraryEntry?
    @State private var loading = true
    @State private var retry = 0

    private var sources: [MediaTitle] {
        entry.sources.map { source in
            guard source.id == entry.id, let item,
                  item.seriesID != nil || (source.item.seriesID == nil && item.series != nil) else { return source }
            return MediaTitle(item: item, library: source.library)
        }
    }

    var body: some View {
        let show = navigation.knownShow ?? resolvedShow
        let name = show?.title.item.title ?? item?.series ?? entry.title.item.series
        let candidates = sources
        let revision = candidates.map { [$0.id, $0.item.seriesID ?? "", $0.item.series ?? "", $0.library.base.absoluteString] }
        Button {
            if let show { navigation.open(show) }
            else { retry += 1 }
        } label: {
            HStack(spacing: 10) {
                if let show {
                    MediaTitleTreatment(entry: show, catalog: catalog, name: show.title.item.title,
                                        wide: wide, resolveShowMetadata: true)
                } else {
                    Text(name ?? "Go to Show")
                        .font(wide ? .largeTitle.bold() : .title.bold())
                        .fixedSize(horizontal: false, vertical: true)
                }
                Image(systemName: "chevron.forward")
                    .font(.callout.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        #if os(tvOS)
        .buttonStyle(MediaGridButtonStyle())
        #else
        .buttonStyle(.plain)
        #endif
        .disabled(show == nil && loading)
        .accessibilityLabel(name.map { "Go to \($0)" } ?? "Go to Show")
        .accessibilityIdentifier("rift-open-series")
        .task(id: revision + [[String(retry)]]) {
            guard navigation.knownShow == nil else { return }
            loading = true
            resolvedShow = nil
            let series = await catalog.parentSeries(of: candidates)
            guard !Task.isCancelled else { return }
            resolvedShow = series
            loading = false
        }
    }
}

struct MediaTitleTreatment: View {
    let entry: LibraryEntry
    let catalog: RiftCatalog
    let name: String
    var item: MediaItem?
    var wide = false
    var resolveShowMetadata = false
    @State private var logo: UIImage?

    var body: some View {
        let request = catalog.artworkRequest(for: entry, item: item)
        Group {
            if let logo {
                Image(uiImage: logo)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: wide ? 420 : 245, maxHeight: wide ? 112 : 72, alignment: .leading)
                    .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                    .accessibilityLabel(name)
                    .accessibilityIdentifier("rift-title-logo")
            } else {
                Text(name)
                    .font(wide ? .largeTitle.bold() : .title.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("rift-title-text")
            }
        }
        .accessibilityAddTraits(.isHeader)
        .task(id: request.revision(for: .titleLogo)) {
            let image = await catalog.titleLogo(for: request, resolveShowMetadata: resolveShowMetadata)
            if !Task.isCancelled { logo = image }
        }
    }
}

#if os(tvOS)
private struct TelevisionTitlePanel<Content: View>: View {
    @ViewBuilder let content: (Binding<Bool>) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedSynopsis = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(0.38)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                content($expandedSynopsis)
                    .frame(width: expandedSynopsis ? max(0, geometry.size.width - 24) : min(1_440, max(0, geometry.size.width - 80)),
                           height: expandedSynopsis ? max(0, geometry.size.height - 20) : min(820, max(0, geometry.size.height - 64)))
                    .mask { softenedEdges }
                    .accessibilityAddTraits(.isModal)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: expandedSynopsis)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var softenedEdges: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 1_140
            edgeFade(length: geometry.size.width, start: compact ? 20 : 52, end: compact ? 20 : 52,
                     from: .leading, to: .trailing)
                .mask {
                    edgeFade(length: geometry.size.height, start: compact ? 22 : 44, end: 24,
                             from: .top, to: .bottom)
                }
        }
    }

    private func edgeFade(length: CGFloat, start: CGFloat, end: CGFloat, from: UnitPoint, to: UnitPoint) -> LinearGradient {
        let leading = min(0.25, start / max(1, length))
        let trailing = min(0.25, end / max(1, length))
        return LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.68), location: leading * 0.42),
            .init(color: .black, location: leading),
            .init(color: .black, location: 1 - trailing),
            .init(color: .black.opacity(0.68), location: 1 - trailing * 0.42),
            .init(color: .clear, location: 1)
        ], startPoint: from, endPoint: to)
    }
}

private struct TelevisionSynopsisLayout: Layout {
    let posterHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measurements(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        let layout = measurements(width: bounds.width, subviews: subviews)
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: childProposal)
        subviews.dropFirst().first?.place(at: CGPoint(x: bounds.minX, y: bounds.minY + layout.synopsisTop),
                                         anchor: .topLeading, proposal: childProposal)
    }

    private func measurements(width: CGFloat?, subviews: Subviews) -> (size: CGSize, synopsisTop: CGFloat) {
        let proposal = ProposedViewSize(width: width, height: nil)
        let heading = subviews.first?.sizeThatFits(proposal) ?? .zero
        let synopsis = subviews.dropFirst().first?.sizeThatFits(proposal) ?? .zero
        let measuredWidth = width ?? max(heading.width, synopsis.width)
        guard synopsis.height > 0 else { return (CGSize(width: measuredWidth, height: heading.height), 0) }
        let alignmentOffset = synopsis.height > posterHeight * 0.28 ? synopsis.height / 2 : synopsis.height
        let synopsisTop = max(heading.height + 24, posterHeight - alignmentOffset)
        return (CGSize(width: measuredWidth, height: synopsisTop + synopsis.height), synopsisTop)
    }
}
#endif

private struct MediaTitleScreen: View {
    @Environment(\.riftTheme) private var theme
    let entry: LibraryEntry
    let catalog: RiftCatalog
    let shelfID: String?
    let liveCopies: LinkedTitleCopies?
    let compact: Bool
    var fromWatchlist = false
    var checkingWatchlistCopies = false
    var embedded = false
    var edgeToEdge = false
    var sideInsets = EdgeInsets()
    var expandedSynopsis: Binding<Bool> = .constant(false)
    let seriesNavigation: SeriesNavigation
    let play: (Clip) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var details: MediaItem?
    @State private var preferredSourceDetails: MediaTitle?
    @State private var detailError: String?
    @State private var detailAttempt = 0
    @State private var error: String?
    @State private var playbackRequest: PlaybackRequest?
    @State private var openingOn: String?
    @State private var showDiagnostics = false
    @State private var openingTrailer = false
    @State private var resolvedWatchCopies: [MediaTitle] = []
    @State private var resolvedWatchlistCopies: [MediaTitle] = []
    @State private var checkedWatchlistCopies = false
    @State private var resolvedShelfCopies: [MediaTitle] = []
    @State private var checkedShelfCopies: [String] = []
    @State private var checkedWatchCopies: [WatchBookmark.Source] = []
    @State private var wide = false
    #if os(tvOS)
    @State private var detailsViewportHeight: CGFloat = 0
    @State private var titleHeadingHeight: CGFloat = 0
    @State private var fullSynopsisHeight: CGFloat = 0
    @State private var returningToSynopsis = false
    @ScaledMetric(relativeTo: .body) private var synopsisLineHeight: CGFloat = 36
    @FocusState private var detailsFocus: TelevisionDetailsFocus?
    @FocusState private var synopsisReaderFocused: Bool

    private enum TelevisionDetailsFocus: Hashable { case playback, synopsis }
    #endif

    private struct PlaybackRequest: Identifiable {
        let id = UUID()
        let source: MediaTitle?
        let restart: Bool
        let selectedAt = Date()
    }

    private var title: MediaTitle { entry.title }
    private var listedEntry: LibraryEntry {
        if let liveCopies { return liveCopies.entry }
        guard let shelfID, let shelf = catalog.joinedShelves[shelfID] else { return entry }
        return shelf.entries.first { group in
            group.sources.contains { $0.id == title.id }
        }?.addingCopies(entry.sources) ?? entry
    }

    private var availableEntry: LibraryEntry {
        listedEntry.addingCopies(resolvedShelfCopies + resolvedWatchlistCopies + resolvedWatchCopies)
    }

    private var shelfCopySources: [MediaLibrary] {
        guard ["movie", "episode"].contains(title.item.type) else { return [] }
        return catalog.missingLibrarySources(for: listedEntry)
    }

    private var missingWatchCopies: [WatchBookmark.Source] {
        let listed = listedEntry
        guard let bookmark = catalog.watchHistory.bookmark(for: listed), bookmark.resumeSource != nil else { return [] }
        let known = Set(listed.sources.map(WatchBookmark.Source.init))
        let libraries = Set(catalog.includedLibrarySources.map(\.id))
        return bookmark.sources.filter { !known.contains($0) && libraries.contains($0.libraryID) }
    }

    private var shelfCopyRevision: [String] {
        shelfCopySources.map { "\($0.id)@\($0.base)" }
    }

    private var checkingPlaybackCopies: Bool {
        liveCopies?.loading == true || shelfCopyRevision != checkedShelfCopies ||
            missingWatchCopies != checkedWatchCopies || (checkingWatchlistCopies && !checkedWatchlistCopies)
    }

    private var readyPlaybackRequest: PlaybackRequest? {
        checkingPlaybackCopies && openingOn == nil ? nil : playbackRequest
    }

    private func sourceName(_ source: MediaTitle) -> String {
        let library = source.library
        let versions = availableEntry.sources.count { $0.library.serverID == library.serverID }
        return versions > 1 ? "\(library.playbackSourceName) · \(library.name)" : library.playbackSourceName
    }
    private var item: MediaItem { details ?? title.item }
    private var preferredSource: MediaTitle? { catalog.playbackOrder(availableEntry.sources).first }

    private var formatBadges: [MediaFormatBadge] {
        guard let source = preferredSource, source.id != title.id else {
            let badges = item.formatBadges
            return badges.isEmpty ? title.item.formatBadges : badges
        }
        if let preferredSourceDetails, preferredSourceDetails.id == source.id {
            let badges = preferredSourceDetails.item.formatBadges
            if !badges.isEmpty { return badges }
        }
        return source.item.formatBadges
    }

    private var currentWatchPosition: WatchPosition? {
        let entry = availableEntry
        let bookmark = catalog.watchHistory.bookmark(for: entry)
        let details = MediaTitle(item: item, library: title.library)
        return catalog.latestWatchState(for: entry, bookmark: bookmark, details: details)?.position
            ?? bookmark?.position
    }

    private var resumePosition: WatchPosition? {
        guard let position = currentWatchPosition, position.resumeAt > 0 else { return nil }
        return position
    }

    private var metadataLine: String {
        var values: [String] = []
        if let season = item.parentIndex, let episode = item.index, item.type == "episode" {
            values.append("S\(season) E\(episode)")
        }
        if let year = item.year { values.append(String(year)) }
        if let duration = item.duration, duration >= 60_000 {
            values.append("\(duration / 60_000) min")
        }
        values += item.genres.prefix(2)
        return values.joined(separator: " · ")
    }

    private var titleDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: wide ? 24 : 16) {
                #if os(tvOS)
                if wide {
                    AnyView(televisionDetails)
                    if embedded {
                        AnyView(titleActions)
                    }
                } else {
                    AnyView(stackedDetails)
                }
                #else
                stackedDetails
                #endif
                if let detailError {
                    Text(detailError).foregroundStyle(theme.secondary)
                    Button("Retry Title Details") { detailAttempt += 1 }
                } else if details == nil {
                    ProgressView("Loading title details…")
                }
                if playbackRequest != nil && readyPlaybackRequest == nil {
                    ProgressView("Checking for other copies…")
                        .accessibilityIdentifier("rift-playback-copies-loading")
                } else if readyPlaybackRequest != nil {
                    ProgressView(openingOn.map { "Opening on \($0)…" } ?? "Opening video…")
                }
                if let error { Text(error) }
                if detailError != nil || error != nil {
                    Button("Diagnostics", systemImage: "list.bullet.rectangle") { showDiagnostics = true }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(wide ? 40 : 20)
            .padding(.leading, sideInsets.leading)
            .padding(.trailing, sideInsets.trailing)
            .background(alignment: .top) {
                if !edgeToEdge { titleBackdrop }
            }
        }
        .background(alignment: .top) {
            if edgeToEdge {
                titleBackdrop.ignoresSafeArea(.container, edges: [.top, .horizontal])
            }
        }
    }

    private var titleBackdrop: some View {
        MediaBackdrop(color: theme.background, catalog: catalog, entry: availableEntry, item: item,
                      sharpHeight: wide ? 450 : 280)
    }

    @ViewBuilder private var panelContent: some View {
        #if os(tvOS)
        if expandedSynopsis.wrappedValue, let description = item.summary {
            AnyView(synopsisReader(description))
        } else {
            let preferredFocus: TelevisionDetailsFocus = returningToSynopsis ? .synopsis : .playback
            // Keep generic metadata for the title layout and footer separate on tvOS.
            let details = AnyView(titleDetails)
            VStack(spacing: 0) {
                details
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailsViewportHeight = $0 }
                if !embedded { AnyView(televisionFooter) }
            }
            .defaultFocus($detailsFocus, preferredFocus)
            .task(id: wide) {
                await Task.yield()
                if !Task.isCancelled { detailsFocus = preferredFocus }
            }
        }
        #else
        titleDetails
        #endif
    }

    var body: some View {
        panelContent
        .onGeometryChange(for: Bool.self) {
            #if os(tvOS)
            $0.size.width >= 1_140
            #else
            $0.size.width >= 620
            #endif
        } action: { wide = $0 }
        .background(theme.background.ignoresSafeArea())
        #if os(tvOS)
        .onExitCommand(perform: embedded ? nil : {
            if expandedSynopsis.wrappedValue { closeSynopsisReader() }
            else { dismiss() }
        })
        #endif
        .onAppear { liveCopies?.isPresented = true }
        .onDisappear { liveCopies?.isPresented = false }
        .sheet(isPresented: $showDiagnostics) { DiagnosticsScreen() }
        .task(id: shelfCopyRevision) {
            let sources = shelfCopySources
            let revision = shelfCopyRevision
            resolvedShelfCopies = []
            if !sources.isEmpty {
                await catalog.resolveShelfCopies(of: listedEntry, sources: sources, shelfID: shelfID) { resolvedShelfCopies = $0 }
            }
            if !Task.isCancelled { checkedShelfCopies = revision }
        }
        .task {
            defer { if !Task.isCancelled { checkedWatchlistCopies = true } }
            guard checkingWatchlistCopies, let saved = catalog.watchlist.savedItem(for: entry) else { return }
            await catalog.resolveWatchlist(saved, in: catalog.watchlistLibraries(for: saved)) {
                resolvedWatchlistCopies = $0
            }
        }
        .task(id: missingWatchCopies) {
            let missing = missingWatchCopies
            resolvedWatchCopies = []
            await catalog.resolve(missing) { resolvedWatchCopies = $0 }
            if !Task.isCancelled { checkedWatchCopies = missing }
        }
        .task(id: detailAttempt) {
            detailError = nil
            let readAt = Date()
            do {
                details = try await catalog.details(for: title)
                if let details, !Task.isCancelled {
                    catalog.importWatchDetails([MediaTitle(item: details, library: title.library)], readAt: readAt)
                }
            } catch {
                guard !Task.isCancelled else { return }
                detailError = error.localizedDescription
            }
        }
        .task(id: preferredSource?.id) {
            guard let source = preferredSource, source.id != title.id,
                  let details = try? await catalog.details(for: source), !Task.isCancelled else { return }
            preferredSourceDetails = MediaTitle(item: details, library: source.library)
        }
        .task(id: readyPlaybackRequest?.id) {
            guard let request = readyPlaybackRequest else { return }
            error = nil
            let entry = availableEntry
            let sources = catalog.playbackOrder(entry.sources)
            let resumeAt = request.restart ? 0 : currentWatchPosition?.resumeAt
            let selected = request.source.flatMap { choice in sources.first { $0.id == choice.id } }
            let ordered = selected.map { choice in [choice] + sources.filter { $0.id != choice.id } } ?? sources
            let candidates = ordered.map { candidate in
                let metadata = candidate.id == title.id ? details : nil
                return PlaybackSource(serverID: candidate.library.serverID, name: sourceName(candidate)) {
                    try await catalog.playback(for: candidate, details: metadata)
                }
            }
            defer { openingOn = nil }
            do {
                var clip = try await PlaybackSource.prepare(candidates, afterFailure: request.source == nil || fromWatchlist) { name in
                    openingOn = name
                }
                try Task.checkCancellation()
                if let resumeAt { clip.resumeAt = resumeAt }
                let selection = ordered.first { $0.library.serverID == clip.serverID }.map {
                    WatchBookmark.ResumeSource(source: .init($0), selectedAt: request.selectedAt)
                }
                if let selection { catalog.watchHistory.rememberSource(selection, for: entry) }
                catalog.attachWatchPlayback(to: &clip, for: entry, resumeSource: selection)
                play(clip)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            playbackRequest = nil
        }
    }

    #if os(tvOS)
    private static let televisionPosterWidth: CGFloat = 254

    private var televisionDetails: some View {
        HStack(alignment: .top, spacing: 36) {
            titlePoster.frame(width: Self.televisionPosterWidth)
            TelevisionSynopsisLayout(posterHeight: Self.televisionPosterWidth / MediaTileLayout.posterAspectRatio) {
                titleHeading
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { titleHeadingHeight = $0 }
                televisionSynopsis
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            titleSources
        }
    }

    @ViewBuilder private var televisionSynopsis: some View {
        if let description = item.summary, !description.isEmpty {
            let posterHeight = Self.televisionPosterWidth / MediaTileLayout.posterAspectRatio
            let visibleBottom = detailsViewportHeight - 56
            let availableHeight = detailsViewportHeight == 0 ? CGFloat.infinity :
                max(90, min(2 * (visibleBottom - posterHeight), visibleBottom - titleHeadingHeight - 24))
            Group {
                if fullSynopsisHeight > availableHeight {
                    let visibleLines = max(1, Int((availableHeight - 56) / synopsisLineHeight))
                    Button {
                        expandedSynopsis.wrappedValue = true
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(description).lineLimit(visibleLines)
                            Label("Read full description", systemImage: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(theme.accent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(theme.accent.opacity(detailsFocus == .synopsis ? 0.18 : 0), in: .capsule)
                                .padding(.leading, -12)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(DashboardButtonStyle())
                    .focusEffectDisabled()
                    .focused($detailsFocus, equals: .synopsis)
                    .accessibilityIdentifier("rift-expand-synopsis")
                } else {
                    Text(description)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("plex-title-summary")
                }
            }
            .background(alignment: .topLeading) {
                Text(description)
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullSynopsisHeight = $0 }
            }
            .frame(maxWidth: 760, alignment: .leading)
        }
    }

    private func synopsisReader(_ description: String) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            MediaTitleTreatment(entry: availableEntry, catalog: catalog, name: title.displayName,
                                item: item, wide: true)
            ScrollView {
                Text(description)
                    .font(.title3)
                    .lineSpacing(9)
                    .frame(maxWidth: 1_220, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("rift-full-synopsis")
            }
            .focusable()
            .focusEffectDisabled()
            .focused($synopsisReaderFocused)
            .defaultFocus($synopsisReaderFocused, true)

            Button("Back to Details", systemImage: "chevron.backward", action: closeSynopsisReader)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("rift-close-synopsis")
        }
        .padding(54)
        .background(alignment: .top) {
            MediaBackdrop(color: theme.background, catalog: catalog, entry: availableEntry, item: item, sharpHeight: 480)
                .overlay(theme.background.opacity(theme == .light ? 0.55 : 0.28))
                .allowsHitTesting(false)
        }
        .accessibilityIdentifier("rift-synopsis-reader")
    }

    private func closeSynopsisReader() {
        returningToSynopsis = true
        expandedSynopsis.wrappedValue = false
    }

    private var televisionFooter: some View {
        HStack(alignment: .bottom, spacing: 30) {
            if wide {
                titleActions.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
            Button("Done") { dismiss() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("rift-close-title")
        }
        .padding(.horizontal, wide ? 40 : 20)
        .padding(.vertical, 18)
        .background(theme.background)
    }
    #endif

    @ViewBuilder private var stackedDetails: some View {
        HStack(alignment: .top, spacing: wide ? 24 : 12) {
            titlePoster.frame(width: MediaTileLayout.posterWidth(compact: compact || !wide))
            titleHeading
                .frame(maxWidth: .infinity, alignment: .leading)
            titleSources
                #if !os(tvOS)
                .padding(.top, embedded ? 0 : 40)
                #endif
        }
        titleActions
        synopsis
    }

    private var titlePoster: some View {
        MediaPoster(entry: availableEntry, catalog: catalog, item: item, showsSources: false)
    }

    private var titleHeading: some View {
        let badges = formatBadges
        return VStack(alignment: .leading, spacing: wide ? 12 : 8) {
            if item.type == "episode" {
                SeriesTitleLink(entry: availableEntry, catalog: catalog, item: item,
                                wide: wide, navigation: seriesNavigation)
                Text(item.title)
                    .font(wide ? .title2.bold() : .headline)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                MediaTitleTreatment(entry: availableEntry, catalog: catalog, name: title.displayName,
                                    item: item, wide: wide)
            }
            MediaRatingMetadata(text: metadataLine, contentRating: item.contentRating ?? title.item.contentRating)
                .foregroundStyle(theme.secondary)
                .accessibilityIdentifier("plex-title-metadata")
            if !badges.isEmpty {
                MediaFormatBadges(badges: badges)
            }
            if let edition = item.plex?.editionTitle, !edition.isEmpty {
                Text(edition).font(.subheadline)
            }
        }
    }

    private var watchedAction: some View {
        WatchStatusButton(entry: availableEntry, catalog: catalog, item: item)
            .buttonStyle(.bordered)
    }

    @ViewBuilder private var watchlistAction: some View {
        if WatchlistItem.supports(availableEntry) {
            let listed = availableEntry
            let primary = listed.title.id == title.id ? MediaTitle(item: item, library: title.library) : listed.title
            WatchlistButton(entry: LibraryEntry(primary, alternates: listed.alternates), watchlist: catalog.watchlist)
        }
    }

    private var showsTrailerAction: Bool {
        title.item.type == "movie" && (!title.library.isDemo || DemoServer.hasTrailer(for: title.item.id))
    }

    private var trailerAction: some View {
        TrailerButton(entry: availableEntry, catalog: catalog, loading: $openingTrailer, play: play)
            .disabled(playbackRequest != nil)
    }

    private var downloadAction: some View {
        OfflineTitleDownload(entry: availableEntry, details: details, catalog: catalog, play: play)
            .disabled(playbackRequest != nil || openingTrailer)
    }

    @ViewBuilder private var synopsis: some View {
        if let description = item.summary, !description.isEmpty {
            Text(description)
                .frame(maxWidth: 760, alignment: .leading)
                .accessibilityIdentifier("plex-title-summary")
        }
    }

    private var titleSources: some View {
        MediaTitleSourceRail(entry: availableEntry)
    }

    private var titleActions: some View {
        let sources = catalog.playbackOrder(availableEntry.sources)
        let alternatives = sources.filter { $0.library.serverID != sources.first?.library.serverID }
        let canPlay = !sources.isEmpty || checkingPlaybackCopies
        let position = resumePosition
        let primary = primaryPlaybackButton(position, canPlay: canPlay)
        let restart = restartPlaybackButton(canPlay: canPlay)
        let chooseServer = chooseServerMenu(alternatives)
        #if os(tvOS)
        let horizontalSpacing: CGFloat = 20
        let verticalSpacing: CGFloat = 14
        #else
        let horizontalSpacing: CGFloat = 10
        let verticalSpacing: CGFloat = 10
        #endif
        return ViewThatFits(in: .horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: horizontalSpacing, verticalSpacing: verticalSpacing) {
                GridRow {
                    primary
                    if position != nil {
                        restart
                        chooseServer
                    } else {
                        chooseServer
                        emptyActionCell
                    }
                }
                GridRow {
                    if title.item.supportsWatchStatus { watchedAction } else { emptyActionCell }
                    if WatchlistItem.supports(availableEntry) { watchlistAction } else { emptyActionCell }
                    if showsTrailerAction { trailerAction } else { downloadAction }
                }
                if showsTrailerAction {
                    GridRow {
                        emptyActionCell
                        emptyActionCell
                        downloadAction
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            Grid(alignment: .topLeading, horizontalSpacing: horizontalSpacing, verticalSpacing: verticalSpacing) {
                GridRow { primary.gridCellColumns(2) }
                GridRow {
                    if position != nil { restart }
                    chooseServer.gridCellColumns(position == nil ? 2 : 1)
                }
                GridRow {
                    watchedAction
                    watchlistAction
                }
                if showsTrailerAction { GridRow { trailerAction.gridCellColumns(2) } }
                GridRow { downloadAction.gridCellColumns(2) }
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: verticalSpacing) {
                primary
                if position != nil { restart }
                chooseServer
                watchedAction
                watchlistAction
                if showsTrailerAction { trailerAction }
                downloadAction
            }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
    }

    private var emptyActionCell: some View {
        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]).accessibilityHidden(true)
    }

    private var playbackActionUnavailable: Bool { playbackRequest != nil || openingTrailer }

    private func restartPlaybackButton(canPlay: Bool) -> some View {
        Button("Start Over", systemImage: "arrow.counterclockwise") { request(restart: true) }
            .buttonStyle(.bordered)
            .disabled(!canPlay || playbackActionUnavailable)
            .accessibilityIdentifier("rift-restart-playback")
    }

    private func primaryPlaybackButton(_ position: WatchPosition?, canPlay: Bool) -> some View {
        Button(position.map { "Resume from \($0.timeLabel)" } ?? "Play", systemImage: "play.fill") {
            request(restart: false)
        }
        .buttonStyle(.borderedProminent)
        .tint(theme.accent)
        .foregroundStyle(theme.background)
        .disabled(!canPlay || playbackActionUnavailable)
        .accessibilityIdentifier("rift-playback")
        #if os(tvOS)
        .focused($detailsFocus, equals: .playback)
        #endif
    }

    private func chooseServerMenu(_ alternatives: [MediaTitle]) -> some View {
        Menu("Choose Server", systemImage: "server.rack") {
            ForEach(alternatives) { source in
                Button { request(source, restart: false) } label: {
                    Label(sourceName(source), image: source.library.sourceBadge.logoAsset)
                }
            }
        }
        .buttonStyle(.bordered)
        .disabled(alternatives.isEmpty || playbackActionUnavailable)
        .accessibilityIdentifier("rift-playback-source-picker")
    }

    private func request(_ source: MediaTitle? = nil, restart: Bool) {
        playbackRequest = PlaybackRequest(source: source, restart: restart)
    }

}

private struct TMDBArtworkSettings: View {
    let catalog: RiftCatalog
    @State private var token = ""
    @FocusState private var tokenFocused: Bool
    @State private var error: String?
    @Environment(\.riftTheme) private var theme

    private var enteredToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("The Movie Database (TMDB)").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Text("Add a TMDB token to fill in missing posters and backgrounds for movies and TV series with matching IDs. Rift tries your media servers first.")
                .foregroundStyle(theme.secondary)
            #if os(iOS) && !targetEnvironment(macCatalyst)
            Text("The same token also lets Rift find YouTube trailers when your servers don’t have one.")
                .foregroundStyle(theme.secondary)
            #endif
            if catalog.hasTMDBToken {
                Toggle("Use TMDB for missing artwork", isOn: Binding(
                    get: { catalog.usesTMDBArtwork },
                    set: { catalog.setTMDBArtwork($0) }
                ))
                .accessibilityIdentifier("rift-tmdb-artwork-fallback")
            }
            Link("Get a TMDB API Read Access Token", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
            SecureField("TMDB API Read Access Token", text: $token)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                #endif
                .focused($tokenFocused)
                .submitLabel(.done)
                .onSubmit { tokenFocused = false }
                .accessibilityIdentifier("rift-tmdb-token")
            Button("Save Token") {
                guard enteredToken.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else {
                    error = "Paste the API Read Access Token from your TMDB API settings."
                    return
                }
                do {
                    try MediaServerAccountStore.trailerToken.storeValue(enteredToken)
                    tokenFocused = false
                    token = ""
                    catalog.reloadTMDBToken()
                    catalog.setTMDBArtwork(true)
                    error = nil
                } catch { self.error = "Rift couldn’t save the TMDB token." }
            }
            .buttonStyle(.borderedProminent)
            .disabled(enteredToken.isEmpty)
            .accessibilityIdentifier("rift-save-tmdb-token")
            if catalog.hasTMDBToken {
                Label("Token saved", systemImage: "checkmark.circle")
                Button("Remove Token", role: .destructive) {
                    do {
                        try MediaServerAccountStore.trailerToken.remove()
                        token = ""
                        catalog.reloadTMDBToken()
                        catalog.setTMDBArtwork(false)
                        error = nil
                    } catch { self.error = "Rift couldn’t remove the TMDB token." }
                }
            }
            if let error { Text(error).foregroundStyle(theme.secondary) }
            Divider()
            Text("Credits").font(.headline)
            Link(destination: URL(string: "https://www.themoviedb.org")!) {
                Image("TMDBLogo").resizable().scaledToFit().frame(width: 80)
                    .accessibilityLabel("The Movie Database")
            }
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                .font(.footnote)
                .foregroundStyle(theme.secondary)
        }
        .onAppear { catalog.reloadTMDBToken() }
    }
}

private struct MediaFormatBadges: View {
    let badges: [MediaFormatBadge]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { labels(badges) }
                .fixedSize()
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) { labels(badges.filter { $0.kind != .audio }) }
                labels(badges.filter { $0.kind == .audio })
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 5) { labels(badges) }
        }
        .accessibilityIdentifier("rift-title-media-formats")
    }

    private func labels(_ badges: [MediaFormatBadge]) -> some View {
        ForEach(badges, id: \.kind) { badge in
            let color: Color = switch badge.kind {
            case .resolution: Color(red: 0.67, green: 0.80, blue: 1)
            case .dynamicRange: Color(red: 1, green: 0.82, blue: 0.48)
            case .audio: Color(red: 0.61, green: 0.92, blue: 0.81)
            }
            Text(badge.label)
                .font(.caption2.weight(.bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.black.opacity(0.8), in: .rect(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(color.opacity(0.6))
                }
        }
    }
}

struct MediaServerLinkScreen: View {
    let provider: MediaProvider
    let connect: (String, String, String) async throws -> Void
    @Environment(\.riftTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var connecting = false
    @State private var error: String?
    @State private var showsDiagnostics = false
    @FocusState private var focusedField: Field?

    private enum Field { case server, username, password }

    private var usingDemoAddress: Bool {
        MediaServerAPI.baseURL(server).map(DemoServer.isReserved) == true
    }

    private var canConnect: Bool {
        !connecting && !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(provider: MediaProvider, prefillDemoAddress: Bool = false,
         connect: @escaping (String, String, String) async throws -> Void) {
        self.provider = provider
        self.connect = connect
        _server = State(initialValue: prefillDemoAddress ? DemoServer.address : "")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SetupConnectionTitle(provider: provider, title: "Connect \(provider.rawValue)")
                Text(usingDemoAddress ? "Sign in to explore the bundled movie and TV libraries." :
                        "Enter the address you use to open \(provider.rawValue) in a browser, then sign in with your server account.")
                    .foregroundStyle(theme.secondary)
                if usingDemoAddress {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Demo Sign-in", systemImage: "play.rectangle").font(.headline)
                        SetupDemoCredentials(showsAddress: false)
                    }
                    .modifier(SetupPanel())
                }
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Server URL").font(.caption.weight(.semibold)).foregroundStyle(theme.secondary)
                            .accessibilityHidden(true)
                        TextField("Server URL", text: $server, prompt: Text("https:// or http://"))
                            .accessibilityLabel("Server URL")
                            .textContentType(.URL)
                            .focused($focusedField, equals: .server)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .username }
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        if usingDemoAddress {
                            Button("Use My Server") {
                                server = ""
                                focusedField = .server
                            }
                            .buttonStyle(.bordered)
                        } else if server.isEmpty {
                            Button("Use Demo Address") {
                                server = DemoServer.address
                                focusedField = .username
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .focused($focusedField, equals: .username)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .password }
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                        .submitLabel(.go)
                        .onSubmit(beginConnection)
                }
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .disabled(connecting)
                if let base = MediaServerAPI.baseURL(server), base.scheme == "http", !usingDemoAddress {
                    Text("HTTP sends your sign-in and media without encryption.")
                        .font(.callout)
                        .foregroundStyle(theme.secondary)
                }
                if let error {
                    Text(error).foregroundStyle(theme.secondary)
                    Button("Diagnostics", systemImage: "list.bullet.rectangle") { showsDiagnostics = true }
                        .buttonStyle(.bordered)
                }
                Button("Connect", action: beginConnection)
                    .buttonStyle(.borderedProminent)
                    .tint(theme.primaryButton)
                    .disabled(!canConnect)
                if connecting { ProgressView("Connecting…") }
                Button("Cancel") { dismiss() }.buttonStyle(.bordered)
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(30)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { RiftWaveBackdrop().ignoresSafeArea() }
        .sheet(isPresented: $showsDiagnostics) { DiagnosticsScreen() }
        .task(id: connecting) {
            guard connecting else { return }
            error = nil
            do {
                try await connect(server, username.trimmingCharacters(in: .whitespacesAndNewlines), password)
                password = ""
                dismiss()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            connecting = false
        }
    }

    private func beginConnection() {
        focusedField = nil
        guard canConnect else { return }
        connecting = true
    }
}
