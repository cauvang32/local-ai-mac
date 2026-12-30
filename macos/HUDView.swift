import SwiftUI
import Cocoa

struct HUDView: View {
    @ObservedObject var state: AppState
    @FocusState private var inputFocused: Bool

    private let writingActions: [(id: String, label: String, icon: String)] = [
        ("proofread", "Proofread", "checkmark.seal"),
        ("rewrite", "Rewrite", "arrow.triangle.2.circlepath"),
        ("concise", "Concise", "text.alignleft"),
        ("friendly", "Friendly", "face.smiling"),
        ("professional", "Professional", "briefcase"),
        ("translate", "Translate", "globe"),
        ("summarize", "Summarize", "list.bullet"),
        ("explain", "Explain", "lightbulb"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Native Draggable Header Strip
            ZStack {
                WindowDragArea()
                VStack(spacing: 3) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: 36, height: 4)
                        .padding(.top, 5)
                    HStack(spacing: 8) {
                        Picker("", selection: $state.hudProviderID) {
                            Text("On-Device").tag("")
                            ForEach(state.providers) { p in
                                Text("Cloud · \(p.name)").tag(p.id)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: 190)

                        Toggle("Tools", isOn: $state.hudUseTools)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .font(.system(size: 11.5))

                        if state.docsStats.chunkCount > 0 {
                            Toggle("My Files", isOn: $state.hudUseDocs)
                                .toggleStyle(.checkbox)
                                .controlSize(.small)
                                .font(.system(size: 11.5))
                        }

                        Spacer()

                        Button {
                            state.continueHudInMainChat()
                        } label: {
                            Label("Open App", systemImage: "macwindow")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.borderless)
                        .foregroundColor(.secondary)

                        Button {
                            state.appDelegate?.hideHud()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Close (Esc)")
                        .keyboardShortcut(.escape, modifiers: [])
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                }
            }
            .frame(height: 44)

            Divider()

            // Context Strip (Visual Capture / Writing Tools / Inspect)
            if state.hudMode == .visual, let img = state.hudImageNSImage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: 120, maxHeight: 74)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.15)))

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(state.hudImageLabel)
                                    .font(.system(size: 12, weight: .semibold))
                                Spacer()
                                Button("Open in Scan") {
                                    state.loadScanImage(dataURL: state.hudImageDataURL, name: state.hudImageLabel)
                                    state.appDelegate?.hideHud(restorePreviousApp: false)
                                    state.appDelegate?.showMainWindow()
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11.5))
                            }
                            HStack(spacing: 6) {
                                hudQuickButton("Instant Text", icon: "bolt.fill", prominent: true) {
                                    state.runHudInstantVisionOCR()
                                }
                                hudQuickButton("Explain", icon: "sparkles") {
                                    state.sendHudPrompt(overridePrompt: "Explain clearly what is shown in this screenshot and help me with it.", displayPrompt: "Explain screen")
                                }
                                hudQuickButton("Translate", icon: "globe") {
                                    state.sendHudPrompt(overridePrompt: "Extract and translate the text in this image into English or Vietnamese.", displayPrompt: "Translate screen")
                                }
                                hudQuickButton("Table", icon: "tablecells") {
                                    state.sendHudPrompt(overridePrompt: "Extract any tables or structured data from this image as clean Markdown.", displayPrompt: "Extract table")
                                }
                            }
                        }
                    }

                    if !state.hudBarcodes.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(state.hudBarcodes, id: \.self) { code in
                                    Button {
                                        if let u = URL(string: code), u.scheme == "http" || u.scheme == "https" {
                                            NSWorkspace.shared.open(u)
                                        } else {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(code, forType: .string)
                                            state.hudStatus = "Copied QR: \(code)"
                                        }
                                    } label: {
                                        Label("QR: \(String(code.prefix(48)))", systemImage: "qrcode")
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.03))
                Divider()
            } else if state.hudMode == .writing || !state.hudContextText.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Label(
                            state.hudFromSelection ? "Selected Text" : "Clipboard Context",
                            systemImage: state.hudFromSelection ? "text.cursor" : "doc.on.clipboard"
                        )
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.secondary)
                        Spacer()
                        Text("\(state.hudContextText.count) chars")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    }
                    Text(String(state.hudContextText.prefix(240)))
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(2)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(writingActions, id: \.id) { act in
                                hudQuickButton(act.label, icon: act.icon) {
                                    state.runHudWritingTool(act.id)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.03))
                Divider()
            }

            // Multi-Turn Response Area
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if state.hudTurns.isEmpty && !state.isHudStreaming {
                            VStack(spacing: 8) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 24))
                                    .foregroundColor(.accentColor.opacity(0.8))
                                Text("Ask anything, control Mac apps, or run a follow-up")
                                    .font(.system(size: 12.5))
                                    .foregroundColor(.secondary)
                                HStack(spacing: 6) {
                                    hudQuickButton("Today's Agenda", icon: "calendar") {
                                        state.sendHudPrompt(overridePrompt: "Check my Apple Calendar events for today, my incomplete Reminders, and local weather.")
                                    }
                                    hudQuickButton("Now Playing", icon: "music.note") {
                                        state.sendHudPrompt(overridePrompt: "What is currently playing in Apple Music?")
                                    }
                                    hudQuickButton("Active Tab", icon: "globe") {
                                        state.sendHudPrompt(overridePrompt: "Summarize my active browser tab.")
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                        }

                        ForEach(state.hudTurns) { turn in
                            VStack(alignment: .leading, spacing: 6) {
                                if turn.role == "user" {
                                    HStack {
                                        Spacer()
                                        Text(turn.text)
                                            .font(.system(size: 12.5))
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 7)
                                            .background(Color.accentColor.opacity(0.16))
                                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                    }
                                } else {
                                    ToolStepsStripView(steps: turn.toolSteps)
                                    ThinkingDisclosureView(thinking: turn.thinking)
                                    if !turn.text.isEmpty {
                                        MarkdownContentView(markdown: turn.text, fontSize: 13)
                                    } else if state.isHudStreaming {
                                        HStack(spacing: 6) {
                                            ProgressView().controlSize(.small)
                                            Text(state.hudStatus.isEmpty ? "Thinking…" : state.hudStatus)
                                                .font(.system(size: 12))
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                    if let st = turn.stats {
                                        Text("\(st.backend) · \(String(format: "%.1fs", st.elapsedS))\(st.tps > 0 ? " · \(String(format: "%.1f", st.tps)) tok/s" : "")")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                            .id(turn.id)
                        }

                        if let req = state.hudPendingApproval {
                            ToolApprovalCardView(request: req)
                                .id("hud-approval")
                        }
                    }
                    .padding(14)
                }
                .onChange(of: state.hudTurns.last?.text) {
                    if let lastId = state.hudTurns.last?.id {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }

            // Bottom Action Row when an answer exists
            if let lastAnswer = state.hudTurns.last(where: { $0.role == "assistant" && !$0.text.isEmpty }) {
                Divider()
                HStack(spacing: 8) {
                    if state.hudCanReplace {
                        Button {
                            state.replaceSelectionWithLatestHudAnswer()
                        } label: {
                            Label("Replace", systemImage: "text.insert")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut(.return, modifiers: .command)
                    }

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(lastAnswer.text, forType: .string)
                        state.hudStatus = "Copied!"
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        state.toggleReadAloud(id: lastAnswer.id.uuidString, text: lastAnswer.text)
                    } label: {
                        Image(systemName: state.speakingMessageId == lastAnswer.id.uuidString ? "stop.circle" : "speaker.wave.2")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Read Aloud")

                    Spacer()

                    if !state.hudStatus.isEmpty && !state.isHudStreaming {
                        Text(state.hudStatus)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }

                    Button {
                        state.continueHudInMainChat()
                    } label: {
                        Label("Continue in Chat", systemImage: "arrow.up.right.square")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }

            Divider()

            // Prompt Composer
            HStack(spacing: 8) {
                Button {
                    state.toggleVoice(for: .hud)
                } label: {
                    Image(systemName: state.isVoiceListening && state.voiceTarget == .hud ? "mic.fill" : "mic")
                        .font(.system(size: 14))
                        .foregroundColor(state.isVoiceListening && state.voiceTarget == .hud ? .red : .secondary)
                }
                .buttonStyle(.plain)
                .help("Voice Dictation")

                TextField("Ask Local AI… (Enter to send, ↑↓ history)", text: $state.hudInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($inputFocused)
                    .onSubmit {
                        state.sendHudPrompt()
                    }

                if state.isHudStreaming {
                    Button {
                        state.stopHud()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button {
                        state.sendHudPrompt()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 20))
                            .foregroundColor(state.hudInput.trimmingCharacters(in: .whitespaces).isEmpty ? .secondary.opacity(0.4) : .accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(state.hudInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                inputFocused = true
            }
        }
    }

    private func hudQuickButton(_ title: String, icon: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Group {
            if prominent {
                Button(action: action) {
                    Label(title, systemImage: icon)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                Button(action: action) {
                    Label(title, systemImage: icon)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }
}
