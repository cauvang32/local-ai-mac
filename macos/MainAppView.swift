import SwiftUI
import Cocoa
import UniformTypeIdentifiers

struct MainAppView: View {
    @ObservedObject var state: AppState
    @State private var renamingConvId: String? = nil
    @State private var renameText: String = ""
    @State private var editingMsgIdx: Int? = nil
    @State private var editingMsgText: String = ""
    @State private var isChatDropTarget = false
    @State private var isScanDropTarget = false
    @State private var paletteQuery = ""

    private let languages = ["General", "Swift", "Python", "TypeScript", "JavaScript", "Rust", "Go", "C++", "SQL", "Shell", "Writing"]

    var body: some View {
        ZStack(alignment: .bottom) {
            HSplitView {
                if state.sidebarVisible {
                    sidebarView
                        .frame(minWidth: 215, idealWidth: 248, maxWidth: 320)
                }

                VStack(spacing: 0) {
                    topBarView
                    Divider()
                    if state.selectedTab == .chat {
                        chatWorkspaceView
                    } else {
                        scanWorkspaceView
                    }
                }
                .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
            }

            if let toast = state.toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(.accentColor)
                    Text(toast)
                        .font(.system(size: 12.5, weight: .medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial)
                .clipShape(Capsule())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $state.showCommandPalette) {
            commandPaletteSheet
        }
        .onChange(of: state.conversationSearch) {
            state.refreshConversations()
        }
    }

    // MARK: - Sidebar (Full-Text Search + Pinned Threads + Conversations)
    private var sidebarView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    state.newChat()
                } label: {
                    Label("New Chat", systemImage: "square.and.pencil")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button {
                    state.appDelegate?.openSettingsWindow()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .help("Settings (⌘,)")
            }
            .padding(10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                TextField("Search chats & messages…", text: $state.conversationSearch)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !state.conversationSearch.isEmpty {
                    Button {
                        state.conversationSearch = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(state.conversations) { conv in
                        sidebarRow(conv)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }

            Divider()

            // Live Engine Status Pill in Sidebar Footer
            Button {
                state.appDelegate?.openSettingsWindow()
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(engineDotColor)
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(engineFooterTitle)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                        Text("\(state.engineStatus.hardware.ramGB) GB RAM · \(state.docsStats.fileCount) files indexed")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.55))
    }

    private func sidebarRow(_ conv: ConversationSummary) -> some View {
        let isSelected = (state.activeConvId == conv.id && state.selectedTab == .chat)
        return Group {
            if renamingConvId == conv.id {
                HStack(spacing: 4) {
                    TextField("Title", text: $renameText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit {
                            state.renameConversation(id: conv.id, newTitle: renameText)
                            renamingConvId = nil
                        }
                    Button("Save") {
                        state.renameConversation(id: conv.id, newTitle: renameText)
                        renamingConvId = nil
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            } else {
                Button {
                    state.openConversation(id: conv.id)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            if conv.pinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.accentColor)
                            }
                            Text(conv.title)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                .lineLimit(1)
                            Spacer()
                        }
                        if !conv.snippet.isEmpty {
                            Text(conv.snippet)
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(conv.pinned ? "Unpin" : "Pin to Top") {
                        state.togglePinConversation(id: conv.id)
                    }
                    Button("Rename…") {
                        renameText = conv.title
                        renamingConvId = conv.id
                    }
                    Button("Export Markdown…") {
                        state.openConversation(id: conv.id)
                        state.exportActiveChatMarkdown()
                    }
                    Divider()
                    Button("Delete", role: .destructive) {
                        state.deleteConversation(id: conv.id)
                    }
                }
            }
        }
    }

    private var engineDotColor: Color {
        let e = state.engineStatus
        if e.llamaRunning || e.ollamaRunning || e.lmStudioRunning || e.mlxRunning { return .green }
        if !state.providers.isEmpty { return .blue }
        return .orange
    }

    private var engineFooterTitle: String {
        let e = state.engineStatus
        if e.llamaRunning { return e.activeGGUF.isEmpty ? "llama-server Active" : e.activeGGUF }
        if e.ollamaRunning { return "Ollama Active" }
        if e.lmStudioRunning { return "LM Studio Active" }
        if e.mlxRunning { return "MLX Active" }
        if !state.providers.isEmpty { return "Cloud Ready" }
        return "Local Engine Idle"
    }

    // MARK: - Top Tab & Controls Bar
    private var topBarView: some View {
        HStack(spacing: 10) {
            Picker("", selection: $state.selectedTab) {
                Label("Chat", systemImage: "bubble.left.and.bubble.right").tag(MainTab.chat)
                Label("Scan & OCR", systemImage: "doc.viewfinder").tag(MainTab.scan)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)

            if state.selectedTab == .chat {
                Picker("Mode", selection: $state.chatLang) {
                    ForEach(languages, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 112)
            }

            Spacer()

            if state.selectedTab == .chat && state.activeConvId != nil {
                Button {
                    state.exportActiveChatMarkdown()
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
                .help("Export Chat as Markdown (⌘E)")
            }

            Button {
                state.appDelegate?.toggleHud()
            } label: {
                Label("Quick HUD", systemImage: "sparkles")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Toggle Floating Quick Ask HUD (⌘⌥Space)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Chat Workspace
    private var chatWorkspaceView: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if state.messages.isEmpty {
                            emptyChatWelcomeView
                        } else {
                            ForEach(Array(state.messages.enumerated()), id: \.element.id) { idx, msg in
                                chatMessageBubble(msg, index: idx)
                                    .id(msg.id)
                            }
                        }

                        if let req = state.pendingApproval {
                            ToolApprovalCardView(request: req)
                                .id("chat-approval")
                        }

                        if !state.chatStatusBanner.isEmpty && state.isChatStreaming {
                            HStack(spacing: 7) {
                                ProgressView().controlSize(.small)
                                Text(state.chatStatusBanner)
                                    .font(.system(size: 12))
                                    .foregroundColor(.secondary)
                            }
                            .padding(.horizontal, 4)
                            .id("chat-status")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .frame(maxWidth: 880)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: state.messages.last?.content) {
                    if let last = state.messages.last?.id {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
                .onChange(of: state.pendingApproval?.id) {
                    if state.pendingApproval != nil {
                        proxy.scrollTo("chat-approval", anchor: .bottom)
                    }
                }
            }

            Divider()

            chatComposerView
        }
        .overlay(
            RoundedRectangle(cornerRadius: 0)
                .strokeBorder(Color.accentColor, lineWidth: isChatDropTarget ? 3 : 0)
        )
        .onDrop(of: [.fileURL], isTargeted: $isChatDropTarget) { providers in
            var collected: [URL] = []
            let group = DispatchGroup()
            for p in providers {
                group.enter()
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let u = url { collected.append(u) }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                state.attachFileURLs(collected)
            }
            return true
        }
    }

    private var emptyChatWelcomeView: some View {
        VStack(spacing: 16) {
            Spacer().frame(height: 24)
            Image(systemName: "sparkles")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.linearGradient(colors: [.accentColor, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))

            Text("Local AI for macOS")
                .font(.system(size: 22, weight: .semibold))

            Text("Pure native Swift · Private on-device or Cloud · Connected to your Mac apps")
                .font(.system(size: 13))
                .foregroundColor(.secondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                starterCard("Daily Briefing", icon: "sun.max", subtitle: "Weather + Calendar + Reminders") {
                    state.sendChatMessage(overridePrompt: "Check my local weather, Apple Calendar events for today and tomorrow, and incomplete Reminders, then summarize my day.")
                }
                starterCard("Apple Music", icon: "music.note", subtitle: "Now playing & playlist controls") {
                    state.sendChatMessage(overridePrompt: "Check what's currently playing in Apple Music and list my playlists.")
                }
                starterCard("Chrome & Safari", icon: "globe", subtitle: "Summarize active tab & open tabs") {
                    state.sendChatMessage(overridePrompt: "List my open browser tabs and summarize the active page.")
                }
                starterCard("Apple Notes", icon: "note.text", subtitle: "Search & synthesize your notes") {
                    state.sendChatMessage(overridePrompt: "List my most recent Apple Notes and summarize what they're about.")
                }
                starterCard("Apple Messages", icon: "message", subtitle: "Check recent conversations") {
                    state.sendChatMessage(overridePrompt: "Show my recent Apple Messages chats.")
                }
                starterCard("Mac Health", icon: "cpu", subtitle: "Battery, storage, RAM & apps") {
                    state.sendChatMessage(overridePrompt: "Check my Mac's system status (battery, memory, free storage, running apps).")
                }
            }
            .padding(.top, 8)
            .frame(maxWidth: 700)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private func starterCard(_ title: String, icon: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundColor(.accentColor)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func chatMessageBubble(_ msg: ChatMessageItem, index: Int) -> some View {
        VStack(alignment: msg.role == "user" ? .trailing : .leading, spacing: 6) {
            if msg.role == "user" {
                if editingMsgIdx == index {
                    VStack(alignment: .trailing, spacing: 6) {
                        TextEditor(text: $editingMsgText)
                            .font(.system(size: 13))
                            .frame(minHeight: 60, maxHeight: 160)
                            .padding(6)
                            .background(Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor))
                        HStack(spacing: 8) {
                            Button("Cancel") { editingMsgIdx = nil }
                                .controlSize(.small)
                            Button("Save & Resend") {
                                let updated = editingMsgText
                                editingMsgIdx = nil
                                state.editAndResend(messageIndex: index, newContent: updated)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: 620)
                } else {
                    HStack {
                        Spacer(minLength: 60)
                        VStack(alignment: .trailing, spacing: 4) {
                            if !msg.attachmentNames.isEmpty {
                                HStack(spacing: 4) {
                                    ForEach(msg.attachmentNames, id: \.self) { name in
                                        Label(name, systemImage: "paperclip")
                                            .font(.system(size: 10.5))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Color.accentColor.opacity(0.18))
                                            .clipShape(Capsule())
                                    }
                                }
                            }
                            Text(msg.content)
                                .font(.system(size: 13.5))
                                .textSelection(.enabled)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 9)
                                .background(Color.accentColor.opacity(0.16))
                                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))

                            HStack(spacing: 8) {
                                Button {
                                    editingMsgIdx = index
                                    editingMsgText = msg.content
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                        .font(.system(size: 10.5))
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(.secondary)

                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(msg.content, forType: .string)
                                    state.showToast("Copied prompt")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 10.5))
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(.secondary)
                            }
                            .padding(.trailing, 4)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ToolStepsStripView(steps: msg.toolSteps)
                    ThinkingDisclosureView(thinking: msg.thinking)

                    if !msg.sources.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(msg.sources) { src in
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: src.filePath)])
                                    } label: {
                                        Label("\(src.fileName):\(src.startLine)-\(src.endLine)", systemImage: "doc.text")
                                            .font(.system(size: 10.5))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }

                    if !msg.content.isEmpty {
                        MarkdownContentView(markdown: msg.content, fontSize: 13.5)
                    } else if state.isChatStreaming && index == state.messages.count - 1 {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Generating…")
                                .font(.system(size: 12.5))
                                .foregroundColor(.secondary)
                        }
                    }

                    // Assistant Action Strip
                    if !msg.content.isEmpty {
                        HStack(spacing: 10) {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(msg.content, forType: .string)
                                state.showToast("Copied response")
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(.secondary)

                            Button {
                                state.toggleReadAloud(id: msg.id, text: msg.content)
                            } label: {
                                Label(state.speakingMessageId == msg.id ? "Stop" : "Read", systemImage: state.speakingMessageId == msg.id ? "stop.circle" : "speaker.wave.2")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(state.speakingMessageId == msg.id ? .accentColor : .secondary)

                            if index == state.messages.count - 1 && !state.isChatStreaming {
                                Button {
                                    state.regenerateLastResponse()
                                } label: {
                                    Label("Regenerate", systemImage: "arrow.clockwise")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(.secondary)
                            }

                            Spacer()

                            if let st = msg.stats {
                                Text("\(st.backend) · \(String(format: "%.1fs", st.elapsedS))\(st.tps > 0 ? " · \(String(format: "%.1f", st.tps)) tok/s" : "")")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.03))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    // MARK: - Composer with `/` Slash Templates, Attachments, Voice & Controls
    private var matchingTemplates: [PromptTemplate] {
        let trimmed = state.chatInput.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/"), !trimmed.contains("\n") else { return [] }
        let q = trimmed.lowercased()
        return state.settings.promptTemplates.filter {
            $0.cmd.lowercased().hasPrefix(q) || $0.label.lowercased().contains(q.dropFirst())
        }
    }

    private var chatComposerView: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Slash Template Suggestions
            if !matchingTemplates.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(matchingTemplates.prefix(6)) { tpl in
                        Button {
                            state.chatInput = tpl.prompt
                        } label: {
                            HStack(spacing: 8) {
                                Text(tpl.cmd)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.accentColor)
                                Text(tpl.label)
                                    .font(.system(size: 12))
                                    .foregroundColor(.primary)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
            }

            // Attached Files Chips
            if !state.chatAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.chatAttachments) { att in
                            HStack(spacing: 5) {
                                Image(systemName: att.isImage ? "photo" : "doc.text")
                                    .font(.system(size: 11))
                                Text(att.name)
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                                Button {
                                    state.chatAttachments.removeAll { $0.id == att.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.12))
                            .clipShape(Capsule())
                        }
                    }
                }
            }

            // Input Row
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = true
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK {
                        state.attachFileURLs(panel.urls)
                    }
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 15))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 7)
                .help("Attach files or images (or drag & drop)")

                Button {
                    state.toggleVoice(for: .chat)
                } label: {
                    Image(systemName: state.isVoiceListening && state.voiceTarget == .chat ? "mic.fill" : "mic")
                        .font(.system(size: 15))
                        .foregroundColor(state.isVoiceListening && state.voiceTarget == .chat ? .red : .secondary)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 7)
                .help("Voice Dictation")

                TextField("Ask anything or type / for templates…", text: $state.chatInput, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .lineLimit(1...7)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.14)))
                    .onSubmit {
                        if !NSEvent.modifierFlags.contains(.shift) {
                            state.sendChatMessage()
                        }
                    }

                if state.isChatStreaming {
                    Button {
                        state.stopChat()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.regular)
                    .padding(.bottom, 2)
                } else {
                    Button {
                        state.sendChatMessage()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 26))
                            .foregroundColor(
                                (state.chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && state.chatAttachments.isEmpty)
                                    ? .secondary.opacity(0.35) : .accentColor
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(state.chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && state.chatAttachments.isEmpty)
                    .padding(.bottom, 2)
                }
            }

            // Feature Toggles Bar
            HStack(spacing: 14) {
                Toggle("Mac Tools", isOn: $state.chatUseTools)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11.5))

                Toggle("My Files (\(state.docsStats.fileCount))", isOn: $state.chatUseDocs)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11.5))
                    .disabled(state.docsStats.chunkCount == 0)

