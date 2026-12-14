import SwiftUI

struct MediaServerActivity: Sendable {
    enum Operation: String, Codable, Sendable {
        case pair = "Link account"
        case discover = "Find servers"
        case connect = "Check server connection"
        case signIn = "Sign in"
        case libraryList = "Load libraries"
        case browse = "Browse library"
        case recentlyAdded = "Load recently added"
        case details = "Load title details"
        case artwork = "Load artwork"
        case watchHistory = "Load watch history"
        case syncWatchHistory = "Sync watch history"
        case findTrailer = "Find trailer"
        case themeMusic = "Load title theme music"
        case refreshThemeMovie = "Refresh movie theme"
        case preparePlayback = "Prepare playback"
        case play = "Play stream"
        case playbackProgress = "Send playback progress"
        case stopStream = "Stop server conversion"
        case signOut = "Sign out"
    }

    let operation: Operation
    let title: String?
    let ignoresNotFound: Bool

    init(_ operation: Operation, title: String? = nil, ignoresNotFound: Bool = false) {
        self.operation = operation
        self.title = title
        self.ignoresNotFound = ignoresNotFound
    }

    func fetch(_ request: URLRequest, using session: MediaServerSession, provider: MediaProvider, serverName: String?,
               maximumBytes: Int? = nil, invalidResponse: @autoclosure () -> Error,
               httpError: (Int) -> Error) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, maximumBytes: maximumBytes)
        } catch {
            if !Task.isCancelled, (error as? URLError)?.code != .cancelled, !(error is CancellationError) {
                let failure = (error as? URLError).map { MediaServerFailure.network($0.code.rawValue) } ?? .requestFailed
                await MediaServerDiagnostics.shared.record(provider: provider, serverName: serverName,
                                                           url: request.url, activity: self, failure: failure)
            }
            throw error
        }
        guard let response = response as? HTTPURLResponse else {
            await MediaServerDiagnostics.shared.record(provider: provider, serverName: serverName,
                                                       url: request.url, activity: self, failure: .invalidResponse)
            throw invalidResponse()
        }
        guard (200..<300).contains(response.statusCode) else {
            await MediaServerDiagnostics.shared.record(provider: provider, serverName: serverName,
                                                       url: request.url, activity: self, failure: .http(response.statusCode))
            throw httpError(response.statusCode)
        }
        return data
    }
}

enum MediaServerFailure: Codable, Equatable, Sendable {
    case http(Int)
    case network(Int)
    case invalidAddress, invalidResponse, unreadableResponse, requestFailed
    case noSecureConnection, noServers, noLibraries, missingDetails, noPlayableStream, playbackTimedOut, streamFailed

    case plexLinkExpired

