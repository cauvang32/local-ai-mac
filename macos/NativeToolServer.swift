import Foundation
import Darwin

/// Loopback-only (127.0.0.1) authenticated JSON RPC server hosted inside Local AI.app
/// so backend.py can execute EventKit, AppleScript, Vision OCR, Contacts, and CoreLocation
/// directly inside the signed macOS app bundle (preserving macOS TCC permissions).
final class NativeToolServer {
    private let token: String
    private var listenFD: Int32 = -1
    private(set) var port: Int = 0
    private var running = false
    private let queue = DispatchQueue(label: "dev.quocanh.localai.nativeRpc", attributes: .concurrent)

    var baseURLString: String { port > 0 ? "http://127.0.0.1:\(port)" : "" }

    init(token: String) {
        self.token = token
    }

    func start() {
        stop()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // Ephemeral port chosen by kernel
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            return
        }

        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.port = Int(UInt16(bigEndian: assigned.sin_port))
        self.listenFD = fd
        self.running = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        running = false
        if listenFD >= 0 {
            let fd = listenFD
            listenFD = -1
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        port = 0
    }

    private func acceptLoop() {
        while running && listenFD >= 0 {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                continue
            }
            queue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var raw = Data()
        var headerEndIdx: Int?
        var contentLength = 0
        var buf = [UInt8](repeating: 0, count: 8192)
        let separator = Data("\r\n\r\n".utf8)

        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if headerEndIdx == nil, let range = raw.range(of: separator) {
                headerEndIdx = range.upperBound
                let headerStr = String(data: raw[..<range.lowerBound], encoding: .utf8) ?? ""
                for line in headerStr.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
            }
            if let end = headerEndIdx, raw.count >= end + contentLength {
                break
            }
            if raw.count > 35 * 1024 * 1024 {
                sendJSON(fd: fd, status: 413, payload: ["ok": false, "error": "Payload too large"])
                return
            }
        }

        guard let hdrEnd = headerEndIdx else { return }
        let hdrText = String(data: raw[..<(hdrEnd - 4)], encoding: .utf8) ?? ""
        let lines = hdrText.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return }
        let reqParts = reqLine.components(separatedBy: " ")
        let method = reqParts.count > 0 ? reqParts[0].uppercased() : "GET"
        let path = reqParts.count > 1 ? reqParts[1] : "/"

        var reqToken = ""
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("x-localai-token:") {
                reqToken = line.dropFirst("x-localai-token:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !token.isEmpty && reqToken == token else {
            sendJSON(fd: fd, status: 403, payload: ["ok": false, "error": "Forbidden"])
            return
        }

        let bodyData = raw.subdata(in: hdrEnd..<min(raw.count, hdrEnd + contentLength))
        let bodyObj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]

        if method == "GET" && path == "/native/permissions" {
            sendJSON(fd: fd, status: 200, payload: MacToolsManager.shared.permissionsSnapshot())
            return
        }

        if method == "POST" && path == "/native/vision-ocr" {
            let dataURL = (bodyObj["image_data_url"] as? String) ?? ""
            let res = VisionOCRManager.shared.recognize(dataURL: dataURL)
            sendJSON(fd: fd, status: 200, payload: [
                "ok": res.ok,
                "text": res.text,
                "barcodes": res.barcodes,
                "elapsed_ms": res.elapsedMs,
                "error": res.error,
            ])
            return
        }

        if method == "POST" && path == "/native/tool" {
            let name = (bodyObj["name"] as? String) ?? ""
            let args = (bodyObj["arguments"] as? [String: Any]) ?? [:]
            let result = MacToolsManager.shared.execute(name: name, arguments: args)
            sendJSON(fd: fd, status: 200, payload: result)
            return
        }

        sendJSON(fd: fd, status: 404, payload: ["ok": false, "error": "Not found"])
    }

    private func sendJSON(fd: Int32, status: Int, payload: [String: Any]) {
        let jsonData = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        let statusText = status == 200 ? "OK" : (status == 403 ? "Forbidden" : "Error")
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(jsonData.count)\r\nConnection: close\r\n\r\n"
        var resp = Data(header.utf8)
        resp.append(jsonData)
        resp.withUnsafeBytes { rawPtr in
            guard var base = rawPtr.baseAddress else { return }
            var remaining = resp.count
            while remaining > 0 {
                let sent = send(fd, base, remaining, 0)
                if sent <= 0 { break }
                base = base.advanced(by: sent)
                remaining -= sent
            }
        }
    }

    deinit {
        stop()
    }
}
