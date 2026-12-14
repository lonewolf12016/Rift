import Foundation

struct JellyfinClient: Sendable {
    let deviceID: String
    static let userAgent = "Rift/0.1.0"
    private let session = MediaServerSession()
    private let playbackReportingSession = MediaServerSession.playbackReporting()

    func cancelRequests() {
        session.cancel()
        playbackReportingSession.cancel()
    }

    typealias Account = MediaServerAPI.Account
    typealias Item = MediaServerAPI.Item
    typealias ItemPage = MediaServerAPI.ItemPage
    private typealias Playback = MediaServerAPI.Playback

    struct Library: Sendable {
        let account: Account
        let item: Item
        var id: String { "jellyfin/\(account.serverID)/\(account.userID)/\(item.id)" }
    }

    static func baseURL(_ input: String) throws -> URL {
        guard let url = MediaServerAPI.baseURL(input) else { throw JellyfinError.invalidURL }
        return url
    }

    func connect(server: String, username: String, password: String) async throws -> Account {
        let base: URL
        do {
            base = try Self.baseURL(server)
        } catch {
            await MediaServerDiagnostics.shared.record(provider: .jellyfin, activity: .init(.connect),
                                                       failure: .invalidAddress)
            throw error
        }
        if DemoServer.isReserved(base) {
            return try DemoServer.connect(base: base, username: username, password: password)
        }
        let info: ServerInfo = try await json(base, path: "System/Info/Public", activity: .init(.connect))
        let login: Login = try await json(base, path: "Users/AuthenticateByName", method: "POST",
                                         body: ["Username": username, "Pw": password], activity: .init(.signIn))
        guard !login.accessToken.isEmpty, !login.user.id.isEmpty else {
            await MediaServerDiagnostics.shared.record(provider: .jellyfin, serverName: info.name, url: base,
                                                       activity: .init(.signIn), failure: .invalidResponse)
            throw JellyfinError.invalidResponse
        }
        return Account(base: base, token: login.accessToken, userID: login.user.id,
                       serverID: info.id, serverName: info.name)
    }

    func libraries(_ account: Account) async throws -> [Library] {
        let result: ItemPage = try await json(account.base, path: "UserViews", account: account,
                                             query: ["userId": account.userID], activity: .init(.libraryList))
        return result.items.filter { $0.collectionType == "movies" || $0.collectionType == "tvshows" }
            .map { Library(account: account, item: $0) }
    }

    func collectionPage(_ account: Account, parentID: String? = nil, offset: Int, limit: Int) async throws -> ItemPage {
        var query = MediaServerAPI.collectionQuery(parentID: parentID, offset: offset, limit: limit)
        query["userId"] = account.userID
        return try await json(account.base, path: "Items", account: account, query: query, activity: .init(.browse))
    }

    func ancestors(of item: Item, account: Account) async throws -> [MediaServerAPI.ItemReference] {
        try await json(account.base, path: "Items/\(item.id)/Ancestors", account: account,
                       query: ["userId": account.userID], activity: .init(.browse, title: item.name))
    }

    func titles(in library: Library, parent: Item? = nil, offset: Int = 0, recent: Bool = false, pageSize: Int = 30,
                search: String? = nil, groupRecentSeries: Bool = false) async throws -> ItemPage {
        let account = library.account
        let isTV = library.item.collectionType == "tvshows"
        let kind = parent.map { $0.kind == "show" ? "Season" : "Episode" } ??
            (isTV ? (recent && !groupRecentSeries ? "Episode" : "Series") : "Movie")
        var query = [
            "userId": account.userID, "parentId": parent?.id ?? library.item.id, "includeItemTypes": kind,
            "recursive": parent == nil ? "true" : "false", "startIndex": String(offset), "limit": String(pageSize),
            "fields": "Overview,Genres,ProviderIds,DateCreated",
            "enableUserData": "true"
        ]
        if let search { query["searchTerm"] = search }
        if parent == nil {
            query["sortBy"] = recent ? "DateCreated" : "SortName"
            query["sortOrder"] = recent ? "Descending" : "Ascending"
        } else {
            query["sortBy"] = "IndexNumber"
            query["sortOrder"] = "Ascending"
        }
        return try await json(account.base, path: "Items", account: account,
                              query: query, activity: .init(.browse, title: parent?.name ?? library.item.name))
    }