                Toggle("Think", isOn: $state.chatUseThinking)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11.5))

                if state.settings.enabledTools["computer_use"] == true {
                    Label("Computer Use ON", systemImage: "cursorarrow.click.2")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.orange)
                }
                if state.settings.enabledTools["terminal"] == true {
                    Label("Terminal ON", systemImage: "terminal")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.orange)
                }

                Spacer()

                Text("⏎ Send · ⇧⏎ Newline · / Templates")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 880)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Scan & OCR Split Workspace
    private var scanWorkspaceView: some View {
        HSplitView {
            // Left: Image / Multi-Page PDF Viewer
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.image, .pdf]
                        if panel.runModal() == .OK, let u = panel.url {
                            state.loadScanFile(url: u)
                        }
                    } label: {
                        Label("Open Image / PDF", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        state.appDelegate?.triggerQuickOcr()
                    } label: {
                        Label("Capture Screen", systemImage: "viewfinder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    if state.scanPDFPageCount > 1 {
                        HStack(spacing: 6) {
                            Button {
                                if state.scanPDFPageIndex > 0 {
                                    state.scanPDFPageIndex -= 1
                                    state.renderCurrentScanPDFPage()
                                }
                            } label: { Image(systemName: "chevron.left") }
                            .disabled(state.scanPDFPageIndex == 0)

                            Text("Page \(state.scanPDFPageIndex + 1) / \(state.scanPDFPageCount)")
                                .font(.system(size: 11.5).monospacedDigit())

                            Button {
                                if state.scanPDFPageIndex < state.scanPDFPageCount - 1 {
                                    state.scanPDFPageIndex += 1
                                    state.renderCurrentScanPDFPage()
                                }
                            } label: { Image(systemName: "chevron.right") }
                            .disabled(state.scanPDFPageIndex >= state.scanPDFPageCount - 1)
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.03))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(isScanDropTarget ? Color.accentColor : Color.primary.opacity(0.1), style: StrokeStyle(lineWidth: isScanDropTarget ? 2 : 1, dash: state.scanImageNSImage == nil ? [6] : []))
                        )

                    if let img = state.scanImageNSImage {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .padding(12)
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "doc.viewfinder")
                                .font(.system(size: 36))
                                .foregroundColor(.secondary)
                            Text("Drop an image or PDF here")
                                .font(.system(size: 14, weight: .medium))
                            Text("Supports Instant Apple Vision OCR (<200ms, 0 VRAM), QR codes, or AI Vision analysis.")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 280)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .onDrop(of: [.fileURL], isTargeted: $isScanDropTarget) { providers in
                    if let first = providers.first {
                        _ = first.loadObject(ofClass: URL.self) { url, _ in
                            if let u = url { Task { @MainActor in state.loadScanFile(url: u) } }
                        }
                    }
                    return true
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity)

            // Right: OCR Controls & Output
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        state.runScanInstantVisionOCR()
                    } label: {
                        Label("Instant Text (Apple Vision)", systemImage: "bolt.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(state.scanImageDataURL.isEmpty)

                    Picker("", selection: $state.scanProviderID) {
                        Text("On-Device Vision").tag("")
                        ForEach(state.providers) { p in
                            Text("Cloud · \(p.name)").tag(p.id)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 180)

                    Spacer()

                    if !state.scanOutput.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(state.scanOutput, forType: .string)
                            state.showToast("Copied scan output")
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                // AI Vision Preset Pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        scanPreset("Extract Text", "Extract all text cleanly, preserving headings, lists, and layout.")
                        scanPreset("Table → Markdown", "Extract all tables from this image into clean GitHub-Flavored Markdown tables.")
                        scanPreset("Explain", "Explain what is shown in this image clearly and concisely.")
                        scanPreset("Summarize", "Summarize the key points from this document in bullet points.")
                        scanPreset("Translate EN ↔ VI", "Extract and translate the text naturally between English and Vietnamese.")
                    }
                }

                if !state.scanBarcodes.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(state.scanBarcodes, id: \.self) { code in
                            Button {
                                if let u = URL(string: code), u.scheme == "http" || u.scheme == "https" {
                                    NSWorkspace.shared.open(u)
                                } else {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(code, forType: .string)
                                    state.showToast("Copied QR code")
                                }
                            } label: {
                                Label("QR: \(String(code.prefix(40)))", systemImage: "qrcode")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                HStack(spacing: 6) {
                    TextField("Custom AI Vision prompt…", text: $state.scanPrompt)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .onSubmit { state.runScanAIVision() }

                    if state.isScanStreaming {
                        Button("Stop") { state.stopScan() }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .controlSize(.small)
                    } else {
                        Button("Run AI Vision") { state.runScanAIVision() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(state.scanImageDataURL.isEmpty)
                    }
                }

                if !state.scanStatus.isEmpty {
                    Text(state.scanStatus)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Divider()

                ScrollView {
                    if state.scanOutput.isEmpty {
                        Text("Run Instant Text (Apple Vision) or AI Vision to extract text, tables, or explanations.")
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                    } else {
                        MarkdownContentView(markdown: state.scanOutput, fontSize: 13)
                    }
                }

                if !state.scanOutput.isEmpty {
                    HStack {
                        Spacer()
                        Button {
                            state.newChat()
                            state.chatInput = "Regarding \(state.scanFileName.isEmpty ? "this scan" : state.scanFileName):\n\n\(state.scanOutput)"
                        } label: {
                            Label("Send to Chat", systemImage: "arrow.right.circle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(12)
            .frame(minWidth: 320, maxWidth: .infinity)
        }
    }

    private func scanPreset(_ title: String, _ prompt: String) -> some View {
        Button(title) {
            state.scanPrompt = prompt
            state.runScanAIVision(presetPrompt: prompt)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(state.scanImageDataURL.isEmpty)
    }

    // MARK: - Command Palette Sheet (⌘K)
    private var commandPaletteSheet: some View {
        let items: [(title: String, icon: String, shortcut: String, action: () -> Void)] = [
            ("New Chat", "square.and.pencil", "⌘N", { state.newChat() }),
            ("Open Quick Ask HUD", "sparkles", "⌘⌥Space", { state.appDelegate?.toggleHud() }),
            ("Capture Screen Area to HUD", "viewfinder", "⌘⇧S", { state.appDelegate?.triggerQuickOcr() }),
            ("Pick Window or Display", "macwindow.on.rectangle", "⌘⇧D", { state.appDelegate?.triggerWindowPickerScan() }),
            ("Instant Screen OCR to Clipboard", "doc.text.viewfinder", "⌘⇧⌥O", { state.appDelegate?.triggerHeadlessOcr() }),
            ("Writing Tools on Selection", "wand.and.stars", "⌘⇧⌥W", { state.appDelegate?.triggerWritingToolsHud() }),
            ("Switch to Scan & OCR Tab", "doc.viewfinder", "⌘2", { state.selectedTab = .scan }),
            ("Export Current Chat as Markdown", "square.and.arrow.up", "⌘E", { state.exportActiveChatMarkdown() }),
            ("Open Settings…", "gearshape", "⌘,", { state.appDelegate?.openSettingsWindow() }),
            ("Toggle Float Window on Top", "pin", "⌥⌘T", { state.appDelegate?.toggleAlwaysOnTop() }),
            ("Release Local Engine RAM/VRAM", "moon.zzz", "", {
                LlamaEngineManager.shared.stopLlamaServer()
                Task { await state.refreshEngineStatus() }
                state.showToast("Released local model memory")
            }),
        ]
        let filtered = paletteQuery.isEmpty ? items : items.filter { $0.title.localizedCaseInsensitiveContains(paletteQuery) }

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("Type a command…", text: $paletteQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                Button("Esc") { state.showCommandPalette = false }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, item in
                        Button {
                            state.showCommandPalette = false
                            paletteQuery = ""
                            item.action()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.icon)
                                    .foregroundColor(.accentColor)
                                    .frame(width: 18)
                                Text(item.title)
                                    .font(.system(size: 13))
                                Spacer()
                                if !item.shortcut.isEmpty {
                                    Text(item.shortcut)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(6)
            }
        }
        .frame(width: 440, height: 380)
    }
}
