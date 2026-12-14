#if targetEnvironment(macCatalyst)
import AVFoundation
import SoundAnalysis
import SwiftUI
import UniformTypeIdentifiers

struct MovieThemePage: Decodable {
    struct Movie: Decodable, Sendable {
        struct Source: Decodable, Sendable {
            let path: String?
            enum CodingKeys: String, CodingKey { case path = "Path" }
        }

        let id: String
        let name: String
        let path: String?
        let sources: [Source]?
        var paths: Set<String> { Set(([path] + (sources ?? []).map(\.path)).compactMap { $0 }) }

        enum CodingKeys: String, CodingKey { case id = "Id", name = "Name", path = "Path", sources = "MediaSources" }
    }

    let items: [Movie]
    let total: Int?
    enum CodingKeys: String, CodingKey { case items = "Items", total = "TotalRecordCount" }
}

private enum MovieThemeError: LocalizedError {
    case invalidMapping, unmatchedRoot, missingMovie, changedMovie, existingTheme, audioUnavailable, missingDraft

    var errorDescription: String? {
        switch self {
        case .invalidMapping: "Choose a local folder and enter the full path the server sees."
        case .unmatchedRoot: "No movie paths matched the server folder. Check the path mapping."
        case .missingMovie: "The mapped movie file is unavailable."
        case .changedMovie: "This movie file changed. Scan it again before saving a theme."
        case .existingTheme: "This folder already has theme music."
        case .audioUnavailable: "Rift couldn’t read audio from this file."
        case .missingDraft: "This draft is unavailable. Run the scanner again to restore it."
        }
    }
}

enum MovieThemeRefreshError: LocalizedError {
    case permission, unmatched

    var errorDescription: String? {
        switch self {
        case .permission: "The server account needs permission to refresh movie metadata."
        case .unmatched: "Rift couldn’t match this movie to a single item at the mapped server path."
        }
    }
}

struct MovieThemeMapping: Codable, Identifiable, Sendable {
    let id: UUID
    let libraryID: String
    let libraryName: String
    let localPath: String
    let bookmark: Data
    let serverRoot: String

    static func pathParts(_ value: String) -> [String]? {
        let path = value.replacingOccurrences(of: "\\", with: "/")
        let parts = path.split(separator: "/").map(String.init)
        let drive = parts.first?.range(of: #"^[A-Za-z]:$"#, options: .regularExpression) != nil
        guard path.hasPrefix("/") || drive,
              !parts.contains(where: { $0 == "." || $0 == ".." || $0.contains("\0") }) else { return nil }
        return parts
    }

    func relativeParts(for serverPath: String) -> [String]? {
        guard let prefix = Self.pathParts(serverRoot), let path = Self.pathParts(serverPath),
              path.count > prefix.count else { return nil }
        let windows = serverRoot.contains("\\") || serverRoot.hasPrefix("//") || prefix.first?.hasSuffix(":") == true
        let matches = zip(prefix, path).allSatisfy { left, right in
            windows ? left.caseInsensitiveCompare(right) == .orderedSame : left == right
        }
        return matches ? Array(path.dropFirst(prefix.count)) : nil
    }

    func serverPath(for parts: [String]) -> String {
        let separator = serverRoot.contains("\\") ? "\\" : "/"
        var root = serverRoot
        while root.hasSuffix("/") || root.hasSuffix("\\") { root.removeLast() }
        return root + separator + parts.joined(separator: separator)
    }

    func matches(_ serverPath: String, to parts: [String]) -> Bool {
        guard let relative = relativeParts(for: serverPath), relative.count == parts.count else { return false }
        let windows = serverRoot.contains("\\") || serverRoot.hasPrefix("//") ||
            Self.pathParts(serverRoot)?.first?.hasSuffix(":") == true
        return zip(relative, parts).allSatisfy { windows ? $0.caseInsensitiveCompare($1) == .orderedSame : $0 == $1 }
    }

    func file(_ parts: [String], in scopedRoot: URL) throws -> URL {
        let file = parts.reduce(scopedRoot) { $0.appending(path: $1) }.resolvingSymlinksInPath()
        let root = scopedRoot.resolvingSymlinksInPath().pathComponents
        guard file.pathComponents.count > root.count, file.pathComponents.starts(with: root),
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MovieThemeError.missingMovie
        }
        return file
    }

    func draftFolder(for parts: [String], in scopedRoot: URL) throws -> URL {
        if let movie = try? file(parts, in: scopedRoot) { return movie.deletingLastPathComponent() }
        let folder = parts.dropLast().reduce(scopedRoot) { $0.appending(path: $1) }.resolvingSymlinksInPath()
        guard folder.pathComponents.starts(with: scopedRoot.resolvingSymlinksInPath().pathComponents),
              try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw MovieThemeError.missingDraft
        }
        return folder
    }
}

