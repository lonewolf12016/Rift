import Foundation

/// A bundled catalog that answers the same requests as the two media clients.
actor DemoServer {
    static let shared = DemoServer()
    static let address = "http://rift-demo.invalid"
    static let credential = "demo"
    private static let serverID = "rift-bundled-demo"
    private static let token = "rift-bundled-demo-token"
    private static let watchKey = "riftDemoWatchState"
    private static let movies = "rift-demo-movies"
    private static let shows = "rift-demo-shows"
    private static let collection = "rift-demo-collection"
    private static let signalRun = "rift-demo-signal-run"

    private struct Sample {
        let id: String
        let name: String
        let kind: String
        let summary: String
        let art: String
        var library: String? = nil
        var parent: String? = nil
        var number: Int? = nil
        var media: String? = nil
        var provider: MediaProvider? = nil
        var series: SeriesReference? = nil
        var year = 2026
        var genre = "Animation"
        var added = "2026-01-01T00:00:00Z"
        var duration: Int? = nil
        var members: [String] = []
    }

    private struct SeriesReference {
        let id: String
        let name: String
        let season: Int
    }

    private struct FictionalCatalog: Decodable {
        struct Title: Decodable {
            let slug: String
            let title: String
            let year: Int
            let genre: String
            let summary: String
            let seasons: [[String]]?

            var id: String { "rift-demo-\(slug)" }
        }

        let movies: [Title]
        let series: [Title]
    }

    private static let series = Sample(id: "rift-demo-field-notes", name: "Rift Field Notes", kind: "Series",
                                       summary: "A short guide to watching across your libraries.", art: "field-notes", library: shows)
    private static let fieldNotes = SeriesReference(id: series.id, name: series.name, season: 1)
    private static let season = Sample(id: "rift-demo-season-one", name: "Season 1", kind: "Season",
                                       summary: "Explore playback and Continue Watching.", art: "field-notes",
                                       library: shows, parent: series.id, number: 1, series: fieldNotes)
    private static let trailer = Sample(id: "rift-demo-trailer", name: "The Signal Run Trailer", kind: "Trailer",
                                        summary: "A preview of the built-in Rift demo.", art: "signal-run", media: "trailer")

    private static let legacySamples = [
        Sample(id: signalRun, name: "The Signal Run", kind: "Movie",
               summary: "An engineer follows a faint signal through a sleeping city as its rooftop relays go quiet one by one.", art: "signal-run",
               library: movies, media: "signal-run"),
        Sample(id: "rift-demo-blue-hour", name: "Blue Hour Relay", kind: "Movie",
               summary: "A cyclist has one twilight crossing to carry a replacement radio to a lookout on the other side of the bay.", art: "blue-hour",
               library: movies, media: "blue-hour", provider: .jellyfin),
        Sample(id: "rift-demo-night-transit", name: "Night Transit", kind: "Movie",
               summary: "On the last train home, a conductor finds a handwritten route that includes a station the city closed decades ago.", art: "night-transit",
               library: movies, media: "night-transit", provider: .emby),
        series, season,
        Sample(id: "rift-demo-playback", name: "The Playback Controls", kind: "Episode",
               summary: "Try pausing, seeking, and opening the player’s details.", art: "field-notes",
               library: shows, parent: season.id, number: 1, media: "playback", series: fieldNotes),
        Sample(id: "rift-demo-resume", name: "Pick It Up Later", kind: "Episode",
               summary: "Leave a video in progress and return to it from Continue Watching on Home.", art: "field-notes",
               library: shows, parent: season.id, number: 2, media: "resume", series: fieldNotes),
        Sample(id: collection, name: "Rift Demo Shorts", kind: "BoxSet",
               summary: "Original animated shorts made for the Rift demo.", art: "signal-run",
               members: [signalRun, "rift-demo-blue-hour", "rift-demo-night-transit"]),
        trailer
    ]

    private static let fiction: [Sample] = {
        guard let url = resource("Catalog", extension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(FictionalCatalog.self, from: data) else { return [] }

        let films = catalog.movies.enumerated().map { index, title in
            Sample(id: title.id, name: title.title, kind: "Movie", summary: title.summary, art: title.slug,
                   library: movies, media: title.slug, year: title.year, genre: title.genre,
                   added: addedDate(for: index), duration: 12)
        }
        let programmes = catalog.series.enumerated().flatMap { index, title -> [Sample] in
            let added = addedDate(for: index)
            let show = Sample(id: title.id, name: title.title, kind: "Series", summary: title.summary,
                              art: title.slug, library: shows, year: title.year, genre: title.genre, added: added)
            return [show] + (title.seasons ?? []).enumerated().flatMap { seasonIndex, titles -> [Sample] in
                let number = seasonIndex + 1
                let seasonID = "\(title.id)-s\(number)"
                let reference = SeriesReference(id: title.id, name: title.title, season: number)
                let season = Sample(id: seasonID, name: "Season \(number)", kind: "Season",
                                    summary: title.summary, art: title.slug, library: shows, parent: title.id,
                                    number: number, series: reference, year: title.year + seasonIndex,
                                    genre: title.genre, added: added)
                return [season] + titles.enumerated().map { episodeIndex, name in
                    let episode = episodeIndex + 1
                    return Sample(id: "\(seasonID)-e\(episode)", name: name, kind: "Episode", summary: "",
                                  art: title.slug, library: shows, parent: seasonID, number: episode,
                                  media: title.slug, series: reference, year: season.year, genre: title.genre,
                                  added: added, duration: 12)
                }
            }
        }
        let collections = [
            Sample(id: "rift-demo-edge-of-the-map", name: "Edge of the Map", kind: "BoxSet",
                   summary: "Remote outposts, difficult crossings and stories found at the edge of familiar ground.",
                   art: "last-latitude", added: addedDate(for: 0),
                   members: ["last-latitude", "bronze-below", "light-at-oul", "crosswind-mile"].map { "rift-demo-\($0)" }),
            Sample(id: "rift-demo-after-hours", name: "After Hours", kind: "BoxSet",
                   summary: "Night shifts, last trains and people with one more job to finish.",
                   art: "one-more-bridge", added: addedDate(for: 1),
                   members: ["rift-demo-night-transit", "rift-demo-after-last-service", "rift-demo-one-more-bridge", signalRun])
        ]
        return films + programmes + collections
    }()

    private static let samples = legacySamples + fiction
    private static let samplesByID = Dictionary(uniqueKeysWithValues: samples.map { ($0.id, $0) })

    private static func addedDate(for index: Int) -> String {
        String(format: "2026-02-%02dT12:00:00Z", 24 - index)
    }

    private var watch = UserDefaults.standard.dictionary(forKey: watchKey) as? [String: [String: [String: Any]]] ?? [:]

    static func isReserved(_ url: URL) -> Bool { url.host?.lowercased() == "rift-demo.invalid" }

    static func hasTrailer(for id: String) -> Bool { id == signalRun }

    struct PreviewTitle: Identifiable {
        let id: String
        let title: String
    }

    static var previewTitles: [PreviewTitle] {
        [signalRun, "rift-demo-last-latitude", "rift-demo-early-loaf", "rift-demo-morrow-quay"]
            .compactMap { samplesByID[$0] }
            .map { PreviewTitle(id: $0.id, title: $0.name) }
    }

    static func artworkURL(for id: String, backdrop: Bool) -> URL? {
        guard let sample = samplesByID[id] else { return nil }
        let name = sample.art + (backdrop ? "-backdrop" : "-poster")
        return resource(name + "-v2", extension: "jpg") ?? resource(name, extension: "jpg")
    }

    static func connect(base: URL, username: String, password: String) throws -> MediaServerAPI.Account {
        guard base.absoluteString.lowercased() == address else { throw Failure.address }
        guard username == credential, password == credential else { throw Failure.signIn }
        return MediaServerAPI.Account(base: base, token: token, userID: credential, serverID: serverID,
                                      serverName: "Rift Demo")
    }

    static func playback(_ item: MediaServerAPI.Item, provider: MediaProvider, account: MediaServerAPI.Account) throws -> Clip {
        try authenticate(account)
        guard let media = sample(id: item.id, for: provider)?.media,
              let url = resource(media, extension: "mp4") else { throw Failure.missingMedia }
        return Clip(title: item.seriesName.map { "\($0) · \(item.name)" } ?? item.name,
                    source: "\(provider.rawValue) · Rift Demo", streams: [.init(url: url, mode: .original)],
                    codec: "H264", resumeAt: Double(item.userData?.playbackPositionTicks ?? 0) / 10_000_000)
    }

    func response(provider: MediaProvider, account: MediaServerAPI.Account?, path: String, method: String,
                  query: [String: String], body: Data?) throws -> Data {
        try Task.checkCancellation()
        try Self.authenticate(account)
        var route = Array(path.split(separator: "/").map(String.init))
        if route.count >= 3 && route[0] == "Users" && route[1] == Self.credential {
            route.removeFirst(2)
        }
        if route == ["Sessions", "Logout"] && method == "POST" { return Data() }
        if (route == ["UserViews"] || route == ["Views"]) && method == "GET" {
            let views = [
                ["Id": Self.movies, "Name": "Rift Demo Movies", "CollectionType": "movies"],
                ["Id": Self.shows, "Name": provider == .jellyfin ? "Rift Demo Series" : "Rift Demo Shows",
                 "CollectionType": "tvshows"]
            ]
            return try json(["Items": views, "TotalRecordCount": views.count])
        }
        guard let first = route.first, first == "Items" || first == "UserItems" else { throw Failure.missingMedia }
        if route.count == 1 && method == "GET" { return try page(provider: provider, query: query) }
        if route == ["Items", "Latest"] && method == "GET" {
            let recent = Self.availableSamples(for: provider)
                .filter { $0.kind == "Series" && $0.library == query["parentId"] }
                .sorted { $0.added > $1.added }
            let limit = max(Int(query["limit"] ?? "") ?? 16, 0)
            return try json(recent.prefix(limit).map { item($0, provider: provider) })
        }
        guard let id = route.dropFirst().first,
              let sample = Self.sample(id: id, for: provider) else {
            throw Failure.missingMedia
        }
        switch (method, Array(route.dropFirst(2))) {
        case ("GET", []):
            return try json(item(sample, provider: provider))
        case ("GET", ["LocalTrailers"]):
            return try json(Self.hasTrailer(for: sample.id) ? [item(Self.trailer, provider: provider)] : [])
        case ("GET", ["Ancestors"]):
            return try json(sample.library.map { [["Id": $0]] } ?? [])
        case ("POST", ["UserData"]):
            if let body, let values = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
                watch[provider.rawValue, default: [:]][sample.id] = values
                UserDefaults.standard.set(watch, forKey: Self.watchKey)
            }
            return Data()
        default:
            guard method == "GET", route.count >= 4, route[2] == "Images",
                  let url = Self.artworkURL(for: sample.id, backdrop: route[3] == "Backdrop") else {
                throw Failure.missingMedia
            }
            return try Data(contentsOf: url)
        }
    }

    private func page(provider: MediaProvider, query: [String: String]) throws -> Data {
        let kinds = Set((query["includeItemTypes"] ?? "").split(separator: ",").map(String.init))
        let matches = Self.availableSamples(for: provider).filter { sample in
            guard kinds.contains(sample.kind) else { return false }
            if let parent = query["parentId"] {
                let matchesParent = sample.parent == parent || (query["recursive"] == "true" && sample.library == parent)
                    || Self.samplesByID[parent]?.members.contains(sample.id) == true
                guard matchesParent else { return false }
            }
            if let term = query["searchTerm"], !term.isEmpty, !sample.name.localizedStandardContains(term) { return false }
            let progress = userData(for: sample, provider: provider)
            switch query["filters"] {
            case "IsResumable": return (progress["PlaybackPositionTicks"] as? Int64 ?? 0) > 0
            case "IsPlayed": return progress["Played"] as? Bool == true
            default: return true
            }
        }
        let sorted: [Sample]
        switch query["sortBy"] {
        case "SortName": sorted = matches.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case "IndexNumber": sorted = matches.sorted { ($0.number ?? 0) < ($1.number ?? 0) }
        case "DateCreated": sorted = matches.sorted { $0.added > $1.added }
        case "DatePlayed":
            sorted = matches.sorted {
                let first = userData(for: $0, provider: provider)["LastPlayedDate"] as? String ?? ""
                let second = userData(for: $1, provider: provider)["LastPlayedDate"] as? String ?? ""
                return first > second
            }
        default: sorted = matches
        }
        let offset = max(Int(query["startIndex"] ?? "") ?? 0, 0)
        let limit = max(Int(query["limit"] ?? "") ?? 30, 0)
        let items = sorted.dropFirst(offset).prefix(limit).map { item($0, provider: provider) }
        return try json(["Items": items, "TotalRecordCount": matches.count])
    }

    private func item(_ sample: Sample, provider: MediaProvider) -> [String: Any] {
        var result: [String: Any] = [
            "Id": sample.id, "Name": sample.name, "Type": sample.kind, "Overview": sample.summary,
            "ProductionYear": sample.year, "Genres": [sample.genre], "DateCreated": sample.added,
            "UserData": userData(for: sample, provider: provider)
        ]
        if let number = sample.number { result["IndexNumber"] = number }
        if let series = sample.series {
            result["SeriesName"] = series.name
            result["SeriesId"] = series.id
            if sample.kind == "Episode" { result["ParentIndexNumber"] = series.season }
        }
        if sample.media != nil {
            result["RunTimeTicks"] = (sample.duration ?? (sample.kind == "Trailer" ? 10 : 24)) * 10_000_000
        }
        return result
    }

    private func userData(for sample: Sample, provider: MediaProvider) -> [String: Any] {
        if let saved = watch[provider.rawValue]?[sample.id] { return saved }
        if sample.id == Self.signalRun {
            return ["PlaybackPositionTicks": Int64(80_000_000), "LastPlayedDate": "2026-03-04T12:00:00Z", "Played": false]
        }
        if ["rift-demo-last-latitude", "rift-demo-morrow-quay-s1-e1", "rift-demo-early-loaf"].contains(sample.id) {
            return ["PlaybackPositionTicks": Int64(40_000_000), "LastPlayedDate": sample.added, "Played": false]
        }
        return ["Played": false, "PlaybackPositionTicks": Int64(0)]
    }

    private func json(_ payload: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: payload)
    }

    private static func authenticate(_ account: MediaServerAPI.Account?) throws {
        guard account?.token == token, account?.userID == credential, account?.serverID == serverID else {
            throw Failure.signIn
        }
    }

    private static func availableSamples(for provider: MediaProvider) -> [Sample] {
        samples.filter { $0.provider == nil || $0.provider == provider }
    }

    private static func sample(id: String, for provider: MediaProvider) -> Sample? {
        guard let sample = samplesByID[id], sample.provider == nil || sample.provider == provider else { return nil }
        return sample
    }

    private static func resource(_ name: String, extension suffix: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: suffix, subdirectory: "DemoMedia")
    }

    private enum Failure: LocalizedError {
        case address, signIn, missingMedia

        var errorDescription: String? {
            switch self {
            case .address: "Use \(DemoServer.address) to connect to the built-in demo."
            case .signIn: "Enter demo for both the username and password."
            case .missingMedia: "This demo item is unavailable."
            }
        }
    }
}
