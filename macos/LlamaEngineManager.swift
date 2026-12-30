import Foundation
import IOKit.ps

struct HardwareSnapshot: Equatable {
    var gpuName: String = "Apple / Local Hardware"
    var metal: String = ""
    var ramGB: Int = 0
    var isAppleSilicon: Bool = false
    var onBattery: Bool = false
}

struct DownloadProgressState: Equatable {
    var status: String = "idle" // idle, downloading, completed, cancelled, error
    var label: String = ""
    var downloadedMB: Double = 0
    var totalMB: Double = 0
    var percent: Double = 0
    var error: String = ""
}

struct EngineStatusSnapshot: Equatable {
    var hardware: HardwareSnapshot = HardwareSnapshot()
    var llamaRunning: Bool = false
    var llamaManaged: Bool = false
    var llamaBin: String = ""
    var activeGGUF: String = ""
    var ggufFiles: [LocalGGUF] = []
    var installedCatalogIDs: Set<String> = []
    var ollamaRunning: Bool = false
    var ollamaModels: [String] = []
    var lmStudioRunning: Bool = false
    var mlxRunning: Bool = false
}

/// Pure-Swift local AI engine manager (llama-server Process + Auto-Wake + Idle Sleep + GGUF/llama.cpp downloaders + Ollama/LM Studio/MLX probe).
final class LlamaEngineManager {
    static let shared = LlamaEngineManager()

    static let llamaHost = "http://127.0.0.1:8080"
    static let ollamaHost = "http://127.0.0.1:11434"
    static let lmStudioHost = "http://127.0.0.1:1234"
    static let mlxHost = "http://127.0.0.1:8081"

    private let procLock = NSLock()
    private var llamaProc: Process?
    private(set) var activeGGUF: String = ""
    private var lastActivityTs: TimeInterval = Date().timeIntervalSince1970
    private var activeRequests: Int = 0
    private var watchdogTimer: DispatchSourceTimer?

    private var cachedHardware: HardwareSnapshot?
    private var downloadCancelFlag = false
    private var runtimeCancelFlag = false

    var onModelDownloadProgress: ((DownloadProgressState) -> Void)?
    var onRuntimeInstallProgress: ((DownloadProgressState) -> Void)?

    init() {
        try? FileManager.default.createDirectory(at: LocalAIPaths.modelsDir, withIntermediateDirectories: true)
        startIdleWatchdog()
    }

