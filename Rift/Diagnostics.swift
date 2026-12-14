import AVFoundation
import OSLog
import SwiftUI
#if os(iOS)
import MetricKit
#elseif os(tvOS)
import CoreImage.CIFilterBuiltins
#endif

struct DiagnosticExplanation {
    let number: Int
    let title: String
    let description: String
    let nextStep: String

    init(_ number: Int, _ title: String, _ description: String, _ nextStep: String) {
        self.number = number
        self.title = title
        self.description = description
        self.nextStep = nextStep
    }

    var code: String { "RIFT-\(number)" }
}

enum DiagnosticOperation: String, Codable, Sendable {
    case readCredentials = "Read saved sign-in"
    case saveCredentials = "Save sign-in"
    case removeCredentials = "Remove saved sign-in"
    case loadLibraryPreferences = "Load library preferences"
    case saveLibraryPreferences = "Save library preferences"
    case loadLibraryBrowsing = "Load library filters and sorting"
    case saveLibraryBrowsing = "Save library filters and sorting"
    case loadJoinedLibraries = "Load joined libraries"
    case saveJoinedLibraries = "Save joined libraries"
    case loadHomeLayout = "Load Home layout"
    case saveHomeLayout = "Save Home layout"
    case loadWatchlist = "Load watchlist"
    case saveWatchlist = "Save watchlist"
    case loadWatchHistory = "Load watch history"
    case saveWatchHistory = "Save watch history"
    case encodeMediaRequest = "Build media request"
    case startDevicePairing = "Start nearby device pairing"
    case transferSetup = "Copy setup using Device Sync"
    case exportSetup = "Prepare Device Sync transfer"
    case decodeSetupTransfer = "Read Device Sync transfer"
    case importSetup = "Apply Device Sync transfer"
    case restoreSetup = "Restore settings after Device Sync failed"
    case cacheTrailer = "Cache trailer on device"
    case resetApp = "Reset Rift"
    case openPlayer = "Open video player"
    case playbackFailed = "On-device playback failure"
    case createSupportDraft = "Prepare support email"
    case loadDiagnostics = "Load saved diagnostics"
    case appCrash = "Rift crashed"
    case appHang = "Rift became unresponsive"
    case excessiveCPU = "Rift exceeded the CPU usage limit"
    case excessiveDiskWrites = "Rift exceeded the disk write limit"
    case excessiveMemory = "Rift exceeded the memory usage limit"
    case slowLaunch = "Rift took too long to start"
}

