import Cocoa
import PDFKit
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct DocsStats: Equatable {
    var folders: [String] = []
    var fileCount: Int = 0
    var chunkCount: Int = 0
    var dbSizeBytes: Int64 = 0
}

/// Pure-Swift thread-safe SQLite3 FTS5 store using the exact schema of ~/Library/Application Support/LocalAI/docs.db.
final class SQLiteStore {
    static let shared = SQLiteStore(dbURL: LocalAIPaths.dbURL)

    let dbURL: URL
    private var db: OpaquePointer?
    private let lock = NSLock()
    private var lastRefreshTs: TimeInterval = 0

    private static let indexedExtensions: Set<String> = [
        "md", "txt", "rst", "py", "c", "h", "cpp", "hpp", "cc",
        "rs", "swift", "go", "js", "ts", "toml", "json", "yaml",
        "yml", "sh", "pdf", "rtf", "docx", "doc", "csv", "html", "css",
    ]

    private static let ignoredDirs: Set<String> = [
        ".git", "node_modules", "target", "build", "dist", "__pycache__",
        ".venv", "venv", ".mypy_cache", ".pytest_cache", ".cache", "DerivedData",
    ]

    init(dbURL: URL) {
        self.dbURL = dbURL
        try? FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            initSchema()
        }
    }

    deinit {
        if let db = db {
            sqlite3_close(db)
        }
    }

    private func exec(_ sql: String) {
        guard let db = db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func initSchema() {
        lock.lock()
        defer { lock.unlock() }
        exec("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA foreign_keys=ON;

        CREATE TABLE IF NOT EXISTS folders (
            path TEXT PRIMARY KEY,
            added_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS files (
            path TEXT PRIMARY KEY,
            folder TEXT NOT NULL,
            mtime REAL NOT NULL,
            size INTEGER NOT NULL,
            chunk_count INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_path TEXT NOT NULL,
            start_line INTEGER NOT NULL,
            end_line INTEGER NOT NULL,
            content TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_chunks_file ON chunks(file_path);

        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
            file_path, content, content='chunks', content_rowid='id', tokenize='porter unicode61'
        );

        CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
            INSERT INTO chunks_fts(rowid, file_path, content) VALUES (new.id, new.file_path, new.content);
        END;
        CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
            INSERT INTO chunks_fts(chunks_fts, rowid, file_path, content) VALUES ('delete', old.id, old.file_path, old.content);
        END;
        CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE ON chunks BEGIN
            INSERT INTO chunks_fts(chunks_fts, rowid, file_path, content) VALUES ('delete', old.id, old.file_path, old.content);
            INSERT INTO chunks_fts(rowid, file_path, content) VALUES (new.id, new.file_path, new.content);
        END;

        CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            lang TEXT NOT NULL DEFAULT 'General',
            pinned INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            conv_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
            role TEXT NOT NULL,
            content TEXT NOT NULL,
            thinking TEXT NOT NULL DEFAULT '',
            sources_json TEXT NOT NULL DEFAULT '[]',
            stats_json TEXT NOT NULL DEFAULT '{}',
            created_at REAL NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conv_id, id);

        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
            conv_id UNINDEXED, content, content='messages', content_rowid='id', tokenize='porter unicode61'
        );

        CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
            INSERT INTO messages_fts(rowid, conv_id, content) VALUES (new.id, new.conv_id, new.content);
        END;
        CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
            INSERT INTO messages_fts(messages_fts, rowid, conv_id, content) VALUES ('delete', old.id, old.conv_id, old.content);
        END;
        CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE ON messages BEGIN
            INSERT INTO messages_fts(messages_fts, rowid, conv_id, content) VALUES ('delete', old.id, old.conv_id, old.content);
            INSERT INTO messages_fts(rowid, conv_id, content) VALUES (new.id, new.conv_id, new.content);
        END;
        """)

        // Safe migration for pre-v2.5 DBs missing `pinned`
        var hasPinned = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(conversations);", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 1), String(cString: cStr) == "pinned" {
                    hasPinned = true
                }
            }
            sqlite3_finalize(stmt)
        }
        if !hasPinned {
            exec("ALTER TABLE conversations ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;")
        }
        // Rebuild messages_fts once if messages exist but FTS is empty
        if scalarIntLocked("SELECT COUNT(*) FROM messages;") > 0 && scalarIntLocked("SELECT COUNT(*) FROM messages_fts;") == 0 {
            exec("INSERT INTO messages_fts(messages_fts) VALUES('rebuild');")
        }
    }

    private func scalarIntLocked(_ sql: String) -> Int {
        guard let db = db else { return 0 }
        var stmt: OpaquePointer?
        var val = 0
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                val = Int(sqlite3_column_int64(stmt, 0))
            }
            sqlite3_finalize(stmt)
        }
        return val
    }

    private func colString(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: c)
    }

    // MARK: - Conversations & Messages
    func listConversations(query: String = "", limit: Int = 80) -> [ConversationSummary] {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return [] }

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            var out: [ConversationSummary] = []
            var stmt: OpaquePointer?
            let sql = "SELECT id, title, lang, pinned, updated_at FROM conversations ORDER BY pinned DESC, updated_at DESC LIMIT ?;"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append(ConversationSummary(
                        id: colString(stmt, 0),
                        title: colString(stmt, 1),
                        lang: colString(stmt, 2),
                        pinned: sqlite3_column_int(stmt, 3) != 0,
                        updatedAt: sqlite3_column_double(stmt, 4)
                    ))
                }
                sqlite3_finalize(stmt)
            }
            return out
        }

        var map: [String: ConversationSummary] = [:]
        var stmt: OpaquePointer?
        let likePat = "%\(q)%"
        let titleSQL = "SELECT id, title, lang, pinned, updated_at FROM conversations WHERE title LIKE ? ORDER BY pinned DESC, updated_at DESC LIMIT ?;"
        if sqlite3_prepare_v2(db, titleSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, likePat, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                let cid = colString(stmt, 0)
                map[cid] = ConversationSummary(
                    id: cid,
                    title: colString(stmt, 1),
                    lang: colString(stmt, 2),
                    pinned: sqlite3_column_int(stmt, 3) != 0,
                    updatedAt: sqlite3_column_double(stmt, 4)
                )
            }
            sqlite3_finalize(stmt)
        }

        let ftsQ = buildFTSQuery(q)
        if !ftsQ.isEmpty {
            let ftsSQL = """
            SELECT c.id, c.title, c.lang, c.pinned, c.updated_at, m.content
            FROM messages_fts JOIN messages m ON m.id = messages_fts.rowid
            JOIN conversations c ON c.id = m.conv_id
            WHERE messages_fts MATCH ? ORDER BY bm25(messages_fts) ASC LIMIT ?;
            """
            if sqlite3_prepare_v2(db, ftsSQL, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, ftsQ, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 2, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let cid = colString(stmt, 0)
                    let content = colString(stmt, 5)
                    let snippet = String(content.replacingOccurrences(of: "\n", with: " ").prefix(110))
                    if var existing = map[cid] {
                        if existing.snippet.isEmpty { existing.snippet = snippet }
                        map[cid] = existing
                    } else {
                        map[cid] = ConversationSummary(
                            id: cid,
                            title: colString(stmt, 1),
                            lang: colString(stmt, 2),
                            pinned: sqlite3_column_int(stmt, 3) != 0,
                            updatedAt: sqlite3_column_double(stmt, 4),
                            snippet: snippet
                        )
                    }
                }
                sqlite3_finalize(stmt)
            }
        }

        return map.values.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            return a.updatedAt > b.updatedAt
        }
    }

    func createConversation(title: String = "New Chat", lang: String = "General") -> ConversationSummary {
        lock.lock()
        defer { lock.unlock() }
        let cid = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let now = Date().timeIntervalSince1970
        let clean = String(title.prefix(80))
        if let db = db {
            var stmt: OpaquePointer?
            let sql = "INSERT INTO conversations(id, title, lang, pinned, updated_at) VALUES (?, ?, ?, 0, ?);"
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, cid, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, clean, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, lang, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 4, now)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
        return ConversationSummary(id: cid, title: clean, lang: lang, pinned: false, updatedAt: now)
    }

    func getMessages(convId: String) -> [ChatMessageItem] {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return [] }
        var out: [ChatMessageItem] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, role, content, thinking, sources_json, stats_json, created_at FROM messages WHERE conv_id = ? ORDER BY id ASC;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, convId, -1, SQLITE_TRANSIENT)
            let dec = JSONDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                let mid = sqlite3_column_int64(stmt, 0)
                let srcStr = colString(stmt, 4)
                let stStr = colString(stmt, 5)
                let sources = (try? dec.decode([DocSource].self, from: Data(srcStr.utf8))) ?? []
                let stats = try? dec.decode(MessageStats.self, from: Data(stStr.utf8))
                out.append(ChatMessageItem(
                    id: "db_\(mid)",
                    dbId: mid,
                    role: colString(stmt, 1),
                    content: colString(stmt, 2),
                    thinking: colString(stmt, 3),
                    sources: sources,
                    stats: (stats?.elapsedS ?? 0) > 0 ? stats : nil,
                    createdAt: sqlite3_column_double(stmt, 6)
                ))
            }
            sqlite3_finalize(stmt)
        }
        return out
    }

    func addMessage(
        convId: String,
        role: String,
        content: String,
        thinking: String = "",
        sources: [DocSource] = [],
        stats: MessageStats? = nil,
        lang: String = "General"
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return }
        let now = Date().timeIntervalSince1970

        var existingTitle: String?
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT title FROM conversations WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, convId, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW {
                existingTitle = colString(stmt, 0)
            }
            sqlite3_finalize(stmt)
        }

        let firstLine = content.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first ?? "New Chat"
        let autoTitle = String(firstLine.prefix(48))

        if existingTitle == nil {
            if sqlite3_prepare_v2(db, "INSERT INTO conversations(id, title, lang, pinned, updated_at) VALUES (?, ?, ?, 0, ?);", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, convId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, autoTitle.isEmpty ? "New Chat" : autoTitle, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, lang, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 4, now)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        } else if existingTitle == "New Chat" && role == "user" && !autoTitle.isEmpty {
            if sqlite3_prepare_v2(db, "UPDATE conversations SET title = ?, updated_at = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, autoTitle, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 2, now)
                sqlite3_bind_text(stmt, 3, convId, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        } else {
            if sqlite3_prepare_v2(db, "UPDATE conversations SET updated_at = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, now)
                sqlite3_bind_text(stmt, 2, convId, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }

        let enc = JSONEncoder()
        let srcJSON = (try? enc.encode(sources)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let stJSON = stats.flatMap { try? enc.encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        let insSQL = "INSERT INTO messages(conv_id, role, content, thinking, sources_json, stats_json, created_at) VALUES (?, ?, ?, ?, ?, ?, ?);"
        if sqlite3_prepare_v2(db, insSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, convId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, role, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, content, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, thinking, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, srcJSON, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, stJSON, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 7, now)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func renameConversation(id: String, title: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE conversations SET title = ?, updated_at = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, String((clean.isEmpty ? "Untitled" : clean).prefix(80)), -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            sqlite3_bind_text(stmt, 3, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func pinConversation(id: String, pinned: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE conversations SET pinned = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
            sqlite3_bind_text(stmt, 2, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func deleteConversation(id: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM conversations WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func truncateConversation(id: String, keepCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return }
        var ids: [Int64] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id FROM messages WHERE conv_id = ? ORDER BY id ASC;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW {
                ids.append(sqlite3_column_int64(stmt, 0))
            }
            sqlite3_finalize(stmt)
        }
        guard keepCount < ids.count else { return }
        for mid in ids.dropFirst(max(0, keepCount)) {
            if sqlite3_prepare_v2(db, "DELETE FROM messages WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, mid)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    func importConversation(title: String, turns: [(role: String, content: String)]) -> ConversationSummary {
        let firstUser = turns.first(where: { $0.role == "user" && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.content ?? "HUD Chat"
        let resolved = title.isEmpty ? String((firstUser.components(separatedBy: .newlines).first ?? "HUD Chat").prefix(48)) : title
        let conv = createConversation(title: resolved)
        for t in turns where !t.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            addMessage(convId: conv.id, role: t.role, content: t.content)
        }
        return conv
    }

    func exportMarkdown(convId: String, title: String) -> String {
        let msgs = getMessages(convId: convId)
        var lines = ["# \(title)", ""]
        for m in msgs {
            lines.append(m.role == "user" ? "## You" : "## Local AI")
            if !m.sources.isEmpty {
                let cites = m.sources.map { "\($0.fileName):\($0.startLine)-\($0.endLine)" }.joined(separator: ", ")
                lines.append("*Sources: \(cites)*")
            }
            lines.append("")
            lines.append(m.content)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - My Files (Native PDFKit + Vision OCR + RTF/DOCX + FTS5 Indexing)
    static func extractText(from fileURL: URL) -> String {
        let ext = fileURL.pathExtension.lowercased()
        if ext == "pdf" {
            guard let doc = PDFDocument(url: fileURL) else { return "" }
            var parts: [String] = []
            var visionPages = 0
            for idx in 0..<doc.pageCount {
                guard let page = doc.page(at: idx) else { continue }
                let raw = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.count >= 20 {
                    parts.append(raw)
                } else if visionPages < 8, let cg = renderPDFPage(page, maxDim: 1400) {
                    visionPages += 1
                    let ocr = VisionOCRManager.shared.recognize(cgImage: cg)
                    if ocr.ok && !ocr.text.isEmpty { parts.append(ocr.text) }
                    else if !raw.isEmpty { parts.append(raw) }
                } else if !raw.isEmpty {
                    parts.append(raw)
                }
            }
            return parts.joined(separator: "\n\n")
        }
        if ext == "rtf" {
            if let attr = try? NSAttributedString(url: fileURL, options: [:], documentAttributes: nil) {
                return attr.string
            }
        }
        if ext == "docx" || ext == "doc" {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
            proc.arguments = ["-convert", "txt", "-stdout", fileURL.path]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if proc.terminationStatus == 0, let str = String(data: data, encoding: .utf8), !str.isEmpty {
                    return str
                }
            }
        }
        guard let data = try? Data(contentsOf: fileURL) else { return "" }
        let prefix = data.prefix(4096)
        if prefix.contains(0) { return "" }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    static func renderPDFPage(_ page: PDFPage, maxDim: CGFloat = 1600) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let scale = min(2.0, maxDim / max(1.0, max(bounds.width, bounds.height)))
        let w = max(1, Int((bounds.width * scale).rounded()))
        let h = max(1, Int((bounds.height * scale).rounded()))
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    private static func chunkText(_ text: String, targetChars: Int = 1200, overlapChars: Int = 150) -> [(Int, Int, String)] {
        let lines = text.components(separatedBy: .newlines)
        guard !lines.isEmpty else { return [] }
        var out: [(Int, Int, String)] = []
        let n = lines.count
        var i = 0
        while i < n {
            let startIdx = i
            var total = 0
            var buf: [String] = []
            while i < n {
                let line = lines[i]
                let add = line.count + (buf.isEmpty ? 0 : 1)
                if !buf.isEmpty && total + add > targetChars { break }
                buf.append(line)
                total += add
                i += 1
            }
            let endIdx = i - 1
            let chunkStr = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunkStr.isEmpty {
                out.append((startIdx + 1, endIdx + 1, chunkStr))
            }
            if i >= n { break }
            var backChars = 0
            var backLines = 0
            var j = endIdx
            while j > startIdx {
                backChars += lines[j].count + 1
                backLines += 1
                if backChars >= overlapChars { break }
                j -= 1
            }
            i = max(startIdx + 1, i - backLines)
        }
        return out
    }

    func listFolders() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return [] }
        var out: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT path FROM folders ORDER BY added_at ASC;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(colString(stmt, 0))
            }
            sqlite3_finalize(stmt)
        }
        return out
    }

    func removeFolder(_ folderPath: String) {
        let resolved = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return }
        var filePaths: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT path FROM files WHERE folder = ?;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, resolved, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW { filePaths.append(colString(stmt, 0)) }
            sqlite3_finalize(stmt)
        }
        for fp in filePaths {
            if sqlite3_prepare_v2(db, "DELETE FROM chunks WHERE file_path = ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, fp, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
        for sql in ["DELETE FROM files WHERE folder = ?;", "DELETE FROM folders WHERE path = ?;"] {
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, resolved, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    @discardableResult
    func indexFolder(_ folderPath: String) -> (indexed: Int, skipped: Int, removed: Int) {
        let rootURL = URL(fileURLWithPath: folderPath).standardizedFileURL
        let folderStr = rootURL.path

        lock.lock()
        if let db = db {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO folders(path, added_at) VALUES (?, ?);", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, folderStr, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
        lock.unlock()

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderStr, isDirectory: &isDir), isDir.boolValue else {
            return (0, 0, 0)
        }

        var discovered: [String: (mtime: Double, size: Int64)] = [:]
        if let en = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in en {
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey])
                if vals?.isDirectory == true {
                    if Self.ignoredDirs.contains(url.lastPathComponent) {
                        en.skipDescendants()
                    }
                    continue
                }
                let ext = url.pathExtension.lowercased()
                guard Self.indexedExtensions.contains(ext) else { continue }
                let sz = Int64(vals?.fileSize ?? 0)
                let maxSz: Int64 = ext == "pdf" ? 25 * 1024 * 1024 : 10 * 1024 * 1024
                guard sz > 0 && sz <= maxSz else { continue }
                let mt = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
                discovered[url.path] = (mt, sz)
            }
        }

        var existing: [String: (mtime: Double, size: Int64)] = [:]
        lock.lock()
        if let db = db {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT path, mtime, size FROM files WHERE folder = ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, folderStr, -1, SQLITE_TRANSIENT)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    existing[colString(stmt, 0)] = (sqlite3_column_double(stmt, 1), sqlite3_column_int64(stmt, 2))
                }
                sqlite3_finalize(stmt)
            }
        }
        lock.unlock()

        var removed = 0
        for stale in Set(existing.keys).subtracting(discovered.keys) {
            lock.lock()
            if let db = db {
                var stmt: OpaquePointer?
                for sql in ["DELETE FROM chunks WHERE file_path = ?;", "DELETE FROM files WHERE path = ?;"] {
                    if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                        sqlite3_bind_text(stmt, 1, stale, -1, SQLITE_TRANSIENT)
                        sqlite3_step(stmt)
                        sqlite3_finalize(stmt)
                    }
                }
            }
            lock.unlock()
            removed += 1
        }

        var indexed = 0
        var skipped = 0
        for (fpath, meta) in discovered {
            if let prev = existing[fpath], abs(prev.mtime - meta.mtime) < 1e-3 && prev.size == meta.size {
                skipped += 1
                continue
            }
            let txt = Self.extractText(from: URL(fileURLWithPath: fpath))
            let chunks = txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : Self.chunkText(txt)

            lock.lock()
            if let db = db {
                exec("BEGIN TRANSACTION;")
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM chunks WHERE file_path = ?;", -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, fpath, -1, SQLITE_TRANSIENT)
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
                if !chunks.isEmpty, sqlite3_prepare_v2(db, "INSERT INTO chunks(file_path, start_line, end_line, content) VALUES (?, ?, ?, ?);", -1, &stmt, nil) == SQLITE_OK {
                    for (s, e, c) in chunks {
                        sqlite3_reset(stmt)
                        sqlite3_bind_text(stmt, 1, fpath, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_int(stmt, 2, Int32(s))
                        sqlite3_bind_int(stmt, 3, Int32(e))
                        sqlite3_bind_text(stmt, 4, c, -1, SQLITE_TRANSIENT)
                        sqlite3_step(stmt)
                    }
                    sqlite3_finalize(stmt)
                }
                let upsertSQL = """
                INSERT INTO files(path, folder, mtime, size, chunk_count) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET folder=excluded.folder, mtime=excluded.mtime, size=excluded.size, chunk_count=excluded.chunk_count;
                """
                if sqlite3_prepare_v2(db, upsertSQL, -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_text(stmt, 1, fpath, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, folderStr, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_double(stmt, 3, meta.mtime)
                    sqlite3_bind_int64(stmt, 4, meta.size)
                    sqlite3_bind_int(stmt, 5, Int32(chunks.count))
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
                exec("COMMIT;")
            }
            lock.unlock()
            indexed += 1
        }
        return (indexed, skipped, removed)
    }

    @discardableResult
    func indexAll() -> (indexed: Int, skipped: Int, removed: Int) {
        var totals = (0, 0, 0)
        for f in listFolders() {
            let r = indexFolder(f)
            totals.0 += r.indexed
            totals.1 += r.skipped
            totals.2 += r.removed
        }
        lastRefreshTs = Date().timeIntervalSince1970
        return totals
    }

    func refreshIfStale(minInterval: TimeInterval = 30.0) {
        let now = Date().timeIntervalSince1970
        if now - lastRefreshTs < minInterval { return }
        lastRefreshTs = now
        if !listFolders().isEmpty {
            _ = indexAll()
        }
    }

    private func buildFTSQuery(_ query: String) -> String {
        let ns = query as NSString
        guard let rx = try? NSRegularExpression(pattern: "\\w+", options: .useUnicodeWordBoundaries) else { return "" }
        let matches = rx.matches(in: query, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var tokens: [String] = []
        for m in matches {
            let tok = ns.substring(with: m.range).replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            if tok.isEmpty { continue }
            let low = tok.lowercased()
            if low.count < 2 && Int(low) == nil { continue }
            if !seen.contains(low) {
                seen.insert(low)
                tokens.append("\"\(tok)\"")
            }
        }
        if tokens.isEmpty, let first = matches.first {
            let tok = ns.substring(with: first.range).replacingOccurrences(of: "\"", with: "")
            if !tok.isEmpty { tokens = ["\"\(tok)\""] }
        }
        return tokens.joined(separator: " OR ")
    }

    func searchDocs(query: String, limit: Int = 5) -> [DocSearchHit] {
        let ftsQ = buildFTSQuery(query)
        guard !ftsQ.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db = db else { return [] }
        var out: [DocSearchHit] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT c.file_path, c.start_line, c.end_line, c.content, bm25(chunks_fts) AS score
        FROM chunks_fts JOIN chunks c ON c.id = chunks_fts.rowid
        WHERE chunks_fts MATCH ? ORDER BY score ASC LIMIT ?;
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, ftsQ, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(DocSearchHit(
                    filePath: colString(stmt, 0),
                    startLine: Int(sqlite3_column_int(stmt, 1)),
                    endLine: Int(sqlite3_column_int(stmt, 2)),
                    content: colString(stmt, 3),
                    score: sqlite3_column_double(stmt, 4)
                ))
            }
            sqlite3_finalize(stmt)
        }
        return out
    }

    func getStats() -> DocsStats {
        let folders = listFolders()
        lock.lock()
        let fc = scalarIntLocked("SELECT COUNT(*) FROM files;")
        let cc = scalarIntLocked("SELECT COUNT(*) FROM chunks;")
        lock.unlock()
        let sz = (try? FileManager.default.attributesOfItem(atPath: dbURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        return DocsStats(folders: folders, fileCount: fc, chunkCount: cc, dbSizeBytes: sz)
    }
}
