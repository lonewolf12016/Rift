import AVFoundation
import SwiftUI

struct OfflineDownload: Codable, Identifiable, Sendable {
    enum Status: String, Codable { case queued, downloading, ready, failed }

    struct Episode: Codable, Sendable {
        let number: EpisodeNumber
        let series: [WatchBookmark.Source]
        let wasWatched: Bool
    }

    let id: UUID
    let title: String
    let series: String?
    let isEpisode: Bool
    let summary: String?
    let subtitle: String
    let duration: Double?
    var contentRating: String? = nil
    let sources: [WatchBookmark.Source]
    let created: Date
    var status: Status = .queued
    var failure: String?
    var location: String?
    var isHLS = false
    var bytes: Int64?
    var originalPosition: WatchPosition?
    var episode: Episode?
    var sharedPlexServerIDs: Set<String>?
    var fraction: Double? = nil

    var name: String { series.map { "\($0) · \(title)" } ?? title }

    enum CodingKeys: String, CodingKey {
        case id, title, series, isEpisode, summary, subtitle, duration, sources, created
        case status, failure, location, isHLS, bytes, originalPosition, episode, sharedPlexServerIDs
    }
}

enum OfflineDownloadError: LocalizedError {
    case unsupported, invalidVideo, response(Int), missing, interrupted

    var errorDescription: String? {
        switch self {
        case .unsupported: "This server didn’t offer a format Rift can save for offline playback."
        case .invalidVideo: "The download didn’t contain a complete, playable video."
        case .response(let code): "The server refused the download (HTTP \(code))."
        case .missing: "The video file is no longer on this device."
        case .interrupted: "The download was interrupted. Retry when the server is reachable."
        }
    }
}

@MainActor @Observable
final class OfflineDownloads {
    static let shared = OfflineDownloads()
    private(set) var items: [OfflineDownload] = []
    var storageError: String?

