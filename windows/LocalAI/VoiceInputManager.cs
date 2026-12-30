using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using Microsoft.Web.WebView2.Wpf;
using Windows.Globalization;
using Windows.Media.SpeechRecognition;

namespace LocalAI;

public sealed class VoiceInputManager : IDisposable
{
    private readonly BackendManager _backend;
    private readonly Action<WebView2?, string, bool> _onTranscript;
    private readonly Action<WebView2?, string> _onError;

    private WebView2? _targetWebView;
    private string _activeEngine = "windows";
    private string _activeLanguage = string.Empty;
    private bool _stoppingManually;

    // WinRT Windows Speech Recognition state
    private SpeechRecognizer? _speechRecognizer;
    private readonly StringBuilder _committedSpeech = new();

    // Native WinMM 16 kHz mono 16-bit PCM WAV recorder (for whisper-cli.exe, tinyasr-cli.exe, Cloud Whisper)
    private WinMmWavRecorder? _wavRecorder;
    private string? _recordingWavPath;

    public VoiceInputManager(
        BackendManager backend,
        Action<WebView2?, string, bool> onTranscript,
        Action<WebView2?, string> onError)
    {
        _backend = backend;
        _onTranscript = onTranscript;
        _onError = onError;
    }

    public async void Start(string engine, string language, WebView2? target)
    {
        await StopAllAsync();
        _targetWebView = target;
        _activeEngine = string.IsNullOrWhiteSpace(engine) || engine == "apple" ? "windows" : engine.Trim().ToLowerInvariant();
        _activeLanguage = language ?? string.Empty;
        _stoppingManually = false;

        if (_activeEngine == "windows")
        {
            await StartWindowsSpeechAsync(_activeLanguage);
        }
        else
        {
            StartWavRecording();
        }
    }

    public async void Stop()
    {
        _stoppingManually = true;
        if (_wavRecorder != null)
        {
            var rec = _wavRecorder;
            string? wavPath = _recordingWavPath;
            _wavRecorder = null;
            _recordingWavPath = null;
            rec.StopAndDispose();
            if (!string.IsNullOrEmpty(wavPath) && File.Exists(wavPath))
            {
                await TranscribeRecordedWavAsync(wavPath, _activeEngine, _activeLanguage);
                return;
            }
        }

        if (_speechRecognizer != null)
        {
            string final = _committedSpeech.ToString().Trim();
            await StopAllAsync();
            _onTranscript(_targetWebView, final, true);
            return;
        }

        await StopAllAsync();
    }

    public async Task StopAllAsync()
    {
        if (_wavRecorder != null)
        {
            _wavRecorder.StopAndDispose();
            _wavRecorder = null;
        }
        if (!string.IsNullOrEmpty(_recordingWavPath))
        {
            try { File.Delete(_recordingWavPath); } catch { }
            _recordingWavPath = null;
        }

        var sr = _speechRecognizer;
        _speechRecognizer = null;
        _committedSpeech.Clear();
        if (sr != null)
        {
            try
            {
                if (sr.State != SpeechRecognizerState.Idle)
                {
                    await sr.ContinuousRecognitionSession.CancelAsync();
                }
            }
            catch
            {
            }
            finally
            {
                sr.Dispose();
            }
        }
    }

    private async Task StartWindowsSpeechAsync(string language)
    {
        try
        {
            SpeechRecognizer sr;
            if (!string.IsNullOrWhiteSpace(language) && Language.IsWellFormed(language))
            {
                try
                {
                    sr = new SpeechRecognizer(new Language(language));
                }
                catch
                {
                    sr = new SpeechRecognizer();
                }
            }
            else
            {
                sr = new SpeechRecognizer();
            }

            sr.Constraints.Add(new SpeechRecognitionTopicConstraint(SpeechRecognitionScenario.Dictation, "dictation"));
            var compile = await sr.CompileConstraintsAsync();
            if (compile.Status != SpeechRecognitionResultStatus.Success)
            {
                sr.Dispose();
                _onError(_targetWebView, $"Windows Speech unavailable ({compile.Status}). Enable Online Speech Recognition in Windows Settings → Privacy → Speech.");
                return;
            }

            _committedSpeech.Clear();
            _speechRecognizer = sr;

            sr.HypothesisGenerated += (_, args) =>
            {
                string prefix = _committedSpeech.Length > 0 ? _committedSpeech + " " : string.Empty;
                string live = (prefix + (args.Hypothesis?.Text ?? string.Empty)).Trim();
                if (!string.IsNullOrEmpty(live))
                {
                    _onTranscript(_targetWebView, live, false);
                }
            };

            sr.ContinuousRecognitionSession.ResultGenerated += (_, args) =>
            {
                string text = args.Result?.Text?.Trim() ?? string.Empty;
                if (!string.IsNullOrEmpty(text))
                {
                    if (_committedSpeech.Length > 0) _committedSpeech.Append(' ');
                    _committedSpeech.Append(text);
                    _onTranscript(_targetWebView, _committedSpeech.ToString(), false);
                }
            };

            sr.ContinuousRecognitionSession.Completed += (_, args) =>
            {
                if (_stoppingManually) return;
                if (args.Status == SpeechRecognitionResultStatus.Success || args.Status == SpeechRecognitionResultStatus.TimeoutExceeded)
                {
                    _onTranscript(_targetWebView, _committedSpeech.ToString().Trim(), true);
                }
                else
                {
                    _onError(_targetWebView, $"Windows Speech stopped ({args.Status}).");
                }
            };

            await sr.ContinuousRecognitionSession.StartAsync();
        }
        catch (COMException comEx) when ((uint)comEx.HResult == 0x80045509)
        {
            await StopAllAsync();
            _onError(_targetWebView, "Enable Online Speech Recognition in Windows Settings → Privacy & security → Speech (or switch to whisper-cli / Cloud Whisper in Settings).");
        }
        catch (Exception ex)
        {
            await StopAllAsync();
            _onError(_targetWebView, $"Windows Speech failed: {ex.Message}");
        }
    }