struct MovieThemeClip: Codable, Hashable, Sendable, Identifiable {
    let start: Double
    let length: Double
    var id: Double { start }
}

struct MovieThemeRecord: Codable, Identifiable, Sendable {
    struct Fingerprint: Codable, Equatable, Sendable {
        let size: Int
        let modified: Date

        init(file: URL) throws {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard let size = values.fileSize, let modified = values.contentModificationDate else {
                throw MovieThemeError.missingMovie
            }
            self.size = size
            self.modified = modified
        }
    }

    let id: String
    let mappingID: UUID
    let title: String
    let relativePath: [String]
    let fingerprint: Fingerprint
    let duration: Double
    let clips: [MovieThemeClip]
    var draftID: UUID?
    var draftClip: MovieThemeClip?
    var draftReady: Bool?
    var rejectedClips: [MovieThemeClip]?
    var retryAfter: Date?
}

private enum MovieThemeAudio {
    private final class Sink {
        let url: URL
        var file: AVAudioFile?
        var start = 0.0
        var duration = 0.0
        var readDuration = 0.0
        var failure: Error?

        init(url: URL) { self.url = url }

        func receive(_ source: UnsafePointer<Float>, frames: Int, rate: Double, channels: Int, time: Double) throws {
            if file == nil {
                guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
                    throw MovieThemeError.audioUnavailable
                }
                file = try AVAudioFile(forWriting: url, settings: format.settings)
                start = time
            }
            guard let file, file.processingFormat.sampleRate == rate,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)),
                  let output = buffer.floatChannelData else { throw MovieThemeError.audioUnavailable }
            buffer.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                output[0][i] = source[i * channels]
                output[1][i] = source[i * channels + min(1, channels - 1)]
            }
            try file.write(from: buffer)
            readDuration += Double(frames) / rate
        }
    }

    private static func read(_ movie: URL, start: Double, length: Double, to scratch: URL) throws -> Sink {
        #if RIFT_MKV_REMUX
        let sink = Sink(url: scratch)
        let context = Unmanaged.passUnretained(sink).toOpaque()
        let status = movie.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return riftReadThemeAudio(path, start, length, context, { _, _ in Task.isCancelled ? 0 : 1 }, { ctx, _, duration in
                guard let ctx else { return }
                Unmanaged<Sink>.fromOpaque(ctx).takeUnretainedValue().duration = duration
            }, { ctx, samples, frames, rate, channels, _, pts in
                guard let ctx, let samples, frames > 0, rate > 0, channels > 0 else { return 0 }
                let sink = Unmanaged<Sink>.fromOpaque(ctx).takeUnretainedValue()
                do {
                    try sink.receive(samples, frames: Int(frames), rate: Double(rate), channels: Int(channels), time: pts)
                    return 1
                } catch {
                    sink.failure = error
                    return 0
                }
            })
        }
        sink.file = nil
        try Task.checkCancellation()
        if let error = sink.failure { throw error }
        guard status >= 0, sink.readDuration > 0 else { throw MovieThemeError.audioUnavailable }
        return sink
        #else
        throw MovieThemeError.audioUnavailable
        #endif
    }

    private final class MusicObserver: NSObject, SNResultsObserving, @unchecked Sendable {
        private let lock = NSLock()
        private var matches: [MovieThemeClip] = []

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult,
                  let music = result.classification(forIdentifier: "music"), music.confidence >= 0.6,
                  (result.classification(forIdentifier: "speech")?.confidence ?? 0) < 0.55 else { return }
            let range = result.timeRange
            let start = range.start.seconds
            let length = range.duration.seconds
            guard start.isFinite, length.isFinite, start >= 0, length > 0 else { return }
            lock.withLock { matches.append(.init(start: start, length: length)) }
        }

        func suggestion(offset: Double, available: Double) -> MovieThemeClip? {
            let windows = lock.withLock { matches.sorted { $0.start < $1.start } }
            var runs: [MovieThemeClip] = []
            for window in windows {
                if let last = runs.last, window.start <= last.start + last.length + 0.75 {
                    runs[runs.count - 1] = .init(start: last.start,
                        length: max(last.length, window.start + window.length - last.start))
                } else {
                    runs.append(window)
                }
            }
            guard let best = runs.max(by: { $0.length < $1.length }), best.length >= 5 else { return nil }
            let length = min(30, best.length, available - best.start)
            guard length >= 5 else { return nil }
            return .init(start: offset + best.start, length: length)
        }
    }

    private static func suggest(_ window: Sink) async throws -> MovieThemeClip? {
        let analyzer = try SNAudioFileAnalyzer(url: window.url)
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        let observer = MusicObserver()
        try analyzer.add(request, withObserver: observer)
        let completed = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                analyzer.analyze { continuation.resume(returning: $0) }
            }
        } onCancel: { analyzer.cancelAnalysis() }
        try Task.checkCancellation()
        guard completed else { throw MovieThemeError.audioUnavailable }
        return observer.suggestion(offset: window.start, available: window.readDuration)
    }

    static func scan(_ movie: URL) async throws -> (duration: Double, clips: [MovieThemeClip]) {
        let opening = FileManager.default.temporaryDirectory.appending(path: "rift-theme-\(UUID()).wav")
        let closing = FileManager.default.temporaryDirectory.appending(path: "rift-theme-\(UUID()).wav")
        defer {
            try? FileManager.default.removeItem(at: opening)
            try? FileManager.default.removeItem(at: closing)
        }
        let first = try read(movie, start: 0, length: 90, to: opening)
        var clips = try await [suggest(first)].compactMap { $0 }
        if first.duration > 95 {
            let last = try read(movie, start: -min(150, first.duration - 90), length: 150, to: closing)
            if let clip = try await suggest(last) { clips.append(clip) }
        }
        return (first.duration, clips)
    }

    static func export(_ movie: URL, clip: MovieThemeClip, to output: URL) async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "rift-theme-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: scratch) }
        _ = try read(movie, start: clip.start, length: clip.length, to: scratch)
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: scratch), presetName: AVAssetExportPresetAppleM4A)
        else { throw MovieThemeError.audioUnavailable }
        do {
            try await session.export(to: output, as: .m4a)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }
}

