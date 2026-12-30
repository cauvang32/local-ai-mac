import Cocoa
import PDFKit
import Foundation

// MARK: - Native PDFKit Helper CLI Modes (Zero Poppler Dependency)
// Invoked by backend.py via `--extract-pdf <path>` or `--render-pdf <path> <page> <out.png>`
private func handleCLIHelperIfRequested() -> Bool {
    let args = CommandLine.arguments
    guard args.count >= 3 else { return false }

    if args[1] == "--extract-pdf" {
        let pdfURL = URL(fileURLWithPath: args[2])
        guard let doc = PDFDocument(url: pdfURL) else {
            exit(1)
        }
        var chunks: [String] = []
        for idx in 0..<doc.pageCount {
            if let text = doc.page(at: idx)?.string, !text.isEmpty {
                chunks.append(text)
            }
        }
        let full = chunks.joined(separator: "\n\n")
        if let data = full.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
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
        guard let page = doc.page(at: pageIdx) else {
            exit(1)
        }

        let bounds = page.bounds(for: .mediaBox)
        let maxDim: CGFloat = 1600.0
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
            exit(1)
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .mediaBox, to: ctx)

        guard let cgImg = ctx.makeImage() else { exit(1) }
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
