import Foundation
import Security
import Darwin

final class BackendManager {
    private(set) var port: Int = 11435
    let sessionToken: String
    private var process: Process?
    private var watchdogPipe: Pipe?
    private var logHandle: FileHandle?
    private(set) var lastError: String?

    var baseURLString: String { "http://127.0.0.1:\(port)" }

    init() {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        self.sessionToken = bytes.map { String(format: "%02x", $0) }.joined()
        self.port = BackendManager.pickAvailablePort(preferred: 11435)
    }

    private static func isPortAvailable(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private static func pickAvailablePort(preferred: Int) -> Int {
        for candidate in preferred..<(preferred + 30) {
            if isPortAvailable(candidate) {
                return candidate
            }
        }
        return preferred
    }

    private func findPythonExecutable() -> String {
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"
    }

    private func openBackendLogFile() -> FileHandle? {
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LocalAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let logURL = logsDir.appendingPathComponent("backend.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.truncateFile(atOffset: 0)
            return fh
        }
        return nil
    }

    func start() {
        stop()
        lastError = nil

        guard let resDir = Bundle.main.resourcePath else {
            lastError = "App Resources directory not found."
            return
        }
        let backendPath = (resDir as NSString).appendingPathComponent("backend.py")
        guard FileManager.default.fileExists(atPath: backendPath) else {
            lastError = "backend.py missing in app bundle."
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: findPythonExecutable())
        var args = [
            backendPath,
            "--port", "\(port)",
            "--watch-stdin",
        ]
        if let execPath = Bundle.main.executablePath, !execPath.isEmpty {
            args.append(contentsOf: ["--native-helper", execPath])
        }
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        env["LOCALAI_TOKEN"] = sessionToken
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let pipe = Pipe()
        proc.standardInput = pipe
        if let fh = openBackendLogFile() {
            proc.standardOutput = fh
            proc.standardError = fh
            logHandle = fh
        }

        do {
            try proc.run()
            self.process = proc
            self.watchdogPipe = pipe
        } catch {
            lastError = "Failed to launch Python backend: \(error.localizedDescription)"
        }
    }

    func stop() {
        // Closing stdin pipe immediately signals backend.py's watchdog thread
        if let pipe = watchdogPipe {
            try? pipe.fileHandleForWriting.close()
            watchdogPipe = nil
        }
        if let proc = process {
            if proc.isRunning {
                proc.terminate()
                let deadline = Date().addingTimeInterval(2.0)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                }
            }
            process = nil
        }
        if let fh = logHandle {
            try? fh.close()
            logHandle = nil
        }
    }

    func makeRequest(path: String, method: String = "GET", jsonBody: [String: Any]? = nil, timeout: TimeInterval = 30) -> URLRequest? {
        guard let url = URL(string: "\(baseURLString)\(path)") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue(sessionToken, forHTTPHeaderField: "X-LocalAI-Token")
        if let body = jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    func waitUntilReady(retries: Int = 45, completion: @escaping (Bool, String?) -> Void) {
        if let err = lastError {
            DispatchQueue.main.async { completion(false, err) }
            return
        }
        if let proc = process, !proc.isRunning {
            let logHint = readLogTail()
            DispatchQueue.main.async {
                completion(false, logHint.isEmpty ? "Backend exited unexpectedly (code \(proc.terminationStatus))." : logHint)
            }
            return
        }
        guard let url = URL(string: "\(baseURLString)/api/health") else {
            DispatchQueue.main.async { completion(false, "Invalid backend URL.") }
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] _, response, _ in
            guard let self = self else { return }
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                DispatchQueue.main.async { completion(true, nil) }
            } else if retries > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                    self.waitUntilReady(retries: retries - 1, completion: completion)
                }
            } else {
                let tail = self.readLogTail()
                DispatchQueue.main.async {
                    completion(false, tail.isEmpty ? "Timed out waiting for Local AI backend on port \(self.port)." : tail)
                }
            }
        }.resume()
    }

    func readLogTail() -> String {
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LocalAI/backend.log")
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return "" }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))
    }

    func syncTransform(mode: String, text: String) -> String? {
        guard let req = makeRequest(path: "/api/transform", method: "POST", jsonBody: ["mode": mode, "text": text], timeout: 90) else {
            return nil
        }
        let sem = DispatchSemaphore(value: 0)
        var out: String?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ok = obj["ok"] as? Bool, ok,
               let result = obj["result"] as? String {
                out = result
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 92)
        return out
    }

    func postJSON(path: String, body: [String: Any], timeout: TimeInterval = 90, completion: (([String: Any]?) -> Void)? = nil) {
        guard let req = makeRequest(path: path, method: "POST", jsonBody: body, timeout: timeout) else {
            completion?(nil)
            return
        }
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            completion?(obj)
        }.resume()
    }

    func getJSON(path: String, timeout: TimeInterval = 10, completion: @escaping ([String: Any]?) -> Void) {
        guard let req = makeRequest(path: path, method: "GET", timeout: timeout) else {
            completion(nil)
            return
        }
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            completion(obj)
        }.resume()
    }

    func fetchMarkdownExport(convId: String, completion: @escaping (String?) -> Void) {
        guard let req = makeRequest(path: "/api/conversations/\(convId)/export", method: "GET", timeout: 15) else {
            completion(nil)
            return
        }
        URLSession.shared.dataTask(with: req) { data, response, _ in
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let data = data, let text = String(data: data, encoding: .utf8) else {
                completion(nil)
                return
            }
            completion(text)
        }.resume()
    }
}
