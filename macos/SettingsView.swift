import SwiftUI
import Cocoa

struct SettingsView: View {
    @ObservedObject var state: AppState
    @State private var selectedSettingsTab = 0

    // Cloud Provider editor state
    @State private var cloudPreset = "openai"
    @State private var cloudName = ""
    @State private var cloudBaseURL = CloudPreset.find("openai").baseURL
    @State private var cloudModel = CloudPreset.find("openai").defaultModel
    @State private var cloudApiKey = ""
    @State private var editingProviderId = ""
    @State private var testingProviderId: String? = nil
    @State private var testStatusMsg: String = ""

    // Tool test output
    @State private var toolTestOutput: String = ""
    @State private var testingToolName: String? = nil

    // Docs search
    @State private var docsSearchQuery: String = ""

    var body: some View {
        TabView(selection: $selectedSettingsTab) {
            macToolsTab
                .tabItem { Label("Mac Apps & Tools", systemImage: "macwindow.badge.plus") }
                .tag(0)

            engineModelsTab
                .tabItem { Label("Engine & Models", systemImage: "cpu") }
                .tag(1)

            cloudProvidersTab
                .tabItem { Label("Cloud APIs", systemImage: "cloud") }
                .tag(2)

            myFilesTab
                .tabItem { Label("My Files", systemImage: "folder") }
                .tag(3)

            voiceShortcutsTab
                .tabItem { Label("Voice & Shortcuts", systemImage: "keyboard") }
                .tag(4)
        }
        .frame(width: 760, height: 610)
        .onAppear {
            state.refreshPermissions()
            state.refreshDocsStats()
            Task { await state.refreshEngineStatus() }
        }
    }

