#!/usr/bin/env python3
"""Zero-dependency local HTTP backend for Local AI on macOS and Windows."""

from __future__ import annotations

import argparse
import atexit
import base64
import ctypes
import json
import os
import platform
import re
import shlex
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import xml.etree.ElementTree as ET
import zipfile
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

APP_DIR = Path(__file__).resolve().parent
if str(APP_DIR) not in sys.path:
    sys.path.insert(0, str(APP_DIR))

import cloud_client
import mac_tools

DEFAULT_PORT = 11435
DEFAULT_LLAMA_HOST = "http://127.0.0.1:8080"
DEFAULT_OLLAMA_HOST = "http://127.0.0.1:11434"
DEFAULT_LMSTUDIO_HOST = "http://127.0.0.1:1234"
DEFAULT_MLX_HOST = "http://127.0.0.1:8081"

if sys.platform == "darwin":
    DEFAULT_SUPPORT_DIR = Path.home() / "Library" / "Application Support" / "LocalAI"
    DEFAULT_LOGS_DIR = Path.home() / "Library" / "Logs" / "LocalAI"
elif sys.platform == "win32":
    DEFAULT_SUPPORT_DIR = (
        Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData" / "Local")) / "LocalAI"
    )
    DEFAULT_LOGS_DIR = DEFAULT_SUPPORT_DIR / "Logs"
else:
    DEFAULT_SUPPORT_DIR = Path.home() / ".local" / "share" / "local-ai-mac"
    DEFAULT_LOGS_DIR = DEFAULT_SUPPORT_DIR / "logs"

DEFAULT_BIN_DIR = DEFAULT_SUPPORT_DIR / "bin"
DEFAULT_DB_PATH = DEFAULT_SUPPORT_DIR / "docs.db"
DEFAULT_MODELS_DIR = DEFAULT_SUPPORT_DIR / "models"
DEFAULT_SETTINGS_PATH = DEFAULT_SUPPORT_DIR / "settings.json"
LAUNCH_AGENT_PATH = Path.home() / "Library" / "LaunchAgents" / "dev.quocanh.localai.plist"
WIN_RUN_REG_PATH = r"Software\Microsoft\Windows\CurrentVersion\Run"
WIN_RUN_REG_NAME = "LocalAI"
MAX_JSON_BODY_BYTES = 50 * 1024 * 1024
NATIVE_HELPER_BIN: str = os.environ.get("LOCALAI_NATIVE_HELPER", "").strip()
NATIVE_BRIDGE_URL: str = os.environ.get("LOCALAI_NATIVE_BRIDGE_URL", "").strip()
_GPU_CACHE_LOCK = threading.Lock()
_GPU_INFO_STATIC: dict[str, Any] | None = None
_BATT_CACHE: tuple[float, bool] = (0.0, False)


def _subprocess_kwargs(new_group: bool = False) -> dict[str, Any]:
    if sys.platform == "win32":
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
        if new_group:
            flags |= getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0x00000200)
        return {"creationflags": flags}
    return {"start_new_session": True} if new_group else {}


def _is_executable_file(path: Path | str) -> bool:
    p = Path(path)
    if not p.is_file():
        return False
    if sys.platform == "win32":
        return True
    return os.access(p, os.X_OK)


def _win_launch_at_login_enabled() -> bool:
    if sys.platform != "win32":
        return False
    try:
        import winreg

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, WIN_RUN_REG_PATH, 0, winreg.KEY_READ) as key:
            val, _ = winreg.QueryValueEx(key, WIN_RUN_REG_NAME)
            return bool(str(val).strip())
    except Exception:
        return False

def _gguf_mirrors(repo: str, remote_name: str) -> list[str]:
    return [
        f"https://huggingface.co/{repo}/resolve/main/{remote_name}",
        f"https://modelscope.cn/models/{repo}/resolve/master/{remote_name}",
    ]


MODEL_CATALOG = [
    {
        "id": "qwen3.5-4b",
        "name": "Qwen 3.5 4B",
        "size_label": "~3.2 GB",
        "description": "Best all-around balance at ~3 GB for chat, coding, and screen scanning (262K context).",
        "files": [
            {
                "filename": "Qwen3.5-4B-Q4_K_M.gguf",
                "urls": _gguf_mirrors("unsloth/Qwen3.5-4B-GGUF", "Qwen3.5-4B-Q4_K_M.gguf"),
            },
            {
                "filename": "mmproj-Qwen3.5-4B-F16.gguf",
                "urls": _gguf_mirrors("unsloth/Qwen3.5-4B-GGUF", "mmproj-F16.gguf"),
            },
        ],
    },
    {
        "id": "gemma-4-e4b",
        "name": "Gemma 4 E4B",
        "size_label": "~5.6 GB",
        "description": "Google's native multimodal 4.5B-effective model; great for writing, chat, and vision on 8 GB+ GPUs.",
        "files": [
            {
                "filename": "gemma-4-E4B-it-Q4_K_M.gguf",
                "urls": _gguf_mirrors("unsloth/gemma-4-E4B-it-GGUF", "gemma-4-E4B-it-Q4_K_M.gguf"),
            },
            {
                "filename": "mmproj-gemma-4-E4B-it-F16.gguf",
                "urls": _gguf_mirrors("unsloth/gemma-4-E4B-it-GGUF", "mmproj-F16.gguf"),
            },
        ],
    },
    {
        "id": "qwen3.5-9b",
        "name": "Qwen 3.5 9B",
        "size_label": "~6.2 GB",
        "description": "Highest quality on 8 GB+ GPUs for dense document OCR, tables, coding, and reasoning.",
        "files": [
            {
                "filename": "Qwen3.5-9B-Q4_K_M.gguf",
                "urls": _gguf_mirrors("unsloth/Qwen3.5-9B-GGUF", "Qwen3.5-9B-Q4_K_M.gguf"),
            },
            {
                "filename": "mmproj-Qwen3.5-9B-F16.gguf",
                "urls": _gguf_mirrors("unsloth/Qwen3.5-9B-GGUF", "mmproj-F16.gguf"),
            },
        ],
    },
    {
        "id": "qwen3.5-2b",
        "name": "Qwen 3.5 2B",
        "size_label": "~1.8 GB",
        "description": "Lightest and fastest on-device model for quick replies and text scanning.",
        "files": [
            {
                "filename": "Qwen3.5-2B-Q4_K_M.gguf",
                "urls": _gguf_mirrors("unsloth/Qwen3.5-2B-GGUF", "Qwen3.5-2B-Q4_K_M.gguf"),
            },
            {
                "filename": "mmproj-Qwen3.5-2B-F16.gguf",
                "urls": _gguf_mirrors("unsloth/Qwen3.5-2B-GGUF", "mmproj-F16.gguf"),
            },
        ],
    },
]

INDEXED_EXTENSIONS = {
    ".md", ".txt", ".rst", ".py", ".c", ".h", ".cpp", ".hpp", ".cc",
    ".rs", ".swift", ".go", ".js", ".ts", ".toml", ".json", ".yaml",
    ".yml", ".sh", ".pdf", ".rtf", ".docx", ".doc",
}

IGNORED_DIRS = {
    ".git", "node_modules", "target", "build", "dist", "__pycache__",
    ".venv", "venv", ".mypy_cache", ".pytest_cache", ".cache", "DerivedData",
}

UNIVERSAL_SYSTEM_PROMPT = (
    "You are a helpful, clear, and concise AI assistant. "
    "Adapt naturally to whatever the user asks—writing, research, summarization, "
    "translation, math, everyday tasks, or programming—and answer directly without filler."
)

TRANSFORM_PROMPTS = {
    "proofread": "Fix grammar, spelling, and punctuation only. Preserve tone and meaning. Output ONLY the corrected text:\n\n",
    "rewrite": "Rewrite this clearly, naturally, and professionally. Output ONLY the rewritten text:\n\n",
    "concise": "Make this shorter and clearer while keeping all key facts. Output ONLY the shortened text:\n\n",
    "translate": "Translate this text cleanly and naturally into English (or if it is already in English, into the requested language). Preserve formatting and tone. Output ONLY the translation:\n\n",
    "summarize": "Summarize the key points in concise bullet points:\n\n",
    "explain": "Explain this clearly and concisely, highlighting any important details or potential improvements:\n\n",
}


DEFAULT_PROMPT_TEMPLATES: list[dict[str, str]] = [
    {"cmd": "/agenda", "label": "Today's Agenda & Weather", "prompt": "Check my Apple Calendar events for today and tomorrow, my incomplete Reminders, and the current weather, then give me a concise daily briefing."},
    {"cmd": "/weather", "label": "Local Weather", "prompt": "Check the current weather and 3-day forecast for my location and summarize what to expect."},
    {"cmd": "/notes", "label": "Search Apple Notes", "prompt": "Search my Apple Notes for: "},
    {"cmd": "/page", "label": "Summarize Browser Tab", "prompt": "Read my active browser tab and summarize the key points clearly."},
    {"cmd": "/fix", "label": "Fix Grammar", "prompt": "Fix grammar, spelling, and clarity without changing meaning. Output only the improved text:\n\n"},
    {"cmd": "/translate", "label": "Translate EN ↔ VI", "prompt": "Translate naturally between English and Vietnamese while keeping tone and formatting:\n\n"},
    {"cmd": "/email", "label": "Draft Reply", "prompt": "Draft a concise, polite, professional reply to this message:\n\n"},
    {"cmd": "/commit", "label": "Git Commit Message", "prompt": "Write a crisp Conventional Commits message (subject + brief bullets) for these changes:\n\n"},
]


class SettingsStore:
    def __init__(self, path: Path = DEFAULT_SETTINGS_PATH) -> None:
        self.path = Path(path)
        self._lock = threading.Lock()

    def get(self) -> dict[str, Any]:
        default_voice = "apple" if sys.platform == "darwin" else ("windows" if sys.platform == "win32" else "whisper")
        defaults: dict[str, Any] = {
            "idle_sleep_ac_min": 0,
            "idle_sleep_batt_min": 15,
            "auto_wake": True,
            "global_cmd_shift_s": True,
            "global_capture_shortcut": "alt+shift+s",
            "snipping_tool_hud": False,
            "mac_tools_enabled": True,
            "enabled_tools": dict(mac_tools.DEFAULT_ENABLED_GROUPS),
            "prompt_templates": list(DEFAULT_PROMPT_TEMPLATES),
            "default_engine": "local",
            "default_gguf_path": "",
            "default_ollama_model": "",
            "voice_engine": default_voice,
            "voice_language": "",
            "whisper_model_path": "",
            "tinyasr_cmd": "",
        }
        with self._lock:
            if self.path.exists():
                try:
                    data = json.loads(self.path.read_text(encoding="utf-8"))
                    if isinstance(data, dict):
                        if isinstance(data.get("enabled_tools"), dict):
                            merged_tools = dict(mac_tools.DEFAULT_ENABLED_GROUPS)
                            merged_tools.update({str(k): bool(v) for k, v in data["enabled_tools"].items()})
                            data["enabled_tools"] = merged_tools
                        defaults.update(data)
                except Exception:
                    pass
        if sys.platform == "win32" and defaults.get("voice_engine") == "apple":
            defaults["voice_engine"] = "windows"
        elif sys.platform == "darwin" and defaults.get("voice_engine") == "windows":
            defaults["voice_engine"] = "apple"
        if sys.platform == "darwin":
            defaults["launch_at_login"] = LAUNCH_AGENT_PATH.exists()
        elif sys.platform == "win32":
            defaults["launch_at_login"] = _win_launch_at_login_enabled()
        else:
            defaults["launch_at_login"] = False
        return defaults

    def update(self, patch: dict[str, Any]) -> dict[str, Any]:
        cur = self.get()
        allowed = (
            "idle_sleep_ac_min", "idle_sleep_batt_min", "auto_wake", "global_cmd_shift_s",
            "global_capture_shortcut", "snipping_tool_hud", "mac_tools_enabled", "enabled_tools",
            "prompt_templates", "default_engine",
            "default_gguf_path", "default_ollama_model", "voice_engine", "voice_language",
            "whisper_model_path", "tinyasr_cmd",
        )
        for k in allowed:
            if k in patch:
                cur[k] = patch[k]
        with self._lock:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.write_text(
                json.dumps({k: v for k, v in cur.items() if k != "launch_at_login"}, indent=2),
                encoding="utf-8",
            )
        return self.get()


def toggle_launch_agent(enabled: bool) -> tuple[bool, str]:
    if sys.platform == "win32":
        try:
            import winreg

            with winreg.CreateKey(winreg.HKEY_CURRENT_USER, WIN_RUN_REG_PATH) as key:
                if not enabled:
                    try:
                        winreg.DeleteValue(key, WIN_RUN_REG_NAME)
                    except FileNotFoundError:
                        pass
                    return True, "Launch at Sign-in disabled"
                exe_path = NATIVE_HELPER_BIN if (NATIVE_HELPER_BIN and Path(NATIVE_HELPER_BIN).is_file()) else ""
                if not exe_path:
                    cand = Path(os.environ.get("LOCALAPPDATA") or "") / "Programs" / "Local AI" / "LocalAI.exe"
                    if cand.is_file():
                        exe_path = str(cand)
                if not exe_path:
                    return False, "LocalAI.exe path not found."
                winreg.SetValueEx(key, WIN_RUN_REG_NAME, 0, winreg.REG_SZ, f'"{exe_path}" --background')
                return True, "Launch at Sign-in enabled (starts silently in System Tray)"
        except Exception as exc:
            return False, f"Failed to update Windows startup: {exc}"
    if sys.platform != "darwin":
        return False, "Launch at login is only available on macOS and Windows."
    if not enabled:
        if LAUNCH_AGENT_PATH.exists():
            LAUNCH_AGENT_PATH.unlink()
        return True, "Launch at Login disabled"

    app_exec = Path("/Applications/Local AI.app/Contents/MacOS/LocalAI")
    if not app_exec.exists():
        app_exec = Path.home() / "Applications" / "Local AI.app" / "Contents" / "MacOS" / "LocalAI"
    plist = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>dev.quocanh.localai</string>
  <key>ProgramArguments</key>
  <array>
    <string>{app_exec}</string>
    <string>--background</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
