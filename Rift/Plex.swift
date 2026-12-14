import Foundation
import Security

struct PlexClient: Sendable {
    let deviceID: String
    private let routes = PlexRoutes()
    private let cloud = URL(string: "https://plex.tv")!
    private let session = MediaServerSession()
    private let playbackReportingSession = MediaServerSession.playbackReporting()

    private let artworkSession: MediaServerSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 2
        return MediaServerSession(configuration: configuration)
    }()

    func cancelRequests() {
        session.cancel()
        playbackReportingSession.cancel()
        artworkSession.cancel()
    }

    func createPIN() async throws -> PIN {
        try await request(cloud.appending(path: "/api/v2/pins"), method: "POST", activity: .init(.pair))
    }

    func check(_ pin: PIN) async throws -> PIN {
        let url = cloud.appending(path: "/api/v2/pins/\(pin.id)")
        do {
            return try await request(url, activity: .init(.pair, ignoresNotFound: true))
        } catch PlexError.http(404) {
            await MediaServerDiagnostics.shared.record(provider: .plex, url: url, activity: .init(.pair),
                                                       failure: .plexLinkExpired)
            throw PlexError.expired
        }
    }

    func servers(token: String) async throws -> [Server] {
        let url = URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1")!
        let resources: [Resource] = try await request(url, token: token, activity: .init(.discover))
        let acceptedShares: [String: SharedServer]
        if resources.contains(where: \.needsAcceptedShare) {
            let sharesURL = URL(string: "https://clients.plex.tv/api/v2/shared_servers/received/accepted")!
            do {
                let shares: [SharedServer] = try await request(sharesURL, token: token, timeout: 6, activity: .init(.discover))
                acceptedShares = Dictionary(shares.map { ($0.machineIdentifier, $0) }, uniquingKeysWith: { first, second in
                    first.ownerName == nil ? second : first
                })
            } catch {
                try Task.checkCancellation()
                acceptedShares = [:]
            }
        } else {
            acceptedShares = [:]
        }
        return resources.compactMap { resource in
            let share = acceptedShares[resource.clientIdentifier]
            guard resource.services.contains("server") ||
                    (resource.requiresShareConfirmation && share != nil),
                  let token = resource.accessToken, !token.isEmpty else { return nil }
            let candidates: [Connection] = resource.connections ?? []
            let secure = candidates.filter { connection in
                let url = connection.uri
                return url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
            }
            let connections = secure.sorted { $0.priority < $1.priority }
            let owned = share == nil ? resource.owned : false
            let ownerName = owned == false ? resource.ownerName ?? share?.ownerName : nil
            return Server(id: resource.clientIdentifier, name: resource.name, connections: connections,
                          token: token, owned: owned, ownerName: ownerName)
        }
    }

    func libraries(on server: Server) async throws -> [Library] {
        do {
            let result = try await reachableLibraries(on: server)
            await routes.remember(result.route, on: server)
            if result.libraries.isEmpty {
                await MediaServerDiagnostics.shared.record(provider: .plex, serverName: server.name, url: result.route,
                                                           activity: .init(.libraryList), failure: .noLibraries)
            }
            return result.libraries
        } catch PlexError.noSecureConnection {
            await MediaServerDiagnostics.shared.record(provider: .plex, serverName: server.name,
                                                       activity: .init(.connect), failure: .noSecureConnection)
            throw PlexError.noSecureConnection
        }
    }

    private func reachableLibraries(on server: Server, excluding excluded: URL? = nil) async throws
        -> (route: URL, libraries: [Library]) {
        let candidates = server.connections.filter { $0.uri != excluded }
        let local = candidates.filter { $0.relay != true && $0.local == true }
        let remote = candidates.filter { $0.relay != true && $0.local != true }
        let relay = candidates.filter { $0.relay == true }
        var failure: Error = PlexError.noSecureConnection
        for tier in [local, remote, relay] where !tier.isEmpty {
            do {
                return try await firstReachableLibraryList(tier, server: server)
            } catch {
                try Task.checkCancellation()
                failure = error
            }
        }
        throw failure
    }

    private func firstReachableLibraryList(_ routes: [Connection], server: Server) async throws
        -> (route: URL, libraries: [Library]) {
        try await withThrowingTaskGroup(of: Result<(route: URL, libraries: [Library]), Error>.self) { group in
            for route in routes {
                group.addTask {
                    do {
                        let url = route.uri.appending(path: "/library/sections")
                        let result: Envelope = try await request(url, token: server.token, timeout: 8,
                                                                 serverName: server.name, activity: .init(.libraryList))
                        let sections = result.container.directories ?? []
                        let supported = sections.filter { $0.type == "movie" || $0.type == "show" }
                        return .success((route.uri, supported.map { Library(section: $0, server: server, base: route.uri) }))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            var failure: Error = PlexError.noSecureConnection
            for try await result in group {
                try Task.checkCancellation()
                switch result {
                case .success(let libraries):
                    group.cancelAll()
                    return libraries
                case .failure(let error):
                    failure = error
                }
            }
            throw failure
        }
    }

    func titles(in library: Library) async throws -> [Title] {
        let activity = MediaServerActivity(.recentlyAdded, title: library.section.title)
        return try await withRoute(for: library) { route in
            let isTV = library.section.type == "show"
            if isTV {
                do {
                    let items = try await recentTelevision(in: library, route: route)
                    if !items.isEmpty { return items.map { Title(item: $0, library: library) } }
                } catch let error where Self.canUseRecentEpisodeFallback(error) {
                    try Task.checkCancellation()
                }
            }
            let path = "/library/sections/\(library.section.key)/all"
            var url = URLComponents(url: route.appending(path: path), resolvingAgainstBaseURL: false)!
            url.queryItems = [
                URLQueryItem(name: "type", value: isTV ? "4" : "1"),
                URLQueryItem(name: "sort", value: "addedAt:desc"),
                URLQueryItem(name: "includeGuids", value: "1")
            ] + (isTV ? [
                URLQueryItem(name: "X-Plex-Container-Start", value: "0"),
                URLQueryItem(name: "X-Plex-Container-Size", value: "64")
            ] : [URLQueryItem(name: "limit", value: "16")])
            if !isTV {
                return try await metadata(at: url.url!, server: library.server, activity: activity)
                    .filter { $0.type == "movie" }.prefix(16).map { Title(item: $0, library: library) }
            }

            let page: BrowseEnvelope = try await request(url.url!, token: library.server.token,
                                                         serverName: library.server.name, activity: activity)
            var representedShows = Set<String>()
            let recent = page.container.items.filter { item in
                guard item.type == "episode" else { return false }
                let series = item.grandparentRatingKey ?? item.grandparentTitle ?? item.ratingKey
                return representedShows.insert(series).inserted
            }.prefix(16).map { Title(item: $0, library: library) }
            return recent
        }
    }

    private static func canUseRecentEpisodeFallback(_ error: Error) -> Bool {
        switch error {
        case PlexError.http(let code):
            return [400, 404, 408, 429].contains(code) || (500...599).contains(code)
        case is DecodingError:
            return true
        default:
            return (error as? URLError)?.code == .timedOut
        }
    }

    private func recentTelevision(in library: Library, route: URL) async throws -> [Item] {
        let section = library.section.key
        var url = URLComponents(url: route.appending(path: "/hubs/home/recentlyAdded"), resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "type", value: "2"),
            URLQueryItem(name: "sectionID", value: section),
            URLQueryItem(name: "contentDirectoryID", value: section),
            URLQueryItem(name: "pinnedContentDirectoryID", value: section),
            URLQueryItem(name: "X-Plex-Container-Size", value: "16"),
            URLQueryItem(name: "includeGuids", value: "1")
        ]
        let result: BrowseEnvelope = try await request(url.url!, token: library.server.token, timeout: 4,
                                                       serverName: library.server.name,
                                                       activity: .init(.recentlyAdded, title: library.section.title))
        return Array(result.container.items.filter {
            ["show", "season", "episode"].contains($0.type) &&
                ($0.librarySectionID.map(String.init) ?? section) == section
        }.prefix(16))
    }

    struct LibraryPage: Sendable {
        let items: [Title]
        let nextOffset: Int?
    }

    func browse(_ library: Library, parent: Title?, offset: Int, pageSize: Int = 30,
                search: String? = nil, collections: Bool = false, recent: Bool = false,
                groupRecentSeries: Bool = false) async throws -> LibraryPage {
        return try await withRoute(for: library) { route in
            let path: String
            let expected: Set<String>
            var query = [
                URLQueryItem(name: "X-Plex-Container-Start", value: String(offset)),
                URLQueryItem(name: "X-Plex-Container-Size", value: String(pageSize)),
                URLQueryItem(name: "includeGuids", value: "1")
            ]
            if let parent {
                path = "/library/metadata/\(parent.item.ratingKey)/children"
                switch parent.item.type {
                case "collection": expected = ["movie", "show", "season", "episode"]
                case "show": expected = ["season", "episode"]
                default: expected = ["episode"]
                }
            } else {
                path = "/library/sections/\(library.section.key)/all"
                let isTV = library.section.type == "show"
                let episodes = recent && !groupRecentSeries
                expected = collections ? ["collection"] : isTV ? [episodes ? "episode" : "show"] : ["movie"]
                query += [
                    URLQueryItem(name: "type", value: collections ? "18" : isTV ? (episodes ? "4" : "2") : "1"),
                    URLQueryItem(name: "sort", value: recent ? "addedAt:desc" : "titleSort:asc")
                ]
            }
            if let search { query.append(URLQueryItem(name: "title", value: search)) }
            var url = URLComponents(url: route.appending(path: path), resolvingAgainstBaseURL: false)!
            url.queryItems = query
            let result: BrowseEnvelope = try await request(url.url!, token: library.server.token, serverName: library.server.name,
                                                           activity: .init(.browse, title: parent?.item.title ?? library.section.title))
            let items = result.container.items
            let consumed = max(items.count, result.container.size ?? 0)
            let next = offset + consumed
            let hasMore = result.container.totalSize.map { next < $0 } ?? (consumed >= pageSize)
            let advanced = result.container.offset.map { $0 == offset } ?? true
            return LibraryPage(items: items.filter { expected.contains($0.type) }.map { Title(item: $0, library: library) },
                               nextOffset: consumed > 0 && hasMore && advanced ? next : nil)
        }
    }

    struct SeasonalFeed: Sendable {
        let titles: [Title]
        let hubNames: [String]
    }

    func seasonalFeed(in library: Library, expanded: Bool = false) async throws -> SeasonalFeed {
        let section = library.section.key
        let activity = MediaServerActivity(.browse, title: library.section.title, ignoresNotFound: true)
        return try await withRoute(for: library) { route in
            let server = library.server
            let query = [
                URLQueryItem(name: "count", value: expanded ? "100" : "16"),
                URLQueryItem(name: "includeGuids", value: "1")
            ]
            var url = URLComponents(url: route.appending(path: "/hubs/promoted"), resolvingAgainstBaseURL: false)!
            url.queryItems = query
            let envelope: HubEnvelope
            do {
                envelope = try await request(url.url!, token: server.token, timeout: 5,
                                             serverName: server.name, activity: activity)
            } catch PlexError.http(404) {
                return SeasonalFeed(titles: [], hubNames: [])
            }
            var items: [Item] = []
            var hubNames: [String] = []
            for hub in envelope.container.hubs ?? [] where hub.isSeasonal && hub.size != 0 && hub.promoted != false {
                var titles = hub.items ?? []
                let keys = hub.metadataIDs
                if keys.count > titles.count, expanded || titles.isEmpty {
                    let ids = expanded ? keys[...] : keys.prefix(16)
                    for start in stride(from: 0, to: ids.count, by: 75) {
                        let end = min(start + 75, ids.count)
                        let path = "/library/metadata/" + ids[start..<end].joined(separator: ",")
                        let fetched = try await metadata(at: route.appending(path: path), server: server, activity: activity)
                        titles += fetched
                    }
                }
                let matching = titles.filter { item in
                    item.type == "movie" && (item.librarySectionID.map { String($0) == section } ?? (hub.sectionID == section))
                }
                guard !matching.isEmpty else { continue }
                items += matching
                if let name = hub.title?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    hubNames.append(name)
                }
            }
            var seen = Set<String>()
            let unique = items.filter { seen.insert($0.ratingKey).inserted }
            let titles = (expanded ? unique[...] : unique.prefix(16)).map { Title(item: $0, library: library) }
            return SeasonalFeed(titles: titles, hubNames: hubNames)
        }
    }

    private struct HubEnvelope: Decodable {
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }

        struct Container: Decodable {
            let hubs: [Hub]?
            enum CodingKeys: String, CodingKey { case hubs = "Hub" }
        }

        struct Hub: Decodable {
            let identifier: String?
            let title: String?
            let hubKey: String?
            let key: String?
            let items: [Item]?
            let size: Int?
            let promoted: Bool?

            enum CodingKeys: String, CodingKey {
                case identifier = "hubIdentifier", title, hubKey, key, size, promoted, items = "Metadata"
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                identifier = try values.decodeIfPresent(String.self, forKey: .identifier)
                title = try values.decodeIfPresent(String.self, forKey: .title)
                hubKey = try values.decodeIfPresent(String.self, forKey: .hubKey)
                key = try values.decodeIfPresent(String.self, forKey: .key)
                items = try? values.decode([Item].self, forKey: .items)
                size = values.plexInteger(.size)
                promoted = (try? values.decode(Bool.self, forKey: .promoted)) ?? values.plexInteger(.promoted).map { $0 != 0 }
            }

            var isSeasonal: Bool {
                let id = identifier ?? ""
                return id == "movie.curated" || id.hasPrefix("movie.curated.")
                    || id == "movie.seasonal" || id.hasPrefix("movie.seasonal.")
                    || title?.caseInsensitiveCompare("Seasonal Movies") == .orderedSame
            }

            var sectionID: String? {
                let components = identifier?.split(separator: ".") ?? []
                guard components.count >= 3, components[0] == "movie",
                      components[1] == "curated" || components[1] == "seasonal" else { return nil }
                return String(components[2])
            }

            var metadataIDs: [Substring] {
                let prefix = "/library/metadata/"
                for path in [hubKey, key].compactMap({ $0 }) where path.hasPrefix(prefix) {
                    let keys = path.dropFirst(prefix.count).split(separator: ",", omittingEmptySubsequences: false)
                    if !keys.isEmpty, keys.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) {
                        return keys
                    }
                }
                return []
            }
        }
    }

    func continueWatching(in library: Library) async throws -> [Title] {
        let path = "/hubs/sections/\(library.section.key)/continueWatching/items"
        return try await continueWatchingItems(path: path, through: library)
            .filter { $0.type == (library.section.type == "show" ? "episode" : "movie") }
            .map { Title(item: $0, library: library) }
    }

    func continueWatching(on libraries: [Library]) async throws -> [Title] {
        guard let routeLibrary = libraries.first else { return [] }
        let sections = Dictionary(libraries.map { ($0.section.key, $0) }, uniquingKeysWith: { first, _ in first })
        let items = try await continueWatchingItems(path: "/hubs/continueWatching/items", through: routeLibrary)
            .filter { $0.type == "movie" || $0.type == "episode" }
        let missing = items.filter { $0.librarySectionID == nil }
        let recovered = try await watchSections(for: missing, through: routeLibrary)
        return try items.compactMap { item in
            // Fall back to section-scoped feeds if the server cannot identify the row's library.
            guard let sectionID = item.librarySectionID ?? recovered[item.ratingKey] else { throw PlexError.noMetadata }
            guard let library = sections[String(sectionID)] else { return nil }
            return Title(item: item, library: library)
        }
    }

    private func watchSections(for items: [Item], through library: Library) async throws -> [String: Int] {
        guard !items.isEmpty else { return [:] }
        return try await withRoute(for: library) { route in
            var sections: [String: Int] = [:]
            for start in stride(from: 0, to: items.count, by: 16) {
                let keys = items[start..<min(start + 16, items.count)].map(\.ratingKey)
                guard keys.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
                    throw PlexError.noMetadata
                }
                let path = "/library/metadata/" + keys.joined(separator: ",")
                let details = try await metadata(at: route.appending(path: path), server: library.server,
                                                 activity: .init(.watchHistory))
                for item in details { sections[item.ratingKey] = item.librarySectionID }
            }
            return sections
        }
    }

    private func continueWatchingItems(path: String, through library: Library) async throws -> [Item] {
        var items: [Item] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            let page = try await watchItems(in: library, path: path, filters: [], offset: offset, limit: 50)
            let additions = page.items.filter { seen.insert($0.ratingKey).inserted }
            items += additions
            guard !additions.isEmpty, let next = page.nextOffset else { return items }
            offset = next
        }
    }

    func watchPage(in library: Library, resumable: Bool, offset: Int, limit: Int) async throws -> LibraryPage {
        let page = try await watchItems(in: library, path: "/library/sections/\(library.section.key)/all", filters: [
            URLQueryItem(name: "type", value: library.section.type == "show" ? "4" : "1"),
            URLQueryItem(name: resumable ? "inProgress" : "unwatched", value: resumable ? "1" : "0"),
            URLQueryItem(name: "sort", value: "lastViewedAt:desc")
        ], offset: offset, limit: limit)
        let expectedType = library.section.type == "show" ? "episode" : "movie"
        return LibraryPage(items: page.items.filter { $0.type == expectedType }.map { Title(item: $0, library: library) },
                           nextOffset: page.nextOffset)
    }

    private func watchItems(in library: Library, path: String, filters: [URLQueryItem],
                            offset: Int, limit: Int) async throws -> (items: [Item], nextOffset: Int?) {
        return try await withRoute(for: library) { route in
            var url = URLComponents(url: route.appending(path: path), resolvingAgainstBaseURL: false)!
            url.queryItems = filters + [
                URLQueryItem(name: "includeGuids", value: "1"),
                URLQueryItem(name: "X-Plex-Container-Start", value: String(offset)),
                URLQueryItem(name: "X-Plex-Container-Size", value: String(limit))
            ]
            let result: BrowseEnvelope = try await request(url.url!, token: library.server.token, serverName: library.server.name,
                                                           activity: .init(.watchHistory, title: library.section.title))
            let count = max(result.container.size ?? 0, result.container.items.count)
            let next = offset + count
            let advanced = result.container.offset.map { $0 == offset } ?? true
            let hasMore = result.container.totalSize.map { next < $0 } ?? (count >= limit)
            return (result.container.items, count > 0 && advanced && hasMore ? next : nil)
        }
    }

    func syncWatchState(_ state: WatchState, for title: Title) async throws {
        let library = title.library
        let id = title.item.ratingKey
        let activity = MediaServerActivity(.syncWatchHistory, title: title.displayName)
        // Use one route for a write. Retrying a scrobble against a second route could count it twice.
        let route = await routes.preferred(on: library.server) ?? library.base
        if (state.played && state.position.seconds == 0) || state.isUnwatchedReset {
            let played = (title.item.viewCount ?? 0) > 0
            guard played != state.played || (title.item.viewOffset ?? 0) > 0 else { return }
            let action = state.played ? "/:/scrobble" : "/:/unscrobble"
            var url = URLComponents(url: route.appending(path: action), resolvingAgainstBaseURL: false)!
            url.queryItems = [
                URLQueryItem(name: "key", value: id),
                URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library")
            ]
            _ = try await responseData(from: url.url!, method: "PUT", token: library.server.token, accept: "*/*",
                                       serverName: library.server.name, activity: activity)
            return
        }
        var url = URLComponents(url: route.appending(path: "/:/timeline"), resolvingAgainstBaseURL: false)!
        let duration = title.item.duration ?? Int((state.position.duration ?? 0) * 1_000)
        let time = Int((state.position.seconds * 1_000).rounded())
        url.queryItems = [
            URLQueryItem(name: "ratingKey", value: id),
            URLQueryItem(name: "key", value: "/library/metadata/\(id)"),
            URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
            URLQueryItem(name: "state", value: "stopped"),
            URLQueryItem(name: "time", value: String(time)),
            URLQueryItem(name: "duration", value: String(max(time, duration))),
            URLQueryItem(name: "offline", value: "1")
        ]
        if state.date != .distantPast {
            url.queryItems?.append(URLQueryItem(name: "updated", value: String(Int(state.date.timeIntervalSince1970))))
        }
        // Keep offline "stopped" updates separate from the device's live timeline.
        _ = try await responseData(from: url.url!, token: library.server.token, accept: "*/*",
                                   clientIdentifier: "\(deviceID)-watch-history",
                                   serverName: library.server.name, activity: activity)
    }

    func details(for title: Title) async throws -> Item {
        try await details(id: title.item.ratingKey, title: title.displayName, in: title.library)
    }

    func themeMusic(id: String, preferredPath: String?, in library: Library) async throws -> Data? {
        guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let path = "/library/metadata/\(id)/theme"
        let activity = MediaServerActivity(.themeMusic, ignoresNotFound: true)
        return try await withRoute(for: library) { route in
            func isThemePath(_ key: String) -> Bool {
                guard key.hasPrefix(path + "/") else { return key == path }
                return MediaServerAPI.ThemeSongs.isValidID(String(key.dropFirst(path.count + 1)))
            }
            func audio(at key: String) async throws -> Data? {
                do {
                    return try await responseData(from: route.appending(path: key), token: library.server.token,
                                                  accept: "audio/*", timeout: 6, serverName: library.server.name,
                                                  activity: activity, maximumBytes: MediaServerAPI.themeAudioLimit)
                } catch PlexError.http(404) {
                    return nil
                }
            }
            var tried = Set<String>()
            func tryTheme(_ key: String?) async throws -> Data? {
                guard let key, isThemePath(key), tried.insert(key).inserted else { return nil }
                return try await audio(at: key)
            }
            if let result = try await tryTheme(preferredPath) { return result }
            // Browse results can omit the timestamped theme URL advertised by the show's metadata.
            let response: Envelope? = try? await request(route.appending(path: "/library/metadata/\(id)"),
                                                        token: library.server.token, timeout: 6,
                                                        serverName: library.server.name, activity: activity)
            try Task.checkCancellation()
            if let result = try await tryTheme(response?.container.items?.first?.theme) { return result }
            if let result = try await tryTheme(path) { return result }
            do {
                let themes: ThemeList = try await request(route.appending(path: path + "s"), token: library.server.token,
                                                          timeout: 4, serverName: library.server.name, activity: activity)
                for key in themes.container.tracks {
                    if let result = try await tryTheme(key) { return result }
                }
                return nil
            } catch PlexError.http(404) {
                return nil
            }
        }
    }

    private struct ThemeList: Decodable {
        struct Container: Decodable {
            struct Track: Decodable { let key: String? }
            let track: [Track]?
            let metadata: [Track]?
            var tracks: [String] { (track ?? metadata ?? []).compactMap(\.key) }
            enum CodingKeys: String, CodingKey { case track = "Track", metadata = "Metadata" }
        }

        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }

    func watchDetails(ids: [String], in library: Library) async throws -> [Title] {
        return try await withRoute(for: library) { route in
            let activity = MediaServerActivity(.watchHistory, title: library.section.title)
            var titles: [Title] = []
            for start in stride(from: 0, to: ids.count, by: 16) {
                let keys = ids[start..<min(start + 16, ids.count)]
                guard keys.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
                    continue
                }
                let url = route.appending(path: "/library/metadata/" + keys.joined(separator: ","))
                let items = try await metadata(at: url, server: library.server, activity: activity)
                titles += items.filter { keys.contains($0.ratingKey) }.map { Title(item: $0, library: library) }
            }
            return titles
        }
    }

    func details(id: String, title: String? = nil, in library: Library) async throws -> Item {
        let activity = MediaServerActivity(.details, title: title)
        return try await withRoute(for: library) { route in
            let url = route.appending(path: "/library/metadata/\(id)")
            guard let item = try await metadata(at: url, server: library.server, activity: activity).first else {
                await MediaServerDiagnostics.shared.record(provider: .plex, serverName: library.server.name, url: route,
                                                           activity: activity, failure: .missingDetails)
                throw PlexError.noMetadata
            }
            return item
        }
    }

    private func withRoute<Value: Sendable>(for library: Library,
                                            operation: @Sendable (URL) async throws -> Value) async throws -> Value {
        let server = library.server
        let first = await routes.preferred(on: server) ?? library.base
        do {
            return try await operation(first)
        } catch let requestError {
            try Task.checkCancellation()
            guard Self.isConnectionFailure(requestError),
                  server.connections.contains(where: { $0.uri != first }) else { throw requestError }
            let alternate: URL
            do {
                alternate = try await routes.recover(on: server, failed: first) {
                    try await reachableLibraries(on: server, excluding: first).route
                }
            } catch {
                try Task.checkCancellation()
                throw requestError
            }
            try Task.checkCancellation()
            return try await operation(alternate)
        }
    }

    private static func isConnectionFailure(_ error: Error) -> Bool {
        if let plex = error as? PlexError, case .http(let status) = plex {
            return [502, 503, 504].contains(status)
        }
        guard let error = error as? URLError else { return false }
        return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
                .secureConnectionFailed, .serverCertificateUntrusted, .notConnectedToInternet].contains(error.code)
    }

    func artwork(at path: String, in library: Library, kind: MediaArtworkKind) async throws -> Data {
        guard path.hasPrefix("/library/metadata/") else { throw PlexError.noMetadata }
        if kind == .titleLogo {
            guard let image = URLComponents(string: path), image.host == nil, image.scheme == nil else {
                throw PlexError.noMetadata
            }
            // Fetch the selected asset directly to preserve its alpha channel.
            return try await withRoute(for: library) { route in
                var url = URLComponents(url: route.appending(path: image.path), resolvingAgainstBaseURL: false)!
                url.percentEncodedQuery = image.percentEncodedQuery
                return try await responseData(from: url.url!, token: library.server.token, accept: "image/*",
                                              timeout: 8, artwork: true, serverName: library.server.name,
                                              activity: .init(.artwork, title: library.section.title, ignoresNotFound: true))
            }
        }
        let base = await routes.preferred(on: library.server) ?? library.base
        let serverURL = base.appending(path: "/photo/:/transcode")
        var url = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "url", value: path),
            URLQueryItem(name: "width", value: String(kind.width)),
            URLQueryItem(name: "height", value: String(kind.height)),
            URLQueryItem(name: "minSize", value: "1"),
            URLQueryItem(name: "upscale", value: "0")
        ]
        return try await responseData(from: url.url!, token: library.server.token, accept: "image/*",
                                      timeout: 8, artwork: true, serverName: library.server.name,
                                      activity: .init(.artwork, title: library.section.title, ignoresNotFound: true))
    }

    func playback(for title: Title, details: Item?, preferences: PlaybackPreferences = .init()) async throws -> Clip {
        let listing = title.library
        let item: Item
        if let details { item = details }
        else { item = try await self.details(for: title) }
        do {
            return try await withRoute(for: listing) { base in
                let library = Library(section: listing.section, server: listing.server, base: base)
                return try await playback(item, name: title.displayName, in: library, preferences: preferences)
            }
        } catch PlexError.noMedia {
            await MediaServerDiagnostics.shared.record(provider: .plex, serverName: listing.server.name, url: listing.base,
                                                       activity: .init(.preparePlayback, title: title.displayName),
                                                       failure: .noPlayableStream)
            throw PlexError.noMedia
        }
    }

    func trailer(for title: Title) async throws -> Clip {
        let library = title.library
        let server = library.server
        let activity = MediaServerActivity(.findTrailer, title: title.displayName, ignoresNotFound: true)
        let available: [Item] = try await withRoute(for: library) { route in
            let path = "/library/metadata/\(title.item.ratingKey)"
            var url = URLComponents(url: route.appending(path: path), resolvingAgainstBaseURL: false)!
            url.queryItems = [URLQueryItem(name: "includeExtras", value: "1")]
            let result: BrowseEnvelope = try await request(url.url!, token: server.token, timeout: 5,
                                                           serverName: server.name, activity: activity)
            let parent = result.container.items.first
            let extras = result.container.items + (parent?.extras?.items ?? [])
            let trailers = extras.filter(\.isTrailer)
            if !trailers.isEmpty { return trailers }

            // Some Plex libraries only identify the primary trailer in the details response.
            guard let key = parent?.primaryExtraKey ?? title.item.primaryExtraKey,
                  key.hasPrefix("/library/metadata/"), key != path, !key.contains("?") else { return [] }
            let primary: BrowseEnvelope = try await request(route.appending(path: key), token: server.token, timeout: 5,
                                                            serverName: server.name, activity: activity)
            return primary.container.items.filter(\.isTrailer)
        }
        let base = await routes.preferred(on: server) ?? library.base
        let trailerLibrary = Library(section: library.section, server: server, base: base)
        for extra in available {
            try Task.checkCancellation()
            for part in extra.media?.flatMap(\.parts) ?? [] {
                guard let stream = try await hostedTrailerStream(for: part, in: trailerLibrary) else { continue }
                return Clip(title: extra.title, source: "Plex · \(server.name)",
                            streams: [stream], codec: nil, resumeAt: 0)
            }
            if let clip = try? await playback(extra, name: extra.title, in: library) { return clip }
        }
        throw TrailerError.missing
    }

    private func hostedTrailerStream(for part: Part, in library: Library) async throws -> Clip.Stream? {
        let route = library.server.routeLabel(library.base)
        if let remote = MediaServerAPI.remoteTrailerURL(part.key) {
            return Clip.Stream(url: remote, mode: .original, route: route)
        }
        guard let relative = URLComponents(string: part.key), relative.scheme == nil, relative.host == nil,
              relative.path.hasPrefix("/services/"), relative.fragment == nil,
              let url = playbackURL(path: relative.path, in: library, query: relative.queryItems ?? []) else { return nil }

        // Follow the hosted trailer's redirects using HTTPS before handing the stream to AVPlayer.
        var current = url
        for _ in 0..<5 {
            var request = URLRequest(url: current, timeoutInterval: 4)
            request.httpMethod = "HEAD"
            do {
                let (_, response) = try await session.data(for: request)
                guard let response = response as? HTTPURLResponse else { break }
                if !(300..<400).contains(response.statusCode) {
                    if response.statusCode == 404 || response.statusCode == 410 { return nil }
                    current = response.url ?? current
                    if let file = try await cacheHostedTrailer(at: current, response: response) {
                        return Clip.Stream(url: file.url, mode: .original, route: route, stop: { file.remove() })
                    }
                    return Clip.Stream(url: current, mode: .original, route: route)
                }
                let origin = response.url ?? current
                guard let location = response.value(forHTTPHeaderField: "Location"),
                      let destination = URL(string: location, relativeTo: origin)?.absoluteURL,
                      var target = URLComponents(url: destination, resolvingAgainstBaseURL: false),
                      let scheme = target.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      target.host != nil, target.user == nil, target.password == nil
                else { return nil }
                target.scheme = "https"
                if scheme == "http", target.port == 80 { target.port = nil }
                if target.host != origin.host, let query = target.percentEncodedQueryItems,
                   query.contains(where: { $0.name.caseInsensitiveCompare("X-Plex-Token") == .orderedSame }) {
                    target.percentEncodedQueryItems = query.filter {
                        $0.name.caseInsensitiveCompare("X-Plex-Token") != .orderedSame
                    }
                }
                guard let next = target.url, next != current else { return nil }
                current = next
            } catch {
                try Task.checkCancellation()
                return Clip.Stream(url: current, mode: .original, route: route)
            }
        }
        return nil
    }

    private func cacheHostedTrailer(at url: URL, response: HTTPURLResponse) async throws -> TemporaryTrailer? {
        // Some Plex-hosted MP4s play as files even when AVPlayer rejects their CDN stream.
        let maximumSize: Int64 = 64 * 1_024 * 1_024
        guard response.mimeType == "video/mp4", (1...maximumSize).contains(response.expectedContentLength) else {
            return nil
        }
        let request = URLRequest(url: url, timeoutInterval: 12)
        let (downloaded, reply) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        try Task.checkCancellation()
        guard (reply as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        do {
            guard let bytes = try downloaded.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  Int64(bytes) == response.expectedContentLength else { return nil }
            return try TemporaryTrailer(downloaded: downloaded)
        } catch {
            await RiftDiagnostics.shared.recordLocalError(.cacheTrailer, error: error)
            throw error
        }
    }

    static func removeCachedTrailers() throws {
        let files = FileManager.default
        let entries = try files.contentsOfDirectory(at: files.temporaryDirectory, includingPropertiesForKeys: nil)
        for entry in entries where entry.lastPathComponent.hasPrefix(TemporaryTrailer.filenamePrefix)
            && entry.pathExtension == "mp4" {
            do { try files.removeItem(at: entry) }
            catch CocoaError.fileNoSuchFile { }
        }
    }

    private final class TemporaryTrailer: Sendable {
        static let filenamePrefix = "RiftTrailer-"
        let url: URL

        init(downloaded: URL) throws {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(Self.filenamePrefix)\(UUID().uuidString).mp4")
            try FileManager.default.moveItem(at: downloaded, to: path)
            url = path
        }

        func remove() {
            try? FileManager.default.removeItem(at: url)
        }

        deinit { remove() }
    }

    private func playback(_ item: Item, name: String, in library: Library,
                          preferences: PlaybackPreferences = .init()) async throws -> Clip {
        let base = library.base
        guard let media = item.media, !media.isEmpty else { throw PlexError.noMedia }
        let selectedTracks = media.enumerated().filter { _, version in
            let tracks = version.parts.first?.playbackTracks ?? []
            if let audio = preferences.audio, !tracks.contains(where: { $0.kind == .audio && $0.id == audio }) {
                return false
            }
            if case .track(let subtitle) = preferences.subtitles {
                return tracks.contains { $0.kind == .subtitles && $0.id == subtitle }
            }
            return true
        }
        guard !selectedTracks.isEmpty else { throw PlexError.noMedia }
        var automatic = preferences
        automatic.quality = .automatic
        let original = selectedTracks.first { _, version in
            let part = version.parts.first
            let tracks = part?.playbackTracks ?? []
            let resolved = automatic.resolvingTracks(in: tracks, defaultCodec: version.audioCodec)
            guard let nativeTracks = resolved.nativeTracks(in: tracks, fileDefaultAudio: part?.fileDefaultAudio) else { return false }
            return version.supportsOriginalPlayback(audio: nativeTracks.audio ?? tracks.first {
                $0.kind == .audio && $0.isDefault
            }, allowTrueHD: preferences.allowsTrueHD)
        }
        let index = original?.offset ?? selectedTracks[0].offset
        let part = media[index].parts.first
        let tracks = (part?.playbackTracks ?? []).map { track in
            guard track.isExternal, LocalSubtitle.Format(track.codec) == .srt,
                  let key = part?.streams?.first(where: { $0.id == track.id })?.key,
                  key.range(of: #"^/library/streams/[0-9]+(?:\.srt)?$"#, options: .regularExpression) != nil else { return track }
            var track = track
            track.externalSubtitleURL = playbackURL(path: key, in: library)
            return track
        }
        let resolved = preferences.resolvingTracks(in: part?.id == nil ? [] : tracks,
                                                    defaultCodec: media[index].audioCodec)
        let localSubtitle = LocalSubtitle.selected(in: tracks, preferences: resolved)
        let originalOnly = preferences.quality == .original
        var selection: [URLQueryItem] = []
        if let audio = resolved.audio { selection.append(URLQueryItem(name: "audioStreamID", value: String(audio))) }
        switch resolved.subtitles {
        case .automatic: break
        case .off:
            if part?.id != nil && (preferences.subtitles == .off || tracks.contains {
                $0.kind == .subtitles && ($0.isDefault || $0.isForced)
            }) {
                selection.append(URLQueryItem(name: "subtitleStreamID", value: "0"))
            }
        case .track(let id): selection.append(URLQueryItem(name: "subtitleStreamID", value: String(id)))
        }
        if !originalOnly && !selection.isEmpty {
            guard let id = part?.id,
                  var url = URLComponents(url: base.appending(path: "/library/parts/\(id)"), resolvingAgainstBaseURL: false)
            else { throw PlexError.noMedia }
            url.queryItems = selection
            if let endpoint = url.url {
                _ = try await responseData(from: endpoint, method: "PUT", token: library.server.token, accept: "*/*",
                                           serverName: library.server.name, activity: .init(.preparePlayback, title: name))
            }
        }
        var streams: [Clip.Stream] = []
        let directSessionID = UUID().uuidString.lowercased()
        if localSubtitle?.requiresRemux != true,
           let nativeTracks = resolved.nativeTracks(in: tracks, fileDefaultAudio: part?.fileDefaultAudio),
           media[index].supportsOriginalPlayback(audio: nativeTracks.audio ?? tracks.first {
               $0.kind == .audio && $0.isDefault
           }, allowTrueHD: resolved.allowsTrueHD), let part,
           let url = playbackURL(path: part.key, in: library, query: [
               URLQueryItem(name: "X-Plex-Session-Identifier", value: directSessionID)
           ]) {
            let report = playbackReporter(for: item, in: library, sessionID: directSessionID, partID: part.id)
            streams.append(Clip.Stream(url: url, mode: .original, route: library.server.routeLabel(library.base),
                                       report: report, nativeTracks: nativeTracks.needsSelection ? nativeTracks : nil,
                                       localSubtitle: localSubtitle))
        }
        if media[index].parts.count == 1, let part,
           part.key.hasPrefix("/library/parts/"),
           let localPlan = LocalMKVPlayback.plan(container: part.container ?? media[index].container ?? URL(fileURLWithPath: part.key).pathExtension,
                                     video: media[index].videoCodec, tracks: tracks, preferences: resolved),
           streams.isEmpty || localPlan.decoder == .trueHD,
           let url = playbackURL(path: part.key, in: library, query: [
               URLQueryItem(name: "X-Plex-Session-Identifier", value: directSessionID)
           ]) {
            let report = playbackReporter(for: item, in: library, sessionID: directSessionID, partID: part.id)
            streams.insert(Clip.Stream(url: url, mode: .localRemux, route: library.server.routeLabel(library.base),
                                       report: report, localPlan: localPlan, localSubtitle: localSubtitle), at: 0)
        }
        if !streams.contains(where: { $0.mode == .original }),
           media[index].parts.count == 1, media[index].hasNativeVideo, resolved.allowsVideoCopy {
            let candidate = try serverStream(for: item, in: library, mediaIndex: index,
                                             preferences: resolved, fragmentedMP4: true)
            if let decision = await streamDecision(for: candidate, in: library, title: name),
               decision.copiesVideo {
                streams.append(candidate)
            }
            try Task.checkCancellation()
        }
        if !originalOnly {
            streams.append(try serverStream(for: item, in: library, mediaIndex: index, preferences: resolved))
        }
        guard !streams.isEmpty else { throw OriginalPlaybackError.unavailable }
        let version = media[index]
        let container = part?.container ?? version.container ?? part.map { URL(fileURLWithPath: $0.key).pathExtension }
        return Clip(title: name, source: "Plex · \(library.server.name)",
                    streams: streams, codec: version.videoCodec?.uppercased(),
                    resumeAt: Double(item.viewOffset ?? 0) / 1_000,
                    serverTracks: part?.id == nil ? [] : tracks, selectedServerAudio: resolved.audio,
                    selectedServerSubtitles: resolved.subtitles,
                    playbackLogSource: .init(provider: .plex, container: container, video: version.videoCodec,
                        width: version.width, height: version.height, defaultAudio: part?.fileDefaultAudio,
                        eligibility: LocalMKVPlayback.eligibility(container: container, video: version.videoCodec,
                                                                  tracks: tracks, preferences: resolved)))
    }

    private func playbackReporter(for item: Item, in library: Library, sessionID: String,
                                  partID: Int?) -> PlaybackReport.Sender {
        return { report in
            let time = Int((report.seconds * 1_000).rounded())
            let duration = report.duration.map { Int(($0 * 1_000).rounded()) } ?? item.duration ?? 0
            var endpoint = URLComponents(url: library.base.appending(path: "/:/timeline"), resolvingAgainstBaseURL: false)!
            endpoint.queryItems = [
                URLQueryItem(name: "ratingKey", value: item.ratingKey),
                URLQueryItem(name: "key", value: "/library/metadata/\(item.ratingKey)"),
                URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
                URLQueryItem(name: "state", value: report.state.rawValue),
                URLQueryItem(name: "time", value: String(time)),
                URLQueryItem(name: "duration", value: String(max(time, duration)))
            ]
            if let partID { endpoint.queryItems?.append(URLQueryItem(name: "partID", value: String(partID))) }
            _ = try await responseData(from: endpoint.url!, token: library.server.token,
                                       accept: "*/*", timeout: 5, playbackSessionID: sessionID,
                                       serverName: library.server.name, activity: .init(.playbackProgress, title: item.title))
        }
    }

    private func streamDecision(for stream: Clip.Stream, in library: Library, title: String) async -> StreamDecision? {
        var endpoint = URLComponents(url: stream.url, resolvingAgainstBaseURL: false)
        endpoint?.path = stream.url.deletingLastPathComponent().path + "/decision"
        guard let url = endpoint?.url else { return nil }
        return try? await request(url, token: library.server.token, timeout: 4, serverName: library.server.name,
                                  activity: .init(.preparePlayback, title: title, ignoresNotFound: true))
    }

    private struct StreamDecision: Decodable {
        struct Container: Decodable {
            struct Item: Decodable {
                struct Media: Decodable {
                    struct Part: Decodable {
                        struct Stream: Decodable {
                            let streamType: Int
                            let decision: String?
                        }
                        let Stream: [Stream]?
                    }
                    let Part: [Part]?
                }
                let Media: [Media]?
            }
            let Metadata: [Item]?
        }
        let MediaContainer: Container

        var copiesVideo: Bool {
            let video = MediaContainer.Metadata?.first?.Media?.first?.Part?.first?.Stream?.filter { $0.streamType == 1 }
            return video?.isEmpty == false && video?.allSatisfy { $0.decision == "copy" } == true
        }
    }

    private func serverStream(for item: Item, in library: Library, mediaIndex: Int,
                              preferences: PlaybackPreferences, fragmentedMP4: Bool = false) throws -> Clip.Stream {
        let sessionID = UUID().uuidString.lowercased()
        var burnSubtitles = false
        if case .track = preferences.subtitles { burnSubtitles = true }
        let container = fragmentedMP4 ? "mp4" : "mpegts"
        let video = fragmentedMP4 ? "hevc,h264" : "h264"
        let audio = preferences.quality == .automatic ? "aac,ac3,eac3" : "aac"
        var query = [
            URLQueryItem(name: "path", value: "/library/metadata/\(item.ratingKey)"),
            URLQueryItem(name: "mediaIndex", value: String(mediaIndex)),
            URLQueryItem(name: "protocol", value: "hls"),
            URLQueryItem(name: "session", value: sessionID),
            URLQueryItem(name: "X-Plex-Session-Identifier", value: sessionID),
            URLQueryItem(name: "directPlay", value: "0"),
            URLQueryItem(name: "directStream", value: preferences.allowsVideoCopy ? "1" : "0"),
            URLQueryItem(name: "directStreamAudio", value: preferences.convertsAudio ? "0" : "1"),
            URLQueryItem(name: "X-Plex-Client-Profile-Name", value: "Generic"),
            URLQueryItem(name: "X-Plex-Client-Profile-Extra", value: "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=\(container)&videoCodec=\(video)&audioCodec=\(audio)&replace=true)")
        ]
        if let limits = preferences.quality.limits {
            query.append(URLQueryItem(name: "videoResolution", value: "\(limits.width)x\(limits.height)"))
            query.append(URLQueryItem(name: "maxVideoBitrate", value: String(limits.kbps)))
        }
        if fragmentedMP4 { query.append(URLQueryItem(name: "partIndex", value: "0")) }
        if burnSubtitles { query.append(URLQueryItem(name: "subtitles", value: "burn")) }
        if preferences.subtitles == .off { query.append(URLQueryItem(name: "subtitles", value: "none")) }
        guard let url = playbackURL(path: "/video/:/transcode/universal/start.m3u8", in: library, query: query),
              var stop = URLComponents(url: library.base.appending(path: "/video/:/transcode/universal/stop"), resolvingAgainstBaseURL: false) else {
            throw PlexError.noMedia
        }
        stop.queryItems = [URLQueryItem(name: "session", value: sessionID)]
        guard let stopURL = stop.url else { throw PlexError.noMedia }
        let report = playbackReporter(for: item, in: library, sessionID: sessionID,
                                      partID: item.media?[mediaIndex].parts.first?.id)
        return Clip.Stream(url: url, mode: fragmentedMP4 ? .directStream : .server,
                           route: library.server.routeLabel(library.base), report: report) {
            _ = try? await responseData(from: stopURL, token: library.server.token, accept: "*/*",
                                        serverName: library.server.name,
                                        activity: .init(.stopStream, title: item.title, ignoresNotFound: true))
        }
    }

    private func playbackURL(path: String, in library: Library, query: [URLQueryItem] = []) -> URL? {
        guard var url = URLComponents(url: library.base.appending(path: path), resolvingAgainstBaseURL: false) else { return nil }
        url.queryItems = query + [
            URLQueryItem(name: "X-Plex-Token", value: library.server.token),
            URLQueryItem(name: "X-Plex-Product", value: "Rift"),
            URLQueryItem(name: "X-Plex-Device-Name", value: "Rift"),
            URLQueryItem(name: "X-Plex-Client-Identifier", value: deviceID)
        ]
        return url.url
    }

    private func metadata(at url: URL, server: Server, activity: MediaServerActivity) async throws -> [Item] {
        let result: Envelope = try await request(url, token: server.token, serverName: server.name, activity: activity)
        return result.container.items ?? []
    }

    private func request<T: Decodable>(_ url: URL, method: String = "GET", token: String? = nil,
                                       timeout: TimeInterval = 12, serverName: String? = nil,
                                       activity: MediaServerActivity) async throws -> T {
        let data = try await responseData(from: url, method: method, token: token,
                                         accept: "application/json", timeout: timeout, serverName: serverName, activity: activity)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            await MediaServerDiagnostics.shared.record(provider: .plex, serverName: serverName,
                                                       url: url, activity: activity, failure: .unreadableResponse)
            throw error
        }
    }

    private func responseData(from url: URL, method: String = "GET", token: String?, accept: String,
                              timeout: TimeInterval = 12, artwork: Bool = false,
                              playbackSessionID: String? = nil, clientIdentifier: String? = nil, serverName: String?,
                              activity: MediaServerActivity, maximumBytes: Int? = nil) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if [.playbackProgress, .syncWatchHistory, .watchHistory, .recentlyAdded].contains(activity.operation) {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("Rift", forHTTPHeaderField: "X-Plex-Product")
        request.setValue("Rift", forHTTPHeaderField: "X-Plex-Device-Name")
        request.setValue(clientIdentifier ?? deviceID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.setValue(playbackSessionID, forHTTPHeaderField: "X-Plex-Session-Identifier")
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        let requestSession = artwork ? artworkSession : session
        let connection = activity.operation == .playbackProgress ? playbackReportingSession : requestSession
        return try await activity.fetch(request, using: connection, provider: .plex,
                                        serverName: serverName, maximumBytes: maximumBytes,
                                        invalidResponse: URLError(.badServerResponse),
                                        httpError: PlexError.http)
    }

    struct PIN: Decodable {
        let id: Int
        let code: String
        let expiresIn: Int?
        let authToken: String?

        var link: URL {
            var components = URLComponents(string: "https://plex.tv/link/")!
            components.queryItems = [URLQueryItem(name: "pin", value: code)]
            return components.url!
        }
    }

    struct Server: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let connections: [Connection]
        let token: String
        let owned: Bool?
        let ownerName: String?

        func routeLabel(_ url: URL) -> String {
            connections.first { $0.uri == url }?.label ?? "Plex connection"
        }
    }

    struct Library: Identifiable, Equatable, Sendable {
        let section: Section
        let server: Server
        let base: URL
        var id: String { "\(server.id)/\(section.key)" }
    }

    struct Title: Identifiable, Sendable {
        let item: Item
        let library: Library
        var id: String { "\(library.id)/\(item.ratingKey)" }
        var displayName: String {
            item.grandparentTitle.map { "\($0) · \(item.title)" } ?? item.title
        }
    }

    struct Section: Codable, Equatable, Sendable {
        let key: String
        let type: String
        let title: String
    }

    struct Item: Codable, Sendable {
        let ratingKey: String
        let title: String
        let type: String
        let grandparentTitle: String?
        let grandparentRatingKey: String?
        let parentTitle: String?
        let parentRatingKey: String?
        let librarySectionID: Int?
        let summary: String?
        let year: Int?
        let viewOffset: Int?
        let viewCount: Int?
        let leafCount: Int?
        let viewedLeafCount: Int?
        let lastViewedAt: Int?
        let thumb: String?
        let grandparentThumb: String?
        let art: String?
        let parentArt: String?
        let grandparentArt: String?
        let theme: String?
        let parentTheme: String?
        let grandparentTheme: String?
        let clearLogo: String?
        let contentRating: String?
        let duration: Int?
        let parentIndex: Int?
        let index: Int?
        let genres: [Genre]?
        let guid: String?
        let guids: [GUID]?
        let editionTitle: String?
        let addedAt: Int?
        let media: [Media]?
        let extras: BrowseContainer?
        let primaryExtraKey: String?
        let subtype: String?
        let extraType: Int?

        var isTrailer: Bool { type.lowercased() == "trailer" || subtype?.lowercased() == "trailer" || extraType == 1 }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if let number = try? values.decode(Int.self, forKey: .ratingKey) {
                ratingKey = String(number)
            } else {
                ratingKey = try values.decode(String.self, forKey: .ratingKey)
            }
            title = try values.decode(String.self, forKey: .title)
            type = try values.decode(String.self, forKey: .type)
            grandparentTitle = try? values.decode(String.self, forKey: .grandparentTitle)
            grandparentRatingKey = (try? values.decode(String.self, forKey: .grandparentRatingKey))
                ?? values.plexInteger(.grandparentRatingKey).map(String.init)
            parentTitle = try? values.decode(String.self, forKey: .parentTitle)
            parentRatingKey = (try? values.decode(String.self, forKey: .parentRatingKey))
                ?? values.plexInteger(.parentRatingKey).map(String.init)
            librarySectionID = values.plexInteger(.librarySectionID)
            summary = try? values.decode(String.self, forKey: .summary)
            thumb = try? values.decode(String.self, forKey: .thumb)
            grandparentThumb = try? values.decode(String.self, forKey: .grandparentThumb)
            art = try? values.decode(String.self, forKey: .art)
            parentArt = try? values.decode(String.self, forKey: .parentArt)
            grandparentArt = try? values.decode(String.self, forKey: .grandparentArt)
            theme = try? values.decode(String.self, forKey: .theme)
            parentTheme = try? values.decode(String.self, forKey: .parentTheme)
            grandparentTheme = try? values.decode(String.self, forKey: .grandparentTheme)
            let images = try? values.decode([MetadataImage].self, forKey: .images)
            let logo = try? values.decode(String.self, forKey: .clearLogo)
            clearLogo = (images ?? []).first(where: { $0.type == "clearLogo" && $0.url?.hasPrefix("/library/metadata/") == true })?.url
                ?? logo.flatMap { $0.hasPrefix("/library/metadata/") ? $0 : nil }
            contentRating = try? values.decode(String.self, forKey: .contentRating)
            year = values.plexInteger(.year)
            addedAt = values.plexInteger(.addedAt)
            viewOffset = values.plexInteger(.viewOffset)
            viewCount = values.plexInteger(.viewCount)
            leafCount = values.plexInteger(.leafCount)
            viewedLeafCount = values.plexInteger(.viewedLeafCount)
            lastViewedAt = values.plexInteger(.lastViewedAt)
            duration = values.plexInteger(.duration)
            parentIndex = values.plexInteger(.parentIndex)
            index = values.plexInteger(.index)
            genres = try? values.decode([Genre].self, forKey: .genres)
            media = try? values.decode([Media].self, forKey: .media)
            guid = try? values.decode(String.self, forKey: .guid)
            guids = try? values.decode([GUID].self, forKey: .guids)
            editionTitle = try? values.decode(String.self, forKey: .editionTitle)
            extras = try? values.decode(BrowseContainer.self, forKey: .extras)
            primaryExtraKey = try? values.decode(String.self, forKey: .primaryExtraKey)
            subtype = try? values.decode(String.self, forKey: .subtype)
            extraType = values.plexInteger(.extraType)
        }

        // Home snapshots carry the metadata used by cards and matching. Playback
        // details, extras and theme paths are fetched when opening a title.
        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(ratingKey, forKey: .ratingKey)
            try values.encode(title, forKey: .title)
            try values.encode(type, forKey: .type)
            try values.encodeIfPresent(grandparentTitle, forKey: .grandparentTitle)
            try values.encodeIfPresent(grandparentRatingKey, forKey: .grandparentRatingKey)
            try values.encodeIfPresent(parentTitle, forKey: .parentTitle)
            try values.encodeIfPresent(parentRatingKey, forKey: .parentRatingKey)
            try values.encodeIfPresent(librarySectionID, forKey: .librarySectionID)
            try values.encodeIfPresent(summary, forKey: .summary)
            try values.encodeIfPresent(year, forKey: .year)
            try values.encodeIfPresent(viewOffset, forKey: .viewOffset)
            try values.encodeIfPresent(viewCount, forKey: .viewCount)
            try values.encodeIfPresent(leafCount, forKey: .leafCount)
            try values.encodeIfPresent(viewedLeafCount, forKey: .viewedLeafCount)
            try values.encodeIfPresent(lastViewedAt, forKey: .lastViewedAt)
            try values.encodeIfPresent(thumb, forKey: .thumb)
            try values.encodeIfPresent(grandparentThumb, forKey: .grandparentThumb)
            try values.encodeIfPresent(art, forKey: .art)
            try values.encodeIfPresent(parentArt, forKey: .parentArt)
            try values.encodeIfPresent(grandparentArt, forKey: .grandparentArt)
            try values.encodeIfPresent(clearLogo, forKey: .clearLogo)
            try values.encodeIfPresent(contentRating, forKey: .contentRating)
            try values.encodeIfPresent(duration, forKey: .duration)
            try values.encodeIfPresent(parentIndex, forKey: .parentIndex)
            try values.encodeIfPresent(index, forKey: .index)
            try values.encodeIfPresent(genres, forKey: .genres)
            try values.encodeIfPresent(guid, forKey: .guid)
            try values.encodeIfPresent(guids, forKey: .guids)
            try values.encodeIfPresent(editionTitle, forKey: .editionTitle)
            try values.encodeIfPresent(addedAt, forKey: .addedAt)
        }

        enum CodingKeys: String, CodingKey {
            case ratingKey, title, type, grandparentTitle, grandparentRatingKey, parentTitle, librarySectionID, summary, year, viewOffset
            case thumb, grandparentThumb, contentRating, duration, parentIndex, index
            case art, parentArt, grandparentArt, clearLogo
            case theme, parentTheme, grandparentTheme
            case viewCount, leafCount, viewedLeafCount, lastViewedAt, parentRatingKey
            case guid, editionTitle, addedAt, primaryExtraKey, subtype, extraType
            case extras = "Extras"
            case guids = "Guid"
            case genres = "Genre"
            case media = "Media"
            case images = "Image"
        }

        private struct MetadataImage: Decodable {
            let type: String?
            let url: String?
        }
    }

    struct GUID: Codable, Sendable { let id: String }

    struct Genre: Codable, Sendable { let tag: String }

    struct Media: Decodable, Sendable {
        let videoCodec: String?
        let audioCodec: String?
        let audioChannels: Int?
        let videoResolution: String?
        let container: String?
        let width: Int?
        let height: Int?
        let parts: [Part]

        var hasNativeVideo: Bool { NativeVideoPlayback.supports(videoCodec) }

        func supportsOriginalPlayback(audio track: PlaybackTrack?, allowTrueHD: Bool) -> Bool {
            guard parts.count == 1, let key = parts.first?.key, key.hasPrefix("/library/parts/") else { return false }
            let container = (parts.first?.container ?? self.container)?.lowercased()
                ?? URL(fileURLWithPath: key).pathExtension.lowercased()
            let audio = (track?.codec ?? audioCodec)?.lowercased() ?? ""
            let format = track?.audioFormat ?? PlaybackAudioFormat(codec: audio)
            return ["mp4", "m4v", "mov"].contains(container)
                && hasNativeVideo
                && (audio.isEmpty || (format != nil && format != .unsupported && format != .trueHD)
                    || (allowTrueHD && format == .trueHD))
        }

        enum CodingKeys: String, CodingKey {
            case videoCodec, audioCodec, audioChannels, videoResolution, container, width, height
            case parts = "Part"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            videoCodec = try values.decodeIfPresent(String.self, forKey: .videoCodec)
            audioCodec = try values.decodeIfPresent(String.self, forKey: .audioCodec)
            audioChannels = values.plexInteger(.audioChannels)
            videoResolution = (try? values.decode(String.self, forKey: .videoResolution))
                ?? values.plexInteger(.videoResolution).map(String.init)
            container = try values.decodeIfPresent(String.self, forKey: .container)
            width = values.plexInteger(.width)
            height = values.plexInteger(.height)
            parts = try values.decode([Part].self, forKey: .parts)
        }
    }

    struct Part: Decodable, Sendable {
        let key: String
        let container: String?
        let id: Int?
        let streams: [Stream]?

        var fileDefaultAudio: Int? { streams?.first { $0.type == 2 && $0.fileDefault }?.id }

        var playbackTracks: [PlaybackTrack] {
            let streams = streams ?? []
            let hasSelectedAudio = streams.contains { $0.type == 2 && $0.selected }
            return streams.compactMap { stream in
                guard var track = stream.playbackTrack else { return nil }
                if track.kind == .audio && !hasSelectedAudio { track.isDefault = stream.fileDefault }
                return track
            }
        }

        enum CodingKeys: String, CodingKey { case key, container, id; case streams = "Stream" }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            key = try values.decode(String.self, forKey: .key)
            container = try values.decodeIfPresent(String.self, forKey: .container)
            id = values.plexInteger(.id)
            streams = try? values.decode([Stream].self, forKey: .streams)
        }
    }

    struct Stream: Decodable, Sendable {
        let id: Int?
        let index: Int?
        let type: Int?
        let displayTitle: String?
        let extendedDisplayTitle: String?
        let profile: String?
        let audioProfile: String?
        let colorTransfer: String?
        let dolbyVision: Bool
        let hdr10Plus: Bool
        let language: String?
        let codec: String?
        let languageCode: String?
        let channels: Int?
        let key: String?
        let fileDefault: Bool
        let forced: Bool
        let selected: Bool
        enum CodingKeys: String, CodingKey {
            case id, index, displayTitle, language, codec, languageCode, selected, forced, channels, key
            case extendedDisplayTitle, profile, audioProfile
            case colorTransfer = "colorTrc"
            case dolbyVision = "DOVIPresent"
            case hdr10Plus = "HDR10PlusPresent"
            case type = "streamType"
            case fileDefault = "default"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = values.plexInteger(.id)
            index = values.plexInteger(.index)
            type = values.plexInteger(.type)
            displayTitle = try values.decodeIfPresent(String.self, forKey: .displayTitle)
            extendedDisplayTitle = try? values.decode(String.self, forKey: .extendedDisplayTitle)
            profile = try? values.decode(String.self, forKey: .profile)
            audioProfile = try? values.decode(String.self, forKey: .audioProfile)
            colorTransfer = try? values.decode(String.self, forKey: .colorTransfer)
            dolbyVision = (try? values.decode(Bool.self, forKey: .dolbyVision)) ?? (values.plexInteger(.dolbyVision) == 1)
            hdr10Plus = (try? values.decode(Bool.self, forKey: .hdr10Plus)) ?? (values.plexInteger(.hdr10Plus) == 1)
            language = try values.decodeIfPresent(String.self, forKey: .language)
            codec = try? values.decode(String.self, forKey: .codec)
            languageCode = try? values.decode(String.self, forKey: .languageCode)
            channels = values.plexInteger(.channels)
            key = try? values.decode(String.self, forKey: .key)
            fileDefault = (try? values.decode(Bool.self, forKey: .fileDefault)) ?? (values.plexInteger(.fileDefault) == 1)
            forced = (try? values.decode(Bool.self, forKey: .forced)) ?? (values.plexInteger(.forced) == 1)
            selected = (try? values.decode(Bool.self, forKey: .selected)) ?? (values.plexInteger(.selected) == 1)
        }

        var playbackTrack: PlaybackTrack? {
            guard let id, type == 2 || type == 3 else { return nil }
            let kind: PlaybackTrack.Kind = type == 2 ? .audio : .subtitles
            return PlaybackTrack(id: id, kind: kind, name: displayTitle ?? language ?? "Track \(id)",
                                 isDefault: selected, codec: codec, language: languageCode ?? language,
                                 isForced: forced, channels: channels, isExternal: kind == .subtitles && key != nil,
                                 streamIndex: index)
        }
    }

    private struct Resource: Decodable {
        let name: String
        let clientIdentifier: String
        let provides: String
        let accessToken: String?
        let connections: [Connection]?
        let owned: Bool?
        let sourceTitle: String?

        var ownerName: String? { sourceTitle?.plexDisplayName }

        var services: [String] {
            provides.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }

        var requiresShareConfirmation: Bool {
            owned != true && services.contains("controller") && !services.contains("server")
        }

        var needsAcceptedShare: Bool {
            requiresShareConfirmation || (owned == false && services.contains("server") && ownerName == nil)
        }
    }

    private struct SharedServer: Decodable {
        let machineIdentifier: String
        let ownerName: String?

        private struct Owner: Decodable {
            let username: String?
            let title: String?
        }

        private enum CodingKeys: String, CodingKey { case machineIdentifier, owner }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            machineIdentifier = try values.decode(String.self, forKey: .machineIdentifier)
            let owner = try? values.decode(Owner.self, forKey: .owner)
            ownerName = owner?.username?.plexDisplayName ?? owner?.title?.plexDisplayName
        }
    }

    struct Connection: Decodable, Equatable, Sendable {
        let uri: URL
        let local: Bool?
        let relay: Bool?
        var priority: Int { relay == true ? 2 : local == true ? 0 : 1 }
        var label: String {
            if relay == true { return "Relay" }
            return local == true ? "Local" : "Remote"
        }
    }

    private struct Envelope: Decodable {
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }

    private struct Container: Decodable {
        let directories: [Section]?
        let items: [Item]?

        enum CodingKeys: String, CodingKey {
            case directories = "Directory"
            case items = "Metadata"
        }
    }

    private struct BrowseEnvelope: Decodable {
        let container: BrowseContainer
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }

    struct BrowseContainer: Decodable, Sendable {
        let items: [Item]
        let size: Int?
        let offset: Int?
        let totalSize: Int?

        enum CodingKeys: String, CodingKey {
            case metadata = "Metadata"
            case directory = "Directory"
            case video = "Video"
            case size, offset, totalSize
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if values.contains(.metadata) {
                items = try values.decodeIfPresent([Item].self, forKey: .metadata) ?? []
            } else {
                let directories = try values.decodeIfPresent([Item].self, forKey: .directory) ?? []
                let videos = try values.decodeIfPresent([Item].self, forKey: .video) ?? []
                items = directories + videos
            }
            size = values.plexInteger(.size)
            offset = values.plexInteger(.offset)
            totalSize = values.plexInteger(.totalSize)
        }
    }
}

