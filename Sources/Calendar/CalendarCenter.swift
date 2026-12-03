import Foundation
import EventKit
import CoreLocation
import UserNotifications

/// Reads your calendar (EventKit, only after you allow it) to:
///  - schedule a banner + spoken heads-up before each upcoming meeting,
///  - answer "what's on my calendar today?" / "when's my next meeting?",
///  - give the on-device AI a short view of your next two days.
/// Nothing is written to your calendar, and nothing leaves the phone except, if you opt in, a short schedule
/// summary in the prompt sent to Claude.
@MainActor
final class CalendarCenter: ObservableObject {
    @Published private(set) var authorized = false
    /// One line for Settings: when the next automatic meeting notes will start (or why nothing is scheduled).
    @Published private(set) var autoNotesStatus = ""
    /// Set by the engine: facts Freddy remembers that mention a person's first name.
    var factsProvider: ((String) -> [String])?
    /// How often the schedule is re-sent while Freddy stays alive.
    private static let resendEvery: TimeInterval = 5 * 60
    private var lastSent: (body: Data, at: Date)?
    private var heartbeat: Task<Void, Never>?

    private let store = EKEventStore()
    private let reminders: ReminderCenter
    private var syncing = false
    private var queuedPrefs: Preferences?
    private static let idPrefix = "cal-"
    private static let soundPrefix = "bot-cal-"