</dict>
</plist>
"""
    LAUNCH_AGENT_PATH.parent.mkdir(parents=True, exist_ok=True)
    LAUNCH_AGENT_PATH.write_text(plist, encoding="utf-8")
    return True, "Launch at Login enabled (starts silently in Menu Bar)"


def notify_macos(title: str, body: str) -> None:
    if sys.platform != "darwin":
        return
    t = title.replace('"', '\\"')
    b = body.replace('"', '\\"').replace("\n", " ")[:180]
    subprocess.run(
        ["osascript", "-e", f'display notification "{b}" with title "{t}"'],
        capture_output=True, timeout=3.0, check=False,
    )


def _copy_to_windows_clipboard(text: str) -> bool:
    """Copy arbitrary Unicode text to the Windows clipboard via Win32 API (64-bit safe)."""
    try:
        user32 = ctypes.windll.user32
        kernel32 = ctypes.windll.kernel32

        GMEM_MOVEABLE = 0x0002
        CF_UNICODETEXT = 13

        kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
        kernel32.GlobalAlloc.restype = ctypes.c_void_p
        kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
        kernel32.GlobalLock.restype = ctypes.c_void_p
        kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
        kernel32.GlobalUnlock.restype = ctypes.c_int
        kernel32.GlobalFree.argtypes = [ctypes.c_void_p]
        kernel32.GlobalFree.restype = ctypes.c_void_p

        user32.OpenClipboard.argtypes = [ctypes.c_void_p]
        user32.OpenClipboard.restype = ctypes.c_int
        user32.EmptyClipboard.argtypes = []
        user32.EmptyClipboard.restype = ctypes.c_int
        user32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
        user32.SetClipboardData.restype = ctypes.c_void_p
        user32.CloseClipboard.argtypes = []
        user32.CloseClipboard.restype = ctypes.c_int

        data = text.encode("utf-16-le") + b"\x00\x00"
        opened = False
        for _ in range(5):
            if user32.OpenClipboard(None):
                opened = True
                break
            time.sleep(0.03)
        if not opened:
            return False

        hmem = None
        try:
            user32.EmptyClipboard()
            hmem = kernel32.GlobalAlloc(GMEM_MOVEABLE, len(data))
            if not hmem:
                return False
            ptr = kernel32.GlobalLock(hmem)
            if not ptr:
                kernel32.GlobalFree(hmem)
                return False
            try:
                ctypes.memmove(ptr, data, len(data))
            finally:
                kernel32.GlobalUnlock(hmem)
            if not user32.SetClipboardData(CF_UNICODETEXT, hmem):
                kernel32.GlobalFree(hmem)
                return False
            hmem = None  # Clipboard owns handle now
            return True
        finally:
            if hmem:
                kernel32.GlobalFree(hmem)
            user32.CloseClipboard()
    except Exception:
        return False


def copy_to_clipboard(text: str) -> bool:
    if not text:
        return False
    if sys.platform == "win32":
        return _copy_to_windows_clipboard(text)
    if sys.platform == "darwin" and shutil.which("pbcopy"):
        subprocess.run(["pbcopy"], input=text.encode("utf-8"), timeout=3.0, check=False)
        return True
    if shutil.which("wl-copy"):
        proc = subprocess.Popen(["wl-copy"], stdin=subprocess.PIPE)
        assert proc.stdin is not None
        proc.stdin.write(text.encode("utf-8"))
        proc.stdin.close()
        return True
    return False


class LocalStore:
    """Thread-safe SQLite FTS5 docs index + conversation history store."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._last_refresh_ts = 0.0
        self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._init_schema()

    def _init_schema(self) -> None:
        with self._lock:
            self._conn.executescript(
                """
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                PRAGMA foreign_keys=ON;

                CREATE TABLE IF NOT EXISTS folders (
                    path TEXT PRIMARY KEY,
                    added_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS files (
                    path TEXT PRIMARY KEY,
                    folder TEXT NOT NULL,
                    mtime REAL NOT NULL,
                    size INTEGER NOT NULL,
                    chunk_count INTEGER NOT NULL
                );

                CREATE TABLE IF NOT EXISTS chunks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    file_path TEXT NOT NULL,
                    start_line INTEGER NOT NULL,
                    end_line INTEGER NOT NULL,
                    content TEXT NOT NULL
                );

                CREATE INDEX IF NOT EXISTS idx_chunks_file ON chunks(file_path);

                CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
                    file_path, content, content='chunks', content_rowid='id', tokenize='porter unicode61'
                );

                CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
                    INSERT INTO chunks_fts(rowid, file_path, content) VALUES (new.id, new.file_path, new.content);
                END;
                CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
                    INSERT INTO chunks_fts(chunks_fts, rowid, file_path, content) VALUES ('delete', old.id, old.file_path, old.content);
                END;
                CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE ON chunks BEGIN
                    INSERT INTO chunks_fts(chunks_fts, rowid, file_path, content) VALUES ('delete', old.id, old.file_path, old.content);
                    INSERT INTO chunks_fts(rowid, file_path, content) VALUES (new.id, new.file_path, new.content);
                END;

                CREATE TABLE IF NOT EXISTS conversations (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    lang TEXT NOT NULL DEFAULT 'General',
                    pinned INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    conv_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                    role TEXT NOT NULL,
                    content TEXT NOT NULL,
                    thinking TEXT NOT NULL DEFAULT '',
                    sources_json TEXT NOT NULL DEFAULT '[]',
                    stats_json TEXT NOT NULL DEFAULT '{}',
                    created_at REAL NOT NULL
                );

                CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conv_id, id);

                CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                    conv_id UNINDEXED, content, content='messages', content_rowid='id', tokenize='porter unicode61'
                );

                CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
                    INSERT INTO messages_fts(rowid, conv_id, content) VALUES (new.id, new.conv_id, new.content);
                END;
                CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
                    INSERT INTO messages_fts(messages_fts, rowid, conv_id, content) VALUES ('delete', old.id, old.conv_id, old.content);
                END;
                CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE ON messages BEGIN
                    INSERT INTO messages_fts(messages_fts, rowid, conv_id, content) VALUES ('delete', old.id, old.conv_id, old.content);
                    INSERT INTO messages_fts(rowid, conv_id, content) VALUES (new.id, new.conv_id, new.content);
                END;
                """
            )
            # Safe schema migration for existing DBs
            cols = {r["name"] for r in self._conn.execute("PRAGMA table_info(conversations)").fetchall()}
            if "pinned" not in cols:
                self._conn.execute("ALTER TABLE conversations ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0")
            # Backfill messages_fts once if existing messages predate FTS index
            msg_cnt = self._conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
            if msg_cnt > 0:
                fts_cnt = self._conn.execute("SELECT COUNT(*) FROM messages_fts").fetchone()[0]
                if fts_cnt == 0:
                    self._conn.execute("INSERT INTO messages_fts(messages_fts) VALUES('rebuild')")
            self._conn.commit()

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    def list_conversations(self, limit: int = 80, query: str = "") -> list[dict[str, Any]]:
        q = (query or "").strip()
        with self._lock:
            if not q:
                rows = self._conn.execute(
                    "SELECT id, title, lang, pinned, updated_at FROM conversations "
                    "ORDER BY pinned DESC, updated_at DESC LIMIT ?",
                    (limit,),
                ).fetchall()
                return [dict(r) for r in rows]

            seen: dict[str, dict[str, Any]] = {}
            like_pat = f"%{q}%"
            title_rows = self._conn.execute(
                "SELECT id, title, lang, pinned, updated_at FROM conversations "
                "WHERE title LIKE ? ORDER BY pinned DESC, updated_at DESC LIMIT ?",
                (like_pat, limit),
            ).fetchall()
            for r in title_rows:
                item = dict(r)
                item["snippet"] = ""
                seen[r["id"]] = item

            fts_q = self._build_fts_query(q)
            if fts_q:
                try:
                    msg_rows = self._conn.execute(
                        "SELECT c.id, c.title, c.lang, c.pinned, c.updated_at, m.content "
                        "FROM messages_fts JOIN messages m ON m.id = messages_fts.rowid "
                        "JOIN conversations c ON c.id = m.conv_id "
                        "WHERE messages_fts MATCH ? ORDER BY bm25(messages_fts) ASC LIMIT ?",
                        (fts_q, limit),
                    ).fetchall()
                    for r in msg_rows:
                        cid = r["id"]
                        snippet = " ".join(str(r["content"]).split())[:120]
                        if cid not in seen:
                            seen[cid] = {
                                "id": cid, "title": r["title"], "lang": r["lang"],
                                "pinned": r["pinned"], "updated_at": r["updated_at"],
                                "snippet": snippet,
                            }
                        elif not seen[cid].get("snippet"):
                            seen[cid]["snippet"] = snippet
                except Exception:
                    pass
            return sorted(seen.values(), key=lambda x: (int(x.get("pinned") or 0), float(x.get("updated_at") or 0)), reverse=True)[:limit]

    def create_conversation(self, title: str = "New Chat", lang: str = "General") -> dict[str, Any]:
        cid = uuid.uuid4().hex[:12]
        now = time.time()
        with self._lock:
            self._conn.execute(
                "INSERT INTO conversations(id, title, lang, pinned, updated_at) VALUES (?, ?, ?, 0, ?)",
                (cid, title[:80], lang, now),
            )
            self._conn.commit()
        return {"id": cid, "title": title[:80], "lang": lang, "pinned": 0, "updated_at": now}

    def get_conversation(self, conv_id: str) -> dict[str, Any] | None:
        with self._lock:
            conv = self._conn.execute(
                "SELECT id, title, lang, pinned, updated_at FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            if conv is None:
                return None
            msgs = self._conn.execute(
                "SELECT id, role, content, thinking, sources_json, stats_json, created_at "
                "FROM messages WHERE conv_id = ? ORDER BY id ASC",
                (conv_id,),
            ).fetchall()
            d = dict(conv)
            d["messages"] = [
                {
                    "id": m["id"],
                    "role": m["role"],
                    "content": m["content"],
                    "thinking": m["thinking"],
                    "sources": json.loads(m["sources_json"] or "[]"),
                    "stats": json.loads(m["stats_json"] or "{}"),
                    "created_at": m["created_at"],
                }
                for m in msgs
            ]
            return d

    def rename_conversation(self, conv_id: str, title: str) -> bool:
        with self._lock:
            cur = self._conn.execute(
                "UPDATE conversations SET title = ?, updated_at = ? WHERE id = ?",
                (title.strip()[:80] or "Untitled", time.time(), conv_id),
            )
            self._conn.commit()
            return cur.rowcount > 0

    def pin_conversation(self, conv_id: str, pinned: bool) -> bool:
        with self._lock:
            cur = self._conn.execute(
                "UPDATE conversations SET pinned = ? WHERE id = ?",
                (1 if pinned else 0, conv_id),
            )
            self._conn.commit()
            return cur.rowcount > 0

    def truncate_conversation(self, conv_id: str, keep_count: int) -> bool:
        keep = max(0, int(keep_count))
        with self._lock:
            rows = self._conn.execute(
                "SELECT id FROM messages WHERE conv_id = ? ORDER BY id ASC", (conv_id,)
            ).fetchall()
            to_delete = [r["id"] for r in rows[keep:]]
            for mid in to_delete:
                self._conn.execute("DELETE FROM messages WHERE id = ?", (mid,))
            self._conn.execute("UPDATE conversations SET updated_at = ? WHERE id = ?", (time.time(), conv_id))
            self._conn.commit()
            return True

    def import_conversation(self, title: str, messages: list[dict[str, Any]]) -> dict[str, Any]:
        first_user = next((str(m.get("content", "")).strip() for m in messages if m.get("role") == "user" and str(m.get("content", "")).strip()), "")
        resolved_title = (title.strip() or (first_user.splitlines()[0] if first_user else "HUD Chat"))[:48]
        conv = self.create_conversation(title=resolved_title)
        cid = conv["id"]
        for m in messages:
            role = str(m.get("role", "user"))
            content = str(m.get("content", "")).strip()
            if role in ("user", "assistant") and content:
                self.add_message(cid, role, content)
        return conv

    def delete_conversation(self, conv_id: str) -> bool:
        with self._lock:
            cur = self._conn.execute("DELETE FROM conversations WHERE id = ?", (conv_id,))
            self._conn.commit()
            return cur.rowcount > 0

    def add_message(
        self,
        conv_id: str,
        role: str,
        content: str,
        thinking: str = "",
        sources: list[dict[str, Any]] | None = None,
        stats: dict[str, Any] | None = None,
        lang: str = "General",
    ) -> None:
        now = time.time()
        with self._lock:
            exists = self._conn.execute(
                "SELECT title FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            if exists is None:
                title = (content.strip().splitlines()[0] if content.strip() else "New Chat")[:48]
                self._conn.execute(
                    "INSERT INTO conversations(id, title, lang, updated_at) VALUES (?, ?, ?, ?)",
                    (conv_id, title, lang, now),
                )
            else:
                if exists["title"] == "New Chat" and role == "user" and content.strip():
                    new_title = content.strip().splitlines()[0][:48]
                    self._conn.execute(
                        "UPDATE conversations SET title = ?, lang = ?, updated_at = ? WHERE id = ?",
                        (new_title, lang, now, conv_id),
                    )
                else:
                    self._conn.execute("UPDATE conversations SET updated_at = ? WHERE id = ?", (now, conv_id))
            self._conn.execute(
                "INSERT INTO messages(conv_id, role, content, thinking, sources_json, stats_json, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
                (conv_id, role, content, thinking, json.dumps(sources or []), json.dumps(stats or {}), now),
            )
            self._conn.commit()

    def export_markdown(self, conv_id: str) -> str | None:
        conv = self.get_conversation(conv_id)
        if conv is None:
            return None
        lines = [f"# {conv['title']}", ""]
        for m in conv["messages"]:
            who = "You" if m["role"] == "user" else "Local AI"
            lines.append(f"## {who}")
            if m.get("sources"):
                cites = ", ".join(
                    f"{Path(s['file_path']).name}:{s['start_line']}-{s['end_line']}" for s in m["sources"]
                )
                lines.append(f"*Sources: {cites}*")
            lines.append("")
            lines.append(m["content"])
            lines.append("")
        return "\n".join(lines)

    def list_folders(self) -> list[str]:
        with self._lock:
            rows = self._conn.execute("SELECT path FROM folders ORDER BY added_at ASC").fetchall()
            return [r["path"] for r in rows]

    def add_folder(self, folder_path: str) -> str:
        resolved = str(Path(folder_path).expanduser().resolve())
        with self._lock:
            self._conn.execute("INSERT OR IGNORE INTO folders(path, added_at) VALUES (?, ?)", (resolved, time.time()))
            self._conn.commit()
        return resolved

    def remove_folder(self, folder_path: str) -> None:
        resolved = str(Path(folder_path).expanduser().resolve())
        with self._lock:
            rows = self._conn.execute("SELECT path FROM files WHERE folder = ?", (resolved,)).fetchall()
            for r in rows:
                self._conn.execute("DELETE FROM chunks WHERE file_path = ?", (r["path"],))
            self._conn.execute("DELETE FROM files WHERE folder = ?", (resolved,))
            self._conn.execute("DELETE FROM folders WHERE path = ?", (resolved,))
            self._conn.commit()

    @staticmethod
    def _extract_docx_text(file_path: Path) -> str:
        try:
            with zipfile.ZipFile(file_path, "r") as zf:
                xml_bytes = zf.read("word/document.xml")
            root = ET.fromstring(xml_bytes)
            paragraphs: list[str] = []
            for p in root.iter():
                if p.tag.endswith("}p") or p.tag == "p":
                    texts = [
                        (node.text or "")
                        for node in p.iter()
                        if (node.tag.endswith("}t") or node.tag == "t") and node.text
                    ]
                    if texts:
                        paragraphs.append("".join(texts))
            return "\n".join(paragraphs)
        except Exception:
            return ""

    @staticmethod
    def _extract_rtf_text(file_path: Path) -> str:
        try:
            raw = file_path.read_bytes().decode("latin-1", errors="ignore")
            raw = re.sub(r"\\par[d]?\b ?", "\n", raw)
            raw = re.sub(r"\\tab\b ?", "\t", raw)
            raw = re.sub(r"\\'([0-9a-fA-F]{2})", lambda m: bytes([int(m.group(1), 16)]).decode("cp1252", errors="ignore"), raw)
            raw = re.sub(r"\\[*]?\\[a-zA-Z]+-?\d* ?", "", raw)
            raw = re.sub(r"\\[a-zA-Z]+-?\d* ?", "", raw)
            raw = raw.replace("{", "").replace("}", "")
            return "\n".join(line.strip() for line in raw.splitlines() if line.strip())
        except Exception:
            return ""

    @staticmethod
    def _extract_text(file_path: Path) -> str:
        ext = file_path.suffix.lower()
        if ext == ".pdf":
            if sys.platform == "darwin" and NATIVE_HELPER_BIN and _is_executable_file(NATIVE_HELPER_BIN):
                try:
                    res = subprocess.run(
                        [NATIVE_HELPER_BIN, "--extract-pdf", str(file_path)],
                        capture_output=True, timeout=30, check=False, **_subprocess_kwargs(),
                    )
                    if res.returncode == 0:
                        txt = res.stdout.decode("utf-8", errors="replace")
                        if txt.strip():
                            return txt
                except Exception:
                    pass
            try:
                import pypdf  # type: ignore

                reader = pypdf.PdfReader(str(file_path))
                parts = [p.extract_text() or "" for p in reader.pages]
                joined = "\n\n".join(t for t in parts if t.strip())
                if joined.strip():
                    return joined
            except Exception:
                pass
            if shutil.which("pdftotext"):
                try:
                    res = subprocess.run(
                        ["pdftotext", "-layout", str(file_path), "-"],
                        capture_output=True, timeout=30, **_subprocess_kwargs(),
                    )
                    if res.returncode == 0:
                        return res.stdout.decode("utf-8", errors="replace")
                except Exception:
                    return ""
            return ""
        if ext == ".docx":
            txt = LocalStore._extract_docx_text(file_path)
            if txt.strip():
                return txt
        if ext in (".rtf", ".docx", ".doc") and shutil.which("textutil"):
            try:
                res = subprocess.run(
                    ["textutil", "-convert", "txt", "-stdout", str(file_path)],
                    capture_output=True, timeout=30, **_subprocess_kwargs(),
                )
                if res.returncode == 0:
                    return res.stdout.decode("utf-8", errors="replace")
            except Exception:
                return ""
        if ext == ".rtf":
            return LocalStore._extract_rtf_text(file_path)
        try:
            raw = file_path.read_bytes()
        except Exception:
            return ""
        if b"\x00" in raw[:4096]:
            return ""
        return raw.decode("utf-8", errors="replace")

    @staticmethod
    def _chunk_text(text: str, target_chars: int = 1200, overlap_chars: int = 150) -> list[tuple[int, int, str]]:
        lines = text.splitlines()
        if not lines:
            return []
        chunks: list[tuple[int, int, str]] = []
        n = len(lines)
        i = 0
        while i < n:
            start_idx = i
            total = 0
            buf: list[str] = []
            while i < n:
                line = lines[i]
                add_len = len(line) + (1 if buf else 0)
                if buf and total + add_len > target_chars:
                    break
                buf.append(line)
                total += add_len
                i += 1
            end_idx = i - 1
            chunk_str = "\n".join(buf).strip()
            if chunk_str:
                chunks.append((start_idx + 1, end_idx + 1, chunk_str))
            if i >= n:
                break
            back_chars = 0
            back_lines = 0
            for j in range(end_idx, start_idx, -1):
                back_chars += len(lines[j]) + 1
                back_lines += 1
                if back_chars >= overlap_chars:
                    break
            i = max(start_idx + 1, i - back_lines)
        return chunks

    def index_folder(self, folder_path: str) -> dict[str, int]:
        folder_str = self.add_folder(folder_path)
        root = Path(folder_str)
        if not root.is_dir():
            return {"indexed": 0, "skipped": 0, "removed": 0}
        discovered: dict[str, tuple[float, int]] = {}
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d not in IGNORED_DIRS and not d.startswith(".")]
            for name in filenames:
                p = Path(dirpath) / name
                ext = p.suffix.lower()
                if ext not in INDEXED_EXTENSIONS:
                    continue
                try:
                    st = p.stat()
                except OSError:
                    continue
                max_sz = 25 * 1024 * 1024 if ext == ".pdf" else 10 * 1024 * 1024
                if st.st_size == 0 or st.st_size > max_sz:
                    continue
                discovered[str(p)] = (st.st_mtime, st.st_size)

        with self._lock:
            existing_rows = self._conn.execute("SELECT path, mtime, size FROM files WHERE folder = ?", (folder_str,)).fetchall()
            existing = {r["path"]: (r["mtime"], r["size"]) for r in existing_rows}

        removed = 0
        for stale in set(existing.keys()) - set(discovered.keys()):
            with self._lock:
                self._conn.execute("DELETE FROM chunks WHERE file_path = ?", (stale,))
                self._conn.execute("DELETE FROM files WHERE path = ?", (stale,))
                self._conn.commit()
            removed += 1

        indexed = 0
        skipped = 0
        for fpath, (mtime, size) in discovered.items():
            prev = existing.get(fpath)
            if prev is not None and abs(prev[0] - mtime) < 1e-6 and prev[1] == size:
                skipped += 1
                continue
            text = self._extract_text(Path(fpath))
            chunks = self._chunk_text(text) if text.strip() else []
            with self._lock:
                self._conn.execute("DELETE FROM chunks WHERE file_path = ?", (fpath,))
                if chunks:
                    self._conn.executemany(
                        "INSERT INTO chunks(file_path, start_line, end_line, content) VALUES (?, ?, ?, ?)",
                        [(fpath, s, e, c) for (s, e, c) in chunks],
                    )
                self._conn.execute(
                    "INSERT INTO files(path, folder, mtime, size, chunk_count) VALUES (?, ?, ?, ?, ?) "
                    "ON CONFLICT(path) DO UPDATE SET folder=excluded.folder, mtime=excluded.mtime, size=excluded.size, chunk_count=excluded.chunk_count",
                    (fpath, folder_str, mtime, size, len(chunks)),
                )
                self._conn.commit()
            indexed += 1
        return {"indexed": indexed, "skipped": skipped, "removed": removed}

    def index_all(self) -> dict[str, int]:
        totals = {"indexed": 0, "skipped": 0, "removed": 0}
        for folder in self.list_folders():
            res = self.index_folder(folder)
            for k in totals:
                totals[k] += res[k]
        self._last_refresh_ts = time.time()
        return totals

    def refresh_if_stale(self, min_interval_s: float = 30.0) -> bool:
        now = time.time()
        if now - self._last_refresh_ts < min_interval_s:
            return False
        self._last_refresh_ts = now
        if self.list_folders():
            self.index_all()
            return True
        return False

    @staticmethod
    def _build_fts_query(query: str) -> str:
        raw_tokens = re.findall(r"\w+", query, re.UNICODE)
        seen: set[str] = set()
        tokens: list[str] = []
        for tok in raw_tokens:
            clean = tok.replace('"', "").strip("_")
            if not clean:
                continue
            low = clean.lower()
            if len(low) < 2 and not low.isdigit():
                continue
            if low not in seen:
                seen.add(low)
                tokens.append(f'"{clean}"')
        if not tokens and raw_tokens:
            fallback = raw_tokens[0].replace('"', "")
            if fallback:
                tokens = [f'"{fallback}"']
        return " OR ".join(tokens)

    def search(self, query: str, limit: int = 5) -> list[dict[str, Any]]:
        fts_query = self._build_fts_query(query)
        if not fts_query:
            return []
        with self._lock:
            rows = self._conn.execute(
                "SELECT c.file_path, c.start_line, c.end_line, c.content, bm25(chunks_fts) AS score "
                "FROM chunks_fts JOIN chunks c ON c.id = chunks_fts.rowid "
                "WHERE chunks_fts MATCH ? ORDER BY score ASC LIMIT ?",
                (fts_query, limit),
            ).fetchall()
        return [
            {
                "file_path": r["file_path"],
                "start_line": r["start_line"],
                "end_line": r["end_line"],
                "content": r["content"],
                "score": float(r["score"]),
            }
            for r in rows
        ]

    def get_stats(self) -> dict[str, Any]:
        with self._lock:
            folders = [r["path"] for r in self._conn.execute("SELECT path FROM folders ORDER BY added_at ASC").fetchall()]
            file_count = self._conn.execute("SELECT COUNT(*) FROM files").fetchone()[0]
            chunk_count = self._conn.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
        db_size = self.db_path.stat().st_size if self.db_path.exists() else 0
        return {"folders": folders, "file_count": int(file_count), "chunk_count": int(chunk_count), "db_size_bytes": int(db_size)}


class ModelDownloader:
    """Resumable background GGUF model downloader with live progress."""

    def __init__(self, models_dir: Path) -> None:
        self.models_dir = Path(models_dir)
        self.models_dir.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._cancel = threading.Event()
        self._state: dict[str, Any] = {
            "status": "idle", "model_id": "", "current_file": "",
            "file_index": 0, "file_count": 0, "downloaded_mb": 0.0,
            "total_mb": 0.0, "percent": 0.0, "speed_mb_s": 0.0, "error": "",
        }

    def get_status(self) -> dict[str, Any]:
        with self._lock:
            return dict(self._state)

    def cancel(self) -> None:
        self._cancel.set()

    def start(self, model_id: str) -> tuple[bool, str]:
        entry = next((m for m in MODEL_CATALOG if m["id"] == model_id), None)
        if entry is None:
            return False, f"Unknown model id: {model_id}"
        with self._lock:
            if self._state["status"] == "downloading":
                return False, f"Already downloading {self._state['model_id']}"
            self._cancel.clear()
            self._state = {
                "status": "downloading", "model_id": model_id,
                "current_file": entry["files"][0]["filename"],
                "file_index": 1, "file_count": len(entry["files"]),
                "downloaded_mb": 0.0, "total_mb": 0.0, "percent": 0.0, "speed_mb_s": 0.0, "error": "",
            }
        threading.Thread(target=self._run, args=(entry,), daemon=True).start()
        return True, f"Started downloading {entry['name']}"

    def _open_with_failover(self, urls: list[str], existing: int):
        """Try primary URL (with optional HF_TOKEN), failing over cleanly on HTTP 429/errors."""
        hf_token = (os.environ.get("HF_TOKEN") or os.environ.get("HUGGING_FACE_HUB_TOKEN") or "").strip()
        ua = (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) LocalAI/2.4"
            if sys.platform == "win32"
            else "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) LocalAI/2.4"
        )
        last_err: Exception | None = None
        for url in urls:
            for attempt_existing in ([existing, 0] if existing > 0 else [0]):
                headers = {"User-Agent": ua}
                if hf_token and "huggingface.co" in url:
                    headers["Authorization"] = f"Bearer {hf_token}"
                if attempt_existing > 0:
                    headers["Range"] = f"bytes={attempt_existing}-"
                req = urllib.request.Request(url, headers=headers)
                try:
                    resp = urllib.request.urlopen(req, timeout=60.0)
                    ctype = (resp.headers.get("Content-Type") or "").lower()
                    if "text/html" in ctype:
                        resp.close()
                        raise RuntimeError(f"Mirror returned HTML instead of binary ({url})")
                    return resp, attempt_existing
                except urllib.error.HTTPError as exc:
                    last_err = exc
                    if exc.code == 416 and attempt_existing > 0:
                        continue
                    # On 429 Too Many Requests or other HTTP errors, immediately try next mirror
                    break
                except Exception as exc:
                    last_err = exc
                    break
        if last_err is not None:
            raise last_err
        raise RuntimeError("No download mirrors available")

    def _run(self, entry: dict[str, Any]) -> None:
        try:
            files = entry["files"]
            for idx, f in enumerate(files, start=1):
                if self._cancel.is_set():
                    with self._lock:
                        self._state["status"] = "cancelled"
                    return
                dest = self.models_dir / f["filename"]
                part = self.models_dir / f"{f['filename']}.part"
                if dest.exists() and dest.stat().st_size > 1024 * 1024:
                    continue
                existing = part.stat().st_size if part.exists() else 0
                urls = list(f.get("urls") or ([f["url"]] if f.get("url") else []))
                resp, existing = self._open_with_failover(urls, existing)
                with resp:
                    status_code = getattr(resp, "status", 200)
                    if status_code == 200 and existing > 0:
                        existing = 0
                    content_len = int(resp.headers.get("Content-Length") or 0)
                    total_bytes = existing + content_len if content_len > 0 else 0
                    mode = "ab" if existing > 0 and status_code == 206 else "wb"
                    downloaded = existing
                    t0 = time.time()
                    bytes_since = 0
                    with open(part, mode) as out:
                        while not self._cancel.is_set():
                            chunk = resp.read(256 * 1024)
                            if not chunk:
                                break
                            out.write(chunk)
                            downloaded += len(chunk)
                            bytes_since += len(chunk)
                            now = time.time()
                            dt = max(0.05, now - t0)
                            if dt >= 0.3:
                                speed = (bytes_since / (1024 * 1024)) / dt
                                pct = (downloaded / total_bytes * 100.0) if total_bytes > 0 else 0.0
                                with self._lock:
                                    self._state.update({
                                        "current_file": f["filename"], "file_index": idx, "file_count": len(files),
                                        "downloaded_mb": round(downloaded / (1024 * 1024), 1),
                                        "total_mb": round(total_bytes / (1024 * 1024), 1),
                                        "percent": round(min(99.9, pct), 1), "speed_mb_s": round(speed, 1),
                                    })
                                t0 = now
                                bytes_since = 0
                if self._cancel.is_set():
                    with self._lock:
                        self._state["status"] = "cancelled"
                    return
                part.replace(dest)
            with self._lock:
                self._state.update({"status": "completed", "percent": 100.0, "speed_mb_s": 0.0})
        except Exception as exc:
            with self._lock:
                self._state.update({"status": "error", "error": str(exc)})


