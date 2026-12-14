import Foundation
import CryptoKit

enum MediaProvider: String, CaseIterable, Codable, Sendable {
    case plex = "Plex"
    case jellyfin = "Jellyfin"
    case emby = "Emby"
}

enum MediaLibrary: Identifiable, Sendable {
    case plex(PlexClient.Library)
    case jellyfin(JellyfinClient.Library)
    case emby(EmbyClient.Library)

    var id: String {
        switch self {
        case .plex(let library): library.id
        case .jellyfin(let library): library.id
        case .emby(let library): library.id
        }
    }

    var name: String {
        switch self {
        case .plex(let library): library.section.title
        case .jellyfin(let library): library.item.name
        case .emby(let library): library.item.name
        }
    }

    var kind: String {
        switch self {
        case .plex(let library): library.section.type
        case .jellyfin(let library): library.item.collectionType == "tvshows" ? "show" : "movie"
        case .emby(let library): library.item.collectionType == "tvshows" ? "show" : "movie"
        }
    }

    var serverName: String {
        switch self {
        case .plex(let library): library.server.name
        case .jellyfin(let library): library.account.serverName
        case .emby(let library): library.account.serverName
        }
    }

    var provider: MediaProvider {
        switch self {
        case .plex: .plex
        case .jellyfin: .jellyfin
        case .emby: .emby
        }
    }

    var serverID: String {
        switch self {
        case .plex(let library): "plex/\(library.server.id)"
        case .jellyfin(let library): "jellyfin/\(library.account.serverID)"
        case .emby(let library): "emby/\(library.account.serverID)"
        }
    }

    var connectionName: String { "\(provider.rawValue) · \(serverName)" }

    var isDemo: Bool { provider != .plex && DemoServer.isReserved(base) }

    var isShared: Bool {
        if case .plex(let library) = self { return library.server.owned == false }
        return false
    }

    var artworkServerName: String {
        if case .plex(let library) = self, library.server.owned == false, let owner = library.server.ownerName {
            return "\(connectionName) · Shared by \(owner)"
        }
        return connectionName
    }

    var playbackSourceName: String {
        guard case .plex(let library) = self, let owned = library.server.owned else { return connectionName }
        let copy = owned ? "Your copy" : library.server.ownerName.map { "Shared by \($0)" } ?? "Shared copy"
        return "\(copy) · \(connectionName)"
    }

    var base: URL {
        switch self {
        case .plex(let library): library.base
        case .jellyfin(let library): library.account.base
        case .emby(let library): library.account.base
        }
    }

    func hasSameConnection(as other: MediaLibrary) -> Bool {
        switch (self, other) {
        case (.plex(let lhs), .plex(let rhs)): lhs.server.token == rhs.server.token
        case (.jellyfin(let lhs), .jellyfin(let rhs)): lhs.account == rhs.account
        case (.emby(let lhs), .emby(let rhs)): lhs.account == rhs.account
        default: false
        }
    }
}

struct MediaTitle: Identifiable, Sendable {
    let item: MediaItem
    let library: MediaLibrary
    var id: String { "\(library.id)/\(item.id)" }
    var displayName: String { item.series.map { "\($0) · \(item.title)" } ?? item.title }

    init(item: MediaItem, library: MediaLibrary) {
        self.item = item
        self.library = library
    }

    init(_ title: PlexClient.Title) {
        item = MediaItem(title.item)
        library = .plex(title.library)
    }

    init(_ item: MediaServerAPI.Item, library: JellyfinClient.Library) {
        self.item = MediaItem(item)
        self.library = .jellyfin(library)
    }

    init(_ item: MediaServerAPI.Item, library: EmbyClient.Library) {
        self.item = MediaItem(item)
        self.library = .emby(library)
    }
}

enum MediaArtworkKind: String {
    case thumbnail
    case poster
    case backdrop
    case detailBackdrop
    case titleLogo