    @ObservationIgnored private var queued: [(UUID, Prepare)] = []
    @ObservationIgnored private var jobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var network: [UUID: URLSessionTask] = [:]
    @ObservationIgnored private var responseErrors: [UUID: Error] = [:]
    @ObservationIgnored private var hlsLocations: [UUID: URL] = [:]
    @ObservationIgnored private var progress: Task<Void, Never>?
    @ObservationIgnored private var restored = false
    @ObservationIgnored private lazy var delegate = OfflineDownloadDelegate(store: self)
    @ObservationIgnored private lazy var files: URLSession = {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.fileSessionID)
        #else
        let configuration = URLSessionConfiguration.ephemeral
        #endif
        configuration.timeoutIntervalForResource = 60 * 60 * 12
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: .main)
    }()

    #if os(iOS) && !targetEnvironment(macCatalyst)
    static let fileSessionID = "lonewolf.rift.offline.files"
    static let hlsSessionID = "lonewolf.rift.offline.hls"
    @ObservationIgnored private lazy var hls = AVAssetDownloadURLSession(
        configuration: .background(withIdentifier: Self.hlsSessionID),
        assetDownloadDelegate: delegate, delegateQueue: .main
    )
    @ObservationIgnored var backgroundCompletions: [String: () -> Void] = [:]
    #endif

    struct Candidate {
        let clip: Clip
        let poster: @MainActor () async -> UIImage?
    }

    typealias Prepare = @MainActor () async throws -> Candidate

    private let root: URL
    private let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)

    private init() {
        #if os(tvOS)
        let base = URL.cachesDirectory
        #else
        let base = URL.applicationSupportDirectory
        #endif
        root = base.appending(path: Bundle.main.bundleIdentifier ?? "lonewolf.rift")
            .appending(path: "Offline Downloads", directoryHint: .isDirectory)
        do {
            let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            items = directories.compactMap { directory in
                guard let id = UUID(uuidString: directory.lastPathComponent),
                      let data = try? Data(contentsOf: directory.appending(path: "record.json")),
                      let record = try? JSONDecoder().decode(OfflineDownload.self, from: data),
                      record.id == id else { return nil }
                return record
            }.sorted { $0.created > $1.created }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            storageError = "Rift couldn’t open its downloads."
        }
        pruneMissing()
    }

    var ready: [OfflineDownload] { items.filter { $0.status == .ready } }
    var bytesUsed: Int64 { ready.reduce(0) { $0 + ($1.bytes ?? 0) } }

    func item(matching entry: LibraryEntry) -> OfflineDownload? {
        let sources = Set(entry.sources.map(WatchBookmark.Source.init))
        return items.first { !sources.isDisjoint(with: $0.sources) }
    }

    func restore() async {
        guard !restored else { return }
        restored = true
        var tasks = await files.allTasks
        #if os(iOS) && !targetEnvironment(macCatalyst)
        tasks += await hls.allTasks
        #endif
        for task in tasks {
            guard let item = record(for: task), item.status == .downloading, jobs[item.id] == nil else {
                // A completed task can still be in this snapshot while validation is under way.
                if let item = record(for: task), jobs[item.id] != nil { continue }
                task.cancel()
                continue
            }
            network[item.id] = task
        }
        for item in items where item.status == .queued || item.status == .downloading {
            if network[item.id] == nil, jobs[item.id] == nil, !queued.contains(where: { $0.0 == item.id }) {
                if let url = location(for: item), FileManager.default.fileExists(atPath: url.path) {
                    validate(item.id, url: url, isHLS: item.isHLS)
                } else {
                    try? removeFile(at: directory(item.id).appending(path: "video.mp4"))
                    fail(item.id, OfflineDownloadError.interrupted)
                }
            }
        }
        trackProgress()
    }

    func pruneMissing() {
        for item in ready where videoURL(for: item) == nil { fail(item.id, OfflineDownloadError.missing) }
    }

    func enqueue(_ item: OfflineDownload, replacing previous: OfflineDownload? = nil,
                 prepare: @escaping Prepare) {
        if let previous, (try? current(previous.id))?.status != .failed { return }
        do {
            try save(item)
            if let previous {
                do { try remove(previous.id) }
                catch {
                    try? remove(item.id)
                    throw error
                }
            }
        } catch {
            storageError = "Rift couldn’t save the download to this device."
            return
        }
        queued.append((item.id, prepare))
        startNext()
    }

    func videoURL(for item: OfflineDownload) -> URL? {
        guard item.status == .ready, let url = location(for: item),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func poster(for item: OfflineDownload) -> UIImage? {
        UIImage(contentsOfFile: directory(item.id).appending(path: "poster.jpg").path)
    }

    func delete(_ item: OfflineDownload) {
        do { try remove(item.id) }
        catch { storageError = "Rift couldn’t delete this download." }
    }

    func clear() throws {
        for item in items { try remove(item.id, advanceQueue: false) }
        try removeFile(at: root)
        storageError = nil
    }

    private func remove(_ id: UUID, advanceQueue: Bool = true) throws {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if item.isHLS, let url = location(for: item) { try removeFile(at: url) }
        if let url = hlsLocations.removeValue(forKey: id) { try removeFile(at: url) }
        try removeFile(at: directory(id))
        items.removeAll { $0.id == id }
        queued.removeAll { $0.0 == id }
        jobs.removeValue(forKey: id)?.cancel()
        network.removeValue(forKey: id)?.cancel()
        responseErrors[id] = nil
        fallbacks[id] = nil
        stopStream(id)
        if advanceQueue { startNext() }
    }

    private func startNext() {
        while jobs.count + network.count < 2, !queued.isEmpty {
            let (id, prepare) = queued.removeFirst()
            jobs[id] = Task {
                do {
                    var item = try current(id)
                    item.status = .downloading
                    try save(item)
                    let candidate = try await prepare()
                    try Task.checkCancellation()
                    jobs[id] = nil
                    try begin(candidate, for: id)
                } catch {
                    guard !Task.isCancelled else { return }
                    jobs[id] = nil
                    fail(id, error)
                }
                startNext()
            }
        }
    }

    @ObservationIgnored private var fallbacks: [UUID: Clip.Stream] = [:]
    @ObservationIgnored private var stopActions: [UUID: @Sendable () async -> Void] = [:]

    private func begin(_ candidate: Candidate, for id: UUID) throws {
        let clip = candidate.clip
        let original = clip.streams.first { $0.mode == .original }
        let conversion = clip.streams.first { $0.mode == .server }
        guard let stream = original ?? conversion else { throw OfflineDownloadError.unsupported }
        let item = try current(id)
        if (item.originalPosition?.resumeAt ?? 0) == 0, clip.resumeAt > 0 {
            var updated = item
            updated.originalPosition = WatchPosition(seconds: clip.resumeAt, duration: item.duration)
            try save(updated)
        }
        if stream.mode == .original { fallbacks[id] = conversion }
        if stream.url.isFileURL {
            let destination = directory(id).appending(path: "video.mp4")
            try FileManager.default.copyItem(at: stream.url, to: destination)
            validate(id, url: destination, isHLS: false)
        } else {
            try startTransfer(stream, for: id)
        }
        Task {
            guard let image = await candidate.poster(), items.contains(where: { $0.id == id }),
                  let data = image.jpegData(compressionQuality: 0.82) else { return }
            try? data.write(to: directory(id).appending(path: "poster.jpg"), options: .atomic)
        }
    }

    private func startTransfer(_ stream: Clip.Stream, for id: UUID) throws {
        let task: URLSessionTask
        if stream.mode == .original {
            task = files.downloadTask(with: stream.url)
        } else {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            let item = try current(id)
            let configuration = AVAssetDownloadConfiguration(asset: AVURLAsset(url: stream.url), title: item.name)
            task = hls.makeAssetDownloadTask(downloadConfiguration: configuration)
            stopActions[id] = stream.stop
            #else
            throw OfflineDownloadError.unsupported
            #endif
        }
        task.taskDescription = id.uuidString
        network[id] = task
        task.resume()
        trackProgress()
    }

    private func trackProgress() {
        guard !network.isEmpty, progress == nil else { return }
        progress = Task {
            while !network.isEmpty, !Task.isCancelled {
                for (id, task) in network {
                    guard let index = items.firstIndex(where: { $0.id == id }) else { continue }
                    let fraction = task.progress.fractionCompleted
                    if task.progress.totalUnitCount > 0, fraction.isFinite, fraction > 0 {
                        let bounded = min(fraction, 1)
                        if items[index].fraction != bounded { items[index].fraction = bounded }
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            progress = nil
        }
    }

    fileprivate func fileReceived(_ task: URLSessionDownloadTask, at temporary: URL) {
        guard var item = record(for: task), item.status == .downloading else { return }
        do {
            guard let response = task.response as? HTTPURLResponse else { throw OfflineDownloadError.invalidVideo }
            let final = directory(item.id).appending(path: "video.mp4")
            try checkResponse(response, file: temporary)
            try FileManager.default.moveItem(at: temporary, to: final)
            item.location = final.lastPathComponent
            try save(item)
        } catch {
            responseErrors[item.id] = error
        }
    }

    private func checkResponse(_ response: HTTPURLResponse, file: URL) throws {
        guard response.statusCode == 200 || response.statusCode == 206 else {
            throw OfflineDownloadError.response(response.statusCode)
        }
        let received = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard received > 0 else { throw OfflineDownloadError.invalidVideo }
        if response.statusCode == 206 {
            let total = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }
            guard total == received else { throw OfflineDownloadError.invalidVideo }
        } else if response.value(forHTTPHeaderField: "Content-Encoding") == nil, response.expectedContentLength > 0 {
            guard received == response.expectedContentLength else { throw OfflineDownloadError.invalidVideo }
        }
    }

    fileprivate func hlsLocation(_ task: URLSessionTask, at url: URL, finished: Bool) {
        // AVFoundation can return a home-relative URL with a system-managed base URL.
        let destination = url.baseURL == nil ? url : home.appending(path: url.relativePath)
        guard let relative = relativeToHome(destination) else { return }
        guard var item = record(for: task), item.status == .downloading else {
            if finished { try? removeFile(at: destination) }
            return
        }
        hlsLocations[item.id] = destination
        item.location = relative
        item.isHLS = true
        try? save(item)
    }

    fileprivate func completed(_ task: URLSessionTask, error: Error?) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        guard let item = record(for: task), item.status == .downloading else {
            if let url = hlsLocations.removeValue(forKey: id) { try? removeFile(at: url) }
            return
        }
        network[id] = nil
        stopStream(id)
        if let error = responseErrors.removeValue(forKey: id) ?? error {
            transferFailed(id, error)
        } else if let url = hlsLocations.removeValue(forKey: id) ?? location(for: item) {
            validate(id, url: url, isHLS: item.isHLS)
        } else {
            transferFailed(id, OfflineDownloadError.invalidVideo)
        }
        startNext()
    }

    private func validate(_ id: UUID, url: URL, isHLS: Bool) {
        jobs[id] = Task {
            do {
                let asset = AVURLAsset(url: url)
                if isHLS {
                    guard asset.assetCache?.isPlayableOffline == true else { throw OfflineDownloadError.invalidVideo }
                } else {
                    let (playable, duration) = try await asset.load(.isPlayable, .duration)
                    let video = try await asset.loadTracks(withMediaType: .video)
                    guard playable, !video.isEmpty, duration.seconds.isFinite, duration.seconds > 0 else {
                        throw OfflineDownloadError.invalidVideo
                    }
                }
                try Task.checkCancellation()
                var item = try current(id)
                item.bytes = await Task.detached(priority: .utility) { Self.size(of: url, isDirectory: isHLS) }.value
                try Task.checkCancellation()
                item.location = isHLS ? relativeToHome(url) : url.lastPathComponent
                item.isHLS = isHLS
                item.fraction = nil
                item.status = .ready
                try save(item)
                fallbacks[id] = nil
            } catch {
                if !Task.isCancelled {
                    try? removeFile(at: url)
                    transferFailed(id, error)
                }
            }
            if !Task.isCancelled {
                jobs[id] = nil
                startNext()
            }
        }
    }

    nonisolated private static func size(of url: URL, isDirectory: Bool) -> Int64 {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        if !isDirectory { return Int64((try? url.resourceValues(forKeys: keys).fileSize) ?? 0) }
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var size: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            size += Int64(values.fileSize ?? 0)
        }
        return size
    }

    private func transferFailed(_ id: UUID, _ error: Error) {
        guard var item = try? current(id) else { return }
        network[id] = nil
        if let url = hlsLocations.removeValue(forKey: id) ?? location(for: item) { try? removeFile(at: url) }
        try? removeFile(at: directory(id).appending(path: "video.mp4"))
        let fallback = fallbacks.removeValue(forKey: id)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if let fallback {
            item.location = nil
            item.fraction = nil
            do {
                try save(item)
                try startTransfer(fallback, for: id)
                return
            } catch {
                fail(id, error)
                return
            }
        }
        #endif
        _ = fallback
        fail(id, error)
        startNext()
    }

    private func fail(_ id: UUID, _ error: Error) {
        guard var item = try? current(id) else { return }
        fallbacks[id] = nil
        item.status = .failed
        item.failure = (error as? OfflineDownloadError)?.localizedDescription
            ?? (error as? LocalizedError)?.errorDescription
            ?? (error as NSError).localizedDescription
        item.location = nil
        item.bytes = nil
        item.fraction = nil
        do { try save(item) }
        catch {
            if let index = items.firstIndex(where: { $0.id == id }) { items[index] = item }
            storageError = "Rift couldn’t update the download on this device."
        }
    }

    private func stopStream(_ id: UUID) {
        if let stop = stopActions.removeValue(forKey: id) { Task { await stop() } }
    }

    private func record(for task: URLSessionTask) -> OfflineDownload? {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return nil }
        return try? current(id)
    }

    private func current(_ id: UUID) throws -> OfflineDownload {
        guard let item = items.first(where: { $0.id == id }) else { throw OfflineDownloadError.missing }
        return item
    }

    private func directory(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }

    private func location(for item: OfflineDownload) -> URL? {
        guard let location = item.location else { return nil }
        return (item.isHLS ? home : directory(item.id)).appending(path: location)
    }

    private func relativeToHome(_ url: URL) -> String? {
        let homePath = home.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.hasPrefix(homePath) else { return nil }
        return String(path.dropFirst(homePath.count))
    }

    private func save(_ item: OfflineDownload) throws {
        if !FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            #if !os(tvOS)
            var folder = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            #endif
        }
        let folder = directory(item.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(item).write(to: folder.appending(path: "record.json"), options: .atomic)
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.insert(item, at: 0)
        }
    }

    private func removeFile(at url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile {}
    }
}

