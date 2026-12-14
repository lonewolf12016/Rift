import Foundation

struct LinkedLibrary: Codable, Hashable, Identifiable, Sendable {
    struct Source: Codable, Hashable, Identifiable, Sendable {
        let id: String
        let name: String
        let kind: String
        let serverID: String
        let connectionName: String

        init(_ library: MediaLibrary) {
            id = library.id
            name = library.name
            kind = library.kind
            serverID = library.serverID
            connectionName = library.connectionName
        }
    }

    var id = "linked/\(UUID().uuidString)"
    var name = ""
    var sources: [Source] = []
    var isAutomatic: Bool { id.hasPrefix("automatic/") }

    var kind: String {
        if isAutomatic { return id.split(separator: "/", maxSplits: 2).dropFirst().first.map(String.init) ?? "" }
        return sources.first?.kind ?? ""
    }

    var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            Set(sources.map(\.kind)).count == 1 && Set(sources.map(\.serverID)).count >= 2
    }

    private static func automaticID(name: String, kind: String) -> String {
        "automatic/\(kind)/\(name.mediaMatchName)"
    }

    static func automaticID(for library: MediaLibrary) -> String {
        automaticID(name: library.name, kind: library.kind)
    }

    func matchesAutomatically(_ source: Source) -> Bool {
        id == Self.automaticID(name: source.name, kind: source.kind)
    }

    static func automaticGroups(from libraries: [MediaLibrary], saved: [LinkedLibrary]) -> [LinkedLibrary] {
        // Saved automatic groups store explicit additions. Same-name sources
        // are resolved from the live catalog so later connections can join too.
        let claimedIDs = Set(saved.flatMap(\.sources).map(\.id))
        let remaining = libraries.filter { !claimedIDs.contains($0.id) }
        let matches = Dictionary(grouping: remaining, by: automaticID)
        let customized = Dictionary(saved.filter(\.isAutomatic).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(matches.keys).union(customized.keys).compactMap { id in
            let libraries = matches[id, default: []]
            let matchingSources = libraries.map(Source.init)
            if var group = customized[id] {
                group.sources = matchingSources + group.sources
                return group
            }
            guard let first = libraries.first else { return nil }
            let group = LinkedLibrary(id: id, name: first.name.trimmingCharacters(in: .whitespacesAndNewlines),
                                      sources: matchingSources)
            return group.canSave ? group : nil
        }
        .sorted { $0.id < $1.id }
    }

}

enum LibraryDestination: Identifiable {
    case source(MediaLibrary)
    case linked(LinkedLibrary)

    var id: String {
        switch self {
        case .source(let library): library.id
        case .linked(let library): library.id
        }
    }

    var name: String {
        switch self {
        case .source(let library): library.name
        case .linked(let library): library.name
        }
    }

    var kind: String {
        switch self {
        case .source(let library): library.kind
        case .linked(let library): library.kind
        }
    }

    var connectionName: String {
        switch self {
        case .source(let library): library.connectionName
        case .linked: "Joined Library"
        }
    }
}

struct LibraryEntry: Identifiable, Sendable {
    let title: MediaTitle
    let alternates: [MediaTitle]
    var prefetchedEpisodes: [MediaTitle] = []
    var previousShelfID: String? = nil

    init(_ title: MediaTitle, alternates: [MediaTitle] = []) {
        self.title = title
        self.alternates = alternates
    }

    var id: String { title.id }
    var shelfID: String { previousShelfID ?? id }
    var sources: [MediaTitle] { [title] + alternates }

    func addingCopies(_ copies: [MediaTitle]) -> Self {
        var known = Set(sources.map(\.id))
        let additions = copies.filter { known.insert($0.id).inserted }
        guard !additions.isEmpty else { return self }
        var updated = Self(title, alternates: alternates + additions)
        updated.prefetchedEpisodes = prefetchedEpisodes
        updated.previousShelfID = previousShelfID
        return updated
    }
    var availableLibraries: [MediaLibrary] {
        var servers = Set<String>()
        return (sources + prefetchedEpisodes).map(\.library).filter { servers.insert($0.serverID).inserted }
    }
    var availabilityDescription: String {
        let names = availableLibraries.map { library in
            library.isShared ? "\(library.connectionName) (shared)" : library.connectionName
        }
        return "Available on \(names.joined(separator: ", "))"
    }
}

