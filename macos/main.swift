import Cocoa
import PDFKit
import Foundation
import Darwin

// MARK: - Native PDFKit + Vision OCR Helper CLI Modes (Zero Poppler Dependency)
// Invoked by backend.py via `--extract-pdf <path>`, `--render-pdf <path> <page> <out.png>`, or `--vision-ocr <img_path>`
private func renderPDFPageToCGImage(_ page: PDFPage, maxDim: CGFloat = 1600.0) -> CGImage? {
    let bounds = page.bounds(for: .mediaBox)
    let scale = min(2.0, maxDim / max(1.0, max(bounds.width, bounds.height)))
    let width = max(1, Int((bounds.width * scale).rounded()))
    let height = max(1, Int((bounds.height * scale).rounded()))

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
    page.draw(with: .mediaBox, to: ctx)
    return ctx.makeImage()
}

private func writeCleanStdout(_ data: Data, savedFD: Int32) {
    let fh = FileHandle(fileDescriptor: savedFD, closeOnDealloc: true)
    fh.write(data)
    try? fh.synchronize()
}

private func silenceFrameworkStdout() -> Int32 {
    let saved = dup(STDOUT_FILENO)
    let devNull = open("/dev/null", O_WRONLY)
    if devNull >= 0 {
        dup2(devNull, STDOUT_FILENO)
        close(devNull)
    }
    return saved
}

private func handleCLIHelperIfRequested() -> Bool {
    let args = CommandLine.arguments
    guard args.count >= 3 else { return false }

    if args[1] == "--vision-ocr" {
        let savedOut = silenceFrameworkStdout()
        let imgURL = URL(fileURLWithPath: args[2])
        let res = VisionOCRManager.shared.recognize(fileURL: imgURL)
        let obj: [String: Any] = [
            "ok": res.ok,
            "text": res.text,
            "barcodes": res.barcodes,
            "elapsed_ms": res.elapsedMs,
            "error": res.error,
        ]
        if var data = try? JSONSerialization.data(withJSONObject: obj) {
            data.append(0x0A)
            writeCleanStdout(data, savedFD: savedOut)
        }
        exit(res.ok ? 0 : 1)
    }

    if args[1] == "--extract-pdf" {
        let savedOut = silenceFrameworkStdout()
        let pdfURL = URL(fileURLWithPath: args[2])
        guard let doc = PDFDocument(url: pdfURL) else {
            exit(1)
        }
        var chunks: [String] = []
        var visionPagesDone = 0
        for idx in 0..<doc.pageCount {
            guard let page = doc.page(at: idx) else { continue }
            let rawText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rawText.count >= 20 {
                chunks.append(rawText)
            } else if visionPagesDone < 12, let cgImg = renderPDFPageToCGImage(page, maxDim: 1400.0) {
                // Automatic Apple Vision OCR fallback for scanned / image-only PDF pages
                visionPagesDone += 1
                let ocr = VisionOCRManager.shared.recognize(cgImage: cgImg)
                if ocr.ok && !ocr.text.isEmpty {
                    chunks.append(ocr.text)
                } else if !rawText.isEmpty {
                    chunks.append(rawText)
                }
            } else if !rawText.isEmpty {
                chunks.append(rawText)
            }
        }
        let full = chunks.joined(separator: "\n\n")
        if let data = full.data(using: .utf8) {
            writeCleanStdout(data, savedFD: savedOut)
        }
        exit(0)
    }

    if args[1] == "--render-pdf", args.count >= 5 {
        let pdfURL = URL(fileURLWithPath: args[2])
        let requestedPage = max(1, Int(args[3]) ?? 1)
        let outURL = URL(fileURLWithPath: args[4])

        guard let doc = PDFDocument(url: pdfURL), doc.pageCount > 0 else {
            exit(1)
        }
        let totalPages = doc.pageCount
        let pageIdx = min(totalPages - 1, max(0, requestedPage - 1))
        guard let page = doc.page(at: pageIdx),
              let cgImg = renderPDFPageToCGImage(page, maxDim: 1600.0) else {
            exit(1)
        }

        let rep = NSBitmapImageRep(cgImage: cgImg)
        guard let pngData = rep.representation(using: .png, properties: [:]) else { exit(1) }
        do {
            try pngData.write(to: outURL)
            print("\(totalPages)")
            exit(0)
        } catch {
            exit(1)
        }
    }

    return false
}

if handleCLIHelperIfRequested() {
    exit(0)
}

let startHidden = CommandLine.arguments.contains("--background")

// Single-instance check: activate existing Local AI instance instead of spawning a duplicate
if let bundleID = Bundle.main.bundleIdentifier {
    let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if let running = existing.first {
        if !startHidden {
            running.activate(options: [.activateAllWindows])
        }
        exit(0)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
if !startHidden {
    app.activate(ignoringOtherApps: true)
}
app.run()
