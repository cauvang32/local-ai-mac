import Cocoa
import Foundation

final class ServiceProvider: NSObject {
    weak var delegate: AppDelegate?

    init(delegate: AppDelegate) {
        self.delegate = delegate
    }

    private func runTransform(mode: String, pboard: NSPasteboard, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error.pointee = "No text selected." as NSString
            return
        }
        guard let result = InferenceEngine.shared.runSyncTransform(mode: mode, text: text) else {
            error.pointee = "Local AI engine unavailable or failed." as NSString
            return
        }
        pboard.clearContents()
        pboard.setString(result, forType: .string)
    }

    @objc func proofreadText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "proofread", pboard: pboard, error: error)
    }

    @objc func rewriteText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "rewrite", pboard: pboard, error: error)
    }

    @objc func conciseText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "concise", pboard: pboard, error: error)
    }

    @objc func translateText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        runTransform(mode: "translate", pboard: pboard, error: error)
    }

    @objc func summarizeText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let text = pboard.string(forType: .string), !text.isEmpty {
            DispatchQueue.main.async {
                self.delegate?.openHud(payload: ["mode": "inspect", "text": text, "tool": "summarize", "auto_run": true])
            }
        }
    }

    @objc func explainCodeText(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let text = pboard.string(forType: .string), !text.isEmpty {
            DispatchQueue.main.async {
                self.delegate?.openHud(payload: ["mode": "inspect", "text": text, "tool": "explain", "auto_run": true])
            }
        }
    }

    private func extractFilePaths(_ pboard: NSPasteboard) -> [String] {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.map { $0.path }
        }
        if let list = pboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] {
            return list
        }
        return []
    }

    @objc func ocrFiles(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let first = extractFilePaths(pboard).first {
            delegate?.runFileOcr(path: first)
        }
    }

    @objc func explainFiles(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let first = extractFilePaths(pboard).first {
            delegate?.openFileInHud(filePath: first)
        }
    }

    @objc func indexFolders(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let paths = extractFilePaths(pboard)
        let del = self.delegate
        Task.detached(priority: .utility) {
            for path in paths {
                var isDir: ObjCBool = false
                let target = (FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue)
                    ? path
                    : (path as NSString).deletingLastPathComponent
                let r = SQLiteStore.shared.indexFolder(target)
                await MainActor.run {
                    AppState.shared.refreshDocsStats()
                    del?.sendNativeNotification(
                        title: "Local AI — My Files",
                        body: "Indexed \(r.indexed) files in \((target as NSString).lastPathComponent)"
                    )
                }
            }
        }
    }
}