struct LinkedLibraryPage {
    let entries: [LibraryEntry]
    let unavailable: [String]
}

struct JoinedCollection: Identifiable {
    let id: String
    let entry: LibraryEntry

    var name: String { entry.title.item.title }
    var dateAdded: Date? { entry.sources.compactMap(\.item.dateAdded).max() }

    static func alphabetical(_ lhs: Self, _ rhs: Self) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }

    static func join(_ titles: [MediaTitle]) -> [Self] {
        var seen = Set<[String]>()
        let unique = titles.filter { seen.insert([$0.library.serverID, $0.item.id]).inserted }
        return Dictionary(grouping: unique) { title in
            let name = title.item.title.mediaMatchName
            return name.isEmpty ? "item/\(title.id)" : "name/\(name)"
        }.map { id, sources in
            JoinedCollection(id: id, entry: LibraryEntry(sources[0], alternates: Array(sources.dropFirst())))
        }
    }
}

enum LinkedLibraryMatcher {
    static func externalIDs(for item: MediaItem) -> [String: Set<String>] {
        Identity.metadataIDs(item)
    }

    static func watchEntries(for titles: [MediaTitle]) -> [LibraryEntry] {
        matchedEntries(titles, scopeEpisodesBySeries: true)
    }

    static func matchesSeriesName(_ title: String, _ series: String) -> Bool {
        title.seriesMatchName == series.seriesMatchName
    }

    static func alternateSeriesSearch(_ title: String) -> String? {
        let words = title.seriesMatchName.split(separator: " ")
        guard words.count > 1, let word = words.max(by: { $0.count < $1.count }), word.count >= 3 else { return nil }
        return String(word)
    }

    static func matchesForWatchSync(_ title: MediaItem, _ candidate: MediaItem) -> Bool {
        Identity(title, scopeEpisodesBySeries: true)
            .matches(Identity(candidate, scopeEpisodesBySeries: true))
    }

    static func matchesForTrailer(_ title: MediaItem, candidate: MediaItem) -> Bool {
        Identity(title, scopeEpisodesBySeries: true)
            .matches(Identity(candidate, scopeEpisodesBySeries: true), matchMovieEdition: false)
    }
    static func recentEntries(from shelves: [[MediaTitle]], including copies: [MediaTitle] = [],
                              mergeMovieVersions: Bool = false, preserveServerRank: Bool = false) -> [LibraryEntry] {
        let rank = Dictionary(shelves.flatMap { shelf in
            shelf.enumerated().map { ($0.element.id, $0.offset) }
        }, uniquingKeysWith: min)

        return matchedEntries(shelves.flatMap { $0 } + copies, scopeEpisodesBySeries: true,
                              mergeMovieVersions: mergeMovieVersions)
            .compactMap { entry -> (entry: LibraryEntry, date: Date, rank: Int)? in
                let recent = entry.sources.filter { rank[$0.id] != nil }
                guard let position = recent.compactMap({ rank[$0.id] }).min() else { return nil }
                return (entry: entry, date: recent.compactMap { $0.item.dateAdded }.max() ?? .distantPast, rank: position)
            }
            .sorted {
                // Grouped TV items can have dates from when the season or series
                // first existed. The latest feed already ranks their new episodes.
                if preserveServerRank && $0.rank != $1.rank { return $0.rank < $1.rank }
                if $0.date != $1.date { return $0.date > $1.date }
                if $0.rank != $1.rank { return $0.rank < $1.rank }
                return $0.entry.id < $1.entry.id
            }
            .map(\.entry)
    }

    static func entries(for titles: [MediaTitle], insideShow: Bool = false,
                        scopeEpisodesBySeries: Bool = false) -> [LibraryEntry] {
        if insideShow {
            let seasons = titles.filter { $0.item.type == "season" }
            let episodes = titles.filter { $0.item.type == "episode" }
            if !seasons.isEmpty, !episodes.isEmpty {
                return combineSeasons(seasons, with: episodes)
            }
        }
        return matchedEntries(titles, scopeEpisodesBySeries: scopeEpisodesBySeries).sorted { left, right in
            let lhs = left.title.item, rhs = right.title.item
            let leftIndex = lhs.index ?? Int.max
            let rightIndex = rhs.index ?? Int.max
            if leftIndex != rightIndex { return leftIndex < rightIndex }
            let order = lhs.title.localizedStandardCompare(rhs.title)
            if order != .orderedSame { return order == .orderedAscending }
            return left.id < right.id
        }
    }

