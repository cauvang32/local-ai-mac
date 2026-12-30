import SwiftUI
import UniformTypeIdentifiers

struct MenuBarPopoverView: View {
    @ObservedObject var state: AppState
    @State private var isDropTargeted = false

    private var engineSummary: String {
        let e = state.engineStatus
        if e.llamaRunning { return e.activeGGUF.isEmpty ? "llama-server Running" : e.activeGGUF }
        if e.ollamaRunning { return "Ollama Running" }
        if e.lmStudioRunning { return "LM Studio Running" }
        if e.mlxRunning { return "MLX Server Running" }
        return "Engine Idle (Auto-Wake Ready)"
    }

    private var isEngineRunning: Bool {
        state.engineStatus.llamaRunning || state.engineStatus.ollamaRunning || state.engineStatus.lmStudioRunning || state.engineStatus.mlxRunning
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header + Live Status
            HStack(spacing: 8) {
                Circle()
                    .fill(isEngineRunning ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Local AI")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(engineSummary)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if state.engineStatus.llamaRunning {
                    Button("Sleep") {
                        LlamaEngineManager.shared.stopLlamaServer()
                        Task { await state.refreshEngineStatus() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Unload local model to free RAM/VRAM")
                } else if !state.engineStatus.llamaBin.isEmpty && !state.engineStatus.ggufFiles.isEmpty {
                    Button("Start") {
                        Task {
                            _ = await LlamaEngineManager.shared.ensureLlamaRunning()
                            await state.refreshEngineStatus()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            }

            if !state.engineStatus.hardware.gpuName.isEmpty {
                Text("\(state.engineStatus.hardware.ramGB) GB RAM · \(state.engineStatus.hardware.gpuName)")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Divider()

            // Quick Actions Grid
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                popoverAction("Quick Ask", shortcut: "⌘⌥Space", icon: "sparkles") {
                    state.appDelegate?.closeMenuBarPopover()
                    state.appDelegate?.toggleHud()
                }
                popoverAction("Capture Area", shortcut: "⌘⇧S", icon: "viewfinder") {
                    state.appDelegate?.closeMenuBarPopover()
                    state.appDelegate?.triggerQuickOcr()
                }
                popoverAction("Pick Window", shortcut: "⌘⇧D", icon: "macwindow.on.rectangle") {
                    state.appDelegate?.closeMenuBarPopover()
                    state.appDelegate?.triggerWindowPickerScan()
                }
                popoverAction("Instant OCR", shortcut: "⌘⇧⌥O", icon: "doc.text.viewfinder") {
                    state.appDelegate?.closeMenuBarPopover()
                    state.appDelegate?.triggerHeadlessOcr()
                }
                popoverAction("Writing Tools", shortcut: "⌘⇧⌥W", icon: "wand.and.stars") {
                    state.appDelegate?.closeMenuBarPopover()
                    state.appDelegate?.triggerWritingToolsHud()
                }
                popoverAction("New Chat", shortcut: "⌘N", icon: "square.and.pencil") {
                    state.appDelegate?.closeMenuBarPopover()
                    state.newChat()
                    state.appDelegate?.showMainWindow()
                }
            }

            // Drag & Drop File Dropzone
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 12))
                    .foregroundColor(isDropTargeted ? .accentColor : .secondary)
                Text("Drop an image, PDF, or code file here to analyze")
                    .font(.system(size: 11))
                    .foregroundColor(isDropTargeted ? .accentColor : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(isDropTargeted ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4]))
                    .foregroundColor(isDropTargeted ? .accentColor : .secondary.opacity(0.35))
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url = url else { return }
                        Task { @MainActor in
                            state.appDelegate?.closeMenuBarPopover()
                            state.appDelegate?.handleDroppedFiles([url])
                        }
                    }
                }
                return true
            }

            // Recent Chats
            if !state.conversations.isEmpty {
                Divider()
                Text("Recent Chats")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(state.conversations.prefix(4)) { conv in
                        Button {
                            state.appDelegate?.closeMenuBarPopover()
                            state.openConversation(id: conv.id)
                            state.appDelegate?.showMainWindow()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: conv.pinned ? "pin.fill" : "bubble.left")
                                    .font(.system(size: 10))
                                    .foregroundColor(conv.pinned ? .accentColor : .secondary)
                                Text(conv.title)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            // Footer
            HStack {
                Button {
                    state.appDelegate?.closeMenuBarPopover()
                    state.appDelegate?.showMainWindow()
                } label: {
                    Label("Open App", systemImage: "macwindow")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)

                Spacer()

                Button {
                    state.appDelegate?.closeMenuBarPopover()
                    state.appDelegate?.openSettingsWindow()
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)

                Spacer()

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .font(.system(size: 12))
            }
        }
        .padding(12)
        .frame(width: 315)
        .onAppear {
            Task { await state.refreshEngineStatus() }
        }
    }

    private func popoverAction(_ title: String, shortcut: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundColor(.accentColor)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Text(shortcut)
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
