import Cocoa
import SwiftUI
import Combine
import PDFKit
import ServiceManagement

enum MainTab: String, CaseIterable {
    case chat = "Chat"
    case scan = "Scan"
}

enum HUDMode: String {
    case ask
    case writing
    case visual
    case inspect
}

enum VoiceTarget {
    case chat
    case hud
}

struct HUDTurn: Identifiable, Equatable {
    let id = UUID()
    let role: String // "user" or "assistant"
    var text: String
    var thinking: String = ""
    var toolSteps: [ToolStepRecord] = []
    var sources: [DocSource] = []
    var stats: MessageStats?
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    // Navigation & Shell
    @Published var selectedTab: MainTab = .chat
    @Published var sidebarVisible: Bool = true
    @Published var showCommandPalette: Bool = false
    @Published var isWindowPinned: Bool = false
    @Published var toastMessage: String? = nil

    // Chat State
    @Published var conversations: [ConversationSummary] = []
    @Published var conversationSearch: String = ""
    @Published var activeConvId: String? = nil
    @Published var messages: [ChatMessageItem] = []
    @Published var chatInput: String = ""
    @Published var chatLang: String = "General"
    @Published var chatProviderID: String = "" // "" = On-Device
    @Published var chatUseDocs: Bool = false
    @Published var chatUseTools: Bool = true
    @Published var chatUseThinking: Bool = false
    @Published var chatAttachments: [ChatAttachment] = []
    @Published var isChatStreaming: Bool = false
    @Published var chatStatusBanner: String = ""
    @Published var pendingApproval: ToolApprovalRequest? = nil
    @Published var speakingMessageId: String? = nil

    // HUD State
    @Published var hudMode: HUDMode = .ask
    @Published var hudInput: String = ""
    @Published var hudContextText: String = ""
    @Published var hudImageDataURL: String = ""
    @Published var hudImageNSImage: NSImage? = nil
    @Published var hudImageLabel: String = ""
    @Published var hudBarcodes: [String] = []
    @Published var hudCanReplace: Bool = false
    @Published var hudFromSelection: Bool = false
    @Published var hudProviderID: String = ""
    @Published var hudUseDocs: Bool = false
    @Published var hudUseTools: Bool = true
    @Published var hudTurns: [HUDTurn] = []
    @Published var isHudStreaming: Bool = false
    @Published var hudStatus: String = ""
    @Published var hudPendingApproval: ToolApprovalRequest? = nil

    // Scan Workspace State
    @Published var scanImageDataURL: String = ""
    @Published var scanImageNSImage: NSImage? = nil
    @Published var scanFileName: String = ""
    @Published var scanPDFDoc: PDFDocument? = nil
    @Published var scanPDFPageIndex: Int = 0
    @Published var scanPDFPageCount: Int = 0
    @Published var scanBarcodes: [String] = []
    @Published var scanPrompt: String = "Extract all text cleanly, preserving headings, lists, and Markdown tables."
    @Published var scanOutput: String = ""
    @Published var isScanStreaming: Bool = false
    @Published var scanProviderID: String = ""
    @Published var scanStatus: String = ""

    // Settings, Engine, Cloud, My Files, Voice
    @Published var settings: AppSettings = SettingsStore.shared.load()
    @Published var providers: [CloudProvider] = []
    @Published var engineStatus: EngineStatusSnapshot = EngineStatusSnapshot()
    @Published var modelDownload: DownloadProgressState = DownloadProgressState()
    @Published var runtimeInstall: DownloadProgressState = DownloadProgressState()
    @Published var docsStats: DocsStats = DocsStats()
    @Published var docsSearchResults: [DocSearchHit] = []
    @Published var permissions: [String: String] = [:]
    @Published var loginItemEnabled: Bool = false
    @Published var isVoiceListening: Bool = false
    @Published var voiceTarget: VoiceTarget = .chat

    // Internal Runtime
    private var chatTask: Task<Void, Never>?
    private var hudTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var sessionApprovedGroups: Set<String> = []
    private var hudPromptHistory: [String] = []
    private var hudHistoryCursor: Int = -1
    private var statusPollTimer: Timer?
    private var toastTimer: Timer?