private extension String {
    var plexDisplayName: String? {
        let name = trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

private extension KeyedDecodingContainer {
    func plexInteger(_ key: Key) -> Int? {
        if let value = try? decode(Int.self, forKey: key) { return value }
        return (try? decode(String.self, forKey: key)).flatMap(Int.init)
    }
}

private actor PlexRoutes {
    private var selected: [String: URL] = [:]
    private var pending: [String: Task<URL, Error>] = [:]

    func preferred(on server: PlexClient.Server) -> URL? {
        guard let url = selected[server.id], server.connections.contains(where: { $0.uri == url }) else { return nil }
        return url
    }

    func remember(_ route: URL, on server: PlexClient.Server) {
        selected[server.id] = route
    }

    func recover(on server: PlexClient.Server, failed: URL,
                 find: @escaping @Sendable () async throws -> URL) async throws -> URL {
        if let route = preferred(on: server), route != failed { return route }
        if let existing = pending[server.id] { return try await existing.value }
        let task = Task { try await find() }
        pending[server.id] = task
        defer { pending[server.id] = nil }
        let route = try await task.value
        remember(route, on: server)
        return route
    }
}

final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard MediaServerAPI.sameOrigin(response.url, request.url) else { return nil }
        return request
    }
}

enum PlexError: LocalizedError {
    case noSecureConnection, noMedia, noMetadata, expired, http(Int), keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .noSecureConnection: "Plex did not advertise a secure connection for this server."
        case .noMedia: "Plex did not provide a playable original file."
        case .noMetadata: "Plex did not return details for this title."
        case .expired: "This Plex code expired. Generate a new code and try again."
        case .http(401), .http(403): "Plex denied access. Relink your account and check your server permissions."
        case .http(let status): "Plex returned HTTP \(status)."
        #if targetEnvironment(macCatalyst)
        case .keychain(errSecMissingEntitlement): "This Mac build lacks Keychain access. Open a properly signed Rift build and link Plex again."
        #endif
        case .keychain(let status): "Rift could not update Keychain (\(status))."
        }
    }
}