    func recentTelevision(in library: Library) async throws -> [Item] {
        let account = library.account
        let query = ["userId": account.userID, "parentId": library.item.id, "limit": "16",
                     "fields": "Overview,Genres,ProviderIds,DateCreated", "groupItems": "true"]
        do {
            return try await json(account.base, path: "Items/Latest", account: account, query: query,
                                  activity: .init(.browse, title: library.item.name, ignoresNotFound: true))
        } catch JellyfinError.http(404) {
            return try await json(account.base, path: "Users/\(account.userID)/Items/Latest", account: account,
                                  query: query, activity: .init(.browse, title: library.item.name))
        }
    }

    func details(_ item: Item, account: Account) async throws -> Item {
        try await details(id: item.id, title: item.name, account: account)
    }

    func details(id: String, title: String? = nil, account: Account) async throws -> Item {
        do {
            return try await json(account.base, path: "Items/\(id)", account: account,
                                  query: ["userId": account.userID], activity: .init(.details, title: title, ignoresNotFound: true))
        } catch JellyfinError.http(404) {
            return try await json(account.base, path: "Users/\(account.userID)/Items/\(id)", account: account,
                                  activity: .init(.details, title: title))
        }
    }

    #if targetEnvironment(macCatalyst)
    func themeMoviePage(in library: Library, offset: Int, path: String? = nil) async throws -> MovieThemePage {
        let account = library.account
        var query = [
            "UserId": account.userID, "ParentId": library.item.id, "IncludeItemTypes": "Movie",
            "Recursive": "true", "Fields": "Path,MediaSources", "StartIndex": String(offset), "Limit": "200",
            "SortBy": "SortName"
        ]
        query["Path"] = path
        return try await json(account.base, path: "Items", account: account, query: query,
                              activity: .init(.browse, title: library.item.name))
    }

    func refreshThemeMovie(id: String, account: Account) async throws {
        guard MediaServerAPI.ThemeSongs.isValidID(id) else { throw URLError(.badURL) }
        _ = try await data(account.base, path: "Items/\(id)/Refresh", account: account, method: "POST",
                           query: ["MetadataRefreshMode": "Default", "ImageRefreshMode": "None",
                                   "ReplaceAllMetadata": "false", "ReplaceAllImages": "false"],
                           activity: .init(.refreshThemeMovie))
    }
    #endif

    func themeMusic(id: String, account: Account) async throws -> Data? {
        guard MediaServerAPI.ThemeSongs.isValidID(id) else { return nil }
        let activity = MediaServerActivity(.themeMusic, ignoresNotFound: true)
        let songs: MediaServerAPI.ThemeSongs = try await json(
            account.base, path: "Items/\(id)/ThemeSongs", account: account,
            query: ["UserId": account.userID, "InheritFromParent": "false"], activity: activity
        )
        guard let track = songs.items.first(where: { MediaServerAPI.ThemeSongs.isValidID($0.id) }) else { return nil }
        return try await data(account.base, path: "Audio/\(track.id)/stream", account: account,
                              query: ["Static": "true"], accept: "audio/*", timeout: 6, activity: activity,
                              maximumBytes: MediaServerAPI.themeAudioLimit)
    }

    func watchPage(in library: Library, resumable: Bool, offset: Int, limit: Int) async throws -> ItemPage {
        let account = library.account
        let query = MediaServerAPI.watchQuery(parentID: library.item.id, isTV: library.item.collectionType == "tvshows",
                                              resumable: resumable, offset: offset, limit: limit)
        return try await json(account.base, path: "Items", account: account,
                              query: query.merging(["userId": account.userID]) { value, _ in value }, activity: .init(.watchHistory, title: library.item.name))
    }

    func syncWatchState(_ state: WatchState, for item: Item, account: Account) async throws {
        let body = MediaServerAPI.watchPayload(state, userData: [:], playCount: item.userData?.playCount)
        do {
            _ = try await data(account.base, path: "UserItems/\(item.id)/UserData", account: account, method: "POST",
                               query: ["userId": account.userID], body: body, activity: .init(.syncWatchHistory, title: item.name, ignoresNotFound: true))
        } catch JellyfinError.http(404) {
            let path = "Users/\(account.userID)/Items/\(item.id)"
            let details = try await data(account.base, path: path, account: account,
                                         activity: .init(.syncWatchHistory, title: item.name))
            guard let payload = try JSONSerialization.jsonObject(with: details) as? [String: Any],
                  let userData = payload["UserData"] as? [String: Any] else { throw JellyfinError.invalidResponse }
            let legacy = MediaServerAPI.watchPayload(state, userData: userData, playCount: userData["PlayCount"] as? Int)
            _ = try await data(account.base, path: "\(path)/UserData", account: account, method: "POST",
                               body: legacy, activity: .init(.syncWatchHistory, title: item.name))
        }
    }