class _WinSystemPowerStatus(ctypes.Structure):
    _fields_ = [
        ("ACLineStatus", ctypes.c_ubyte),
        ("BatteryFlag", ctypes.c_ubyte),
        ("BatteryLifePercent", ctypes.c_ubyte),
        ("SystemStatusFlag", ctypes.c_ubyte),
        ("BatteryLifeTime", ctypes.c_ulong),
        ("BatteryFullLifeTime", ctypes.c_ulong),
    ]


def is_on_battery() -> bool:
    if sys.platform == "darwin" and shutil.which("pmset"):
        try:
            res = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True, timeout=2.0)
            return "Battery Power" in res.stdout
        except Exception:
            return False
    if sys.platform == "win32":
        try:
            st = _WinSystemPowerStatus()
            if ctypes.windll.kernel32.GetSystemPowerStatus(ctypes.byref(st)):
                return st.ACLineStatus == 0
        except Exception:
            pass
        return False
    ac = Path("/sys/class/power_supply/ACAD/online")
    if ac.exists():
        try:
            return ac.read_text().strip() != "1"
        except Exception:
            pass
    return False


class LlamaRuntimeInstaller:
    """One-click macOS & Windows llama-server downloader from official ggml-org/llama.cpp releases."""

    API_URL = "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest"

    def __init__(self, bin_dir: Path = DEFAULT_BIN_DIR) -> None:
        self.bin_dir = Path(bin_dir)
        self._lock = threading.Lock()
        self._cancel = threading.Event()
        self._state: dict[str, Any] = {
            "status": "idle", "flavor": "", "release": "", "current_file": "",
            "downloaded_mb": 0.0, "total_mb": 0.0, "percent": 0.0, "error": "",
        }

    def get_status(self) -> dict[str, Any]:
        with self._lock:
            return dict(self._state)

    def cancel(self) -> None:
        self._cancel.set()

    def start(self, flavor: str = "auto") -> tuple[bool, str]:
        if sys.platform not in ("win32", "darwin"):
            return False, "Automatic llama-server installer supports macOS and Windows."
        with self._lock:
            if self._state["status"] == "downloading":
                return False, "Already installing llama-server…"
            self._cancel.clear()
            chosen = (flavor or "auto").strip().lower()
            self._state = {
                "status": "downloading", "flavor": chosen, "release": "",
                "current_file": "Fetching latest llama.cpp release…",
                "downloaded_mb": 0.0, "total_mb": 0.0, "percent": 2.0, "error": "",
            }
        threading.Thread(target=self._run, args=(chosen,), daemon=True).start()
        return True, "Installing llama-server…"

    @staticmethod
    def _pick_assets(assets: list[dict[str, Any]], flavor: str, arch: str, target_os: str = "") -> list[dict[str, Any]]:
        os_key = target_os or ("darwin" if sys.platform == "darwin" else "win32")
        is_arm = "arm" in arch.lower() or "aarch64" in arch.lower()
        archives = [
            a for a in assets
            if str(a.get("name", "")).lower().endswith((".zip", ".tar.gz", ".tgz"))
        ]

        def find_one(*needles: str) -> dict[str, Any] | None:
            for a in archives:
                nm = str(a.get("name", "")).lower()
                if all(n in nm for n in needles) and not nm.startswith("cudart-"):
                    return a
            return None

        if os_key == "darwin":
            if is_arm:
                a = find_one("macos", "arm64") or find_one("osx", "arm64")
            else:
                a = find_one("macos", "x64") or find_one("macos", "x86_64") or find_one("osx", "x64")
            return [a] if a else []

        if is_arm:
            a = find_one("win-vulkan", "arm64") or find_one("win-cpu", "arm64") or find_one("win", "arm64")
            return [a] if a else []

        if flavor == "cuda":
            main = (
                find_one("win-cuda-12.4", "x64")
                or find_one("win-cuda-12", "x64")
                or find_one("win-cuda", "x64")
            )
            if not main:
                return []
            out = [main]
            mname = str(main.get("name", "")).lower()
            mver = re.search(r"cuda-(\d+\.\d+)", mname)
            ver_tag = f"cuda-{mver.group(1)}" if mver else "cuda-12"
            for a in archives:
                nm = str(a.get("name", "")).lower()
                if nm.startswith("cudart-") and ver_tag in nm and "x64" in nm:
                    out.append(a)
                    break
            return out

        if flavor == "cpu":
            a = find_one("win-cpu", "x64") or find_one("win-avx2", "x64")
            return [a] if a else []

        a = find_one("win-vulkan", "x64") or find_one("win-cpu", "x64")
        return [a] if a else []

    def _run(self, flavor: str) -> None:
        import tarfile

        tmp_dir = Path(tempfile.mkdtemp(prefix="localai-llama-"))
        is_mac = sys.platform == "darwin"
        target_bin = "llama-server" if is_mac else "llama-server.exe"
        try:
            hw = get_hardware_info()
            arch = str(hw.get("arch") or platform.machine() or "AMD64")
            if flavor == "auto":
                if is_mac:
                    flavor = "metal" if ("arm" in arch.lower()) else "x64"
                else:
                    flavor = "cpu" if ("arm" in arch.lower() or hw.get("gpu_vendor") == "unknown") else "vulkan"
            req = urllib.request.Request(
                self.API_URL,
                headers={"Accept": "application/vnd.github+json", "User-Agent": "LocalAI/2.5"},
            )
            with urllib.request.urlopen(req, timeout=20.0) as resp:
                rel = json.loads(resp.read().decode("utf-8"))
            tag = str(rel.get("tag_name") or "")
            selected = self._pick_assets(rel.get("assets") or [], flavor, arch, target_os=sys.platform)
            if not selected:
                raise RuntimeError(f"No compatible llama.cpp asset found for {sys.platform}/{flavor}/{arch}.")

            self.bin_dir.mkdir(parents=True, exist_ok=True)
            total_assets = len(selected)
            for idx, asset in enumerate(selected, start=1):
                if self._cancel.is_set():
                    with self._lock:
                        self._state["status"] = "cancelled"
                    return
                name = str(asset["name"])
                url = str(asset["browser_download_url"])
                arc_path = tmp_dir / name
                with self._lock:
                    self._state.update({"release": tag, "current_file": f"Downloading {name} ({idx}/{total_assets})…"})
                dl_req = urllib.request.Request(url, headers={"User-Agent": "LocalAI/2.5"})
                with urllib.request.urlopen(dl_req, timeout=60.0) as r:
                    total_bytes = int(r.headers.get("Content-Length") or asset.get("size") or 0)
                    downloaded = 0
                    with open(arc_path, "wb") as out:
                        while not self._cancel.is_set():
                            chunk = r.read(256 * 1024)
                            if not chunk:
                                break
                            out.write(chunk)
                            downloaded += len(chunk)
                            pct = ((idx - 1) + (downloaded / total_bytes if total_bytes > 0 else 0.5)) / total_assets * 90.0
                            with self._lock:
                                self._state.update({
                                    "downloaded_mb": round(downloaded / (1024 * 1024), 1),
                                    "total_mb": round(total_bytes / (1024 * 1024), 1),
                                    "percent": round(min(92.0, pct), 1),
                                })
                if self._cancel.is_set():
                    with self._lock:
                        self._state["status"] = "cancelled"
                    return
                with self._lock:
                    self._state.update({"current_file": f"Extracting {name}…", "percent": 94.0})
                if name.lower().endswith(".zip"):
                    with zipfile.ZipFile(arc_path, "r") as zf:
                        for member in zf.infolist():
                            if member.is_dir():
                                continue
                            fname = Path(member.filename).name
                            low = fname.lower()
                            keep = (
                                (low == "llama-server" or low.endswith((".dylib", ".metal", ".metallib")))
                                if is_mac
                                else (low == "llama-server.exe" or low.endswith(".dll"))
                            )
                            if keep:
                                dest = self.bin_dir / fname
                                with zf.open(member, "r") as src, open(dest, "wb") as dst:
                                    shutil.copyfileobj(src, dst)
                                if is_mac and low == "llama-server":
                                    os.chmod(dest, 0o755)
                else:
                    with tarfile.open(arc_path, "r:*") as tf:
                        for member in tf.getmembers():
                            if not member.isfile():
                                continue
                            fname = Path(member.name).name
                            low = fname.lower()
                            if low == "llama-server" or low.endswith((".dylib", ".metal", ".metallib")):
                                dest = self.bin_dir / fname
                                src = tf.extractfile(member)
                                if src is not None:
                                    with src, open(dest, "wb") as dst:
                                        shutil.copyfileobj(src, dst)
                                    if low == "llama-server":
                                        os.chmod(dest, 0o755)
            bin_dest = self.bin_dir / target_bin
            if not bin_dest.is_file():
                raise RuntimeError(f"{target_bin} was not found in the downloaded archive.")
            if is_mac:
                os.chmod(bin_dest, 0o755)
                subprocess.run(["xattr", "-dr", "com.apple.quarantine", str(self.bin_dir)], capture_output=True, check=False)
            with self._lock:
                self._state.update({
                    "status": "completed", "current_file": f"Installed {tag} ({flavor})",
                    "percent": 100.0, "error": "",
                })
        except Exception as exc:
            with self._lock:
                self._state.update({"status": "error", "error": str(exc)})
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)