    var explanation: DiagnosticExplanation {
        switch self {
        case .http(let status):
            switch status {
            case 401:
                return .init(2001, "Sign-in was rejected", "The server didn’t accept the credentials or the saved sign-in has expired.", "Check your login in the server’s web app, then sign in again in Rift.")
            case 403:
                return .init(2002, "The server denied access", "The server refused access to the requested library, title, or action.", "Ask the server owner to check what your account is allowed to access.")
            case 404:
                return .init(2003, "The server couldn’t find the request", "The title may have moved, or the server address may be missing part of its path.", "Check the full server address and try opening the item in the server’s web app.")
            case 408, 504:
                return .init(2004, "The server timed out", "The server or its proxy took too long to answer.", "Retry once, then check whether the item opens directly in the server’s web app.")
            case 429:
                return .init(2005, "The server is limiting requests", "The server received too many requests in a short time.", "Wait a moment before retrying.")
            case 500...599:
                return .init(2006, "The server couldn’t finish the request", "The server or the proxy in front of it reported an internal problem.", "Check whether the server’s web app works. If it also fails, ask the server owner to check the server logs.")
            default:
                return .init(2007, "The server declined the request", "The server returned an unexpected HTTP status. The activity shows what Rift requested.", "Check the server address and try the same activity in the server’s web app.")
            }
        case .network(let code):
            switch URLError.Code(rawValue: code) {
            case .timedOut:
                return .init(2008, "The connection timed out", "Rift didn’t receive a response in time.", "Check that the server is running and reachable from this device, then retry.")
            case .cannotFindHost, .dnsLookupFailed:
                return .init(2009, "The server name couldn’t be found", "The device couldn’t look up the server’s name on the network.", "Check the address for typos and try opening it in a browser on this network.")
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dataNotAllowed:
                return .init(2010, "The server connection was unavailable", "The device couldn’t reach the server or lost the connection.", "Check Wi-Fi and the server address. For a home server, check that the device is on the right network and that Rift has Local Network access if prompted.")
            case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed,
                 .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return .init(2011, "A secure connection couldn’t be established", "The device rejected the connection or couldn’t verify the server’s security certificate.", "Check the HTTPS address and ask the server owner to verify the certificate.")
            default:
                return .init(2012, "The network request failed", "The device couldn’t send the request or read the response.", "Check connectivity and try the server address in a browser on the same network.")
            }
        case .invalidAddress:
            return .init(2013, "Server address is invalid", "Rift couldn’t use the address entered for this server.", "Enter the full address used to open Jellyfin or Emby, including https:// or http:// and any port or path.")
        case .invalidResponse:
            return .init(2014, "The server sent an unexpected reply", "Rift didn’t receive the type of response it expected from a media server.", "Confirm the address points to the correct media server and check for a proxy or sign-in page in front of it.")
        case .unreadableResponse:
            return .init(2015, "Rift couldn’t read the server’s reply", "The reply was in an unexpected format. It may be a web page or come from a different service.", "Check the address, including any path, and confirm it opens the intended Jellyfin, Emby, or Plex service.")
        case .requestFailed:
            return .init(2016, "The server request failed", "Rift couldn’t complete the activity shown in this entry.", "Retry the activity and check if it also fails in the server’s web app.")
        case .noSecureConnection:
            return .init(2017, "Plex offered no usable secure connection", "Rift couldn’t connect to the server over HTTPS using the addresses Plex provided.", "Check that the Plex server is online and accessible to your account over a secure connection.")
        case .noServers:
            return .init(2018, "No Plex servers were found", "This Plex account had no accessible media servers.", "Check that you linked the right account, the server is online, and any library share was accepted.")
        case .noLibraries:
            return .init(2019, "No movie or TV libraries were available", "The server didn’t return any supported libraries for this account.", "Check that your account can browse at least one movie or TV library in the server’s web app, then retry the scan.")
        case .missingDetails:
            return .init(2020, "The title has no details", "The server returned no information for the requested title.", "Check that the title still opens in the server’s web app, then refresh the library in Rift.")
        case .noPlayableStream:
            return .init(2021, "No compatible stream was available", "The server didn’t provide a stream Rift could play.", "Try another copy or playback quality. Ask the server owner to check conversion permissions and settings if needed.")
        case .playbackTimedOut:
            return .init(2022, "Playback timed out", "The stream didn’t deliver enough video in time to start or continue playback.", "Retry on a stable connection or choose a lower quality or another server.")
        case .streamFailed:
            return .init(2023, "The stream stopped playing", "Rift couldn’t continue reading the video stream.", "Check if the same title plays from the server’s web app or try another server.")
        case .plexLinkExpired:
            return .init(2024, "Plex link code expired", "Plex didn’t approve this device before the link code expired.", "Choose Generate a New Code in Rift and approve the new code at plex.tv/link.")
        }
    }

    var technicalCode: String? {
        switch self {
        case .http(let status): "HTTP \(status)"
        case .network(let code): "Network code \(code)"
        default: nil
        }
    }
}

struct MediaServerErrorEntry: Identifiable, Codable {
    let id: UUID
    var date: Date
    let provider: MediaProvider?
    let serverName: String?
    let address: String?
    let operation: MediaServerActivity.Operation
    let title: String?
    let failure: MediaServerFailure
    var count: Int = 1

    func matches(_ other: Self) -> Bool {
        provider == other.provider && serverName == other.serverName && address == other.address &&
            operation == other.operation && title == other.title && failure == other.failure
    }
}