    var isBackdrop: Bool { self == .backdrop || self == .detailBackdrop }

    var imagePath: String {
        if self == .titleLogo { return "Logo" }
        return isBackdrop ? "Backdrop/0" : "Primary"
    }

    var width: Int {
        switch self {
        case .thumbnail: 320
        case .poster: 480
        case .backdrop: 960
        case .detailBackdrop: 1920
        case .titleLogo: 960
        }
    }

    var height: Int {
        switch self {
        case .thumbnail: 480
        case .poster: 720
        case .backdrop: 540
        case .detailBackdrop: 1080
        case .titleLogo: 360
        }
    }
}

struct MediaArtworkRequest {
    let sources: [MediaTitle]
    let tmdbRevision: UUID?
    let seriesPoster: Bool
    let preferredSeriesLibraries: [MediaLibrary]

    func revision(for kind: MediaArtworkKind) -> [[String]] {
        let revision = sources.map { source in
            if seriesPoster {
                return [source.id, source.library.base.absoluteString, source.item.seriesPosterPath ?? "",
                        source.item.seriesID ?? "", source.item.series ?? ""]
            }
            let paths = source.item.artworkPaths(for: kind)
            let backdropFallback = kind.isBackdrop ? source.item.artworkPaths(for: .poster) : []
            let logoSeries = kind == .titleLogo && source.item.type == "episode" ? [source.item.seriesID ?? ""] : []
            return [source.id, source.library.base.absoluteString] + paths + backdropFallback + logoSeries
        }
        let preferredLibraries = preferredSeriesLibraries.map { [$0.id, $0.base.absoluteString] }
        guard kind != .titleLogo, let tmdbRevision else { return revision + preferredLibraries }
        return revision + preferredLibraries + [[tmdbRevision.uuidString]]
    }
}

struct MediaAgeRating: Equatable {
    let label: String
    let assetName: String?
    let descriptors: String?

    private static let uk = ["U", "PG", "12A", "12", "15", "18", "R18"]
    private static let us = ["G", "PG", "PG-13", "R", "NC-17"]
    private static let television = ["TV-Y7-FV", "TV-Y7", "TV-Y", "TV-G", "TV-PG", "TV-14", "TV-MA"]
    private static let ukPrefixes: Set<String> = ["GB", "GBR", "UK", "BBFC"]
    private static let usPrefixes: Set<String> = ["US", "USA", "MPA", "MPAA"]

    init?(_ raw: String?, region: String? = Locale.current.region?.identifier) {
        guard let original = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !original.isEmpty else { return nil }
        let normalized = String(original.uppercased().map { "‐‑‒–—−".contains($0) ? "-" : $0 })
        let parts = normalized.split(maxSplits: 1, whereSeparator: { "/:- ".contains($0) })
        let prefix = parts.count == 2 ? String(parts[0]) : ""
        let explicitUK = Self.ukPrefixes.contains(prefix)
        let explicitUS = Self.usPrefixes.contains(prefix)
        let code = explicitUK || explicitUS
            ? parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " /:-\t")) : normalized
        let compactCode = Self.compact(code)

        if !explicitUK {
            for tv in Self.television {
                let compactTV = Self.compact(tv)
                guard compactCode.hasPrefix(compactTV) else { continue }
                let suffix = String(compactCode.dropFirst(compactTV.count))
                let hasDescriptors = ["TV-PG", "TV-14", "TV-MA"].contains(tv) &&
                    suffix.count <= 4 && suffix.allSatisfy { "DLSV".contains($0) }
                guard suffix.isEmpty || hasDescriptors else { continue }
                label = suffix.isEmpty ? tv : "\(tv) \(suffix)"
                assetName = "RatingTV-\(tv)"
                descriptors = suffix.isEmpty ? nil : suffix
                return
            }
        }

        let useUSForPG = explicitUS || (!explicitUK && region?.uppercased() == "US")
        if !explicitUS && !(compactCode == "PG" && useUSForPG), Self.uk.contains(compactCode) {
            label = compactCode
            assetName = "RatingBBFC-\(compactCode)"
        } else if !explicitUK, let match = Self.us.first(where: { Self.compact($0) == compactCode }) {
            label = match
            assetName = "RatingMPA-\(match)"
        } else {
            label = original
            assetName = nil
        }
        descriptors = nil
    }

    private static func compact(_ code: String) -> String {
        code.filter { !$0.isWhitespace && $0 != "-" }
    }
}

