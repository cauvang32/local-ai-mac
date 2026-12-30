import Cocoa
import EventKit
import Contacts
import CoreLocation
import IOKit.ps

final class MacToolsManager: NSObject, CLLocationManagerDelegate {
    static let shared = MacToolsManager()

    private let eventStore = EKEventStore()
    private let contactStore = CNContactStore()
    private let locationManager = CLLocationManager()
    private var locationWaiters: [((CLLocation?) -> Void)] = []
    private let locLock = NSLock()

    override init() {
        super.init()
        DispatchQueue.main.async {
            self.locationManager.delegate = self
            self.locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
        }
    }

    // MARK: - Permissions Snapshot
    func permissionsSnapshot() -> [String: String] {
        let calStatus: String = {
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: return "granted"
            case .notDetermined: return "not_determined"
            default: return "denied"
            }
        }()
        let remStatus: String = {
            switch EKEventStore.authorizationStatus(for: .reminder) {
            case .fullAccess: return "granted"
            case .notDetermined: return "not_determined"
            default: return "denied"
            }
        }()
        let contactsStatus: String = {
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized: return "granted"
            case .notDetermined: return "not_determined"
            default: return "denied"
            }
        }()
        let axStatus = SelectionBridge.hasAccessibilityPermission() ? "granted" : "denied"
        return [
            "calendar": calStatus,
            "reminders": remStatus,
            "contacts": contactsStatus,
            "accessibility": axStatus,
        ]
    }

    // MARK: - Unified Tool Dispatcher
    func execute(name: String, arguments: [String: Any]) -> [String: Any] {
        switch name {
        case "get_current_datetime":
            return toolGetCurrentDateTime()
        case "get_weather":
            return toolGetWeather(args: arguments)
        case "get_calendar_events":
            return toolGetCalendarEvents(args: arguments)
        case "create_calendar_event":
            return toolCreateCalendarEvent(args: arguments)
        case "get_reminders":
            return toolGetReminders(args: arguments)
        case "create_reminder":
            return toolCreateReminder(args: arguments)
        case "complete_reminder":
            return toolCompleteReminder(args: arguments)
        case "search_notes":
            return toolSearchNotes(args: arguments)
        case "read_note":
            return toolReadNote(args: arguments)
        case "create_note":
            return toolCreateNote(args: arguments)
        case "search_contacts":
            return toolSearchContacts(args: arguments)
        case "get_active_browser_tab":
            return toolGetActiveBrowserTab()
        case "get_finder_selection":
            return toolGetFinderSelection()
        case "search_mail":
            return toolSearchMail(args: arguments)
        case "get_system_status":
            return toolGetSystemStatus()
        default:
            return ["ok": false, "error": "Unknown macOS tool: \(name)"]
        }
    }

    // MARK: - 1. Date & Time
    private func toolGetCurrentDateTime() -> [String: Any] {
        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        let df = DateFormatter()
        df.dateStyle = .full
        df.timeStyle = .medium
        df.timeZone = .current
        return [
            "ok": true,
            "iso": iso.string(from: now),
            "formatted": df.string(from: now),
            "timezone": TimeZone.current.identifier,
            "summary": df.string(from: now),
        ]
    }

    // MARK: - 2. Weather (CoreLocation / City Lookup + Open-Meteo Live Forecast)
    private func toolGetWeather(args: [String: Any]) -> [String: Any] {
        let rawLoc = (args["location"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let days = max(1, min(7, (args["days"] as? Int) ?? 3))

        var lat: Double?
        var lon: Double?
        var resolvedName = rawLoc

        if !rawLoc.isEmpty {
            if let geo = geocodeCity(rawLoc) {
                lat = geo.lat
                lon = geo.lon
                resolvedName = geo.label
            } else {
                return ["ok": false, "error": "Could not find city '\(rawLoc)'."]
            }
        } else {
            // Try macOS CoreLocation first (if already authorized), else clean IP city geolocation
            if let loc = fetchCurrentLocationIfAuthorized() {
                lat = loc.coordinate.latitude
                lon = loc.coordinate.longitude
                resolvedName = "Current Location"
            } else if let ipGeo = fetchApproximateCityByIP() {
                lat = ipGeo.lat
                lon = ipGeo.lon
                resolvedName = ipGeo.label
            }
        }

        guard let latitude = lat, let longitude = lon else {
            return ["ok": false, "error": "Location unavailable. Specify a city name (e.g., Hanoi, Tokyo, San Francisco)."]
        }

        let urlStr = "https://api.open-meteo.com/v1/forecast?latitude=\(latitude)&longitude=\(longitude)&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,precipitation&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max&timezone=auto&forecast_days=\(days)"
        guard let url = URL(string: urlStr),
              let data = syncHTTPGet(url: url, timeout: 10),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["ok": false, "error": "Failed to fetch live weather forecast."]
        }

        let cur = (json["current"] as? [String: Any]) ?? [:]
        let temp = cur["temperature_2m"] as? Double ?? 0
        let feels = cur["apparent_temperature"] as? Double ?? temp
        let hum = cur["relative_humidity_2m"] as? Int ?? 0
        let wind = cur["wind_speed_10m"] as? Double ?? 0
        let wcode = cur["weather_code"] as? Int ?? 0
        let cond = wmoCondition(wcode)

        var forecast: [[String: Any]] = []
        if let daily = json["daily"] as? [String: Any],
           let dates = daily["time"] as? [String],
           let tmax = daily["temperature_2m_max"] as? [Double],
           let tmin = daily["temperature_2m_min"] as? [Double],
           let codes = daily["weather_code"] as? [Int] {
            let probs = (daily["precipitation_probability_max"] as? [Int]) ?? []
            for i in 0..<min(dates.count, tmax.count, tmin.count, codes.count) {
                forecast.append([
                    "date": dates[i],
                    "condition": wmoCondition(codes[i]),
                    "high_c": tmax[i],
                    "low_c": tmin[i],
                    "rain_chance_pct": i < probs.count ? probs[i] : 0,
                ])
            }
        }

        return [
            "ok": true,
            "location": resolvedName,
            "current": [
                "temperature_c": temp,
                "feels_like_c": feels,
                "condition": cond,
                "humidity_pct": hum,
                "wind_kmh": wind,
            ],
            "forecast": forecast,
            "summary": "\(resolvedName): \(String(format: "%.1f", temp))°C, \(cond)",
        ]
    }

    private func geocodeCity(_ name: String) -> (lat: Double, lon: Double, label: String)? {
        guard let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://geocoding-api.open-meteo.com/v1/search?name=\(q)&count=1&language=en&format=json"),
              let data = syncHTTPGet(url: url, timeout: 8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]],
              let first = results.first,
              let lat = first["latitude"] as? Double,
              let lon = first["longitude"] as? Double else {
            return nil
        }
        let city = (first["name"] as? String) ?? name
        let country = (first["country"] as? String) ?? ""
        return (lat, lon, country.isEmpty ? city : "\(city), \(country)")
    }

    private func fetchApproximateCityByIP() -> (lat: Double, lon: Double, label: String)? {
        guard let url = URL(string: "https://ipwho.is/"),
              let data = syncHTTPGet(url: url, timeout: 6),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let lat = json["latitude"] as? Double,
              let lon = json["longitude"] as? Double else {
            return nil
        }
        let city = (json["city"] as? String) ?? "Current Area"
        let country = (json["country"] as? String) ?? ""
        return (lat, lon, country.isEmpty ? city : "\(city), \(country)")
    }

    private func fetchCurrentLocationIfAuthorized() -> CLLocation? {
        let status = locationManager.authorizationStatus
        guard status == .authorizedAlways || status == .authorized else { return nil }
        if let cached = locationManager.location, abs(cached.timestamp.timeIntervalSinceNow) < 600 {
            return cached
        }
        let sem = DispatchSemaphore(value: 0)
        var result: CLLocation?
        locLock.lock()
        locationWaiters.append { loc in
            result = loc
            sem.signal()
        }
        locLock.unlock()
        DispatchQueue.main.async {
            self.locationManager.requestLocation()
        }
        _ = sem.wait(timeout: .now() + 4.0)
        return result
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        locLock.lock()
        let waiters = locationWaiters
        locationWaiters.removeAll()
        locLock.unlock()
        waiters.forEach { $0(locations.last) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        locLock.lock()
        let waiters = locationWaiters
        locationWaiters.removeAll()
        locLock.unlock()
        waiters.forEach { $0(nil) }
    }

    private func wmoCondition(_ code: Int) -> String {
        switch code {
        case 0: return "Clear sky"
        case 1, 2: return "Partly cloudy"
        case 3: return "Overcast"
        case 45, 48: return "Foggy"
        case 51, 53, 55: return "Drizzle"
        case 61, 63, 65: return "Rain"
        case 66, 67: return "Freezing rain"
        case 71, 73, 75, 77: return "Snow"
        case 80, 81, 82: return "Rain showers"
        case 85, 86: return "Snow showers"
        case 95, 96, 99: return "Thunderstorm"
        default: return "Mixed conditions"
        }
    }

    // MARK: - 3. Apple Calendar (EventKit)
    private func ensureCalendarAccess() -> Bool {
        let st = EKEventStore.authorizationStatus(for: .event)
        if st == .fullAccess { return true }
        let sem = DispatchSemaphore(value: 0)
        var granted = false
        eventStore.requestFullAccessToEvents { ok, _ in
            granted = ok
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 20.0)
        return granted
    }

    private func toolGetCalendarEvents(args: [String: Any]) -> [String: Any] {
        guard ensureCalendarAccess() else {
            return ["ok": false, "error": "Calendar access not granted. Enable Local AI in System Settings → Privacy & Security → Calendars."]
        }

        let cal = Calendar.current
        let now = Date()
        let daysAhead = max(1, min(60, (args["days_ahead"] as? Int) ?? 7))
        let startDate: Date = {
            if let s = args["start_date"] as? String, let d = parseFlexibleDate(s, startOfDayIfDateOnly: true) {
                return d
            }
            return cal.startOfDay(for: now)
        }()
        let endDate: Date = {
            if let e = args["end_date"] as? String, let d = parseFlexibleDate(e, startOfDayIfDateOnly: false) {
                return d
            }
            return cal.date(byAdding: .day, value: daysAhead, to: startDate) ?? now.addingTimeInterval(Double(daysAhead) * 86400)
        }()

        let pred = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: nil)
        let events = eventStore.events(matching: pred).sorted { $0.startDate < $1.startDate }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        df.timeZone = .current

        let list: [[String: Any]] = events.prefix(40).map { ev in
            [
                "title": ev.title ?? "(Untitled)",
                "start": df.string(from: ev.startDate),
                "end": df.string(from: ev.endDate),
                "all_day": ev.isAllDay,
                "calendar": ev.calendar.title,
                "location": ev.location ?? "",
                "notes": String((ev.notes ?? "").prefix(300)),
            ]
        }
        return [
            "ok": true,
            "count": list.count,
            "events": list,
            "summary": "Found \(list.count) calendar event\(list.count == 1 ? "" : "s")",
        ]
    }

    private func toolCreateCalendarEvent(args: [String: Any]) -> [String: Any] {
        guard ensureCalendarAccess() else {
            return ["ok": false, "error": "Calendar access not granted. Enable Local AI in System Settings → Privacy & Security → Calendars."]
        }
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let startStr = (args["start"] as? String) ?? ""
        guard !title.isEmpty, let start = parseFlexibleDate(startStr, startOfDayIfDateOnly: false) else {
            return ["ok": false, "error": "title and valid start datetime (YYYY-MM-DD HH:mm or ISO-8601) are required."]
        }
        let durationMin = max(15, (args["duration_minutes"] as? Int) ?? 60)
        let end: Date = {
            if let endStr = args["end"] as? String, let d = parseFlexibleDate(endStr, startOfDayIfDateOnly: false), d > start {
                return d
            }
            return start.addingTimeInterval(Double(durationMin) * 60.0)
        }()

        let ev = EKEvent(eventStore: eventStore)
        ev.title = title
        ev.startDate = start
        ev.endDate = end
        ev.isAllDay = (args["all_day"] as? Bool) ?? false
        if let loc = args["location"] as? String, !loc.isEmpty { ev.location = loc }
        if let notes = args["notes"] as? String, !notes.isEmpty { ev.notes = notes }

        if let calName = (args["calendar"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !calName.isEmpty,
           let match = eventStore.calendars(for: .event).first(where: { $0.title.caseInsensitiveCompare(calName) == .orderedSame && $0.allowsContentModifications }) {
            ev.calendar = match
        } else {
            ev.calendar = eventStore.defaultCalendarForNewEvents
        }

        do {
            try eventStore.save(ev, span: .thisEvent)
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd HH:mm"
            return [
                "ok": true,
                "title": title,
                "start": df.string(from: start),
                "end": df.string(from: end),
                "calendar": ev.calendar?.title ?? "Default",
                "summary": "Created event '\(title)' at \(df.string(from: start))",
            ]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    // MARK: - 4. Apple Reminders (EventKit)
    private func ensureRemindersAccess() -> Bool {
        let st = EKEventStore.authorizationStatus(for: .reminder)
        if st == .fullAccess { return true }
        let sem = DispatchSemaphore(value: 0)
        var granted = false
        eventStore.requestFullAccessToReminders { ok, _ in
            granted = ok
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 20.0)
        return granted
    }

    private func toolGetReminders(args: [String: Any]) -> [String: Any] {
        guard ensureRemindersAccess() else {
            return ["ok": false, "error": "Reminders access not granted. Enable Local AI in System Settings → Privacy & Security → Reminders."]
        }
        let includeCompleted = (args["include_completed"] as? Bool) ?? false
        let listFilter = (args["list_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var calendars = eventStore.calendars(for: .reminder)
        if !listFilter.isEmpty {
            let filtered = calendars.filter { $0.title.localizedCaseInsensitiveContains(listFilter) }
            if !filtered.isEmpty { calendars = filtered }
        }

        let pred = includeCompleted
            ? eventStore.predicateForReminders(in: calendars)
            : eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars)

        let sem = DispatchSemaphore(value: 0)
        var fetched: [EKReminder] = []
        eventStore.fetchReminders(matching: pred) { rems in
            fetched = rems ?? []
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10.0)

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        let out: [[String: Any]] = fetched.prefix(40).map { r in
            let dueStr: String = {
                if let comps = r.dueDateComponents, let d = Calendar.current.date(from: comps) {
                    return df.string(from: d)
                }
                return ""
            }()
            return [
                "title": r.title ?? "(Untitled)",
                "list": r.calendar.title,
                "completed": r.isCompleted,
                "due": dueStr,
                "priority": r.priority,
                "notes": String((r.notes ?? "").prefix(240)),
            ]
        }
        return [
            "ok": true,
            "count": out.count,
            "reminders": out,
            "summary": "Found \(out.count) reminder\(out.count == 1 ? "" : "s")",
        ]
    }

    private func toolCreateReminder(args: [String: Any]) -> [String: Any] {
        guard ensureRemindersAccess() else {
            return ["ok": false, "error": "Reminders access not granted. Enable Local AI in System Settings → Privacy & Security → Reminders."]
        }
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else {
            return ["ok": false, "error": "Reminder title is required."]
        }
        let rem = EKReminder(eventStore: eventStore)
        rem.title = title
        if let notes = args["notes"] as? String, !notes.isEmpty { rem.notes = notes }
        if let dueStr = args["due"] as? String, let dueDate = parseFlexibleDate(dueStr, startOfDayIfDateOnly: false) {
            rem.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: dueDate)
            rem.addAlarm(EKAlarm(absoluteDate: dueDate))
        }
        if let listName = (args["list_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !listName.isEmpty,
           let match = eventStore.calendars(for: .reminder).first(where: { $0.title.caseInsensitiveCompare(listName) == .orderedSame }) {
            rem.calendar = match
        } else {
            rem.calendar = eventStore.defaultCalendarForNewReminders()
        }

        do {
            try eventStore.save(rem, commit: true)
            return [
                "ok": true,
                "title": title,
                "list": rem.calendar?.title ?? "Reminders",
                "summary": "Added reminder '\(title)'",
            ]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private func toolCompleteReminder(args: [String: Any]) -> [String: Any] {
        guard ensureRemindersAccess() else {
            return ["ok": false, "error": "Reminders access not granted."]
        }
        let query = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else { return ["ok": false, "error": "Reminder title is required."] }

        let pred = eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let sem = DispatchSemaphore(value: 0)
        var fetched: [EKReminder] = []
        eventStore.fetchReminders(matching: pred) { rems in
            fetched = rems ?? []
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10.0)

        guard let target = fetched.first(where: { ($0.title ?? "").localizedCaseInsensitiveContains(query) }) else {
            return ["ok": false, "error": "No incomplete reminder matching '\(query)' found."]
        }
        target.isCompleted = true
        do {
            try eventStore.save(target, commit: true)
            return ["ok": true, "title": target.title ?? query, "summary": "Completed '\(target.title ?? query)'"]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    // MARK: - 5. Apple Notes (NSAppleScript / Automation)
    private func toolSearchNotes(args: [String: Any]) -> [String: Any] {
        let q = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limit = max(1, min(25, (args["limit"] as? Int) ?? 12))
        let escQ = escapeAppleScript(q)
        let script = """
        tell application "Notes"
          set outLines to {}
          set matchCount to 0
          set qLower to "\(escQ)"
          repeat with f in folders
            set fName to name of f
            repeat with n in notes of f
              set nTitle to name of n
              set nBody to plaintext of n
              set matched to false
              if qLower is "" then
                set matched to true
              else
                ignoring case
                  if (nTitle contains qLower) or (nBody contains qLower) then set matched to true
                end ignoring
              end if
              if matched then
                set preview to nBody
                if (length of preview) > 220 then set preview to (text 1 thru 220 of preview) & "…"
                set preview to my replaceChars(preview, return, " ")
                set preview to my replaceChars(preview, linefeed, " ")
                set modStr to (modification date of n) as string
                set end of outLines to (fName & "\t" & nTitle & "\t" & modStr & "\t" & preview)
                set matchCount to matchCount + 1
                if matchCount ≥ \(limit) then exit repeat
              end if
            end repeat
            if matchCount ≥ \(limit) then exit repeat
          end repeat
          set AppleScript's text item delimiters to linefeed
          return outLines as text
        end tell
        on replaceChars(src, findStr, repStr)
          set AppleScript's text item delimiters to findStr
          set parts to text items of src
          set AppleScript's text item delimiters to repStr
          return parts as text
        end replaceChars
        """

        let (ok, out, err) = runAppleScript(script)
        guard ok else {
            return ["ok": false, "error": "Could not access Apple Notes: \(err)"]
        }
        var notes: [[String: Any]] = []
        for line in out.components(separatedBy: "\n") where !line.isEmpty {
            let cols = line.components(separatedBy: "\t")
            if cols.count >= 4 {
                notes.append([
                    "folder": cols[0],
                    "title": cols[1],
                    "modified": cols[2],
                    "preview": cols[3],
                ])
            }
        }
        return [
            "ok": true,
            "count": notes.count,
            "notes": notes,
            "summary": "Found \(notes.count) Apple Note\(notes.count == 1 ? "" : "s")",
        ]
    }

    private func toolReadNote(args: [String: Any]) -> [String: Any] {
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return ["ok": false, "error": "Note title is required."] }
        let esc = escapeAppleScript(title)
        let script = """
        tell application "Notes"
          repeat with n in notes
            ignoring case
              if (name of n) is "\(esc)" or (name of n) contains "\(esc)" then
                return (name of n) & linefeed & "---LOCALAI-SEP---" & linefeed & (plaintext of n)
              end if
            end ignoring
          end repeat
          return ""
        end tell
        """
        let (ok, out, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Could not read Apple Note: \(err)"] }
        guard !out.isEmpty else { return ["ok": false, "error": "No Apple Note matching '\(title)' found."] }
        let parts = out.components(separatedBy: "\n---LOCALAI-SEP---\n")
        let resolvedTitle = parts.first ?? title
        let body = String((parts.count > 1 ? parts[1] : out).prefix(12000))
        return ["ok": true, "title": resolvedTitle, "content": body, "summary": "Read note '\(resolvedTitle)'"]
    }

    private func toolCreateNote(args: [String: Any]) -> [String: Any] {
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Local AI Note"
        let body = (args["body"] as? String) ?? ""
        let folder = (args["folder"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let htmlEscBody = body
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\n", with: "<br>")
        let htmlEscTitle = title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let html = "<h1>\(htmlEscTitle)</h1><div>\(htmlEscBody)</div>"
        let escHtml = escapeAppleScript(html)
        let escFolder = escapeAppleScript(folder)

        let script: String
        if folder.isEmpty {
            script = """
            tell application "Notes"
              make new note at default account with properties {body:"\(escHtml)"}
              return "OK"
            end tell
            """
        } else {
            script = """
            tell application "Notes"
              if exists folder "\(escFolder)" then
                make new note at folder "\(escFolder)" with properties {body:"\(escHtml)"}
              else
                make new note at default account with properties {body:"\(escHtml)"}
              end if
              return "OK"
            end tell
            """
        }

        let (ok, _, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Could not create Apple Note: \(err)"] }
        return ["ok": true, "title": title, "summary": "Saved note '\(title)' to Apple Notes"]
    }

    // MARK: - 6. Contacts (Contacts.framework)
    private func toolSearchContacts(args: [String: Any]) -> [String: Any] {
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else { return ["ok": false, "error": "Contact search query is required."] }

        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            contactStore.requestAccess(for: .contacts) { _, _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 20.0)
        }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return ["ok": false, "error": "Contacts access not granted. Enable Local AI in System Settings → Privacy & Security → Contacts."]
        }

        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
        ]
        var matches: [[String: Any]] = []
        let req = CNContactFetchRequest(keysToFetch: keys)
        do {
            try contactStore.enumerateContacts(with: req) { c, stop in
                let fullName = "\(c.givenName) \(c.familyName)".trimmingCharacters(in: .whitespaces)
                let emails = c.emailAddresses.map { $0.value as String }
                let phones = c.phoneNumbers.map { $0.value.stringValue }
                let hay = ([fullName, c.organizationName] + emails + phones).joined(separator: " ")
                if hay.localizedCaseInsensitiveContains(query) {
                    matches.append([
                        "name": fullName.isEmpty ? c.organizationName : fullName,
                        "organization": c.organizationName,
                        "emails": emails,
                        "phones": phones,
                    ])
                    if matches.count >= 15 {
                        stop.pointee = true
                    }
                }
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
        return [
            "ok": true,
            "count": matches.count,
            "contacts": matches,
            "summary": "Found \(matches.count) contact\(matches.count == 1 ? "" : "s")",
        ]
    }

    // MARK: - 7. Active Browser Tab (Safari / Chrome / Arc / Brave / Edge)
    private func toolGetActiveBrowserTab() -> [String: Any] {
        let browsers: [(app: String, isSafari: Bool)] = [
            ("Safari", true),
            ("Google Chrome", false),
            ("Arc", false),
            ("Brave Browser", false),
            ("Microsoft Edge", false),
        ]
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.localizedName })
        for b in browsers where running.contains(b.app) {
            let script: String
            if b.isSafari {
                script = """
                tell application "Safari"
                  if (count of windows) > 0 then
                    set t to current tab of front window
                    set u to URL of t
                    set nm to name of t
                    set txt to ""
                    try
                      set txt to text of front document
                    end try
                    if (length of txt) > 6000 then set txt to text 1 thru 6000 of txt
                    return nm & linefeed & u & linefeed & "---LOCALAI-SEP---" & linefeed & txt
                  end if
                end tell
                """
            } else {
                script = """
                tell application "\(b.app)"
                  if (count of windows) > 0 then
                    set t to active tab of front window
                    set u to URL of t
                    set nm to title of t
                    return nm & linefeed & u & linefeed & "---LOCALAI-SEP---" & linefeed
                  end if
                end tell
                """
            }
            let (ok, out, _) = runAppleScript(script)
            if ok && !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let parts = out.components(separatedBy: "\n---LOCALAI-SEP---\n")
                let headerLines = (parts.first ?? "").components(separatedBy: "\n")
                let title = headerLines.first ?? ""
                let url = headerLines.count > 1 ? headerLines[1] : ""
                let content = parts.count > 1 ? parts[1] : ""
                return [
                    "ok": true,
                    "browser": b.app,
                    "title": title,
                    "url": url,
                    "content": content,
                    "summary": "\(b.app): \(title)",
                ]
            }
        }
        return ["ok": false, "error": "No open Safari, Chrome, Arc, Brave, or Edge browser tab found."]
    }

    // MARK: - 8. Finder Selection
    private func toolGetFinderSelection() -> [String: Any] {
        let script = """
        tell application "Finder"
          set sel to selection as alias list
          set outPaths to {}
          repeat with f in sel
            set end of outPaths to POSIX path of f
          end repeat
          set AppleScript's text item delimiters to linefeed
          return outPaths as text
        end tell
        """
        let (ok, out, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Could not read Finder selection: \(err)"] }
        let paths = out.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return [
            "ok": true,
            "count": paths.count,
            "paths": paths,
            "summary": "Selected \(paths.count) item\(paths.count == 1 ? "" : "s") in Finder",
        ]
    }

    // MARK: - 9. Apple Mail Search
    private func toolSearchMail(args: [String: Any]) -> [String: Any] {
        let q = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limit = max(1, min(15, (args["limit"] as? Int) ?? 8))
        let esc = escapeAppleScript(q)
        let script = """
        tell application "Mail"
          set outLines to {}
          set msgs to messages 1 thru (my minVal(count of messages of inbox, 80)) of inbox
          set hitCount to 0
          repeat with m in msgs
            set subj to subject of m
            set sndr to sender of m
            set dt to (date received of m) as string
            set matched to false
            if "\(esc)" is "" then
              set matched to true
            else
              ignoring case
                if (subj contains "\(esc)") or (sndr contains "\(esc)") then set matched to true
              end ignoring
            end if
            if matched then
              set snippet to ""
              try
                set c to content of m
                if (length of c) > 240 then set c to text 1 thru 240 of c
                set snippet to my cleanText(c)
              end try
              set end of outLines to (subj & "\t" & sndr & "\t" & dt & "\t" & snippet)
              set hitCount to hitCount + 1
              if hitCount ≥ \(limit) then exit repeat
            end if
          end repeat
          set AppleScript's text item delimiters to linefeed
          return outLines as text
        end tell
        on minVal(a, b)
          if a < b then return a
          return b
        end minVal
        on cleanText(s)
          set AppleScript's text item delimiters to return
          set p to text items of s
          set AppleScript's text item delimiters to " "
          set s to p as text
          set AppleScript's text item delimiters to linefeed
          set p to text items of s
          set AppleScript's text item delimiters to " "
          return p as text
        end cleanText
        """
        let (ok, out, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Could not search Apple Mail: \(err)"] }
        var emails: [[String: Any]] = []
        for line in out.components(separatedBy: "\n") where !line.isEmpty {
            let cols = line.components(separatedBy: "\t")
            if cols.count >= 4 {
                emails.append([
                    "subject": cols[0],
                    "sender": cols[1],
                    "date": cols[2],
                    "snippet": cols[3],
                ])
            }
        }
        return [
            "ok": true,
            "count": emails.count,
            "emails": emails,
            "summary": "Found \(emails.count) email\(emails.count == 1 ? "" : "s")",
        ]
    }

    // MARK: - 10. System Status (Battery, Disk, Memory, macOS Version)
    private func toolGetSystemStatus() -> [String: Any] {
        let memGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / (1024 * 1024 * 1024)).rounded())
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let thermal: String = {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: return "Nominal"
            case .fair: return "Fair"
            case .serious: return "Serious"
            case .critical: return "Critical"
            @unknown default: return "Unknown"
            }
        }()

        var freeDiskGB: Double = 0
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
           let freeBytes = attrs[.systemFreeSize] as? NSNumber {
            freeDiskGB = (freeBytes.doubleValue / (1024 * 1024 * 1024) * 10).rounded() / 10
        }

        var batteryPct = -1
        var powerSource = "AC Power"
        if let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let desc = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any] {
                    if let cap = desc[kIOPSCurrentCapacityKey as String] as? Int {
                        batteryPct = cap
                    }
                    if let src = desc[kIOPSPowerSourceStateKey as String] as? String {
                        powerSource = src
                    }
                }
            }
        }

        return [
            "ok": true,
            "macos_version": osVer,
            "memory_gb": memGB,
            "free_disk_gb": freeDiskGB,
            "battery_percent": batteryPct,
            "power_source": powerSource,
            "thermal_state": thermal,
            "summary": "macOS \(memGB)GB RAM · \(freeDiskGB)GB free · \(batteryPct >= 0 ? "\(batteryPct)% (\(powerSource))" : powerSource)",
        ]
    }

    // MARK: - Helpers
    private func runAppleScript(_ source: String) -> (Bool, String, String) {
        let executeBlock: () -> (Bool, String, String) = {
            var errDict: NSDictionary?
            guard let script = NSAppleScript(source: source) else {
                return (false, "", "Failed to initialize AppleScript.")
            }
            let desc = script.executeAndReturnError(&errDict)
            if let err = errDict {
                let msg = (err[NSAppleScript.errorMessage] as? String) ?? err.description
                return (false, "", msg)
            }
            return (true, desc.stringValue ?? "", "")
        }

        if Thread.isMainThread {
            return executeBlock()
        }
        var out: (Bool, String, String) = (false, "", "Timed out")
        DispatchQueue.main.sync {
            out = executeBlock()
        }
        return out
    }

    private func escapeAppleScript(_ s: String) -> String {
        return s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private func syncHTTPGet(url: URL, timeout: TimeInterval) -> Data? {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("LocalAI/2.5 (macOS)", forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                result = data
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 1.0)
        return result
    }

    private func parseFlexibleDate(_ raw: String, startOfDayIfDateOnly: Bool) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: trimmed) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }

        let formats = [
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd",
        ]
        for fmt in formats {
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = .current
            df.dateFormat = fmt
            if let d = df.date(from: trimmed) {
                if fmt == "yyyy-MM-dd" && !startOfDayIfDateOnly {
                    return Calendar.current.date(byAdding: .day, value: 1, to: d)?.addingTimeInterval(-1) ?? d
                }
                return d
            }
        }
        return nil
    }
}
