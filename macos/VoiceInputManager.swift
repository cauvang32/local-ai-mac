import Foundation
import Speech
import AVFoundation

final class VoiceInputManager {
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioRecorder: AVAudioRecorder?
    private var recordingWavURL: URL?
    private var activeEngine: String = "apple"
    private var activeLanguage: String = ""
    private var isStoppingManually = false

    private let onTranscript: (String, Bool) -> Void
    private let onError: (String) -> Void

    init(
        onTranscript: @escaping (String, Bool) -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onTranscript = onTranscript
        self.onError = onError
    }

    func start(engine: String, language: String) {
        stopAll()
        activeEngine = engine.isEmpty ? "apple" : engine
        activeLanguage = language
        isStoppingManually = false

        if activeEngine == "apple" {
            startAppleSpeech(language: language)
        } else {
            startWavRecording()
        }
    }

    func stop() {
        isStoppingManually = true
        if let recorder = audioRecorder {
            recorder.stop()
            audioRecorder = nil
            if let wavURL = recordingWavURL {
                recordingWavURL = nil
                transcribeRecordedWav(wavURL: wavURL, engine: activeEngine, language: activeLanguage)
                return
            }
        }
        stopAll()
    }

    func stopAll() {
        if let rec = audioRecorder {
            rec.stop()
            audioRecorder = nil
        }
        if let wav = recordingWavURL {
            try? FileManager.default.removeItem(at: wav)
            recordingWavURL = nil
        }
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func startAppleSpeech(language: String) {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] micGranted in
            guard let self = self else { return }
            guard micGranted else {
                DispatchQueue.main.async {
                    self.onError("Microphone permission is required in System Settings → Privacy & Security → Microphone.")
                }
                return
            }
            SFSpeechRecognizer.requestAuthorization { [weak self] auth in
                guard let self = self else { return }
                guard auth == .authorized else {
                    DispatchQueue.main.async {
                        self.onError("Speech Recognition permission is required in System Settings → Privacy & Security → Speech Recognition.")
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.beginAppleSpeechSession(language: language)
                }
            }
        }
    }

    private func beginAppleSpeechSession(language: String) {
        let recognizer: SFSpeechRecognizer? = language.isEmpty
            ? SFSpeechRecognizer()
            : (SFSpeechRecognizer(locale: Locale(identifier: language)) ?? SFSpeechRecognizer())

        guard let recognizer = recognizer, recognizer.isAvailable else {
            onError("Apple Speech Recognition is currently unavailable.")
            return
        }

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            onError("No active microphone input device detected.")
            return
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = req

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            req.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            stopAll()
            onError("Could not start microphone input: \(error.localizedDescription)")
            return
        }

        self.recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self else { return }
            if let res = result {
                DispatchQueue.main.async {
                    self.onTranscript(res.bestTranscription.formattedString, res.isFinal)
                }
                if res.isFinal {
                    self.stopAll()
                }
            } else if let error = error {
                let manual = self.isStoppingManually
                self.stopAll()
                if !manual {
                    DispatchQueue.main.async { self.onError(error.localizedDescription) }
                }
            }
        }
    }

    private func startWavRecording() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                DispatchQueue.main.async {
                    self.onError("Microphone permission is required in System Settings.")
                }
                return
            }
            DispatchQueue.main.async {
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("localai-voice-\(UUID().uuidString).wav")
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: 16000.0,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsFloatKey: false,
                ]
                do {
                    let rec = try AVAudioRecorder(url: tmpURL, settings: settings)
                    rec.prepareToRecord()
                    guard rec.record() else {
                        self.onError("Could not start audio recording.")
                        return
                    }
                    self.audioRecorder = rec
                    self.recordingWavURL = tmpURL
                } catch {
                    self.onError("Microphone recording failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func transcribeRecordedWav(wavURL: URL, engine: String, language: String) {
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { try? FileManager.default.removeItem(at: wavURL) }
            guard let self = self else { return }
            let cfg = SettingsStore.shared.load()

            if engine == "cloud" {
                let (ok, textOrErr) = await InferenceEngine.shared.transcribeAudioWithCloud(wavURL: wavURL, language: language)
                await MainActor.run {
                    if ok { self.onTranscript(textOrErr, true) } else { self.onError(textOrErr) }
                }
                return
            }

            if engine == "whisper" {
                let binCandidates = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli", "/opt/homebrew/bin/whisper-cpp"]
                guard let bin = binCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                    await MainActor.run { self.onError("whisper-cli not found. Install via `brew install whisper-cpp`.") }
                    return
                }
                let modelPath = (cfg.whisperModelPath as NSString).expandingTildeInPath
                guard !modelPath.isEmpty && FileManager.default.fileExists(atPath: modelPath) else {
                    await MainActor.run { self.onError("Configure Whisper model path in Settings → Voice & Shortcuts.") }
                    return
                }
                var args = ["-m", modelPath, "-f", wavURL.path, "--no-timestamps"]
                if !language.isEmpty {
                    args.append(contentsOf: ["-l", language.components(separatedBy: CharacterSet(charactersIn: "-_")).first ?? language])
                }
                let (ok, out) = self.runCLI(bin: bin, args: args)
                await MainActor.run {
                    if ok && !out.isEmpty { self.onTranscript(out, true) }
                    else { self.onError(out.isEmpty ? "whisper-cli returned empty text." : out) }
                }
                return
            }

            if engine == "tinyasr" {
                let template = cfg.tinyasrCmd.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !template.isEmpty else {
                    await MainActor.run { self.onError("Configure TinyASR command in Settings → Voice & Shortcuts.") }
                    return
                }
                let escapedWav = wavURL.path.replacingOccurrences(of: "'", with: "'\\''")
                let cmd = template.contains("{wav}") ? template.replacingOccurrences(of: "{wav}", with: "'\(escapedWav)'") : "\(template) '\(escapedWav)'"
                let (ok, out) = self.runCLI(bin: "/bin/zsh", args: ["-lc", cmd])
                await MainActor.run {
                    if ok && !out.isEmpty { self.onTranscript(out, true) }
                    else { self.onError(out.isEmpty ? "TinyASR returned empty text." : out) }
                }
                return
            }

            await MainActor.run { self.onError("Unsupported voice engine: \(engine)") }
        }
    }

    private func runCLI(bin: String, args: [String]) -> (Bool, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let out = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if proc.terminationStatus == 0 { return (true, out) }
            let err = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, err.isEmpty ? "Exit \(proc.terminationStatus)" : err)
        } catch {
            return (false, error.localizedDescription)
        }
    }
}
