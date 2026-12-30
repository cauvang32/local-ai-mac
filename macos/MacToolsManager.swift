import Cocoa
import EventKit
import Contacts
import CoreLocation
import IOKit.ps
import ApplicationServices
import Carbon
import ScreenCaptureKit
import SQLite3

final class MacToolsManager: NSObject, CLLocationManagerDelegate {
    static let shared = MacToolsManager()

    private let eventStore = EKEventStore()
    private let contactStore = CNContactStore()
    private let locationManager = CLLocationManager()
    private var locationWaiters: [((CLLocation?) -> Void)] = []
    private let locLock = NSLock()

    // Protected security/credential processes that Computer Use must NEVER interact with.
    private static let protectedBundlePrefixes: [String] = [
        "com.apple.SecurityAgent",
        "com.apple.CoreServicesUIAgent",
        "com.apple.LocalAuthentication",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.AuthKit",
        "com.apple.TCC",
        "com.apple.systempreferences",
        "com.apple.SystemSettings",
    ]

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
        let screenStatus = CGPreflightScreenCaptureAccess() ? "granted" : "denied"
        return [
            "calendar": calStatus,
            "reminders": remStatus,
            "contacts": contactsStatus,
            "accessibility": axStatus,
            "screen_capture": screenStatus,
        ]
    }

    // MARK: - Tool Group Mapping & Approval Rules
    func toolGroup(for name: String) -> String {
        switch name {
        case "get_current_datetime": return "core"
        case "get_weather": return "weather"
        case "get_calendar_events", "create_calendar_event": return "calendar"
        case "get_reminders", "create_reminder", "complete_reminder": return "reminders"
        case "search_notes", "read_note", "create_note": return "notes"
        case "music_control": return "music"
        case "get_active_browser_tab", "list_browser_tabs", "open_or_switch_browser_tab": return "browser"
        case "get_recent_messages", "send_message": return "messages"
        case "search_mail": return "mail"
        case "search_contacts": return "contacts"
        case "get_finder_selection", "open_or_focus_app": return "finder"
        case "search_my_files": return "files"
        case "get_system_status": return "system"
        case "run_terminal_command": return "terminal"
        case "inspect_active_app_ui", "capture_screen_context", "gui_click", "gui_type_text", "gui_press_hotkey", "gui_scroll":
            return "computer_use"
        default:
            return "core"
        }
    }

    func friendlyLabel(name: String, arguments: [String: Any]) -> String {
        switch name {
        case "get_current_datetime": return "Checking date & time"
        case "get_weather":
            let loc = (arguments["location"] as? String) ?? ""
            return loc.isEmpty ? "Checking local weather" : "Checking weather in \(loc)"
        case "get_calendar_events": return "Checking Apple Calendar"
        case "create_calendar_event":
            let t = (arguments["title"] as? String) ?? "event"
            return "Creating Calendar event \"\(t)\""
        case "get_reminders": return "Checking Apple Reminders"
        case "create_reminder":
            let t = (arguments["title"] as? String) ?? "reminder"
            return "Adding Reminder \"\(t)\""
        case "complete_reminder":
            let t = (arguments["title"] as? String) ?? "reminder"
            return "Completing Reminder \"\(t)\""
        case "search_notes":
            let q = (arguments["query"] as? String) ?? ""
            return q.isEmpty ? "Listing Apple Notes" : "Searching Notes for \"\(q)\""
        case "read_note":
            return "Reading Note \"\((arguments["title"] as? String) ?? "")\""
        case "create_note":
            return "Saving Note \"\((arguments["title"] as? String) ?? "Note")\""
        case "music_control":
            let act = (arguments["action"] as? String) ?? "now_playing"
            return "Apple Music · \(act.replacingOccurrences(of: "_", with: " "))"
        case "get_active_browser_tab": return "Reading active browser tab"
        case "list_browser_tabs": return "Listing open browser tabs"
        case "open_or_switch_browser_tab":
            let target = (arguments["url"] as? String) ?? (arguments["query"] as? String) ?? "tab"
            return "Opening/switching tab \"\(String(target.prefix(40)))\""
        case "get_recent_messages": return "Checking Apple Messages"
        case "send_message":
            return "Sending Message to \((arguments["recipient"] as? String) ?? "recipient")"
        case "search_mail": return "Searching Apple Mail"
        case "search_contacts": return "Searching Contacts"
        case "get_finder_selection": return "Checking Finder selection"
        case "open_or_focus_app":
            return "Opening \((arguments["app_name"] as? String) ?? "app")"
        case "search_my_files":
            return "Searching My Files for \"\((arguments["query"] as? String) ?? "")\""
        case "get_system_status": return "Checking Mac status"
        case "run_terminal_command":
            let cmd = (arguments["command"] as? String) ?? ""
            return "Terminal: \(String(cmd.prefix(42)))"
        case "inspect_active_app_ui": return "Inspecting frontmost app UI"
        case "capture_screen_context": return "Reading current screen context"
        case "gui_click":
            let x = Int((arguments["x"] as? Double) ?? Double((arguments["x"] as? Int) ?? 0))
            let y = Int((arguments["y"] as? Double) ?? Double((arguments["y"] as? Int) ?? 0))
            return "Clicking screen at (\(x), \(y))"
        case "gui_type_text":
            let txt = (arguments["text"] as? String) ?? ""
            return "Typing \"\(String(txt.prefix(32)))\""
        case "gui_press_hotkey":
            return "Pressing \((arguments["keys"] as? String) ?? "hotkey")"
        case "gui_scroll":
            return "Scrolling screen"
        default:
            return name
        }
    }

    func requiresApproval(name: String, arguments: [String: Any]) -> (needsApproval: Bool, group: String, title: String, details: String) {
        switch name {
        case "send_message":
            let to = (arguments["recipient"] as? String) ?? "(unknown)"
            let body = (arguments["text"] as? String) ?? ""
            return (true, "messages_send", "Send Apple Message", "To: \(to)\nMessage: \(body)")
        case "run_terminal_command":
            let cmd = (arguments["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cwd = (arguments["cwd"] as? String) ?? FileManager.default.homeDirectoryForCurrentUser.path
            if isSafeReadOnlyShellCommand(cmd) {
                return (false, "terminal", "", "")
            }
            return (true, "terminal", "Run Terminal Command", "$ \(cmd)\nDirectory: \(cwd)")
        case "gui_click":
            let x = Int((arguments["x"] as? Double) ?? Double((arguments["x"] as? Int) ?? 0))
            let y = Int((arguments["y"] as? Double) ?? Double((arguments["y"] as? Int) ?? 0))
            let btn = (arguments["button"] as? String) ?? "left"
            let clicks = (arguments["clicks"] as? Int) ?? 1
            let reason = (arguments["reason"] as? String) ?? ""
            return (true, "computer_use", "Click on Screen", "\(btn.capitalized) click (×\(clicks)) at (\(x), \(y))\(reason.isEmpty ? "" : "\n\(reason)")")
        case "gui_type_text":
            let txt = (arguments["text"] as? String) ?? ""
            let enter = (arguments["press_enter"] as? Bool) ?? false
            return (true, "computer_use", "Type Text on Screen", "Text: \"\(String(txt.prefix(160)))\"\(enter ? " + Return" : "")")
        case "gui_press_hotkey":
            let keys = (arguments["keys"] as? String) ?? ""
            return (true, "computer_use", "Press Keyboard Shortcut", "Keys: \(keys)")
        case "gui_scroll":
            let dx = (arguments["delta_x"] as? Int) ?? 0
            let dy = (arguments["delta_y"] as? Int) ?? 0
            return (true, "computer_use", "Scroll Screen", "Delta: (x: \(dx), y: \(dy))")
        default:
            return (false, toolGroup(for: name), "", "")
        }
    }

    // MARK: - OpenAI-Compatible Tool Schemas
    func openAIToolSchemas(enabledGroups: [String: Bool], hasIndexedFiles: Bool) -> [[String: Any]] {
        var defs: [(group: String, schema: [String: Any])] = [
            ("core", makeSchema("get_current_datetime", "Get the current local date, time, day of week, and timezone on this Mac.", [:])),
            ("weather", makeSchema("get_weather", "Get current live weather and multi-day forecast for a city or the user's current location.", [
                "location": ["type": "string", "description": "City name (e.g. 'Hanoi', 'San Francisco'). Omit for user's current location."],
                "days": ["type": "integer", "description": "Forecast days 1-7 (default 3)."],
            ])),
            ("calendar", makeSchema("get_calendar_events", "Read events from Apple Calendar for a date range.", [
                "days_ahead": ["type": "integer", "description": "Number of days ahead from today (default 7)."],
                "start_date": ["type": "string", "description": "Optional start date YYYY-MM-DD."],
                "end_date": ["type": "string", "description": "Optional end date YYYY-MM-DD."],
            ])),
            ("calendar", makeSchema("create_calendar_event", "Create a new event in Apple Calendar.", [
                "title": ["type": "string", "description": "Event title."],
                "start": ["type": "string", "description": "Start time 'YYYY-MM-DD HH:mm' or ISO-8601."],
                "duration_minutes": ["type": "integer", "description": "Duration in minutes (default 60)."],
                "location": ["type": "string", "description": "Optional location."],
                "notes": ["type": "string", "description": "Optional notes."],
            ], required: ["title", "start"])),
            ("reminders", makeSchema("get_reminders", "List tasks from Apple Reminders.", [
                "include_completed": ["type": "boolean", "description": "Include completed reminders (default false)."],
                "list_name": ["type": "string", "description": "Optional list name filter."],
            ])),
            ("reminders", makeSchema("create_reminder", "Add a task to Apple Reminders.", [
                "title": ["type": "string", "description": "Reminder title."],
                "due": ["type": "string", "description": "Optional due datetime 'YYYY-MM-DD HH:mm'."],
                "list_name": ["type": "string", "description": "Optional Reminders list name."],
                "notes": ["type": "string", "description": "Optional notes."],
            ], required: ["title"])),
            ("reminders", makeSchema("complete_reminder", "Mark an incomplete Apple Reminder as completed.", [
                "title": ["type": "string", "description": "Title or substring of the reminder."],
            ], required: ["title"])),
            ("notes", makeSchema("search_notes", "Search or list Apple Notes.", [
                "query": ["type": "string", "description": "Search keyword (empty lists recent notes)."],
                "limit": ["type": "integer", "description": "Max notes (default 10)."],
            ])),
            ("notes", makeSchema("read_note", "Read the full plain-text content of an Apple Note.", [
                "title": ["type": "string", "description": "Title or partial title of the note."],
            ], required: ["title"])),
            ("notes", makeSchema("create_note", "Create and save a new note in Apple Notes.", [
                "title": ["type": "string", "description": "Note heading/title."],
                "body": ["type": "string", "description": "Plain text body."],
                "folder": ["type": "string", "description": "Optional folder name."],
            ], required: ["title", "body"])),
            ("music", makeSchema("music_control", "Control Apple Music playback, inspect the current song, adjust volume, list playlists, or play a song/playlist.", [
                "action": ["type": "string", "enum": ["now_playing", "play", "pause", "toggle", "next", "previous", "set_volume", "list_playlists", "play_playlist", "search_and_play"], "description": "Apple Music action to perform."],
                "query": ["type": "string", "description": "Playlist name (for play_playlist) or song/artist search query (for search_and_play)."],
                "volume": ["type": "integer", "description": "Volume 0-100 (for set_volume)."],
            ], required: ["action"])),
            ("browser", makeSchema("get_active_browser_tab", "Get title, URL, and page text of the active tab in Google Chrome, Safari, Arc, Brave, or Edge.", [
                "browser": ["type": "string", "description": "Optional preferred browser name (e.g. 'Google Chrome', 'Safari')."],
            ])),
            ("browser", makeSchema("list_browser_tabs", "List all open tabs (window index, tab index, title, URL) in Google Chrome, Safari, Arc, Brave, or Edge.", [
                "browser": ["type": "string", "description": "Optional preferred browser name (e.g. 'Google Chrome', 'Safari')."],
            ])),
            ("browser", makeSchema("open_or_switch_browser_tab", "Open a URL in Google Chrome / Safari / default browser, or focus an existing matching tab.", [
                "url": ["type": "string", "description": "URL to open (e.g. 'https://github.com')."],
                "query": ["type": "string", "description": "Substring of an existing tab title/URL to switch to instead of opening a new tab."],
                "browser": ["type": "string", "description": "Optional target browser ('Google Chrome', 'Safari', etc.)."],
            ])),
            ("messages", makeSchema("get_recent_messages", "Read recent Apple Messages chats and participants.", [
                "query": ["type": "string", "description": "Optional filter by contact name, phone/email, or text."],
                "limit": ["type": "integer", "description": "Max chats/messages to return (default 10)."],
            ])),
            ("messages", makeSchema("send_message", "Send an iMessage or SMS via Apple Messages (always prompts the user for approval first).", [
                "recipient": ["type": "string", "description": "Phone number, Apple ID email, or contact name."],
                "text": ["type": "string", "description": "Message text to send."],
            ], required: ["recipient", "text"])),
            ("mail", makeSchema("search_mail", "Search recent emails in Apple Mail inbox.", [
                "query": ["type": "string", "description": "Keyword to match subject or sender (empty returns latest emails)."],
                "limit": ["type": "integer", "description": "Max emails (default 8)."],
            ])),
            ("contacts", makeSchema("search_contacts", "Search Apple Contacts for email addresses, phone numbers, or companies.", [
                "query": ["type": "string", "description": "Person or company name."],
            ], required: ["query"])),
            ("finder", makeSchema("get_finder_selection", "Get file paths currently selected in Finder.", [:])),
            ("finder", makeSchema("open_or_focus_app", "Launch or bring a macOS application to the foreground.", [
                "app_name": ["type": "string", "description": "Application name (e.g. 'Google Chrome', 'Music', 'Notes', 'Terminal', 'Messages', 'Safari', 'Finder')."],
            ], required: ["app_name"])),
            ("system", makeSchema("get_system_status", "Get Mac battery %, power source, RAM, free disk space, thermal state, and running apps.", [:])),
            ("terminal", makeSchema("run_terminal_command", "Execute a shell command in zsh on this Mac. Safe read-only inspection runs directly; commands that modify files or state require user approval.", [
                "command": ["type": "string", "description": "The shell command to run."],
                "cwd": ["type": "string", "description": "Optional working directory path."],
            ], required: ["command"])),
            ("computer_use", makeSchema("inspect_active_app_ui", "Inspect interactive UI elements (buttons, text fields, links, coordinates) of the currently focused macOS app via Accessibility.", [
                "max_elements": ["type": "integer", "description": "Max interactive elements to return (default 70)."],
            ])),
            ("computer_use", makeSchema("capture_screen_context", "Capture the current active display and extract all visible on-screen text with Apple Vision OCR.", [:])),
            ("computer_use", makeSchema("gui_click", "Click at screen coordinates (x, y) in points. Always asks user approval first.", [
                "x": ["type": "number", "description": "Horizontal coordinate in screen points."],
                "y": ["type": "number", "description": "Vertical coordinate in screen points (top-down from top-left of primary screen)."],
                "button": ["type": "string", "enum": ["left", "right"], "description": "Mouse button (default 'left')."],
                "clicks": ["type": "integer", "description": "Click count: 1 for single click, 2 for double click."],
                "reason": ["type": "string", "description": "Short explanation of what UI element you are clicking."],
            ], required: ["x", "y"])),
            ("computer_use", makeSchema("gui_type_text", "Type text into the currently focused field on screen. Always asks user approval first.", [
                "text": ["type": "string", "description": "Text to type."],
                "press_enter": ["type": "boolean", "description": "Press Return after typing (default false)."],
            ], required: ["text"])),
            ("computer_use", makeSchema("gui_press_hotkey", "Press a keyboard shortcut or special key (e.g. 'cmd+l', 'cmd+t', 'return', 'tab', 'escape'). Always asks user approval first.", [
                "keys": ["type": "string", "description": "Key combination joined with '+', e.g. 'cmd+l', 'cmd+shift+n', 'return'."],
            ], required: ["keys"])),
            ("computer_use", makeSchema("gui_scroll", "Scroll the screen vertically or horizontally. Always asks user approval first.", [
                "delta_y": ["type": "integer", "description": "Vertical scroll lines (positive=up, negative=down)."],
                "delta_x": ["type": "integer", "description": "Horizontal scroll lines."],
                "x": ["type": "number", "description": "Optional screen x position to move pointer to before scrolling."],
                "y": ["type": "number", "description": "Optional screen y position to move pointer to before scrolling."],
            ], required: ["delta_y"])),
        ]

        if hasIndexedFiles {
            defs.append(("files", makeSchema("search_my_files", "Search the user's locally indexed folders, PDFs, code, and documents.", [
                "query": ["type": "string", "description": "Search keywords or phrase."],
                "limit": ["type": "integer", "description": "Max snippets (default 5)."],
            ], required: ["query"])))
        }

        return defs.compactMap { item in
            if item.group == "core" { return item.schema }
            return (enabledGroups[item.group] ?? false) ? item.schema : nil
        }
    }

    private func makeSchema(_ name: String, _ desc: String, _ props: [String: Any], required: [String] = []) -> [String: Any] {
        var params: [String: Any] = ["type": "object", "properties": props]
        if !required.isEmpty { params["required"] = required }
        return [
            "type": "function",
            "function": [
                "name": name,
                "description": desc,
                "parameters": params,
            ],
        ]
    }

    // MARK: - Unified Tool Dispatcher
    func execute(name: String, arguments: [String: Any]) -> [String: Any] {
        switch name {
        case "get_current_datetime": return toolGetCurrentDateTime()
        case "get_weather": return toolGetWeather(args: arguments)
        case "get_calendar_events": return toolGetCalendarEvents(args: arguments)
        case "create_calendar_event": return toolCreateCalendarEvent(args: arguments)
        case "get_reminders": return toolGetReminders(args: arguments)
        case "create_reminder": return toolCreateReminder(args: arguments)
        case "complete_reminder": return toolCompleteReminder(args: arguments)
        case "search_notes": return toolSearchNotes(args: arguments)
        case "read_note": return toolReadNote(args: arguments)
        case "create_note": return toolCreateNote(args: arguments)
        case "music_control": return toolMusicControl(args: arguments)
        case "get_active_browser_tab": return toolGetActiveBrowserTab(args: arguments)
        case "list_browser_tabs": return toolListBrowserTabs(args: arguments)
        case "open_or_switch_browser_tab": return toolOpenOrSwitchBrowserTab(args: arguments)
        case "get_recent_messages": return toolGetRecentMessages(args: arguments)
        case "send_message": return toolSendMessage(args: arguments)
        case "search_mail": return toolSearchMail(args: arguments)
        case "search_contacts": return toolSearchContacts(args: arguments)
        case "get_finder_selection": return toolGetFinderSelection()
        case "open_or_focus_app": return toolOpenOrFocusApp(args: arguments)
        case "search_my_files": return toolSearchMyFiles(args: arguments)
        case "get_system_status": return toolGetSystemStatus()
        case "run_terminal_command": return toolRunTerminalCommand(args: arguments)
        case "inspect_active_app_ui": return toolInspectActiveAppUI(args: arguments)
        case "capture_screen_context": return toolCaptureScreenContext()
        case "gui_click": return toolGUIClick(args: arguments)
        case "gui_type_text": return toolGUITypeText(args: arguments)
        case "gui_press_hotkey": return toolGUIPressHotkey(args: arguments)
        case "gui_scroll": return toolGUIScroll(args: arguments)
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

    // MARK: - 2. Weather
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
        DispatchQueue.main.async { self.locationManager.requestLocation() }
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
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess { return true }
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
        let startDate = (args["start_date"] as? String).flatMap { parseFlexibleDate($0, startOfDayIfDateOnly: true) } ?? cal.startOfDay(for: now)
        let endDate = (args["end_date"] as? String).flatMap { parseFlexibleDate($0, startOfDayIfDateOnly: false) }
            ?? cal.date(byAdding: .day, value: daysAhead, to: startDate) ?? now.addingTimeInterval(Double(daysAhead) * 86400)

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
        return ["ok": true, "count": list.count, "events": list, "summary": "Found \(list.count) calendar event\(list.count == 1 ? "" : "s")"]
    }

    private func toolCreateCalendarEvent(args: [String: Any]) -> [String: Any] {
        guard ensureCalendarAccess() else {
            return ["ok": false, "error": "Calendar access not granted."]
        }
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let startStr = (args["start"] as? String) ?? ""
        guard !title.isEmpty, let start = parseFlexibleDate(startStr, startOfDayIfDateOnly: false) else {
            return ["ok": false, "error": "title and valid start datetime (YYYY-MM-DD HH:mm or ISO-8601) are required."]
        }
        let durationMin = max(15, (args["duration_minutes"] as? Int) ?? 60)
        let end: Date = {
            if let endStr = args["end"] as? String, let d = parseFlexibleDate(endStr, startOfDayIfDateOnly: false), d > start { return d }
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
            return ["ok": true, "title": title, "start": df.string(from: start), "end": df.string(from: end), "summary": "Created event '\(title)' at \(df.string(from: start))"]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    // MARK: - 4. Apple Reminders (EventKit)
    private func ensureRemindersAccess() -> Bool {
        if EKEventStore.authorizationStatus(for: .reminder) == .fullAccess { return true }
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
            let dueStr = r.dueDateComponents.flatMap { Calendar.current.date(from: $0) }.map { df.string(from: $0) } ?? ""
            return [
                "title": r.title ?? "(Untitled)",
                "list": r.calendar.title,
                "completed": r.isCompleted,
                "due": dueStr,
                "priority": r.priority,
                "notes": String((r.notes ?? "").prefix(240)),
            ]
        }
        return ["ok": true, "count": out.count, "reminders": out, "summary": "Found \(out.count) reminder\(out.count == 1 ? "" : "s")"]
    }

    private func toolCreateReminder(args: [String: Any]) -> [String: Any] {
        guard ensureRemindersAccess() else { return ["ok": false, "error": "Reminders access not granted."] }
        let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return ["ok": false, "error": "Reminder title is required."] }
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
            return ["ok": true, "title": title, "list": rem.calendar?.title ?? "Reminders", "summary": "Added reminder '\(title)'"]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private func toolCompleteReminder(args: [String: Any]) -> [String: Any] {
        guard ensureRemindersAccess() else { return ["ok": false, "error": "Reminders access not granted."] }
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

    // MARK: - 5. Apple Notes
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
        guard ok else { return ["ok": false, "error": "Could not access Apple Notes: \(err)"] }
        var notes: [[String: Any]] = []
        for line in out.components(separatedBy: "\n") where !line.isEmpty {
            let cols = line.components(separatedBy: "\t")
            if cols.count >= 4 {
                notes.append(["folder": cols[0], "title": cols[1], "modified": cols[2], "preview": cols[3]])
            }
        }
        return ["ok": true, "count": notes.count, "notes": notes, "summary": "Found \(notes.count) Apple Note\(notes.count == 1 ? "" : "s")"]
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
        let htmlEscBody = body.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\n", with: "<br>")
        let htmlEscTitle = title.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        let escHtml = escapeAppleScript("<h1>\(htmlEscTitle)</h1><div>\(htmlEscBody)</div>")
        let escFolder = escapeAppleScript(folder)
        let script = folder.isEmpty
            ? "tell application \"Notes\"\n make new note at default account with properties {body:\"\(escHtml)\"}\n return \"OK\"\nend tell"
            : "tell application \"Notes\"\n if exists folder \"\(escFolder)\" then\n make new note at folder \"\(escFolder)\" with properties {body:\"\(escHtml)\"}\n else\n make new note at default account with properties {body:\"\(escHtml)\"}\n end if\n return \"OK\"\nend tell"
        let (ok, _, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Could not create Apple Note: \(err)"] }
        return ["ok": true, "title": title, "summary": "Saved note '\(title)' to Apple Notes"]
    }

    // MARK: - 6. Apple Music (Music.app)
    private func toolMusicControl(args: [String: Any]) -> [String: Any] {
        let action = ((args["action"] as? String) ?? "now_playing").lowercased()
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let vol = max(0, min(100, (args["volume"] as? Int) ?? 50))
        let escQ = escapeAppleScript(query)

        let script: String
        switch action {
        case "now_playing":
            script = """
            tell application "Music"
              set st to (player state as string)
              set v to sound volume
              if st is "stopped" then
                return st & "\t" & v & "\t\t\t\t0\t0"
              end if
              set trk to current track
              return st & "\t" & v & "\t" & (name of trk) & "\t" & (artist of trk) & "\t" & (album of trk) & "\t" & (round (player position)) & "\t" & (round (duration of trk))
            end tell
            """
        case "play":
            script = "tell application \"Music\" to play\nreturn \"Playing\""
        case "pause":
            script = "tell application \"Music\" to pause\nreturn \"Paused\""
        case "toggle":
            script = "tell application \"Music\" to playpause\nreturn \"Toggled playback\""
        case "next":
            script = "tell application \"Music\"\n next track\n delay 0.2\n return (name of current track) & \" — \" & (artist of current track)\nend tell"
        case "previous":
            script = "tell application \"Music\"\n previous track\n delay 0.2\n return (name of current track) & \" — \" & (artist of current track)\nend tell"
        case "set_volume":
            script = "tell application \"Music\"\n set sound volume to \(vol)\n return \"Volume set to \(vol)%\"\nend tell"
        case "list_playlists":
            script = """
            tell application "Music"
              set names to {}
              repeat with p in user playlists
                set end of names to (name of p)
                if (count of names) ≥ 30 then exit repeat
              end repeat
              set AppleScript's text item delimiters to linefeed
              return names as text
            end tell
            """
        case "play_playlist":
            guard !query.isEmpty else { return ["ok": false, "error": "Playlist name is required in 'query'."] }
            script = """
            tell application "Music"
              repeat with p in playlists
                ignoring case
                  if (name of p) is "\(escQ)" or (name of p) contains "\(escQ)" then
                    play p
                    return "Playing playlist: " & (name of p)
                  end if
                end ignoring
              end repeat
              return "NOT_FOUND"
            end tell
            """
        case "search_and_play":
            guard !query.isEmpty else { return ["ok": false, "error": "Track or artist name is required in 'query'."] }
            script = """
            tell application "Music"
              set results to search library playlist 1 for "\(escQ)"
              if (count of results) > 0 then
                set trk to item 1 of results
                play trk
                return "Playing: " & (name of trk) & " — " & (artist of trk)
              else
                return "NOT_FOUND"
              end if
            end tell
            """
        default:
            return ["ok": false, "error": "Unsupported Apple Music action: \(action)"]
        }

        let (ok, out, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Apple Music error: \(err)"] }

        if action == "now_playing" {
            let cols = out.components(separatedBy: "\t")
            let st = cols.count > 0 ? cols[0] : "stopped"
            let volume = cols.count > 1 ? (Int(cols[1]) ?? 0) : 0
            let title = cols.count > 2 ? cols[2] : ""
            let artist = cols.count > 3 ? cols[3] : ""
            let album = cols.count > 4 ? cols[4] : ""
            let pos = cols.count > 5 ? (Int(cols[5]) ?? 0) : 0
            let dur = cols.count > 6 ? (Int(cols[6]) ?? 0) : 0
            let summary = title.isEmpty ? "Apple Music is \(st)" : "\(st.capitalized): \(title) — \(artist)"
            return [
                "ok": true, "state": st, "volume": volume,
                "track": title, "artist": artist, "album": album,
                "position_sec": pos, "duration_sec": dur,
                "summary": summary,
            ]
        }
        if action == "list_playlists" {
            let lists = out.components(separatedBy: "\n").filter { !$0.isEmpty }
            return ["ok": true, "count": lists.count, "playlists": lists, "summary": "Found \(lists.count) playlists"]
        }
        if out == "NOT_FOUND" {
            return ["ok": false, "error": "Could not find '\(query)' in your Apple Music library."]
        }
        return ["ok": true, "result": out, "summary": out]
    }

    // MARK: - 7. Browser Tools (Google Chrome, Safari, Arc, Brave, Edge)
    private func orderedBrowsers(preferred: String = "") -> [(app: String, isSafari: Bool)] {
        let all: [(app: String, isSafari: Bool)] = [
            ("Google Chrome", false),
            ("Safari", true),
            ("Arc", false),
            ("Brave Browser", false),
            ("Microsoft Edge", false),
        ]
        var list = all
        if !preferred.isEmpty {
            list.sort { a, b in
                let am = a.app.localizedCaseInsensitiveContains(preferred)
                let bm = b.app.localizedCaseInsensitiveContains(preferred)
                return am && !bm
            }
        } else if let front = NSWorkspace.shared.frontmostApplication?.localizedName {
            list.sort { a, b in
                let am = a.app == front
                let bm = b.app == front
                return am && !bm
            }
        }
        return list
    }

    private func toolGetActiveBrowserTab(args: [String: Any]) -> [String: Any] {
        let pref = (args["browser"] as? String) ?? ""
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.localizedName })
        for b in orderedBrowsers(preferred: pref) where running.contains(b.app) {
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
                    if (length of txt) > 6500 then set txt to text 1 thru 6500 of txt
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
                    set txt to ""
                    try
                      set txt to execute t javascript "document.body ? document.body.innerText.slice(0, 6500) : ''"
                    end try
                    return nm & linefeed & u & linefeed & "---LOCALAI-SEP---" & linefeed & txt
                  end if
                end tell
                """
            }
            let (ok, out, _) = runAppleScript(script)
            if ok && !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let parts = out.components(separatedBy: "\n---LOCALAI-SEP---\n")
                let header = (parts.first ?? "").components(separatedBy: "\n")
                let title = header.first ?? ""
                let url = header.count > 1 ? header[1] : ""
                let content = parts.count > 1 ? parts[1] : ""
                return [
                    "ok": true, "browser": b.app, "title": title, "url": url,
                    "content": content,
                    "note": (!b.isSafari && content.isEmpty) ? "Page text unavailable (enable View → Developer → Allow JavaScript from Apple Events in \(b.app) for full page text)." : "",
                    "summary": "\(b.app): \(title)",
                ]
            }
        }
        return ["ok": false, "error": "No open Google Chrome, Safari, Arc, Brave, or Edge browser tab found."]
    }

    private func toolListBrowserTabs(args: [String: Any]) -> [String: Any] {
        let pref = (args["browser"] as? String) ?? ""
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.localizedName })
        for b in orderedBrowsers(preferred: pref) where running.contains(b.app) {
            let script: String
            if b.isSafari {
                script = """
                tell application "Safari"
                  set outLines to {}
                  set wIdx to 0
                  repeat with w in windows
                    set wIdx to wIdx + 1
                    set curUrl to ""
                    try
                      set curUrl to URL of current tab of w
                    end try
                    set tIdx to 0
                    repeat with t in tabs of w
                      set tIdx to tIdx + 1
                      set u to ""
                      set nm to ""
                      try
                        set u to URL of t
                        set nm to name of t
                      end try
                      set act to (u is curUrl)
                      set end of outLines to (wIdx & "\t" & tIdx & "\t" & act & "\t" & nm & "\t" & u)
                      if (count of outLines) ≥ 40 then exit repeat
                    end repeat
                    if (count of outLines) ≥ 40 then exit repeat
                  end repeat
                  set AppleScript's text item delimiters to linefeed
                  return outLines as text
                end tell
                """
            } else {
                script = """
                tell application "\(b.app)"
                  set outLines to {}
                  set wIdx to 0
                  repeat with w in windows
                    set wIdx to wIdx + 1
                    set actIdx to 0
                    try
                      set actIdx to active tab index of w
                    end try
                    set tIdx to 0
                    repeat with t in tabs of w
                      set tIdx to tIdx + 1
                      set act to (tIdx is actIdx)
                      set end of outLines to (wIdx & "\t" & tIdx & "\t" & act & "\t" & (title of t) & "\t" & (URL of t))
                      if (count of outLines) ≥ 40 then exit repeat
                    end repeat
                    if (count of outLines) ≥ 40 then exit repeat
                  end repeat
                  set AppleScript's text item delimiters to linefeed
                  return outLines as text
                end tell
                """
            }
            let (ok, out, _) = runAppleScript(script)
            if ok {
                var tabs: [[String: Any]] = []
                for line in out.components(separatedBy: "\n") where !line.isEmpty {
                    let cols = line.components(separatedBy: "\t")
                    if cols.count >= 5 {
                        tabs.append([
                            "window": Int(cols[0]) ?? 1,
                            "index": Int(cols[1]) ?? 1,
                            "active": cols[2] == "true",
                            "title": cols[3],
                            "url": cols[4],
                        ])
                    }
                }
                if !tabs.isEmpty {
                    return ["ok": true, "browser": b.app, "count": tabs.count, "tabs": tabs, "summary": "\(tabs.count) tabs open in \(b.app)"]
                }
            }
        }
        return ["ok": false, "error": "No running Chrome/Safari browser windows found."]
    }

    private func toolOpenOrSwitchBrowserTab(args: [String: Any]) -> [String: Any] {
        let rawURL = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pref = (args["browser"] as? String) ?? ""
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.localizedName })

        if !query.isEmpty {
            let escQ = escapeAppleScript(query)
            for b in orderedBrowsers(preferred: pref) where running.contains(b.app) {
                let script: String
                if b.isSafari {
                    script = """
                    tell application "Safari"
                      repeat with w in windows
                        repeat with t in tabs of w
                          ignoring case
                            if ((name of t) contains "\(escQ)") or ((URL of t) contains "\(escQ)") then
                              set current tab of w to t
                              set index of w to 1
                              activate
                              return (name of t) & "\t" & (URL of t)
                            end if
                          end ignoring
                        end repeat
                      end repeat
                      return ""
                    end tell
                    """
                } else {
                    script = """
                    tell application "\(b.app)"
                      repeat with w in windows
                        set tIdx to 0
                        repeat with t in tabs of w
                          set tIdx to tIdx + 1
                          ignoring case
                            if ((title of t) contains "\(escQ)") or ((URL of t) contains "\(escQ)") then
                              set active tab index of w to tIdx
                              set index of w to 1
                              activate
                              return (title of t) & "\t" & (URL of t)
                            end if
                          end ignoring
                        end repeat
                      end repeat
                      return ""
                    end tell
                    """
                }
                let (ok, out, _) = runAppleScript(script)
                if ok && !out.isEmpty {
                    let cols = out.components(separatedBy: "\t")
                    return ["ok": true, "browser": b.app, "switched_to": cols.first ?? query, "url": cols.count > 1 ? cols[1] : "", "summary": "Switched \(b.app) to \(cols.first ?? query)"]
                }
            }
        }

        guard !rawURL.isEmpty else {
            return ["ok": false, "error": "Provide a URL to open or a query matching an open tab."]
        }
        let normalized = (rawURL.hasPrefix("http://") || rawURL.hasPrefix("https://")) ? rawURL : "https://\(rawURL)"
        guard let url = URL(string: normalized) else {
            return ["ok": false, "error": "Invalid URL: \(rawURL)"]
        }

        if !pref.isEmpty, let appURL = resolveAppURL(named: pref) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg)
            return ["ok": true, "url": normalized, "browser": pref, "summary": "Opened \(normalized) in \(pref)"]
        }
        NSWorkspace.shared.open(url)
        return ["ok": true, "url": normalized, "summary": "Opened \(normalized)"]
    }

    // MARK: - 8. Apple Messages (Messages.app)
    private func toolGetRecentMessages(args: [String: Any]) -> [String: Any] {
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limit = max(1, min(20, (args["limit"] as? Int) ?? 10))

        // First try read-only chat.db if user already granted Full Disk Access (no permission bypass!).
        let chatDBPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/chat.db").path
        if FileManager.default.isReadableFile(atPath: chatDBPath) {
            var db: OpaquePointer?
            if sqlite3_open_v2(chatDBPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = db {
                defer { sqlite3_close(db) }
                let sql = """
                SELECT COALESCE(h.id, c.chat_identifier, 'Unknown') AS sender,
                       m.is_from_me,
                       COALESCE(m.text, '') AS body,
                       datetime(m.date/1000000000 + strftime('%s','2001-01-01'), 'unixepoch', 'localtime') AS ts
                FROM message m
                LEFT JOIN handle h ON m.handle_id = h.ROWID
                LEFT JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                LEFT JOIN chat c ON c.ROWID = cmj.chat_id
                WHERE m.text IS NOT NULL AND length(trim(m.text)) > 0
                ORDER BY m.date DESC
                LIMIT 60;
                """
                var stmt: OpaquePointer?
                var rows: [[String: Any]] = []
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        let sender = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "Unknown"
                        let fromMe = sqlite3_column_int(stmt, 1) != 0
                        let body = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                        let ts = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                        if query.isEmpty || sender.localizedCaseInsensitiveContains(query) || body.localizedCaseInsensitiveContains(query) {
                            rows.append([
                                "contact": sender,
                                "direction": fromMe ? "sent" : "received",
                                "text": String(body.prefix(320)),
                                "time": ts,
                            ])
                            if rows.count >= limit { break }
                        }
                    }
                    sqlite3_finalize(stmt)
                }
                if !rows.isEmpty {
                    return ["ok": true, "source": "chat.db", "count": rows.count, "messages": rows, "summary": "Found \(rows.count) recent messages"]
                }
            }
        }

        // Standard Automation fallback: list recent chats & participants from Messages.app
        let escQ = escapeAppleScript(query)
        let script = """
        tell application "Messages"
          set outLines to {}
          set hitCount to 0
          repeat with c in chats
            set cid to id of c
            set cName to ""
            try
              set cName to name of c
            end try
            set pNames to {}
            try
              repeat with p in participants of c
                set end of pNames to (full name of p & " <" & handle of p & ">")
              end repeat
            end try
            set AppleScript's text item delimiters to ", "
            set pStr to pNames as text
            set matched to false
            if "\(escQ)" is "" then
              set matched to true
            else
              ignoring case
                if (cName contains "\(escQ)") or (pStr contains "\(escQ)") or (cid contains "\(escQ)") then set matched to true
              end ignoring
            end if
            if matched then
              set end of outLines to (cName & "\t" & pStr & "\t" & cid)
              set hitCount to hitCount + 1
              if hitCount ≥ \(limit) then exit repeat
            end if
          end repeat
          set AppleScript's text item delimiters to linefeed
          return outLines as text
        end tell
        """
        let (ok, out, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Could not access Apple Messages: \(err)"] }
        var chats: [[String: Any]] = []
        for line in out.components(separatedBy: "\n") where !line.isEmpty {
            let cols = line.components(separatedBy: "\t")
            chats.append([
                "name": cols.count > 0 ? cols[0] : "",
                "participants": cols.count > 1 ? cols[1] : "",
                "chat_id": cols.count > 2 ? cols[2] : "",
            ])
        }
        return [
            "ok": true,
            "source": "Messages.app",
            "count": chats.count,
            "chats": chats,
            "note": "To also read message body text history, grant Full Disk Access to Local AI in System Settings → Privacy & Security → Full Disk Access.",
            "summary": "Found \(chats.count) Apple Messages chat\(chats.count == 1 ? "" : "s")",
        ]
    }

    private func toolSendMessage(args: [String: Any]) -> [String: Any] {
        let recipient = (args["recipient"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !recipient.isEmpty, !text.isEmpty else {
            return ["ok": false, "error": "Both recipient and text are required to send a message."]
        }
        let escR = escapeAppleScript(recipient)
        let escT = escapeAppleScript(text)
        let script = """
        tell application "Messages"
          set targetService to 1st account whose service type = iMessage
          try
            set targetBuddy to participant "\(escR)" of targetService
            send "\(escT)" to targetBuddy
            return "Sent via iMessage to \(escR)"
          on error
            repeat with c in chats
              ignoring case
                if ((id of c) contains "\(escR)") or ((name of c) contains "\(escR)") then
                  send "\(escT)" to c
                  return "Sent to chat matching \(escR)"
                end if
              end ignoring
            end repeat
            error "Could not find recipient '\(escR)' in Apple Messages. Try their phone number or Apple ID email."
          end try
        end tell
        """
        let (ok, out, err) = runAppleScript(script)
        guard ok else { return ["ok": false, "error": "Could not send message: \(err)"] }
        return ["ok": true, "recipient": recipient, "summary": out]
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
                emails.append(["subject": cols[0], "sender": cols[1], "date": cols[2], "snippet": cols[3]])
            }
        }
        return ["ok": true, "count": emails.count, "emails": emails, "summary": "Found \(emails.count) email\(emails.count == 1 ? "" : "s")"]
    }

    // MARK: - 10. Contacts
    private func toolSearchContacts(args: [String: Any]) -> [String: Any] {
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !query.isEmpty else { return ["ok": false, "error": "Contact search query is required."] }
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            contactStore.requestAccess(for: .contacts) { _, _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 20.0)
        }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return ["ok": false, "error": "Contacts access not granted."]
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
                    if matches.count >= 15 { stop.pointee = true }
                }
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
        return ["ok": true, "count": matches.count, "contacts": matches, "summary": "Found \(matches.count) contact\(matches.count == 1 ? "" : "s")"]
    }

    // MARK: - 11. Finder Selection & Open/Focus App & My Files & System Status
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
        return ["ok": true, "count": paths.count, "paths": paths, "summary": "Selected \(paths.count) item\(paths.count == 1 ? "" : "s") in Finder"]
    }

    private func resolveAppURL(named name: String) -> URL? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let withExt = clean.hasSuffix(".app") ? clean : "\(clean).app"
        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
        ]
        for d in searchDirs {
            let candidate = "\(d)/\(withExt)"
            if FileManager.default.fileExists(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        // Fuzzy match running app
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName ?? "").localizedCaseInsensitiveContains(clean)
        }), let url = running.bundleURL {
            return url
        }
        return nil
    }

    private func toolOpenOrFocusApp(args: [String: Any]) -> [String: Any] {
        let name = (args["app_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return ["ok": false, "error": "app_name is required."] }
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName ?? "").caseInsensitiveCompare(name) == .orderedSame
        }) {
            running.activate(options: [])
            return ["ok": true, "app": running.localizedName ?? name, "summary": "Focused \(running.localizedName ?? name)"]
        }
        guard let url = resolveAppURL(named: name) else {
            return ["ok": false, "error": "Could not find application '\(name)'."]
        }
        let sem = DispatchSemaphore(value: 0)
        var launchErr: Error?
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
            launchErr = err
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 8.0)
        if let err = launchErr {
            return ["ok": false, "error": err.localizedDescription]
        }
        return ["ok": true, "app": name, "path": url.path, "summary": "Opened \(name)"]
    }

    private func toolSearchMyFiles(args: [String: Any]) -> [String: Any] {
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let limit = max(1, min(10, (args["limit"] as? Int) ?? 5))
        guard !query.isEmpty else { return ["ok": false, "error": "Search query is required."] }
        SQLiteStore.shared.refreshIfStale()
        let hits = SQLiteStore.shared.searchDocs(query: query, limit: limit)
        let list: [[String: Any]] = hits.map {
            [
                "file": $0.filePath,
                "lines": "\($0.startLine)-\($0.endLine)",
                "content": String($0.content.prefix(1200)),
            ]
        }
        return ["ok": true, "count": list.count, "hits": list, "summary": "Found \(list.count) matching file snippet\(list.count == 1 ? "" : "s")"]
    }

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
                    if let cap = desc[kIOPSCurrentCapacityKey as String] as? Int { batteryPct = cap }
                    if let src = desc[kIOPSPowerSourceStateKey as String] as? String { powerSource = src }
                }
            }
        }
        let runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { $0.localizedName }
            .prefix(20)
        return [
            "ok": true,
            "macos_version": osVer,
            "memory_gb": memGB,
            "free_disk_gb": freeDiskGB,
            "battery_percent": batteryPct,
            "power_source": powerSource,
            "thermal_state": thermal,
            "running_apps": Array(runningApps),
            "summary": "macOS \(memGB)GB RAM · \(freeDiskGB)GB free · \(batteryPct >= 0 ? "\(batteryPct)% (\(powerSource))" : powerSource)",
        ]
    }

    // MARK: - 12. Terminal Command Runner (Safe Guardrails + Approval-Gated Writes)
    private func isBlockedDangerousCommand(_ cmd: String) -> String? {
        let low = cmd.lowercased()
        let blockedPatterns: [(String, String)] = [
            ("rm -rf /", "Blocked destructive root deletion."),
            ("rm -fr /", "Blocked destructive root deletion."),
            ("rm -rf ~", "Blocked destructive home directory deletion."),
            ("rm -rf $home", "Blocked destructive home directory deletion."),
            ("sudo ", "Blocked privilege escalation (sudo)."),
            ("mkfs", "Blocked filesystem format command."),
            ("dd if=", "Blocked raw disk write (dd)."),
            ("diskutil erase", "Blocked disk erase command."),
            ("tccutil", "Blocked macOS privacy database modification."),
            ("tcc.db", "Blocked macOS privacy database access."),
            ("csrutil", "Blocked SIP modification command."),
            (":(){", "Blocked fork bomb pattern."),
            ("shutdown", "Blocked system shutdown command."),
            ("reboot", "Blocked system reboot command."),
            ("chmod -r 777 /", "Blocked recursive root permission change."),
        ]
        for (pat, reason) in blockedPatterns {
            if low.contains(pat) { return reason }
        }
        if (low.contains("curl ") || low.contains("wget ")) && (low.contains("| sh") || low.contains("| bash") || low.contains("| zsh")) {
            return "Blocked piping remote script directly into a shell."
        }
        return nil
    }

    private func isSafeReadOnlyShellCommand(_ cmd: String) -> Bool {
        let trimmed = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Any chaining, piping, substitution, or redirection requires explicit approval
        let metaChars = [";", "|", "&", ">", "<", "`", "$(", "\n"]
        if metaChars.contains(where: { trimmed.contains($0) }) { return false }
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let first = parts.first?.lowercased() else { return false }
        let readOnlySimple: Set<String> = [
            "ls", "pwd", "cat", "head", "tail", "wc", "stat", "file", "which",
            "uname", "sw_vers", "df", "du", "ps", "date", "whoami", "uptime", "id",
            "hostname", "echo", "rg", "grep", "find",
        ]
        if readOnlySimple.contains(first) {
            if first == "find" && (trimmed.contains("-exec") || trimmed.contains("-delete")) { return false }
            return true
        }
        if first == "git", parts.count >= 2 {
            let sub = parts[1].lowercased()
            return ["status", "log", "diff", "branch", "show", "rev-parse", "tag", "remote"].contains(sub)
        }
        if ["swift", "python3", "node", "npm", "cargo", "go", "gh"].contains(first), parts.count == 2 {
            return parts[1] == "--version" || parts[1] == "-v" || parts[1] == "-V"
        }
        return false
    }

    private func toolRunTerminalCommand(args: [String: Any]) -> [String: Any] {
        let cmd = (args["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cmd.isEmpty else { return ["ok": false, "error": "Command is required."] }
        if let reason = isBlockedDangerousCommand(cmd) {
            return ["ok": false, "error": reason]
        }
        let cwdRaw = (args["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cwdURL: URL = {
            if !cwdRaw.isEmpty {
                let expanded = (cwdRaw as NSString).expandingTildeInPath
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                    return URL(fileURLWithPath: expanded)
                }
            }
            return FileManager.default.homeDirectoryForCurrentUser
        }()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", cmd]
        proc.currentDirectoryURL = cwdURL
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()

        do {
            try proc.run()
        } catch {
            return ["ok": false, "error": "Failed to execute command: \(error.localizedDescription)"]
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(30.0)
        var timedOut = false
        while proc.isRunning {
            if Date() >= deadline {
                timedOut = true
                proc.terminate()
                Thread.sleep(forTimeInterval: 0.3)
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        _ = group.wait(timeout: .now() + 2.0)

        let stdout = String((String(data: outData, encoding: .utf8) ?? "").prefix(12000))
        let stderr = String((String(data: errData, encoding: .utf8) ?? "").prefix(4000))
        let code = Int(proc.terminationStatus)
        if timedOut {
            return ["ok": false, "exit_code": -1, "stdout": stdout, "stderr": "Command timed out after 30 seconds.\n\(stderr)", "summary": "Command timed out"]
        }
        return [
            "ok": code == 0,
            "exit_code": code,
            "cwd": cwdURL.path,
            "stdout": stdout,
            "stderr": stderr,
            "summary": code == 0 ? "Exit 0 (\(stdout.count) chars)" : "Exit \(code)",
        ]
    }

    // MARK: - 13. macOS Computer Use (Opt-In, Accessibility + ScreenCaptureKit + Approval-Gated CGEvent)
    private func isFrontmostAppProtected() -> String? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let bid = front.bundleIdentifier ?? ""
        for p in Self.protectedBundlePrefixes {
            if bid.hasPrefix(p) {
                return front.localizedName ?? bid
            }
        }
        return nil
    }

    private func isFocusedElementSecure() -> Bool {
        let sys = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let elem = focused else { return false }
        let ax = elem as! AXUIElement
        var roleRef: CFTypeRef?
        var subRoleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(ax, kAXRoleAttribute as CFString, &roleRef)
        AXUIElementCopyAttributeValue(ax, kAXSubroleAttribute as CFString, &subRoleRef)
        let role = (roleRef as? String) ?? ""
        let sub = (subRoleRef as? String) ?? ""
        return role == "AXSecureTextField" || sub == "AXSecureTextField"
    }

    private func toolInspectActiveAppUI(args: [String: Any]) -> [String: Any] {
        guard SelectionBridge.hasAccessibilityPermission() else {
            return ["ok": false, "error": "Accessibility permission is required for Computer Use. Enable Local AI in System Settings → Privacy & Security → Accessibility."]
        }
        let maxElems = max(10, min(120, (args["max_elements"] as? Int) ?? 70))
        guard let front = NSWorkspace.shared.frontmostApplication else {
            return ["ok": false, "error": "No active frontmost application."]
        }
        if let prot = isFrontmostAppProtected() {
            return ["ok": false, "error": "Safety restriction: Computer Use cannot inspect protected system security/password windows (\(prot))."]
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        var winRef: CFTypeRef?
        let rootEl: AXUIElement
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success, let w = winRef {
            rootEl = (w as! AXUIElement)
        } else {
            rootEl = appEl
        }

        var winTitleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(rootEl, kAXTitleAttribute as CFString, &winTitleRef)
        let windowTitle = (winTitleRef as? String) ?? ""

        let interestingRoles: Set<String> = [
            "AXButton", "AXTextField", "AXTextArea", "AXLink", "AXMenuItem",
            "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
            "AXTab", "AXTabGroup", "AXSlider", "AXStaticText", "AXComboBox",
            "AXSearchField", "AXToolbar", "AXSegmentedControl", "AXRow",
        ]

        var collected: [[String: Any]] = []
        func walk(_ el: AXUIElement, depth: Int) {
            if depth > 6 || collected.count >= maxElems { return }
            var roleRef: CFTypeRef?
            var subRoleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
            AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subRoleRef)
            let role = (roleRef as? String) ?? ""
            let subRole = (subRoleRef as? String) ?? ""
            let isSecure = (role == "AXSecureTextField" || subRole == "AXSecureTextField")

            if interestingRoles.contains(role) || isSecure {
                var titleRef: CFTypeRef?
                var descRef: CFTypeRef?
                var valRef: CFTypeRef?
                var posRef: CFTypeRef?
                var szRef: CFTypeRef?
                AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &titleRef)
                AXUIElementCopyAttributeValue(el, kAXDescriptionAttribute as CFString, &descRef)
                if !isSecure {
                    AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &valRef)
                }
                AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef)
                AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &szRef)

                let title = (titleRef as? String) ?? ""
                let desc = (descRef as? String) ?? ""
                let val = isSecure ? "[REDACTED PASSWORD FIELD]" : String(((valRef as? String) ?? "").prefix(120))

                var pt = CGPoint.zero
                var sz = CGSize.zero
                if let p = posRef { AXValueGetValue(p as! AXValue, .cgPoint, &pt) }
                if let s = szRef { AXValueGetValue(s as! AXValue, .cgSize, &sz) }

                let label = !title.isEmpty ? title : (!desc.isEmpty ? desc : val)
                if (!label.isEmpty || role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField"), sz.width > 1, sz.height > 1 {
                    collected.append([
                        "role": isSecure ? "AXSecureTextField" : role,
                        "label": String(label.prefix(100)),
                        "cx": Int((pt.x + sz.width / 2).rounded()),
                        "cy": Int((pt.y + sz.height / 2).rounded()),
                        "w": Int(sz.width.rounded()),
                        "h": Int(sz.height.rounded()),
                    ])
                }
            }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children.prefix(40) {
                    if collected.count >= maxElems { break }
                    walk(child, depth: depth + 1)
                }
            }
        }
        walk(rootEl, depth: 0)

        let screenFrame = NSScreen.main?.frame ?? .zero
        return [
            "ok": true,
            "app": front.localizedName ?? "Unknown",
            "bundle_id": front.bundleIdentifier ?? "",
            "window_title": windowTitle,
            "screen_points": ["width": Int(screenFrame.width), "height": Int(screenFrame.height)],
            "element_count": collected.count,
            "elements": collected,
            "summary": "\(front.localizedName ?? "App"): \(collected.count) UI elements",
        ]
    }

    private func toolCaptureScreenContext() -> [String: Any] {
        guard CGPreflightScreenCaptureAccess() else {
            return ["ok": false, "error": "Screen Recording permission is required for capture_screen_context. Enable Local AI in System Settings → Privacy & Security → Screen & System Audio Recording."]
        }
        if let prot = isFrontmostAppProtected() {
            return ["ok": false, "error": "Safety restriction: skipping screen context capture while protected window (\(prot)) is active."]
        }

        let sem = DispatchSemaphore(value: 0)
        var capturedCG: CGImage?
        var capErr: String = ""

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, err in
            if let err = err {
                capErr = err.localizedDescription
                sem.signal()
                return
            }
            guard let display = content?.displays.first else {
                capErr = "No active display found."
                sem.signal()
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = min(display.width * 2, 2560)
            cfg.height = min(display.height * 2, 1600)
            cfg.showsCursor = true
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { img, err2 in
                if let err2 = err2 { capErr = err2.localizedDescription }
                capturedCG = img
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 8.0)

        guard let cg = capturedCG else {
            return ["ok": false, "error": capErr.isEmpty ? "Could not capture display." : capErr]
        }

        let ocr = VisionOCRManager.shared.recognize(cgImage: cg)
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "Unknown"
        let screenFrame = NSScreen.main?.frame ?? .zero
        return [
            "ok": true,
            "frontmost_app": front,
            "screen_points": ["width": Int(screenFrame.width), "height": Int(screenFrame.height)],
            "visible_text": String(ocr.text.prefix(8000)),
            "barcodes": ocr.barcodes,
            "ocr_ms": ocr.elapsedMs,
            "summary": "Captured \(front) screen (\(ocr.text.count) OCR chars in \(ocr.elapsedMs)ms)",
        ]
    }

    private func toolGUIClick(args: [String: Any]) -> [String: Any] {
        guard SelectionBridge.hasAccessibilityPermission() else {
            return ["ok": false, "error": "Accessibility permission is required to click on screen."]
        }
        if let prot = isFrontmostAppProtected() {
            return ["ok": false, "error": "Safety restriction: Computer Use cannot click inside protected security/settings dialogs (\(prot))."]
        }
        let x = (args["x"] as? Double) ?? Double((args["x"] as? Int) ?? -1)
        let y = (args["y"] as? Double) ?? Double((args["y"] as? Int) ?? -1)
        guard x >= 0, y >= 0 else { return ["ok": false, "error": "Valid screen coordinates x and y are required."] }
        let button = ((args["button"] as? String) ?? "left").lowercased()
        let clicks = max(1, min(2, (args["clicks"] as? Int) ?? 1))

        // Also check the element directly under (x, y) to refuse clicking secure fields or system security sheets
        let sys = AXUIElementCreateSystemWide()
        var hitEl: AXUIElement?
        if AXUIElementCopyElementAtPosition(sys, Float(x), Float(y), &hitEl) == .success, let el = hitEl {
            var pid: pid_t = 0
            if AXUIElementGetPid(el, &pid) == .success,
               let app = NSRunningApplication(processIdentifier: pid),
               let bid = app.bundleIdentifier,
               Self.protectedBundlePrefixes.contains(where: { bid.hasPrefix($0) }) {
                return ["ok": false, "error": "Safety restriction: target coordinate belongs to protected system app (\(app.localizedName ?? bid))."]
            }
        }

        let pt = CGPoint(x: x, y: y)
        guard let src = CGEventSource(stateID: .combinedSessionState) else {
            return ["ok": false, "error": "Could not create CGEventSource."]
        }
        let downType: CGEventType = (button == "right") ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == "right") ? .rightMouseUp : .leftMouseUp
        let mouseBtn: CGMouseButton = (button == "right") ? .right : .left

        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(35_000)
        for c in 1...clicks {
            let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: pt, mouseButton: mouseBtn)
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(c))
            let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: pt, mouseButton: mouseBtn)
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(c))
            down?.post(tap: .cghidEventTap)
            usleep(30_000)
            up?.post(tap: .cghidEventTap)
            usleep(45_000)
        }
        return ["ok": true, "x": Int(x), "y": Int(y), "button": button, "clicks": clicks, "summary": "Clicked (\(Int(x)), \(Int(y)))"]
    }

    private func toolGUITypeText(args: [String: Any]) -> [String: Any] {
        guard SelectionBridge.hasAccessibilityPermission() else {
            return ["ok": false, "error": "Accessibility permission is required to type text."]
        }
        if let prot = isFrontmostAppProtected() {
            return ["ok": false, "error": "Safety restriction: Computer Use cannot type into protected system dialogs (\(prot))."]
        }
        if isFocusedElementSecure() {
            return ["ok": false, "error": "Safety restriction: Computer Use refuses to type into password / secure text fields."]
        }
        let text = (args["text"] as? String) ?? ""
        let pressEnter = (args["press_enter"] as? Bool) ?? false
        guard !text.isEmpty || pressEnter else { return ["ok": false, "error": "text is required."] }
        guard let src = CGEventSource(stateID: .combinedSessionState) else {
            return ["ok": false, "error": "Could not create CGEventSource."]
        }

        // Send Unicode chunks safely (up to 16 UTF-16 code units per event)
        let utf16 = Array(text.utf16)
        var i = 0
        while i < utf16.count {
            let end = min(i + 16, utf16.count)
            var chunk = Array(utf16[i..<end])
            let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
            down?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            up?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
            usleep(12_000)
            i = end
        }
        if pressEnter {
            let retDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_Return), keyDown: true)
            let retUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
            retDown?.post(tap: .cghidEventTap)
            retUp?.post(tap: .cghidEventTap)
        }
        return ["ok": true, "typed_chars": text.count, "pressed_enter": pressEnter, "summary": "Typed \(text.count) chars\(pressEnter ? " + Return" : "")"]
    }

    private func toolGUIPressHotkey(args: [String: Any]) -> [String: Any] {
        guard SelectionBridge.hasAccessibilityPermission() else {
            return ["ok": false, "error": "Accessibility permission is required to press hotkeys."]
        }
        if let prot = isFrontmostAppProtected() {
            return ["ok": false, "error": "Safety restriction: Computer Use cannot send hotkeys to protected system dialogs (\(prot))."]
        }
        let raw = ((args["keys"] as? String) ?? "").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return ["ok": false, "error": "keys is required (e.g. 'cmd+l', 'return')."] }

        let parts = raw.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        var flags: CGEventFlags = []
        var keyToken = ""
        for p in parts {
            switch p {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: keyToken = p
            }
        }
        guard let code = mapKeyCode(keyToken) else {
            return ["ok": false, "error": "Unsupported key '\(keyToken)' in '\(raw)'."]
        }
        guard let src = CGEventSource(stateID: .combinedSessionState) else {
            return ["ok": false, "error": "Could not create CGEventSource."]
        }
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        down?.flags = flags
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        usleep(30_000)
        up?.post(tap: .cghidEventTap)
        return ["ok": true, "keys": raw, "summary": "Pressed \(raw)"]
    }

    private func toolGUIScroll(args: [String: Any]) -> [String: Any] {
        guard SelectionBridge.hasAccessibilityPermission() else {
            return ["ok": false, "error": "Accessibility permission is required to scroll."]
        }
        if let prot = isFrontmostAppProtected() {
            return ["ok": false, "error": "Safety restriction: cannot scroll protected system dialogs (\(prot))."]
        }
        let dy = Int32(max(-50, min(50, (args["delta_y"] as? Int) ?? 0)))
        let dx = Int32(max(-50, min(50, (args["delta_x"] as? Int) ?? 0)))
        guard let src = CGEventSource(stateID: .combinedSessionState) else {
            return ["ok": false, "error": "Could not create CGEventSource."]
        }
        if let x = (args["x"] as? Double) ?? (args["x"] as? Int).map(Double.init),
           let y = (args["y"] as? Double) ?? (args["y"] as? Int).map(Double.init) {
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(25_000)
        }
        let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
        ev?.post(tap: .cghidEventTap)
        return ["ok": true, "delta_x": Int(dx), "delta_y": Int(dy), "summary": "Scrolled (dx:\(dx), dy:\(dy))"]
    }

    private func mapKeyCode(_ tok: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
            "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
            "escape": kVK_Escape, "esc": kVK_Escape, "delete": kVK_Delete, "backspace": kVK_Delete,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "/": kVK_ANSI_Slash,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, ".": kVK_ANSI_Period, ",": kVK_ANSI_Comma,
        ]
        return map[tok].map { CGKeyCode($0) }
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
        if Thread.isMainThread { return executeBlock() }
        var out: (Bool, String, String) = (false, "", "Timed out")
        DispatchQueue.main.sync { out = executeBlock() }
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
        req.setValue("LocalAI/3.0 (macOS)", forHTTPHeaderField: "User-Agent")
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
            "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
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
