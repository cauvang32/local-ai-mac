import Foundation
import Security

// MARK: - macOS Keychain Secret Store (for Cloud API Keys)
enum KeychainHelper {
    private static let service = "dev.quocanh.LocalAI.cloudkeys"

    static func save(key: String, account: String) {
        guard let data = key.data(using: .utf8) else { return }
        delete(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - Core Data Paths
enum LocalAIPaths {
    static let supportDir: URL = {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LocalAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let logsDir: URL = {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LocalAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static var binDir: URL { supportDir.appendingPathComponent("bin", isDirectory: true) }
    static var modelsDir: URL { supportDir.appendingPathComponent("models", isDirectory: true) }
    static var dbURL: URL { supportDir.appendingPathComponent("docs.db") }
    static var settingsURL: URL { supportDir.appendingPathComponent("settings.json") }
    static var providersURL: URL { supportDir.appendingPathComponent("providers.json") }
}

// MARK: - Shared App Models
struct PromptTemplate: Identifiable, Codable, Equatable {
    var id: String { cmd }
    var cmd: String
    var label: String
    var prompt: String

    static let defaults: [PromptTemplate] = [
        PromptTemplate(cmd: "/agenda", label: "Today's Agenda & Weather", prompt: "Check my Apple Calendar events for today and tomorrow, my incomplete Reminders, and the current weather, then give me a concise daily briefing."),
        PromptTemplate(cmd: "/weather", label: "Local Weather", prompt: "Check the current weather and 3-day forecast for my location and summarize what to expect."),
        PromptTemplate(cmd: "/music", label: "Now Playing / Music", prompt: "Check what is currently playing in Apple Music."),
        PromptTemplate(cmd: "/tabs", label: "Summarize Open Browser Tabs", prompt: "List my open browser tabs and summarize the active tab."),
        PromptTemplate(cmd: "/notes", label: "Search Apple Notes", prompt: "Search my Apple Notes for: "),
        PromptTemplate(cmd: "/messages", label: "Recent Messages", prompt: "Show my recent Apple Messages conversations."),
        PromptTemplate(cmd: "/fix", label: "Fix Grammar", prompt: "Fix grammar, spelling, and clarity without changing meaning. Output only the improved text:\n\n"),
        PromptTemplate(cmd: "/translate", label: "Translate EN ↔ VI", prompt: "Translate naturally between English and Vietnamese while keeping tone and formatting:\n\n"),
        PromptTemplate(cmd: "/email", label: "Draft Reply", prompt: "Draft a concise, polite, professional reply to this message:\n\n"),
        PromptTemplate(cmd: "/commit", label: "Git Commit Message", prompt: "Run git status and git diff in Terminal and draft a crisp Conventional Commits message."),
    ]
}

struct ToolGroupInfo: Identifiable, Equatable {
    let id: String
    let name: String
    let symbol: String
    let description: String
    let defaultEnabled: Bool
    let testToolName: String?

    static let all: [ToolGroupInfo] = [
        ToolGroupInfo(id: "weather", name: "Weather", symbol: "cloud.sun", description: "Live weather & 7-day forecast for your location or any city", defaultEnabled: true, testToolName: "get_weather"),
        ToolGroupInfo(id: "calendar", name: "Apple Calendar", symbol: "calendar", description: "Read upcoming schedule and create events in Calendar.app", defaultEnabled: true, testToolName: "get_calendar_events"),
        ToolGroupInfo(id: "reminders", name: "Apple Reminders", symbol: "checklist", description: "List, add, and complete tasks in Reminders.app", defaultEnabled: true, testToolName: "get_reminders"),
        ToolGroupInfo(id: "notes", name: "Apple Notes", symbol: "note.text", description: "Search, read, and save notes in Notes.app", defaultEnabled: true, testToolName: "search_notes"),
        ToolGroupInfo(id: "music", name: "Apple Music", symbol: "music.note", description: "Play, pause, skip, volume, playlists & now playing in Music.app", defaultEnabled: true, testToolName: "music_control"),
        ToolGroupInfo(id: "browser", name: "Chrome & Safari", symbol: "globe", description: "List tabs, read active page content, open URLs & switch tabs", defaultEnabled: true, testToolName: "get_active_browser_tab"),
        ToolGroupInfo(id: "messages", name: "Apple Messages", symbol: "message", description: "Read recent chats & send messages (always asks before sending)", defaultEnabled: true, testToolName: "get_recent_messages"),
        ToolGroupInfo(id: "mail", name: "Apple Mail", symbol: "envelope", description: "Search recent inbox messages in Mail.app", defaultEnabled: true, testToolName: "search_mail"),
        ToolGroupInfo(id: "contacts", name: "Contacts", symbol: "person.crop.circle", description: "Look up emails, phone numbers & companies in Contacts.app", defaultEnabled: true, testToolName: nil),
        ToolGroupInfo(id: "finder", name: "Finder Selection", symbol: "folder", description: "Inspect selected files & folders or open apps", defaultEnabled: true, testToolName: "get_finder_selection"),
        ToolGroupInfo(id: "files", name: "My Files", symbol: "doc.text.magnifyingglass", description: "Search your locally indexed folders, PDFs, docs & code", defaultEnabled: true, testToolName: nil),
        ToolGroupInfo(id: "system", name: "Mac System Status", symbol: "cpu", description: "Battery %, RAM, free storage, thermal state & open apps", defaultEnabled: true, testToolName: "get_system_status"),
        ToolGroupInfo(id: "terminal", name: "Terminal Commands", symbol: "terminal", description: "Run shell commands (read-only allowed; writes ask approval)", defaultEnabled: false, testToolName: nil),
        ToolGroupInfo(id: "computer_use", name: "Computer Use (GUI)", symbol: "cursorarrow.click.2", description: "Inspect UI & click/type/scroll in Mac apps (asks approval, Esc stops)", defaultEnabled: false, testToolName: nil),
    ]

    static var defaultEnabledMap: [String: Bool] {
        var m: [String: Bool] = [:]
        for g in all { m[g.id] = g.defaultEnabled }
        return m
    }
}

struct DocSource: Codable, Equatable, Identifiable {
    var id: String { "\(filePath):\(startLine)-\(endLine)" }
    var filePath: String
    var startLine: Int
    var endLine: Int

    var fileName: String { (filePath as NSString).lastPathComponent }

    enum CodingKeys: String, CodingKey {
        case filePath = "file_path"
        case startLine = "start_line"
        case endLine = "end_line"
    }
}

struct DocSearchHit: Identifiable, Equatable {
    var id: String { "\(filePath):\(startLine)-\(endLine)" }
    let filePath: String
    let startLine: Int
    let endLine: Int
    let content: String
    let score: Double
}

struct MessageStats: Codable, Equatable {
    var tokens: Int = 0
    var elapsedS: Double = 0
    var tps: Double = 0
    var backend: String = ""

    enum CodingKeys: String, CodingKey {
        case tokens
        case elapsedS = "elapsed_s"
        case tps
        case backend
    }
}

struct ToolStepRecord: Identifiable, Equatable {
    let id = UUID()
    let name: String
    var label: String
    var finished: Bool = false
    var ok: Bool = true
    var summary: String = ""
}

struct ChatAttachment: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let text: String
    let isImage: Bool
    let imageDataURL: String
}

struct ChatMessageItem: Identifiable, Equatable {
    let id: String
    var dbId: Int64?
    var role: String // "user" or "assistant"
    var content: String
    var thinking: String = ""
    var sources: [DocSource] = []
    var toolSteps: [ToolStepRecord] = []
    var stats: MessageStats?
    var attachmentNames: [String] = []
    var createdAt: Double = Date().timeIntervalSince1970
}

struct ConversationSummary: Identifiable, Equatable {
    let id: String
    var title: String
    var lang: String
    var pinned: Bool
    var updatedAt: Double
    var snippet: String = ""
}

struct ToolApprovalRequest: Identifiable {
    let id = UUID()
    let toolName: String
    let title: String
    let details: String
    let resolve: (Bool, Bool) -> Void // (approved, allowSessionForToolGroup)
}

// MARK: - Cloud Providers
struct CloudPreset: Identifiable {
    let id: String
    let label: String
    let apiType: String // "openai" or "anthropic"
    let baseURL: String
    let defaultModel: String
    let audioModel: String

    static let all: [CloudPreset] = [
        CloudPreset(id: "openai", label: "OpenAI", apiType: "openai", baseURL: "https://api.openai.com/v1", defaultModel: "gpt-4.1", audioModel: "whisper-1"),
        CloudPreset(id: "gemini", label: "Google Gemini", apiType: "openai", baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", defaultModel: "gemini-2.5-pro", audioModel: ""),
        CloudPreset(id: "anthropic", label: "Anthropic Claude", apiType: "anthropic", baseURL: "https://api.anthropic.com/v1/messages", defaultModel: "claude-sonnet-4-5", audioModel: ""),
        CloudPreset(id: "openrouter", label: "OpenRouter", apiType: "openai", baseURL: "https://openrouter.ai/api/v1", defaultModel: "anthropic/claude-sonnet-4.5", audioModel: ""),
        CloudPreset(id: "deepseek", label: "DeepSeek", apiType: "openai", baseURL: "https://api.deepseek.com/v1", defaultModel: "deepseek-reasoner", audioModel: ""),
        CloudPreset(id: "groq", label: "Groq", apiType: "openai", baseURL: "https://api.groq.com/openai/v1", defaultModel: "llama-3.3-70b-versatile", audioModel: "whisper-large-v3-turbo"),
        CloudPreset(id: "custom", label: "Custom OpenAI-Compatible", apiType: "openai", baseURL: "http://127.0.0.1:8000/v1", defaultModel: "default", audioModel: ""),
    ]

    static func find(_ id: String) -> CloudPreset {
        return all.first(where: { $0.id == id }) ?? all.last!
    }
}

struct CloudProvider: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var preset: String
    var apiType: String
    var baseURL: String
    var model: String
    var isDefault: Bool = false

    // Resolved from Keychain (never written to plaintext JSON once migrated)
    var apiKey: String = ""

    var maskedKey: String {
        guard !apiKey.isEmpty else { return "No key" }
        if apiKey.count <= 8 { return String(repeating: "*", count: apiKey.count) }
        return "\(apiKey.prefix(4))…\(apiKey.suffix(4))"
    }

    enum CodingKeys: String, CodingKey {
        case id, name, preset
        case apiType = "api_type"
        case baseURL = "base_url"
        case model
        case apiKey = "api_key"
    }
}

// MARK: - Model Catalog & GGUF Discovery
struct CatalogFile {
    let filename: String
    let urls: [String]
}

struct ModelCatalogEntry: Identifiable {
    let id: String
    let name: String
    let sizeLabel: String
    let description: String
    let files: [CatalogFile]

    private static func mirrors(_ repo: String, _ remote: String) -> [String] {
        [
            "https://huggingface.co/\(repo)/resolve/main/\(remote)",
            "https://modelscope.cn/models/\(repo)/resolve/master/\(remote)",
        ]
    }

    static let catalog: [ModelCatalogEntry] = [
        ModelCatalogEntry(
            id: "qwen3.5-4b",
            name: "Qwen 3.5 4B",
            sizeLabel: "~3.2 GB",
            description: "Best all-around balance at ~3 GB for chat, Mac tools, coding & vision (262K context).",
            files: [
                CatalogFile(filename: "Qwen3.5-4B-Q4_K_M.gguf", urls: mirrors("unsloth/Qwen3.5-4B-GGUF", "Qwen3.5-4B-Q4_K_M.gguf")),
                CatalogFile(filename: "mmproj-Qwen3.5-4B-F16.gguf", urls: mirrors("unsloth/Qwen3.5-4B-GGUF", "mmproj-F16.gguf")),
            ]
        ),
        ModelCatalogEntry(
            id: "gemma-4-e4b",
            name: "Gemma 4 E4B",
            sizeLabel: "~5.6 GB",
            description: "Google's native multimodal 4.5B-effective model; great for writing, chat & vision on 12 GB+ Macs.",
            files: [
                CatalogFile(filename: "gemma-4-E4B-it-Q4_K_M.gguf", urls: mirrors("unsloth/gemma-4-E4B-it-GGUF", "gemma-4-E4B-it-Q4_K_M.gguf")),
                CatalogFile(filename: "mmproj-gemma-4-E4B-it-F16.gguf", urls: mirrors("unsloth/gemma-4-E4B-it-GGUF", "mmproj-F16.gguf")),
            ]
        ),
        ModelCatalogEntry(
            id: "qwen3.5-9b",
            name: "Qwen 3.5 9B",
            sizeLabel: "~6.2 GB",
            description: "Highest local quality on 16 GB+ Macs for tool calling, dense OCR, tables, coding & reasoning.",
            files: [
                CatalogFile(filename: "Qwen3.5-9B-Q4_K_M.gguf", urls: mirrors("unsloth/Qwen3.5-9B-GGUF", "Qwen3.5-9B-Q4_K_M.gguf")),
                CatalogFile(filename: "mmproj-Qwen3.5-9B-F16.gguf", urls: mirrors("unsloth/Qwen3.5-9B-GGUF", "mmproj-F16.gguf")),
            ]
        ),
        ModelCatalogEntry(
            id: "qwen3.5-2b",
            name: "Qwen 3.5 2B",
            sizeLabel: "~1.8 GB",
            description: "Lightest and fastest on-device model for quick replies and 8 GB Macs.",
            files: [
                CatalogFile(filename: "Qwen3.5-2B-Q4_K_M.gguf", urls: mirrors("unsloth/Qwen3.5-2B-GGUF", "Qwen3.5-2B-Q4_K_M.gguf")),
                CatalogFile(filename: "mmproj-Qwen3.5-2B-F16.gguf", urls: mirrors("unsloth/Qwen3.5-2B-GGUF", "mmproj-F16.gguf")),
            ]
        ),
    ]
}

struct LocalGGUF: Identifiable, Equatable {
    var id: String { path }
    let name: String
    let path: String
    let mmproj: String
    let sizeGB: String
}

// MARK: - App Settings Persistence
struct AppSettings: Codable, Equatable {
    var idleSleepAcMin: Int = 0
    var idleSleepBattMin: Int = 15
    var autoWake: Bool = true
    var globalCmdShiftS: Bool = true
    var macToolsEnabled: Bool = true
    var enabledTools: [String: Bool] = ToolGroupInfo.defaultEnabledMap
    var promptTemplates: [PromptTemplate] = PromptTemplate.defaults
    var defaultBackend: String = "auto"
    var defaultGgufPath: String = ""
    var defaultOllamaModel: String = ""
    var cpuOnly: Bool = false
    var voiceEngine: String = "apple"
    var voiceLanguage: String = ""
    var whisperModelPath: String = ""
    var tinyasrCmd: String = ""

    enum CodingKeys: String, CodingKey {
        case idleSleepAcMin = "idle_sleep_ac_min"
        case idleSleepBattMin = "idle_sleep_batt_min"
        case autoWake = "auto_wake"
        case globalCmdShiftS = "global_cmd_shift_s"
        case macToolsEnabled = "mac_tools_enabled"
        case enabledTools = "enabled_tools"
        case promptTemplates = "prompt_templates"
        case defaultBackend = "default_backend"
        case defaultGgufPath = "default_gguf_path"
        case defaultOllamaModel = "default_ollama_model"
        case cpuOnly = "cpu_only"
        case voiceEngine = "voice_engine"
        case voiceLanguage = "voice_language"
        case whisperModelPath = "whisper_model_path"
        case tinyasrCmd = "tinyasr_cmd"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        idleSleepAcMin = try c.decodeIfPresent(Int.self, forKey: .idleSleepAcMin) ?? 0
        idleSleepBattMin = try c.decodeIfPresent(Int.self, forKey: .idleSleepBattMin) ?? 15
        autoWake = try c.decodeIfPresent(Bool.self, forKey: .autoWake) ?? true
        globalCmdShiftS = try c.decodeIfPresent(Bool.self, forKey: .globalCmdShiftS) ?? true
        macToolsEnabled = try c.decodeIfPresent(Bool.self, forKey: .macToolsEnabled) ?? true
        var mergedTools = ToolGroupInfo.defaultEnabledMap
        if let saved = try c.decodeIfPresent([String: Bool].self, forKey: .enabledTools) {
            for (k, v) in saved { mergedTools[k] = v }
        }
        enabledTools = mergedTools
        promptTemplates = try c.decodeIfPresent([PromptTemplate].self, forKey: .promptTemplates) ?? PromptTemplate.defaults
        defaultBackend = try c.decodeIfPresent(String.self, forKey: .defaultBackend) ?? "auto"
        defaultGgufPath = try c.decodeIfPresent(String.self, forKey: .defaultGgufPath) ?? ""
        defaultOllamaModel = try c.decodeIfPresent(String.self, forKey: .defaultOllamaModel) ?? ""
        cpuOnly = try c.decodeIfPresent(Bool.self, forKey: .cpuOnly) ?? false
        let rawVoice = try c.decodeIfPresent(String.self, forKey: .voiceEngine) ?? "apple"
        voiceEngine = (rawVoice == "windows") ? "apple" : rawVoice
        voiceLanguage = try c.decodeIfPresent(String.self, forKey: .voiceLanguage) ?? ""
        whisperModelPath = try c.decodeIfPresent(String.self, forKey: .whisperModelPath) ?? ""
        tinyasrCmd = try c.decodeIfPresent(String.self, forKey: .tinyasrCmd) ?? ""
    }
}

final class SettingsStore {
    static let shared = SettingsStore()
    private let lock = NSLock()

    func load() -> AppSettings {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: LocalAIPaths.settingsURL),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    func save(_ settings: AppSettings) {
        lock.lock()
        defer { lock.unlock() }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(settings) {
            try? data.write(to: LocalAIPaths.settingsURL, options: .atomic)
        }
    }
}

// MARK: - Provider Store (Keychain-backed with automatic migration from legacy providers.json)
final class ProviderStore {
    static let shared = ProviderStore()
    private let lock = NSLock()

    private struct DiskFile: Codable {
        var defaultCloudId: String
        var providers: [CloudProvider]

        enum CodingKeys: String, CodingKey {
            case defaultCloudId = "default_cloud_id"
            case providers
        }
    }

    func loadAll() -> [CloudProvider] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: LocalAIPaths.providersURL),
              let disk = try? JSONDecoder().decode(DiskFile.self, from: data) else {
            return []
        }

        var migratedAny = false
        var out: [CloudProvider] = []
        for var p in disk.providers {
            p.isDefault = (p.id == disk.defaultCloudId)
            // Migrate any legacy plaintext api_key into macOS Keychain
            if !p.apiKey.isEmpty {
                KeychainHelper.save(key: p.apiKey, account: p.id)
                migratedAny = true
            } else if let kc = KeychainHelper.load(account: p.id) {
                p.apiKey = kc
            }
            out.append(p)
        }
        if migratedAny {
            saveLocked(out, defaultId: disk.defaultCloudId)
        }
        return out
    }

    func get(id: String) -> CloudProvider? {
        return loadAll().first(where: { $0.id == id })
    }

    func defaultProvider() -> CloudProvider? {
        let all = loadAll()
        return all.first(where: { $0.isDefault }) ?? all.first
    }

    @discardableResult
    func upsert(
        name: String,
        preset: String,
        baseURL: String,
        model: String,
        apiKey: String,
        apiType: String = "",
        id: String = "",
        setDefault: Bool = true
    ) -> CloudProvider {
        lock.lock()
        defer { lock.unlock() }
        var all = loadAllUnlocked()
        let pInfo = CloudPreset.find(preset)
        let resolvedType = apiType.isEmpty ? pInfo.apiType : apiType
        let resolvedURL = (baseURL.isEmpty ? pInfo.baseURL : baseURL).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = (model.isEmpty ? pInfo.defaultModel : model).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (name.isEmpty ? "\(pInfo.label) (\(resolvedModel))" : name).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        let pid = id.isEmpty ? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased() : id
        if let idx = all.firstIndex(where: { $0.id == pid }) {
            all[idx].name = resolvedName
            all[idx].preset = preset
            all[idx].apiType = resolvedType
            all[idx].baseURL = resolvedURL
            all[idx].model = resolvedModel
            if !cleanKey.isEmpty {
                all[idx].apiKey = cleanKey
                KeychainHelper.save(key: cleanKey, account: pid)
            }
        } else {
            var item = CloudProvider(
                id: pid,
                name: resolvedName,
                preset: preset,
                apiType: resolvedType,
                baseURL: resolvedURL,
                model: resolvedModel,
                isDefault: setDefault || all.isEmpty,
                apiKey: cleanKey
            )
            if !cleanKey.isEmpty {
                KeychainHelper.save(key: cleanKey, account: pid)
            }
            item.apiKey = cleanKey
            all.append(item)
        }

        let defId = setDefault ? pid : (all.first(where: { $0.isDefault })?.id ?? pid)
        for i in all.indices { all[i].isDefault = (all[i].id == defId) }
        saveLocked(all, defaultId: defId)
        return all.first(where: { $0.id == pid })!
    }

    func delete(id: String) {
        lock.lock()
        defer { lock.unlock() }
        var all = loadAllUnlocked()
        all.removeAll(where: { $0.id == id })
        KeychainHelper.delete(account: id)
        let defId = all.first(where: { $0.isDefault })?.id ?? all.first?.id ?? ""
        for i in all.indices { all[i].isDefault = (all[i].id == defId) }
        saveLocked(all, defaultId: defId)
    }

    func setDefault(id: String) {
        lock.lock()
        defer { lock.unlock() }
        var all = loadAllUnlocked()
        for i in all.indices { all[i].isDefault = (all[i].id == id) }
        saveLocked(all, defaultId: id)
    }

    private func loadAllUnlocked() -> [CloudProvider] {
        guard let data = try? Data(contentsOf: LocalAIPaths.providersURL),
              let disk = try? JSONDecoder().decode(DiskFile.self, from: data) else {
            return []
        }
        return disk.providers.map { p in
            var copy = p
            copy.isDefault = (p.id == disk.defaultCloudId)
            if copy.apiKey.isEmpty, let kc = KeychainHelper.load(account: p.id) {
                copy.apiKey = kc
            }
            return copy
        }
    }

    private func saveLocked(_ providers: [CloudProvider], defaultId: String) {
        // Strip raw api_key before writing JSON — secrets live in macOS Keychain!
        let sanitized = providers.map { p -> CloudProvider in
            var c = p
            c.apiKey = ""
            return c
        }
        let disk = DiskFile(defaultCloudId: defaultId, providers: sanitized)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(disk) {
            try? data.write(to: LocalAIPaths.providersURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: LocalAIPaths.providersURL.path)
        }
    }
}
