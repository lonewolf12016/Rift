import AVFoundation
import CryptoKit
import Foundation
import UniformTypeIdentifiers

enum BufferedPlaybackError: Error {
    case unsupported
    case changedFile
    case invalidRange
    case http(Int)
}

private struct MediaRange {
    let start: Int64
    let end: Int64
    let length: Int64

    init?(_ header: String) {
        guard header.hasPrefix("bytes ") else { return nil }
        let fields = header.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard fields.count == 3, let start = Int64(fields[0]), let end = Int64(fields[1]),
              let length = Int64(fields[2]), start >= 0, end >= start, end < length else { return nil }
        self.start = start
        self.end = end
        self.length = length
    }
}

// Reject a server that ignores Range before it can send a full movie into memory.
final class MediaRangeTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = MediaRangeTransport()

    struct Reply: Sendable {
        let length: Int64
        let etag: String?
        let digest: String?
        var data = Data()
    }

    struct InterruptedReply: Error {
        let reply: Reply
        let error: URLError
    }

    private struct Transfer {
        let range: Range<Int64>
        let finish: CheckedContinuation<Reply, Error>
        let retainPartial: Bool
        var reply: Reply?
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private let redirects = SameOriginRedirects()
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForResource = 9
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func fetch(_ range: Range<Int64>, at url: URL, authorization: String? = nil,
               retainPartial: Bool = false) async throws -> Reply {
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("sha-256=1", forHTTPHeaderField: "Want-Repr-Digest")
        let task = lock.withLock { session.dataTask(with: request) }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { finish in
                lock.withLock {
                    transfers[task.taskIdentifier] = Transfer(range: range, finish: finish, retainPartial: retainPartial)
                }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        await redirects.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let id = dataTask.taskIdentifier
        guard let response = response as? HTTPURLResponse else {
            finish(id, with: .failure(BufferedPlaybackError.invalidRange))
            completionHandler(.cancel)
            return
        }
        guard response.statusCode == 206 else {
            let error: BufferedPlaybackError = response.statusCode == 200 ? .unsupported : .http(response.statusCode)
            finish(id, with: .failure(error))
            completionHandler(.cancel)
            return
        }
        let accepted = lock.withLock {
            guard let requested = transfers[id]?.range,
                  let contentRange = response.value(forHTTPHeaderField: "Content-Range").flatMap(MediaRange.init),
                  contentRange.start == requested.lowerBound,
                  contentRange.end == min(requested.upperBound, contentRange.length) - 1,
                  response.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true
            else { return false }

            transfers[id]?.reply = Reply(
                length: contentRange.length,
                etag: response.value(forHTTPHeaderField: "ETag"),
                digest: Self.sha256Digest(in: response.value(forHTTPHeaderField: "Repr-Digest"))
            )
            return true
        }
        if !accepted { finish(id, with: .failure(BufferedPlaybackError.invalidRange)) }
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let accepted = lock.withLock {
            guard let transfer = transfers[id], let reply = transfer.reply,
                  data.count <= min(transfer.range.upperBound, reply.length) - transfer.range.lowerBound - Int64(reply.data.count)
            else { return false }
            transfers[id]?.reply?.data.append(data)
            return true
        }
        if !accepted {
            finish(id, with: .failure(BufferedPlaybackError.invalidRange))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error = error as? URLError, transfer.retainPartial, Self.isTransient(error),
           let reply = transfer.reply, !reply.data.isEmpty {
            transfer.finish.resume(throwing: InterruptedReply(reply: reply, error: error))
        } else if let error {
            transfer.finish.resume(throwing: error)
        } else if let reply = transfer.reply,
                  Int64(reply.data.count) == min(transfer.range.upperBound, reply.length) - transfer.range.lowerBound {
            transfer.finish.resume(returning: reply)
        } else {
            transfer.finish.resume(throwing: BufferedPlaybackError.invalidRange)
        }
    }

    static func isTransient(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet].contains(error.code)
    }

    private func finish(_ id: Int, with result: Result<Reply, Error>) {
        lock.withLock { transfers.removeValue(forKey: id) }?.finish.resume(with: result)
    }

    private static func sha256Digest(in header: String?) -> String? {
        for component in header?.split(separator: ",") ?? [] {
            let field = component.trimmingCharacters(in: .whitespaces)
            guard field.hasPrefix("sha-256=:"), let end = field.dropFirst(9).firstIndex(of: ":"),
                  let digest = Data(base64Encoded: String(field[field.index(field.startIndex, offsetBy: 9)..<end])),
                  digest.count == 32 else { continue }
            return digest.base64EncodedString()
        }
        return nil
    }
}

struct BufferedMediaOrigin: Sendable {
    let url: URL
    let serverID: String
    let name: String
    let route: String?
    let report: PlaybackReport.Sender?
    var authorization: String? = nil
}

actor BufferedMediaBuffer {
    private struct File: Sendable {
        let origin: BufferedMediaOrigin
        let length: Int64
        let contentType: String
        let etag: String?
        let digest: String?

        func fetch(_ range: Range<Int64>) async throws -> Data {
            let result = try await MediaRangeTransport.shared.fetch(range, at: origin.url, authorization: origin.authorization)
            guard result.length == length,
                  etag == nil || result.etag == etag,
                  digest == nil || result.digest == nil || result.digest == digest else {
                throw BufferedPlaybackError.changedFile
            }
            return result.data
        }

        static func inspect(_ origin: BufferedMediaOrigin) async throws -> Self {
            let head = try await MediaRangeTransport.shared.fetch(0..<16, at: origin.url, authorization: origin.authorization)
            guard head.data.count == 16, head.data[4..<8] == Data("ftyp".utf8) else {
                throw BufferedPlaybackError.unsupported
            }
            let type = head.data[8..<12] == Data("qt  ".utf8) ? UTType.quickTimeMovie : UTType.mpeg4Movie
            return Self(origin: origin, length: head.length, contentType: type.identifier, etag: head.etag,
                        digest: head.digest)
        }

        func fingerprint() async throws -> [SHA256.Digest] {
            // QuickTime/MP4 movie metadata contains the track formats, edit lists,
            // sample timings and byte offsets. Reject fragmented or unusual layouts.
            var offset: Int64 = 0
            var index: Range<Int64>?
            var payload: Range<Int64>?
            for _ in 0..<64 {
                guard offset < length else { break }
                let head = try await fetch(offset..<(offset + min(16, length - offset)))
                guard head.count >= 8 else { throw BufferedPlaybackError.unsupported }
                let shortSize = head.prefix(4).reduce(Int64(0)) { ($0 << 8) | Int64($1) }
                var size = shortSize
                var headerSize: Int64 = 8
                if shortSize == 1 {
                    guard head.count >= 16, head[8] < 128 else { throw BufferedPlaybackError.unsupported }
                    size = head[8..<16].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
                    headerSize = 16
                } else if shortSize == 0 {
                    size = length - offset
                }
                guard size >= headerSize, size <= length - offset else { throw BufferedPlaybackError.unsupported }
                switch String(decoding: head[4..<8], as: UTF8.self) {
                case "moov":
                    guard index == nil, size <= 8 * 1024 * 1024 else { throw BufferedPlaybackError.unsupported }
                    index = offset..<(offset + size)
                case "mdat":
                    guard payload == nil else { throw BufferedPlaybackError.unsupported }
                    payload = (offset + headerSize)..<(offset + size)
                case "moof": throw BufferedPlaybackError.unsupported
                default: break
                }
                offset += size
            }

            guard offset == length, let index, let payload, !payload.isEmpty else { throw BufferedPlaybackError.unsupported }
            var hash = SHA256()
            var page = index.lowerBound
            while page < index.upperBound {
                let end = page + min(BufferedMediaBuffer.pageSize, index.upperBound - page)
                hash.update(data: try await fetch(page..<end))
                page = end
            }
            var result = [hash.finalize()]
            let length = payload.upperBound - payload.lowerBound
            let sampleSize = min(Int64(64 * 1024), length)
            for offset in [payload.lowerBound, payload.lowerBound + (length - sampleSize) / 2, payload.upperBound - sampleSize] {
                result.append(SHA256.hash(data: try await fetch(offset..<(offset + sampleSize))))
            }
            return result
        }
    }

    fileprivate static let pageSize: Int64 = 512 * 1024
    private let primary: BufferedMediaOrigin
    private let candidates: [PlaybackSource]
    private let didSwitch: @Sendable (BufferedMediaOrigin) async -> Void
    private var initial: Task<File, Error>?
    private var primaryFingerprint: Task<[SHA256.Digest], Error>?
    private var active: File?
    private var standby: Task<File, Error>?
    private var standbyGeneration = 0
    private var attempted = 0
    private var testedServers = Set<String>()
    private var pages: [Int64: Data] = [:]
    private var order: [Int64] = []
    private var requests: [Int64: Task<Data, Error>] = [:]
    private var stopped = false

    init(primary: BufferedMediaOrigin, candidates: [PlaybackSource],
         didSwitch: @escaping @Sendable (BufferedMediaOrigin) async -> Void) {
        self.primary = primary
        self.candidates = candidates
        self.didSwitch = didSwitch
    }

    func information() async throws -> (length: Int64, contentType: String) {
        let file = try await initialFile()
        return (file.length, file.contentType)
    }

    private func initialFile() async throws -> File {
        guard !stopped else { throw CancellationError() }
        if initial == nil {
            let primary = self.primary
            initial = Task { try await File.inspect(primary) }
        }
        guard let initial else { throw CancellationError() }
        let file = try await initial.value
        guard !stopped else { throw CancellationError() }
        if active == nil {
            active = file
            if file.digest == nil {
                primaryFingerprint = Task { try await file.fingerprint() }
            }
            warmStandby()
        }
        return file
    }

    private func warmStandby() {
        guard !stopped, standby == nil, attempted < candidates.count else { return }
        standbyGeneration += 1
        standby = Task { try await self.findStandby() }
    }

    private func findStandby() async throws -> File {
        let original = try await initialFile()
        while attempted < candidates.count {
            try Task.checkCancellation()
            let candidate = candidates[attempted]
            attempted += 1
            guard testedServers.insert(candidate.serverID).inserted else { continue }
            do {
                let clip = try await candidate.load()
                guard let direct = clip.streams.first(where: { $0.mode == .original }), direct.url.scheme == "https" else { continue }
                let origin = BufferedMediaOrigin(url: direct.url, serverID: candidate.serverID, name: clip.source,
                                                 route: direct.route, report: direct.report)
                let file = try await File.inspect(origin)
                guard file.length == original.length, file.contentType == original.contentType else { continue }
                if let originalDigest = original.digest, let mirrorDigest = file.digest {
                    if originalDigest == mirrorDigest { return file }
                    continue
                }
                if primaryFingerprint == nil {
                    primaryFingerprint = Task { try await original.fingerprint() }
                }
                guard let primaryFingerprint else { throw CancellationError() }
                let expected = try await primaryFingerprint.value
                if try await file.fingerprint() == expected { return file }
            } catch {
                try Task.checkCancellation()
            }
        }
        throw BufferedPlaybackError.changedFile
    }

    func bytes(from offset: Int64, until end: Int64) async throws -> Data {
        let file = try await initialFile()
        let pageStart = offset / Self.pageSize * Self.pageSize
        guard offset >= 0, offset < file.length, end > offset else { return Data() }

        let data: Data
        if let stored = pages[pageStart] {
            data = stored
        } else if let request = requests[pageStart] {
            data = try await request.value
        } else {
            let range = pageStart..<(pageStart + min(Self.pageSize, file.length - pageStart))
            let request = Task { try await self.read(range) }
            requests[pageStart] = request
            defer { requests[pageStart] = nil }
            data = try await request.value
            guard !stopped else { throw CancellationError() }
            pages[pageStart] = data
            order.append(pageStart)
            if order.count > 32 {
                pages.removeValue(forKey: order.removeFirst())
            }
        }
        try Task.checkCancellation()
        return data.subdata(in: Int(offset - pageStart)..<Int(min(end - pageStart, Int64(data.count))))
    }

    private func read(_ range: Range<Int64>) async throws -> Data {
        while !stopped, let file = active {
            try Task.checkCancellation()
            do {
                return try await file.fetch(range)
            } catch {
                try Task.checkCancellation()
                guard active?.origin.serverID == file.origin.serverID else { continue }
                guard try await replace(file, at: range.lowerBound) else { throw error }
            }
        }
        throw CancellationError()
    }

    private func replace(_ failed: File, at offset: Int64) async throws -> Bool {
        while let standby {
            let generation = standbyGeneration
            let result = await standby.result
            try Task.checkCancellation()
            guard active?.origin.serverID == failed.origin.serverID else { return true }
            guard generation == standbyGeneration else { continue }
            guard let next = try? result.get() else { return false }
            if let previous = pages[offset - Self.pageSize] {
                let boundary = previous.suffix(4096)
                let matches = try? await next.fetch((offset - Int64(boundary.count))..<offset) == boundary
                try Task.checkCancellation()
                // A concurrent read may already have finished the switch.
                guard active?.origin.serverID == failed.origin.serverID else { return true }
                guard generation == standbyGeneration else { continue }
                if matches != true {
                    self.standby = nil
                    warmStandby()
                    continue
                }
            }
            active = next
            self.standby = nil
            warmStandby()
            await didSwitch(next.origin)
            return true
        }
        return false
    }

    func stop() {
        stopped = true
        initial?.cancel()
        primaryFingerprint?.cancel()
        standby?.cancel()
        for task in requests.values { task.cancel() }
        requests.removeAll()
        pages.removeAll()
        order.removeAll()
    }
}

@MainActor
final class BufferedDirectPlay: NSObject, AVAssetResourceLoaderDelegate {
    private let buffer: BufferedMediaBuffer
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var bufferedAhead = 0.0
    private var bufferMeasuredAt = ContinuousClock.now
    private let forwardTarget = 25.0
    private(set) var openedFile = false
    private(set) var unsupported = false
    private(set) var requestFailed = false

    init(primary: BufferedMediaOrigin, candidates: [PlaybackSource],
         didSwitch: @escaping @Sendable (BufferedMediaOrigin) async -> Void) {
        buffer = BufferedMediaBuffer(primary: primary, candidates: candidates, didSwitch: didSwitch)
    }

    func makeItem() -> AVPlayerItem {
        let asset = AVURLAsset(url: URL(string: "rift-direct://playback/movie.mp4")!)
        asset.resourceLoader.setDelegate(self, queue: .main)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = forwardTarget
        return item
    }

    nonisolated func resourceLoader(_ loader: AVAssetResourceLoader,
                                    shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        MainActor.assumeIsolated { load(request) }
    }

    nonisolated func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        MainActor.assumeIsolated { requests.removeValue(forKey: ObjectIdentifier(request))?.cancel() }
    }

    private func load(_ request: AVAssetResourceLoadingRequest) -> Bool {
        let id = ObjectIdentifier(request)
        requests[id] = Task {
            defer { requests[id] = nil }
            do {
                let file = try await buffer.information()
                try Task.checkCancellation()
                openedFile = true
                if let info = request.contentInformationRequest {
                    info.contentType = file.contentType
                    info.contentLength = file.length
                    info.isByteRangeAccessSupported = true
                }
                if let data = request.dataRequest {
                    var offset = max(data.currentOffset, data.requestedOffset)
                    let available = max(0, file.length - data.requestedOffset)
                    let end = data.requestsAllDataToEndOfResource ? file.length :
                        data.requestedOffset + min(available, Int64(data.requestedLength))
                    while offset < end {
                        if data.requestsAllDataToEndOfResource {
                            // AVPlayer can issue open-ended reads. Pace those when
                            // the player already has a healthy forward buffer.
                            while bufferedAhead >= forwardTarget && .now - bufferMeasuredAt < .seconds(3) {
                                try await Task.sleep(for: .milliseconds(200))
                            }
                        }
                        let chunk = try await buffer.bytes(from: offset, until: end)
                        try Task.checkCancellation()
                        guard !chunk.isEmpty else { throw BufferedPlaybackError.invalidRange }
                        data.respond(with: chunk)
                        offset += Int64(chunk.count)
                    }
                }
                request.finishLoading()
            } catch {
                guard !Task.isCancelled else { return }
                requestFailed = true
                if !openedFile {
                    switch error {
                    case BufferedPlaybackError.unsupported, BufferedPlaybackError.invalidRange: unsupported = true
                    default: break
                    }
                }
                request.finishLoading(with: error)
            }
        }
        return true
    }

    func measureBuffer(for item: AVPlayerItem, at time: CMTime) {
        bufferMeasuredAt = .now
        let position = time.seconds
        guard position.isFinite else {
            bufferedAhead = 0
            return
        }
        bufferedAhead = item.loadedTimeRanges.map(\.timeRangeValue)
            .filter { $0.containsTime(time) }
            .map { $0.end.seconds - position }
            .filter { $0.isFinite }
            .max() ?? 0
    }

    func stop() {
        for request in requests.values { request.cancel() }
        requests.removeAll()
        Task { [buffer] in await buffer.stop() }
    }
}
