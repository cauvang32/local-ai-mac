import SwiftUI
import Cocoa

// MARK: - Native SwiftUI Markdown Renderer (Code Blocks, Tables, Headings, Lists, Inline Markdown)
struct MarkdownContentView: View {
    let markdown: String
    var fontSize: CGFloat = 13.5

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parseBlocks(markdown).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    inlineText(text)
                        .font(.system(size: headingSize(level), weight: .semibold))
                        .padding(.top, level == 1 ? 6 : 3)
                case .paragraph(let text):
                    inlineText(text)
                        .font(.system(size: fontSize))
                        .lineSpacing(3)
                case .quote(let text):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.accentColor.opacity(0.65))
                            .frame(width: 3)
                        inlineText(text)
                            .font(.system(size: fontSize))
                            .foregroundColor(.secondary)
                            .lineSpacing(3)
                    }
                    .padding(.vertical, 2)
                case .bullet(let items):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 7) {
                                Text("•")
                                    .font(.system(size: fontSize, weight: .bold))
                                    .foregroundColor(.secondary)
                                inlineText(item)
                                    .font(.system(size: fontSize))
                                    .lineSpacing(2.5)
                            }
                        }
                    }
                    .padding(.leading, 4)
                case .numbered(let items):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 6) {
                                Text("\(idx + 1).")
                                    .font(.system(size: fontSize, weight: .medium).monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .frame(minWidth: 18, alignment: .trailing)
                                inlineText(item)
                                    .font(.system(size: fontSize))
                                    .lineSpacing(2.5)
                            }
                        }
                    }
                    .padding(.leading, 2)
                case .code(let lang, let code):
                    CodeBlockCard(language: lang, code: code)
                case .table(let headers, let rows):
                    MarkdownTableView(headers: headers, rows: rows, fontSize: fontSize - 1)
                case .divider:
                    Divider().padding(.vertical, 3)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return fontSize + 5
        case 2: return fontSize + 3
        default: return fontSize + 1.5
        }
    }

    private func inlineText(_ raw: String) -> Text {
        if let attr = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(raw)
    }

    private enum Block {
        case heading(Int, String)
        case paragraph(String)
        case quote(String)
        case bullet([String])
        case numbered([String])
        case code(String, String)
        case table([String], [[String]])
        case divider
    }

    private func parseBlocks(_ text: String) -> [Block] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [Block] = []
        var i = 0
        let n = lines.count

        while i < n {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < n {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.code(lang, codeLines.joined(separator: "\n")))
                continue
            }

            // Horizontal rule
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.divider)
                i += 1
                continue
            }

            // Headings
            if trimmed.hasPrefix("### ") {
                blocks.append(.heading(3, String(trimmed.dropFirst(4))))
                i += 1
                continue
            } else if trimmed.hasPrefix("## ") {
                blocks.append(.heading(2, String(trimmed.dropFirst(3))))
                i += 1
                continue
            } else if trimmed.hasPrefix("# ") {
                blocks.append(.heading(1, String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            // Markdown table
            if trimmed.contains("|"), i + 1 < n, isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < n {
                    let rl = lines[i].trimmingCharacters(in: .whitespaces)
                    if rl.isEmpty || !rl.contains("|") { break }
                    rows.append(splitTableRow(rl))
                    i += 1
                }
                blocks.append(.table(headers, rows))
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var qLines: [String] = []
                while i < n {
                    let tl = lines[i].trimmingCharacters(in: .whitespaces)
                    guard tl.hasPrefix(">") else { break }
                    qLines.append(String(tl.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(qLines.joined(separator: "\n")))
                continue
            }

            // Bullet list
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                var items: [String] = []
                while i < n {
                    let tl = lines[i].trimmingCharacters(in: .whitespaces)
                    if tl.hasPrefix("- ") || tl.hasPrefix("* ") || tl.hasPrefix("• ") {
                        items.append(String(tl.dropFirst(2)))
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.bullet(items))
                continue
            }

            // Numbered list
            if let firstItem = stripNumberedPrefix(trimmed) {
                var items: [String] = [firstItem]
                i += 1
                while i < n {
                    let tl = lines[i].trimmingCharacters(in: .whitespaces)
                    if let nextItem = stripNumberedPrefix(tl) {
                        items.append(nextItem)
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.numbered(items))
                continue
            }

            // Regular paragraph
            var para: [String] = [line]
            i += 1
            while i < n {
                let nextT = lines[i].trimmingCharacters(in: .whitespaces)
                if nextT.isEmpty || nextT.hasPrefix("```") || nextT.hasPrefix("#") ||
                   nextT.hasPrefix("- ") || nextT.hasPrefix("* ") || nextT.hasPrefix(">") ||
                   stripNumberedPrefix(nextT) != nil || nextT == "---" {
                    break
                }
                para.append(lines[i])
                i += 1
            }
            blocks.append(.paragraph(para.joined(separator: "\n")))
        }
        return blocks
    }

    private func stripNumberedPrefix(_ s: String) -> String? {
        guard let dot = s.firstIndex(of: ".") else { return nil }
        let prefix = s[..<dot]
        guard !prefix.isEmpty, prefix.allSatisfy({ $0.isNumber }) else { return nil }
        let after = s.index(after: dot)
        guard after < s.endIndex, s[after] == " " else { return nil }
        return String(s[s.index(after: after)...])
    }

    private func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-") && t.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

struct CodeBlockCard: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.borderless)
                .foregroundColor(copied ? .green : .secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05))

            Divider()

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }
}