struct DiagnosticFailure: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case localOperationFailed = "On-device operation failed"
        case encodingFailed = "Rift could not encode its data"
        case decodingFailed = "Rift could not decode its saved or transferred data"
        case invalidStoredValue = "A saved sign-in had an unexpected format"
        case keychainRead = "Keychain read failed"
        case keychainWrite = "Keychain update failed"
        case keychainRemove = "Keychain removal failed"
        case invalidSetup = "Rift generated or received invalid setup data"
        case setupTooLarge = "Setup exceeded Rift’s transfer size limit"
        case invalidPlayerState = "No stream was available at the player’s selected index"
        case mediaServicesReset = "The device’s media services were reset"
        case playbackResourceUnavailable = "The player ran out of an on-device resource"
        case playbackFileAccessDenied = "The player could not access a local file"
        case qrGenerationFailed = "Rift could not generate the email QR code"
        case detectedBySystem = "Detected by the operating system"
        case setupTimedOut = "Device Sync timed out"
        case setupInterrupted = "Device Sync was interrupted"
        case setupRejected = "Apple TV rejected the setup transfer"
        case setupIncompatible = "Device Sync setup version is unsupported"

        func explanation(for operation: DiagnosticOperation) -> DiagnosticExplanation {
            switch self {
            case .localOperationFailed:
                if operation == .startDevicePairing {
                    return .init(1016, "Nearby pairing couldn’t start", "Rift couldn’t make this device available to Apple TV.", "Put both devices on the same network, reopen Device Sync, and choose Allow Transfer again.")
                }
                return .init(1001, "Rift couldn’t complete an action", "An action failed on this device. The activity shows what Rift was trying to do.", "Reopen Rift and retry the action. If it fails again, report this error.")
            case .encodingFailed:
                return .init(1002, "Rift couldn’t prepare data", "Rift couldn’t put settings, a setup transfer, or a request into the format it needs.", "Retry the activity shown. If it fails again, report this error.")
            case .decodingFailed:
                return .init(1003, "Rift couldn’t read its data", "Saved or transferred information was in a format Rift couldn’t read.", "For Device Sync, update Rift on both devices and send again. For a saved setting, reopen Rift and check the affected setting.")
            case .invalidStoredValue:
                return .init(1004, "Saved sign-in is unreadable", "The saved sign-in on this device is in an unexpected format.", "Open Settings → Servers and connect the affected account again.")
            case .keychainRead:
                return .init(1005, "Saved sign-in couldn’t be read", "Rift couldn’t retrieve the sign-in from this device’s secure storage.", "Unlock the device and reopen Rift. If needed, connect the affected account again.")
            case .keychainWrite:
                return .init(1006, "Sign-in couldn’t be saved", "Rift couldn’t save the sign-in in this device’s secure storage.", "Unlock the device and retry sign-in. Update Rift and report this code if saving still fails.")
            case .keychainRemove:
                return .init(1007, "Saved sign-in couldn’t be removed", "Rift couldn’t delete a sign-in from this device’s secure storage.", "Unlock the device, reopen Rift, and try the removal again.")
            case .invalidSetup:
                return .init(1008, "Setup transfer is invalid", "Rift couldn’t validate the setup being copied.", "Check that the source device can open its libraries, then send setup again.")
            case .setupTooLarge:
                return .init(1009, "Setup is too large to copy", "The setup exceeds Rift’s Device Sync transfer limit.", "Set up the destination device manually by connecting the servers and choosing libraries there.")
            case .invalidPlayerState:
                return .init(1010, "No stream was ready to play", "Rift’s player had no stream ready when playback was requested.", "Reopen the title and try again. If available, choose another server.")
            case .mediaServicesReset:
                return .init(1011, "Device playback services restarted", "The operating system reset the media services Rift uses for playback.", "Start playback again. Restart the device if the error keeps returning.")
            case .playbackResourceUnavailable:
                return .init(1012, "Device couldn’t supply a playback resource", "The device ran out of a resource or its video decoder was temporarily unavailable.", "Check available storage, close other playback apps, and retry.")
            case .playbackFileAccessDenied:
                return .init(1013, "Player couldn’t open a local file", "The device denied Rift’s player access to a file needed for playback.", "Reopen the title and retry. If a downloaded copy fails, try streaming the title.")
            case .qrGenerationFailed:
                return .init(1014, "Support email QR code couldn’t be made", "Rift couldn’t create the QR code for the support email draft.", "Email Rift Support from another device and include the original error code.")
            case .detectedBySystem:
                return operation.systemExplanation
            case .setupTimedOut:
                return .init(1017, "Device Sync timed out", "The other device didn’t connect or finish sending setup in time.", "Keep Device Sync open on both devices and start the transfer again.")
            case .setupInterrupted:
                return .init(1018, "Device Sync lost its connection", "The nearby connection closed before setup finished copying.", "Keep both devices on the same network and retry with Device Sync open on both.")
            case .setupRejected:
                return .init(1019, "Apple TV couldn’t apply setup", "Apple TV received the transfer but couldn’t save it.", "Check Diagnostics on Apple TV for the underlying error, then retry.")
            case .setupIncompatible:
                return .init(1020, "Setup versions don’t match", "The destination device doesn’t support this version of the setup transfer.", "Update Rift on both devices and send setup again.")
            }
        }
    }

    struct Code: Codable, Equatable, Sendable {
        enum Domain: String, Codable, Sendable {
            case avFoundation = "AVFoundationErrorDomain"
            case osStatus = "NSOSStatusErrorDomain"
            case posix = "NSPOSIXErrorDomain"
            case cocoa = "NSCocoaErrorDomain"
            case signal = "Signal"
        }

        let domain: Domain
        let value: Int

        var description: String { "\(domain.rawValue) \(value)" }
    }

    let reason: Reason
    let code: Code?
}

