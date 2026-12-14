import Network
import SwiftUI

#if os(tvOS)
import DeviceDiscoveryUI
#endif

struct RiftSetupSnapshot: Codable, Sendable {
    var version = 1
    let plexToken: String?
    let jellyfin: MediaServerAPI.Account?
    let emby: MediaServerAPI.Account?
    let joinedLibraries: [LinkedLibrary]
    var libraryInclusion: [String: Bool]? = nil
    var defaultServerID: String? = nil
    var serverConnectionOrder: [MediaProvider]? = nil

    func validate() throws {
        guard version == 1 else { throw DeviceSyncError.incompatible }
        let accounts = [jellyfin, emby].compactMap { $0 }
        guard plexToken?.isEmpty != true,
              accounts.allSatisfy({
                  !$0.token.isEmpty && !$0.userID.isEmpty && !$0.serverID.isEmpty &&
                      MediaServerAPI.baseURL($0.base.absoluteString) != nil
              }),
              Set(joinedLibraries.map(\.id)).count == joinedLibraries.count,
              joinedLibraries.allSatisfy({ $0.isAutomatic || $0.canSave }) else {
            throw DeviceSyncError.invalidSetup
        }
    }
}

enum DeviceSyncError: LocalizedError {
    case incompatible, invalidSetup, rejected, incomplete

    var errorDescription: String? {
        switch self {
        case .incompatible: "Update Rift on both devices and try again."
        case .invalidSetup: "Rift couldn’t read the server setup."
        case .rejected: "Apple TV couldn’t save the setup. Check the message on Apple TV."
        case .incomplete: "The transfer was interrupted. Open Device Sync on both devices and try again."
        }
    }
}

enum SetupMessage {
    private static let limit = 512 * 1024

    static func send(_ snapshot: RiftSetupSnapshot, over connection: NWConnection) async throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(snapshot)
        } catch {
            await RiftDiagnostics.shared.record(.exportSetup, reason: .encodingFailed)
            throw error
        }
        guard data.count <= limit else {
            await RiftDiagnostics.shared.record(.exportSetup, reason: .setupTooLarge)
            throw DeviceSyncError.invalidSetup
        }
        var length = UInt32(data.count).bigEndian
        var message = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        message.append(data)
        try await sendBytes(message, over: connection)
        guard try await receiveBytes(1, over: connection) == Data([1]) else { throw DeviceSyncError.rejected }
    }

    static func receive(over connection: NWConnection) async throws -> RiftSetupSnapshot {
        let header = try await receiveBytes(MemoryLayout<UInt32>.size, over: connection)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= limit else {
            await RiftDiagnostics.shared.record(.decodeSetupTransfer, reason: .invalidSetup)
            throw DeviceSyncError.invalidSetup
        }
        let data = try await receiveBytes(length, over: connection)
        do {
            return try JSONDecoder().decode(RiftSetupSnapshot.self, from: data)
        } catch {
            await RiftDiagnostics.shared.record(.decodeSetupTransfer, reason: .decodingFailed)
            throw DeviceSyncError.invalidSetup
        }
    }

    static func acknowledge(_ saved: Bool, over connection: NWConnection) async throws {
        try await sendBytes(Data([saved ? 1 : 0]), over: connection)
    }

    private static func sendBytes(_ data: Data, over connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private static func receiveBytes(_ length: Int, over connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == length { continuation.resume(returning: data) }
                else { continuation.resume(throwing: DeviceSyncError.incomplete) }
            }
        }
    }
}

@MainActor @Observable
private final class DeviceSetupTransfer {
    static let serviceName = "Rift-Device-Setup"

    enum Phase {
        case idle, waiting, readyToSend, transferring, finished, failed(String)
    }

    private(set) var phase = Phase.idle
    private var listener: NWListener?
    private var connection: NWConnection?
    private var timeout: Task<Void, Never>?

