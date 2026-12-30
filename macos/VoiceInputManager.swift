import Foundation
import Speech
import AVFoundation
import WebKit

final class VoiceInputManager {
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioRecorder: AVAudioRecorder?
    private var recordingWavURL: URL?
    private var activeEngine: String = "apple"
    private var activeLanguage: String = ""
    private var isStoppingManually = false

    weak var targetWebView: WKWebView?
    private unowned let backend: BackendManager
    private let onTranscript: (WKWebView?, String, Bool) -> Void
    private let onError: (WKWebView?, String) -> Void

    init(
        backend: BackendManager,
        onTranscript: @escaping (WKWebView?, String, Bool) -> Void,
        onError: @escaping (WKWebView?, String) -> Void
    ) {
        self.backend = backend
        self.onTranscript = onTranscript
        self.onError = onError
    }

    func start(engine: String, language: String, target: WKWebView?) {
        stopAll()
        targetWebView = target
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
        // Request Microphone FIRST to avoid AVAudioEngine 0-channel format crash
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] micGranted in
            guard let self = self else { return }
            guard micGranted else {
                self.onError(self.targetWebView, "Microphone permission is required in System Settings → Privacy & Security → Microphone.")
                return
            }
            SFSpeechRecognizer.requestAuthorization { [weak self] auth in
                guard let self = self else { return }
                guard auth == .authorized else {
                    self.onError(self.targetWebView, "Speech Recognition permission is required in System Settings → Privacy & Security → Speech Recognition.")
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
            onError(targetWebView, "Apple Speech Recognition is currently unavailable.")
            return
        }

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            onError(targetWebView, "No active microphone input device detected.")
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
            onError(targetWebView, "Could not start microphone input: \(error.localizedDescription)")
            return
        }

        self.recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self = self else { return }
            if let res = result {
                self.onTranscript(self.targetWebView, res.bestTranscription.formattedString, res.isFinal)
                if res.isFinal {
                    self.stopAll()
                }
            } else if let error = error {
                let manual = self.isStoppingManually
                self.stopAll()
                if !manual {
                    self.onError(self.targetWebView, error.localizedDescription)
                }
            }
        }
    }

    private func startWavRecording() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.onError(self.targetWebView, "Microphone permission is required in System Settings.")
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
                        self.onError(self.targetWebView, "Could not start audio recording.")
                        return
                    }
                    self.audioRecorder = rec
                    self.recordingWavURL = tmpURL
                } catch {
                    self.onError(self.targetWebView, "Microphone recording failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func transcribeRecordedWav(wavURL: URL, engine: String, language: String) {
        backend.postJSON(
            path: "/api/voice/transcribe",
            body: ["wav_path": wavURL.path, "engine": engine, "language": language],
            timeout: 65
        ) { [weak self] obj in
            guard let self = self else { return }
            guard let obj = obj else {
                self.onError(self.targetWebView, "Voice transcription failed.")
                return
            }
            if let ok = obj["ok"] as? Bool, ok, let txt = obj["text"] as? String {
                self.onTranscript(self.targetWebView, txt, true)
            } else {
                let msg = (obj["error"] as? String) ?? "Voice transcription failed."
                self.onError(self.targetWebView, msg)
            }
        }
    }
}