enum PlexToken {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: MediaServerAccountStore.signInService,
        kSecAttrAccount as String: "plex-account-token"
    ]

    @MainActor
    static func load() -> String? {
        var result: CFTypeRef?
        let lookup = query.merging([kSecReturnData as String: true]) { _, new in new }
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        guard status != errSecItemNotFound, status != errSecInteractionNotAllowed else { return nil }
        guard status == errSecSuccess else {
            RiftDiagnostics.shared.recordKeychain(.readCredentials, reason: .keychainRead, status: status)
            return nil
        }
        guard let data = result as? Data, let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            RiftDiagnostics.shared.record(.readCredentials, reason: .invalidStoredValue)
            return nil
        }
        return token
    }

    @MainActor
    static func store(_ token: String) throws {
        let value = [kSecValueData as String: Data(token.utf8)]
        let updated = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else {
            RiftDiagnostics.shared.recordKeychain(.saveCredentials, reason: .keychainWrite, status: updated)
            throw PlexError.keychain(updated)
        }
        let item = query.merging(value) { _, new in new }
        let inserted = SecItemAdd(item as CFDictionary, nil)
        guard inserted == errSecSuccess else {
            RiftDiagnostics.shared.recordKeychain(.saveCredentials, reason: .keychainWrite, status: inserted)
            throw PlexError.keychain(inserted)
        }
    }

    @MainActor
    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            RiftDiagnostics.shared.recordKeychain(.removeCredentials, reason: .keychainRemove, status: status)
            throw PlexError.keychain(status)
        }
    }
}