struct MarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]
    let fontSize: CGFloat

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                        Text(h)
                            .font(.system(size: fontSize, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(minWidth: 96, alignment: .leading)
                    }
                }
                .background(Color.primary.opacity(0.06))
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    HStack(spacing: 0) {
                        ForEach(0..<max(headers.count, row.count), id: \.self) { cIdx in
                            Text(cIdx < row.count ? row[cIdx] : "")
                                .font(.system(size: fontSize))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .frame(minWidth: 96, alignment: .leading)
                        }
                    }
                    .background(rIdx % 2 == 1 ? Color.primary.opacity(0.025) : Color.clear)
                    if rIdx < rows.count - 1 { Divider() }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

// MARK: - Live Tool Activity Pills
struct ToolStepsStripView: View {
    let steps: [ToolStepRecord]

    var body: some View {
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(steps) { step in
                    HStack(spacing: 6) {
                        if !step.finished {
                            ProgressView().controlSize(.mini).scaleEffect(0.8)
                        } else {
                            Image(systemName: step.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(step.ok ? .green : .orange)
                        }
                        Text(step.label)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.primary)
                        if step.finished && !step.summary.isEmpty {
                            Text("· \(step.summary)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(Capsule())
                }
            }
        }
    }
}

// MARK: - Reasoning / Thinking Disclosure
struct ThinkingDisclosureView: View {
    let thinking: String
    @State private var expanded = false

    var body: some View {
        if !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                        Image(systemName: "brain")
                            .font(.system(size: 11))
                        Text("Reasoning (\(thinking.count) chars)")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)

                if expanded {
                    Text(thinking)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
    }
}

// MARK: - Human-in-the-Loop Tool Approval Card (Terminal, Messages, Computer Use)
struct ToolApprovalCardView: View {
    let request: ToolApprovalRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 15))
                    .foregroundColor(.orange)
                Text("Approval Required: \(request.title)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(request.toolName)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06))
                    .clipShape(Capsule())
            }

            Text(request.details)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            HStack(spacing: 8) {
                Button {
                    request.resolve(true, false)
                } label: {
                    Label("Allow Once", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    request.resolve(true, true)
                } label: {
                    Text("Allow for Session")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button(role: .destructive) {
                    request.resolve(false, false)
                } label: {
                    Text("Deny")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.09))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

// MARK: - Window Drag Helper for Borderless/Glass Headers
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        return WindowDragStripView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
