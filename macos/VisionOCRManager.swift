import Cocoa
import Vision
import AVFoundation

struct VisionOCRResult {
    let ok: Bool
    let text: String
    let barcodes: [String]
    let elapsedMs: Int
    let error: String
}

final class VisionOCRManager {
    static let shared = VisionOCRManager()
    private let synthesizer = AVSpeechSynthesizer()

    func recognize(cgImage: CGImage) -> VisionOCRResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])

        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .accurate
        textReq.usesLanguageCorrection = true
        textReq.automaticallyDetectsLanguage = true

        do {
            try handler.perform([textReq])
        } catch {
            return VisionOCRResult(
                ok: false,
                text: "",
                barcodes: [],
                elapsedMs: Int((CFAbsoluteTimeGetCurrent() - t0) * 1000),
                error: error.localizedDescription
            )
        }

        let observations = textReq.results ?? []
        let lines = observations.compactMap { $0.topCandidates(1).first?.string }
        let extractedText = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        // Barcode/QR detection runs separately so non-ANE/Intel Espresso quirks never block text OCR
        var seenCodes = Set<String>()
        var codes: [String] = []
        let barcodeReq = VNDetectBarcodesRequest()
        if (try? handler.perform([barcodeReq])) != nil {
            for obs in (barcodeReq.results ?? []) {
                if let payload = obs.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !payload.isEmpty,
                   !seenCodes.contains(payload) {
                    seenCodes.insert(payload)
                    codes.append(payload)
                }
            }
        }

        let elapsed = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return VisionOCRResult(
            ok: !extractedText.isEmpty || !codes.isEmpty,
            text: extractedText,
            barcodes: codes,
            elapsedMs: elapsed,
            error: (extractedText.isEmpty && codes.isEmpty) ? "No text or QR code detected." : ""
        )
    }

    func recognize(dataURL: String) -> VisionOCRResult {
        let b64: String
        if let comma = dataURL.firstIndex(of: ",") {
            b64 = String(dataURL[dataURL.index(after: comma)...])
        } else {
            b64 = dataURL
        }
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
              let img = NSImage(data: data),
              let cgImage = cgImageFrom(nsImage: img) else {
            return VisionOCRResult(ok: false, text: "", barcodes: [], elapsedMs: 0, error: "Invalid image data.")
        }
        return recognize(cgImage: cgImage)
    }

    func recognize(fileURL: URL) -> VisionOCRResult {
        guard let img = NSImage(contentsOf: fileURL),
              let cgImage = cgImageFrom(nsImage: img) else {
            return VisionOCRResult(ok: false, text: "", barcodes: [], elapsedMs: 0, error: "Could not read image file.")
        }
        return recognize(cgImage: cgImage)
    }

    private func cgImageFrom(nsImage: NSImage) -> CGImage? {
        var rect = NSRect(origin: .zero, size: nsImage.size)
        return nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    // MARK: - Native macOS On-Device Read Aloud (AVSpeechSynthesizer)
    func speak(_ text: String, language: String = "") {
        DispatchQueue.main.async {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
            guard !trimmed.isEmpty else { return }
            let utterance = AVSpeechUtterance(string: trimmed)
            if !language.isEmpty, let voice = AVSpeechSynthesisVoice(language: language) {
                utterance.voice = voice
            }
            self.synthesizer.speak(utterance)
        }
    }

    func stopSpeaking() {
        DispatchQueue.main.async {
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
        }
    }

    var isSpeaking: Bool {
        return synthesizer.isSpeaking
    }
}
