import CryptoKit
import Foundation

final class DiscMetadataManifest: NSObject, XMLParserDelegate {
    private var path: [String] = []
    private var name = ""
    private(set) var thumbnail: String?
    var title: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func parse(_ data: Data) -> DiscMetadataManifest? {
        let manifest = DiscMetadataManifest()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = manifest
        return parser.parse() ? manifest : nil
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        if path.last == "description", elementName == "thumbnail", thumbnail == nil {
            thumbnail = attributeDict["href"]
        }
        path.append(elementName)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if path.suffix(2).elementsEqual(["title", "name"]) { name.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = path.popLast()
    }
}

struct DiscSearchHint {
    let title: String
    let year: String?

    init(_ name: String, fallbackYear: String? = nil) {
        let spaced = name.replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
        let yearPattern = #"\b(?:18|19|20)\d{2}\b"#
        let regex = try? NSRegularExpression(pattern: yearPattern)
        let yearRange = regex?.matches(in: spaced, range: NSRange(spaced.startIndex..., in: spaced))
            .last.flatMap { Range($0.range, in: spaced) }
        if let yearRange {
            let leading = spaced[..<yearRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "([{-")))
            if !leading.isEmpty {
                title = leading
                year = String(spaced[yearRange])
                return
            }
        }
        title = spaced.trimmingCharacters(in: .whitespacesAndNewlines)
        year = fallbackYear
    }

    static func matchKey(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }
}

struct DiscOnlineDetails: Codable, Sendable {
    let title: String
    let date: String?
    let overview: String?
    let genres: [String]
    let cast: [String]
    let poster: URL?
    let backdrop: URL?

    var year: String? { date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil } }
}

struct DiscSavedDetails: Codable {
    var online: DiscOnlineDetails?
    var partNames: [Int32: String] = [:]

    private static func pathKey(_ url: URL) -> String {
        "riftDiscPath." + fingerprint([url.absoluteString])
    }

    static func fingerprint(_ parts: [String]) -> String {
        let data = Data(parts.joined(separator: "\u{0}").utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func key(for url: URL, discID: String?) -> String {
        if let discID { return "riftDiscDetails." + discID }
        let path = pathKey(url)
        return UserDefaults.standard.string(forKey: path + ".disc") ?? path
    }

    static func bind(_ url: URL, to discID: String?) {
        let alias = pathKey(url) + ".disc"
        UserDefaults.standard.set(discID.map { "riftDiscDetails." + $0 }, forKey: alias)
    }

    static func load(for url: URL, discID: String? = nil) -> Self {
        guard let data = UserDefaults.standard.data(forKey: key(for: url, discID: discID)),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    static func update(for url: URL, discID: String?, change: (inout Self) -> Void) {
        var value = load(for: url, discID: discID)
        change(&value)
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key(for: url, discID: discID))
        }
    }
}

enum TMDBAPIError: LocalizedError {
    case unauthorized, notFound, unavailable

    var errorDescription: String? {
        switch self {
        case .unauthorized: "TMDB couldn’t verify the API read access token."
        case .notFound: "TMDB couldn’t find this title."
        case .unavailable: "Couldn’t load information from TMDB. Try again."
        }
    }
}

struct TMDBAPI {
    static let session = URLSession(configuration: .ephemeral, delegate: SameOriginRedirects(), delegateQueue: nil)
    let token: String
    var transport = TMDBAPI.session

    func get<Value: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> Value {
        var address = URLComponents()
        address.scheme = "https"
        address.host = "api.themoviedb.org"
        address.path = path
        address.queryItems = query
        guard let url = address.url else { throw TMDBAPIError.unavailable }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TMDBAPIError.unavailable }
        if http.statusCode == 401 || http.statusCode == 403 { throw TMDBAPIError.unauthorized }
        if http.statusCode == 404 { throw TMDBAPIError.notFound }
        guard http.statusCode == 200 else { throw TMDBAPIError.unavailable }
        return try JSONDecoder().decode(Value.self, from: data)
    }

    static func image(_ path: String?, size: String) -> URL? {
        guard let path, path.range(of: #"\A/[A-Za-z0-9_-]+\.(jpg|png|webp)\z"#, options: .regularExpression) != nil else {
            return nil
        }
        return URL(string: "https://image.tmdb.org/t/p/\(size)\(path)")
    }
}

struct TMDBArtworkLookup {
    enum Kind: String { case movie, tv }
    let kind: Kind
    let tmdbID: String?
    let imdbID: String?
    let tvdbID: String?