private final class OfflineDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private weak var store: OfflineDownloads?

    init(store: OfflineDownloads) { self.store = store }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated { store?.fileReceived(downloadTask, at: location) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { store?.completed(task, error: error) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(MediaServerAPI.sameOrigin(response.url, request.url) ? request : nil)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
extension OfflineDownloadDelegate: AVAssetDownloadDelegate {
    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
        MainActor.assumeIsolated { store?.hlsLocation(assetDownloadTask, at: location, finished: false) }
    }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                    didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated { store?.hlsLocation(assetDownloadTask, at: location, finished: true) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            guard let id = session.configuration.identifier else { return }
            store?.backgroundCompletions.removeValue(forKey: id)?()
        }
    }
}

final class OfflineDownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard [OfflineDownloads.fileSessionID, OfflineDownloads.hlsSessionID].contains(identifier) else {
            completionHandler()
            return
        }
        OfflineDownloads.shared.backgroundCompletions[identifier] = completionHandler
        Task { await OfflineDownloads.shared.restore() }
    }
}
#endif

private struct OfflineDownloadStatus: View {
    let item: OfflineDownload

    var body: some View {
        switch item.status {
        case .queued:
            Label("Queued", systemImage: "clock")
        case .downloading:
            if let fraction = item.fraction {
                ProgressView(value: fraction) {
                    Text("Downloading · \(fraction.formatted(.percent.precision(.fractionLength(0))))")
                }
            } else {
                ProgressView("Downloading…")
            }
        case .ready:
            Label("Ready offline", systemImage: "checkmark.circle.fill")
        case .failed:
            Label(item.failure ?? "Download failed", systemImage: "exclamationmark.circle")
        }
    }
}