    private void StartWavRecording()
    {
        try
        {
            string tmpPath = Path.Combine(Path.GetTempPath(), $"localai-voice-{Guid.NewGuid():N}.wav");
            var recorder = new WinMmWavRecorder(tmpPath);
            recorder.Start();
            _wavRecorder = recorder;
            _recordingWavPath = tmpPath;
        }
        catch (Exception ex)
        {
            _onError(_targetWebView, $"Microphone recording failed: {ex.Message}");
        }
    }

    private async Task TranscribeRecordedWavAsync(string wavPath, string engine, string language)
    {
        try
        {
            using var doc = await _backend.PostJsonAsync("/api/voice/transcribe", new
            {
                wav_path = wavPath,
                engine,
                language,
            });
            if (doc == null)
            {
                _onError(_targetWebView, "Voice transcription failed.");
                return;
            }
            var root = doc.RootElement;
            bool ok = root.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
            if (ok && root.TryGetProperty("text", out var txtEl))
            {
                _onTranscript(_targetWebView, txtEl.GetString() ?? string.Empty, true);
            }
            else
            {
                string err = root.TryGetProperty("error", out var errEl) ? (errEl.GetString() ?? "Voice transcription failed.") : "Voice transcription failed.";
                _onError(_targetWebView, err);
            }
        }
        catch (Exception ex)
        {
            _onError(_targetWebView, $"Voice transcription error: {ex.Message}");
        }
    }

    public void Dispose()
    {
        _wavRecorder?.StopAndDispose();
        _wavRecorder = null;
        _speechRecognizer?.Dispose();
        _speechRecognizer = null;
    }

    // MARK: - Zero-Dependency Native Win32 winmm.dll 16 kHz / 16-bit / Mono PCM WAV Recorder
    private sealed class WinMmWavRecorder
    {
        private const uint CALLBACK_FUNCTION = 0x00030000;
        private const uint WIM_DATA = 0x3C0;
        private const int BufferCount = 4;
        private const int BufferBytes = 6400; // 200 ms @ 16kHz 16-bit mono

        private readonly string _outPath;
        private readonly object _lock = new();
        private readonly MemoryStream _pcm = new();
        private readonly List<GCHandle> _pinned = new();
        private readonly List<IntPtr> _headerPtrs = new();
        private WaveInProc? _callbackDelegate;
        private IntPtr _hWaveIn = IntPtr.Zero;
        private volatile bool _stopped;

        public WinMmWavRecorder(string outPath)
        {
            _outPath = outPath;
        }

        public void Start()
        {
            var fmt = new WAVEFORMATEX
            {
                wFormatTag = 1, // WAVE_FORMAT_PCM
                nChannels = 1,
                nSamplesPerSec = 16000,
                wBitsPerSample = 16,
                nBlockAlign = 2,
                nAvgBytesPerSec = 32000,
                cbSize = 0,
            };

            _callbackDelegate = OnWaveInProc;
            uint res = waveInOpen(out _hWaveIn, 0xFFFFFFFFu, ref fmt, _callbackDelegate, IntPtr.Zero, CALLBACK_FUNCTION);
            if (res != 0 || _hWaveIn == IntPtr.Zero)
            {
                throw new InvalidOperationException($"No active microphone device found (winmm error {res}).");
            }

            int hdrSize = Marshal.SizeOf<WAVEHDR>();
            for (int i = 0; i < BufferCount; i++)
            {
                byte[] buf = new byte[BufferBytes];
                var pin = GCHandle.Alloc(buf, GCHandleType.Pinned);
                _pinned.Add(pin);

                var hdr = new WAVEHDR
                {
                    lpData = pin.AddrOfPinnedObject(),
                    dwBufferLength = (uint)BufferBytes,
                };
                IntPtr hdrPtr = Marshal.AllocHGlobal(hdrSize);
                Marshal.StructureToPtr(hdr, hdrPtr, false);
                _headerPtrs.Add(hdrPtr);

                _ = waveInPrepareHeader(_hWaveIn, hdrPtr, (uint)hdrSize);
                _ = waveInAddBuffer(_hWaveIn, hdrPtr, (uint)hdrSize);
            }

            uint startRes = waveInStart(_hWaveIn);
            if (startRes != 0)
            {
                StopAndDispose();
                throw new InvalidOperationException($"Could not start microphone recording (winmm error {startRes}).");
            }
        }