    private static func matchedEntries(_ titles: [MediaTitle], scopeEpisodesBySeries: Bool,
                                       mergeMovieVersions: Bool = false) -> [LibraryEntry] {
        // A title can appear in more than one library on the same server.
        var seen = Set<[String]>()
        let titles = titles.filter { seen.insert([$0.library.serverID, $0.item.id]).inserted }
        let identities = titles.map { Identity($0.item, scopeEpisodesBySeries: scopeEpisodesBySeries) }
        let groups = matchingGroups(Array(titles.indices), titles: titles, identities: identities,
                                    usingOnlyIDs: false, mergeMovieVersions: mergeMovieVersions)
        return groups.map { group in
            let sources = group.sorted().map { titles[$0] }
            return LibraryEntry(sources[0], alternates: Array(sources.dropFirst()))
        }
    }

    private static func matchingGroups(_ candidates: [Int], titles: [MediaTitle],
                                       identities: [Identity], usingOnlyIDs: Bool, mergeMovieVersions: Bool) -> [[Int]] {
        var buckets: [MatchKey: [Int]] = [:]
        for index in candidates {
            for key in identities[index].keys where !usingOnlyIDs || key.isExternal {
                buckets[key, default: []].append(index)
            }
        }

        var visited = Set<Int>()
        var groups: [[Int]] = []
        for index in candidates where visited.insert(index).inserted {
            var group = [index]
            var next = 0
            while next < group.count {
                let current = group[next]
                next += 1
                for key in identities[current].keys {
                    for candidate in buckets[key, default: []] where !visited.contains(candidate) {
                        guard titles[current].library.isDemo == titles[candidate].library.isDemo,
                              identities[current].matches(identities[candidate]) else { continue }
                        visited.insert(candidate)
                        group.append(candidate)
                    }
                }
            }

            // The Movies shelf can group copies from different libraries on one server,
            // such as its HD and 4K libraries. Keep ambiguous records in one library separate.
            let sourceIDs = group.map { index in
                let title = titles[index]
                return mergeMovieVersions && title.item.type == "movie" ? title.library.id : title.library.serverID
            }
            if Set(sourceIDs).count == group.count, group.allSatisfy({ first in
                group.allSatisfy { second in first == second || identities[first].matches(identities[second], usingOnlyIDs: usingOnlyIDs) }
            }) {
                groups.append(group)
            } else if usingOnlyIDs {
                groups.append(contentsOf: group.map { [$0] })
            } else {
                // Ambiguous title matches should never undo an unambiguous shared ID.
                groups += matchingGroups(group, titles: titles, identities: identities, usingOnlyIDs: true,
                                         mergeMovieVersions: mergeMovieVersions)
            }
        }
        return groups
    }

    private static func combineSeasons(_ seasons: [MediaTitle], with episodes: [MediaTitle]) -> [LibraryEntry] {
        // Plex can return episodes directly under a show. Place those episodes in
        // the matching season when another source supplies an unambiguous season.
        var entries = entries(for: seasons)
        var seasonsByNumber: [Int: [Int]] = [:]
        for index in entries.indices {
            if let number = entries[index].title.item.index { seasonsByNumber[number, default: []].append(index) }
        }
        var looseEpisodes: [MediaTitle] = []
        for episode in episodes {
            if let number = episode.item.parentIndex, let matches = seasonsByNumber[number], matches.count == 1,
               let index = matches.first {
                entries[index].prefetchedEpisodes.append(episode)
            } else {
                looseEpisodes.append(episode)
            }
        }
        return entries + self.entries(for: looseEpisodes)
    }

    fileprivate enum MatchKey: Hashable, Codable, Sendable {
        case external(String, String, String)
        case title(String, String, Int)
        case season(String, Int)
        case episode(String, Int, Int, String)

        var isExternal: Bool {
            if case .external = self { return true }
            return false
        }
    }

    struct Identity: Codable, Sendable {
        let type: String
        let season: Int?
        private let index: Int?
        private let duration: Int64?
        private let external: [String: Set<String>]
        private let edition: String
        fileprivate let keys: Set<MatchKey>

