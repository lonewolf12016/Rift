#if os(iOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import WebKit

struct OnlineTrailer: Identifiable {
    let id = UUID()
    let title: String
    let videoIDs: [String]
}

enum OnlineTrailerError: LocalizedError {
    case unauthorized, notFound, unavailable

    var errorDescription: String? {
        switch self {
        case .unauthorized: "TMDB couldn’t verify your token. Check it in Settings → Artwork."
        case .notFound: "No trailer is available for this title."
        case .unavailable: "Couldn’t load an online trailer. Try again."
        }
    }
}

struct TMDBTrailerClient {
    private let api: TMDBAPI

    init(token: String, session: URLSession? = nil) {
        api = TMDBAPI(token: token, transport: session ?? TMDBAPI.session)
    }

    func trailer(for entry: LibraryEntry, locale: Locale = .current) async throws -> OnlineTrailer? {
        let item = entry.title.item
        guard item.type == "movie" || item.type == "show" else { return nil }
        let kind = item.type == "movie" ? "movie" : "tv"
        let language = locale.language.languageCode?.identifier ?? "en"
        let region = locale.region?.identifier
        let localeCode = region.map { "\(language)-\($0)" } ?? language
        let identifiers = entry.sources.map { LinkedLibraryMatcher.externalIDs(for: $0.item) }
        let id: Int
        if let tmdb = identifiers.lazy.compactMap({ $0["tmdb"] }).first(where: { $0.count == 1 })?.first,
           let match = Int(tmdb), match > 0 {
            id = match
        } else if let match = try await findExternalMatch(identifiers, kind: kind) {
            id = match
        } else if let year = item.year,
                  let match = try await search(title: item.title, year: year, kind: kind, language: localeCode) {
            id = match
        } else {
            return nil
        }

        let languages = language == "en" ? ["en"] : [language, "en"]
        let path = "/3/\(kind)/\(id)/videos"
        var query: [URLQueryItem] = [.init(name: "language", value: localeCode)]
        if kind == "tv" { query.append(.init(name: "include_video_language", value: languages.joined(separator: ","))) }
        let primary: Videos = try await get(path, query: query)
        var candidates = primary.results.filter(\.isYouTubeTrailer)
        if localeCode != "en-US", !candidates.contains(where: { $0.language == "en" }) {
            do {
                let fallback: Videos = try await get(path, query: [.init(name: "language", value: "en-US")])
                candidates += fallback.results.filter(\.isYouTubeTrailer)
            } catch {
                try Task.checkCancellation()
                if candidates.isEmpty { throw error }
            }
        }
        guard !candidates.isEmpty else { return nil }
        let ranked = candidates.sorted {
            if $0.official != $1.official { return $0.official }
            let left = languages.firstIndex(of: $0.language ?? "") ?? languages.count
            let right = languages.firstIndex(of: $1.language ?? "") ?? languages.count
            if left != right { return left < right }
            return ($0.publishedAt ?? "") > ($1.publishedAt ?? "")
        }
        var seen = Set<String>()
        return OnlineTrailer(title: entry.title.displayName, videoIDs: ranked.map(\.key).filter { seen.insert($0).inserted })
    }

    private func findExternalMatch(_ identifiers: [[String: Set<String>]], kind: String) async throws -> Int? {
        let namespaces = kind == "tv" ? ["imdb", "tvdb"] : ["imdb"]
        for namespace in namespaces {
            guard let id = identifiers.lazy.compactMap({ $0[namespace] }).first(where: { $0.count == 1 })?.first,
                  id.range(of: namespace == "imdb" ? #"\Att[0-9]+\z"# : #"\A[0-9]+\z"#,
                           options: .regularExpression) != nil else { continue }
            do {
                let result: ExternalMatches = try await get("/3/find/\(id)", query: [
                    .init(name: "external_source", value: "\(namespace)_id")
                ])
                let matches = kind == "movie" ? result.movies : result.shows
                if matches.count == 1 { return matches[0].id }
            } catch OnlineTrailerError.notFound {
                continue
            }
        }
        return nil
    }