        private void OnWaveInProc(IntPtr hwi, uint uMsg, IntPtr dwInstance, IntPtr dwParam1, IntPtr dwParam2)
        {
            if (uMsg != WIM_DATA || dwParam1 == IntPtr.Zero) return;
            var hdr = Marshal.PtrToStructure<WAVEHDR>(dwParam1);
            if (hdr.dwBytesRecorded > 0 && hdr.lpData != IntPtr.Zero)
            {
                byte[] chunk = new byte[hdr.dwBytesRecorded];
                Marshal.Copy(hdr.lpData, chunk, 0, chunk.Length);
                lock (_lock)
                {
                    _pcm.Write(chunk, 0, chunk.Length);
                }
            }
            if (!_stopped && _hWaveIn != IntPtr.Zero)
            {
                _ = waveInAddBuffer(_hWaveIn, dwParam1, (uint)Marshal.SizeOf<WAVEHDR>());
            }
        }

        public void StopAndDispose()
        {
            if (_stopped) return;
            _stopped = true;

            IntPtr h = _hWaveIn;
            _hWaveIn = IntPtr.Zero;
            if (h != IntPtr.Zero)
            {
                _ = waveInStop(h);
                _ = waveInReset(h);
                int hdrSize = Marshal.SizeOf<WAVEHDR>();
                foreach (IntPtr hdrPtr in _headerPtrs)
                {
                    _ = waveInUnprepareHeader(h, hdrPtr, (uint)hdrSize);
                }
                _ = waveInClose(h);
            }

            foreach (IntPtr hdrPtr in _headerPtrs)
            {
                Marshal.FreeHGlobal(hdrPtr);
            }
            _headerPtrs.Clear();

            foreach (var pin in _pinned)
            {
                if (pin.IsAllocated) pin.Free();
            }
            _pinned.Clear();

            byte[] pcmBytes;
            lock (_lock)
            {
                pcmBytes = _pcm.ToArray();
            }
            _pcm.Dispose();

            WriteWavFile(_outPath, pcmBytes);
        }

        private static void WriteWavFile(string path, byte[] pcmBytes)
        {
            using var fs = File.Create(path);
            using var bw = new BinaryWriter(fs, Encoding.ASCII);
            bw.Write(Encoding.ASCII.GetBytes("RIFF"));
            bw.Write(36 + pcmBytes.Length);
            bw.Write(Encoding.ASCII.GetBytes("WAVE"));
            bw.Write(Encoding.ASCII.GetBytes("fmt "));
            bw.Write(16);          // Subchunk1Size (PCM)
            bw.Write((short)1);    // AudioFormat (PCM)
            bw.Write((short)1);    // NumChannels (Mono)
            bw.Write(16000);       // SampleRate
            bw.Write(32000);       // ByteRate
            bw.Write((short)2);    // BlockAlign
            bw.Write((short)16);   // BitsPerSample
            bw.Write(Encoding.ASCII.GetBytes("data"));
            bw.Write(pcmBytes.Length);
            bw.Write(pcmBytes);
        }

        private delegate void WaveInProc(IntPtr hwi, uint uMsg, IntPtr dwInstance, IntPtr dwParam1, IntPtr dwParam2);

        [StructLayout(LayoutKind.Sequential)]
        private struct WAVEFORMATEX
        {
            public ushort wFormatTag;
            public ushort nChannels;
            public uint nSamplesPerSec;
            public uint nAvgBytesPerSec;
            public ushort nBlockAlign;
            public ushort wBitsPerSample;
            public ushort cbSize;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct WAVEHDR
        {
            public IntPtr lpData;
            public uint dwBufferLength;
            public uint dwBytesRecorded;
            public IntPtr dwUser;
            public uint dwFlags;
            public uint dwLoops;
            public IntPtr lpNext;
            public IntPtr reserved;
        }

        [DllImport("winmm.dll")]
        private static extern uint waveInOpen(out IntPtr phwi, uint uDeviceID, ref WAVEFORMATEX pwfx, WaveInProc dwCallback, IntPtr dwInstance, uint fdwOpen);

        [DllImport("winmm.dll")]
        private static extern uint waveInPrepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);

        [DllImport("winmm.dll")]
        private static extern uint waveInAddBuffer(IntPtr hwi, IntPtr pwh, uint cbwh);

        [DllImport("winmm.dll")]
        private static extern uint waveInStart(IntPtr hwi);

        [DllImport("winmm.dll")]
        private static extern uint waveInStop(IntPtr hwi);

        [DllImport("winmm.dll")]
        private static extern uint waveInReset(IntPtr hwi);

        [DllImport("winmm.dll")]
        private static extern uint waveInUnprepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);

        [DllImport("winmm.dll")]
        private static extern uint waveInClose(IntPtr hwi);
    }
}