    init?(sources: [MediaTitle]) {
        guard let item = sources.first?.item else { return nil }
        switch item.type {
        case "movie": kind = .movie
        case "show": kind = .tv
        default: return nil
        }
        let identifiers = sources.filter { !$0.library.isDemo && $0.item.type == item.type }
            .map { LinkedLibraryMatcher.externalIDs(for: $0.item) }
        func uniqueID(_ namespace: String, pattern: String) -> String? {
            let matches = Set(identifiers.flatMap { $0[namespace] ?? [] })
            guard matches.count == 1, let id = matches.first,
                  id.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return id
        }
        tmdbID = uniqueID("tmdb", pattern: #"\A[1-9][0-9]*\z"#)
        imdbID = uniqueID("imdb", pattern: #"\Att[0-9]+\z"#)
        tvdbID = kind == .tv ? uniqueID("tvdb", pattern: #"\A[1-9][0-9]*\z"#) : nil
        guard tmdbID != nil || imdbID != nil || tvdbID != nil else { return nil }
    }

    var cacheKey: String { [kind.rawValue, tmdbID ?? "", imdbID ?? "", tvdbID ?? ""].joined(separator: "/") }

    func imageURL(using api: TMDBAPI, backdrop: Bool, large: Bool) async throws -> URL? {
        let size = backdrop ? (large ? "w1280" : "w780") : "w500"
        func image(_ match: Artwork) -> URL? { TMDBAPI.image(backdrop ? match.backdropPath : match.posterPath, size: size) }
        if let tmdbID {
            do {
                let match: Artwork = try await api.get("/3/\(kind.rawValue)/\(tmdbID)", query: [])
                return image(match)
            } catch TMDBAPIError.notFound { }
        }
        for (id, namespace) in [(imdbID, "imdb_id"), (tvdbID, "tvdb_id")] {
            guard let id else { continue }
            do {
                let matches: Matches = try await api.get("/3/find/\(id)", query: [.init(name: "external_source", value: namespace)])
                let titles = kind == .movie ? matches.movieResults : matches.tvResults
                if titles.count == 1, let match = titles.first { return image(match) }
            } catch TMDBAPIError.notFound { }
        }
        return nil
    }

    private struct Artwork: Decodable {
        let posterPath: String?
        let backdropPath: String?
        enum CodingKeys: String, CodingKey { case posterPath = "poster_path", backdropPath = "backdrop_path" }
    }

    private struct Matches: Decodable {
        let movieResults: [Artwork]
        let tvResults: [Artwork]
        enum CodingKeys: String, CodingKey { case movieResults = "movie_results", tvResults = "tv_results" }
    }
}

struct DiscMetadataClient {
    struct Match: Identifiable {
        let id: String
        let record: Record
        let kind: String
        var title: String { record.title ?? record.name ?? "" }
        var year: String? { record.date.flatMap { $0.count >= 4 ? String($0.prefix(4)) : nil } }
        var poster: URL? { TMDBAPI.image(record.posterPath, size: "w185") }
    }

    struct Record: Decodable {
        struct Named: Decodable { let name: String }
        struct Credits: Decodable { let cast: [Named] }
        let id: Int
        let mediaType: String?
        let title: String?
        let name: String?
        let originalTitle: String?
        let originalName: String?
        let releaseDate: String?
        let firstAirDate: String?
        let overview: String?
        let posterPath: String?
        let backdropPath: String?
        let genres: [Named]?
        let credits: Credits?

        var date: String? { releaseDate ?? firstAirDate }

        enum CodingKeys: String, CodingKey {
            case id, title, name, overview, genres, credits
            case mediaType = "media_type", originalTitle = "original_title", originalName = "original_name"
            case releaseDate = "release_date", firstAirDate = "first_air_date"
            case posterPath = "poster_path", backdropPath = "backdrop_path"
        }
    }

    private struct Results: Decodable {
        let results: [Record]
        let totalPages: Int
        enum CodingKeys: String, CodingKey { case results; case totalPages = "total_pages" }

        var matches: [Match] {
            results.compactMap { record in
                guard let kind = record.mediaType, ["movie", "tv"].contains(kind), record.id > 0,
                      let title = record.title ?? record.name, !title.isEmpty else { return nil }
                return Match(id: "\(kind)/\(record.id)", record: record, kind: kind)
            }
        }
    }

    let api: TMDBAPI

    func matches(for title: String) async throws -> [Match] {
        try await search(title).matches
    }

    func automaticMatch(for hint: DiscSearchHint) async throws -> Match? {
        let response = try await search(hint.title)
        let key = DiscSearchHint.matchKey(hint.title)
        let exact = response.matches.filter { match in
            let names = [match.title, match.record.originalTitle, match.record.originalName].compactMap { $0 }
            return names.contains { DiscSearchHint.matchKey($0) == key } && (hint.year == nil || match.year == hint.year)
        }
        return response.totalPages <= 1 && exact.count == 1 ? exact.first : nil
    }

    func details(for match: Match) async throws -> DiscOnlineDetails {
        let record: Record = try await api.get("/3/\(match.id)", query: [.init(name: "append_to_response", value: "credits")])
        return DiscOnlineDetails(title: record.title ?? record.name ?? match.title, date: record.date,
                                 overview: record.overview, genres: record.genres?.map(\.name) ?? [],
                                 cast: record.credits.map { $0.cast.prefix(8).map(\.name) } ?? [],
                                 poster: TMDBAPI.image(record.posterPath, size: "w500"),
                                 backdrop: TMDBAPI.image(record.backdropPath, size: "w1280"))
    }

    private func search(_ title: String) async throws -> Results {
        let language = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        return try await api.get("/3/search/multi", query: [.init(name: "query", value: title),
                                                           .init(name: "language", value: language)])
    }

}