@MainActor @Observable
final class MovieThemeScanner {
    private struct RefreshRequest: Codable, Identifiable {
        let id: String
        let mappingID: UUID
        let relativePath: [String]
    }

    private struct Store: Codable {
        var mappings: [MovieThemeMapping] = []
        var automatic = false
        var results: [String: MovieThemeRecord] = [:]
        var refreshRequests: [RefreshRequest]?
    }

    private static let file = URL.applicationSupportDirectory.appending(path: "Rift/MovieThemes.json")
    private var store: Store
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private(set) var scanning = false
    private(set) var status: String?
    private(set) var error: String?
    private(set) var refreshing = false
    private(set) var refreshStatus: String?
    private(set) var refreshError: String?

    var mappings: [MovieThemeMapping] { store.mappings }
    var automatic: Bool { store.automatic }
    var drafts: [MovieThemeRecord] {
        store.results.values.filter { $0.draftReady == true && $0.retryAfter == nil }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    var showsReviewTab: Bool { automatic || scanning || !drafts.isEmpty || hasPendingRefreshes }
    var deferredCount: Int { store.results.values.filter { $0.retryAfter != nil }.count }
    var hasPendingRefreshes: Bool { !(store.refreshRequests ?? []).isEmpty }

    func scheduleID(in libraries: [MediaLibrary]) -> [UUID] {
        guard automatic else { return [] }
        let available = Set(libraries.map(\.id))
        return mappings.filter { available.contains($0.libraryID) }.map(\.id)
    }

    init() {
        do { store = try JSONDecoder().decode(Store.self, from: Data(contentsOf: Self.file)) }
        catch CocoaError.fileReadNoSuchFile { store = Store() }
        catch {
            store = Store()
            self.error = "Rift couldn’t read the movie theme scan settings."
        }
    }

    private func save(_ updated: Store) throws {
        try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: Self.file, options: .atomic)
        store = updated
    }