@MainActor
@Observable
final class MediaServerDiagnostics {
    static let shared = MediaServerDiagnostics(fileURL: URL.cachesDirectory.appendingPathComponent("RiftMediaServerErrors.json"))

    private(set) var entries: [MediaServerErrorEntry] = []
    private let fileURL: URL
    private let capacity = 100

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([MediaServerErrorEntry].self, from: data) {
            entries = Array(saved.prefix(capacity))
        }
    }

    func record(provider: MediaProvider?, serverName: String? = nil, url: URL? = nil,
                activity: MediaServerActivity, failure: MediaServerFailure) {
        guard !Task.isCancelled, !(activity.ignoresNotFound && failure == .http(404)) else { return }
        let now = Date.now
        var entry = MediaServerErrorEntry(id: UUID(), date: now, provider: provider, serverName: Self.label(serverName),
                                          address: Self.address(url), operation: activity.operation,
                                          title: Self.label(activity.title), failure: failure)
        if let index = entries.firstIndex(where: {
            let age = now.timeIntervalSince($0.date)
            return age >= 0 && age <= 60 && entry.matches($0)
        }) {
            entry = entries.remove(at: index)
            entry.date = now
            entry.count += 1
        }
        entries.insert(entry, at: 0)
        if entries.count > capacity { entries.removeLast(entries.count - capacity) }
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: fileURL, options: .atomic) }
    }

    func clear() throws {
        do { try FileManager.default.removeItem(at: fileURL) }
        catch CocoaError.fileNoSuchFile { }
        entries = []
    }

    private static func address(_ url: URL?) -> String? {
        guard let url, var address = URLComponents(url: url, resolvingAgainstBaseURL: true),
              address.host != nil, let scheme = address.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        // Keep the usable connection address without credentials, paths, query parameters, or fragments.
        address.user = nil
        address.password = nil
        address.path = ""
        address.query = nil
        address.fragment = nil
        return address.string
    }

    private static func label(_ text: String?) -> String? {
        guard let text else { return nil }
        let compact = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return compact.isEmpty ? nil : String(compact.prefix(240))
    }
}

struct MediaServerErrorsScreen: View {
    @Environment(\.riftTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var diagnostics = MediaServerDiagnostics.shared
    @State private var showClear = false
    @State private var clearFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Media Server Errors").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Clear", role: .destructive) { showClear = true }
                    .disabled(diagnostics.entries.isEmpty)
                Button("Done") { dismiss() }
            }
            Text("These errors are stored on this device for troubleshooting. They may include server addresses, library names, and media titles. Rift support reports exclude this log.")
                .foregroundStyle(theme.secondary)
            if diagnostics.entries.isEmpty {
                ContentUnavailableView("No Media Server Errors", systemImage: "server.rack")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(diagnostics.entries) { entry in
                            VStack(alignment: .leading, spacing: 5) {
                                DiagnosticExplanationView(explanation: entry.failure.explanation)
                                Label(entry.operation.rawValue, systemImage: "server.rack").font(.subheadline)
                                let server = [entry.provider?.rawValue, entry.serverName ?? entry.address].compactMap { $0 }
                                if !server.isEmpty { Text(server.joined(separator: " · ")).font(.subheadline) }
                                if let address = entry.address, entry.serverName != nil {
                                    Text(verbatim: address).font(.subheadline)
                                }
                                if let title = entry.title { Text(verbatim: title).font(.subheadline) }
                                if let technicalCode = entry.failure.technicalCode {
                                    Text(technicalCode).font(.caption.monospaced()).foregroundStyle(theme.secondary)
                                }
                                HStack {
                                    Text(entry.date, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                                    if entry.count > 1 { Text("· \(entry.count) occurrences") }
                                }
                                .font(.caption)
                                .foregroundStyle(theme.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(theme.surface, in: .rect(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.background.ignoresSafeArea())
        .confirmationDialog("Clear media server errors?", isPresented: $showClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                do { try diagnostics.clear() }
                catch { clearFailed = true }
            }
        }
        .alert("Couldn’t clear media server errors", isPresented: $clearFailed) {
            Button("OK", role: .cancel) { }
        }
    }
}
