import BackgroundTasks

/// Asks iOS to wake Freddy now and then, so the phone's calendar reaches the home dashboard (and Alexa) even when
/// the app hasn't been opened. iOS decides when it actually runs (typically a few times a day, more often if Freddy
/// is used regularly, and not at all in Low Power Mode), so this is best-effort.
enum BackgroundRefresh {
    static let identifier = "com.robertvolk.bot.calendar-refresh"

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