class RuntimeState:
    """Manages local llama-server with Auto-Wake and Idle Auto-Sleep GPU watchdog."""

    def __init__(self, models_dir: Path, settings_store: SettingsStore) -> None:
        self.models_dir = Path(models_dir)
        self.models_dir.mkdir(parents=True, exist_ok=True)
        self.settings_store = settings_store
        self._proc_lock = threading.Lock()
        self.llama_proc: subprocess.Popen[bytes] | None = None
        self.active_gguf: str | None = None
        self.last_model_path: str = str(settings_store.get().get("default_gguf_path", "") or "")
        self.last_cpu_only: bool = False
        self.last_server_error: str | None = None
        self.last_activity_ts = time.time()
        self._active_requests = 0
        self._stop_watchdog = threading.Event()
        threading.Thread(target=self._idle_watchdog_loop, daemon=True).start()

    def touch_activity(self) -> None:
        self.last_activity_ts = time.time()

    def begin_request(self) -> None:
        with self._proc_lock:
            self._active_requests += 1
        self.touch_activity()

    def end_request(self) -> None:
        with self._proc_lock:
            self._active_requests = max(0, self._active_requests - 1)
        self.touch_activity()

    def shutdown(self) -> None:
        self._stop_watchdog.set()
        self.stop_llama_server()

    def _idle_watchdog_loop(self) -> None:
        while not self._stop_watchdog.wait(15.0):
            with self._proc_lock:
                if self._active_requests > 0:
                    continue
            if not self.is_managed_running():
                continue
            cfg = self.settings_store.get()
            timeout_min = int(cfg.get("idle_sleep_batt_min", 15) if is_on_battery() else cfg.get("idle_sleep_ac_min", 0))
            if timeout_min <= 0:
                continue
            if time.time() - self.last_activity_ts >= timeout_min * 60:
                self.stop_llama_server()

    def find_llama_server_bin(self) -> str | None:
        if sys.platform == "win32":
            local_app = Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData" / "Local"))
            candidates = [
                DEFAULT_BIN_DIR / "llama-server.exe",
                APP_DIR / "bin" / "llama-server.exe",
                APP_DIR.parent / "bin" / "llama-server.exe",
                local_app / "Programs" / "llama.cpp" / "llama-server.exe",
                Path.home() / "scoop" / "shims" / "llama-server.exe",
                Path("C:/Program Files/llama.cpp/llama-server.exe"),
                Path("C:/ProgramData/chocolatey/bin/llama-server.exe"),
            ]
            for c in candidates:
                if _is_executable_file(c):
                    return str(c)
            return shutil.which("llama-server.exe") or shutil.which("llama-server")
        candidates = [
            DEFAULT_BIN_DIR / "llama-server",
            Path("/Library/NullMoth/ai/llama-server"),
            Path("/Library/NullMoth/ai/bin/llama-server"),
            Path.home() / "Hackintosh-cuda" / "llama-server",
            Path.home() / "Hackintosh-cuda" / "bin" / "llama-server",
            Path.home() / ".local" / "bin" / "llama-server",
            Path("/opt/homebrew/bin/llama-server"),
            Path("/usr/local/bin/llama-server"),
        ]
        for c in candidates:
            if _is_executable_file(c):
                return str(c)
        return shutil.which("llama-server")

    def find_gguf_models(self) -> list[dict[str, str]]:
        search_dirs = [
            self.models_dir,
            Path.home() / "Models",
            Path.home() / "models",
        ]
        if sys.platform == "darwin":
            search_dirs.extend([
                Path("/Library/NullMoth/ai/models"),
                Path.home() / "Hackintosh-cuda" / "models",
            ])
        found: list[dict[str, str]] = []
        seen: set[str] = set()
        for d in search_dirs:
            if not d.is_dir():
                continue
            for gguf in sorted(d.glob("*.gguf")):
                if "mmproj" in gguf.name.lower():
                    continue
                resolved = str(gguf.resolve())
                if resolved in seen:
                    continue
                seen.add(resolved)
                mmproj = self._find_matching_mmproj(gguf.parent, gguf.name)
                found.append({
                    "name": gguf.name, "path": resolved,
                    "mmproj": str(mmproj.resolve()) if mmproj else "",
                    "size_gb": f"{gguf.stat().st_size / (1024**3):.2f}",
                })
        return found

    @staticmethod
    def _find_matching_mmproj(directory: Path, model_name: str) -> Path | None:
        mmprojs = sorted(directory.glob("*mmproj*.gguf")) + sorted(directory.glob("mmproj*.gguf"))
        if not mmprojs:
            return None
        stem = model_name.lower().split("-q")[0]
        for p in mmprojs:
            if stem and stem in p.name.lower():
                return p
        return mmprojs[0]

    def is_managed_running(self) -> bool:
        with self._proc_lock:
            return self.llama_proc is not None and self.llama_proc.poll() is None

    def ensure_llama_running(self, cpu_only: bool = False) -> bool:
        if _http_ok(f"{DEFAULT_LLAMA_HOST}/v1/models", timeout=0.6) or _http_ok(f"{DEFAULT_LLAMA_HOST}/health", timeout=0.6):
            self.touch_activity()
            return True
        if not self.settings_store.get().get("auto_wake", True):
            return False
        if not self.find_llama_server_bin():
            return False
        preferred = self.last_model_path or str(self.settings_store.get().get("default_gguf_path", "") or "")
        model_to_load = ""
        if preferred and Path(preferred).expanduser().is_file():
            model_to_load = str(Path(preferred).expanduser())
        else:
            ggufs = self.find_gguf_models()
            if not ggufs:
                return False
            model_to_load = ggufs[0]["path"]
        ok, _ = self.start_llama_server(model_to_load, cpu_only=(cpu_only or self.last_cpu_only), wait_sec=25.0)
        return ok

    def start_llama_server(self, model_path: str, cpu_only: bool = False, wait_sec: float = 5.0) -> tuple[bool, str]:
        bin_path = self.find_llama_server_bin()
        if not bin_path:
            hint = (
                "Click 'Install llama-server' in Settings → On-Device Engine, or use Ollama / Cloud."
                if sys.platform == "win32"
                else "Install llama.cpp (e.g. brew install llama.cpp) or use Ollama / Cloud."
            )
            return False, f"llama-server not found. {hint}"
        mpath = Path(model_path).expanduser()
        if not mpath.is_file():
            return False, f"GGUF model not found: {mpath}"

        mmproj = self._find_matching_mmproj(mpath.parent, mpath.name)
        self.stop_llama_server()

        hw = get_hardware_info()
        ctx_size = "16384" if (sys.platform == "darwin" and int(hw.get("ram_gb") or 0) >= 16 and not cpu_only) else "8192"
        cmd = [
            bin_path, "-m", str(mpath),
            "--host", "127.0.0.1", "--port", "8080",
            "-ngl", "0" if cpu_only else "99",
            "-c", ctx_size, "--flash-attn", "on", "--jinja",
        ]
        if mmproj is not None:
            cmd.extend(["--mmproj", str(mmproj)])

        with self._proc_lock:
            self.last_model_path = str(mpath)
            self.last_cpu_only = cpu_only
        self.settings_store.update({"default_gguf_path": str(mpath)})

        DEFAULT_LOGS_DIR.mkdir(parents=True, exist_ok=True)
        log_path = DEFAULT_LOGS_DIR / "llama-server.log"
        log_file = open(log_path, "wb")
        try:
            with self._proc_lock:
                self.last_server_error = None
                proc = subprocess.Popen(
                    cmd, stdout=subprocess.DEVNULL, stderr=log_file, **_subprocess_kwargs(new_group=True)
                )
                self.llama_proc = proc
                self.active_gguf = mpath.name
                self.touch_activity()
        finally:
            # Child process inherits its own fd; close parent handle cleanly
            log_file.close()

        deadline = time.time() + wait_sec
        while time.time() < deadline:
            if proc.poll() is not None:
                err_out = ""
                try:
                    err_out = log_path.read_text(encoding="utf-8", errors="replace").strip()[-400:]
                except Exception:
                    pass
                if "--jinja" in cmd and "jinja" in err_out.lower():
                    cmd = [c for c in cmd if c != "--jinja"]
                    log_file = open(log_path, "wb")
                    try:
                        with self._proc_lock:
                            proc = subprocess.Popen(
                                cmd, stdout=subprocess.DEVNULL, stderr=log_file, **_subprocess_kwargs(new_group=True)
                            )
                            self.llama_proc = proc
                    finally:
                        log_file.close()
                    deadline = time.time() + wait_sec
                    continue
                with self._proc_lock:
                    self.llama_proc = None
                    self.active_gguf = None
                    self.last_server_error = err_out or f"Exited with code {proc.returncode}"
                return False, f"llama-server failed to start: {self.last_server_error}"
            if _http_ok(f"{DEFAULT_LLAMA_HOST}/health", timeout=0.6) or _http_ok(f"{DEFAULT_LLAMA_HOST}/v1/models", timeout=0.6):
                return True, f"Started {mpath.name} on local engine (:8080)"
            time.sleep(0.35)

        return True, f"Starting {mpath.name} (loading model…)"

    def stop_llama_server(self) -> tuple[bool, str]:
        with self._proc_lock:
            proc = self.llama_proc
            self.llama_proc = None
            self.active_gguf = None
        if proc is None:
            return True, "No managed llama-server running"
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=4.0)
            except subprocess.TimeoutExpired:
                proc.kill()
        return True, "Stopped llama-server and freed VRAM"


def _http_ok(url: str, timeout: float = 1.2) -> bool:
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            return 200 <= resp.status < 500
    except Exception:
        return False


def _http_json(url: str, payload: dict[str, Any] | None = None, timeout: float = 3.0) -> dict[str, Any]:
    data = None
    headers = {"Accept": "application/json"}
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _detect_windows_gpus() -> tuple[str, str, str, str]:
    """Read Windows GPU name(s) and 64-bit VRAM from Registry (avoids WMI 4 GB overflow)."""
    gpus: list[tuple[str, int]] = []
    try:
        import winreg

        base_key = r"SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, base_key) as root:
            idx = 0
            while True:
                try:
                    sub_name = winreg.EnumKey(root, idx)
                    idx += 1
                except OSError:
                    break
                if not sub_name.isdigit():
                    continue
                try:
                    with winreg.OpenKey(root, sub_name) as sub:
                        desc, _ = winreg.QueryValueEx(sub, "DriverDesc")
                        name = str(desc).strip()
                        if not name:
                            continue
                        vram_bytes = 0
                        try:
                            qv, _ = winreg.QueryValueEx(sub, "HardwareInformation.qwMemorySize")
                            if isinstance(qv, int) and qv > 0:
                                vram_bytes = qv
                        except OSError:
                            try:
                                mv, mtype = winreg.QueryValueEx(sub, "HardwareInformation.MemorySize")
                                if isinstance(mv, int) and mv > 0:
                                    vram_bytes = mv
                                elif isinstance(mv, bytes) and len(mv) >= 4:
                                    vram_bytes = int.from_bytes(mv[:8], "little", signed=False)
                            except OSError:
                                pass
                        gpus.append((name, vram_bytes))
                except OSError:
                    continue
    except Exception:
        pass

    real_gpus = [g for g in gpus if "microsoft basic" not in g[0].lower()] or gpus
    if not real_gpus:
        return f"Windows ({platform.machine() or 'x64'})", "", "unknown", "cpu"

    # Prefer discrete GPU (highest VRAM or NVIDIA/AMD) first
    real_gpus.sort(key=lambda x: (1 if ("nvidia" in x[0].lower() or "amd" in x[0].lower() or "radeon" in x[0].lower()) else 0, x[1]), reverse=True)
    parts: list[str] = []
    top_vram = ""
    vendor = "unknown"
    for name, vbytes in real_gpus:
        vstr = f"{vbytes / (1024**3):.0f} GB" if vbytes >= 1024**3 else (f"{vbytes // (1024**2)} MB" if vbytes >= 1024**2 else "")
        parts.append(f"{name} ({vstr})" if vstr else name)
        if not top_vram and vstr:
            top_vram = vstr
        low = name.lower()
        if vendor == "unknown":
            if "nvidia" in low or "geforce" in low or "rtx" in low or "quadro" in low:
                vendor = "nvidia"
            elif "amd" in low or "radeon" in low:
                vendor = "amd"
            elif "intel" in low:
                vendor = "intel"
            elif "qualcomm" in low or "adreno" in low:
                vendor = "qualcomm"

    arch = (platform.machine() or "").lower()
    if "arm" in arch or "aarch64" in arch:
        rec = "cpu"
    elif vendor == "nvidia":
        rec = "cuda"
    elif vendor in ("amd", "intel"):
        rec = "vulkan"
    else:
        rec = "cpu"
    return " · ".join(parts), top_vram, vendor, rec