    // MARK: - 1. Mac Apps, Terminal & Computer Use
    private var macToolsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Native macOS Apps & Automation")
                            .font(.system(size: 16, weight: .semibold))
                        Text("Allow Local AI to continuously chain tools across your Mac apps in a single turn.")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Toggle("Enable Mac Tools", isOn: $state.settings.macToolsEnabled)
                        .toggleStyle(.switch)
                        .onChange(of: state.settings.macToolsEnabled) { state.saveSettings() }
                }

                if !toolTestOutput.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.seal.fill").foregroundColor(.accentColor)
                        Text(toolTestOutput)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button { toolTestOutput = "" } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                // Standard Mac App Integrations
                VStack(spacing: 8) {
                    ForEach(ToolGroupInfo.all.filter { $0.id != "terminal" && $0.id != "computer_use" }) { group in
                        toolGroupRow(group, isAdvanced: false)
                    }
                }

                Divider().padding(.vertical, 4)

                // Power Tools (Opt-in & Approval-Gated)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundColor(.orange)
                        Text("Power Tools (Opt-In · Approval-Gated)")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    Text("Off by default. Mutating Terminal commands, sending Apple Messages, and all Computer Use clicks/typing/hotkeys prompt for your explicit Allow Once / Allow for Session / Deny approval and refuse macOS Security, Keychain, or password fields.")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)

                    ForEach(ToolGroupInfo.all.filter { $0.id == "terminal" || $0.id == "computer_use" }) { group in
                        toolGroupRow(group, isAdvanced: true)
                    }
                }
            }
            .padding(20)
        }
    }

    private func toolGroupRow(_ group: ToolGroupInfo, isAdvanced: Bool) -> some View {
        let binding = Binding<Bool>(
            get: { state.settings.enabledTools[group.id] ?? group.defaultEnabled },
            set: { val in
                state.settings.enabledTools[group.id] = val
                state.saveSettings()
            }
        )
        return HStack(spacing: 12) {
            Image(systemName: group.symbol)
                .font(.system(size: 16))
                .foregroundColor(isAdvanced ? .orange : .accentColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name)
                    .font(.system(size: 13, weight: .medium))
                Text(group.description)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            }
            Spacer()
            if let testName = group.testToolName {
                Button(testingToolName == testName ? "Testing…" : "Test") {
                    testingToolName = testName
                    Task.detached(priority: .userInitiated) {
                        let args: [String: Any] = testName == "music_control" ? ["action": "now_playing"] : [:]
                        let res = MacToolsManager.shared.execute(name: testName, arguments: args)
                        let msg = (res["summary"] as? String) ?? (res["error"] as? String) ?? "Done"
                        await MainActor.run {
                            self.testingToolName = nil
                            self.toolTestOutput = "\(group.name): \(msg)"
                            self.state.refreshPermissions()
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(testingToolName != nil)
            }
            Toggle("", isOn: binding)
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!state.settings.macToolsEnabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isAdvanced ? Color.orange.opacity(0.06) : Color.primary.opacity(0.035))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isAdvanced ? Color.orange.opacity(0.28) : Color.primary.opacity(0.07))
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    // MARK: - 2. Engine & On-Device Models
    private var engineModelsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Hardware & Live Status Card
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("On-Device AI Engine")
                                .font(.system(size: 16, weight: .semibold))
                            Text("\(state.engineStatus.hardware.ramGB) GB RAM · \(state.engineStatus.hardware.gpuName) · \(state.engineStatus.hardware.onBattery ? "On Battery" : "AC Power")")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button {
                            Task { await state.refreshEngineStatus() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    HStack(spacing: 12) {
                        statusBadge("llama-server", active: state.engineStatus.llamaRunning)
                        statusBadge("Ollama", active: state.engineStatus.ollamaRunning)
                        statusBadge("LM Studio", active: state.engineStatus.lmStudioRunning)
                        statusBadge("MLX", active: state.engineStatus.mlxRunning)
                        Spacer()
                        if state.engineStatus.llamaRunning {
                            Button("Release VRAM / Sleep") {
                                LlamaEngineManager.shared.stopLlamaServer()
                                Task { await state.refreshEngineStatus() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if state.engineStatus.llamaBin.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle").foregroundColor(.accentColor)
                            Text("llama-server is not installed yet. Install it in 1 click to run GGUF models privately on-device.")
                                .font(.system(size: 12))
                            Spacer()
                            if state.runtimeInstall.status == "downloading" {
                                Button("Cancel") { LlamaEngineManager.shared.cancelRuntimeInstall() }
                                    .controlSize(.small)
                            } else {
                                Button("Install llama-server") {
                                    LlamaEngineManager.shared.installMacLlamaServer()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                        .padding(10)
                        .background(Color.accentColor.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        Text("Binary: \(state.engineStatus.llamaBin)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    if state.runtimeInstall.status == "downloading" || state.runtimeInstall.status == "error" {
                        VStack(alignment: .leading, spacing: 4) {
                            if state.runtimeInstall.status == "downloading" {
                                ProgressView(value: state.runtimeInstall.percent, total: 100)
                                Text("\(state.runtimeInstall.label) (\(Int(state.runtimeInstall.percent))%)")
                                    .font(.system(size: 11)).foregroundColor(.secondary)
                            } else {
                                Text(state.runtimeInstall.error).font(.system(size: 11)).foregroundColor(.red)
                            }
                        }
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // Power & Auto-Wake Settings
                VStack(alignment: .leading, spacing: 10) {
                    Text("Auto-Wake & Idle Memory Sleep")
                        .font(.system(size: 13.5, weight: .semibold))
                    HStack(spacing: 18) {
                        Toggle("Auto-Wake engine when chatting", isOn: $state.settings.autoWake)
                            .onChange(of: state.settings.autoWake) { state.saveSettings() }
                        Toggle("CPU-only mode", isOn: $state.settings.cpuOnly)
                            .onChange(of: state.settings.cpuOnly) { state.saveSettings() }
                    }
                    HStack(spacing: 20) {
                        Picker("AC Idle Sleep:", selection: $state.settings.idleSleepAcMin) {
                            Text("Never").tag(0)
                            Text("10 min").tag(10)
                            Text("30 min").tag(30)
                            Text("60 min").tag(60)
                        }
                        .frame(width: 210)
                        .onChange(of: state.settings.idleSleepAcMin) { state.saveSettings() }

                        Picker("Battery Idle Sleep:", selection: $state.settings.idleSleepBattMin) {
                            Text("Never").tag(0)
                            Text("5 min").tag(5)
                            Text("15 min").tag(15)
                            Text("30 min").tag(30)
                        }
                        .frame(width: 230)
                        .onChange(of: state.settings.idleSleepBattMin) { state.saveSettings() }
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // Local Installed GGUF Models
                if !state.engineStatus.ggufFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Installed Local Models (.gguf)")
                            .font(.system(size: 13.5, weight: .semibold))
                        ForEach(state.engineStatus.ggufFiles) { g in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(g.name).font(.system(size: 12.5, weight: .medium))
                                    Text("\(g.sizeGB) GB\(g.mmproj.isEmpty ? "" : " · Vision mmproj ready")")
                                        .font(.system(size: 11)).foregroundColor(.secondary)
                                }
                                Spacer()
                                if state.engineStatus.llamaRunning && state.engineStatus.activeGGUF == g.name {
                                    Label("Active", systemImage: "checkmark.circle.fill")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(.green)
                                } else {
                                    Button("Load Model") {
                                        state.showToast("Loading \(g.name)…")
                                        Task {
                                            let (_, msg) = await LlamaEngineManager.shared.startLlamaServer(modelPath: g.path, cpuOnly: state.settings.cpuOnly)
                                            await state.refreshEngineStatus()
                                            state.showToast(msg)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(10)
                            .background(Color.primary.opacity(0.03))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                // Recommended Catalog Downloader
                VStack(alignment: .leading, spacing: 8) {
                    Text("Download Recommended Models")
                        .font(.system(size: 13.5, weight: .semibold))

                    if state.modelDownload.status == "downloading" {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(state.modelDownload.label).font(.system(size: 12, weight: .medium))
                                Spacer()
                                Text("\(String(format: "%.1f", state.modelDownload.downloadedMB)) / \(String(format: "%.1f", state.modelDownload.totalMB)) MB")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundColor(.secondary)
                                Button("Cancel") { LlamaEngineManager.shared.cancelModelDownload() }
                                    .controlSize(.mini)
                            }
                            ProgressView(value: state.modelDownload.percent, total: 100)
                        }
                        .padding(10)
                        .background(Color.accentColor.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else if state.modelDownload.status == "error" {
                        Text("Download error: \(state.modelDownload.error)")
                            .font(.system(size: 11.5)).foregroundColor(.red)
                    }

                    ForEach(ModelCatalogEntry.catalog) { entry in
                        let installed = state.engineStatus.installedCatalogIDs.contains(entry.id)
                        let badge = LlamaEngineManager.shared.recommendationBadge(for: entry.id)
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(entry.name).font(.system(size: 13, weight: .semibold))
                                    Text(entry.sizeLabel).font(.system(size: 11)).foregroundColor(.secondary)
                                    if !badge.isEmpty {
                                        Text(badge)
                                            .font(.system(size: 10, weight: .medium))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.accentColor.opacity(0.14))
                                            .foregroundColor(.accentColor)
                                            .clipShape(Capsule())
                                    }
                                }
                                Text(entry.description)
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if installed {
                                Label("Installed", systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(.green)
                            } else {
                                Button("Download") {
                                    LlamaEngineManager.shared.downloadCatalogModel(id: entry.id)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(state.modelDownload.status == "downloading")
                            }
                        }
                        .padding(10)
                        .background(Color.primary.opacity(0.03))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .padding(20)
        }
    }

    private func statusBadge(_ label: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Circle().fill(active ? Color.green : Color.secondary.opacity(0.35)).frame(width: 7, height: 7)
            Text(label).font(.system(size: 11.5, weight: active ? .medium : .regular))
                .foregroundColor(active ? .primary : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.04))
        .clipShape(Capsule())
    }

    // MARK: - 3. Cloud Providers (macOS Keychain)
    private var cloudProvidersTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cloud AI Providers")
                            .font(.system(size: 16, weight: .semibold))
                        Text("API keys are encrypted in macOS Keychain. Connect OpenAI, Gemini, Claude, OpenRouter, DeepSeek, or Groq.")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Label("Keychain", systemImage: "key.fill")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.14))
                        .foregroundColor(.green)
                        .clipShape(Capsule())
                }

                if !testStatusMsg.isEmpty {
                    Text(testStatusMsg)
                        .font(.system(size: 12))
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                // Saved Providers List
                if !state.providers.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(state.providers) { p in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(p.name).font(.system(size: 13, weight: .semibold))
                                        if p.isDefault {
                                            Text("Default")
                                                .font(.system(size: 10, weight: .medium))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.18))
                                                .foregroundColor(.accentColor)
                                                .clipShape(Capsule())
                                        }
                                    }
                                    Text("\(p.model) · \(p.maskedKey)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Button(testingProviderId == p.id ? "Testing…" : "Test") {
                                    testingProviderId = p.id
                                    Task {
                                        let (_, msg) = await InferenceEngine.shared.testProvider(p)
                                        testingProviderId = nil
                                        testStatusMsg = msg
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(testingProviderId != nil)

                                Button("Edit") {
                                    editingProviderId = p.id
                                    cloudPreset = p.preset
                                    cloudName = p.name
                                    cloudBaseURL = p.baseURL
                                    cloudModel = p.model
                                    cloudApiKey = ""
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button(role: .destructive) {
                                    ProviderStore.shared.delete(id: p.id)
                                    state.reloadProviders()
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(10)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                // Add / Edit Form
                VStack(alignment: .leading, spacing: 10) {
                    Text(editingProviderId.isEmpty ? "Add Cloud Provider" : "Edit Provider")
                        .font(.system(size: 13.5, weight: .semibold))

                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("Preset:").font(.system(size: 12)).foregroundColor(.secondary)
                            Picker("", selection: $cloudPreset) {
                                ForEach(CloudPreset.all) { pr in
                                    Text(pr.label).tag(pr.id)
                                }
                            }
                            .labelsHidden()
                            .onChange(of: cloudPreset) { _, newP in
                                let info = CloudPreset.find(newP)
                                cloudBaseURL = info.baseURL
                                cloudModel = info.defaultModel
                            }
                        }
                        GridRow {
                            Text("Label:").font(.system(size: 12)).foregroundColor(.secondary)
                            TextField("Display name (optional)", text: $cloudName).textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Model:").font(.system(size: 12)).foregroundColor(.secondary)
                            TextField("Model ID", text: $cloudModel).textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Base URL:").font(.system(size: 12)).foregroundColor(.secondary)
                            TextField("https://…", text: $cloudBaseURL).textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("API Key:").font(.system(size: 12)).foregroundColor(.secondary)
                            SecureField(editingProviderId.isEmpty ? "sk-…" : "Leave blank to keep existing Keychain key", text: $cloudApiKey)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    HStack {
                        Button(editingProviderId.isEmpty ? "Save to Keychain" : "Update Provider") {
                            _ = ProviderStore.shared.upsert(
                                name: cloudName,
                                preset: cloudPreset,
                                baseURL: cloudBaseURL,
                                model: cloudModel,
                                apiKey: cloudApiKey,
                                id: editingProviderId
                            )
                            state.reloadProviders()
                            editingProviderId = ""
                            cloudName = ""
                            cloudApiKey = ""
                            testStatusMsg = "Saved provider securely in macOS Keychain."
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)

                        if !editingProviderId.isEmpty {
                            Button("Cancel Edit") {
                                editingProviderId = ""
                                cloudName = ""
                                cloudApiKey = ""
                            }
                        }
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(20)
        }
    }

    // MARK: - 4. My Files (Local SQLite FTS5 RAG)
    private var myFilesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("My Files (Private Local Knowledge Base)")
                            .font(.system(size: 16, weight: .semibold))
                        Text("\(state.docsStats.fileCount) files · \(state.docsStats.chunkCount) indexed chunks · \(String(format: "%.1f", Double(state.docsStats.dbSizeBytes) / (1024 * 1024))) MB SQLite FTS5")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("Re-index All") { state.reindexAllFolders() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Add Folder…") { state.addIndexedFolder() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }

                if state.docsStats.folders.isEmpty {
                    Text("No folders indexed yet. Click 'Add Folder…' to index Markdown, PDFs (with Apple Vision OCR for scans), Word docs, RTF, and source code.")
                        .font(.system(size: 12.5))
                        .foregroundColor(.secondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.03))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    VStack(spacing: 6) {
                        ForEach(state.docsStats.folders, id: \.self) { folder in
                            HStack {
                                Image(systemName: "folder.fill").foregroundColor(.accentColor)
                                Text(folder).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                                Spacer()
                                Button {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder)
                                } label: {
                                    Image(systemName: "arrow.up.right.square")
                                }
                                .buttonStyle(.borderless)
                                Button(role: .destructive) {
                                    state.removeIndexedFolder(folder)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.035))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                Divider()

                Text("Instant Local File Search")
                    .font(.system(size: 13.5, weight: .semibold))
                HStack {
                    TextField("Search across indexed files…", text: $docsSearchQuery)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { state.searchIndexedFiles(docsSearchQuery) }
                    Button("Search") { state.searchIndexedFiles(docsSearchQuery) }
                        .buttonStyle(.bordered)
                }

                ForEach(state.docsSearchResults) { hit in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\((hit.filePath as NSString).lastPathComponent) : lines \(hit.startLine)-\(hit.endLine)")
                                .font(.system(size: 12, weight: .semibold))
                            Spacer()
                            Button("Reveal") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: hit.filePath)])
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                        }
                        Text(String(hit.content.prefix(240)))
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                    }
                    .padding(9)
                    .background(Color.primary.opacity(0.03))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(20)
        }
    }

    // MARK: - 5. Voice, Shortcuts & Privacy Permissions
    private var voiceShortcutsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Voice Input
                VStack(alignment: .leading, spacing: 10) {
                    Text("Voice Input (Dictation)")
                        .font(.system(size: 14.5, weight: .semibold))
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("Engine:").font(.system(size: 12)).foregroundColor(.secondary)
                            Picker("", selection: $state.settings.voiceEngine) {
                                Text("Apple On-Device Speech").tag("apple")
                                Text("whisper.cpp (Local CLI)").tag("whisper")
                                Text("TinyASR (Local CLI)").tag("tinyasr")
                                Text("Cloud Whisper (OpenAI / Groq)").tag("cloud")
                            }
                            .labelsHidden()
                            .onChange(of: state.settings.voiceEngine) { state.saveSettings() }
                        }
                        GridRow {
                            Text("Language:").font(.system(size: 12)).foregroundColor(.secondary)
                            Picker("", selection: $state.settings.voiceLanguage) {
                                Text("System Default").tag("")
                                Text("English (US)").tag("en-US")
                                Text("Vietnamese").tag("vi-VN")
                                Text("Japanese").tag("ja-JP")
                                Text("Chinese (Simplified)").tag("zh-CN")
                                Text("Korean").tag("ko-KR")
                                Text("French").tag("fr-FR")
                                Text("German").tag("de-DE")
                            }
                            .labelsHidden()
                            .onChange(of: state.settings.voiceLanguage) { state.saveSettings() }
                        }
                        if state.settings.voiceEngine == "whisper" {
                            GridRow {
                                Text("Whisper Model:").font(.system(size: 12)).foregroundColor(.secondary)
                                TextField("/path/to/ggml-base.bin", text: $state.settings.whisperModelPath)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: state.settings.whisperModelPath) { state.saveSettings() }
                            }
                        }
                        if state.settings.voiceEngine == "tinyasr" {
                            GridRow {
                                Text("TinyASR CLI:").font(.system(size: 12)).foregroundColor(.secondary)
                                TextField("tinyasr-cli {wav}", text: $state.settings.tinyasrCmd)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: state.settings.tinyasrCmd) { state.saveSettings() }
                            }
                        }
                    }
                }
                .padding(14)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // Shortcuts & Startup
                VStack(alignment: .leading, spacing: 10) {
                    Text("Startup & Global Hotkeys")
                        .font(.system(size: 14.5, weight: .semibold))
                    Toggle("Launch Local AI at Login", isOn: Binding(
                        get: { state.loginItemEnabled },
                        set: { state.setLoginItem($0) }
                    ))
                    Toggle("Enable Global ⌘⇧S Screen Capture to HUD", isOn: $state.settings.globalCmdShiftS)
                        .onChange(of: state.settings.globalCmdShiftS) { state.saveSettings() }

                    Divider()
                    shortcutRow("⌘⌥Space", "Toggle Floating Quick Ask HUD")
                    shortcutRow("⌘⇧S", "Freeze-Frame Capture Screen Area to HUD")
                    shortcutRow("⌘⇧D", "Pick Window or Display (Zero Permission Prompt)")
                    shortcutRow("⌘⇧⌥O", "Instant Screen OCR to Clipboard (Apple Vision)")
                    shortcutRow("⌘⇧⌥W", "Writing Tools on Selected Text (+ ⌘↩ Replace)")
                    shortcutRow("⌘K", "Command Palette")
                }
                .padding(14)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // macOS Privacy Permissions
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("macOS Privacy & Permissions")
                            .font(.system(size: 14.5, weight: .semibold))
                        Spacer()
                        Button("Refresh") { state.refreshPermissions() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    permissionRow("Screen Recording", status: state.permissions["screen_capture"] ?? "unknown", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    permissionRow("Accessibility (Selection Replace & Computer Use)", status: state.permissions["accessibility"] ?? "unknown", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    permissionRow("Apple Calendar", status: state.permissions["calendar"] ?? "unknown", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
                    permissionRow("Apple Reminders", status: state.permissions["reminders"] ?? "unknown", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")
                    permissionRow("Contacts", status: state.permissions["contacts"] ?? "unknown", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")
                    permissionRow("Automation (Music, Chrome, Notes, Mail, Messages)", status: "managed", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
                    permissionRow("Full Disk Access (Optional: Messages history)", status: "optional", url: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
                }
                .padding(14)
                .background(Color.primary.opacity(0.035))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(20)
        }
    }

    private func shortcutRow(_ keys: String, _ label: String) -> some View {
        HStack {
            Text(label).font(.system(size: 12))
            Spacer()
            Text(keys)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }

    private func permissionRow(_ name: String, status: String, url: String) -> some View {
        HStack {
            Text(name).font(.system(size: 12))
            Spacer()
            Text(status.replacingOccurrences(of: "_", with: " ").capitalized)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(status == "granted" ? .green : .secondary)
            Button("Open Settings") {
                if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
    }
}
