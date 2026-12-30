using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

namespace LocalAI;

public sealed class BackendManager : IDisposable
{
    public int Port { get; }
    public string SessionToken { get; }
    public string BaseUrl => $"http://127.0.0.1:{Port}";
    public string? LastError { get; private set; }

    private readonly HttpClient _http;
    private Process? _process;
    private IntPtr _jobHandle = IntPtr.Zero;
    private StreamWriter? _logWriter;
    private readonly object _logLock = new();

    private static readonly string LogsDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "LocalAI",
        "Logs"
    );
    private static readonly string LogPath = Path.Combine(LogsDir, "backend.log");

    public BackendManager()
    {
        byte[] bytes = RandomNumberGenerator.GetBytes(24);
        SessionToken = Convert.ToHexString(bytes).ToLowerInvariant();
        Port = PickAvailablePort(11435);
        _http = new HttpClient { Timeout = TimeSpan.FromSeconds(100) };
        _jobHandle = CreateKillOnCloseJob();
    }

    private static int PickAvailablePort(int preferred)
    {
        for (int candidate = preferred; candidate < preferred + 30; candidate++)
        {
            try
            {
                using var listener = new TcpListener(IPAddress.Loopback, candidate);
                listener.Start();
                listener.Stop();
                return candidate;
            }
            catch
            {
                // Port in use
            }
        }
        return preferred;
    }

    private static (string PythonExe, string BackendPy)? LocateBackend()
    {
        string baseDir = AppContext.BaseDirectory;
        string[] backendCandidates =
        {
            Path.Combine(baseDir, "resources", "backend.py"),
            Path.Combine(baseDir, "backend.py"),
            Path.GetFullPath(Path.Combine(baseDir, "..", "..", "..", "..", "..", "backend.py")),
        };

        string? backendPy = null;
        foreach (string c in backendCandidates)
        {
            if (File.Exists(c))
            {
                backendPy = c;
                break;
            }
        }
        if (backendPy == null) return null;

        string[] pythonCandidates =
        {
            Path.Combine(baseDir, "resources", "python", "python.exe"),
            Path.Combine(baseDir, "python", "python.exe"),
        };

        foreach (string p in pythonCandidates)
        {
            if (File.Exists(p))
            {
                return (p, backendPy);
            }
        }

        // Fallback to PATH Python for local developer runs
        string? pathPython = FindInPath("python.exe") ?? FindInPath("python3.exe");
        return pathPython != null ? (pathPython, backendPy) : null;
    }

    private static string? FindInPath(string exeName)
    {
        string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            try
            {
                string cand = Path.Combine(dir.Trim(), exeName);
                // Skip WindowsApps Microsoft Store stub
                if (cand.Contains("WindowsApps", StringComparison.OrdinalIgnoreCase)) continue;
                if (File.Exists(cand)) return cand;
            }
            catch
            {
            }
        }
        return null;
    }

    public void Start()
    {
        Stop();
        LastError = null;

        var located = LocateBackend();
        if (located == null)
        {
            LastError = "Could not find bundled Python runtime or backend.py. Reinstall Local AI to restore missing files.";
            return;
        }

        var (pythonExe, backendPy) = located.Value;
        string selfExe = Environment.ProcessPath ?? Path.Combine(AppContext.BaseDirectory, "LocalAI.exe");

        try
        {
            Directory.CreateDirectory(LogsDir);
            _logWriter = new StreamWriter(new FileStream(LogPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite), Encoding.UTF8)
            {
                AutoFlush = true,
            };
        }
        catch
        {
            _logWriter = null;
        }

        var psi = new ProcessStartInfo
        {
            FileName = pythonExe,
            WorkingDirectory = Path.GetDirectoryName(backendPy) ?? AppContext.BaseDirectory,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        psi.ArgumentList.Add(backendPy);
        psi.ArgumentList.Add("--port");
        psi.ArgumentList.Add(Port.ToString());
        psi.ArgumentList.Add("--watch-stdin");
        if (File.Exists(selfExe))
        {
            psi.ArgumentList.Add("--native-helper");
            psi.ArgumentList.Add(selfExe);
        }
        psi.Environment["LOCALAI_TOKEN"] = SessionToken;
        psi.Environment["PYTHONUNBUFFERED"] = "1";
        psi.Environment["PYTHONUTF8"] = "1";

        try
        {
            var proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
            proc.OutputDataReceived += (_, e) => WriteLogLine(e.Data);
            proc.ErrorDataReceived += (_, e) => WriteLogLine(e.Data);

            if (!proc.Start())
            {
                LastError = "Failed to start Local AI Python backend.";
                return;
            }

            if (_jobHandle != IntPtr.Zero)
            {
                _ = AssignProcessToJobObject(_jobHandle, proc.Handle);
            }

            proc.BeginOutputReadLine();
            proc.BeginErrorReadLine();
            _process = proc;
        }
        catch (Exception ex)
        {
            LastError = $"Failed to launch backend: {ex.Message}";
        }
    }

    private void WriteLogLine(string? line)
    {
        if (line == null) return;
        lock (_logLock)
        {
            try
            {
                _logWriter?.WriteLine(line);
            }
            catch
            {
            }
        }
    }

    public void Stop()
    {
        var proc = _process;
        _process = null;
        if (proc != null)
        {
            try
            {
                // Closing stdin triggers backend.py's --watch-stdin clean shutdown
                proc.StandardInput.Close();
            }
            catch
            {
            }

            try
            {
                if (!proc.WaitForExit(2000))
                {
                    proc.Kill(entireProcessTree: true);
                }
            }
            catch
            {
            }
            finally
            {
                proc.Dispose();
            }
        }

        lock (_logLock)
        {
            try
            {
                _logWriter?.Dispose();
            }
            catch
            {
            }
            _logWriter = null;
        }
    }

    public async Task<(bool Ready, string? Error)> WaitUntilReadyAsync(int retries = 50)
    {
        if (!string.IsNullOrEmpty(LastError))
        {
            return (false, LastError);
        }

        for (int i = 0; i < retries; i++)
        {
            if (_process != null && _process.HasExited)
            {
                string tail = ReadLogTail();
                return (false, string.IsNullOrEmpty(tail)
                    ? $"Backend exited unexpectedly (code {_process.ExitCode})."
                    : tail);
            }

            try
            {
                using var resp = await _http.GetAsync($"{BaseUrl}/api/health");
                if (resp.IsSuccessStatusCode)
                {
                    return (true, null);
                }
            }
            catch
            {
            }

            await Task.Delay(200);
        }

        string logTail = ReadLogTail();
        return (false, string.IsNullOrEmpty(logTail)
            ? $"Timed out waiting for Local AI backend on port {Port}."
            : logTail);
    }

    public string ReadLogTail()
    {
        try
        {
            if (!File.Exists(LogPath)) return string.Empty;
            using var fs = new FileStream(LogPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var sr = new StreamReader(fs, Encoding.UTF8);
            string txt = sr.ReadToEnd().Trim();
            return txt.Length > 450 ? txt[^450..] : txt;
        }
        catch
        {
            return string.Empty;
        }
    }

    public async Task<JsonDocument?> GetJsonAsync(string path)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, $"{BaseUrl}{path}");
        req.Headers.Add("X-LocalAI-Token", SessionToken);
        using var resp = await _http.SendAsync(req);
        if (!resp.IsSuccessStatusCode) return null;
        string body = await resp.Content.ReadAsStringAsync();
        return JsonDocument.Parse(body);
    }

    public async Task<JsonDocument?> PostJsonAsync(string path, object payload)
    {
        string json = JsonSerializer.Serialize(payload);
        using var req = new HttpRequestMessage(HttpMethod.Post, $"{BaseUrl}{path}")
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };
        req.Headers.Add("X-LocalAI-Token", SessionToken);
        using var resp = await _http.SendAsync(req);
        string body = await resp.Content.ReadAsStringAsync();
        return string.IsNullOrWhiteSpace(body) ? null : JsonDocument.Parse(body);
    }

    public async Task<string?> FetchMarkdownExportAsync(string convId)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, $"{BaseUrl}/api/conversations/{Uri.EscapeDataString(convId)}/export");
            req.Headers.Add("X-LocalAI-Token", SessionToken);
            using var resp = await _http.SendAsync(req);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsStringAsync();
        }
        catch
        {
            return null;
        }
    }

    public void Dispose()
    {
        Stop();
        _http.Dispose();
        if (_jobHandle != IntPtr.Zero)
        {
            CloseHandle(_jobHandle);
            _jobHandle = IntPtr.Zero;
        }
    }

    // MARK: - Win32 Job Object (guarantees zero orphan python.exe / llama-server.exe processes)
    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;

    private static IntPtr CreateKillOnCloseJob()
    {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) return IntPtr.Zero;

        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            BasicLimitInformation = new JOBOBJECT_BASIC_LIMIT_INFORMATION
            {
                LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            },
        };
        int length = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
        IntPtr ptr = Marshal.AllocHGlobal(length);
        try
        {
            Marshal.StructureToPtr(info, ptr, false);
            _ = SetInformationJobObject(job, JobObjectExtendedLimitInformation, ptr, (uint)length);
        }
        finally
        {
            Marshal.FreeHGlobal(ptr);
        }
        return job;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string? lpName);

    [DllImport("kernel32.dll")]
    private static extern bool SetInformationJobObject(IntPtr hJob, int infoType, IntPtr lpJobObjectInfo, uint cbJobObjectInfoLength);

    [DllImport("kernel32.dll")]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr hObject);
}