struct OfflineTitleDownload: View {
    let entry: LibraryEntry
    let details: MediaItem?
    let catalog: RiftCatalog
    let play: (Clip) -> Void
    @Environment(\.riftTheme) private var theme

    var body: some View {
        if let item = catalog.downloads.item(matching: entry) {
            VStack(alignment: .leading, spacing: 8) {
                if item.status == .ready {
                    Button("Play Download", systemImage: "play.fill") {
                        if let clip = catalog.offlineClip(for: item) { play(clip) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.primaryButton)
                } else {
                    OfflineDownloadStatus(item: item).foregroundStyle(theme.secondary)
                }
                OfflineDownloadActions(item: item, catalog: catalog)
            }
        } else if entry.title.item.type == "movie" || entry.title.item.type == "episode" {
            Button("Download", systemImage: "arrow.down.circle") { catalog.download(entry, details: details) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("rift-download-title")
        }
    }
}

private struct OfflineDownloadActions: View {
    let item: OfflineDownload
    let catalog: RiftCatalog

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { actions }
            VStack(alignment: .leading) { actions }
        }
    }

    @ViewBuilder private var actions: some View {
        if item.status == .failed {
            Button("Retry", systemImage: "arrow.clockwise") { catalog.retryDownload(item) }
                .buttonStyle(.bordered)
        }
        if item.status == .queued || item.status == .downloading {
            Button("Cancel Download", systemImage: "xmark.circle") { catalog.downloads.delete(item) }
                .buttonStyle(.bordered)
        } else {
            Button("Delete Download", systemImage: "trash", role: .destructive) { catalog.downloads.delete(item) }
                .buttonStyle(.bordered)
        }
    }
}

