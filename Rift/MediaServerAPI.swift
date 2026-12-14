import Foundation
import os
import Security

final class MediaServerSession: Sendable {
    private final class Connection: Sendable {
        let session: URLSession

        init(configuration: URLSessionConfiguration) {
            session = URLSession(configuration: configuration, delegate: SameOriginRedirects(), delegateQueue: nil)
        }

        deinit { session.invalidateAndCancel() }
    }

    private let connection: OSAllocatedUnfairLock<Connection?>

    init(configuration: URLSessionConfiguration = .ephemeral) {
        connection = OSAllocatedUnfairLock(initialState: Connection(configuration: configuration))
    }

    static func playbackReporting() -> MediaServerSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        configuration.urlCache = nil
        return MediaServerSession(configuration: configuration)
    }

    func cancel() {
        let active = connection.withLock { current in
            let active = current
            current = nil
            return active
        }
        active?.session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    func data(for request: URLRequest, maximumBytes: Int? = nil) async throws -> (Data, URLResponse) {
        let response = try await perform { session in
            guard let maximumBytes else { return try await session.data(for: request) }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                bytes.task.cancel()
                return (Data(), response)
            }
            guard response.expectedContentLength <= Int64(maximumBytes) else {
                bytes.task.cancel()
                throw URLError(.dataLengthExceedsMaximum)
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumBytes else {
                    bytes.task.cancel()
                    throw URLError(.dataLengthExceedsMaximum)
                }
                data.append(byte)
            }
            return (data, response)
        }
        try Task.checkCancellation()
        guard connection.withLock({ $0 != nil }) else { throw CancellationError() }
        return response
    }

    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        try await perform { try await $0.download(for: request) }
    }

    private func perform<Value>(_ request: (URLSession) async throws -> Value) async throws -> Value {
        guard let active = connection.withLock({ $0 }) else { throw CancellationError() }
        // Keep the session valid until a request that raced with cancellation has left Foundation.
        defer { withExtendedLifetime(active) {} }
        return try await request(active.session)
    }
}

enum MediaServerAPI {
    static let themeAudioLimit = 8 * 1024 * 1024

