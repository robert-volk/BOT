import AppIntents
import Foundation

extension Notification.Name {
    static let botWakeRequested = Notification.Name("botWakeRequested")
}

/// Bridges Siri / Shortcuts / the Action Button into the running app.
@MainActor
final class LaunchSignal {
    static let shared = LaunchSignal()
    var pending = false

    func request() {
        pending = true
        NotificationCenter.default.post(name: .botWakeRequested, object: nil)
    }

    /// True once per request.
    func consume() -> Bool {
        defer { pending = false }
        return pending
    }
}

/// "Hey Siri, talk to Freddy": opens Freddy and starts listening right away.
struct TalkToBOTIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Freddy"
    static let description = IntentDescription("Wake Freddy and start a voice conversation.")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        LaunchSignal.shared.request()
        return .result()
    }
}

struct BOTShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TalkToBOTIntent(),
            phrases: [
                "Talk to \(.applicationName)",
                "Hey \(.applicationName)",
                "Wake up \(.applicationName)",
                "Open \(.applicationName)",
            ],
            shortTitle: "Talk to Freddy",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: AskBOTIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Ask \(.applicationName) a question",
                "Quick question for \(.applicationName)",
            ],
            shortTitle: "Ask Freddy",
            systemImageName: "questionmark.bubble.fill"
        )
    }
}