    func artwork(_ id: String, account: Account, kind: MediaArtworkKind) async throws -> Data {
        try await data(account.base, path: "Items/\(id)/Images/\(kind.imagePath)", account: account,
                       query: ["maxWidth": String(kind.width), "maxHeight": String(kind.height), "quality": "85"],
                       accept: "image/*", activity: .init(.artwork, ignoresNotFound: true))
    }

    func localTrailers(for item: Item, account: Account) async throws -> [Item] {
        do {
            return try await json(account.base, path: "Items/\(item.id)/LocalTrailers", account: account,
                                  query: ["userId": account.userID], activity: .init(.findTrailer, title: item.name, ignoresNotFound: true))
        } catch JellyfinError.http(404) {
            do {
                return try await json(account.base, path: "Users/\(account.userID)/Items/\(item.id)/LocalTrailers",
                                      account: account, activity: .init(.findTrailer, title: item.name, ignoresNotFound: true))
            } catch JellyfinError.http(404) { return [] }
        }
    }

    func playback(_ item: Item, account: Account,
                  preferences: PlaybackPreferences = .init()) async throws -> Clip {
        if DemoServer.isReserved(account.base) {
            return try DemoServer.playback(item, provider: .jellyfin, account: account)
        }
        let originalOnly = preferences.quality == .original
        let activity = MediaServerActivity(.preparePlayback, title: item.name)
        let path = "Items/\(item.id)/PlaybackInfo"
        let query = ["userId": account.userID, "isPlayback": "true"]
        var initial = preferences
        if initial.allowsOriginal { initial.subtitles = .off }
        let options = MediaServerAPI.playbackOptions(initial, original: initial.allowsOriginal)
        let plan: Playback = try await json(account.base, path: path, account: account, method: "POST",
                                            query: query, body: options, activity: activity)
        guard let source = plan.sources.first(where: { $0.direct == true }) ?? plan.sources.first else {
            if originalOnly { throw OriginalPlaybackError.unavailable }
            await MediaServerDiagnostics.shared.record(provider: .jellyfin, serverName: account.serverName, url: account.base,
                                                       activity: activity, failure: .noPlayableStream)
            throw JellyfinError.noPlayableStream
        }
        let tracks = source.playbackTracks.map { track in
            guard track.kind == .subtitles, track.isExternal, LocalSubtitle.Format(track.codec) == .srt else { return track }
            var track = track
            track.externalSubtitleURL = endpoint(account.base,
                "Videos/\(item.id)/\(source.id)/Subtitles/\(track.id)/Stream.srt", query: ["api_key": account.token])
            return track
        }
        var resolved = preferences.resolvingTracks(in: tracks)
        var originalPlan = source.direct == true ? plan : nil
        if originalPlan == nil,
           let nativeTracks = resolved.nativeTracks(in: tracks, fileDefaultAudio: source.fileDefaultAudio),
           nativeTracks.audio != nil || tracks.contains(where: { $0.kind == .subtitles }) {
            var original = resolved
            original.subtitles = .off
            original.audio = nativeTracks.audio?.id
            var originalOptions = MediaServerAPI.playbackOptions(original, original: true)
            originalOptions["MediaSourceId"] = source.id
            let candidate: Playback? = try? await json(account.base, path: path, account: account, method: "POST",
                                                        query: query, body: originalOptions, activity: activity)
            try Task.checkCancellation()
            if candidate?.sources.contains(where: { $0.id == source.id && $0.direct == true }) == true {
                originalPlan = candidate
            }
        }
        var conversion = plan
        if !originalOnly,
           (resolved.requiresConversion && (resolved != initial || initial.allowsOriginal)) ||
            (source.transcodeURL == nil && originalPlan != nil && source.transcoding != false) {
            var streamOptions = MediaServerAPI.playbackOptions(resolved, forceConversion: true)
            streamOptions["MediaSourceId"] = source.id
            do {
                let candidate: Playback = try await json(account.base, path: path, account: account, method: "POST",
                                                          query: query, body: streamOptions, activity: activity)
                if resolved.requiresConversion && !candidate.sources.contains(where: {
                    $0.id == source.id && $0.transcodeURL != nil
                }) { throw JellyfinError.noPlayableStream }
                conversion = candidate
            } catch {
                try Task.checkCancellation()
                if resolved.requiresConversion &&
                    LocalMKVPlayback.plan(container: source.container, video: source.videoCodec,
                                          tracks: tracks, preferences: resolved) == nil &&
                    (originalPlan == nil || resolved.nativeTracks(in: tracks, fileDefaultAudio: source.fileDefaultAudio) == nil ||
                     LocalSubtitle.selected(in: tracks, preferences: resolved)?.requiresRemux == true) {
                    var automatic = preferences
                    automatic.audioPreset = .automatic
                    automatic.languages = nil
                    let fallback = automatic.resolvingAudio(in: tracks)
                    guard fallback.audio == preferences.audio,
                          fallback.convertsAudio == preferences.convertsAudio else { throw error }
                    resolved = preferences
                    if preferences.subtitles == .automatic && preferences.languages != nil {
                        resolved.subtitles = .off
                    }
                }
            }
        }
        let post: @Sendable (String, [String: Any]) async throws -> Void = { path, body in
            _ = try await data(account.base, path: path, account: account, method: "POST",
                               body: body, timeout: 5, activity: .init(.playbackProgress, title: item.name))
        }
        var streams: [Clip.Stream] = []
        let localSubtitle = LocalSubtitle.selected(in: tracks, preferences: resolved)
        if localSubtitle?.requiresRemux != true, let originalPlan,
           let nativeTracks = resolved.nativeTracks(in: tracks, fileDefaultAudio: source.fileDefaultAudio) {
            var directQuery = [
                "static": "true", "mediaSourceId": source.id, "api_key": account.token
            ]
            directQuery["playSessionId"] = originalPlan.playSessionID
            let original = endpoint(account.base, "Videos/\(item.id)/stream", query: directQuery)
            let report = MediaServerAPI.playbackReporter(itemID: item.id, mediaSourceID: source.id,
                sessionID: originalPlan.playSessionID, playMethod: "DirectPlay", post: post)
            streams.append(Clip.Stream(url: original, mode: .original, route: "Jellyfin", report: report,
                                       nativeTracks: nativeTracks.needsSelection ? nativeTracks : nil,
                                       localSubtitle: localSubtitle))
        }
        if let localPlan = LocalMKVPlayback.plan(container: source.container, video: source.videoCodec,
                                                  tracks: tracks, preferences: resolved),
           streams.isEmpty || localPlan.decoder == .trueHD {
            var directQuery = ["static": "true", "mediaSourceId": source.id, "api_key": account.token]
            directQuery["playSessionId"] = plan.playSessionID
            let original = endpoint(account.base, "Videos/\(item.id)/stream", query: directQuery)
            let report = MediaServerAPI.playbackReporter(itemID: item.id, mediaSourceID: source.id,
                sessionID: plan.playSessionID, playMethod: "DirectPlay", post: post)
            streams.insert(Clip.Stream(url: original, mode: .localRemux, route: "Jellyfin",
                                       report: report, localPlan: localPlan, localSubtitle: localSubtitle), at: 0)
        }
        var serverRoutes: [(url: String, sessionID: String?)] = []
        if streams.isEmpty && resolved.allowsVideoCopy && source.isHEVC {
            var options = MediaServerAPI.playbackOptions(resolved, forceConversion: true, fragmentedMP4: true)
            options["MediaSourceId"] = source.id
            let candidate: Playback? = try? await json(account.base, path: path, account: account, method: "POST",
                                                        query: query, body: options, activity: activity)
            try Task.checkCancellation()
            if let candidate, let route = candidate.fragmentedMP4URL(for: source.id) {
                serverRoutes.append((route, candidate.playSessionID))
            }
        }
        if !originalOnly,
           let route = conversion.sources.first(where: { $0.id == source.id && $0.transcodeURL != nil })?.transcodeURL,
           !serverRoutes.contains(where: { $0.url == route }) {
            serverRoutes.append((route, conversion.playSessionID))
        }
        for route in serverRoutes {
            guard let url = MediaServerAPI.streamURL(route.url, account: account) else { continue }
            let playSession = MediaServerAPI.playSessionID(in: url) ?? route.sessionID
            let report = MediaServerAPI.playbackReporter(itemID: item.id, mediaSourceID: source.id,
                sessionID: playSession, playMethod: "Transcode", post: post)
            streams.append(Clip.Stream(url: MediaServerAPI.conversionURL(url, preferences: resolved),
                                       mode: .server, route: "Jellyfin", report: report) {
                guard let playSession else { return }
                _ = try? await data(account.base, path: "Videos/ActiveEncodings", account: account, method: "DELETE",
                                    query: ["deviceId": deviceID, "playSessionId": playSession], activity: .init(.stopStream, title: item.name, ignoresNotFound: true))
            })
        }
        guard !streams.isEmpty else {
            if originalOnly { throw OriginalPlaybackError.unavailable }
            await MediaServerDiagnostics.shared.record(provider: .jellyfin, serverName: account.serverName, url: account.base,
                                                       activity: activity, failure: .noPlayableStream)
            throw JellyfinError.noPlayableStream
        }
        let codec = source.streams?.first(where: { $0.type == "Video" })?.codec
        return Clip(title: item.seriesName.map { "\($0) · \(item.name)" } ?? item.name,
                    source: "Jellyfin · \(account.serverName)", streams: streams, codec: codec?.uppercased(),
                    resumeAt: Double(item.userData?.playbackPositionTicks ?? 0) / 10_000_000,
                    serverTracks: tracks, selectedServerAudio: resolved.audio,
                    selectedServerSubtitles: resolved.subtitles,
                    playbackLogSource: .init(provider: .jellyfin, container: source.container, video: source.videoCodec,
                        width: source.video?.width, height: source.video?.height, defaultAudio: source.fileDefaultAudio,
                        eligibility: LocalMKVPlayback.eligibility(container: source.container, video: source.videoCodec,
                                                                  tracks: tracks, preferences: resolved)))
    }