private extension DiagnosticOperation {
    var systemExplanation: DiagnosticExplanation {
        switch self {
        case .appCrash:
            return .init(1031, "Rift closed unexpectedly", "The operating system reported that Rift crashed.", "Reopen Rift. If it happens again, report what you were doing just before it closed.")
        case .appHang:
            return .init(1032, "Rift stopped responding", "The operating system reported that Rift was unresponsive.", "Reopen Rift and report which screen stopped responding if it happens again.")
        case .excessiveCPU:
            return .init(1033, "Rift used too much processing power", "The operating system flagged high processor usage.", "Reopen Rift and report which action was running if it happens again.")
        case .excessiveDiskWrites:
            return .init(1034, "Rift wrote too much data to storage", "The operating system flagged unusually heavy storage activity.", "Reopen Rift and report which action was running if it happens again.")
        case .excessiveMemory:
            return .init(1035, "Rift used too much memory", "The operating system flagged high memory usage.", "Reopen Rift and report what was open if it happens again.")
        case .slowLaunch:
            return .init(1036, "Rift took too long to open", "The operating system flagged a slow launch.", "If it keeps happening, report how long Rift takes to open.")
        default:
            return .init(1015, "Device reported a Rift error", "The operating system detected an issue while Rift was running.", "Report the activity and any symptoms you noticed if it happens again.")
        }
    }
}

struct DiagnosticEntry: Identifiable, Codable {
    let id: UUID
    var date: Date
    let operation: DiagnosticOperation
    let failure: DiagnosticFailure
    let playbackMode: Clip.Stream.Mode?
    var durationSeconds: Double?
    var count: Int

    func matches(_ other: Self) -> Bool {
        operation == other.operation && failure == other.failure && playbackMode == other.playbackMode
    }

    var explanation: DiagnosticExplanation { failure.reason.explanation(for: operation) }

    var report: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if os(tvOS)
        let platform = "tvOS"
        #elseif targetEnvironment(macCatalyst)
        let platform = "macOS"
        #else
        let platform = "iOS/iPadOS"
        #endif
        var lines = [
            "Reported by Rift \(version) (\(build)) on \(platform) \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "\(explanation.code) · \(explanation.title)",
            "Activity: \(operation.rawValue)",
            explanation.description,
            "Last seen: \(date.ISO8601Format())",
            "Occurrences: \(count)"
        ]
        if let code = failure.code { lines.append("System detail: \(code.description)") }
        if let playbackMode { lines.append("Playback mode: \(playbackMode.rawValue)") }
        if let durationSeconds {
            lines.append("Duration: \(String(format: "%.1f", durationSeconds)) s")
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor
@Observable
final class RiftDiagnostics {
    static let shared = RiftDiagnostics()

    private(set) var entries: [DiagnosticEntry] = []
    private let defaults: UserDefaults
    private let key = "riftDiagnosticEntries.v3"
    private let capacity = 150

    // The previous format mixed local and server errors. Only a known local Keychain failure is recoverable.
    private struct PreviousEntry: Decodable {
        struct Failure: Decodable {
            struct Code: Decodable {
                let domain: String
                let value: Int
            }

            let reason: String?
            let code: Code?
        }

        let id: UUID
        let date: Date
        let operation: String
        let failure: Failure
        let count: Int
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let previousKey = "riftDiagnosticEntries.v2"
        defer {
            defaults.removeObject(forKey: previousKey)
            defaults.removeObject(forKey: "riftDiagnosticEntries.v1")
        }
        if let data = defaults.data(forKey: key) {
            do {
                entries = Array(try JSONDecoder().decode([DiagnosticEntry].self, from: data).prefix(capacity))
            } catch {
                record(.loadDiagnostics, reason: .decodingFailed)
            }
        } else if let data = defaults.data(forKey: previousKey),
                  let saved = try? JSONDecoder().decode([PreviousEntry].self, from: data) {
            entries = Array(saved.lazy.compactMap { entry -> DiagnosticEntry? in
                guard entry.operation == "Plex pairing", entry.failure.reason == "Keychain update failed",
                      let code = entry.failure.code, code.domain == "NSOSStatusErrorDomain" else { return nil }
                return DiagnosticEntry(id: entry.id, date: entry.date, operation: .saveCredentials,
                                       failure: DiagnosticFailure(reason: .keychainWrite,
                                                                  code: .init(domain: .osStatus, value: code.value)),
                                       playbackMode: nil, durationSeconds: nil, count: entry.count)
            }.prefix(capacity))
            persist()
        }
    }

    // Call only from code that owns the failing operation. Never attach arbitrary error text or user info.
    func record(_ operation: DiagnosticOperation, reason: DiagnosticFailure.Reason,
                code: DiagnosticFailure.Code? = nil, playbackMode: Clip.Stream.Mode? = nil,
                durationSeconds: Double? = nil) {
        let now = Date.now
        let safeDuration = durationSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        var entry = DiagnosticEntry(id: UUID(), date: now, operation: operation,
                                    failure: DiagnosticFailure(reason: reason, code: code), playbackMode: playbackMode,
                                    durationSeconds: safeDuration, count: 1)
        if let index = entries.prefix(12).firstIndex(where: {
            let age = now.timeIntervalSince($0.date)
            return age >= 0 && age < 12 && entry.matches($0)
        }) {
            var previous = entries.remove(at: index)
            previous.date = now
            previous.durationSeconds = entry.durationSeconds
            previous.count += 1
            entry = previous
        }
        entries.insert(entry, at: 0)
        if entries.count > capacity { entries.removeLast(entries.count - capacity) }
        persist()
    }

    func recordLocalError(_ operation: DiagnosticOperation, error: Error) {
        guard !(error is CancellationError) else { return }
        let error = error as NSError
        guard error.domain != NSURLErrorDomain else { return }
        let domain = DiagnosticFailure.Code.Domain(rawValue: error.domain)
        let code = domain.flatMap { $0 == .signal ? nil : DiagnosticFailure.Code(domain: $0, value: error.code) }
        record(operation, reason: .localOperationFailed, code: code)
    }

    func recordKeychain(_ operation: DiagnosticOperation, reason: DiagnosticFailure.Reason, status: OSStatus) {
        record(operation, reason: reason, code: .init(domain: .osStatus, value: Int(status)))
    }

    func recordLocalPlaybackFailure(_ error: Error, mode: Clip.Stream.Mode) -> Bool {
        // Only accept AVPlayer codes that describe an on-device failure.
        let error = error as NSError
        guard error.domain == AVFoundationErrorDomain else { return false }
        let reason: DiagnosticFailure.Reason
        switch error.code {
        case AVError.Code.mediaServicesWereReset.rawValue:
            reason = .mediaServicesReset
        case AVError.Code.outOfMemory.rawValue, AVError.Code.diskFull.rawValue,
             AVError.Code.decoderTemporarilyUnavailable.rawValue:
            reason = .playbackResourceUnavailable
        case AVError.Code.sandboxExtensionDenied.rawValue:
            reason = .playbackFileAccessDenied
        default:
            return false
        }
        record(.playbackFailed, reason: reason,
               code: .init(domain: .avFoundation, value: error.code), playbackMode: mode)
        return true
    }

    func decodeSaved<Value: Decodable>(_ type: Value.Type, from data: Data?,
                                       operation: DiagnosticOperation) -> Value? {
        guard let data else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            record(operation, reason: .decodingFailed)
            return nil
        }
    }

    func encodeSaved<Value: Encodable>(_ value: Value, operation: DiagnosticOperation) -> Data? {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            record(operation, reason: .encodingFailed)
            return nil
        }
    }