    struct ThemeSongs: Decodable {
        struct Track: Decodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id = "Id" }
        }

        let items: [Track]
        enum CodingKeys: String, CodingKey { case items = "Items" }

        static func isValidID(_ id: String) -> Bool {
            !id.isEmpty && id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
    }

    static func playSessionID(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first {
            $0.name.caseInsensitiveCompare("PlaySessionId") == .orderedSame
        }?.value
    }

    static func playbackReporter(itemID: String, mediaSourceID: String, sessionID: String?,
                                 playMethod: String,
                                 post: @escaping @Sendable (String, [String: Any]) async throws -> Void)
        -> PlaybackReport.Sender {
        { report in
            var body: [String: Any] = [
                "ItemId": itemID,
                "MediaSourceId": mediaSourceID,
                "PositionTicks": Int64((report.seconds * 10_000_000).rounded()),
                "CanSeek": report.duration != nil,
                "IsPaused": report.state == .paused || report.state == .buffering,
                "PlayMethod": playMethod,
                "PlaybackRate": report.rate
            ]
            body["PlaySessionId"] = sessionID
            let path: String
            switch report.event {
            case .start:
                path = "Sessions/Playing"
                body["QueueableMediaTypes"] = ["Video"]
            case .stop:
                path = "Sessions/Playing/Stopped"
            case .progress, .pause, .resume:
                path = "Sessions/Playing/Progress"
                switch report.event {
                case .pause: body["EventName"] = "Pause"
                case .resume: body["EventName"] = "Unpause"
                default: body["EventName"] = "TimeUpdate"
                }
            }
            try await post(path, body)
        }
    }

    struct Account: Codable, Equatable, Sendable {
        let base: URL
        let token: String
        let userID: String
        let serverID: String
        let serverName: String
    }

    struct Item: Codable, Sendable {
        let id: String
        let name: String
        let type: String?
        let collectionType: String?
        let overview: String?
        let productionYear: Int?
        let officialRating: String?
        let runTimeTicks: Int64?
        let indexNumber: Int?
        let parentIndexNumber: Int?
        let genres: [String]?
        let seriesName: String?
        let seriesID: String?
        let parentBackdropItemID: String?
        let userData: UserData?
        let providerIDs: [String: String]?
        let dateCreated: String?
        let remoteTrailers: [RemoteTrailer]?
        let mediaSources: [ItemMediaSource]?
        let mediaStreams: [Stream]?
        private let imageTags: [String: String]?

        var hasLogo: Bool { imageTags?["Logo"]?.isEmpty == false }

        var kind: String {
            type == "Series" ? "show" : (type?.lowercased() ?? "")
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(id, forKey: .id)
            try values.encode(name, forKey: .name)
            try values.encodeIfPresent(type, forKey: .type)
            try values.encodeIfPresent(collectionType, forKey: .collectionType)
            try values.encodeIfPresent(overview, forKey: .overview)
            try values.encodeIfPresent(productionYear, forKey: .productionYear)
            try values.encodeIfPresent(officialRating, forKey: .officialRating)
            try values.encodeIfPresent(runTimeTicks, forKey: .runTimeTicks)
            try values.encodeIfPresent(indexNumber, forKey: .indexNumber)
            try values.encodeIfPresent(parentIndexNumber, forKey: .parentIndexNumber)
            try values.encodeIfPresent(genres, forKey: .genres)
            try values.encodeIfPresent(seriesName, forKey: .seriesName)
            try values.encodeIfPresent(seriesID, forKey: .seriesID)
            try values.encodeIfPresent(parentBackdropItemID, forKey: .parentBackdropItemID)
            try values.encodeIfPresent(userData, forKey: .userData)
            try values.encodeIfPresent(providerIDs, forKey: .providerIDs)
            try values.encodeIfPresent(dateCreated, forKey: .dateCreated)
            try values.encodeIfPresent(imageTags, forKey: .imageTags)
        }

        enum CodingKeys: String, CodingKey {
            case id = "Id", name = "Name", type = "Type", collectionType = "CollectionType"
            case overview = "Overview", productionYear = "ProductionYear", officialRating = "OfficialRating"
            case runTimeTicks = "RunTimeTicks", indexNumber = "IndexNumber", parentIndexNumber = "ParentIndexNumber"
            case providerIDs = "ProviderIds", dateCreated = "DateCreated"
            case genres = "Genres", seriesName = "SeriesName", seriesID = "SeriesId", userData = "UserData"
            case parentBackdropItemID = "ParentBackdropItemId"
            case remoteTrailers = "RemoteTrailers"
            case mediaSources = "MediaSources", mediaStreams = "MediaStreams"
            case imageTags = "ImageTags"
        }
    }

    struct ItemMediaSource: Decodable, Sendable {
        let streams: [Stream]?
        let defaultAudio: Int?

        enum CodingKeys: String, CodingKey {
            case streams = "MediaStreams", defaultAudio = "DefaultAudioStreamIndex"
        }
    }

    struct RemoteTrailer: Decodable, Sendable {
        let url: String?
        enum CodingKeys: String, CodingKey { case url = "Url" }
    }

    static func remoteTrailerURL(_ value: String) -> URL? {
        guard let url = URL(string: value), url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil,
              ["mp4", "mov", "m4v", "m3u8"].contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    struct UserData: Codable, Sendable {
        let playbackPositionTicks: Int64?
        let played: Bool?
        let playCount: Int?
        let unplayedItemCount: Int?
        let lastPlayedDate: String?
        enum CodingKeys: String, CodingKey {
            case playbackPositionTicks = "PlaybackPositionTicks", played = "Played"
            case playCount = "PlayCount", unplayedItemCount = "UnplayedItemCount", lastPlayedDate = "LastPlayedDate"
        }
    }

    struct ItemPage: Decodable, Sendable {
        let items: [Item]
        let total: Int?
        enum CodingKeys: String, CodingKey { case items = "Items", total = "TotalRecordCount" }
    }

    struct ItemReference: Decodable {
        let id: String
        enum CodingKeys: String, CodingKey { case id = "Id" }
    }

    static func collectionQuery(parentID: String?, offset: Int, limit: Int) -> [String: String] {
        var query: [String: String] = [
            "includeItemTypes": parentID == nil ? "BoxSet" : "Movie,Series,Season,Episode",
            "recursive": parentID == nil ? "true" : "false",
            "startIndex": String(offset), "limit": String(limit),
            "fields": "Overview,Genres,ProviderIds,DateCreated", "enableUserData": "true"
        ]
        if let parentID { query["parentId"] = parentID }
        return query
    }

    static func watchQuery(parentID: String, isTV: Bool, resumable: Bool, offset: Int, limit: Int) -> [String: String] {
        ["parentId": parentID, "recursive": "true", "includeItemTypes": isTV ? "Episode" : "Movie",
         "filters": resumable ? "IsResumable" : "IsPlayed", "sortBy": "DatePlayed", "sortOrder": "Descending",
         "enableUserData": "true", "fields": "ProviderIds,Overview", "startIndex": String(offset), "limit": String(limit)]
    }

    static func watchPayload(_ state: WatchState, userData: [String: Any], playCount: Int?) -> [String: Any] {
        var data = userData
        data["PlaybackPositionTicks"] = Int64(state.position.seconds * 10_000_000)
        data["Played"] = state.played
        if state.isUnwatchedReset {
            data["PlayCount"] = 0
            data["LastPlayedDate"] = NSNull()
        } else {
            if state.played && (playCount ?? 0) < 1 { data["PlayCount"] = 1 }
            if state.date != .distantPast { data["LastPlayedDate"] = state.date.ISO8601Format() }
        }
        return data
    }

    static func baseURL(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else {
            return nil
        }
        var path = components.path
        while path.last == "/" { path.removeLast() }
        for suffix in ["/web/index.html", "/web"] where path.lowercased().hasSuffix(suffix) {
            path.removeLast(suffix.count)
            break
        }
        guard !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            return nil
        }
        components.scheme = scheme
        components.path = path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        return url
    }

    static func sameOrigin(_ first: URL?, _ second: URL?) -> Bool {
        guard let first, let second, let scheme = first.scheme?.lowercased(),
              scheme == second.scheme?.lowercased(), let host = first.host?.lowercased(),
              host == second.host?.lowercased() else { return false }
        let defaultPort = scheme == "http" ? 80 : 443
        return (first.port ?? defaultPort) == (second.port ?? defaultPort)
    }

    static func streamURL(_ supplied: String, account: Account, serverPrefix: String? = nil) -> URL? {
        guard let route = URLComponents(string: supplied), route.user == nil, route.password == nil else { return nil }
        var url: URLComponents
        if route.host != nil || route.scheme != nil {
            guard sameOrigin(route.url, account.base) else { return nil }
            url = route
        } else {
            url = URLComponents(url: account.base, resolvingAgainstBaseURL: false)!
            var path = "/" + route.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let alreadyPrefixed = !account.base.path.isEmpty && path.hasPrefix(account.base.path + "/")
            if !alreadyPrefixed, let serverPrefix, account.base.path.hasSuffix("/" + serverPrefix),
               path.hasPrefix("/" + serverPrefix + "/") {
                path.removeFirst(serverPrefix.count + 1)
            }
            url.path = alreadyPrefixed ? path : account.base.path + path
            url.queryItems = route.queryItems
        }
        guard url.path.hasPrefix(account.base.path + "/"),
              !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        url.queryItems = (url.queryItems ?? []).filter { $0.name.lowercased() != "api_key" }
            + [URLQueryItem(name: "api_key", value: account.token)]
        url.fragment = nil
        return url.url
    }

    static func appleVideoProfile(allowTrueHD: Bool, automatic: Bool, fragmentedMP4: Bool) -> [String: Any] {
        let directAudio = "aac,ac3,eac3,alac,mp3" + (allowTrueHD ? ",truehd" : "")
        let directVideo = NativeVideoPlayback.supportsAV1 ? "h264,hevc,av1" : "h264,hevc"
        return [
            "Name": "Rift AVPlayer", "SupportedMediaTypes": "Video",
            "MaxStreamingBitrate": automatic ? Int(Int32.max) : 20_000_000,
            "MaxStaticBitrate": Int(Int32.max),
            "DirectPlayProfiles": [["Type": "Video", "Container": "mp4,m4v,mov",
                                    "VideoCodec": directVideo, "AudioCodec": directAudio]],
            "TranscodingProfiles": [["Type": "Video", "Context": "Streaming", "Protocol": "hls",
                                     "Container": fragmentedMP4 ? "mp4" : "ts",
                                     "VideoCodec": fragmentedMP4 ? "hevc,h264" : "h264",
                                     "AudioCodec": automatic ? "aac,ac3,eac3" : "aac",
                                     "MaxAudioChannels": automatic ? "8" : "2", "MinSegments": 1]],
            "SubtitleProfiles": [["Format": "vtt", "Method": "Hls"]]
        ]
    }

    static func playbackOptions(_ preferences: PlaybackPreferences, original: Bool = false,
                                forceConversion: Bool = false, fragmentedMP4: Bool = false) -> [String: Any] {
        var profile = appleVideoProfile(allowTrueHD: preferences.allowsTrueHD,
                                       automatic: preferences.quality.limits == nil, fragmentedMP4: fragmentedMP4)
        var options: [String: Any] = [:]
        if preferences.quality == .original {
            options["EnableDirectStream"] = false
            options["EnableTranscoding"] = false
        } else if forceConversion || (!original && preferences.requiresConversion) {
            options["EnableDirectPlay"] = false
            options["EnableDirectStream"] = false
        }
        if original { options["MaxStreamingBitrate"] = Int(Int32.max) }
        if fragmentedMP4 { options["AllowVideoStreamCopy"] = true }
        if let limits = preferences.quality.limits {
            let bitrate = limits.kbps * 1_000
            profile["MaxStreamingBitrate"] = bitrate
            profile["CodecProfiles"] = [[
                "Type": "Video", "Codec": "h264", "Conditions": [
                    ["Condition": "LessThanEqual", "Property": "Width", "Value": String(limits.width), "IsRequired": false],
                    ["Condition": "LessThanEqual", "Property": "Height", "Value": String(limits.height), "IsRequired": false]
                ]
            ]]
            options["MaxStreamingBitrate"] = bitrate
            options["AllowVideoStreamCopy"] = false
        }
        options["AudioStreamIndex"] = preferences.audio
        if preferences.convertsAudio { options["AllowAudioStreamCopy"] = false }
        switch preferences.subtitles {
        case .automatic:
            if let languages = preferences.languages, languages.subtitles == nil {
                options["SubtitleStreamIndex"] = -1
            }
        case .off: options["SubtitleStreamIndex"] = -1
        case .track(let id):
            options["SubtitleStreamIndex"] = id
            options["AlwaysBurnInSubtitleWhenTranscoding"] = true
        }
        options["DeviceProfile"] = profile
        return options
    }

    static func conversionURL(_ url: URL, preferences: PlaybackPreferences) -> URL {
        guard preferences.requiresConversion || preferences.subtitles == .off,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var requested: [String: String] = [:]
        if let limits = preferences.quality.limits {
            let caps = ["MaxWidth": limits.width, "MaxHeight": limits.height, "VideoBitrate": limits.kbps * 1_000]
            for (name, maximum) in caps {
                let existing = components.queryItems?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
                requested[name] = String(min(maximum, existing.flatMap(Int.init) ?? maximum))
            }
            requested["AllowVideoStreamCopy"] = "false"
        }
        if let audio = preferences.audio { requested["AudioStreamIndex"] = String(audio) }
        if preferences.convertsAudio { requested["AllowAudioStreamCopy"] = "false" }
        switch preferences.subtitles {
        case .automatic: break
        case .off:
            requested["SubtitleStreamIndex"] = "-1"
            requested["AlwaysBurnInSubtitleWhenTranscoding"] = "false"
        case .track(let id):
            requested["SubtitleStreamIndex"] = String(id)
            requested["SubtitleMethod"] = "Encode"
        }
        var keys = Set(requested.keys.map { $0.lowercased() })
        if preferences.subtitles == .off { keys.insert("subtitlemethod") }
        components.queryItems = (components.queryItems ?? []).filter { !keys.contains($0.name.lowercased()) } +
            requested.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.url ?? url
    }

    struct Playback: Decodable {
        let sources: [Source]
        let playSessionID: String?
        enum CodingKeys: String, CodingKey { case sources = "MediaSources", playSessionID = "PlaySessionId" }

        func fragmentedMP4URL(for sourceID: String) -> String? {
            guard let route = sources.first(where: { $0.id == sourceID })?.transcodeURL,
                  let url = URLComponents(string: route),
                  url.path.lowercased().hasSuffix(".m3u8") else { return nil }
            let options = url.queryItems ?? []
            guard options.contains(where: {
                $0.name.lowercased() == "segmentcontainer" && $0.value?.lowercased() == "mp4"
            }), options.contains(where: {
                guard $0.name.lowercased() == "videocodec", let codecs = $0.value?.lowercased() else { return false }
                return codecs.split(separator: ",").contains { $0 == "hevc" || $0 == "h265" }
            }), !options.contains(where: {
                $0.name.lowercased() == "allowvideostreamcopy" && ["false", "0"].contains($0.value?.lowercased() ?? "")
            }) else { return nil }
            return route
        }
    }
    struct Source: Decodable {
        let id: String
        let direct: Bool?
        let container: String?
        let transcoding: Bool?
        let transcodeURL: String?
        let streams: [Stream]?
        let directURL: String?
        let defaultAudio: Int?
        let defaultSubtitle: Int?
        enum CodingKeys: String, CodingKey {
            case id = "Id", direct = "SupportsDirectPlay", transcoding = "SupportsTranscoding", container = "Container"
            case transcodeURL = "TranscodingUrl", streams = "MediaStreams", directURL = "DirectStreamUrl"
            case defaultAudio = "DefaultAudioStreamIndex", defaultSubtitle = "DefaultSubtitleStreamIndex"
        }

        var playbackTracks: [PlaybackTrack] {
            (streams ?? []).compactMap { stream in
                guard var track = stream.playbackTrack else { return nil }
                if let preferred = track.kind == .audio ? defaultAudio : defaultSubtitle, preferred >= 0 {
                    track.isDefault = track.id == preferred
                }
                return track
            }
        }

        var fileDefaultAudio: Int? {
            streams?.first { $0.type == "Audio" && $0.isDefault == true }?.index
        }

        var video: Stream? { streams?.first { $0.type == "Video" } }
        var videoCodec: String? { video?.codec }
        var isHEVC: Bool { ["hevc", "h265"].contains(videoCodec?.lowercased() ?? "") }
    }
    struct Stream: Decodable, Sendable {
        let type: String?
        let codec: String?
        let index: Int?
        let language: String?
        let title: String?
        let isDefault: Bool?
        let isForced: Bool?
        let channels: Int?
        let width: Int?
        let height: Int?
        let isExternal: Bool?
        let profile: String?
        let videoRange: String?
        let videoRangeType: String?
        let colorTransfer: String?
        let audioSpatialFormat: String?
        enum CodingKeys: String, CodingKey {
            case type = "Type", codec = "Codec", index = "Index", language = "Language", title = "DisplayTitle"
            case isDefault = "IsDefault"
            case isForced = "IsForced"
            case channels = "Channels"
            case width = "Width", height = "Height"
            case isExternal = "IsExternal"
            case profile = "Profile", videoRange = "VideoRange", videoRangeType = "VideoRangeType"
            case colorTransfer = "ColorTransfer", audioSpatialFormat = "AudioSpatialFormat"
        }

        var playbackTrack: PlaybackTrack? {
            guard let index, type == "Audio" || type == "Subtitle" else { return nil }
            let kind: PlaybackTrack.Kind = type == "Audio" ? .audio : .subtitles
            return PlaybackTrack(id: index, kind: kind,
                                 name: title ?? language ?? (kind == .audio ? "Audio \(index)" : "Subtitle \(index)"),
                                 isDefault: isDefault == true, codec: codec, language: language,
                                 isForced: isForced == true, channels: channels, isExternal: isExternal == true,
                                 streamIndex: index)
        }
    }
}