struct OfflineDownloadSettings: View {
    let catalog: RiftCatalog
    let play: (Clip) -> Void
    @Environment(\.riftTheme) private var theme

    var body: some View {
        if catalog.downloads.items.isEmpty {
            Text("No downloads yet. Open a movie, show, or episode to download it.")
                .foregroundStyle(theme.secondary)
        } else {
            Text("\(catalog.downloads.bytesUsed.formatted(.byteCount(style: .file))) saved on this device")
                .foregroundStyle(theme.secondary)
            ForEach(catalog.downloads.items) { item in
                VStack(alignment: .leading, spacing: 10) {
                    Text(item.name).font(.headline)
                    OfflineDownloadStatus(item: item).foregroundStyle(theme.secondary)
                    if item.status == .ready {
                        Button("Play Download", systemImage: "play.fill") {
                            if let clip = catalog.offlineClip(for: item) { play(clip) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.primaryButton)
                    }
                    OfflineDownloadActions(item: item, catalog: catalog)
                    Divider()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(tvOS)
                .focusSection()
                #endif
            }
        }
        #if os(tvOS)
        Text("Apple TV may remove downloads when it needs storage.")
            .foregroundStyle(theme.secondary)
        #endif
    }
}

struct OfflineDownloadShelf: View {
    enum Kind: CaseIterable {
        case movies, television

        var title: String { self == .movies ? "Downloaded Movies" : "Downloaded TV Shows" }
        var icon: HomeSectionIcon { self == .movies ? .movieDownloads : .televisionDownloads }

        func items(from downloads: [OfflineDownload]) -> [OfflineDownload] {
            downloads.filter { $0.isEpisode == (self == .television) }
        }
    }

    let kind: Kind
    let items: [OfflineDownload]
    let catalog: RiftCatalog
    let compact: Bool
    let play: (Clip) -> Void
    #if os(tvOS)
    @FocusState private var focused: UUID?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HomeSectionHeading(title: kind.title, icon: kind.icon)
            DashboardPosterShelf(compact: compact, itemIDs: items.map { $0.id.uuidString }) { width in
                ForEach(items) { item in
                    Button {
                        if let clip = catalog.offlineClip(for: item) { play(clip) }
                    } label: {
                        poster(item, width: width)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                    .accessibilityLabel("Play download: \(item.name)")
                    #if os(tvOS)
                    .focused($focused, equals: item.id)
                    #else
                    .contextMenu {
                        Button("Delete Download", systemImage: "trash", role: .destructive) {
                            catalog.downloads.delete(item)
                        }
                    }
                    #endif
                }
            }
        }
    }

    private func poster(_ item: OfflineDownload, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
            Color.secondary.opacity(0.15)
                .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
                .overlay {
                    if let image = catalog.downloads.poster(for: item) {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: item.isEpisode ? "tv" : "film").font(.title)
                    }
                }
                .clipShape(.rect(cornerRadius: 10))
                .posterSourceBadges(sourceBadges(for: item))
                #if os(tvOS)
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.tint, lineWidth: focused == item.id ? 4 : 0)
                }
                #endif
            MediaTileCaption(name: item.name)
        }
        .frame(width: width)
    }

    private func sourceBadges(for item: OfflineDownload) -> [MediaSourceBadge] {
        var seen = Set<[String]>()
        return item.sources.compactMap { source in
            let parts = source.libraryID.split(separator: "/")
            let provider: MediaProvider
            if source.isPlex {
                provider = .plex
            } else if parts.first == "jellyfin" {
                provider = .jellyfin
            } else if parts.first == "emby" {
                provider = .emby
            } else {
                return nil
            }
            let server = parts.dropFirst(source.isPlex ? 0 : 1).first.map(String.init) ?? source.libraryID
            guard seen.insert([provider.rawValue, server]).inserted else { return nil }
            if provider == .plex {
                let serverID = "plex/\(server)"
                if let library = catalog.libraries.first(where: { $0.serverID == serverID }) {
                    return library.sourceBadge
                }
                if item.sharedPlexServerIDs?.contains(serverID) == true { return .sharedPlex }
            }
            return .provider(provider)
        }
    }
}