    func shutdown() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        stopLlamaServer()
    }

    func beginRequest() {
        procLock.lock()
        activeRequests += 1
        lastActivityTs = Date().timeIntervalSince1970
        procLock.unlock()
    }

    func endRequest() {
        procLock.lock()
        activeRequests = max(0, activeRequests - 1)
        lastActivityTs = Date().timeIntervalSince1970
        procLock.unlock()
    }

    private func startIdleWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.procLock.lock()
            let busy = self.activeRequests > 0
            let running = self.llamaProc?.isRunning == true
            let lastTs = self.lastActivityTs
            self.procLock.unlock()
            guard !busy && running else { return }
            let cfg = SettingsStore.shared.load()
            let timeoutMin = Self.isOnBattery() ? cfg.idleSleepBattMin : cfg.idleSleepAcMin
            if timeoutMin > 0 && (Date().timeIntervalSince1970 - lastTs) >= Double(timeoutMin * 60) {
                self.stopLlamaServer()
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    // MARK: - Native Hardware & Battery Detection (Zero pmset subprocess)
    static func isOnBattery() -> Bool {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }
        for ps in list {
            if let desc = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any],
               let state = desc[kIOPSPowerSourceStateKey as String] as? String {
                if state == (kIOPSBatteryPowerValue as String) { return true }
            }
        }
        return false
    }

    func getHardwareInfo() -> HardwareSnapshot {
        if var cached = cachedHardware {
            cached.onBattery = Self.isOnBattery()
            return cached
        }
        var snap = HardwareSnapshot()
        snap.ramGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / (1024 * 1024 * 1024)).rounded())
        #if arch(arm64)
        snap.isAppleSilicon = true
        #else
        snap.isAppleSilicon = false
        #endif

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        proc.arguments = ["SPDisplaysDataType", "-json"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let gpus = json["SPDisplaysDataType"] as? [[String: Any]], !gpus.isEmpty {
                var names: [String] = []
                for g in gpus {
                    let model = (g["sppci_model"] as? String) ?? (g["_name"] as? String) ?? "GPU"
                    let vram = (g["spdisplays_vram"] as? String) ?? (g["spdisplays_vram_shared"] as? String) ?? ""
                    let metal = (g["spdisplays_mtlgpufamilysupport"] as? String) ?? (g["spdisplays_metal"] as? String) ?? ""
                    names.append(vram.isEmpty ? model : "\(model) (\(vram))")
                    if model.lowercased().contains("nvidia") || model.lowercased().contains("rtx") || snap.metal.isEmpty {
                        snap.metal = metal
                    }
                }
                snap.gpuName = names.joined(separator: " · ")
            }
        }
        snap.onBattery = Self.isOnBattery()
        cachedHardware = snap
        return snap
    }

    func recommendationBadge(for modelID: String) -> String {
        let ram = getHardwareInfo().ramGB
        guard ram > 0 else { return "" }
        if ram <= 8 {
            return (modelID == "qwen3.5-2b" || modelID == "qwen3.5-4b") ? "Best for 8 GB Mac" : "Heavy for 8 GB"
        }
        if ram <= 16 {
            return (modelID == "qwen3.5-4b" || modelID == "gemma-4-e4b") ? "Recommended for your Mac" : ""
        }
        return (modelID == "qwen3.5-9b" || modelID == "gemma-4-e4b") ? "Recommended for your Mac" : ""
    }

    // MARK: - Binary & GGUF Discovery
    func findLlamaServerBin() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            LocalAIPaths.binDir.appendingPathComponent("llama-server").path,
            "/Library/NullMoth/ai/llama-server",
            "/Library/NullMoth/ai/bin/llama-server",
            "\(home)/Hackintosh-cuda/llama-server",
            "\(home)/Hackintosh-cuda/bin/llama-server",
            "\(home)/.local/bin/llama-server",
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    func findGGUFModels() -> [LocalGGUF] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dirs = [
            LocalAIPaths.modelsDir,
            URL(fileURLWithPath: "/Library/NullMoth/ai/models"),
            home.appendingPathComponent("Hackintosh-cuda/models"),
            home.appendingPathComponent("Models"),
            home.appendingPathComponent("models"),
        ]
        var seen = Set<String>()
        var out: [LocalGGUF] = []
        for d in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for u in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard u.pathExtension.lowercased() == "gguf",
                      !u.lastPathComponent.lowercased().contains("mmproj") else { continue }
                let resolved = u.resolvingSymlinksInPath().path
                guard !seen.contains(resolved) else { continue }
                seen.insert(resolved)
                let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let mm = findMatchingMMProj(in: d, forModelName: u.lastPathComponent)?.path ?? ""
                out.append(LocalGGUF(
                    name: u.lastPathComponent,
                    path: resolved,
                    mmproj: mm,
                    sizeGB: String(format: "%.2f", Double(sz) / (1024 * 1024 * 1024))
                ))
            }
        }
        return out
    }

    private func findMatchingMMProj(in dir: URL, forModelName name: String) -> URL? {
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        let mmprojs = items.filter { $0.pathExtension.lowercased() == "gguf" && $0.lastPathComponent.lowercased().contains("mmproj") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !mmprojs.isEmpty else { return nil }
        let stem = name.lowercased().components(separatedBy: "-q").first ?? ""
        if !stem.isEmpty, let matched = mmprojs.first(where: { $0.lastPathComponent.lowercased().contains(stem) }) {
            return matched
        }
        return mmprojs.first
    }

    func installedCatalogIDs() -> Set<String> {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dirs = [
            LocalAIPaths.modelsDir,
            URL(fileURLWithPath: "/Library/NullMoth/ai/models"),
            home.appendingPathComponent("Hackintosh-cuda/models"),
            home.appendingPathComponent("Models"),
            home.appendingPathComponent("models"),
        ]
        var names = Set<String>()
        for d in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for u in items where u.pathExtension.lowercased() == "gguf" {
                let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if sz > 1024 * 1024 { names.insert(u.lastPathComponent) }
            }
        }
        var out = Set<String>()
        for entry in ModelCatalogEntry.catalog {
            if entry.files.allSatisfy({ names.contains($0.filename) }) {
                out.insert(entry.id)
            }
        }
        return out
    }

    // MARK: - HTTP Probes & Live Status
    func httpOK(_ urlStr: String, timeout: TimeInterval = 0.7) async -> Bool {
        guard let url = URL(string: urlStr) else { return false }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse { return (200..<500).contains(http.statusCode) }
            return false
        } catch {
            return false
        }
    }

    func probeStatus() async -> EngineStatusSnapshot {
        async let llamaUp = httpOK("\(Self.llamaHost)/v1/models", timeout: 0.6)
        async let llamaHealth = httpOK("\(Self.llamaHost)/health", timeout: 0.6)
        async let ollamaUp = httpOK("\(Self.ollamaHost)/api/version", timeout: 0.6)
        async let lmUp = httpOK("\(Self.lmStudioHost)/v1/models", timeout: 0.4)
        async let mlxUp = httpOK("\(Self.mlxHost)/v1/models", timeout: 0.4)

        let (lu1, lu2) = await (llamaUp, llamaHealth)
        let lUp = lu1 || lu2
        let oUp = await ollamaUp
        var oModels: [String] = []
        if oUp, let url = URL(string: "\(Self.ollamaHost)/api/tags") {
            if let (data, _) = try? await URLSession.shared.data(from: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = obj["models"] as? [[String: Any]] {
                oModels = list.compactMap { $0["name"] as? String }
            }
        }

        let (managed, curGGUF) = procLock.withLock {
            (llamaProc?.isRunning == true, activeGGUF)
        }

        return EngineStatusSnapshot(
            hardware: getHardwareInfo(),
            llamaRunning: lUp,
            llamaManaged: managed,
            llamaBin: findLlamaServerBin() ?? "",
            activeGGUF: curGGUF,
            ggufFiles: findGGUFModels(),
            installedCatalogIDs: installedCatalogIDs(),
            ollamaRunning: oUp,
            ollamaModels: oModels,
            lmStudioRunning: await lmUp,
            mlxRunning: await mlxUp
        )
    }

    // MARK: - Start / Stop / Auto-Wake llama-server
    func ensureLlamaRunning(cpuOnly: Bool = false) async -> Bool {
        let modelsUp = await httpOK("\(Self.llamaHost)/v1/models", timeout: 0.5)
        let healthUp = modelsUp ? true : await httpOK("\(Self.llamaHost)/health", timeout: 0.5)
        if healthUp {
            procLock.withLock { lastActivityTs = Date().timeIntervalSince1970 }
            return true
        }
        let cfg = SettingsStore.shared.load()
        guard cfg.autoWake, findLlamaServerBin() != nil else { return false }
        let modelPath: String
        if !cfg.defaultGgufPath.isEmpty && FileManager.default.fileExists(atPath: cfg.defaultGgufPath) {
            modelPath = cfg.defaultGgufPath
        } else if let first = findGGUFModels().first {
            modelPath = first.path
        } else {
            return false
        }
        let (ok, _) = await startLlamaServer(modelPath: modelPath, cpuOnly: cpuOnly || cfg.cpuOnly, waitSec: 25.0)
        return ok
    }

    func startLlamaServer(modelPath: String, cpuOnly: Bool = false, waitSec: TimeInterval = 6.0) async -> (Bool, String) {
        guard let binPath = findLlamaServerBin() else {
            return (false, "llama-server not found. Click 'Install llama-server' in Settings → Engine & Models.")
        }
        guard FileManager.default.fileExists(atPath: modelPath) else {
            return (false, "GGUF model not found: \(modelPath)")
        }
        stopLlamaServer()

        let mURL = URL(fileURLWithPath: modelPath)
        let mmproj = findMatchingMMProj(in: mURL.deletingLastPathComponent(), forModelName: mURL.lastPathComponent)
        let hw = getHardwareInfo()
        let ctxSize = (hw.ramGB >= 16 && !cpuOnly) ? "16384" : "8192"

        var args = [
            "-m", modelPath,
            "--host", "127.0.0.1", "--port", "8080",
            "-ngl", cpuOnly ? "0" : "99",
            "-c", ctxSize, "--flash-attn", "on", "--jinja",
        ]
        if let mm = mmproj {
            args.append(contentsOf: ["--mmproj", mm.path])
        }

        var cfg = SettingsStore.shared.load()
        cfg.defaultGgufPath = modelPath
        SettingsStore.shared.save(cfg)

        let logURL = LocalAIPaths.logsDir.appendingPathComponent("llama-server.log")
        func spawn(withArgs launchArgs: [String]) -> Process? {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            let fh = try? FileHandle(forWritingTo: logURL)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binPath)
            p.arguments = launchArgs
            p.standardOutput = FileHandle.nullDevice
            p.standardError = fh ?? FileHandle.nullDevice
            do {
                try p.run()
                try? fh?.close()
                procLock.lock()
                llamaProc = p
                activeGGUF = mURL.lastPathComponent
                lastActivityTs = Date().timeIntervalSince1970
                procLock.unlock()
                return p
            } catch {
                try? fh?.close()
                return nil
            }
        }

        guard var proc = spawn(withArgs: args) else {
            return (false, "Failed to launch llama-server.")
        }

        let deadline = Date().addingTimeInterval(waitSec)
        var retriedWithoutJinja = false
        while Date() < deadline {
            if !proc.isRunning {
                let errTxt = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
                if !retriedWithoutJinja && errTxt.lowercased().contains("jinja") {
                    retriedWithoutJinja = true
                    args.removeAll(where: { $0 == "--jinja" })
                    if let p2 = spawn(withArgs: args) {
                        proc = p2
                        continue
                    }
                }
                procLock.withLock {
                    llamaProc = nil
                    activeGGUF = ""
                }
                let tail = String(errTxt.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))
                return (false, "llama-server failed: \(tail.isEmpty ? "exit \(proc.terminationStatus)" : tail)")
            }
            let hUp = await httpOK("\(Self.llamaHost)/health", timeout: 0.5)
            let mUp = hUp ? true : await httpOK("\(Self.llamaHost)/v1/models", timeout: 0.5)
            if mUp {
                return (true, "Started \(mURL.lastPathComponent) on local engine (:8080)")
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return (true, "Starting \(mURL.lastPathComponent) (loading model…)")
    }

    func stopLlamaServer() {
        procLock.lock()
        let p = llamaProc
        llamaProc = nil
        activeGGUF = ""
        procLock.unlock()
        if let p = p, p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(2.5)
            while p.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }

    func unloadOllamaModels() async {
        guard let psURL = URL(string: "\(Self.ollamaHost)/api/ps"),
              let (data, _) = try? await URLSession.shared.data(from: psURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["models"] as? [[String: Any]],
              let genURL = URL(string: "\(Self.ollamaHost)/api/generate") else { return }
        for m in list {
            guard let name = (m["name"] as? String) ?? (m["model"] as? String) else { continue }
            var req = URLRequest(url: genURL, timeoutInterval: 8)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": name, "keep_alive": 0])
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    // MARK: - Resumable GGUF Model Downloader (HuggingFace + ModelScope Failover)
    func cancelModelDownload() { downloadCancelFlag = true }

    func downloadCatalogModel(id: String) {
        guard let entry = ModelCatalogEntry.catalog.first(where: { $0.id == id }) else { return }
        downloadCancelFlag = false
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            try? FileManager.default.createDirectory(at: LocalAIPaths.modelsDir, withIntermediateDirectories: true)
            for (idx, file) in entry.files.enumerated() {
                if self.downloadCancelFlag {
                    self.emitModelProgress(DownloadProgressState(status: "cancelled"))
                    return
                }
                let dest = LocalAIPaths.modelsDir.appendingPathComponent(file.filename)
                let part = LocalAIPaths.modelsDir.appendingPathComponent("\(file.filename).part")
                if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
                   let sz = attrs[.size] as? NSNumber, sz.int64Value > 1024 * 1024 {
                    continue
                }
                var downloadedOK = false
                var lastErr = "Download failed"
                for urlStr in file.urls {
                    guard let url = URL(string: urlStr) else { continue }
                    do {
                        try await self.streamFileDownload(
                            url: url,
                            toPart: part,
                            label: "\(file.filename) (\(idx + 1)/\(entry.files.count))",
                            cancelCheck: { self.downloadCancelFlag },
                            onProgress: { self.emitModelProgress($0) }
                        )
                        downloadedOK = true
                        break
                    } catch {
                        lastErr = error.localizedDescription
                        if self.downloadCancelFlag {
                            self.emitModelProgress(DownloadProgressState(status: "cancelled"))
                            return
                        }
                    }
                }
                if !downloadedOK {
                    self.emitModelProgress(DownloadProgressState(status: "error", error: lastErr))
                    return
                }
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.moveItem(at: part, to: dest)
            }
            self.emitModelProgress(DownloadProgressState(status: "completed", label: "Downloaded \(entry.name)", percent: 100))
        }
    }

    // MARK: - One-Click macOS llama-server Installer
    func cancelRuntimeInstall() { runtimeCancelFlag = true }

    func installMacLlamaServer() {
        runtimeCancelFlag = false
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            self.emitRuntimeProgress(DownloadProgressState(status: "downloading", label: "Fetching latest llama.cpp release…", percent: 3))
            do {
                guard let apiURL = URL(string: "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest") else { return }
                var req = URLRequest(url: apiURL, timeoutInterval: 20)
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.setValue("LocalAI/3.0", forHTTPHeaderField: "User-Agent")
                let (data, _) = try await URLSession.shared.data(for: req)
                guard let rel = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let assets = rel["assets"] as? [[String: Any]] else {
                    throw NSError(domain: "LocalAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid GitHub release payload."])
                }
                let tag = (rel["tag_name"] as? String) ?? "latest"
                let isArm = self.getHardwareInfo().isAppleSilicon
                let asset = assets.first { a in
                    let nm = ((a["name"] as? String) ?? "").lowercased()
                    guard nm.hasSuffix(".zip") || nm.hasSuffix(".tar.gz") || nm.hasSuffix(".tgz") else { return false }
                    guard nm.contains("macos") || nm.contains("osx") else { return false }
                    return isArm ? nm.contains("arm64") : (nm.contains("x64") || nm.contains("x86_64"))
                }
                guard let chosen = asset,
                      let dlStr = chosen["browser_download_url"] as? String,
                      let dlURL = URL(string: dlStr) else {
                    throw NSError(domain: "LocalAI", code: 2, userInfo: [NSLocalizedDescriptionKey: "No matching macOS llama.cpp archive found."])
                }
                let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("localai-llama-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tmpDir) }

                let fname = (chosen["name"] as? String) ?? "llama.zip"
                let arcURL = tmpDir.appendingPathComponent(fname)
                try await self.streamFileDownload(
                    url: dlURL,
                    toPart: arcURL,
                    label: "Downloading \(fname)…",
                    cancelCheck: { self.runtimeCancelFlag },
                    onProgress: { self.emitRuntimeProgress($0) }
                )

                self.emitRuntimeProgress(DownloadProgressState(status: "downloading", label: "Extracting llama-server…", percent: 94))
                let extractDir = tmpDir.appendingPathComponent("out", isDirectory: true)
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                let extProc = Process()
                if fname.lowercased().hasSuffix(".zip") {
                    extProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    extProc.arguments = ["-xk", arcURL.path, extractDir.path]
                } else {
                    extProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                    extProc.arguments = ["-xzf", arcURL.path, "-C", extractDir.path]
                }
                try extProc.run()
                extProc.waitUntilExit()

                try FileManager.default.createDirectory(at: LocalAIPaths.binDir, withIntermediateDirectories: true)
                try self.copyExtractedLlamaFiles(from: extractDir, to: LocalAIPaths.binDir)
                let binPath = LocalAIPaths.binDir.appendingPathComponent("llama-server")
                guard FileManager.default.isExecutableFile(atPath: binPath.path) else {
                    throw NSError(domain: "LocalAI", code: 3, userInfo: [NSLocalizedDescriptionKey: "llama-server binary not found in archive."])
                }
                let xattr = Process()
                xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
                xattr.arguments = ["-dr", "com.apple.quarantine", LocalAIPaths.binDir.path]
                try? xattr.run()
                xattr.waitUntilExit()

                self.emitRuntimeProgress(DownloadProgressState(status: "completed", label: "Installed llama-server \(tag)", percent: 100))
            } catch {
                if self.runtimeCancelFlag {
                    self.emitRuntimeProgress(DownloadProgressState(status: "cancelled"))
                } else {
                    self.emitRuntimeProgress(DownloadProgressState(status: "error", error: error.localizedDescription))
                }
            }
        }
    }

    private func copyExtractedLlamaFiles(from extractDir: URL, to binDir: URL) throws {
        guard let en = FileManager.default.enumerator(at: extractDir, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let u as URL in en {
            let nm = u.lastPathComponent
            let low = nm.lowercased()
            if low == "llama-server" || low.hasSuffix(".dylib") || low.hasSuffix(".metal") || low.hasSuffix(".metallib") {
                let dest = binDir.appendingPathComponent(nm)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: u, to: dest)
                if low == "llama-server" {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
                }
            }
        }
    }

    private func streamFileDownload(
        url: URL,
        toPart partURL: URL,
        label: String,
        cancelCheck: () -> Bool,
        onProgress: @escaping (DownloadProgressState) -> Void
    ) async throws {
        let existing: Int64 = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X) LocalAI/3.0", forHTTPHeaderField: "User-Agent")
        if existing > 0 {
            req.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
        }
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "LocalAI", code: 4, userInfo: [NSLocalizedDescriptionKey: "HTTP error downloading \(label)"])
        }
        let resume = (http.statusCode == 206 && existing > 0)
        let contentLen = http.expectedContentLength > 0 ? http.expectedContentLength : 0
        let totalBytes = resume ? (existing + contentLen) : contentLen

        if !resume {
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        }
        let fh = try FileHandle(forWritingTo: partURL)
        defer { try? fh.close() }
        if resume { fh.seekToEndOfFile() }

        var downloaded: Int64 = resume ? existing : 0
        var chunkBuf = Data()
        chunkBuf.reserveCapacity(262_144)
        var lastEmit = CFAbsoluteTimeGetCurrent()

        for try await b in bytes {
            if cancelCheck() {
                throw NSError(domain: "LocalAI", code: 99, userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
            }
            chunkBuf.append(b)
            if chunkBuf.count >= 262_144 {
                fh.write(chunkBuf)
                downloaded += Int64(chunkBuf.count)
                chunkBuf.removeAll(keepingCapacity: true)
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastEmit >= 0.35 {
                    lastEmit = now
                    let pct = totalBytes > 0 ? min(99.0, Double(downloaded) / Double(totalBytes) * 100.0) : 0
                    onProgress(DownloadProgressState(
                        status: "downloading",
                        label: label,
                        downloadedMB: (Double(downloaded) / (1024 * 1024) * 10).rounded() / 10,
                        totalMB: (Double(totalBytes) / (1024 * 1024) * 10).rounded() / 10,
                        percent: (pct * 10).rounded() / 10
                    ))
                }
            }
        }
        if !chunkBuf.isEmpty {
            fh.write(chunkBuf)
            downloaded += Int64(chunkBuf.count)
        }
    }

    private func emitModelProgress(_ state: DownloadProgressState) {
        DispatchQueue.main.async { self.onModelDownloadProgress?(state) }
    }

    private func emitRuntimeProgress(_ state: DownloadProgressState) {
        DispatchQueue.main.async { self.onRuntimeInstallProgress?(state) }
    }
}