def get_hardware_info() -> dict[str, Any]:
    global _GPU_INFO_STATIC, _BATT_CACHE
    with _GPU_CACHE_LOCK:
        if _GPU_INFO_STATIC is None:
            arch = platform.machine() or ""
            info: dict[str, Any] = {
                "platform": sys.platform,
                "os": "macos" if sys.platform == "darwin" else ("windows" if sys.platform == "win32" else "linux"),
                "arch": arch,
                "gpu_name": "Unknown GPU",
                "gpu_vendor": "unknown",
                "recommended_backend": "cpu",
                "metal": "",
                "vram": "",
                "nullmoth_ai_staged": Path("/Library/NullMoth/ai/ai_install.sh").exists() if sys.platform == "darwin" else False,
            }
            if sys.platform == "win32":
                gpu_name, vram, vendor, rec = _detect_windows_gpus()
                info["gpu_name"] = gpu_name
                info["vram"] = vram
                info["gpu_vendor"] = vendor
                info["recommended_backend"] = rec
                info["metal"] = "CUDA / Vulkan" if vendor == "nvidia" else ("Vulkan" if vendor in ("amd", "intel") else "")
            elif sys.platform != "darwin":
                info["gpu_name"] = f"Linux ({arch or 'x86_64'})"
            else:
                info["gpu_vendor"] = "apple"
                info["recommended_backend"] = "metal"
                info["is_apple_silicon"] = arch.lower() in ("arm64", "aarch64")
                try:
                    mem_res = subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True, timeout=2.0)
                    if mem_res.returncode == 0 and mem_res.stdout.strip().isdigit():
                        info["ram_gb"] = int(round(int(mem_res.stdout.strip()) / (1024**3)))
                except Exception:
                    pass
                try:
                    res = subprocess.run(["system_profiler", "SPDisplaysDataType", "-json"], capture_output=True, text=True, timeout=5.0)
                    if res.returncode == 0:
                        gpus = json.loads(res.stdout).get("SPDisplaysDataType", [])
                        if gpus:
                            names = []
                            for g in gpus:
                                model = g.get("sppci_model") or g.get("_name") or "GPU"
                                vram = g.get("spdisplays_vram") or g.get("spdisplays_vram_shared") or ""
                                metal = g.get("spdisplays_mtlgpufamilysupport") or g.get("spdisplays_metal") or ""
                                names.append(f"{model}{f' ({vram})' if vram else ''}")
                                if "nvidia" in model.lower() or "rtx" in model.lower() or not info["metal"]:
                                    info["metal"] = str(metal)
                                    info["vram"] = str(vram)
                            info["gpu_name"] = " · ".join(names)
                except Exception:
                    pass
            _GPU_INFO_STATIC = info

        now = time.time()
        if now - _BATT_CACHE[0] > 30.0:
            _BATT_CACHE = (now, is_on_battery())
        out = dict(_GPU_INFO_STATIC)
        out["on_battery"] = _BATT_CACHE[1]
        return out


get_macos_gpu_info = get_hardware_info


def get_full_status(
    store: LocalStore,
    runtime: RuntimeState,
    downloader: ModelDownloader,
    pstore: cloud_client.ProviderStore,
    settings_store: SettingsStore,
    runtime_installer: LlamaRuntimeInstaller | None = None,
) -> dict[str, Any]:
    llama_up = _http_ok(f"{DEFAULT_LLAMA_HOST}/v1/models", timeout=0.8) or _http_ok(f"{DEFAULT_LLAMA_HOST}/health", timeout=0.8)
    ollama_up = _http_ok(f"{DEFAULT_OLLAMA_HOST}/api/version", timeout=0.8)

    ollama_models: list[str] = []
    ollama_loaded: list[dict[str, Any]] = []
    if ollama_up:
        try:
            tags = _http_json(f"{DEFAULT_OLLAMA_HOST}/api/tags", timeout=2.0)
            ollama_models = [m["name"] for m in tags.get("models", []) if "name" in m]
        except Exception:
            pass
        try:
            ps = _http_json(f"{DEFAULT_OLLAMA_HOST}/api/ps", timeout=2.0)
            ollama_loaded = ps.get("models", [])
        except Exception:
            pass

    llama_models: list[str] = []
    if llama_up:
        try:
            lm = _http_json(f"{DEFAULT_LLAMA_HOST}/v1/models", timeout=2.0)
            llama_models = [m.get("id", "local-gguf") for m in lm.get("data", [])]
        except Exception:
            pass

    gguf_files = runtime.find_gguf_models()
    all_model_files: set[str] = set()
    model_dirs = [runtime.models_dir, Path.home() / "Models", Path.home() / "models"]
    if sys.platform == "darwin":
        model_dirs.extend([Path("/Library/NullMoth/ai/models"), Path.home() / "Hackintosh-cuda" / "models"])
    for d in model_dirs:
        if d.is_dir():
            for fp in d.glob("*.gguf"):
                try:
                    if fp.stat().st_size > 1024 * 1024:
                        all_model_files.add(fp.name)
                except OSError:
                    pass

    hw = get_hardware_info()
    ram_gb = int(hw.get("ram_gb") or 0)

    def _model_rec(mid: str) -> str:
        if ram_gb <= 0:
            return ""
        if ram_gb <= 8:
            return "Recommended for 8 GB" if mid in ("qwen3.5-2b", "qwen3.5-4b") else "Heavy for 8 GB"
        if ram_gb <= 16:
            return "Recommended for your Mac" if mid in ("qwen3.5-4b", "gemma-4-e4b") else ""
        return "Recommended for your Mac" if mid in ("qwen3.5-9b", "gemma-4-e4b") else ""

    catalog_view = [
        {
            "id": e["id"], "name": e["name"], "size_label": e["size_label"],
            "description": e["description"],
            "recommendation": _model_rec(e["id"]),
            "installed": all(f["filename"] in all_model_files for f in e["files"]),
        }
        for e in MODEL_CATALOG
    ]

    lmstudio_up = _http_ok(f"{DEFAULT_LMSTUDIO_HOST}/v1/models", timeout=0.4)
    mlx_up = _http_ok(f"{DEFAULT_MLX_HOST}/v1/models", timeout=0.4)

    return {
        "hardware": hw,
        "llama_server_running": llama_up,
        "llama_managed": runtime.is_managed_running(),
        "llama_bin": runtime.find_llama_server_bin() or "",
        "llama_models": llama_models,
        "active_gguf": runtime.active_gguf or "",
        "gguf_files": gguf_files,
        "model_catalog": catalog_view,
        "download_status": downloader.get_status(),
        "runtime_install_status": runtime_installer.get_status() if runtime_installer else {"status": "idle"},
        "ollama_running": ollama_up,
        "ollama_models": ollama_models,
        "ollama_loaded": ollama_loaded,
        "lmstudio_running": lmstudio_up,
        "mlx_running": mlx_up,
        "tool_groups": mac_tools.TOOL_GROUPS,
        "native_bridge_active": bool(NATIVE_BRIDGE_URL),
        "docs_stats": store.get_stats(),
        "providers": pstore.list_providers(mask_keys=True),
        "provider_presets": cloud_client.PROVIDER_PRESETS,
        "settings": settings_store.get(),
        "voice": get_voice_status(runtime, pstore, settings_store),
    }


def _find_external_bin(names: tuple[str, ...]) -> str:
    if sys.platform == "win32":
        expanded = tuple(n if n.lower().endswith(".exe") else f"{n}.exe" for n in names) + names
        extra_dirs = [
            DEFAULT_BIN_DIR,
            APP_DIR / "bin",
            Path.home() / "scoop" / "shims",
            Path("C:/ProgramData/chocolatey/bin"),
        ]
    else:
        expanded = names
        extra_dirs = [
            DEFAULT_BIN_DIR,
            Path.home() / ".local" / "bin",
            Path("/opt/homebrew/bin"),
            Path("/usr/local/bin"),
        ]
    for d in extra_dirs:
        for name in expanded:
            cand = d / name
            if _is_executable_file(cand):
                return str(cand)
    for name in expanded:
        found = shutil.which(name)
        if found:
            return found
    return ""


def find_whisper_models(models_dir: Path) -> list[dict[str, str]]:
    search_dirs = [
        models_dir,
        DEFAULT_MODELS_DIR,
        Path.home() / "Models",
        Path.home() / "models",
    ]
    if sys.platform != "win32":
        search_dirs.extend([
            Path.home() / ".local" / "share" / "whisper",
            Path("/opt/homebrew/share/whisper-cpp"),
            Path("/usr/local/share/whisper-cpp"),
        ])
    found: list[dict[str, str]] = []
    seen: set[str] = set()
    for d in search_dirs:
        if not d.is_dir():
            continue
        for f in sorted(d.glob("ggml-*.bin")):
            resolved = str(f.resolve())
            if resolved in seen:
                continue
            seen.add(resolved)
            found.append({
                "name": f.name,
                "path": resolved,
                "size_mb": f"{f.stat().st_size / (1024**2):.0f}",
            })
    return found


def get_voice_status(
    runtime: RuntimeState,
    pstore: cloud_client.ProviderStore,
    settings_store: SettingsStore,
) -> dict[str, Any]:
    cfg = settings_store.get()
    whisper_bin = _find_external_bin(("whisper-cli", "whisper-cpp"))
    whisper_models = find_whisper_models(runtime.models_dir)
    tinyasr_bin = _find_external_bin(("tinyasr-cli", "tinyasr"))
    tinyasr_cmd = str(cfg.get("tinyasr_cmd", "")).strip()
    providers = pstore.list_providers(mask_keys=False)
    cloud_whisper = any(p.get("preset") in ("openai", "groq") and p.get("api_key") for p in providers)
    return {
        "apple_available": sys.platform == "darwin",
        "windows_available": sys.platform == "win32",
        "native_speech_available": sys.platform in ("darwin", "win32"),
        "native_speech_name": "Apple Speech" if sys.platform == "darwin" else ("Windows Speech" if sys.platform == "win32" else ""),
        "whisper_bin": whisper_bin,
        "whisper_models": whisper_models,
        "tinyasr_bin": tinyasr_bin,
        "tinyasr_configured": bool(tinyasr_bin or tinyasr_cmd),
        "cloud_whisper_ready": cloud_whisper,
    }


def transcribe_voice_wav(
    wav_path: str,
    engine: str,
    language: str,
    runtime: RuntimeState,
    pstore: cloud_client.ProviderStore,
    settings_store: SettingsStore,
) -> tuple[bool, str]:
    """Transcribe a recorded 16kHz mono WAV via external user-installed CLI or Cloud Whisper."""
    wav = Path(wav_path).expanduser()
    if not wav.is_file():
        return False, "Recorded audio file not found."

    cfg = settings_store.get()
    chosen = (engine or cfg.get("voice_engine") or "whisper").strip().lower()
    lang = (language or cfg.get("voice_language") or "").strip()

    try:
        if chosen == "whisper":
            wbin = _find_external_bin(("whisper-cli", "whisper-cpp"))
            if not wbin:
                hint = (
                    "Place whisper-cli.exe in %LOCALAPPDATA%\\LocalAI\\bin or PATH."
                    if sys.platform == "win32"
                    else "Install it externally (e.g. brew install whisper-cpp)."
                )
                return False, f"whisper-cli not found. {hint}"
            model_override = str(cfg.get("whisper_model_path", "")).strip()
            models = find_whisper_models(runtime.models_dir)
            model_path = model_override if (model_override and Path(model_override).expanduser().is_file()) else (models[0]["path"] if models else "")
            if not model_path:
                return False, f"No whisper ggml-*.bin model found. Place one in {DEFAULT_MODELS_DIR}."
            cmd = [wbin, "-m", model_path, "-f", str(wav), "--no-timestamps", "-nt"]
            if lang:
                cmd.extend(["-l", lang.split("-")[0].lower()])
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=60.0, check=False, **_subprocess_kwargs())
            text = res.stdout.strip()
            if res.returncode == 0 and text:
                return True, text
            err = (res.stderr or res.stdout or "").strip()[-240:]
            return False, f"whisper-cli failed: {err or 'no speech detected'}"

        if chosen == "tinyasr":
            custom_cmd = str(cfg.get("tinyasr_cmd", "")).strip()
            if custom_cmd:
                parts = shlex.split(custom_cmd, posix=(sys.platform != "win32"))
                if not parts:
                    return False, "Empty tinyasr-cli command."
                short_lang = lang.split("-")[0].lower() if lang else ""
                has_wav = any("{wav}" in p for p in parts)
                cmd = [p.replace("{wav}", str(wav)).replace("{lang}", short_lang) for p in parts]
                if not has_wav:
                    cmd.append(str(wav))
                res = subprocess.run(cmd, capture_output=True, text=True, timeout=60.0, check=False, **_subprocess_kwargs())
            else:
                tbin = _find_external_bin(("tinyasr-cli", "tinyasr"))
                if not tbin:
                    return False, f"tinyasr-cli not found. Place it in {DEFAULT_BIN_DIR} or set its command in Settings."
                cmd = [tbin, str(wav)]
                if lang:
                    lang_cmd = [tbin, "--lang", lang.split("-")[0].lower(), str(wav)]
                    res = subprocess.run(lang_cmd, capture_output=True, text=True, timeout=60.0, check=False, **_subprocess_kwargs())
                    if res.returncode != 0 and not res.stdout.strip():
                        res = subprocess.run(cmd, capture_output=True, text=True, timeout=60.0, check=False, **_subprocess_kwargs())
                else:
                    res = subprocess.run(cmd, capture_output=True, text=True, timeout=60.0, check=False, **_subprocess_kwargs())
            text = res.stdout.strip()
            if res.returncode == 0 and text:
                return True, text
            err = (res.stderr or res.stdout or "").strip()[-240:]
            return False, f"tinyasr-cli failed: {err or 'no speech detected'}"

        if chosen == "cloud":
            provs = pstore.list_providers(mask_keys=False)
            candidates = [p for p in provs if p.get("preset") in ("openai", "groq") and p.get("api_key")]
            candidates.sort(key=lambda p: 0 if p.get("is_default") else 1)
            if not candidates:
                return False, "Add an OpenAI or Groq provider in Settings → Cloud Providers to use Cloud Whisper."
            text = cloud_client.transcribe_audio_cloud(candidates[0], str(wav))
            return (True, text) if text else (False, "No speech detected.")

        return False, f"Unsupported external voice engine: {chosen}"
    except Exception as exc:
        return False, str(exc)
    finally:
        try:
            tmp_root = Path(tempfile.gettempdir()).resolve()
            resolved_wav = wav.resolve()
            if resolved_wav.parent == tmp_root and resolved_wav.name.startswith("localai-voice-"):
                resolved_wav.unlink(missing_ok=True)
        except Exception:
            pass


def _resize_png_with_sips(png_path: str, max_dim: int = 1600) -> None:
    if sys.platform == "darwin" and shutil.which("sips"):
        subprocess.run(["sips", "-Z", str(max_dim), png_path], capture_output=True, timeout=10.0, check=False)


def capture_macos_screen() -> tuple[bool, str]:
    if sys.platform != "darwin":
        return False, "Interactive screencapture is only available on macOS."
    fd, tmp_png = tempfile.mkstemp(suffix=".png", prefix="localai-cap-")
    os.close(fd)
    os.remove(tmp_png)
    try:
        res = subprocess.run(["screencapture", "-i", tmp_png], timeout=120.0, check=False)
        if res.returncode != 0 or not os.path.exists(tmp_png):
            return False, "Capture cancelled"
        _resize_png_with_sips(tmp_png)
        b64 = base64.b64encode(Path(tmp_png).read_bytes()).decode("ascii")
        return True, f"data:image/png;base64,{b64}"
    finally:
        if os.path.exists(tmp_png):
            os.remove(tmp_png)


def capture_macos_clipboard_image() -> tuple[bool, str]:
    if sys.platform != "darwin":
        return False, "Use Cmd/Ctrl+V inside the window on Linux."
    fd, tmp_png = tempfile.mkstemp(suffix=".png", prefix="localai-clip-")
    os.close(fd)
    os.remove(tmp_png)
    script = (
        f'set outFile to POSIX file "{tmp_png}"\n'
        'try\n  set imgData to the clipboard as «class PNGf»\n'
        '  set f to open for access outFile with write permission\n  write imgData to f\n  close access f\n'
        'on error errMsg\n  try\n    close access outFile\n  end try\n  error errMsg\nend try'
    )
    try:
        res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=5.0)
        if res.returncode != 0 or not os.path.exists(tmp_png):
            return False, "No image found on macOS clipboard."
        _resize_png_with_sips(tmp_png)
        b64 = base64.b64encode(Path(tmp_png).read_bytes()).decode("ascii")
        return True, f"data:image/png;base64,{b64}"
    finally:
        if os.path.exists(tmp_png):
            os.remove(tmp_png)