    init(reminders: ReminderCenter) {
        self.reminders = reminders
        refreshAuthorization()
        // While Freddy is open (or kept alive for spoken alerts) keep the dashboard current. Suspended apps don't tick.
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.resendEvery * 1_000_000_000))
                guard let self else { return }
                self.askForCalendarUpdates()
                await self.pushSchedule()
            }
        }
    }

    /// Asks iOS to check the calendar accounts (Exchange, iCloud...) for changes; any arrive as EKEventStoreChanged.
    private func askForCalendarUpdates() {
        if authorized { store.refreshSourcesIfNecessary() }
    }

    // MARK: Home dashboard

    /// Sends the schedule to the home dashboard so Alexa can answer "what's on my calendar" from every calendar on
    /// this phone, work calendars included. Done here (not by the conversation screen) so it also works when iOS
    /// starts Freddy in the background. An unchanged schedule is re-sent after a few minutes so it never looks stale.
    @discardableResult
    func pushSchedule() async -> Bool {
        refreshAuthorization()
        let home = HomeSecurity()
        guard authorized, home.isConfigured, !store.calendars(for: .event).isEmpty,
              let body = schedulePayload() else { return false }
        if let last = lastSent, last.body == body, Date().timeIntervalSince(last.at) < Self.resendEvery - 5 { return true }
        guard await home.pushSchedule(body) else { return false }
        lastSent = (body, Date())
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: HomeSecurity.calendarSentKey)
        return true
    }

    /// For a background wake-up or a Shortcuts automation: give iOS a moment to fetch changes, then send.
    @discardableResult
    func fetchAndPush() async -> Bool {
        refreshAuthorization()
        askForCalendarUpdates()
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        return await pushSchedule()
    }

    // MARK: Access

    func refreshAuthorization() {
        authorized = EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    var isDenied: Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        return s == .denied || s == .restricted
    }

    func requestAccess() async -> Bool {
        if authorized { return true }
        let granted = (try? await store.requestFullAccessToEvents()) ?? false
        refreshAuthorization()
        return granted
    }

    // MARK: Events

    func events(from start: Date, to end: Date, includeAllDay: Bool = false) -> [EKEvent] {
        guard authorized else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate)
            .filter { e in
                if e.status == .canceled { return false }
                if !includeAllDay && e.isAllDay { return false }
                if let me = e.attendees?.first(where: { $0.isCurrentUser }), me.participantStatus == .declined { return false }
                return true
            }
            .sorted { $0.startDate < $1.startDate }
    }

    private func title(_ e: EKEvent) -> String {
        let t = (e.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "an event" : String(t.prefix(60))
    }

    private func place(_ e: EKEvent) -> String {
        guard let loc = e.location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty else { return "" }
        return String(loc.prefix(50))
    }

    // MARK: Meeting alerts

    /// (Re)schedules alerts for the next three days. Safe to call often; it replaces earlier calendar alerts.
    func sync(with prefs: Preferences) async {
        // The dashboard goes first: alert scheduling below can take long enough for iOS to cut a background run off.
        askForCalendarUpdates()
        await pushSchedule()
        if syncing { queuedPrefs = prefs; return }
        syncing = true
        var current: Preferences? = prefs
        while let p = current {
            await runSync(p)
            current = queuedPrefs
            queuedPrefs = nil
        }
        syncing = false
    }

    /// The next 60 days as JSON for the home dashboard: title, start/end, all-day flag, place and calendar name.
    /// All-day events use plain dates (yyyy-MM-dd); timed events use ISO 8601.
    private func schedulePayload(days: Int = 60) -> Data? {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: days, to: start) else { return nil }
        let iso = ISO8601DateFormatter()
        let day = DateFormatter()
        day.calendar = cal
        day.dateFormat = "yyyy-MM-dd"
        let list: [[String: Any]] = events(from: start, to: end, includeAllDay: true).prefix(1200).map { e in
            let name = (e.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return [
                "title": String((name.isEmpty ? "Busy" : name).prefix(120)),
                "start": e.isAllDay ? day.string(from: e.startDate) : iso.string(from: e.startDate),
                "end": e.isAllDay ? day.string(from: e.endDate) : iso.string(from: e.endDate),
                "all_day": e.isAllDay,
                "location": String((e.location ?? "").prefix(120)),
                "calendar": e.calendar?.title ?? "",
            ]
        }
        return try? JSONSerialization.data(withJSONObject: ["events": list])
    }

    private func runSync(_ prefs: Preferences) async {
        refreshAuthorization()
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let old = pending.map(\.identifier).filter { $0.hasPrefix(Self.idPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: old)
        reminders.unregisterAlerts(prefix: Self.idPrefix)

        guard prefs.calendarAlerts || prefs.autoMeetingNotes, authorized, await reminders.ensureAuthorized() else {
            autoNotesStatus = prefs.autoMeetingNotes ? "Calendar or notification access is off, so automatic notes can't be scheduled." : ""
            cleanSounds(keeping: [])
            return
        }

        let lead = max(0, prefs.calendarLead)
        let now = Date()
        let upcoming = events(from: now, to: now.addingTimeInterval(3 * 86400)).prefix(24)
        var keep = Set<String>()
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "h:mm a"

        var here: CLLocation?
        var triedHere = false
        var nextNotes: (title: String, start: Date)?
        var leaveCount = 0

        for e in upcoming {
            if prefs.leaveAlerts, leaveCount < 6, e.startDate.timeIntervalSince(now) < 24 * 3600 {
                if !triedHere {
                    triedHere = true
                    here = await LocationService.shared.current()
                }
                if let here, await scheduleLeaveAlert(for: e, from: here, prefs: prefs, now: now, keep: &keep) { leaveCount += 1 }
            }
            if prefs.autoMeetingNotes, Self.qualifiesForNotes(e) {
                if let n = await scheduleMeetingNotes(for: e, now: now, silent: prefs.speakInBackground),
                   nextNotes == nil || n.start < nextNotes!.start { nextNotes = n }
            }
            guard prefs.calendarAlerts else { continue }   // the rest of the loop is the "starts in N minutes" alert
            let fire = e.startDate.addingTimeInterval(-Double(lead) * 60)
            guard fire.timeIntervalSince(now) > 2 else { continue }
            let name = title(e)
            var line = lead == 0
                ? "Your meeting, \(name), is starting now."
                : "Heads up. \(name) starts in \(lead) minutes."
            if prefs.meetingPrep {
                let details = prepDetails(e)
                if !details.isEmpty { line += " " + details }
                line = String(line.prefix(320))
            }

            let soundFile = Self.soundPrefix + Self.hash(line) + ".caf"
            var rendered: String?
            if !prefs.speakInBackground {
                rendered = await reminders.speechSound(named: soundFile, line: line, voiceID: prefs.voiceID,
                                                       rate: Float(prefs.rate), pitch: Float(prefs.pitch))
            }
            if rendered != nil { keep.insert(soundFile) }

            let content = UNMutableNotificationContent()
            content.title = lead == 0 ? "Starting now" : "Starting in \(lead) minutes"
            content.subtitle = name
            let loc = place(e)
            content.body = timeFmt.string(from: e.startDate) + (loc.isEmpty ? "" : " · \(loc)")
            if prefs.speakInBackground {
                content.sound = nil
            } else {
                content.sound = rendered.map { UNNotificationSound(named: UNNotificationSoundName($0)) } ?? .default
            }
            content.threadIdentifier = "bot-calendar"
            content.userInfo = ["spoken": line]

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fire.timeIntervalSince(now), repeats: false)
            let id = Self.idPrefix + (e.eventIdentifier ?? name) + "-\(Int(e.startDate.timeIntervalSince1970))"
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            reminders.registerAlert(key: id, fire: fire, line: line)
        }
        autoNotesStatus = Self.notesStatus(prefs.autoMeetingNotes, next: nextNotes)
        cleanSounds(keeping: keep)
    }

    /// Real meetings only: other attendees or a location, between 10 minutes and 3 hours long.
    private static func qualifiesForNotes(_ e: EKEvent) -> Bool {
        let length = e.endDate.timeIntervalSince(e.startDate)
        guard !e.isAllDay, length >= 600, length <= 3 * 3600 else { return false }
        return e.hasAttendees || !(e.location ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// At the start time: start notes (automatically if Freddy is running, otherwise via a tap on the banner).
    /// At the end time: stop them.
    private func scheduleMeetingNotes(for e: EKEvent, now: Date, silent: Bool) async -> (title: String, start: Date)? {
        var result: (title: String, start: Date)?
        let name = title(e)
        let base = (e.eventIdentifier ?? name) + "-\(Int(e.startDate.timeIntervalSince1970))"
        if e.startDate.timeIntervalSince(now) > 2 {
            let content = UNMutableNotificationContent()
            content.title = "Meeting starting"
            content.body = "Tap to take notes: \(name)"
            if silent { content.sound = nil } else { content.sound = UNNotificationSound.default }
            content.threadIdentifier = "bot-calendar"
            content.userInfo = ["notesStart": name, "notesEnd": e.endDate.timeIntervalSince1970]
            let id = Self.idPrefix + "notes-start-" + base
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: e.startDate.timeIntervalSince(now), repeats: false)
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            reminders.registerAlert(key: id, fire: e.startDate, line: name)
            result = (name, e.startDate)
        }
        if e.endDate.timeIntervalSince(now) > 60 {
            reminders.registerAlert(key: Self.idPrefix + "notes-stop-" + base, fire: e.endDate, line: name)
        }
        return result
    }

    private static func notesStatus(_ on: Bool, next: (title: String, start: Date)?) -> String {
        guard on else { return "" }
        guard let next else { return "No upcoming meetings with attendees or a location in the next 3 days." }
        let f = DateFormatter()
        f.dateFormat = "EEE h:mm a"
        return "Next automatic notes: \(next.title), \(f.string(from: next.start))."
    }

    /// The meeting happening now (or starting within 10 minutes), used to title notes you start by hand.
    func currentMeetingTitle() -> String? {
        let now = Date()
        let soon = now.addingTimeInterval(600)
        return events(from: now.addingTimeInterval(-4 * 3600), to: soon)
            .first(where: { $0.endDate > now && $0.startDate <= soon })
            .map { title($0) }
    }

    private static func isVirtual(_ location: String) -> Bool {
        let l = location.lowercased()
        return ["http", "zoom", "teams", "meet.google", "webex", "video", "online", "phone", "call"].contains { l.contains($0) }
    }

    /// "Time to leave for X, it's about N minutes away", based on Apple Maps drive time from where you are now.
    private func scheduleLeaveAlert(for e: EKEvent, from here: CLLocation, prefs: Preferences, now: Date,
                                    keep: inout Set<String>) async -> Bool {
        let loc = place(e)
        guard !loc.isEmpty, !Self.isVirtual(loc) else { return false }
        let maps = LocationService.shared
        var coordinate = e.structuredLocation?.geoLocation?.coordinate
        if coordinate == nil { coordinate = await maps.geocode(loc) }
        guard let destination = coordinate,
              let minutes = await maps.driveMinutes(from: here, to: destination, departure: e.startDate.addingTimeInterval(-1800))
        else { return false }

        let fire = e.startDate.addingTimeInterval(-Double(minutes + 5) * 60)
        guard fire.timeIntervalSince(now) > 2 else { return false }

        let name = title(e)
        let line = "Time to leave for \(name). It's about \(minutes) minutes away."
        let soundFile = Self.soundPrefix + Self.hash(line) + ".caf"
        var rendered: String?
        if !prefs.speakInBackground {
            rendered = await reminders.speechSound(named: soundFile, line: line, voiceID: prefs.voiceID,
                                                   rate: Float(prefs.rate), pitch: Float(prefs.pitch))
        }
        if rendered != nil { keep.insert(soundFile) }

        let content = UNMutableNotificationContent()
        content.title = "Time to leave"
        content.subtitle = name
        content.body = "About \(minutes) min drive · \(loc)"
        if prefs.speakInBackground {
            content.sound = nil
        } else {
            content.sound = rendered.map { UNNotificationSound(named: UNNotificationSoundName($0)) } ?? .default
        }
        content.threadIdentifier = "bot-calendar"
        content.userInfo = ["spoken": line]

        let id = Self.idPrefix + "leave-" + (e.eventIdentifier ?? name) + "-\(Int(e.startDate.timeIntervalSince1970))"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fire.timeIntervalSince(now), repeats: false)
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        reminders.registerAlert(key: id, fire: fire, line: line)
        return true
    }

    private func cleanSounds(keeping keep: Set<String>) {
        let dir = ReminderCenter.soundsDirectory
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for f in files where f.hasPrefix(Self.soundPrefix) && !keep.contains(f) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    private static func hash(_ s: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 { h ^= UInt64(b); h = h &* 1099511628211 }
        return String(h, radix: 16)
    }

    // MARK: Voice questions

    static func isAgendaQuestion(_ text: String) -> Bool {
        if isPrepRequest(text) { return true }
        let l = text.lowercased()
        func has(_ p: String) -> Bool { l.range(of: p, options: .regularExpression) != nil }
        guard has(#"\b(calendar|schedule|agenda|meetings?|appointments?)\b"#) else { return false }
        if has(#"\b(schedule|set up|book|create|add|cancel|move|reschedule)\b.*\b(a|an|the|me|new)\b.*\b(meeting|appointment|event)\b"#) { return false }
        return has(#"\b(what|what's|whats|when|when's|do i have|any|anything|next|am i|how many|read|tell me|check|show)\b"#)
    }

    func spokenAgenda(for text: String) -> String {
        guard authorized else {
            return "I can't see your calendar yet. Turn on Calendars for Freddy in iPhone Settings, Privacy and Security."
        }
        let now = Date()
        let cal = Calendar.current
        let lower = text.lowercased()

        if Self.isPrepRequest(text) { return spokenPrep() }

        if lower.contains("next") {
            guard let e = events(from: now, to: now.addingTimeInterval(7 * 86400)).first(where: { $0.startDate > now }) else {
                return "You don't have any meetings coming up in the next week."
            }
            return "Next: \(title(e)), \(Self.dayAndTime(e.startDate))."
        }

        var dayStart = cal.startOfDay(for: now)
        var days = 1
        var label = "today"
        var fromNow = true
        if lower.contains("tomorrow") {
            dayStart = cal.date(byAdding: .day, value: 1, to: dayStart)!
            label = "tomorrow"
            fromNow = false
        } else if lower.contains("week") {
            days = 7
            label = "this week"
        } else if let d = Self.detectDate(in: text), !cal.isDateInToday(d) {
            dayStart = cal.startOfDay(for: d)
            let f = DateFormatter(); f.dateFormat = "EEEE"
            label = "on " + f.string(from: d)
            fromNow = false
        }
        let end = cal.date(byAdding: .day, value: days, to: dayStart)!
        let all = events(from: fromNow ? now : dayStart, to: end, includeAllDay: true)
        let timed = all.filter { !$0.isAllDay }
        let allDay = all.filter { $0.isAllDay }

        if timed.isEmpty && allDay.isEmpty {
            return label == "today" ? "You have nothing else on your calendar today." : "You have nothing on your calendar \(label)."
        }

        var reply = ""
        if !timed.isEmpty {
            let items = timed.prefix(6).map { e in
                (days > 1 ? Self.dayAndTime(e.startDate) : Self.shortTime(e.startDate)) + " " + title(e)
            }
            reply += label.prefix(1).uppercased() + label.dropFirst() + ": " + items.joined(separator: ", ") + "."
            if timed.count > 6 { reply += " Plus \(timed.count - 6) more." }
        }
        if !allDay.isEmpty {
            reply += (reply.isEmpty ? "" : " ") + "All day: " + allDay.prefix(3).map { title($0) }.joined(separator: ", ") + "."
        }
        return reply
    }

    /// "2 PM" or "2:30 PM".
    private static func shortTime(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.component(.minute, from: d) == 0 ? "h a" : "h:mm a"
        return f.string(from: d)
    }

    /// "2 PM" today, "tomorrow 2 PM", otherwise "Friday 2 PM".
    private static func dayAndTime(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return shortTime(d) }
        if cal.isDateInTomorrow(d) { return "tomorrow " + shortTime(d) }
        let f = DateFormatter()
        f.dateFormat = "EEEE"
        return f.string(from: d) + " " + shortTime(d)
    }

    /// A few lines for the AI's prompt so it can answer things like "am I free at 3?".
    func promptBlock() -> String {
        guard authorized else { return "" }
        let now = Date()
        let evs = events(from: now, to: now.addingTimeInterval(2 * 86400)).prefix(8)
        guard !evs.isEmpty else { return "Nothing on their calendar in the next two days." }
        return evs.map { e in
            let loc = place(e)
            return "- \(title(e)), \(ReminderParser.whenPhrase(e.startDate))" + (loc.isEmpty ? "" : " (\(loc))")
        }.joined(separator: "\n")
    }

    // MARK: Meeting prep

    static func isPrepRequest(_ text: String) -> Bool {
        text.range(of: #"\b(?:prep|prepare|brief)\s+(?:me\s+)?(?:for|on)\s+(?:my |the )?(?:next |upcoming )?(?:meeting|call)\b|\bprep(?:are)? me\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Who's attending, where it is, your own notes on the event, and anything Freddy remembers about the people.
    func prepDetails(_ e: EKEvent) -> String {
        var parts: [String] = []
        let people = (e.attendees ?? [])
            .filter { !$0.isCurrentUser }
            .compactMap { $0.name }
            .filter { !$0.contains("@") }
            .map { $0.split(separator: " ").first.map(String.init) ?? $0 }
        if !people.isEmpty {
            let shown = Array(people.prefix(3))
            let others = people.count - shown.count
            parts.append("With " + ListStore.joined(shown) + (others > 0 ? " and \(others) other\(others == 1 ? "" : "s")" : "") + ".")
        }
        let loc = place(e)
        if !loc.isEmpty, !Self.isVirtual(loc) { parts.append("At \(loc).") }
        if let notes = e.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            let first = notes.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? notes
            parts.append("Notes say: " + String(first.prefix(140)) + ".")
        }
        var remembered: [String] = []
        for person in people.prefix(3) {
            if let fact = factsProvider?(person).first { remembered.append(fact) }
        }
        if !remembered.isEmpty { parts.append("I remember: " + remembered.prefix(2).joined(separator: "; ") + ".") }
        return parts.joined(separator: " ")
    }

    func spokenPrep() -> String {
        guard authorized else { return "I can't see your calendar yet. Turn on Calendars for Freddy in iPhone Settings, Privacy and Security." }
        let now = Date()
        guard let e = events(from: now, to: now.addingTimeInterval(24 * 3600)).first(where: { $0.startDate > now }) else {
            return "You don't have any more meetings in the next day."
        }
        let details = prepDetails(e)
        return "Your next meeting is \(title(e)) \(ReminderParser.whenPhrase(e.startDate)). " + (details.isEmpty ? "I don't have more details on it." : details)
    }

    // MARK: Helpers

    private static func joined(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return items[0] + " and " + items[1]
        default: return items.dropLast().joined(separator: ", ") + ", and " + items.last!
        }
    }

    private static func detectDate(in text: String) -> Date? {
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        return det.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))?.date
    }
}