struct OfflineEpisodePickerButton: View {
    let folder: LibraryEntry
    let catalog: RiftCatalog
    @State private var choosing = false

    var body: some View {
        Button("Download Episodes", systemImage: "arrow.down.circle") { choosing = true }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("rift-download-episodes")
            .sheet(isPresented: $choosing) {
                OfflineEpisodePicker(folder: folder, catalog: catalog)
            }
    }
}

private struct OfflineEpisodePicker: View {
    let folder: LibraryEntry
    let catalog: RiftCatalog
    @Environment(\.dismiss) private var dismiss
    @Environment(\.riftTheme) private var theme
    @State private var episodes: [LibraryEntry]?
    @State private var selected: Set<String> = []
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Download Episodes").font(.title.bold()).accessibilityAddTraits(.isHeader)
            Text(folder.title.item.title).foregroundStyle(theme.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let error {
                        Text(error)
                        Button("Retry") { attempt += 1 }
                    } else if let episodes {
                        if episodes.isEmpty { Text("No episodes are available.") }
                        ForEach(episodes) { episode in
                            episodeButton(episode)
                        }
                    } else {
                        ProgressView("Finding episodes…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(tvOS)
                .focusSection()
                #endif
            }
            HStack {
                Button("Close") { dismiss() }
                    .buttonStyle(.bordered)
                Button("Download Selected (\(selected.count))", systemImage: "arrow.down.circle") {
                    for episode in episodes ?? [] where selected.contains(episode.id) {
                        catalog.download(episode)
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.primaryButton)
                .disabled(selected.isEmpty)
            }
        }
        .padding(30)
        .frame(maxWidth: 900, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.background.ignoresSafeArea())
        .task(id: attempt) {
            error = nil
            do { episodes = try await catalog.offlineEpisodes(in: folder) }
            catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func episodeButton(_ episode: LibraryEntry) -> some View {
        let item = episode.title.item
        let saved = catalog.downloads.item(matching: episode)
        let checked = selected.contains(episode.id)
        return Button {
            if checked { selected.remove(episode.id) }
            else { selected.insert(episode.id) }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title)
                    if let saved {
                        OfflineDownloadStatus(item: saved).font(.caption)
                    } else if let season = item.parentIndex, let episode = item.index {
                        Text("Season \(season) · Episode \(episode)").font(.caption).foregroundStyle(theme.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } icon: {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
            }
        }
        .disabled(saved != nil)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