struct MediaServerAccountStore {
    static let jellyfin = Self(key: "jellyfin-account")
    static let emby = Self(key: "emby-account")
    static let personalFiles = Self(key: "personal-files-folder")
    static let trailerToken = Self(key: "tmdb-trailer-token")
    static let signInService = Bundle.main.bundleIdentifier ?? "com.riftplayer"
    private let key: String

    private var query: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Self.signInService,
        kSecAttrAccount as String: key
    ] }

    @MainActor
    func load() -> MediaServerAPI.Account? {
        loadValue(MediaServerAPI.Account.self)
    }

    @MainActor
    func creationDate() -> Date? {
        let lookup = query.merging([kSecReturnAttributes as String: true]) { _, new in new }
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any] else { return nil }
        return attributes[kSecAttrCreationDate as String] as? Date
    }

    @MainActor
    func loadValue<Value: Decodable>(_ type: Value.Type) -> Value? {
        let lookup = query.merging([kSecReturnData as String: true]) { _, new in new }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        guard status != errSecItemNotFound, status != errSecInteractionNotAllowed else { return nil }
        guard status == errSecSuccess else {
            RiftDiagnostics.shared.recordKeychain(.readCredentials, reason: .keychainRead, status: status)
            return nil
        }
        guard let data = result as? Data else {
            RiftDiagnostics.shared.record(.readCredentials, reason: .invalidStoredValue)
            return nil
        }
        return RiftDiagnostics.shared.decodeSaved(type, from: data, operation: .readCredentials)
    }

    @MainActor
    func store(_ account: MediaServerAPI.Account) throws {
        try storeValue(account)
    }

    @MainActor
    func storeValue<Value: Encodable>(_ value: Value) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(value)
        } catch {
            RiftDiagnostics.shared.record(.saveCredentials, reason: .encodingFailed)
            throw error
        }
        let value = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else {
            RiftDiagnostics.shared.recordKeychain(.saveCredentials, reason: .keychainWrite, status: status)
            throw StorageError(status)
        }
        let item = query.merging(value) { _, new in new }
        let inserted = SecItemAdd(item as CFDictionary, nil)
        guard inserted == errSecSuccess else {
            RiftDiagnostics.shared.recordKeychain(.saveCredentials, reason: .keychainWrite, status: inserted)
            throw StorageError(inserted)
        }
    }

    @MainActor
    func remove() throws {
        try Self.remove(matching: query)
    }

    @MainActor
    static func removeAllSignIns() throws {
        try remove(matching: [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: signInService
        ])
    }

    @MainActor
    private static func remove(matching query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            RiftDiagnostics.shared.recordKeychain(.removeCredentials, reason: .keychainRemove, status: status)
            throw StorageError(status)
        }
    }

    private struct StorageError: LocalizedError {
        let status: OSStatus
        init(_ status: OSStatus) { self.status = status }
        var errorDescription: String? { "Rift could not update server credentials (\(status))." }
    }
}