    func clear() {
        entries = []
        defaults.removeObject(forKey: key)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }
}

#if os(iOS)
@MainActor
enum RiftSystemDiagnostics {
    static func start() {
        if #available(iOS 27, macCatalyst 27, *) {
            Task {
                let manager = MetricManager()
                for await report in manager.diagnosticReports {
                    switch report.result {
                    case .crash(let crash): recordCrash(signal: crash.signal)
                    case .hang(let hang): record(.appHang, seconds: hang.hangDuration.converted(to: .seconds).value)
                    case .cpuException: record(.excessiveCPU)
                    case .diskWriteException: record(.excessiveDiskWrites)
                    case .appLaunch: record(.slowLaunch)
                    #if !targetEnvironment(macCatalyst)
                    case .memoryException: record(.excessiveMemory)
                    #endif
                    @unknown default: break
                    }
                }
            }
        } else {
            MXMetricManager.shared.add(LegacySystemDiagnostics.shared)
        }
    }

    fileprivate static func recordCrash(signal: Int?) {
        let code = signal.flatMap { (1...31).contains($0) ? DiagnosticFailure.Code(domain: .signal, value: $0) : nil }
        RiftDiagnostics.shared.record(.appCrash, reason: .detectedBySystem, code: code)
    }

    fileprivate static func record(_ operation: DiagnosticOperation, seconds: Double? = nil) {
        RiftDiagnostics.shared.record(operation, reason: .detectedBySystem, durationSeconds: seconds)
    }
}