def normalize_image_file_to_data_url(fpath: Path) -> str:
    """Convert any image file (JPEG/HEIC/TIFF/WebP/PNG/BMP) to a resized PNG data URL."""
    ext = fpath.suffix.lower()
    if sys.platform == "win32" and NATIVE_HELPER_BIN and _is_executable_file(NATIVE_HELPER_BIN):
        fd, tmp_png = tempfile.mkstemp(suffix=".png", prefix="localai-img-")
        os.close(fd)
        try:
            res = subprocess.run(
                [NATIVE_HELPER_BIN, "--normalize-image", str(fpath), tmp_png],
                capture_output=True, timeout=20.0, check=False, **_subprocess_kwargs(),
            )
            if res.returncode == 0 and os.path.exists(tmp_png) and os.path.getsize(tmp_png) > 0:
                b64 = base64.b64encode(Path(tmp_png).read_bytes()).decode("ascii")
                return f"data:image/png;base64,{b64}"
        finally:
            if os.path.exists(tmp_png):
                os.remove(tmp_png)
    if sys.platform == "darwin" and shutil.which("sips"):
        fd, tmp_png = tempfile.mkstemp(suffix=".png", prefix="localai-img-")
        os.close(fd)
        try:
            res = subprocess.run(
                ["sips", "-s", "format", "png", "-Z", "1600", str(fpath), "--out", tmp_png],
                capture_output=True, timeout=15.0, check=False,
            )
            if res.returncode == 0 and os.path.exists(tmp_png) and os.path.getsize(tmp_png) > 0:
                b64 = base64.b64encode(Path(tmp_png).read_bytes()).decode("ascii")
                return f"data:image/png;base64,{b64}"
        finally:
            if os.path.exists(tmp_png):
                os.remove(tmp_png)
    mime_map = {
        ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png",
        ".webp": "image/webp", ".gif": "image/gif", ".heic": "image/heic", ".tiff": "image/tiff", ".bmp": "image/bmp",
    }
    mime = mime_map.get(ext, "image/png")
    b64 = base64.b64encode(fpath.read_bytes()).decode("ascii")
    return f"data:{mime};base64,{b64}"


def render_pdf_page_to_data_url(pdf_bytes: bytes, page: int = 1) -> tuple[bool, str, int]:
    tmp_dir = tempfile.mkdtemp(prefix="localai-pdf-")
    try:
        pdf_path = Path(tmp_dir) / "doc.pdf"
        pdf_path.write_bytes(pdf_bytes)
        out_prefix = str(Path(tmp_dir) / "page")
        out_png = Path(f"{out_prefix}.png")

        # Prefer native OS helper (macOS PDFKit or Windows WinRT Windows.Data.Pdf)
        if NATIVE_HELPER_BIN and _is_executable_file(NATIVE_HELPER_BIN):
            try:
                res = subprocess.run(
                    [NATIVE_HELPER_BIN, "--render-pdf", str(pdf_path), str(max(1, page)), str(out_png)],
                    capture_output=True, text=True, timeout=30.0, check=False, **_subprocess_kwargs(),
                )
                if res.returncode == 0 and out_png.exists():
                    pages = 1
                    try:
                        pages = max(1, int(res.stdout.strip().splitlines()[0]))
                    except Exception:
                        pass
                    b64 = base64.b64encode(out_png.read_bytes()).decode("ascii")
                    return True, f"data:image/png;base64,{b64}", pages
            except Exception:
                pass

        pages = 1
        if shutil.which("pdfinfo"):
            info = subprocess.run(["pdfinfo", str(pdf_path)], capture_output=True, text=True, timeout=5.0, **_subprocess_kwargs())
            for line in info.stdout.splitlines():
                if line.startswith("Pages:"):
                    pages = max(1, int(line.split(":", 1)[1].strip()))
        page = max(1, min(pages, page))
        if shutil.which("pdftoppm"):
            subprocess.run(
                ["pdftoppm", "-png", "-r", "180", "-f", str(page), "-l", str(page), "-singlefile", str(pdf_path), out_prefix],
                capture_output=True, timeout=30.0, check=False, **_subprocess_kwargs(),
            )
        elif sys.platform == "darwin" and shutil.which("sips"):
            subprocess.run(["sips", "-s", "format", "png", str(pdf_path), "--out", str(out_png)], capture_output=True, timeout=20.0, check=False)
        if not out_png.exists():
            return False, "PDF rendering requires native OS PDF support or pdftoppm.", pages
        _resize_png_with_sips(str(out_png))
        b64 = base64.b64encode(out_png.read_bytes()).decode("ascii")
        return True, f"data:image/png;base64,{b64}", pages
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def _ollama_keep_alive(settings_store: SettingsStore | None = None) -> Any:
    if settings_store is None:
        return -1
    cfg = settings_store.get()
    timeout_min = int(cfg.get("idle_sleep_batt_min", 15) if is_on_battery() else cfg.get("idle_sleep_ac_min", 0))
    if timeout_min <= 0:
        return -1
    return f"{timeout_min}m"


def _resolve_ollama_model(settings_store: SettingsStore | None = None) -> str:
    if settings_store is not None:
        pref = str(settings_store.get().get("default_ollama_model", "")).strip()
        if pref:
            return pref
    try:
        tags = _http_json(f"{DEFAULT_OLLAMA_HOST}/api/tags", timeout=1.5)
        models = [m["name"] for m in tags.get("models", []) if "name" in m]
        if models:
            return models[0]
    except Exception:
        pass
    return "qwen3.5:4b"


def run_sync_completion(
    prompt: str,
    runtime: RuntimeState,
    pstore: cloud_client.ProviderStore,
    image_data_url: str = "",
    provider_id: str = "",
    settings_store: SettingsStore | None = None,
) -> tuple[bool, str]:
    """Run a single synchronous completion (used by macOS NSServices and headless OCR)."""
    cloud_p = pstore.get_provider(provider_id) if provider_id else None
    msgs = [
        {"role": "system", "content": "Be direct, accurate, and follow instructions precisely."},
        {"role": "user", "content": prompt},
    ]
    try:
        if cloud_p:
            out = [
                str(v)
                for k, v in cloud_client.chat_stream_cloud(cloud_p, msgs, image_data_url=image_data_url)
                if k == "content"
            ]
            return True, "".join(out).strip()

        runtime.begin_request()
        try:
            if runtime.ensure_llama_running():
                user_val: Any = (
                    [{"type": "text", "text": prompt}, {"type": "image_url", "image_url": {"url": image_data_url}}]
                    if image_data_url
                    else prompt
                )
                payload = {
                    "messages": [msgs[0], {"role": "user", "content": user_val}],
                    "stream": False,
                    "temperature": 0.15,
                    "chat_template_kwargs": {"enable_thinking": False},
                }
                data = _http_json(f"{DEFAULT_LLAMA_HOST}/v1/chat/completions", payload=payload, timeout=120.0)
                txt = ((data.get("choices") or [{}])[0].get("message") or {}).get("content", "")
                return True, str(txt).strip()

            if _http_ok(f"{DEFAULT_OLLAMA_HOST}/api/version", timeout=0.8):
                umsg: dict[str, Any] = {"role": "user", "content": prompt}
                if image_data_url:
                    umsg["images"] = [image_data_url.split(",", 1)[-1]]
                payload = {
                    "model": _resolve_ollama_model(settings_store),
                    "messages": [msgs[0], umsg],
                    "stream": False,
                    "think": False,
                    "keep_alive": _ollama_keep_alive(settings_store),
                }
                data = _http_json(f"{DEFAULT_OLLAMA_HOST}/api/chat", payload=payload, timeout=120.0)
                return True, str((data.get("message") or {}).get("content", "")).strip()
        finally:
            runtime.end_request()

        # Fall back to configured default cloud provider if no local engine is available
        default_cloud = pstore.get_default_provider()
        if default_cloud:
            out = [
                str(v)
                for k, v in cloud_client.chat_stream_cloud(default_cloud, msgs, image_data_url=image_data_url)
                if k == "content"
            ]
            return True, "".join(out).strip()

        return False, "No local AI server or cloud API configured."
    except Exception as exc:
        return False, str(exc)


class _ClientDisconnected(Exception):
    pass