    func add(library: MediaLibrary, folder: URL, serverRoot: String) throws {
        let root = serverRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scanning, folder.isFileURL, MovieThemeMapping.pathParts(root) != nil else { throw MovieThemeError.invalidMapping }
        let access = PersonalFolderAccess(folder)
        let bookmark = try withExtendedLifetime(access) {
            try folder.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        var updated = store
        updated.mappings.append(.init(id: UUID(), libraryID: library.id, libraryName: "\(library.connectionName) · \(library.name)",
                                      localPath: folder.path, bookmark: bookmark, serverRoot: root))
        try save(updated)
    }

    func remove(_ mapping: MovieThemeMapping) {
        guard !scanning else { return }
        var updated = store
        updated.mappings.removeAll { $0.id == mapping.id }
        updated.results = updated.results.filter { $0.value.mappingID != mapping.id }
        updated.refreshRequests?.removeAll { $0.mappingID == mapping.id }
        do {
            try removeDraftFiles(for: mapping)
            try save(updated)
        }
        catch { self.error = error.localizedDescription }
    }

    func setAutomatic(_ enabled: Bool) {
        var updated = store
        updated.automatic = enabled
        do { try save(updated) }
        catch { self.error = error.localizedDescription }
    }

    func clear() throws {
        stop()
        refreshTask?.cancel()
        for mapping in mappings { try? removeDraftFiles(for: mapping) }
        do { try FileManager.default.removeItem(at: Self.file) }
        catch CocoaError.fileNoSuchFile { }
        store = Store()
    }

    func stop() { job?.cancel() }

    private func removeDraftFiles(for mapping: MovieThemeMapping) throws {
        let records = store.results.values.filter { $0.mappingID == mapping.id && $0.draftID != nil }
        guard !records.isEmpty else { return }
        let access = try PersonalFolderAccess(bookmark: mapping.bookmark)
        defer { withExtendedLifetime(access) {} }
        for record in records {
            guard let id = record.draftID else { continue }
            let folder = try mapping.draftFolder(for: record.relativePath, in: access.url)
            try MovieThemeDraft.remove(id: id, in: folder)
        }
    }

    func scan(using catalog: RiftCatalog) {
        guard job == nil, !store.mappings.isEmpty else { return }
        scanning = true
        status = "Finding movies…"
        error = nil
        job = Task { [weak self, weak catalog] in
            guard let self else { return }
            defer { scanning = false; job = nil }
            guard let catalog else { return }
            var checked = 0
            var unavailable = 0
            for mapping in mappings {
                if Task.isCancelled { break }
                do {
                    let movies = try await catalog.moviesForThemeScan(libraryID: mapping.libraryID)
                    let outcome = try await scan(movies, in: mapping)
                    checked += outcome.checked
                    unavailable += outcome.unavailable
                } catch is CancellationError {
                    break
                } catch {
                    self.error = "\(mapping.libraryName) · \(error.localizedDescription)"
                }
            }
            status = Task.isCancelled ? "Scan stopped." :
                "Checked \(checked) new or changed movies. \(unavailable) files could not be scanned."
        }
    }

    func runAutomatically(using catalog: RiftCatalog) async {
        guard automatic else { return }
        while !Task.isCancelled {
            if !catalog.themeMovieLibraries.isEmpty { scan(using: catalog) }
            do { try await Task.sleep(for: .seconds(600)) }
            catch { return }
        }
    }

    private struct Work: Sendable {
        let movie: MovieThemePage.Movie
        let parts: [String]
        let file: URL
        let fingerprint: MovieThemeRecord.Fingerprint
    }

    private func scan(_ movies: [MovieThemePage.Movie], in mapping: MovieThemeMapping) async throws -> (checked: Int, unavailable: Int) {
        let access = try PersonalFolderAccess(bookmark: mapping.bookmark)
        defer { withExtendedLifetime(access) {} }
        let roots = mappings.filter { $0.libraryID == mapping.libraryID }
        let listing = Task.detached(priority: .utility) {
            var work: [Work] = []
            var unmatched = 0
            var matched = false
            for movie in movies {
                for serverPath in movie.paths {
                    try Task.checkCancellation()
                    guard let parts = mapping.relativeParts(for: serverPath) else { continue }
                    matched = true
                    let preferred = roots.compactMap { root in
                        root.relativeParts(for: serverPath).map { (root.id, $0.count) }
                    }.min { $0.1 < $1.1 }
                    guard preferred?.0 == mapping.id else { continue }
                    do {
                        let file = try mapping.file(parts, in: access.url)
                        let fingerprint = try MovieThemeRecord.Fingerprint(file: file)
                        work.append(.init(movie: movie, parts: parts, file: file, fingerprint: fingerprint))
                    }
                    catch { unmatched += 1 }
                }
            }
            if !movies.isEmpty && !matched { throw MovieThemeError.unmatchedRoot }
            let folders = Dictionary(grouping: work, by: { $0.file.deletingLastPathComponent() })
                .filter { !Self.hasTheme(in: $0.key) }
            return (folders, unmatched)
        }
        let (folders, unmatched) = try await withTaskCancellationHandler { try await listing.value } onCancel: { listing.cancel() }
        var unavailable = unmatched
        var checked = 0
        for work in folders.values {
            try Task.checkCancellation()
            guard Set(work.map(\.movie.id)).count == 1 else {
                unavailable += work.count
                var updated = store
                for item in work {
                    let key = "\(mapping.id)/\(item.parts.joined(separator: "/"))"
                    if let id = updated.results[key]?.draftID {
                        try MovieThemeDraft.remove(id: id, in: item.file.deletingLastPathComponent())
                    }
                    updated.results[key] = nil
                }
                if updated.results.count != store.results.count { try save(updated) }
                continue
            }
            let ordered = work.sorted { $0.file.path < $1.file.path }
            func key(for item: Work) -> String { "\(mapping.id)/\(item.parts.joined(separator: "/"))" }
            guard let item = ordered.first(where: { store.results[key(for: $0)]?.draftID != nil }) ?? ordered.first else {
                continue
            }
            do {
                if try await makeDraft(for: item, key: key(for: item), mapping: mapping) { checked += 1 }
            } catch {
                try Task.checkCancellation()
                unavailable += 1
                self.error = "\(item.movie.name) · \(error.localizedDescription)"
            }
        }
        return (checked, unavailable)
    }

    nonisolated private static func hasTheme(in folder: URL) -> Bool {
        let audio = Set(["mp3", "m4a", "aac", "flac", "wav", "aif", "ogg", "opus", "wma"])
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])) ?? []
        return files.contains {
            let name = $0.deletingPathExtension().lastPathComponent.lowercased()
            return $0.lastPathComponent.lowercased() == "theme-music" ||
                (name == "theme" && audio.contains($0.pathExtension.lowercased()))
        }
    }

    private static let retryDelay: TimeInterval = 24 * 60 * 60

    private func makeDraft(for item: Work, key: String, mapping: MovieThemeMapping) async throws -> Bool {
        let folder = item.file.deletingLastPathComponent()
        let prior = store.results[key]
        if let prior, prior.fingerprint == item.fingerprint {
            if let retry = prior.retryAfter, retry > .now { return false }
            if let id = prior.draftID, prior.retryAfter == nil {
                if prior.draftReady == true,
                   FileManager.default.fileExists(atPath: MovieThemeDraft.url(for: id, in: folder).path) {
                    return false
                }
                try await finishDraft(prior, movie: item.file)
                return false
            }
            if prior.clips.isEmpty && prior.retryAfter == nil { return false }
        }
        if let priorID = prior?.draftID {
            try MovieThemeDraft.remove(id: priorID, in: folder)
        }
        if MovieThemeDraft.hasPending(in: folder) { return false }

        let unchanged = prior?.fingerprint == item.fingerprint
        let rejected = unchanged ? prior?.rejectedClips ?? [] : []
        let candidates = unchanged ? prior?.clips ?? [] : []
        let cached = candidates.first { clip in
            !rejected.contains { MovieThemeDraft.overlaps($0, clip) }
        }
        var result: (duration: Double, clips: [MovieThemeClip])
        if cached != nil, let prior {
            result = (prior.duration, candidates)
        } else {
            status = "Scanning \(item.movie.name)…"
            let worker = Task.detached(priority: .utility) {
                let result = try await MovieThemeAudio.scan(item.file)
                guard try MovieThemeRecord.Fingerprint(file: item.file) == item.fingerprint else {
                    throw MovieThemeError.changedMovie
                }
                return result
            }
            result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        }
        try Task.checkCancellation()
        guard mappings.contains(where: { $0.id == mapping.id }) else { throw CancellationError() }
        let clip = result.clips.first { clip in
            !rejected.contains { MovieThemeDraft.overlaps($0, clip) }
        }
        var record = MovieThemeRecord(id: key, mappingID: mapping.id, title: item.movie.name,
            relativePath: item.parts, fingerprint: item.fingerprint, duration: result.duration, clips: result.clips,
            rejectedClips: rejected.isEmpty ? nil : rejected)
        if let clip {
            record.draftID = UUID()
            record.draftClip = clip
        } else if !rejected.isEmpty {
            record.retryAfter = Date.now.addingTimeInterval(Self.retryDelay * 7)
        }
        try updateRecord(record)
        if clip != nil { try await finishDraft(record, movie: item.file) }
        return cached == nil
    }

    private func finishDraft(_ record: MovieThemeRecord, movie: URL) async throws {
        guard let id = record.draftID, let clip = record.draftClip else { throw MovieThemeError.missingDraft }
        let worker = Task.detached(priority: .utility) {
            let folder = movie.deletingLastPathComponent()
            let pending = MovieThemeDraft.url(for: id, in: folder)
            guard !FileManager.default.fileExists(atPath: pending.path) else { return }
            guard !Self.hasTheme(in: folder) else { throw MovieThemeError.existingTheme }
            let staging = MovieThemeDraft.staging(for: id, in: folder)
            try MovieThemeDraft.remove(id: id, in: folder)
            defer { try? FileManager.default.removeItem(at: staging) }
            try await MovieThemeAudio.export(movie, clip: clip, to: staging)
            try Task.checkCancellation()
            guard try MovieThemeRecord.Fingerprint(file: movie) == record.fingerprint else { throw MovieThemeError.changedMovie }
            guard !Self.hasTheme(in: folder) else { throw MovieThemeError.existingTheme }
            try FileManager.default.moveItem(at: staging, to: pending)
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard store.results[record.id]?.draftID == id else {
            try MovieThemeDraft.remove(id: id, in: movie.deletingLastPathComponent())
            return
        }
        var updated = record
        updated.draftReady = true
        try updateRecord(updated)
    }

    private func updateRecord(_ record: MovieThemeRecord) throws {
        var updated = store
        updated.results[record.id] = record
        try save(updated)
    }

    private func draftContext(for record: MovieThemeRecord) throws -> (PersonalFolderAccess, MovieThemeMapping, UUID) {
        guard let id = record.draftID, let current = store.results[record.id],
              current.draftID == id, current.draftReady == true, current.retryAfter == nil,
              let mapping = mappings.first(where: { $0.id == record.mappingID }) else { throw MovieThemeError.missingDraft }
        let access = try PersonalFolderAccess(bookmark: mapping.bookmark)
        return (access, mapping, id)
    }

    func preview(_ record: MovieThemeRecord) async throws -> Data {
        let (access, mapping, id) = try draftContext(for: record)
        let worker = Task.detached(priority: .userInitiated) {
            defer { withExtendedLifetime(access) {} }
            let folder = try mapping.draftFolder(for: record.relativePath, in: access.url)
            return try Data(contentsOf: MovieThemeDraft.checkedURL(for: id, in: folder))
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func accept(_ record: MovieThemeRecord) throws {
        let (access, mapping, id) = try draftContext(for: record)
        defer { withExtendedLifetime(access) {} }
        let movie = try mapping.file(record.relativePath, in: access.url)
        let folder = movie.deletingLastPathComponent()
        guard try MovieThemeRecord.Fingerprint(file: movie) == record.fingerprint else { throw MovieThemeError.changedMovie }
        let pending = MovieThemeDraft.url(for: id, in: folder)
        if FileManager.default.fileExists(atPath: pending.path) {
            guard !Self.hasTheme(in: folder) else { throw MovieThemeError.existingTheme }
            try MovieThemeDraft.publish(id: id, in: folder)
        } else {
            // A previous accept may have published the file before the queue could save.
            guard FileManager.default.fileExists(atPath: MovieThemeDraft.published(in: folder).path) else {
                throw MovieThemeError.missingDraft
            }
        }
        var updated = store
        updated.results[record.id] = nil
        let requests = refreshRequests(for: record, movie: movie)
        let ids = Set(requests.map(\.id))
        updated.refreshRequests = (updated.refreshRequests ?? []).filter { !ids.contains($0.id) } + requests
        try save(updated)
    }

    private func refreshRequests(for record: MovieThemeRecord, movie: URL) -> [RefreshRequest] {
        var matches: [String: (MovieThemeMapping, [String])] = [:]
        for mapping in mappings {
            let parts: [String]
            if mapping.id == record.mappingID {
                parts = record.relativePath
            } else {
                guard let access = try? PersonalFolderAccess(bookmark: mapping.bookmark) else { continue }
                let root = access.url.resolvingSymlinksInPath().pathComponents
                defer { withExtendedLifetime(access) {} }
                guard movie.pathComponents.starts(with: root), movie.pathComponents.count > root.count else { continue }
                parts = Array(movie.pathComponents.dropFirst(root.count))
            }
            if matches[mapping.libraryID].map({ parts.count >= $0.1.count }) == true { continue }
            matches[mapping.libraryID] = (mapping, parts)
        }
        return matches.keys.sorted().compactMap { libraryID in
            guard let (mapping, parts) = matches[libraryID] else { return nil }
            return RefreshRequest(id: "\(record.id)|\(libraryID)", mappingID: mapping.id, relativePath: parts)
        }
    }

    func refreshAcceptedMovies(using catalog: RiftCatalog) {
        guard refreshTask == nil, hasPendingRefreshes else { return }
        let libraries = catalog.themeMovieLibraries
        guard !libraries.isEmpty else { return }
        refreshing = true
        refreshError = nil
        refreshTask = Task { [weak self, weak catalog] in
            guard let self else { return }
            defer { refreshing = false; refreshTask = nil }
            guard let catalog else { return }
            var attempted = Set<String>()
            var submitted = Set<[String]>()
            var failed: [String] = []
            while !Task.isCancelled, let request = store.refreshRequests?.first(where: { !attempted.contains($0.id) }) {
                attempted.insert(request.id)
                guard let mapping = mappings.first(where: { $0.id == request.mappingID }) else { continue }
                do {
                    let movie = try await matchedMovie(for: request, mapping: mapping, catalog: catalog)
                    try Task.checkCancellation()
                    guard let library = catalog.themeMovieLibraries.first(where: { $0.id == mapping.libraryID }) else {
                        throw MovieThemeRefreshError.unmatched
                    }
                    let identity = [library.serverID, movie.id]
                    if !submitted.contains(identity) {
                        try await catalog.refreshThemeMovie(libraryID: mapping.libraryID, itemID: movie.id)
                        submitted.insert(identity)
                    }
                    try Task.checkCancellation()
                    var updated = store
                    updated.refreshRequests?.removeAll { $0.id == request.id }
                    try save(updated)
                } catch {
                    if !Task.isCancelled { failed.append("\(mapping.libraryName) · \(error.localizedDescription)") }
                }
            }
            if !Task.isCancelled {
                refreshStatus = submitted.isEmpty ? nil :
                    "Requested a movie refresh on \(submitted.count) server \(submitted.count == 1 ? "item" : "items")."
                refreshError = failed.isEmpty ? nil : Set(failed).sorted().joined(separator: "\n")
            }
        }
    }

    private func matchedMovie(for request: RefreshRequest, mapping: MovieThemeMapping,
                              catalog: RiftCatalog) async throws -> MovieThemePage.Movie {
        let path = mapping.serverPath(for: request.relativePath)
        func matches(_ movie: MovieThemePage.Movie) -> Bool {
            movie.paths.contains { mapping.matches($0, to: request.relativePath) }
        }
        var candidates = try await catalog.moviesForThemeScan(libraryID: mapping.libraryID, path: path).filter(matches)
        if candidates.isEmpty {
            // Grouped versions may only be discoverable in the unfiltered listing.
            candidates = try await catalog.moviesForThemeScan(libraryID: mapping.libraryID).filter(matches)
        }
        guard candidates.count == 1, let movie = candidates.first else { throw MovieThemeRefreshError.unmatched }
        return movie
    }

    func discard(_ record: MovieThemeRecord) throws {
        let (access, mapping, id) = try draftContext(for: record)
        defer { withExtendedLifetime(access) {} }
        let folder = try mapping.draftFolder(for: record.relativePath, in: access.url)
        var deferred = record
        deferred.draftReady = false
        deferred.retryAfter = Date.now.addingTimeInterval(Self.retryDelay)
        if let clip = record.draftClip { deferred.rejectedClips = (record.rejectedClips ?? []) + [clip] }
        try updateRecord(deferred)
        do { try MovieThemeDraft.remove(id: id, in: folder) }
        catch {
            try updateRecord(record)
            throw error
        }
    }

}

enum MovieThemeDraft {
    static func url(for id: UUID, in folder: URL) -> URL {
        folder.appending(path: ".rift-theme-\(id.uuidString).pending")
    }

    static func published(in folder: URL) -> URL { folder.appending(path: "theme.m4a") }

    static func staging(for id: UUID, in folder: URL) -> URL {
        folder.appending(path: ".rift-theme-\(id.uuidString).m4a")
    }

    static func checkedURL(for id: UUID, in folder: URL) throws -> URL {
        let file = url(for: id, in: folder)
        let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info?.isRegularFile == true, info?.isSymbolicLink != true,
              let size = info?.fileSize, size > 0, size <= MediaServerAPI.themeAudioLimit else {
            throw MovieThemeError.missingDraft
        }
        return file
    }

    static func publish(id: UUID, in folder: URL) throws {
        try FileManager.default.moveItem(at: checkedURL(for: id, in: folder), to: published(in: folder))
    }

    static func remove(id: UUID, in folder: URL) throws {
        for file in [url(for: id, in: folder), staging(for: id, in: folder)] {
            do { try FileManager.default.removeItem(at: file) }
            catch CocoaError.fileNoSuchFile {}
        }
    }

    static func hasPending(in folder: URL) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return files.contains { $0.hasPrefix(".rift-theme-") && $0.hasSuffix(".pending") }
    }

    static func overlaps(_ lhs: MovieThemeClip, _ rhs: MovieThemeClip) -> Bool {
        let overlap = min(lhs.start + lhs.length, rhs.start + rhs.length) - max(lhs.start, rhs.start)
        return overlap >= min(lhs.length, rhs.length) / 2
    }
}

struct MovieThemeSettings: View {
    let catalog: RiftCatalog
    @State private var libraryID = ""
    @State private var folder: URL?
    @State private var serverRoot = ""
    @State private var choosingFolder = false
    @State private var error: String?

    private var scanner: MovieThemeScanner { catalog.movieThemes }
    private var library: MediaLibrary? { catalog.themeMovieLibraries.first { $0.id == libraryID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Match an Emby or Jellyfin movie folder to the same folder on this Mac.")
                .foregroundStyle(.secondary)
            Picker("Movie Library", selection: $libraryID) {
                Text("Choose a movie library").tag("")
                ForEach(catalog.themeMovieLibraries) { library in
                    Text("\(library.connectionName) · \(library.name)").tag(library.id)
                }
            }
            Button(folder.map { $0.path } ?? "Choose Folder on This Mac…", systemImage: "folder") {
                choosingFolder = true
            }
            TextField("Path on Server", text: $serverRoot, prompt: Text("/mnt/media/Movies"))
                .textFieldStyle(.roundedBorder)
            Button("Add Folder Mapping") {
                guard let folder, let library else { return }
                do {
                    try scanner.add(library: library, folder: folder, serverRoot: serverRoot)
                    self.folder = nil
                    serverRoot = ""
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
            .disabled(library == nil || folder == nil || serverRoot.isEmpty || scanner.scanning)

            ForEach(scanner.mappings) { mapping in
                HStack {
                    VStack(alignment: .leading) {
                        Text(mapping.libraryName).font(.headline)
                        Text(mapping.localPath).lineLimit(2)
                        Text(mapping.serverRoot).lineLimit(2)
                    }
                    Spacer()
                    Button("Remove", systemImage: "trash", role: .destructive) { scanner.remove(mapping) }
                        .disabled(scanner.scanning)
                }
            }
            Toggle("Scan for New Movies While Rift Is Open", isOn: Binding(
                get: { scanner.automatic }, set: { scanner.setAutomatic($0) }))
            Text("Rift checks new or changed files. Accept a draft in Movie Themes to save it and refresh that movie on its mapped servers.")
                .foregroundStyle(.secondary)
            if scanner.scanning {
                Button("Stop Scan", action: scanner.stop)
            } else {
                Button("Scan Now", systemImage: "waveform.badge.magnifyingglass") { scanner.scan(using: catalog) }
                    .disabled(scanner.mappings.isEmpty)
            }
            if let status = scanner.status { Text(status).foregroundStyle(.secondary) }
            if let error = error ?? scanner.error { Text(error).foregroundStyle(.red) }

        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do { folder = try result.get(); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct MovieThemeReviewQueue: View {
    let catalog: RiftCatalog
    let isActive: Bool
    private var scanner: MovieThemeScanner { catalog.movieThemes }
    @State private var player = BrowsingThemePlayer()
    @State private var playing: MovieThemeRecord?
    @State private var message: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let status = scanner.status { Text(status).foregroundStyle(.secondary) }
            if scanner.deferredCount > 0 {
                Text("\(scanner.deferredCount) scheduled to try again")
                    .foregroundStyle(.secondary)
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            if let error { Text(error).foregroundStyle(.red) }
            if scanner.refreshing {
                ProgressView("Requesting movie refresh…")
            } else {
                if let status = scanner.refreshStatus { Text(status).foregroundStyle(.secondary) }
                if let error = scanner.refreshError { Text(error).foregroundStyle(.red) }
                if scanner.hasPendingRefreshes {
                    Button("Retry Movie Refresh", systemImage: "arrow.clockwise") {
                        scanner.refreshAcceptedMovies(using: catalog)
                    }
                }
            }
            if scanner.drafts.isEmpty {
                Text(scanner.scanning ? "Looking for theme music…" : "No themes are waiting for review.")
                    .foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(scanner.drafts) { record in
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.title).font(.headline)
                            Text(record.relativePath.joined(separator: "/"))
                                .foregroundStyle(.secondary).font(.caption).lineLimit(2)
                        }
                        Spacer(minLength: 8)
                        Button(playing?.id == record.id ? "Stop" : "Play",
                               systemImage: playing?.id == record.id ? "stop.fill" : "play.fill") {
                            if playing?.id == record.id { stopPreview() }
                            else {
                                player.stop()
                                error = nil
                                playing = record
                            }
                        }
                        Button("Accept", systemImage: "checkmark") { resolve(record, accept: true) }
                        Button("Discard", systemImage: "xmark", role: .destructive) { resolve(record, accept: false) }
                    }
                }
            }
        }
        .onDisappear { stopPreview() }
        .onChange(of: isActive) { _, active in if !active { stopPreview() } }
        .task(id: playing?.id) {
            guard let record = playing, isActive else { return }
            do {
                let data = try await scanner.preview(record)
                try Task.checkCancellation()
                guard player.play(data), let duration = player.duration else { throw MovieThemeError.audioUnavailable }
                try await Task.sleep(for: .seconds(duration))
                stopPreview()
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    stopPreview()
                }
            }
        }
    }

    private func stopPreview() {
        player.stop()
        playing = nil
    }

    private func resolve(_ record: MovieThemeRecord, accept: Bool) {
        if playing?.id == record.id { stopPreview() }
        error = nil
        message = nil
        do {
            if accept {
                try scanner.accept(record)
                message = "Saved theme for \(record.title)."
                scanner.refreshAcceptedMovies(using: catalog)
            } else {
                try scanner.discard(record)
                message = "Discarded theme for \(record.title). Rift will try again in a day."
            }
        } catch { self.error = error.localizedDescription }
    }
}
#endif