    #if os(iOS)
    func startListening() {
        cancel()
        do {
            let listener = try NWListener(using: .applicationService)
            listener.service = NWListener.Service(applicationService: Self.serviceName)
            listener.newConnectionHandler = { [weak self, weak listener] peer in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener, self.connection == nil else {
                        peer.cancel()
                        return
                    }
                    self.listener?.cancel()
                    self.listener = nil
                    self.start(peer) { self.phase = .readyToSend }
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard case .failed = state else { return }
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    self.logFailure(.localOperationFailed, operation: .startDevicePairing)
                }
            }
            self.listener = listener
            phase = .waiting
            armTimeout()
            listener.start(queue: .main)
        } catch {
            RiftDiagnostics.shared.recordLocalError(.startDevicePairing, error: error)
            showFailure(.localOperationFailed, operation: .startDevicePairing)
        }
    }

    func send(from catalog: RiftCatalog) {
        guard case .readyToSend = phase, let connection else { return }
        phase = .transferring
        armTimeout()
        Task {
            do {
                let snapshot = try catalog.setupForTransfer()
                try await SetupMessage.send(snapshot, over: connection)
                if self.connection === connection { finish(.finished) }
            } catch {
                if self.connection === connection { fail(error) }
            }
        }
    }
    #endif

    #if os(tvOS)
    func receive(from endpoint: NWEndpoint, into catalog: RiftCatalog) {
        cancel()
        let connection = NWConnection(to: endpoint, using: .applicationService)
        phase = .waiting
        start(connection) {
            Task {
                do {
                    let snapshot = try await SetupMessage.receive(over: connection)
                    guard self.connection === connection else { return }
                    self.phase = .transferring
                    do {
                        try catalog.importSetup(snapshot)
                    } catch {
                        try? await SetupMessage.acknowledge(false, over: connection)
                        throw error
                    }
                    try? await SetupMessage.acknowledge(true, over: connection)
                    if self.connection === connection { self.finish(.finished) }
                } catch {
                    if self.connection === connection { self.fail(error) }
                }
            }
        }
    }
    #endif

    private func start(_ connection: NWConnection, onReady: @escaping @MainActor () -> Void) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self, let connection, self.connection === connection else { return }
                switch state {
                case .ready:
                    connection.stateUpdateHandler = { [weak self, weak connection] state in
                        guard case .failed = state else { return }
                        Task { @MainActor in
                            guard let self, let connection, self.connection === connection else { return }
                            self.fail(DeviceSyncError.incomplete)
                        }
                    }
                    self.armTimeout()
                    onReady()
                case .failed: self.fail(DeviceSyncError.incomplete)
                default: break
                }
            }
        }
        armTimeout()
        connection.start(queue: .main)
    }

    private func armTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) }
            catch { return }
            self?.logFailure(.setupTimedOut)
        }
    }

    func cancel() { finish(.idle) }

    private func fail(_ error: Error) {
        switch error {
        case DeviceSyncError.incompatible: logFailure(.setupIncompatible)
        case DeviceSyncError.rejected: logFailure(.setupRejected)
        case DeviceSyncError.incomplete, is NWError: logFailure(.setupInterrupted)
        default:
            let message = error is LocalizedError ? error.localizedDescription : DeviceSyncError.incomplete.localizedDescription
            finish(.failed(message))
        }
    }

    private func logFailure(_ reason: DiagnosticFailure.Reason, operation: DiagnosticOperation = .transferSetup) {
        RiftDiagnostics.shared.record(operation, reason: reason)
        showFailure(reason, operation: operation)
    }

    private func showFailure(_ reason: DiagnosticFailure.Reason, operation: DiagnosticOperation) {
        let explanation = reason.explanation(for: operation)
        finish(.failed("\(explanation.code) · \(explanation.title). \(explanation.nextStep)"))
    }

    private func finish(_ phase: Phase) {
        timeout?.cancel()
        timeout = nil
        listener?.cancel()
        listener = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        self.phase = phase
    }
}

struct DeviceSyncControls: View {
    let catalog: RiftCatalog
    var onReceived: (() -> Void)? = nil
    @State private var transfer = DeviceSetupTransfer()
    @Environment(\.riftTheme) private var theme
    #if os(tvOS)
    @Environment(\.devicePickerSupports) private var pickerSupports
    @State private var showingPicker = false
    @State private var selectedEndpoint: NWEndpoint?

    private var descriptor: NWBrowser.Descriptor {
        .applicationService(name: DeviceSetupTransfer.serviceName)
    }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            #if os(tvOS)
            Text("Copy server sign-ins, library selections, joined libraries, and the default server.")
                .foregroundStyle(theme.secondary)
            Text("On your iPhone or iPad, open Settings → Device Sync, or choose Send Setup to Apple TV at the end of setup. Then select Allow Transfer.")
                .foregroundStyle(theme.secondary)
            Text("Use the same local network and Apple Account or Family Sharing.")
                .foregroundStyle(theme.secondary)
            Text("Setup from the other device takes precedence where it overlaps.")
                .foregroundStyle(theme.secondary)
            #else
            Text("Send your server sign-ins, library selections, joined libraries, and default server to Apple TV. Keep Device Sync open on both devices.")
                .foregroundStyle(theme.secondary)
            #endif
            switch transfer.phase {
            case .idle: startButton
            case .waiting:
                #if os(tvOS)
                ProgressView("Waiting for the iPhone or iPad to send its setup…")
                #else
                ProgressView("Waiting for Apple TV…")
                #endif
                cancelButton
            case .readyToSend:
                #if os(iOS)
                Button("Send Setup", systemImage: "arrow.up.right") { transfer.send(from: catalog) }
                    .buttonStyle(.borderedProminent)
                cancelButton
                #endif
            case .transferring:
                ProgressView("Syncing server setup…")
            case .finished:
                Label("Setup synced", systemImage: "checkmark.circle")
                startButton
            case .failed(let message):
                Text(message).foregroundStyle(theme.secondary)
                startButton
            }
        }
        .onDisappear { transfer.cancel() }
        #if os(tvOS)
        .onChange(of: transferFinished) { _, finished in
            if finished { onReceived?() }
        }
        .fullScreenCover(isPresented: $showingPicker, onDismiss: {
            if let selectedEndpoint {
                self.selectedEndpoint = nil
                transfer.receive(from: selectedEndpoint, into: catalog)
            }
        }) {
            DevicePicker(descriptor, onSelect: { endpoint in
                selectedEndpoint = endpoint
                showingPicker = false
            }, label: {
                Text("Choose your iPhone or iPad")
            }, fallback: {
                Button("Close") { showingPicker = false }
            }, parameters: { .applicationService })
        }
        #endif
    }

    #if os(tvOS)
    private var transferFinished: Bool {
        if case .finished = transfer.phase { return true }
        return false
    }
    #endif

    @ViewBuilder private var startButton: some View {
        #if os(tvOS)
        if pickerSupports(descriptor, parameters: { .applicationService }) {
            Button("Choose iPhone or iPad", systemImage: "iphone") { showingPicker = true }
        } else {
            Text("Nearby device pairing requires a supported Apple TV 4K.").foregroundStyle(theme.secondary)
        }
        #else
        Button("Allow Transfer", systemImage: "appletv") { transfer.startListening() }
            .disabled(!catalog.linked && catalog.linkedLibraries.isEmpty)
        #endif
    }

    private var cancelButton: some View {
        Button("Cancel") { transfer.cancel() }
    }
}