struct EpisodeNumber: Codable, Comparable, Sendable {
    let season: Int
    let episode: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.season, lhs.episode) < (rhs.season, rhs.episode)
    }

    var label: String { "S\(season) E\(episode)" }
}

struct MediaItem: Sendable {
    // Keep provider payloads off the stack when SwiftUI copies title entries.
    indirect enum Record: Codable, Sendable {
        case plex(PlexClient.Item)
        case server(MediaServerAPI.Item)
    }

    let record: Record
    let id: String
    let title: String
    let type: String
    let series: String?
    let summary: String?
    let year: Int?
    let viewOffset: Int64?
    let artwork: String?
    let backdrops: [String]
    let contentRating: String?
    let duration: Int64?
    let parentIndex: Int?
    let index: Int?
    let genres: [String]
    let dateAdded: Date?

    init(_ item: PlexClient.Item) {
        record = .plex(item)
        id = item.ratingKey
        title = item.title
        type = item.type
        series = item.type == "season" ? item.parentTitle : item.grandparentTitle
        summary = item.summary
        year = item.year
        viewOffset = item.viewOffset.map(Int64.init)
        artwork = item.grandparentThumb ?? item.thumb
        backdrops = [item.grandparentArt, item.parentArt, item.art].compactMap { $0 }
        contentRating = item.contentRating
        duration = item.duration.map(Int64.init)
        parentIndex = item.parentIndex
        index = item.index
        genres = item.genres?.map(\.tag) ?? []
        dateAdded = item.addedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    init(_ item: MediaServerAPI.Item) {
        record = .server(item)
        id = item.id
        title = item.name
        type = item.kind
        series = item.seriesName
        summary = item.overview
        year = item.productionYear
        viewOffset = item.userData?.playbackPositionTicks.map { $0 / 10_000 }
        artwork = item.seriesID ?? item.id
        var seen = Set<String>()
        backdrops = [item.seriesID, item.parentBackdropItemID, item.id]
            .compactMap { $0 }
            .filter { seen.insert($0).inserted }
        contentRating = item.officialRating
        duration = item.runTimeTicks.map { $0 / 10_000 }
        parentIndex = item.parentIndexNumber
        index = item.indexNumber
        genres = item.genres ?? []
        dateAdded = item.dateCreated.flatMap {
            (try? Date($0, strategy: .iso8601)) ??
                (try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
    }

    var episodeNumber: EpisodeNumber? {
        guard type == "episode", let season = parentIndex, season >= 0, let index, index >= 0 else { return nil }
        return EpisodeNumber(season: season, episode: index)
    }

    var seriesID: String? {
        (type == "season" ? plex?.parentRatingKey : plex?.grandparentRatingKey) ?? serverItem?.seriesID
    }

    var isTelevisionFolder: Bool { type == "show" || type == "season" }
    var isSeriesChild: Bool { type == "season" || type == "episode" }

    var seriesPosterPath: String? {
        guard type == "episode" else { return nil }
        let path = plex?.grandparentThumb ?? serverItem?.seriesID
        return path?.isEmpty == false ? path : nil
    }

    func artworkPaths(for kind: MediaArtworkKind) -> [String] {
        if kind.isBackdrop { return backdrops }
        if kind == .titleLogo {
            if type == "episode", serverItem != nil { return seriesID.map { [$0] } ?? [] }
            guard type == "movie" || type == "show" else { return [] }
            switch record {
            case .plex(let item): return item.clearLogo.map { [$0] } ?? []
            case .server(let item): return item.hasLogo ? [id] : []
            }
        }
        return artwork.map { [$0] } ?? []
    }

    var isCollection: Bool { type == "collection" || type == "boxset" }
    var supportsWatchStatus: Bool { type == "movie" || type == "episode" }
    var hasServerWatchStatus: Bool {
        supportsWatchStatus && (plex != nil || serverItem?.userData?.played != nil)
    }

    var playbackThumbnail: String? {
        switch record {
        case .plex(let item): item.thumb
        case .server(let item): item.id
        }
    }

    var isWatchedInLibrary: Bool {
        if isTelevisionFolder {
            if let count = plex?.leafCount, count > 0, let watched = plex?.viewedLeafCount {
                return watched >= count
            }
            if let count = serverItem?.userData?.unplayedItemCount { return count == 0 }
            return serverItem?.userData?.played == true
        }
        return plex.map { ($0.viewCount ?? 0) > 0 } ?? (serverItem?.userData?.played == true)
    }

    var watchState: WatchState? {
        guard supportsWatchStatus else { return nil }
        let played = plex.map { ($0.viewCount ?? 0) > 0 } ?? (serverItem?.userData?.played == true)
        let seconds = Double(max(viewOffset ?? 0, 0)) / 1_000
        guard seconds > 0 || played else { return nil }
        let plexDate = plex?.lastViewedAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
        let serverDate = serverItem?.userData?.lastPlayedDate.flatMap {
            (try? Date($0, strategy: .iso8601)) ??
                (try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return WatchState(position: WatchPosition(seconds: seconds, duration: duration.map { Double($0) / 1_000 }),
                          played: played, date: plexDate ?? serverDate ?? .distantPast)
    }

    var plex: PlexClient.Item? {
        guard case .plex(let item) = record else { return nil }
        return item
    }

    var serverItem: MediaServerAPI.Item? {
        guard case .server(let item) = record else { return nil }
        return item
    }

    var formatBadges: [MediaFormatBadge] {
        if let media = plex?.media?.first {
            let streams = media.parts.first?.streams ?? []
            let video = streams.first { $0.type == 1 }
            let audio = streams.first { $0.type == 2 && $0.selected }
                ?? streams.first { $0.type == 2 && $0.fileDefault }
                ?? streams.first { $0.type == 2 }
            return MediaFormatBadge.reported(
                width: media.width, height: media.height, resolution: media.videoResolution,
                videoFormats: [video?.dolbyVision == true ? "DOVI" : nil,
                               video?.hdr10Plus == true ? "HDR10+" : nil,
                               video?.colorTransfer, video?.displayTitle, video?.extendedDisplayTitle],
                audioCodec: audio?.codec ?? media.audioCodec, channels: audio?.channels ?? media.audioChannels,
                audioFormats: [audio?.profile, audio?.audioProfile, audio?.displayTitle, audio?.extendedDisplayTitle]
            )
        }
        guard let item = serverItem else { return [] }
        let source = item.mediaSources?.first
        let streams = source?.streams.flatMap { $0.isEmpty ? nil : $0 } ?? item.mediaStreams ?? []
        let video = streams.first { $0.type == "Video" }
        let audioStreams = streams.filter { $0.type == "Audio" }
        let audio = source?.defaultAudio.flatMap { index in audioStreams.first { $0.index == index } }
            ?? audioStreams.first { $0.isDefault == true } ?? audioStreams.first
        return MediaFormatBadge.reported(
            width: video?.width, height: video?.height,
            videoFormats: [video?.videoRangeType, video?.videoRange, video?.colorTransfer, video?.title],
            audioCodec: audio?.codec, channels: audio?.channels,
            audioFormats: [audio?.audioSpatialFormat, audio?.profile, audio?.title]
        )
    }
}

// Only metadata and images go into this disposable cache. Connections come from
// the current sign-in, and a different sign-in has a different cache namespace.
actor HomeDiskCache {
    static let shared = HomeDiskCache()
    private let directory = URL.cachesDirectory
        .appending(path: Bundle.main.bundleIdentifier ?? "Rift")
        .appending(path: "Home-v1")
    private var writes = 0
    private let lifetime: TimeInterval = 14 * 24 * 60 * 60
    private let budget = 80 * 1024 * 1024

    nonisolated static func namespace(_ parts: [String]) -> String {
        let bytes = (try? JSONEncoder().encode(parts)) ?? Data()
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func read<Value: Decodable & Sendable>(_ type: Value.Type, key: [String]) -> Value? {
        guard let data = readData(key: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func write<Value: Encodable & Sendable>(_ value: Value, key: [String]) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        writeData(data, key: key)
    }

    func readData(key: [String]) -> Data? {
        let url = file(key)
        guard let attributes = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = attributes.contentModificationDate, Date.now.timeIntervalSince(date) < lifetime,
              let size = attributes.fileSize, size <= 4 * 1024 * 1024 else { return nil }
        return try? Data(contentsOf: url)
    }

    func writeData(_ data: Data, key: [String]) {
        guard !Task.isCancelled, data.count <= 4 * 1024 * 1024 else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file(key), options: .atomic)
            writes += 1
            if writes == 1 || writes.isMultiple(of: 16) { trim() }
        } catch {
            // Cache writes are optional, including when the system is low on storage.
        }
    }

    private func file(_ key: [String]) -> URL { directory.appending(path: Self.namespace(key)) }

    private func trim() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        else { return }
        let entries = files.compactMap { url -> (URL, Date, Int)? in
            guard let info = try? url.resourceValues(forKeys: keys), let date = info.contentModificationDate,
                  let size = info.fileSize else { return nil }
            return (url, date, size)
        }.sorted { $0.1 > $1.1 }
        var retainedBytes = 0
        for (url, date, size) in entries {
            if Date.now.timeIntervalSince(date) >= lifetime || retainedBytes + size > budget {
                try? FileManager.default.removeItem(at: url)
            } else {
                retainedBytes += size
            }
        }
    }
}

extension MediaItem.Record {
    func title(in library: MediaLibrary) -> MediaTitle? {
        switch (self, library) {
        case (.plex(let item), .plex(let source)): MediaTitle(.init(item: item, library: source))
        case (.server(let item), .jellyfin(let source)): MediaTitle(item, library: source)
        case (.server(let item), .emby(let source)): MediaTitle(item, library: source)
        default: nil
        }
    }
}

extension MediaLibrary {
    var homeCacheNamespace: String {
        switch self {
        case .plex(let source): HomeDiskCache.namespace(["plex", id, source.server.token])
        case .jellyfin(let source): HomeDiskCache.namespace([id, source.account.homeCacheNamespace(for: .jellyfin)])
        case .emby(let source): HomeDiskCache.namespace([id, source.account.homeCacheNamespace(for: .emby)])
        }
    }
}

extension MediaServerAPI.Account {
    func homeCacheNamespace(for provider: MediaProvider) -> String {
        HomeDiskCache.namespace([provider.rawValue, base.absoluteString, serverID, userID, token])
    }
}

// New arrivals lead the shelf. Surviving cards keep their relative positions
// even when a server returns ties in a different order.
func retainingHomeOrder<Item, ID: Hashable>(_ incoming: [Item], from previous: [Item],
                                             by id: KeyPath<Item, ID>) -> [Item] {
    var known = Set(previous.map { $0[keyPath: id] })
    let updates = Dictionary(incoming.map { ($0[keyPath: id], $0) }, uniquingKeysWith: { first, _ in first })
    let arrivals = incoming.filter { known.insert($0[keyPath: id]).inserted }
    var retained = Set<ID>()
    return arrivals + previous.compactMap {
        let key = $0[keyPath: id]
        return retained.insert(key).inserted ? updates[key] : nil
    }
}

struct MediaFormatBadge: Hashable {
    enum Kind: Hashable { case resolution, dynamicRange, audio }

    let kind: Kind
    let label: String

    static func reported(width: Int?, height: Int?, resolution: String? = nil, videoFormats: [String?],
                         audioCodec: String?, channels: Int?, audioFormats: [String?]) -> [Self] {
        var badges: [Self] = []
        if let label = resolutionLabel(width: width, height: height, reported: resolution) {
            badges.append(Self(kind: .resolution, label: label))
        }
        if let label = dynamicRangeLabel(videoFormats) {
            badges.append(Self(kind: .dynamicRange, label: label))
        }
        let audio = audioLabel(codec: audioCodec, formats: audioFormats)
        let layout = switch channels {
        case 1: "Mono"
        case 2: "Stereo"
        case 6: "5.1"
        case 8: "7.1"
        case let count? where count > 2: "\(count) ch"
        default: nil as String?
        }
        let audioParts = [audio, layout].compactMap { $0 }
        if !audioParts.isEmpty {
            badges.append(Self(kind: .audio, label: audioParts.joined(separator: " · ")))
        }
        return badges
    }

    private static func resolutionLabel(width: Int?, height: Int?, reported: String?) -> String? {
        switch reported?.lowercased() {
        case "8k", "4320", "4320p": return "8K"
        case "4k", "2160", "2160p": return "4K"
        default: break
        }
        let width = width ?? 0
        let height = height ?? 0
        if width >= 7_000 || height >= 4_000 { return "8K" }
        if width >= 3_600 || height >= 2_000 { return "4K" }
        if width >= 2_500 || height >= 1_400 { return "1440p" }
        switch reported?.lowercased() {
        case "1080", "1080p": return "1080p"
        case "720", "720p": return "720p"
        case "576", "576p": return "576p"
        case "480", "480p": return "480p"
        case "sd": return "SD"
        default: break
        }
        if width >= 1_880 || height >= 1_000 { return "1080p" }
        if width >= 1_240 || height >= 700 { return "720p" }
        if height >= 560 { return "576p" }
        if height >= 460 { return "480p" }
        return width > 0 || height > 0 ? "SD" : nil
    }

    private static func dynamicRangeLabel(_ formats: [String?]) -> String? {
        let details = formats.compactMap { $0 }.joined(separator: " ").lowercased()
        if details.contains("dovi") || details.contains("dolby vision") { return "Dolby Vision" }
        if details.contains("hdr10+") || details.contains("hdr10plus") { return "HDR10+" }
        if details.contains("hdr10") { return "HDR10" }
        if details.contains("hlg") || details.contains("arib-std-b67") { return "HLG" }
        if details.contains("hdr") || details.contains("smpte2084") { return "HDR" }
        return nil
    }

    private static func audioLabel(codec: String?, formats: [String?]) -> String? {
        let details = formats.compactMap { $0 }.joined(separator: " ").lowercased()
        if details.contains("atmos") { return "Dolby Atmos" }
        if details.contains("dts:x") || details.contains("dtsx") { return "DTS:X" }
        if details.contains("dts-hd ma") || details.contains("dts-hd master") { return "DTS-HD MA" }
        if details.contains("dts-hd") { return "DTS-HD" }
        switch codec?.lowercased() {
        case "truehd", "mlp": return "Dolby TrueHD"
        case "eac3", "e-ac-3": return "Dolby Digital Plus"
        case "ac3", "ac-3": return "Dolby Digital"
        case "dca", "dts": return "DTS"
        case "aac", "flac", "opus", "mp3", "alac": return codec?.uppercased()
        case let value? where value.hasPrefix("pcm"): return "PCM"
        default: return nil
        }
    }
}

struct MediaPage: Sendable {
    let items: [MediaTitle]
    let nextOffset: Int?
}
