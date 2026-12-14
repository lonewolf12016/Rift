import Foundation
import Observation

@MainActor @Observable
final class RiftResumeRouter {
    static let shared = RiftResumeRouter()

    struct Request: Equatable {
        let id = UUID()
        let bookmarkID: UUID?
    }

    private(set) var request: Request?

    func resume(bookmarkID: UUID? = nil) {
        request = Request(bookmarkID: bookmarkID)
    }

    func finish(_ completed: Request) {
        if request == completed { request = nil }
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
import AppIntents

struct ResumeInRiftIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume in Rift"
    static let description = IntentDescription("Resume your latest movie or episode from Continue Watching.")
    static let openAppWhenRun = true

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        RiftResumeRouter.shared.resume()
        return .result()
    }
}

struct RiftAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ResumeInRiftIntent(),
            phrases: ["Resume in \(.applicationName)", "Continue watching in \(.applicationName)"],
            shortTitle: "Resume in Rift",
            systemImageName: "play.circle"
        )
    }
}
#endif