        var metadataCount: Int { external.count }

        init(_ item: MediaItem, scopeEpisodesBySeries: Bool) {
            type = item.type
            season = item.parentIndex
            index = item.index
            duration = item.duration
            external = Self.metadataIDs(item)
            edition = item.plex?.editionTitle?.mediaMatchName ?? ""
            let title = item.title.mediaMatchName
            var keys = Set(external.flatMap { namespace, ids in
                ids.map { MatchKey.external(item.type, namespace, $0) }
            })
            switch item.type {
            case "movie", "show":
                if let year = item.year, !title.isEmpty {
                    keys.insert(.title(item.type, title, year))
                    if item.type == "show", !item.title.seriesMatchName.isEmpty {
                        keys.insert(.title(item.type, item.title.seriesMatchName, year))
                    }
                }
            case "season":
                let series = scopeEpisodesBySeries ? item.series?.mediaMatchName : ""
                if let series, (!scopeEpisodesBySeries || !series.isEmpty), let number = item.index {
                    keys.insert(.season(series, number))
                    if scopeEpisodesBySeries, let normalized = item.series?.seriesMatchName, !normalized.isEmpty {
                        keys.insert(.season(normalized, number))
                    }
                }
            case "episode":
                let series = scopeEpisodesBySeries ? item.series?.mediaMatchName : ""
                if let series, (!scopeEpisodesBySeries || !series.isEmpty),
                   let season = item.parentIndex, let number = item.index, !title.isEmpty {
                    keys.insert(.episode(series, season, number, title))
                    if scopeEpisodesBySeries, let normalized = item.series?.seriesMatchName, !normalized.isEmpty {
                        keys.insert(.episode(normalized, season, number, title))
                    }
                }
            default: break
            }
            self.keys = keys
        }

        func matches(_ other: Self, usingOnlyIDs: Bool = false, matchMovieEdition: Bool = true) -> Bool {
            let commonKeys = keys.intersection(other.keys)
            guard usingOnlyIDs ? commonKeys.contains(where: \.isExternal) : !commonKeys.isEmpty else { return false }
            for (namespace, ids) in external {
                if let otherIDs = other.external[namespace], ids.isDisjoint(with: otherIDs) { return false }
            }
            if type == "season" || type == "episode" {
                if let number = index, let otherNumber = other.index, number != otherNumber { return false }
                if let season, let otherSeason = other.season, season != otherSeason {
                    return false
                }
            }
            if type == "movie" && matchMovieEdition {
                guard edition == other.edition else { return false }
                if let first = duration, let second = other.duration, first > 0, second > 0,
                   abs(first - second) > 120_000 {
                    return false
                }
            }
            return true
        }

        static func metadataIDs(_ item: MediaItem) -> [String: Set<String>] {
            let namespaces = ["imdb", "tmdb", "tvdb"]
            var identifiers: [String: Set<String>] = [:]
            for (key, value) in item.serverItem?.providerIDs ?? [:] {
                let namespace = key.lowercased()
                let id = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if namespaces.contains(namespace), !id.isEmpty, id != "0" {
                    identifiers[namespace, default: []].insert(id)
                }
            }
            if let plex = item.plex {
                var guids = plex.guids?.map(\.id) ?? []
                if let guid = plex.guid { guids.append(guid) }
                for guid in guids {
                    guard let url = URLComponents(string: guid), let scheme = url.scheme?.lowercased(),
                          let id = url.host?.lowercased(), !id.isEmpty, id != "0", url.path.isEmpty else { continue }
                    // Plex legacy agents use the same IDs with a longer scheme.
                    let namespace = scheme.replacingOccurrences(of: "com.plexapp.agents.", with: "")
                    if namespaces.contains(namespace) { identifiers[namespace, default: []].insert(id) }
                    if namespace == "themoviedb" { identifiers["tmdb", default: []].insert(id) }
                    if namespace == "thetvdb" { identifiers["tvdb", default: []].insert(id) }
                }
            }
            return identifiers
        }
    }
}

private extension String {
    var seriesMatchName: String {
        components(separatedBy: .punctuationCharacters).joined(separator: " ").mediaMatchName
    }

    var mediaMatchName: String {
        folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