    func logout(_ account: Account) async throws {
        _ = try await data(account.base, path: "Sessions/Logout", account: account, method: "POST", activity: .init(.signOut))
    }

    private func endpoint(_ base: URL, _ path: String, query: [String: String]) -> URL {
        var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query.sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.url!
    }

    private func json<T: Decodable>(_ base: URL, path: String, account: Account? = nil, method: String = "GET",
                                    query: [String: String] = [:], body: [String: Any]? = nil,
                                    activity: MediaServerActivity) async throws -> T {
        let bytes = try await data(base, path: path, account: account, method: method, query: query, body: body, activity: activity)
        do {
            return try JSONDecoder().decode(T.self, from: bytes)
        } catch {
            await MediaServerDiagnostics.shared.record(provider: .jellyfin, serverName: account?.serverName,
                                                       url: base, activity: activity, failure: .unreadableResponse)
            throw JellyfinError.invalidResponse
        }
    }

    private func data(_ base: URL, path: String, account: Account?, method: String = "GET", query: [String: String] = [:],
                      body: [String: Any]? = nil, accept: String = "application/json",
                      timeout: TimeInterval = 15, activity: MediaServerActivity, maximumBytes: Int? = nil) async throws -> Data {
        var request = URLRequest(url: endpoint(base, path, query: query), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let authorization = "MediaBrowser Client=\"Rift\", Device=\"Rift\", DeviceId=\"\(deviceID)\", Version=\"0.1.0\""
        request.setValue(authorization + (account.map { ", Token=\"\($0.token)\"" } ?? ""), forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            } catch {
                await RiftDiagnostics.shared.record(.encodeMediaRequest, reason: .encodingFailed)
                throw error
            }
        }
        if DemoServer.isReserved(base) {
            return try await DemoServer.shared.response(provider: .jellyfin, account: account, path: path,
                                                        method: method, query: query, body: request.httpBody)
        }
        let connection = activity.operation == .playbackProgress ? playbackReportingSession : session
        return try await activity.fetch(request, using: connection, provider: .jellyfin,
                                        serverName: account?.serverName, maximumBytes: maximumBytes,
                                        invalidResponse: JellyfinError.invalidResponse,
                                        httpError: JellyfinError.http)
    }

    private struct ServerInfo: Decodable { let id: String; let name: String
        enum CodingKeys: String, CodingKey { case id = "Id", name = "ServerName" }
    }
    private struct Login: Decodable { let accessToken: String; let user: User
        enum CodingKeys: String, CodingKey { case accessToken = "AccessToken", user = "User" }
        struct User: Decodable { let id: String
            enum CodingKeys: String, CodingKey { case id = "Id" }
        }
    }

}

enum JellyfinError: LocalizedError {
    case invalidURL, invalidResponse, noPlayableStream, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Enter the Jellyfin server’s HTTP or HTTPS address."
        case .invalidResponse: "The server did not return a readable Jellyfin response."
        case .noPlayableStream: "Jellyfin did not offer a stream this device can play."
        case .http(401), .http(403): "Jellyfin denied access. Check your sign-in and server permissions."
        case .http(let code): "Jellyfin returned HTTP \(code)."
        }
    }
}