private final class LegacySystemDiagnostics: NSObject, MXMetricManagerSubscriber, Sendable {
    static let shared = LegacySystemDiagnostics()

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        // Reduce every report to fixed categories and non-identifying numbers before crossing to the main actor.
        for payload in payloads {
            let signals = (payload.crashDiagnostics ?? []).map { $0.signal?.intValue }
            let hangs = (payload.hangDiagnostics ?? []).map { $0.hangDuration.converted(to: .seconds).value }
            let cpuCount = payload.cpuExceptionDiagnostics?.count ?? 0
            let diskCount = payload.diskWriteExceptionDiagnostics?.count ?? 0
            let launchCount = payload.appLaunchDiagnostics?.count ?? 0
            Task { @MainActor in
                for signal in signals { RiftSystemDiagnostics.recordCrash(signal: signal) }
                for duration in hangs { RiftSystemDiagnostics.record(.appHang, seconds: duration) }
                for _ in 0..<cpuCount { RiftSystemDiagnostics.record(.excessiveCPU) }
                for _ in 0..<diskCount { RiftSystemDiagnostics.record(.excessiveDiskWrites) }
                for _ in 0..<launchCount { RiftSystemDiagnostics.record(.slowLaunch) }
            }
        }
    }
}
#endif

struct DiagnosticEmail {
    static let recipient = "appsupport@lonewolf-apps.co.uk"
    static let subject = "Rift bug report"

    let entry: DiagnosticEntry
    var name = ""
    var replyEmail = ""
    var context = ""
    var consent = false

    var hasContactAndContext: Bool {
        let emailParts = replyEmail.trimmed.split(separator: "@", omittingEmptySubsequences: false)
        return !name.trimmed.isEmpty && !context.trimmed.isEmpty &&
            emailParts.count == 2 && emailParts.allSatisfy { !$0.isEmpty } &&
            !replyEmail.trimmed.contains(where: \.isWhitespace)
    }

    var body: String? {
        guard consent else { return nil }
        return """
        Hello Rift Support,

        I'd like to report a bug in Rift.

        Name: \(name.trimmed)
        Reply email: \(replyEmail.trimmed)
        What I was doing:
        \(context.trimmed)

        Selected error log
        \(entry.report)
        """
    }