def make_handler(
    store: LocalStore,
    runtime: RuntimeState,
    downloader: ModelDownloader,
    pstore: cloud_client.ProviderStore,
    settings_store: SettingsStore,
    runtime_installer: LlamaRuntimeInstaller | None = None,
    auth_token: str = "",
    listen_port: int = DEFAULT_PORT,
):
    allowed_hosts = {f"127.0.0.1:{listen_port}", f"localhost:{listen_port}", "127.0.0.1", "localhost"}
    allowed_origins = {f"http://127.0.0.1:{listen_port}", f"http://localhost:{listen_port}"}

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            pass

        def _is_authorized(self, parsed: urllib.parse.ParseResult, is_api: bool) -> bool:
            host = (self.headers.get("Host") or "").strip().lower()
            if host and host not in allowed_hosts:
                return False
            origin = (self.headers.get("Origin") or "").strip().lower()
            if origin and origin not in allowed_origins:
                return False
            if is_api and auth_token:
                hdr_tok = (self.headers.get("X-LocalAI-Token") or "").strip()
                if hdr_tok == auth_token:
                    return True
                qs = urllib.parse.parse_qs(parsed.query)
                if qs.get("token", [""])[0] == auth_token:
                    return True
                return False
            return True

        def _send_json(self, obj: Any, status: int = HTTPStatus.OK) -> None:
            body = json.dumps(obj).encode("utf-8")
            try:
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass

        def _read_json(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 0 or length > MAX_JSON_BODY_BYTES:
                raise ValueError("Request body too large")
            raw = self.rfile.read(length) if length > 0 else b"{}"
            data = json.loads(raw.decode("utf-8"))
            return data if isinstance(data, dict) else {}

        def _sse_event(self, event: str, payload: Any, cancel_event: threading.Event | None = None) -> None:
            msg = f"event: {event}\ndata: {json.dumps(payload)}\n\n".encode("utf-8")
            try:
                self.wfile.write(msg)
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError) as exc:
                if cancel_event is not None:
                    cancel_event.set()
                raise _ClientDisconnected() from exc

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path
            if path == "/api/health":
                self._send_json({"ok": True, "pid": os.getpid()})
                return

            is_api = path.startswith("/api/")
            if not self._is_authorized(parsed, is_api=is_api):
                self._send_json({"error": "Forbidden"}, status=HTTPStatus.FORBIDDEN)
                return

            if path in ("/", "/index.html"):
                html = (APP_DIR / "ui.html").read_bytes()
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(html)))
                self.end_headers()
                self.wfile.write(html)
                return

            if path == "/hud":
                html = (APP_DIR / "hud.html").read_bytes()
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(html)))
                self.end_headers()
                self.wfile.write(html)
                return

            if path == "/api/status":
                self._send_json(get_full_status(store, runtime, downloader, pstore, settings_store, runtime_installer))
                return

            if path == "/api/runtime/install-llama/status":
                self._send_json(runtime_installer.get_status() if runtime_installer else {"status": "idle"})
                return

            if path == "/api/settings":
                self._send_json(settings_store.get())
                return

            if path == "/api/providers":
                self._send_json({"providers": pstore.list_providers(mask_keys=True), "presets": cloud_client.PROVIDER_PRESETS})
                return

            if path == "/api/models/download/status":
                self._send_json(downloader.get_status())
                return

            if path == "/api/docs/search":
                qs = urllib.parse.parse_qs(parsed.query)
                q = qs.get("q", [""])[0]
                store.refresh_if_stale()
                hits = store.search(q, limit=5) if q.strip() else []
                self._send_json({"hits": hits})
                return

            if path == "/api/conversations":
                qs = urllib.parse.parse_qs(parsed.query)
                q = qs.get("q", [""])[0]
                self._send_json({"conversations": store.list_conversations(query=q)})
                return

            if path.startswith("/api/conversations/"):
                rest = path[len("/api/conversations/"):]
                if rest.endswith("/export"):
                    cid = rest[:-len("/export")].strip("/")
                    md = store.export_markdown(cid)
                    if md is None:
                        self._send_json({"error": "Not found"}, status=HTTPStatus.NOT_FOUND)
                        return
                    raw = md.encode("utf-8")
                    self.send_response(HTTPStatus.OK)
                    self.send_header("Content-Type", "text/markdown; charset=utf-8")
                    self.send_header("Content-Disposition", f'attachment; filename="chat-{cid}.md"')
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)
                    return
                conv = store.get_conversation(rest.strip("/"))
                self._send_json(conv if conv else {"error": "Not found"}, status=HTTPStatus.OK if conv else HTTPStatus.NOT_FOUND)
                return

            self._send_json({"error": "Not found"}, status=HTTPStatus.NOT_FOUND)

        def do_DELETE(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            if not self._is_authorized(parsed, is_api=True):
                self._send_json({"error": "Forbidden"}, status=HTTPStatus.FORBIDDEN)
                return
            if parsed.path.startswith("/api/conversations/"):
                cid = parsed.path[len("/api/conversations/"):].strip("/")
                self._send_json({"ok": store.delete_conversation(cid)})
                return
            if parsed.path.startswith("/api/providers/"):
                pid = parsed.path[len("/api/providers/"):].strip("/")
                self._send_json({"ok": pstore.delete_provider(pid)})
                return
            self._send_json({"error": "Not found"}, status=HTTPStatus.NOT_FOUND)

        def do_PATCH(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            if not self._is_authorized(parsed, is_api=True):
                self._send_json({"error": "Forbidden"}, status=HTTPStatus.FORBIDDEN)
                return
            if parsed.path.startswith("/api/conversations/"):
                cid = parsed.path[len("/api/conversations/"):].strip("/")
                body = self._read_json()
                ok = True
                if "title" in body:
                    ok = store.rename_conversation(cid, str(body.get("title", ""))) and ok
                if "pinned" in body:
                    ok = store.pin_conversation(cid, bool(body.get("pinned", False))) and ok
                self._send_json({"ok": ok})
                return
            self._send_json({"error": "Not found"}, status=HTTPStatus.NOT_FOUND)

        def do_POST(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path
            if not self._is_authorized(parsed, is_api=True):
                self._send_json({"error": "Forbidden"}, status=HTTPStatus.FORBIDDEN)
                return

            if path == "/api/settings":
                self._send_json(settings_store.update(self._read_json()))
                return

            if path == "/api/voice/transcribe":
                b = self._read_json()
                ok, result = transcribe_voice_wav(
                    wav_path=str(b.get("wav_path", "")),
                    engine=str(b.get("engine", "")),
                    language=str(b.get("language", "")),
                    runtime=runtime,
                    pstore=pstore,
                    settings_store=settings_store,
                )
                self._send_json({"ok": ok, "text": result if ok else "", "error": "" if ok else result})
                return

            if path == "/api/system/launch-agent":
                body = self._read_json()
                ok, msg = toggle_launch_agent(bool(body.get("enabled", False)))
                active = LAUNCH_AGENT_PATH.exists() if sys.platform == "darwin" else _win_launch_at_login_enabled()
                self._send_json({"ok": ok, "message": msg, "launch_at_login": active})
                return

            if path == "/api/runtime/install-llama":
                if runtime_installer is None:
                    self._send_json({"ok": False, "message": "Runtime installer unavailable"})
                    return
                b = self._read_json()
                ok, msg = runtime_installer.start(str(b.get("flavor", "auto")))
                self._send_json({"ok": ok, "message": msg})
                return

            if path == "/api/runtime/install-llama/cancel":
                if runtime_installer is not None:
                    runtime_installer.cancel()
                self._send_json({"ok": True})
                return

            if path == "/api/providers":
                b = self._read_json()
                saved = pstore.upsert_provider(
                    name=str(b.get("name", "")),
                    preset=str(b.get("preset", "openai")),
                    base_url=str(b.get("base_url", "")),
                    model=str(b.get("model", "")),
                    api_key=str(b.get("api_key", "")),
                    api_type=str(b.get("api_type", "")),
                    provider_id=str(b.get("id", "")),
                    set_default=bool(b.get("set_default", True)),
                )
                self._send_json({"ok": True, "provider": saved})
                return

            if path.startswith("/api/providers/") and path.endswith("/test"):
                pid = path[len("/api/providers/"):-len("/test")].strip("/")
                prov = pstore.get_provider(pid)
                if not prov:
                    self._send_json({"ok": False, "message": "Provider not found"}, status=HTTPStatus.NOT_FOUND)
                    return
                ok, msg = cloud_client.test_provider(prov)
                self._send_json({"ok": ok, "message": msg})
                return

            if path.startswith("/api/providers/") and path.endswith("/default"):
                pid = path[len("/api/providers/"):-len("/default")].strip("/")
                pstore.set_default_provider(pid)
                self._send_json({"ok": True})
                return

            if path == "/api/transform":
                b = self._read_json()
                mode = str(b.get("mode", "rewrite")).lower()
                text = str(b.get("text", "")).strip()
                provider_id = str(b.get("provider_id", ""))
                if not text:
                    self._send_json({"ok": False, "error": "Empty text"}, status=HTTPStatus.BAD_REQUEST)
                    return
                prefix = TRANSFORM_PROMPTS.get(mode, TRANSFORM_PROMPTS["rewrite"])
                ok, result = run_sync_completion(
                    f"{prefix}{text}", runtime, pstore,
                    provider_id=provider_id, settings_store=settings_store,
                )
                self._send_json({"ok": ok, "result": result if ok else "", "error": "" if ok else result})
                return

            if path == "/api/capture/headless-ocr-image":
                b = self._read_json()
                data_url = str(b.get("image_data_url", "")).strip()
                if not data_url:
                    self._send_json({"ok": False, "error": "Missing image data"}, status=HTTPStatus.BAD_REQUEST)
                    return
                ocr_ok, txt = run_sync_completion(
                    "Transcribe all visible text or code accurately. Preserve indentation. Output only the extracted text.",
                    runtime, pstore, image_data_url=data_url, settings_store=settings_store,
                )
                if ocr_ok and txt:
                    copy_to_clipboard(txt)
                self._send_json({"ok": ocr_ok, "text": txt, "error": "" if ocr_ok else txt})
                return

            if path == "/api/capture/headless-ocr":
                ok, data_url = capture_macos_screen()
                if not ok:
                    self._send_json({"ok": False, "error": data_url})
                    return
                notify_macos("Local AI OCR", "Reading captured area…")
                ocr_ok, txt = run_sync_completion(
                    "Transcribe all visible text or code accurately. Preserve indentation. Output only the extracted text.",
                    runtime, pstore, image_data_url=data_url, settings_store=settings_store,
                )
                if ocr_ok and txt:
                    copy_to_clipboard(txt)
                    notify_macos(f"OCR Copied ({len(txt)} chars)", txt)
                else:
                    notify_macos("Local AI OCR Error", txt or "No text detected")
                self._send_json({"ok": ocr_ok, "text": txt})
                return

            if path == "/api/capture/file-ocr":
                b = self._read_json()
                fpath = Path(str(b.get("path", ""))).expanduser()
                if not fpath.is_file():
                    self._send_json({"ok": False, "error": "File not found"}, status=HTTPStatus.BAD_REQUEST)
                    return
                if fpath.suffix.lower() == ".pdf":
                    ok, data_url, _ = render_pdf_page_to_data_url(fpath.read_bytes(), page=1)
                    if not ok:
                        self._send_json({"ok": False, "error": data_url})
                        return
                else:
                    data_url = normalize_image_file_to_data_url(fpath)
                ocr_ok, txt = run_sync_completion(
                    "Transcribe all visible text or code from this file accurately. Output only the extracted content.",
                    runtime, pstore, image_data_url=data_url, settings_store=settings_store,
                )
                if ocr_ok and txt:
                    copy_to_clipboard(txt)
                    if not NATIVE_HELPER_BIN:
                        notify_macos(f"OCR Copied: {fpath.name}", txt)
                self._send_json({"ok": ocr_ok, "text": txt, "name": fpath.name})
                return

            if path == "/api/capture/read-file":
                b = self._read_json()
                fpath = Path(str(b.get("path", ""))).expanduser()
                if not fpath.is_file():
                    self._send_json({"ok": False, "error": "File not found"}, status=HTTPStatus.BAD_REQUEST)
                    return
                content = LocalStore._extract_text(fpath)[:12000]
                self._send_json({"ok": True, "name": fpath.name, "content": content})
                return

            if path == "/api/conversations":
                b = self._read_json()
                self._send_json(store.create_conversation(str(b.get("title", "New Chat")), str(b.get("lang", "General"))))
                return

            if path == "/api/conversations/import":
                b = self._read_json()
                msgs = b.get("messages") or []
                conv = store.import_conversation(str(b.get("title", "")), msgs if isinstance(msgs, list) else [])
                self._send_json({"ok": True, "conversation": conv})
                return

            if path.startswith("/api/conversations/") and path.endswith("/truncate"):
                cid = path[len("/api/conversations/"):-len("/truncate")].strip("/")
                b = self._read_json()
                ok = store.truncate_conversation(cid, int(b.get("keep_count", 0)))
                self._send_json({"ok": ok})
                return

            if path == "/api/attachments/extract":
                b = self._read_json()
                fname = Path(str(b.get("filename", "file.txt"))).name
                data_url = str(b.get("data_url", ""))
                if not data_url:
                    self._send_json({"ok": False, "error": "Missing file data"}, status=HTTPStatus.BAD_REQUEST)
                    return
                raw_bytes = base64.b64decode(data_url.split(",", 1)[-1])
                tmp_dir = Path(tempfile.mkdtemp(prefix="localai-att-"))
                try:
                    fp = tmp_dir / fname
                    fp.write_bytes(raw_bytes)
                    txt = LocalStore._extract_text(fp).strip()
                    if not txt:
                        self._send_json({"ok": False, "error": f"No extractable text found in {fname}."})
                        return
                    clipped = txt[:24000]
                    self._send_json({"ok": True, "filename": fname, "text": clipped, "char_count": len(clipped)})
                finally:
                    shutil.rmtree(tmp_dir, ignore_errors=True)
                return

            if path == "/api/vision-ocr":
                b = self._read_json()
                data_url = str(b.get("image_data_url", "")).strip()
                if not data_url:
                    self._send_json({"ok": False, "error": "Missing image data"}, status=HTTPStatus.BAD_REQUEST)
                    return
                if NATIVE_BRIDGE_URL:
                    try:
                        res = mac_tools._call_native_rpc(NATIVE_BRIDGE_URL, auth_token, "/native/vision-ocr", {"image_data_url": data_url}, timeout=15.0)
                        self._send_json(res)
                        return
                    except Exception as exc:
                        self._send_json({"ok": False, "error": str(exc)})
                        return
                self._send_json({"ok": False, "error": "Apple Vision OCR is available inside the native macOS app."})
                return

            if path == "/api/tools/run":
                b = self._read_json()
                tname = str(b.get("name", "")).strip()
                targs = b.get("arguments") if isinstance(b.get("arguments"), dict) else {}
                res = mac_tools.execute_tool(
                    tname, targs, store=store,
                    native_bridge_url=NATIVE_BRIDGE_URL, auth_token=auth_token,
                )
                self._send_json(res)
                return

            if path == "/api/models/download":
                b = self._read_json()
                ok, msg = downloader.start(str(b.get("model_id", "qwen3.5-4b")))
                self._send_json({"ok": ok, "message": msg})
                return

            if path == "/api/models/download/cancel":
                downloader.cancel()
                self._send_json({"ok": True})
                return

            if path == "/api/capture/screen":
                ok, res = capture_macos_screen()
                self._send_json({"ok": ok, "data_url": res if ok else "", "error": "" if ok else res})
                return

            if path == "/api/capture/clipboard":
                ok, res = capture_macos_clipboard_image()
                self._send_json({"ok": ok, "data_url": res if ok else "", "error": "" if ok else res})
                return

            if path == "/api/capture/pdf-page":
                b = self._read_json()
                data_url = str(b.get("data_url", ""))
                page = int(b.get("page", 1))
                if not data_url:
                    self._send_json({"ok": False, "error": "Missing PDF data"}, status=HTTPStatus.BAD_REQUEST)
                    return
                ok, out_url, total_pages = render_pdf_page_to_data_url(base64.b64decode(data_url.split(",", 1)[-1]), page)
                self._send_json({"ok": ok, "data_url": out_url if ok else "", "pages": total_pages, "error": "" if ok else out_url})
                return

            if path == "/api/clipboard/copy":
                b = self._read_json()
                self._send_json({"ok": copy_to_clipboard(str(b.get("text", "")))})
                return

            if path == "/api/docs/pick-folder":
                if sys.platform != "darwin":
                    self._send_json({"ok": False, "error": "Native folder dialog requires macOS."})
                    return
                res = subprocess.run(
                    ["osascript", "-e", 'POSIX path of (choose folder with prompt "Select Docs or Code Folder")'],
                    capture_output=True, text=True, timeout=120.0,
                )
                folder = res.stdout.strip()
                if res.returncode != 0 or not folder:
                    self._send_json({"ok": False, "cancelled": True})
                    return
                counts = store.index_folder(folder)
                self._send_json({"ok": True, "folder": folder, "counts": counts, "stats": store.get_stats()})
                return

            if path == "/api/docs/add-folder":
                b = self._read_json()
                folder = str(b.get("path", "")).strip()
                if not folder or not Path(folder).expanduser().is_dir():
                    self._send_json({"ok": False, "error": "Directory does not exist."}, status=HTTPStatus.BAD_REQUEST)
                    return
                counts = store.index_folder(folder)
                self._send_json({"ok": True, "counts": counts, "stats": store.get_stats()})
                return

            if path == "/api/docs/remove-folder":
                b = self._read_json()
                folder = str(b.get("path", "")).strip()
                if folder:
                    store.remove_folder(folder)
                self._send_json({"ok": True, "stats": store.get_stats()})
                return

            if path == "/api/docs/reindex":
                counts = store.index_all()
                self._send_json({"ok": True, "counts": counts, "stats": store.get_stats()})
                return

            if path == "/api/server/start":
                b = self._read_json()
                model_path = str(b.get("model_path", "")).strip()
                cpu_only = bool(b.get("cpu_only", False))
                if not model_path:
                    ggufs = runtime.find_gguf_models()
                    if not ggufs:
                        self._send_json({"ok": False, "message": "No GGUF models found. Download Qwen 3.5 4B first."})
                        return
                    model_path = ggufs[0]["path"]
                ok, msg = runtime.start_llama_server(model_path, cpu_only=cpu_only)
                self._send_json({"ok": ok, "message": msg})
                return

            if path == "/api/server/stop":
                ok, msg = runtime.stop_llama_server()
                self._send_json({"ok": ok, "message": msg})
                return

            if path == "/api/ollama/unload":
                try:
                    ps = _http_json(f"{DEFAULT_OLLAMA_HOST}/api/ps", timeout=2.0)
                    for m in ps.get("models", []):
                        name = m.get("name") or m.get("model")
                        if name:
                            _http_json(f"{DEFAULT_OLLAMA_HOST}/api/generate", payload={"model": name, "keep_alive": 0}, timeout=8.0)
                    self._send_json({"ok": True})
                except Exception as exc:
                    self._send_json({"ok": False, "error": str(exc)})
                return

            if path == "/api/chat":
                self._handle_chat_sse(self._read_json())
                return

            self._send_json({"error": "Not found"}, status=HTTPStatus.NOT_FOUND)

        def _handle_chat_sse(self, body: dict[str, Any]) -> None:
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

            prompt = str(body.get("prompt", "")).strip()
            history = body.get("history") or []
            image_data_url = body.get("image_data_url") or ""
            attachments = body.get("attachments") or []
            lang = str(body.get("lang", "General"))
            use_docs = bool(body.get("use_docs", False))
            cfg = settings_store.get()
            use_tools = bool(body.get("use_tools", cfg.get("mac_tools_enabled", True)))
            think = bool(body.get("think", False))
            backend = str(body.get("backend", "auto"))
            provider_id = str(body.get("provider_id", "")).strip()
            model = str(body.get("model", "qwen3.5:4b"))
            cpu_only = bool(body.get("cpu_only", False))
            save_chat = bool(body.get("save_chat", False))
            conv_id = str(body.get("conv_id", "")).strip()

            if not prompt and image_data_url:
                prompt = "Describe and transcribe this image."
            if not prompt and attachments:
                prompt = "Summarize and analyze the attached file(s)."
            if not prompt:
                self._sse_event("error", {"error": "Empty prompt"})
                self._sse_event("done", {})
                return

            if save_chat:
                if not conv_id:
                    conv_id = store.create_conversation(title="New Chat", lang=lang)["id"]
                self._sse_event("meta", {"conv_id": conv_id})
                store.add_message(conv_id, "user", prompt, lang=lang)

            hits: list[dict[str, Any]] = []
            sources_payload: list[dict[str, Any]] = []
            if use_docs:
                store.refresh_if_stale()
                hits = store.search(prompt, limit=4)
                if hits:
                    sources_payload = [
                        {"file_path": h["file_path"], "start_line": h["start_line"], "end_line": h["end_line"]}
                        for h in hits
                    ]
                    self._sse_event("sources", sources_payload)

            user_parts: list[str] = []
            if attachments and isinstance(attachments, list):
                for att in attachments[:5]:
                    if isinstance(att, dict) and att.get("text"):
                        aname = str(att.get("name") or "file")
                        user_parts.append(f"[Attached file: {aname}]\n{str(att['text'])[:16000]}")
            if hits:
                ctx = "\n\n---\n\n".join(
                    f"[{h['file_path']}:{h['start_line']}-{h['end_line']}]\n{h['content']}" for h in hits
                )
                user_parts.append(
                    "Relevant excerpts from the user's local docs (cite path:lines when used):\n\n" + ctx
                )
            user_parts.append(prompt if not user_parts else f"User question:\n{prompt}")
            user_content = "\n\n---\n\n".join(user_parts)

            has_files = store.get_stats().get("file_count", 0) > 0
            active_tools = (
                mac_tools.get_active_tool_schemas(
                    enabled_groups=cfg.get("enabled_tools"),
                    has_native_bridge=bool(NATIVE_BRIDGE_URL),
                    has_indexed_files=has_files,
                )
                if use_tools
                else []
            )

            sys_prompt = UNIVERSAL_SYSTEM_PROMPT
            if active_tools:
                sys_prompt = f"{sys_prompt}\n\n{mac_tools.build_tool_system_prompt(active_tools, include_xml_guide=False)}"

            messages: list[dict[str, Any]] = [{"role": "system", "content": sys_prompt}]
            for h in history[-8:]:
                if h.get("role") in ("user", "assistant") and h.get("content"):
                    messages.append({"role": h["role"], "content": h["content"]})
            messages.append({"role": "user", "content": user_content})

            acc_content: list[str] = []
            acc_thinking: list[str] = []
            stats_out: dict[str, Any] = {}
            cancel_event = threading.Event()
            max_tool_steps = 6

            try:
                cloud_p = pstore.get_provider(provider_id) if provider_id else None
                if cloud_p:
                    stats_out = self._run_agent_loop(
                        mode="cloud",
                        messages=messages,
                        image_data_url=image_data_url,
                        active_tools=active_tools,
                        think=think,
                        cpu_only=cpu_only,
                        model=model,
                        cloud_provider=cloud_p,
                        acc_content=acc_content,
                        acc_thinking=acc_thinking,
                        cancel_event=cancel_event,
                        max_steps=max_tool_steps,
                    )
                else:
                    runtime.begin_request()
                    try:
                        chosen = backend
                        if chosen == "auto":
                            if runtime.ensure_llama_running(cpu_only=cpu_only):
                                chosen = "llama-server"
                            elif _http_ok(f"{DEFAULT_OLLAMA_HOST}/api/version", timeout=0.6):
                                chosen = "ollama"
                            elif _http_ok(f"{DEFAULT_LMSTUDIO_HOST}/v1/models", timeout=0.5):
                                chosen = "lmstudio"
                            elif _http_ok(f"{DEFAULT_MLX_HOST}/v1/models", timeout=0.5):
                                chosen = "mlx"
                            else:
                                raise RuntimeError(
                                    "No on-device engine is running. "
                                    "Install llama-server & download a model in Settings, or choose a Cloud provider."
                                )
                        elif chosen == "llama-server":
                            runtime.ensure_llama_running(cpu_only=cpu_only)

                        stats_out = self._run_agent_loop(
                            mode=chosen,
                            messages=messages,
                            image_data_url=image_data_url,
                            active_tools=active_tools,
                            think=think,
                            cpu_only=cpu_only,
                            model=model,
                            cloud_provider=None,
                            acc_content=acc_content,
                            acc_thinking=acc_thinking,
                            cancel_event=cancel_event,
                            max_steps=max_tool_steps,
                        )
                    finally:
                        runtime.end_request()

                if stats_out:
                    self._sse_event("stats", stats_out, cancel_event)
                if save_chat and conv_id and (acc_content or acc_thinking):
                    store.add_message(
                        conv_id, "assistant", "".join(acc_content).strip(),
                        thinking="".join(acc_thinking).strip(),
                        sources=sources_payload, stats=stats_out, lang=lang,
                    )
            except _ClientDisconnected:
                if save_chat and conv_id and (acc_content or acc_thinking):
                    store.add_message(
                        conv_id, "assistant", "".join(acc_content).strip(),
                        thinking="".join(acc_thinking).strip(),
                        sources=sources_payload, stats=stats_out, lang=lang,
                    )
            except Exception as exc:
                try:
                    self._sse_event("error", {"error": str(exc)}, cancel_event)
                except _ClientDisconnected:
                    pass
            finally:
                try:
                    self._sse_event("done", {}, cancel_event)
                except Exception:
                    pass

        def _run_agent_loop(
            self,
            mode: str,
            messages: list[dict[str, Any]],
            image_data_url: str,
            active_tools: list[dict[str, Any]],
            think: bool,
            cpu_only: bool,
            model: str,
            cloud_provider: dict[str, Any] | None,
            acc_content: list[str],
            acc_thinking: list[str],
            cancel_event: threading.Event,
            max_steps: int = 6,
        ) -> dict[str, Any]:
            """Run 1..N model turns, automatically executing Mac/local tools and feeding results back until done."""
            use_native_tools = bool(active_tools)
            xml_fallback_mode = False
            last_stats: dict[str, Any] = {}
            cur_img = image_data_url

            for step in range(max_steps):
                if cancel_event.is_set():
                    break
                turn_content: list[str] = []
                turn_calls: list[dict[str, Any]] = []
                tools_for_turn = active_tools if (use_native_tools and not xml_fallback_mode) else None

                try:
                    if mode == "cloud" and cloud_provider is not None:
                        for kind, val in cloud_client.chat_stream_cloud(
                            cloud_provider, messages, image_data_url=cur_img,
                            cancel_event=cancel_event, tools=tools_for_turn,
                        ):
                            if cancel_event.is_set():
                                break
                            if kind == "thinking":
                                acc_thinking.append(str(val))
                                self._sse_event("thinking", {"text": str(val)}, cancel_event)
                            elif kind == "content":
                                turn_content.append(str(val))
                                acc_content.append(str(val))
                                self._sse_event("content", {"text": str(val)}, cancel_event)
                            elif kind == "tool_calls":
                                turn_calls = list(val)
                            elif kind == "stats":
                                last_stats = dict(val)
                    elif mode in ("llama-server", "lmstudio", "mlx"):
                        host = (
                            DEFAULT_LMSTUDIO_HOST if mode == "lmstudio"
                            else (DEFAULT_MLX_HOST if mode == "mlx" else DEFAULT_LLAMA_HOST)
                        )
                        label = "LM Studio" if mode == "lmstudio" else ("MLX" if mode == "mlx" else "On-Device")
                        turn_calls, last_stats = self._stream_openai_local_turn(
                            host, label, messages, cur_img, think, tools_for_turn,
                            turn_content, acc_content, acc_thinking, cancel_event,
                        )
                    else:
                        turn_calls, last_stats = self._stream_ollama_turn(
                            model, messages, cur_img, think, cpu_only, tools_for_turn,
                            turn_content, acc_content, acc_thinking, cancel_event,
                        )
                except RuntimeError as exc:
                    err_low = str(exc).lower()
                    # Graceful fallback if a model/endpoint does not accept OpenAI native `tools` JSON
                    if tools_for_turn and not xml_fallback_mode and (
                        "tool" in err_low or "400" in err_low or "jinja" in err_low or "function" in err_low
                    ):
                        xml_fallback_mode = True
                        messages[0]["content"] = (
                            f"{UNIVERSAL_SYSTEM_PROMPT}\n\n"
                            f"{mac_tools.build_tool_system_prompt(active_tools, include_xml_guide=True)}"
                        )
                        continue
                    raise

                # Clear image after first turn so we don't re-upload big PNG on tool follow-up turns
                cur_img = ""

                # Check XML <tool_call> fallback if model emitted tool tags in text
                full_turn_text = "".join(turn_content)
                if not turn_calls and active_tools and "<tool_call>" in full_turn_text.lower():
                    turn_calls = mac_tools.extract_xml_tool_calls(full_turn_text)

                if not turn_calls or step == max_steps - 1:
                    break

                # Record assistant tool-call message
                oa_calls = [
                    {
                        "id": str(tc.get("id") or f"call_{step}_{i}"),
                        "type": "function",
                        "function": {
                            "name": str(tc["name"]),
                            "arguments": json.dumps(tc.get("arguments") or {}),
                        },
                    }
                    for i, tc in enumerate(turn_calls)
                ]
                if xml_fallback_mode:
                    messages.append({"role": "assistant", "content": full_turn_text})
                else:
                    messages.append({
                        "role": "assistant",
                        "content": mac_tools.strip_xml_tool_calls(full_turn_text),
                        "tool_calls": oa_calls,
                    })

                # Execute each requested tool and stream live status pills to the UI
                xml_results: list[str] = []
                for tc, oa in zip(turn_calls, oa_calls):
                    if cancel_event.is_set():
                        break
                    tname = str(tc["name"])
                    targs = tc.get("arguments") if isinstance(tc.get("arguments"), dict) else {}
                    self._sse_event(
                        "tool_start",
                        {"name": tname, "label": mac_tools.friendly_tool_label(tname, targs), "arguments": targs},
                        cancel_event,
                    )
                    res = mac_tools.execute_tool(
                        tname, targs, store=store,
                        native_bridge_url=NATIVE_BRIDGE_URL, auth_token=auth_token,
                    )
                    summary = str(res.get("summary") or (res.get("error") if not res.get("ok") else "Done"))
                    self._sse_event(
                        "tool_result",
                        {"name": tname, "ok": bool(res.get("ok")), "summary": summary},
                        cancel_event,
                    )
                    res_json = json.dumps(res, ensure_ascii=False)[:12000]
                    if xml_fallback_mode:
                        xml_results.append(f"<tool_result name=\"{tname}\">{res_json}</tool_result>")
                    else:
                        messages.append({
                            "role": "tool",
                            "tool_call_id": oa["id"],
                            "content": res_json,
                        })

                if xml_fallback_mode and xml_results:
                    messages.append({
                        "role": "user",
                        "content": "\n".join(xml_results) + "\nNow answer the user's request concisely using these results.",
                    })

            return last_stats

        def _stream_openai_local_turn(
            self, host: str, label: str, messages: list[dict[str, Any]], image_data_url: str,
            think: bool, tools: list[dict[str, Any]] | None,
            turn_content: list[str], acc_content: list[str], acc_thinking: list[str],
            cancel_event: threading.Event,
        ) -> tuple[list[dict[str, Any]], dict[str, Any]]:
            formatted: list[dict[str, Any]] = []
            last_user_idx = -1
            for i, m in enumerate(messages):
                if m.get("role") == "user":
                    last_user_idx = i
            for idx, m in enumerate(messages):
                role = m.get("role", "user")
                if role == "tool":
                    formatted.append({"role": "tool", "tool_call_id": m.get("tool_call_id", "call_0"), "content": m.get("content", "")})
                elif role == "assistant" and m.get("tool_calls"):
                    formatted.append({"role": "assistant", "content": m.get("content") or "", "tool_calls": m["tool_calls"]})
                elif idx == last_user_idx and image_data_url:
                    formatted.append({
                        "role": "user",
                        "content": [{"type": "text", "text": str(m.get("content", ""))}, {"type": "image_url", "image_url": {"url": image_data_url}}],
                    })
                else:
                    formatted.append({"role": role, "content": str(m.get("content", ""))})

            payload: dict[str, Any] = {
                "messages": formatted,
                "stream": True,
                "temperature": 0.2,
                "chat_template_kwargs": {"enable_thinking": think},
            }
            if tools:
                payload["tools"] = tools
                payload["tool_choice"] = "auto"

            req = urllib.request.Request(
                f"{host}/v1/chat/completions",
                data=json.dumps(payload).encode("utf-8"),
                headers={"Content-Type": "application/json", "Accept": "text/event-stream"},
            )
            t0 = time.time()
            chunk_count = 0
            usage_tokens = 0
            oa_tool_calls: dict[int, dict[str, str]] = {}
            try:
                resp_ctx = urllib.request.urlopen(req, timeout=180.0)
            except urllib.error.HTTPError as err:
                err_body = err.read().decode("utf-8", errors="replace")[:400]
                raise RuntimeError(f"{label} HTTP {err.code}: {err_body or err.reason}") from err

            with resp_ctx as resp:
                for raw in resp:
                    if cancel_event.is_set():
                        break
                    line = raw.decode("utf-8", errors="replace").strip()
                    if not line or not line.startswith("data:"):
                        continue
                    data_str = line[5:].strip()
                    if data_str == "[DONE]":
                        break
                    chunk = json.loads(data_str)
                    if isinstance(chunk.get("usage"), dict):
                        usage_tokens = int(chunk["usage"].get("completion_tokens", 0))
                    choices = chunk.get("choices") or []
                    if not choices:
                        continue
                    delta = choices[0].get("delta") or {}
                    reasoning = delta.get("reasoning_content") or delta.get("reasoning")
                    if reasoning:
                        chunk_count += 1
                        acc_thinking.append(reasoning)
                        self._sse_event("thinking", {"text": reasoning}, cancel_event)
                    content = delta.get("content")
                    if content:
                        chunk_count += 1
                        turn_content.append(content)
                        acc_content.append(content)
                        self._sse_event("content", {"text": content}, cancel_event)
                    for tc in (delta.get("tool_calls") or []):
                        idx = int(tc.get("index") or 0)
                        slot = oa_tool_calls.setdefault(idx, {"id": f"call_{idx}", "name": "", "arguments": ""})
                        if tc.get("id"):
                            slot["id"] = str(tc["id"])
                        fn = tc.get("function") or {}
                        if fn.get("name"):
                            slot["name"] += str(fn["name"])
                        if fn.get("arguments"):
                            slot["arguments"] += str(fn["arguments"])

            parsed_calls: list[dict[str, Any]] = []
            for k in sorted(oa_tool_calls):
                slot = oa_tool_calls[k]
                if not slot["name"]:
                    continue
                try:
                    aobj = json.loads(slot["arguments"]) if slot["arguments"] else {}
                except Exception:
                    aobj = {}
                parsed_calls.append({"id": slot["id"], "name": slot["name"], "arguments": aobj if isinstance(aobj, dict) else {}})

            elapsed = max(0.05, time.time() - t0)
            tokens = usage_tokens or chunk_count
            return parsed_calls, {"tokens": tokens, "elapsed_s": round(elapsed, 2), "tps": round(tokens / elapsed, 1), "backend": label}

        def _stream_ollama_turn(
            self, model: str, messages: list[dict[str, Any]], image_data_url: str,
            think: bool, cpu_only: bool, tools: list[dict[str, Any]] | None,
            turn_content: list[str], acc_content: list[str], acc_thinking: list[str],
            cancel_event: threading.Event,
        ) -> tuple[list[dict[str, Any]], dict[str, Any]]:
            formatted: list[dict[str, Any]] = []
            last_user_idx = -1
            for i, m in enumerate(messages):
                if m.get("role") == "user":
                    last_user_idx = i
            for idx, m in enumerate(messages):
                role = m.get("role", "user")
                if role == "tool":
                    formatted.append({"role": "tool", "content": str(m.get("content", ""))})
                elif role == "assistant" and m.get("tool_calls"):
                    ol_tcs = []
                    for tc in m["tool_calls"]:
                        fn = tc.get("function") or {}
                        raw_a = fn.get("arguments", "{}")
                        try:
                            parsed_a = json.loads(raw_a) if isinstance(raw_a, str) else raw_a
                        except Exception:
                            parsed_a = {}
                        ol_tcs.append({"function": {"name": fn.get("name", ""), "arguments": parsed_a}})
                    formatted.append({"role": "assistant", "content": m.get("content") or "", "tool_calls": ol_tcs})
                else:
                    msg_obj: dict[str, Any] = {"role": role, "content": str(m.get("content", ""))}
                    if idx == last_user_idx and image_data_url:
                        msg_obj["images"] = [image_data_url.split(",", 1)[-1]]
                    formatted.append(msg_obj)

            opts: dict[str, Any] = {"num_ctx": 8192}
            if cpu_only:
                opts["num_gpu"] = 0

            def _open(include_think: bool, include_tools: bool):
                payload: dict[str, Any] = {
                    "model": model, "messages": formatted, "stream": True,
                    "keep_alive": _ollama_keep_alive(settings_store), "options": opts,
                }
                if include_think:
                    payload["think"] = think
                if include_tools and tools:
                    payload["tools"] = tools
                req = urllib.request.Request(
                    f"{DEFAULT_OLLAMA_HOST}/api/chat",
                    data=json.dumps(payload).encode("utf-8"),
                    headers={"Content-Type": "application/json", "Accept": "application/x-ndjson"},
                )
                return urllib.request.urlopen(req, timeout=180.0)

            try:
                resp_ctx = _open(include_think=True, include_tools=bool(tools))
            except urllib.error.HTTPError as err:
                body_err = err.read().decode("utf-8", errors="replace")
                if err.code == 400 and "think" in body_err.lower():
                    resp_ctx = _open(include_think=False, include_tools=bool(tools))
                else:
                    raise RuntimeError(f"Ollama HTTP {err.code}: {body_err or err.reason}") from err

            t0 = time.time()
            eval_count = 0
            eval_ns = 0
            parsed_calls: list[dict[str, Any]] = []
            with resp_ctx as resp:
                for raw in resp:
                    if cancel_event.is_set():
                        break
                    line = raw.decode("utf-8", errors="replace").strip()
                    if not line:
                        continue
                    data = json.loads(line)
                    if data.get("error"):
                        raise RuntimeError(str(data["error"]))
                    msg = data.get("message") or {}
                    if msg.get("thinking"):
                        acc_thinking.append(msg["thinking"])
                        self._sse_event("thinking", {"text": msg["thinking"]}, cancel_event)
                    if msg.get("content"):
                        turn_content.append(msg["content"])
                        acc_content.append(msg["content"])
                        self._sse_event("content", {"text": msg["content"]}, cancel_event)
                    if msg.get("tool_calls"):
                        for idx_tc, tc in enumerate(msg["tool_calls"]):
                            fn = tc.get("function") or {}
                            nm = str(fn.get("name") or "")
                            if not nm:
                                continue
                            ar = fn.get("arguments")
                            if isinstance(ar, str):
                                try:
                                    ar = json.loads(ar)
                                except Exception:
                                    ar = {}
                            parsed_calls.append({
                                "id": f"ol_{idx_tc}_{nm}",
                                "name": nm,
                                "arguments": ar if isinstance(ar, dict) else {},
                            })
                    if data.get("done"):
                        eval_count = int(data.get("eval_count") or 0)
                        eval_ns = int(data.get("eval_duration") or 0)
                        break

            elapsed = max(0.05, time.time() - t0)
            tokens = eval_count or max(1, len("".join(acc_content + acc_thinking)) // 4)
            tps = (eval_count / (eval_ns / 1e9)) if (eval_count > 0 and eval_ns > 0) else (tokens / elapsed)
            return parsed_calls, {"tokens": tokens, "elapsed_s": round(elapsed, 2), "tps": round(tps, 1), "backend": "On-Device (CPU)" if cpu_only else "On-Device"}

    return Handler


def main() -> int:
    global NATIVE_HELPER_BIN
    parser = argparse.ArgumentParser(description="Local AI backend (macOS & Windows)")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--db", type=str, default=str(DEFAULT_DB_PATH))
    parser.add_argument("--models-dir", type=str, default=str(DEFAULT_MODELS_DIR))
    parser.add_argument("--providers", type=str, default=str(cloud_client.DEFAULT_PROVIDERS_PATH))
    parser.add_argument("--settings", type=str, default=str(DEFAULT_SETTINGS_PATH))
    parser.add_argument("--token", type=str, default=os.environ.get("LOCALAI_TOKEN", ""))
    parser.add_argument("--native-helper", type=str, default=os.environ.get("LOCALAI_NATIVE_HELPER", ""))
    parser.add_argument("--watch-stdin", action="store_true", help="Exit cleanly if parent stdin pipe closes")
    args = parser.parse_args()

    if args.native_helper:
        NATIVE_HELPER_BIN = args.native_helper.strip()

    store = LocalStore(Path(args.db))
    settings_store = SettingsStore(Path(args.settings))
    runtime = RuntimeState(Path(args.models_dir), settings_store)
    downloader = ModelDownloader(Path(args.models_dir))
    runtime_installer = LlamaRuntimeInstaller(DEFAULT_BIN_DIR)
    pstore = cloud_client.ProviderStore(Path(args.providers))

    cleaned = threading.Event()

    def _cleanup(*_a: Any) -> None:
        if cleaned.is_set():
            return
        cleaned.set()
        downloader.cancel()
        runtime_installer.cancel()
        runtime.shutdown()
        store.close()

    atexit.register(_cleanup)
    signal.signal(signal.SIGTERM, lambda *_a: sys.exit(0))
    if hasattr(signal, "SIGBREAK"):
        signal.signal(signal.SIGBREAK, lambda *_a: sys.exit(0))

    server = ThreadingHTTPServer(
        ("127.0.0.1", args.port),
        make_handler(
            store, runtime, downloader, pstore, settings_store,
            runtime_installer=runtime_installer,
            auth_token=args.token.strip(), listen_port=args.port,
        ),
    )

    if args.watch_stdin:
        def _watch_parent() -> None:
            try:
                while True:
                    chunk = sys.stdin.buffer.read(64)
                    if not chunk:
                        break
            except Exception:
                pass
            try:
                server.shutdown()
            except Exception:
                pass

        threading.Thread(target=_watch_parent, daemon=True).start()

    print(f"Local AI backend listening on http://127.0.0.1:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        _cleanup()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