    // Bridge back to AppDelegate (window/capture/voice controls)
    weak var appDelegate: AppDelegate?

    init() {
        LlamaEngineManager.shared.onModelDownloadProgress = { [weak self] st in
            Task { @MainActor in
                self?.modelDownload = st
                if st.status == "completed" {
                    await self?.refreshEngineStatus()
                    self?.showToast(st.label)
                }
            }
        }
        LlamaEngineManager.shared.onRuntimeInstallProgress = { [weak self] st in
            Task { @MainActor in
                self?.runtimeInstall = st
                if st.status == "completed" {
                    await self?.refreshEngineStatus()
                    self?.showToast(st.label)
                }
            }
        }
        reloadAllInitialState()
        startBackgroundStatusPolling()
    }

    func reloadAllInitialState() {
        settings = SettingsStore.shared.load()
        chatUseTools = settings.macToolsEnabled
        hudUseTools = settings.macToolsEnabled
        providers = ProviderStore.shared.loadAll()
        refreshConversations()
        refreshDocsStats()
        refreshPermissions()
        if #available(macOS 13.0, *) {
            loginItemEnabled = (SMAppService.mainApp.status == .enabled)
        }
        Task { await refreshEngineStatus() }
    }

    private func startBackgroundStatusPolling() {
        statusPollTimer?.invalidate()
        statusPollTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshEngineStatus()
            }
        }
    }

    func showToast(_ message: String) {
        toastMessage = message
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 3.2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.toastMessage = nil }
        }
    }

    // MARK: - Engine & Permissions Refresh
    func refreshEngineStatus() async {
        let snap = await LlamaEngineManager.shared.probeStatus()
        engineStatus = snap
        let shortLabel: String
        if snap.llamaRunning {
            shortLabel = snap.activeGGUF.isEmpty ? "Local Engine Ready" : snap.activeGGUF
        } else if snap.ollamaRunning {
            shortLabel = "Ollama Ready"
        } else if snap.lmStudioRunning {
            shortLabel = "LM Studio Ready"
        } else if snap.mlxRunning {
            shortLabel = "MLX Ready"
        } else if !providers.isEmpty {
            shortLabel = "Cloud Ready"
        } else {
            shortLabel = "Idle (Auto-Wake)"
        }
        appDelegate?.updateStatusBarLabel(shortLabel)
    }

    func refreshPermissions() {
        permissions = MacToolsManager.shared.permissionsSnapshot()
    }

    func refreshDocsStats() {
        docsStats = SQLiteStore.shared.getStats()
        if docsStats.chunkCount == 0 {
            chatUseDocs = false
            hudUseDocs = false
        }
    }

    func saveSettings() {
        SettingsStore.shared.save(settings)
        chatUseTools = settings.macToolsEnabled
        hudUseTools = settings.macToolsEnabled
        appDelegate?.setGlobalCmdShiftSEnabled(settings.globalCmdShiftS)
    }

    func setLoginItem(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
                loginItemEnabled = (SMAppService.mainApp.status == .enabled)
            } catch {
                showToast("Login item: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Conversations
    func refreshConversations() {
        conversations = SQLiteStore.shared.listConversations(query: conversationSearch, limit: 100)
    }

    func newChat() {
        stopChat()
        activeConvId = nil
        messages = []
        chatAttachments = []
        chatStatusBanner = ""
        selectedTab = .chat
    }

    func openConversation(id: String) {
        stopChat()
        activeConvId = id
        messages = SQLiteStore.shared.getMessages(convId: id)
        selectedTab = .chat
    }

    func togglePinConversation(id: String) {
        guard let c = conversations.first(where: { $0.id == id }) else { return }
        SQLiteStore.shared.pinConversation(id: id, pinned: !c.pinned)
        refreshConversations()
    }

    func renameConversation(id: String, newTitle: String) {
        SQLiteStore.shared.renameConversation(id: id, title: newTitle)
        refreshConversations()
    }

    func deleteConversation(id: String) {
        SQLiteStore.shared.deleteConversation(id: id)
        if activeConvId == id {
            activeConvId = nil
            messages = []
        }
        refreshConversations()
    }

    func exportActiveChatMarkdown() {
        guard let cid = activeConvId else {
            showToast("No conversation to export.")
            return
        }
        let title = conversations.first(where: { $0.id == cid })?.title ?? "Local AI Chat"
        let md = SQLiteStore.shared.exportMarkdown(convId: cid, title: title)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "\(title.replacingOccurrences(of: "/", with: "-")).md"
        if panel.runModal() == .OK, let url = panel.url {
            try? md.write(to: url, atomically: true, encoding: .utf8)
            showToast("Exported \(url.lastPathComponent)")
        }
    }

    // MARK: - Attachments (Chat Drag & Drop / File Picker / Image Paste)
    func attachFileURLs(_ urls: [URL]) {
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "webp", "heic", "tiff", "gif", "bmp"].contains(ext) {
                if let img = NSImage(contentsOf: url), let dataURL = encodeNSImageToJPEGDataURL(img, maxDim: 1600) {
                    chatAttachments.append(ChatAttachment(name: url.lastPathComponent, text: "", isImage: true, imageDataURL: dataURL))
                }
            } else {
                let text = SQLiteStore.shared.extractTextSafe(url: url)
                if !text.isEmpty {
                    chatAttachments.append(ChatAttachment(name: url.lastPathComponent, text: String(text.prefix(40_000)), isImage: false, imageDataURL: ""))
                } else {
                    showToast("Could not read text from \(url.lastPathComponent)")
                }
            }
        }
    }

    func attachImage(_ image: NSImage, name: String = "Pasted Image.jpg") {
        if let dataURL = encodeNSImageToJPEGDataURL(image, maxDim: 1600) {
            chatAttachments.append(ChatAttachment(name: name, text: "", isImage: true, imageDataURL: dataURL))
        }
    }

    // MARK: - Chat Streaming + Approval Flow
    func stopChat() {
        chatTask?.cancel()
        chatTask = nil
        if let req = pendingApproval {
            pendingApproval = nil
            req.resolve(false, false)
        }
        isChatStreaming = false
        chatStatusBanner = ""
    }

    func sendChatMessage(overridePrompt: String? = nil) {
        let rawPrompt = (overridePrompt ?? chatInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPrompt.isEmpty || !chatAttachments.isEmpty else { return }
        stopChat()

        let attachments = chatAttachments
        chatAttachments = []
        if overridePrompt == nil { chatInput = "" }

        var promptForModel = rawPrompt
        var attachedImageURL = ""
        var textBlocks: [String] = []
        for att in attachments {
            if att.isImage && attachedImageURL.isEmpty {
                attachedImageURL = att.imageDataURL
            } else if !att.text.isEmpty {
                textBlocks.append("Attached file (\(att.name)):\n\(att.text)")
            }
        }
        if !textBlocks.isEmpty {
            promptForModel = (promptForModel.isEmpty ? "Analyze the attached file(s):" : promptForModel) + "\n\n" + textBlocks.joined(separator: "\n\n")
        }

        let convId: String
        if let existing = activeConvId {
            convId = existing
        } else {
            let created = SQLiteStore.shared.createConversation(title: String((rawPrompt.isEmpty ? (attachments.first?.name ?? "New Chat") : rawPrompt).prefix(48)), lang: chatLang)
            activeConvId = created.id
            convId = created.id
        }

        let displayUserContent = rawPrompt.isEmpty ? "[Attached: \(attachments.map(\.name).joined(separator: ", "))]" : rawPrompt
        let userMsg = ChatMessageItem(
            id: UUID().uuidString,
            role: "user",
            content: displayUserContent,
            attachmentNames: attachments.map(\.name)
        )
        messages.append(userMsg)
        SQLiteStore.shared.addMessage(convId: convId, role: "user", content: displayUserContent, lang: chatLang)
        refreshConversations()

        // Build OpenAI message history
        var history: [[String: Any]] = []
        for m in messages.dropLast() {
            history.append(["role": m.role, "content": m.content])
        }
        history.append(["role": "user", "content": promptForModel])

        let assistantId = UUID().uuidString
        messages.append(ChatMessageItem(id: assistantId, role: "assistant", content: ""))
        isChatStreaming = true
        chatStatusBanner = ""

        let req = InferenceRequest(
            messages: history,
            providerID: chatProviderID,
            lang: chatLang,
            useDocs: chatUseDocs,
            useTools: chatUseTools,
            enableThinking: chatUseThinking,
            imageDataURL: attachedImageURL,
            userQueryForRAG: rawPrompt
        )

        let approvedSnapshot = sessionApprovedGroups
        chatTask = Task { [weak self] in
            guard let self = self else { return }
            await InferenceEngine.shared.streamChat(
                request: req,
                sessionApprovedGroups: approvedSnapshot,
                approvalHandler: { [weak self] toolName, group, title, details in
                    await self?.requestMainApproval(toolName: toolName, group: group, title: title, details: details) ?? (false, false)
                },
                onEvent: { [weak self] ev in
                    Task { @MainActor in
                        self?.handleChatEvent(ev, assistantId: assistantId, convId: convId)
                    }
                }
            )
            await MainActor.run {
                self.isChatStreaming = false
                self.chatStatusBanner = ""
            }
        }
    }

    func editAndResend(messageIndex: Int, newContent: String) {
        guard let cid = activeConvId, messageIndex >= 0, messageIndex < messages.count else { return }
        stopChat()
        SQLiteStore.shared.truncateConversation(id: cid, keepCount: messageIndex)
        messages = Array(messages.prefix(messageIndex))
        sendChatMessage(overridePrompt: newContent)
    }

    func regenerateLastResponse() {
        guard let lastUserIdx = messages.lastIndex(where: { $0.role == "user" }) else { return }
        let prompt = messages[lastUserIdx].content
        editAndResend(messageIndex: lastUserIdx, newContent: prompt)
    }

    private func requestMainApproval(toolName: String, group: String, title: String, details: String) async -> (Bool, Bool) {
        return await withCheckedContinuation { cont in
            let req = ToolApprovalRequest(toolName: toolName, title: title, details: details) { [weak self] approved, allowSession in
                if approved && allowSession {
                    self?.sessionApprovedGroups.insert(group)
                }
                self?.pendingApproval = nil
                cont.resume(returning: (approved, allowSession))
            }
            self.pendingApproval = req
        }
    }

    private func handleChatEvent(_ ev: InferenceEvent, assistantId: String, convId: String) {
        guard let idx = messages.firstIndex(where: { $0.id == assistantId }) else { return }
        switch ev {
        case .status(let msg):
            chatStatusBanner = msg
        case .sources(let srcs):
            messages[idx].sources = srcs
        case .thinking(let th):
            messages[idx].thinking += th
        case .delta(let d):
            chatStatusBanner = ""
            messages[idx].content += d
        case .toolStart(let name, let label):
            chatStatusBanner = label
            messages[idx].toolSteps.append(ToolStepRecord(name: name, label: label))
        case .toolResult(let name, let ok, let summary):
            if let tIdx = messages[idx].toolSteps.lastIndex(where: { $0.name == name && !$0.finished }) {
                messages[idx].toolSteps[tIdx].finished = true
                messages[idx].toolSteps[tIdx].ok = ok
                messages[idx].toolSteps[tIdx].summary = summary
            }
            chatStatusBanner = ""
        case .done(let full, let fullThinking, let stats):
            if !full.isEmpty { messages[idx].content = full }
            if !fullThinking.isEmpty { messages[idx].thinking = fullThinking }
            messages[idx].stats = stats
            SQLiteStore.shared.addMessage(
                convId: convId,
                role: "assistant",
                content: messages[idx].content,
                thinking: messages[idx].thinking,
                sources: messages[idx].sources,
                stats: stats,
                lang: chatLang
            )
            refreshConversations()
            Task { await refreshEngineStatus() }
        case .error(let err):
            chatStatusBanner = ""
            messages[idx].content += (messages[idx].content.isEmpty ? "" : "\n\n") + "**Error:** \(err)"
        }
    }

    // MARK: - Floating HUD Logic (Multi-Turn, Instant Vision OCR, Writing Tools + Replace, Mac Tools)
    func loadHudPayload(_ payload: [String: Any]) {
        stopHud()
        let modeStr = (payload["mode"] as? String) ?? "ask"
        hudMode = HUDMode(rawValue: modeStr) ?? .ask
        hudContextText = (payload["text"] as? String) ?? ""
        hudImageDataURL = (payload["image_data_url"] as? String) ?? ""
        hudImageNSImage = decodeDataURLToNSImage(hudImageDataURL)
        hudImageLabel = (payload["image_label"] as? String) ?? "Screen capture"
        hudBarcodes = (payload["barcodes"] as? [String]) ?? []
        hudCanReplace = (payload["can_replace"] as? Bool) ?? false
        hudFromSelection = (payload["from_selection"] as? Bool) ?? false
        hudTurns = []
        hudStatus = ""
        hudInput = (payload["prompt"] as? String) ?? ""
        hudHistoryCursor = -1

        let autoRun = (payload["auto_run"] as? Bool) ?? false
        if autoRun {
            if let tool = payload["tool"] as? String, !tool.isEmpty {
                runHudWritingTool(tool)
            } else if !hudInput.isEmpty {
                sendHudPrompt()
            }
        }
    }

    func stopHud() {
        hudTask?.cancel()
        hudTask = nil
        if let req = hudPendingApproval {
            hudPendingApproval = nil
            req.resolve(false, false)
        }
        isHudStreaming = false
        hudStatus = ""
    }

    func cycleHudHistory(up: Bool) {
        guard !hudPromptHistory.isEmpty else { return }
        if up {
            if hudHistoryCursor < hudPromptHistory.count - 1 { hudHistoryCursor += 1 }
        } else {
            if hudHistoryCursor > -1 { hudHistoryCursor -= 1 }
        }
        if hudHistoryCursor >= 0 && hudHistoryCursor < hudPromptHistory.count {
            hudInput = hudPromptHistory[hudPromptHistory.count - 1 - hudHistoryCursor]
        } else {
            hudInput = ""
        }
    }

    func runHudWritingTool(_ action: String) {
        let src = hudContextText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else {
            hudStatus = "Select text in any app or copy text first."
            return
        }
        let promptMap: [String: String] = [
            "proofread": "Fix grammar, spelling, and punctuation without changing meaning or language. Return ONLY the corrected text.",
            "rewrite": "Rewrite this clearly and naturally while keeping the same language and meaning. Return ONLY the rewritten text.",
            "concise": "Make this shorter and tighter while keeping key points and language. Return ONLY the concise text.",
            "friendly": "Rewrite in a warm, friendly, conversational tone in the same language. Return ONLY the result.",
            "professional": "Rewrite in a polished, professional business tone in the same language. Return ONLY the result.",
            "translate": "Translate between English and Vietnamese naturally. Return ONLY the translation.",
            "summarize": "Summarize the key points clearly in 3-5 concise bullet points.",
            "explain": "Explain this clearly step-by-step.",
        ]
        let instr = promptMap[action] ?? "Improve this text."
        sendHudPrompt(overridePrompt: "\(instr)\n\n\(src)", displayPrompt: action.capitalized, disableTools: true)
    }

    func runHudInstantVisionOCR() {
        guard !hudImageDataURL.isEmpty else { return }
        hudStatus = "Scanning with Apple Vision…"
        let dataURL = hudImageDataURL
        Task.detached(priority: .userInitiated) {
            let res = VisionOCRManager.shared.recognize(dataURL: dataURL)
            await MainActor.run {
                self.hudStatus = ""
                if res.ok {
                    let combined = !res.text.isEmpty ? res.text : res.barcodes.joined(separator: "\n")
                    self.hudTurns.append(HUDTurn(role: "user", text: "Instant Text (Apple Vision)"))
                    self.hudTurns.append(HUDTurn(
                        role: "assistant",
                        text: combined,
                        stats: MessageStats(tokens: 0, elapsedS: Double(res.elapsedMs) / 1000.0, tps: 0, backend: "Apple Vision (\(res.elapsedMs)ms · 0 VRAM)")
                    ))
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(combined, forType: .string)
                    self.hudStatus = "Copied \(combined.count) chars (\(res.elapsedMs)ms)"
                } else {
                    self.hudStatus = res.error
                }
            }
        }
    }

    func sendHudPrompt(overridePrompt: String? = nil, displayPrompt: String? = nil, disableTools: Bool = false) {
        let prompt = (overridePrompt ?? hudInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        stopHud()
        if overridePrompt == nil {
            if hudPromptHistory.last != prompt { hudPromptHistory.append(prompt) }
            if hudPromptHistory.count > 30 { hudPromptHistory.removeFirst() }
            hudInput = ""
            hudHistoryCursor = -1
        }

        let shownUser = displayPrompt ?? prompt
        hudTurns.append(HUDTurn(role: "user", text: shownUser))

        var history: [[String: Any]] = []
        let turnsBeforeLast = hudTurns.dropLast()
        for t in turnsBeforeLast {
            history.append(["role": t.role, "content": t.text])
        }
        var finalUserPrompt = prompt
        if turnsBeforeLast.isEmpty && !hudContextText.isEmpty && overridePrompt == nil {
            finalUserPrompt = "\(prompt)\n\nContext:\n\(hudContextText)"
        }
        history.append(["role": "user", "content": finalUserPrompt])

        let assistantTurn = HUDTurn(role: "assistant", text: "")
        let turnID = assistantTurn.id
        hudTurns.append(assistantTurn)
        isHudStreaming = true
        hudStatus = ""

        let attachImage = turnsBeforeLast.isEmpty ? hudImageDataURL : ""
        let req = InferenceRequest(
            messages: history,
            providerID: hudProviderID,
            lang: hudMode == .writing ? "Writing" : "General",
            useDocs: hudUseDocs,
            useTools: hudUseTools && !disableTools && attachImage.isEmpty,
            enableThinking: false,
            imageDataURL: attachImage,
            userQueryForRAG: prompt
        )

        let approvedSnapshot = sessionApprovedGroups
        hudTask = Task { [weak self] in
            guard let self = self else { return }
            await InferenceEngine.shared.streamChat(
                request: req,
                sessionApprovedGroups: approvedSnapshot,
                approvalHandler: { [weak self] toolName, group, title, details in
                    await self?.requestHudApproval(toolName: toolName, group: group, title: title, details: details) ?? (false, false)
                },
                onEvent: { [weak self] ev in
                    Task { @MainActor in
                        self?.handleHudEvent(ev, turnID: turnID)
                    }
                }
            )
            await MainActor.run {
                self.isHudStreaming = false
                self.hudStatus = ""
            }
        }
    }

    private func requestHudApproval(toolName: String, group: String, title: String, details: String) async -> (Bool, Bool) {
        return await withCheckedContinuation { cont in
            let req = ToolApprovalRequest(toolName: toolName, title: title, details: details) { [weak self] approved, allowSession in
                if approved && allowSession {
                    self?.sessionApprovedGroups.insert(group)
                }
                self?.hudPendingApproval = nil
                cont.resume(returning: (approved, allowSession))
            }
            self.hudPendingApproval = req
        }
    }

    private func handleHudEvent(_ ev: InferenceEvent, turnID: UUID) {
        guard let idx = hudTurns.firstIndex(where: { $0.id == turnID }) else { return }
        switch ev {
        case .status(let msg):
            hudStatus = msg
        case .sources(let srcs):
            hudTurns[idx].sources = srcs
        case .thinking(let th):
            hudTurns[idx].thinking += th
        case .delta(let d):
            hudStatus = ""
            hudTurns[idx].text += d
        case .toolStart(let name, let label):
            hudStatus = label
            hudTurns[idx].toolSteps.append(ToolStepRecord(name: name, label: label))
        case .toolResult(let name, let ok, let summary):
            if let tIdx = hudTurns[idx].toolSteps.lastIndex(where: { $0.name == name && !$0.finished }) {
                hudTurns[idx].toolSteps[tIdx].finished = true
                hudTurns[idx].toolSteps[tIdx].ok = ok
                hudTurns[idx].toolSteps[tIdx].summary = summary
            }
            hudStatus = ""
        case .done(let full, let th, let st):
            if !full.isEmpty { hudTurns[idx].text = full }
            if !th.isEmpty { hudTurns[idx].thinking = th }
            hudTurns[idx].stats = st
        case .error(let err):
            hudTurns[idx].text += (hudTurns[idx].text.isEmpty ? "" : "\n\n") + "**Error:** \(err)"
        }
    }

    func continueHudInMainChat() {
        let pairs = hudTurns.map { (role: $0.role, content: $0.text) }
        guard !pairs.isEmpty else {
            appDelegate?.hideHud(restorePreviousApp: false)
            appDelegate?.showMainWindow()
            return
        }
        let conv = SQLiteStore.shared.importConversation(title: "", turns: pairs)
        refreshConversations()
        openConversation(id: conv.id)
        appDelegate?.hideHud(restorePreviousApp: false)
        appDelegate?.showMainWindow()
    }

    func replaceSelectionWithLatestHudAnswer() {
        guard let last = hudTurns.last(where: { $0.role == "assistant" && !$0.text.isEmpty })?.text else { return }
        appDelegate?.replacePreviousAppSelection(with: last) { [weak self] ok, msg in
            Task { @MainActor in
                self?.showToast(msg)
                if !ok { self?.hudStatus = msg }
            }
        }
    }

    // MARK: - Scan Tab (Images + Multi-Page PDFKit + Apple Vision Instant OCR + AI Vision)
    func loadScanImage(dataURL: String, name: String = "Captured Image") {
        scanPDFDoc = nil
        scanPDFPageIndex = 0
        scanPDFPageCount = 0
        scanFileName = name
        scanImageDataURL = dataURL
        scanImageNSImage = decodeDataURLToNSImage(dataURL)
        scanOutput = ""
        scanStatus = ""
        scanBarcodes = []
        selectedTab = .scan
        Task.detached(priority: .utility) {
            let r = VisionOCRManager.shared.recognize(dataURL: dataURL)
            await MainActor.run { self.scanBarcodes = r.barcodes }
        }
    }

    func loadScanFile(url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            guard let doc = PDFDocument(url: url), doc.pageCount > 0 else {
                showToast("Could not open PDF: \(url.lastPathComponent)")
                return
            }
            scanPDFDoc = doc
            scanPDFPageCount = doc.pageCount
            scanPDFPageIndex = 0
            scanFileName = url.lastPathComponent
            renderCurrentScanPDFPage()
            selectedTab = .scan
        } else if let img = NSImage(contentsOf: url), let dURL = encodeNSImageToJPEGDataURL(img, maxDim: 2048) {
            loadScanImage(dataURL: dURL, name: url.lastPathComponent)
        }
    }

    func renderCurrentScanPDFPage() {
        guard let doc = scanPDFDoc, let page = doc.page(at: scanPDFPageIndex),
              let cg = SQLiteStore.renderPDFPage(page, maxDim: 1800) else { return }
        let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        scanImageNSImage = nsImg
        scanImageDataURL = encodeNSImageToJPEGDataURL(nsImg, maxDim: 1800) ?? ""
        scanBarcodes = []
    }

    func runScanInstantVisionOCR() {
        guard !scanImageDataURL.isEmpty else { return }
        scanStatus = "Scanning with Apple Vision…"
        let dURL = scanImageDataURL
        Task.detached(priority: .userInitiated) {
            let res = VisionOCRManager.shared.recognize(dataURL: dURL)
            await MainActor.run {
                self.scanBarcodes = res.barcodes
                if res.ok {
                    self.scanOutput = !res.text.isEmpty ? res.text : res.barcodes.joined(separator: "\n")
                    self.scanStatus = "Apple Vision · \(res.elapsedMs)ms · 0 VRAM"
                } else {
                    self.scanStatus = res.error
                }
            }
        }
    }

    func runScanAIVision(presetPrompt: String? = nil) {
        guard !scanImageDataURL.isEmpty else { return }
        scanTask?.cancel()
        let prompt = (presetPrompt ?? scanPrompt).trimmingCharacters(in: .whitespacesAndNewlines)
        scanOutput = ""
        isScanStreaming = true
        scanStatus = "Analyzing with AI Vision…"

        let req = InferenceRequest(
            messages: [["role": "user", "content": prompt.isEmpty ? "Extract all text cleanly." : prompt]],
            providerID: scanProviderID,
            lang: "General",
            useDocs: false,
            useTools: false,
            imageDataURL: scanImageDataURL,
            maxTokens: 2800,
            temperature: 0.1
        )
        scanTask = Task { [weak self] in
            guard let self = self else { return }
            await InferenceEngine.shared.streamChat(request: req) { ev in
                Task { @MainActor in
                    switch ev {
                    case .status(let s): self.scanStatus = s
                    case .delta(let d): self.scanOutput += d
                    case .done(let full, _, let st):
                        if !full.isEmpty { self.scanOutput = full }
                        self.scanStatus = "\(st.backend) · \(String(format: "%.1fs", st.elapsedS))"
                    case .error(let e):
                        self.scanStatus = e
                        self.scanOutput = "**Error:** \(e)"
                    default: break
                    }
                }
            }
            await MainActor.run { self.isScanStreaming = false }
        }
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanStreaming = false
        scanStatus = ""
    }

    // MARK: - Voice & Speech Output
    func toggleVoice(for target: VoiceTarget) {
        if isVoiceListening {
            appDelegate?.stopVoiceInput()
            isVoiceListening = false
        } else {
            voiceTarget = target
            isVoiceListening = true
            appDelegate?.startVoiceInput(engine: settings.voiceEngine, language: settings.voiceLanguage)
        }
    }

    func handleVoiceTranscript(_ text: String, isFinal: Bool) {
        switch voiceTarget {
        case .chat: chatInput = text
        case .hud: hudInput = text
        }
        if isFinal { isVoiceListening = false }
    }

    func handleVoiceError(_ error: String) {
        isVoiceListening = false
        showToast(error)
    }

    func toggleReadAloud(id: String, text: String) {
        if speakingMessageId == id && VisionOCRManager.shared.isSpeaking {
            VisionOCRManager.shared.stopSpeaking()
            speakingMessageId = nil
        } else {
            speakingMessageId = id
            VisionOCRManager.shared.speak(text)
        }
    }

    // MARK: - Providers & My Files Mutations
    func reloadProviders() {
        providers = ProviderStore.shared.loadAll()
    }

    func addIndexedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Folder"
        if panel.runModal() == .OK, let url = panel.url {
            showToast("Indexing \(url.lastPathComponent)…")
            Task.detached(priority: .utility) {
                let res = SQLiteStore.shared.indexFolder(url.path)
                await MainActor.run {
                    self.refreshDocsStats()
                    self.showToast("Indexed \(res.indexed) files in \(url.lastPathComponent)")
                }
            }
        }
    }

    func removeIndexedFolder(_ path: String) {
        SQLiteStore.shared.removeFolder(path)
        refreshDocsStats()
    }

    func reindexAllFolders() {
        showToast("Re-indexing My Files…")
        Task.detached(priority: .utility) {
            let res = SQLiteStore.shared.indexAll()
            await MainActor.run {
                self.refreshDocsStats()
                self.showToast("Indexed \(res.indexed) updated, \(res.skipped) unchanged")
            }
        }
    }

    func searchIndexedFiles(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            docsSearchResults = []
            return
        }
        docsSearchResults = SQLiteStore.shared.searchDocs(query: trimmed, limit: 12)
    }

    // MARK: - Image Helpers
    private func decodeDataURLToNSImage(_ dataURL: String) -> NSImage? {
        guard !dataURL.isEmpty else { return nil }
        let b64 = dataURL.firstIndex(of: ",").map { String(dataURL[dataURL.index(after: $0)...]) } ?? dataURL
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return nil }
        return NSImage(data: data)
    }

    func encodeNSImageToJPEGDataURL(_ image: NSImage, maxDim: CGFloat) -> String? {
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        let origW = CGFloat(cg.width)
        let origH = CGFloat(cg.height)
        let scale = min(1.0, maxDim / max(1.0, max(origW, origH)))
        let targetW = max(1, Int((origW * scale).rounded()))
        let targetH = max(1, Int((origH * scale).rounded()))

        let rep: NSBitmapImageRep
        if scale < 0.99,
           let ctx = CGContext(data: nil, width: targetW, height: targetH, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            if let scaled = ctx.makeImage() {
                rep = NSBitmapImageRep(cgImage: scaled)
            } else {
                rep = NSBitmapImageRep(cgImage: cg)
            }
        } else {
            rep = NSBitmapImageRep(cgImage: cg)
        }
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.84]) else { return nil }
        return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
    }
}

private extension SQLiteStore {
    func extractTextSafe(url: URL) -> String {
        return SQLiteStore.extractText(from: url)
    }
}