    private func search(title: String, year: Int, kind: String, language: String) async throws -> Int? {
        let response: TitleMatches = try await get("/3/search/\(kind)", query: [
            .init(name: "query", value: title),
            .init(name: kind == "movie" ? "year" : "first_air_date_year", value: String(year)),
            .init(name: "language", value: language)
        ])
        let matches = response.results.filter { match in
            match.year == year && match.names.contains {
                $0.compare(title, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
            }
        }
        return matches.count == 1 ? matches[0].id : nil
    }

    private func get<Value: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> Value {
        do { return try await api.get(path, query: query) }
        catch TMDBAPIError.unauthorized { throw OnlineTrailerError.unauthorized }
        catch TMDBAPIError.notFound { throw OnlineTrailerError.notFound }
        catch TMDBAPIError.unavailable { throw OnlineTrailerError.unavailable }
    }

    private struct ExternalMatches: Decodable {
        struct Match: Decodable { let id: Int }
        let movies: [Match]
        let shows: [Match]
        enum CodingKeys: String, CodingKey { case movies = "movie_results", shows = "tv_results" }
    }

    private struct TitleMatches: Decodable {
        struct Match: Decodable {
            let id: Int
            let title: String?
            let name: String?
            let originalTitle: String?
            let originalName: String?
            let releaseDate: String?
            let firstAirDate: String?
            var names: [String] { [title, name, originalTitle, originalName].compactMap { $0 } }
            var year: Int? { (releaseDate ?? firstAirDate).flatMap { Int($0.prefix(4)) } }
            enum CodingKeys: String, CodingKey {
                case id, title, name
                case originalTitle = "original_title", originalName = "original_name"
                case releaseDate = "release_date", firstAirDate = "first_air_date"
            }
        }
        let results: [Match]
    }

    private struct Videos: Decodable {
        struct Video: Decodable {
            let key: String
            let site: String
            let type: String
            let official: Bool
            let language: String?
            let publishedAt: String?
            var isYouTubeTrailer: Bool {
                site == "YouTube" && type == "Trailer" &&
                    key.range(of: #"\A[a-zA-Z0-9_-]{11}\z"#, options: .regularExpression) != nil
            }
            enum CodingKeys: String, CodingKey {
                case key, site, type, official, language = "iso_639_1", publishedAt = "published_at"
            }
        }
        let results: [Video]
    }
}

struct OnlineTrailerScreen: View {
    let trailer: OnlineTrailer
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var failed = false

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                if failed {
                    ContentUnavailableView("This Trailer Can’t Be Played", systemImage: "film",
                                           description: Text("YouTube couldn’t play the available trailers for this title."))
                } else {
                    let width = min(geometry.size.width, max(200, geometry.size.height) * 16 / 9)
                    YouTubeTrailerPlayer(videoID: trailer.videoIDs[index]) {
                        if index + 1 < trailer.videoIDs.count { index += 1 }
                        else { failed = true }
                    }
                    .id(index)
                    .frame(width: width, height: max(200, width * 9 / 16))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("rift-online-trailer-player")
                }
            }
            .navigationTitle(trailer.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .accessibilityIdentifier("rift-online-trailer")
    }
}

private struct YouTubeTrailerPlayer: UIViewRepresentable {
    let videoID: String
    let failed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(failed: failed) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(context.coordinator, name: "trailerFailure")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.scrollView.isScrollEnabled = false
        let appID = (Bundle.main.bundleIdentifier ?? "lonewolf.rift").lowercased()
        let origin = "https://\(appID)"
        webView.loadHTMLString("""
        <!doctype html>
        <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>html,body,#player{margin:0;width:100%;height:100%;background:#000}</style></head>
        <body><div id="player"></div>
        <script>
        function reportFailure() { window.webkit.messageHandlers.trailerFailure.postMessage(true); }
        function onYouTubeIframeAPIReady() {
          new YT.Player('player', {
            width: '100%', height: '100%', videoId: '\(videoID)',
            playerVars: {playsinline: 1, autoplay: 1, origin: '\(origin)'},
            events: {onError: reportFailure}
          });
        }
        </script>
        <script src="https://www.youtube.com/iframe_api" onerror="reportFailure()"></script>
        </body></html>
        """, baseURL: URL(string: origin))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.failed = failed
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "trailerFailure")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        var failed: () -> Void
        private var reportedFailure = false

        init(failed: @escaping () -> Void) { self.failed = failed }

        private func reportFailure() {
            guard !reportedFailure else { return }
            reportedFailure = true
            failed()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.frameInfo.isMainFrame { reportFailure() }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            reportFailure()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { reportFailure() }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url, url.scheme == "https" { UIApplication.shared.open(url) }
            return nil
        }
    }
}
#endif
