import AppIntents

/// "Send Calendar to Home": lets a Shortcuts automation (for example every morning, or when a charger is plugged in)
/// send the phone's calendar to the home dashboard on a schedule you choose, without opening Freddy.
struct SendCalendarIntent: AppIntent {
    static let title: LocalizedStringResource = "Send Calendar to Home"
    static let description = IntentDescription("Sends your calendar to the home dashboard so Alexa has the latest.")
    static let openAppWhenRun: Bool = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await CalendarCenter(reminders: ReminderCenter.shared).fetchAndPush()
        return .result()          // quiet either way, so an automation never interrupts you
    }
}