    var url: URL? {
        guard let body else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = Self.recipient
        // Use URI encoding for all values, including + in reply addresses and any & in the user's notes.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let mailBody = body.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        guard let subject = Self.subject.addingPercentEncoding(withAllowedCharacters: unreserved),
              let encodedBody = mailBody.addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        components.percentEncodedQuery = "subject=\(subject)&body=\(encodedBody)"
        return components.url
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

@MainActor
@Observable
final class PlaybackLog {
    struct Source: Sendable {
        let provider: MediaProvider
        let container: String?
        let video: String?
        let width: Int?
        let height: Int?
        let defaultAudio: Int?
        let eligibility: LocalMKVPlayback.Eligibility
    }

    struct Entry: Codable, Identifiable {
        let id: UUID
        let date: Date
        let session: String
        let event: Event
        let mode: Clip.Stream.Mode?
        let details: String

        var reportLine: String {
            let timestamp = date.ISO8601Format(.init(includingFractionalSeconds: true))
            return [timestamp, session, event.explanation?.code, event.rawValue, mode?.rawValue, details.isEmpty ? nil : details]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    enum Event: String, Codable {
        case opening = "Opening"
        case playing = "Playing"
        case outputTracks = "Output tracks"
        case buffering = "Buffering"
        case bufferingEnded = "Buffering ended"
        case rangeRecovered = "Range read recovered"
        case sourceSelected = "Playback source selected"
        case streamMetrics = "Stream metrics"
        case seek = "Seek"
        case trackChanged = "Track changed"
        case fallback = "Fallback"
        case failed = "Failed"
        case stopped = "Stopped"
        case serverCheckIn = "Server check-in"
        case serverCheckInFailed = "Server check-in failed"
        case settingsRejected = "Settings rejected"

        var explanation: DiagnosticExplanation? {
            switch self {
            case .failed:
                return .init(3001, "Playback stopped or couldn’t start", "The player hit a problem while opening, buffering, or reading the video.", "Check Rift App Errors or Media Server Errors around the same time for the cause. If playback didn’t recover, retry or choose another source.")
            case .serverCheckInFailed:
                return .init(3002, "Playback update didn’t reach the server", "Rift couldn’t send the server an update about this playback session.", "Check the server connection. If the resume position looks wrong, refresh the library after reconnecting.")
            case .settingsRejected:
                return .init(3003, "Playback setting couldn’t be applied", "The selected quality, audio, or subtitle setting couldn’t be used for this stream.", "Try the automatic option, a different track, or another copy of the title.")
            default:
                return nil
            }
        }
    }

    static let shared = PlaybackLog(fileURL: URL.cachesDirectory.appendingPathComponent("RiftPlaybackLog.json"))
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "lonewolf.rift", category: "Playback")

    private let fileURL: URL
    private let limit = 120
    private(set) var entries: [Entry] = []

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let bytes = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([Entry].self, from: bytes) {
            entries = Array(saved.suffix(limit))
        }
    }

    func record(_ event: Event, session: UUID, mode: Clip.Stream.Mode?, details: String = "") {
        let entry = Entry(id: UUID(), date: .now, session: String(session.uuidString.prefix(8)),
                          event: event, mode: mode, details: details)
        entries.append(entry)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        if let bytes = try? JSONEncoder().encode(entries) { try? bytes.write(to: fileURL, options: .atomic) }
        Self.logger.info("\(entry.reportLine, privacy: .public)")
    }

    func clear() {
        entries = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    var report: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if os(tvOS)
        let platform = "tvOS"
        #elseif targetEnvironment(macCatalyst)
        let platform = "macOS"
        #else
        let platform = "iOS/iPadOS"
        #endif
        let header = "Rift \(version) (\(build)) · \(platform) \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return ([header, "On-device repackager \(LocalMKVPlayback.available ? "enabled" : "disabled")"] +
                entries.map(\.reportLine)).joined(separator: "\n")
    }

    // Codec/container identifiers only. Nothing from a URL, file name or display title goes in the report.
    nonisolated static func formatCode(_ value: String?) -> String? {
        guard let code = value?.lowercased() else { return nil }
        switch code {
        case "mkv", "matroska", "webm", "mp4", "fmp4", "mov", "m4v", "avi", "ts", "m2ts", "mpegts", "ogg",
             "h264", "avc1", "avc3", "h265", "hevc", "hvc1", "hev1", "dvh1", "dvhe",
             "av1", "av01", "vp8", "vp08", "vp9", "vp09", "mpeg2video", "mpeg4", "vc1",
             "aac", "mp4a", "ac3", "ac-3", "eac3", "e-ac-3", "ec-3", "truehd", "mlp", "mlpa",
             "dts", "dca", "dtsc", "dtsh", "dtsl", "dtshd", "dts-hd", "dtshd_ma", "dtsx",
             "opus", "flac", "alac", "mp3", "vorbis", "pcm", "pcm_s16le", "pcm_s24le", "lpcm":
            return code
        default:
            return nil
        }
    }

    static func errorCode(_ error: Error?) -> String? {
        guard let error = error as NSError?,
              [AVFoundationErrorDomain, NSURLErrorDomain, NSOSStatusErrorDomain, NSPOSIXErrorDomain].contains(error.domain)
        else { return nil }
        return "\(error.domain) \(error.code)"
    }
}

struct DiagnosticsScreen: View {
    var showsSettingsBack = false
    @Environment(\.riftTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var diagnostics = RiftDiagnostics.shared
    @State private var selectedError: DiagnosticEntry?
    @State private var showClear = false
    @State private var showMediaServerErrors = false
    @State private var showPlaybackLog = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if showsSettingsBack { SettingsBackButton { dismiss() } }
                Text("Diagnostics").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if !showsSettingsBack { Button("Done") { dismiss() } }
                #if os(tvOS)
                if showsSettingsBack { SettingsCloseButton() }
                #endif
            }
            ViewThatFits(in: .horizontal) {
                HStack { logActions }
                VStack(alignment: .leading) { logActions }
            }
            .buttonStyle(.bordered)
            Text("Rift App Errors").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Select a code to open its reference entry, or select an error to see its details.")
                .foregroundStyle(theme.secondary)
            if diagnostics.entries.isEmpty {
                ContentUnavailableView("No App Errors Logged", systemImage: "checkmark.circle")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(diagnostics.entries) { entry in
                            VStack(alignment: .leading, spacing: 6) {
                                DiagnosticCodeLink(explanation: entry.explanation)
                                Button { selectedError = entry } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(entry.explanation.title).font(.headline)
                                            Text(entry.operation.rawValue).foregroundStyle(theme.secondary)
                                            HStack {
                                                Text(entry.date, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                                                if entry.count > 1 { Text("· \(entry.count) occurrences") }
                                            }
                                            .font(.caption)
                                            .foregroundStyle(theme.secondary)
                                        }
                                        Spacer(minLength: 12)
                                        Image(systemName: "chevron.right").foregroundStyle(theme.secondary)
                                            .accessibilityHidden(true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(.rect)
                                }
                                #if os(iOS)
                                .buttonStyle(.plain)
                                #else
                                .buttonStyle(.card)
                                #endif
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(theme.surface, in: .rect(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.background.ignoresSafeArea())
        .sheet(item: $selectedError) { ErrorReportScreen(entry: $0) }
        .sheet(isPresented: $showMediaServerErrors) { MediaServerErrorsScreen() }
        .sheet(isPresented: $showPlaybackLog) { PlaybackLogScreen() }
        .confirmationDialog("Clear the Rift app log?", isPresented: $showClear, titleVisibility: .visible) {
            Button("Clear App Log", role: .destructive) { diagnostics.clear() }
        }
    }

    @ViewBuilder private var logActions: some View {
        Button("Media Server Errors", systemImage: "server.rack") { showMediaServerErrors = true }
        Button("Playback Log", systemImage: "play.rectangle") { showPlaybackLog = true }
        if !diagnostics.entries.isEmpty {
            Button("Clear App Log", role: .destructive) { showClear = true }
        }
    }
}

struct DiagnosticCodeLink: View {
    let explanation: DiagnosticExplanation
    @Environment(\.riftTheme) private var theme
    @State private var showsReference = false

    var body: some View {
        Button {
            showsReference = true
        } label: {
            Label(explanation.code, systemImage: "book")
                .font(.callout.monospaced().weight(.semibold))
        }
        .buttonStyle(.bordered)
        .tint(theme.accent)
        .accessibilityLabel(explanation.code)
        .accessibilityHint("Opens this entry in the error code reference")
        .sheet(isPresented: $showsReference) {
            SetupHelpScreen(errorCode: explanation.code)
        }
    }
}

struct DiagnosticExplanationView: View {
    let explanation: DiagnosticExplanation
    @Environment(\.riftTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DiagnosticCodeLink(explanation: explanation)
            Text(explanation.title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(explanation.description)
            Text("What to try").font(.subheadline.weight(.semibold)).padding(.top, 4)
            Text(explanation.nextStep).foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PlaybackLogScreen: View {
    @Environment(\.riftTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var log = PlaybackLog.shared
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Playback Log").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
            }
            if log.entries.isEmpty {
                ContentUnavailableView("No Playback Logged", systemImage: "play.rectangle")
            } else {
                HStack {
                    #if os(iOS)
                    ShareLink(item: log.report, subject: Text("Rift Playback Log")) {
                        Label("Share Log", systemImage: "square.and.arrow.up")
                    }
                    #endif
                    Button("Clear Playback Log", role: .destructive) { confirmClear = true }
                }
                .buttonStyle(.bordered)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(log.entries.reversed()) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                if let explanation = entry.event.explanation {
                                    DiagnosticExplanationView(explanation: explanation)
                                } else {
                                    Text(entry.event.rawValue).font(.headline)
                                }
                                Text(entry.details).font(.callout.monospaced()).foregroundStyle(theme.secondary)
                                HStack {
                                    Text(entry.date, format: .dateTime.hour().minute().second())
                                    Text(entry.session)
                                    if let mode = entry.mode { Text(mode.rawValue) }
                                }
                                .font(.caption)
                                .foregroundStyle(theme.secondary)
                            }
                            #if os(tvOS)
                            .focusable(entry.event.explanation == nil)
                            #endif
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.background.ignoresSafeArea())
        .confirmationDialog("Clear the playback log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear Playback Log", role: .destructive) { log.clear() }
        }
    }
}

private struct ErrorReportScreen: View {
    @Environment(\.riftTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var email: DiagnosticEmail

    #if os(iOS)
    @Environment(\.openURL) private var openURL
    @State private var mailUnavailable = false
    @State private var copied = false
    #else
    @State private var showPhoneHandoff = false
    #endif

    init(entry: DiagnosticEntry) {
        _email = State(initialValue: DiagnosticEmail(entry: entry))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Error Details").font(.title.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    DiagnosticExplanationView(explanation: email.entry.explanation)
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Activity", value: email.entry.operation.rawValue)
                        LabeledContent("Last seen") {
                            Text(email.entry.date, format: .dateTime.year().month(.abbreviated).day().hour().minute().second())
                        }
                        LabeledContent("Occurrences", value: email.entry.count.formatted())
                        if let code = email.entry.failure.code {
                            LabeledContent("System detail", value: code.description)
                        }
                        if let mode = email.entry.playbackMode {
                            LabeledContent("Playback mode", value: mode.rawValue)
                        }
                        if let duration = email.entry.durationSeconds {
                            LabeledContent("Duration", value: "\(duration.formatted(.number.precision(.fractionLength(1)))) s")
                        }
                    }
                    .font(.callout)
                    Divider()
                    Text("Report to Rift Support").font(.headline).accessibilityAddTraits(.isHeader)
                    Text("Only the selected Rift app error is included. The log excludes personal details, media and library names, server names, addresses, and locations. The contact details and description you provide are included in your email.")
                    Text("To \(DiagnosticEmail.recipient)").foregroundStyle(theme.secondary)
                    #if os(iOS)
                    reportFields
                    #else
                    Text("Scan the QR code on your phone to open the draft. Add your name, reply email, and what you were doing before you send it. Leave out passwords and other sensitive details.")
                        .foregroundStyle(theme.secondary)
                    #endif
                    Toggle("I agree to include this error log in my support email", isOn: $email.consent)
                    #if os(iOS)
                    Button("Open Email Draft", systemImage: "envelope", action: openDraft)
                        .buttonStyle(.borderedProminent)
                        .disabled(!email.consent || !email.hasContactAndContext)
                    if mailUnavailable {
                        Text("Your email app couldn’t be opened. Copy the report and paste it into an email to \(DiagnosticEmail.recipient).")
                            .foregroundStyle(theme.secondary)
                        Button(copied ? "Report Copied" : "Copy Report", systemImage: "doc.on.doc") {
                            guard email.hasContactAndContext, let body = email.body else { return }
                            UIPasteboard.general.setItems(
                                [["public.utf8-plain-text": body]], options: [.localOnly: true]
                            )
                            copied = true
                        }
                        .disabled(!email.consent || !email.hasContactAndContext)
                    }
                    #else
                    Button("Show Email QR Code", systemImage: "qrcode") {
                        guard email.consent else { return }
                        showPhoneHandoff = true
                    }
                    .disabled(!email.consent)
                    #endif
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.background.ignoresSafeArea())
        #if os(tvOS)
        .sheet(isPresented: $showPhoneHandoff) {
            if let url = email.url {
                DiagnosticPhoneHandoff(url: url)
            }
        }
        #endif
    }

    #if os(iOS)
    private var reportFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Your name", text: $email.name)
                .textContentType(.name)
                .textFieldStyle(.roundedBorder)
            TextField("Reply email", text: $email.replyEmail)
                .textContentType(.emailAddress)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
            TextField("What were you doing when the error occurred?", text: $email.context, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
            Text("Enter the steps leading up to the error. Leave out passwords and other sensitive details.")
                .font(.footnote)
                .foregroundStyle(theme.secondary)
        }
    }

    private func openDraft() {
        guard email.hasContactAndContext else { return }
        guard let url = email.url else {
            if email.consent { mailUnavailable = true }
            return
        }
        copied = false
        openURL(url) { accepted in
            mailUnavailable = !accepted
        }
    }
    #endif
}

#if os(tvOS)
private struct DiagnosticPhoneHandoff: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL

    var body: some View {
        VStack(spacing: 28) {
            Text("Continue on Your Phone").font(.title.bold())
            if let image = qrCode {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 420, height: 420)
                    .padding(28)
                    .background(.white)
                    .accessibilityLabel("QR code for the support email draft")
                Text("Scan with your phone’s camera, then review and send the draft.")
                Text("If the draft doesn’t open, email \(DiagnosticEmail.recipient) with the error shown on the previous screen.")
                    .font(.footnote)
            } else {
                Text("The QR code couldn’t be generated. Email \(DiagnosticEmail.recipient) and include the error shown on the previous screen.")
                    .onAppear { RiftDiagnostics.shared.record(.createSupportDraft, reason: .qrGenerationFailed) }
            }
            Button("Done") { dismiss() }
        }
        .padding(36)
    }

    private var qrCode: CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
#endif
