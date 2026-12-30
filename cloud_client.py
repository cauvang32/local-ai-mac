"""Zero-dependency 3rd-party Cloud API client (OpenAI, Gemini, Claude, OpenRouter, DeepSeek, Groq, Custom)."""

from __future__ import annotations

import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from typing import Any, Iterator

if sys.platform == "darwin":
    DEFAULT_PROVIDERS_PATH = (
        Path.home() / "Library" / "Application Support" / "LocalAI" / "providers.json"
    )
elif sys.platform == "win32":
    DEFAULT_PROVIDERS_PATH = (
        Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData" / "Local"))
        / "LocalAI"
        / "providers.json"
    )
else:
    DEFAULT_PROVIDERS_PATH = Path.home() / ".config" / "local-ai" / "providers.json"

PROVIDER_PRESETS: dict[str, dict[str, str]] = {
    "openai": {
        "label": "OpenAI",
        "api_type": "openai",
        "base_url": "https://api.openai.com/v1",
        "default_model": "gpt-4.1",
        "audio_model": "whisper-1",
    },
    "gemini": {
        "label": "Google Gemini",
        "api_type": "openai",
        "base_url": "https://generativelanguage.googleapis.com/v1beta/openai",
        "default_model": "gemini-2.5-pro",
        "audio_model": "",
    },
    "anthropic": {
        "label": "Anthropic Claude",
        "api_type": "anthropic",
        "base_url": "https://api.anthropic.com/v1/messages",
        "default_model": "claude-sonnet-4-5",
        "audio_model": "",
    },
    "openrouter": {
        "label": "OpenRouter",
        "api_type": "openai",
        "base_url": "https://openrouter.ai/api/v1",
        "default_model": "anthropic/claude-sonnet-4.5",
        "audio_model": "",
    },
    "deepseek": {
        "label": "DeepSeek",
        "api_type": "openai",
        "base_url": "https://api.deepseek.com/v1",
        "default_model": "deepseek-reasoner",
        "audio_model": "",
    },
    "groq": {
        "label": "Groq",
        "api_type": "openai",
        "base_url": "https://api.groq.com/openai/v1",
        "default_model": "llama-3.3-70b-versatile",
        "audio_model": "whisper-large-v3-turbo",
    },
    "custom": {
        "label": "Custom OpenAI-Compatible",
        "api_type": "openai",
        "base_url": "http://127.0.0.1:8000/v1",
        "default_model": "default",
        "audio_model": "",
    },
}


def mask_key(key: str) -> str:
    if not key:
        return ""
    if len(key) <= 8:
        return "*" * len(key)
    return f"{key[:4]}…{key[-4:]}"


class ProviderStore:
    """Securely stores 3rd-party API provider configs with 0600 permissions."""

    def __init__(self, path: str | os.PathLike[str] = DEFAULT_PROVIDERS_PATH) -> None:
        self.path = Path(path)
        self._lock = threading.Lock()

    def _load_raw(self) -> dict[str, Any]:
        if not self.path.exists():
            return {"default_cloud_id": "", "providers": []}
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                data.setdefault("default_cloud_id", "")
                data.setdefault("providers", [])
                return data
        except Exception:
            pass
        return {"default_cloud_id": "", "providers": []}

    def _save_raw(self, data: dict[str, Any]) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
        try:
            os.chmod(tmp, 0o600)
        except OSError:
            pass
        tmp.replace(self.path)
        try:
            os.chmod(self.path, 0o600)
        except OSError:
            pass

    def list_providers(self, mask_keys: bool = True) -> list[dict[str, Any]]:
        with self._lock:
            data = self._load_raw()
            default_id = data.get("default_cloud_id", "")
            out: list[dict[str, Any]] = []
            for p in data.get("providers", []):
                item = dict(p)
                item["is_default"] = item.get("id") == default_id
                if mask_keys:
                    item["api_key_masked"] = mask_key(item.get("api_key", ""))
                    item["has_key"] = bool(item.get("api_key"))
                    item.pop("api_key", None)
                out.append(item)
            return out

    def get_provider(self, provider_id: str) -> dict[str, Any] | None:
        with self._lock:
            data = self._load_raw()
            for p in data.get("providers", []):
                if p.get("id") == provider_id:
                    return dict(p)
        return None

    def get_default_provider(self) -> dict[str, Any] | None:
        with self._lock:
            data = self._load_raw()
            default_id = data.get("default_cloud_id", "")
            providers = data.get("providers", [])
            for p in providers:
                if p.get("id") == default_id:
                    return dict(p)
            if providers:
                return dict(providers[0])
        return None

    def set_default_provider(self, provider_id: str) -> None:
        with self._lock:
            data = self._load_raw()
            data["default_cloud_id"] = provider_id
            self._save_raw(data)

    def upsert_provider(
        self,
        name: str,
        preset: str,
        base_url: str,
        model: str,
        api_key: str,
        api_type: str = "",
        provider_id: str = "",
        set_default: bool = False,
    ) -> dict[str, Any]:
        preset_info = PROVIDER_PRESETS.get(preset, PROVIDER_PRESETS["custom"])
        resolved_type = api_type or preset_info["api_type"]
        resolved_url = (base_url or preset_info["base_url"]).strip().rstrip("/")
        resolved_model = (model or preset_info["default_model"]).strip()
        resolved_name = (name or f"{preset_info['label']} ({resolved_model})").strip()

        with self._lock:
            data = self._load_raw()
            providers = list(data.get("providers", []))
            existing = next((p for p in providers if provider_id and p.get("id") == provider_id), None)
            if existing is not None:
                existing["name"] = resolved_name
                existing["preset"] = preset
                existing["api_type"] = resolved_type
                existing["base_url"] = resolved_url
                existing["model"] = resolved_model
                if api_key.strip():
                    existing["api_key"] = api_key.strip()
                saved = dict(existing)
            else:
                pid = provider_id or uuid.uuid4().hex[:10]
                saved = {
                    "id": pid,
                    "name": resolved_name,
                    "preset": preset,
                    "api_type": resolved_type,
                    "base_url": resolved_url,
                    "model": resolved_model,
                    "api_key": api_key.strip(),
                }
                providers.append(saved)
            data["providers"] = providers
            if set_default or not data.get("default_cloud_id"):
                data["default_cloud_id"] = saved["id"]
            self._save_raw(data)
            saved_pub = dict(saved)
            saved_pub["api_key_masked"] = mask_key(saved_pub.pop("api_key", ""))
            return saved_pub

    def delete_provider(self, provider_id: str) -> bool:
        with self._lock:
            data = self._load_raw()
            before = len(data.get("providers", []))
            data["providers"] = [p for p in data.get("providers", []) if p.get("id") != provider_id]
            if data.get("default_cloud_id") == provider_id:
                data["default_cloud_id"] = data["providers"][0]["id"] if data["providers"] else ""
            self._save_raw(data)
            return len(data["providers"]) < before


def _parse_data_url(data_url: str) -> tuple[str, str]:
    if data_url.startswith("data:") and "," in data_url:
        header, b64 = data_url.split(",", 1)
        mime = header[5:].split(";", 1)[0] or "image/png"
        return mime, b64
    return "image/png", data_url


def build_openai_payload(
    provider: dict[str, Any],
    messages: list[dict[str, Any]],
    image_data_url: str = "",
    stream: bool = True,
    tools: list[dict[str, Any]] | None = None,
) -> tuple[str, dict[str, str], dict[str, Any]]:
    base = provider["base_url"].rstrip("/")
    url = base if base.endswith("/chat/completions") else f"{base}/chat/completions"
    headers = {
        "Content-Type": "application/json",
        "Accept": "text/event-stream" if stream else "application/json",
        "User-Agent": "LocalAI/2.5",
    }
    api_key = provider.get("api_key", "").strip()
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    if "openrouter.ai" in base:
        headers["HTTP-Referer"] = "https://github.com/cauvang32/local-ai-mac"
        headers["X-Title"] = "Local AI"

    last_user_idx = -1
    for i, m in enumerate(messages):
        if m.get("role") == "user":
            last_user_idx = i

    formatted: list[dict[str, Any]] = []
    for idx, m in enumerate(messages):
        role = m.get("role", "user")
        if role == "tool":
            formatted.append({
                "role": "tool",
                "tool_call_id": str(m.get("tool_call_id") or "call_0"),
                "content": str(m.get("content", "")),
            })
            continue
        if role == "assistant" and m.get("tool_calls"):
            formatted.append({
                "role": "assistant",
                "content": m.get("content") or "",
                "tool_calls": m["tool_calls"],
            })
            continue
        content = m.get("content", "")
        if idx == last_user_idx and image_data_url:
            img_url = (
                image_data_url
                if image_data_url.startswith("data:")
                else f"data:image/png;base64,{image_data_url}"
            )
            formatted.append(
                {
                    "role": "user",
                    "content": [
                        {"type": "text", "text": str(content)},
                        {"type": "image_url", "image_url": {"url": img_url}},
                    ],
                }
            )
        else:
            formatted.append({"role": role, "content": str(content)})

    payload: dict[str, Any] = {
        "model": provider["model"],
        "messages": formatted,
        "stream": stream,
    }
    if tools:
        payload["tools"] = tools
        payload["tool_choice"] = "auto"
    return url, headers, payload


def build_anthropic_payload(
    provider: dict[str, Any],
    messages: list[dict[str, Any]],
    image_data_url: str = "",
    stream: bool = True,
    tools: list[dict[str, Any]] | None = None,
) -> tuple[str, dict[str, str], dict[str, Any]]:
    base = provider["base_url"].rstrip("/")
    url = base if base.endswith("/messages") else f"{base}/messages"
    headers = {
        "Content-Type": "application/json",
        "Accept": "text/event-stream" if stream else "application/json",
        "anthropic-version": "2023-06-01",
        "User-Agent": "LocalAI/2.5",
    }
    api_key = provider.get("api_key", "").strip()
    if api_key:
        headers["x-api-key"] = api_key

    last_user_idx = -1
    for i, m in enumerate(messages):
        if m.get("role") == "user":
            last_user_idx = i

    system_parts: list[str] = []
    anth_msgs: list[dict[str, Any]] = []
    for idx, m in enumerate(messages):
        role = m.get("role", "user")
        if role == "system":
            content = str(m.get("content", ""))
            if content:
                system_parts.append(content)
            continue

        if role == "tool":
            anth_role = "user"
            block_content: Any = [{
                "type": "tool_result",
                "tool_use_id": str(m.get("tool_call_id") or "call_0"),
                "content": str(m.get("content", "")),
            }]
        elif role == "assistant" and m.get("tool_calls"):
            anth_role = "assistant"
            blocks: list[dict[str, Any]] = []
            txt = str(m.get("content") or "").strip()
            if txt:
                blocks.append({"type": "text", "text": txt})
            for tc in m["tool_calls"]:
                fn = tc.get("function") or {}
                raw_args = fn.get("arguments", "{}")
                try:
                    parsed_args = json.loads(raw_args) if isinstance(raw_args, str) else (raw_args or {})
                except Exception:
                    parsed_args = {}
                blocks.append({
                    "type": "tool_use",
                    "id": str(tc.get("id") or "call_0"),
                    "name": str(fn.get("name") or ""),
                    "input": parsed_args if isinstance(parsed_args, dict) else {},
                })
            block_content = blocks
        else:
            anth_role = "assistant" if role == "assistant" else "user"
            content = str(m.get("content", ""))
            if idx == last_user_idx and image_data_url:
                mime, b64 = _parse_data_url(image_data_url)
                block_content = [
                    {
                        "type": "image",
                        "source": {"type": "base64", "media_type": mime, "data": b64},
                    },
                    {"type": "text", "text": content},
                ]
            else:
                block_content = content

        # Merge consecutive same-role messages (Anthropic requires alternating user/assistant)
        if anth_msgs and anth_msgs[-1]["role"] == anth_role:
            prev = anth_msgs[-1]["content"]
            if isinstance(prev, list) or isinstance(block_content, list):
                prev_list = prev if isinstance(prev, list) else [{"type": "text", "text": str(prev)}]
                next_list = block_content if isinstance(block_content, list) else [{"type": "text", "text": str(block_content)}]
                anth_msgs[-1]["content"] = prev_list + next_list
            else:
                anth_msgs[-1]["content"] = f"{prev}\n\n{block_content}"
        else:
            anth_msgs.append({"role": anth_role, "content": block_content})

    payload: dict[str, Any] = {
        "model": provider["model"],
        "max_tokens": 8192,
        "messages": anth_msgs,
        "stream": stream,
    }
    if system_parts:
        payload["system"] = "\n\n".join(system_parts)
    if tools:
        payload["tools"] = [
            {
                "name": t["function"]["name"],
                "description": t["function"].get("description", ""),
                "input_schema": t["function"].get("parameters", {"type": "object", "properties": {}}),
            }
            for t in tools
            if isinstance(t.get("function"), dict)
        ]
    return url, headers, payload


def chat_stream_cloud(
    provider: dict[str, Any],
    messages: list[dict[str, Any]],
    image_data_url: str = "",
    cancel_event: threading.Event | None = None,
    tools: list[dict[str, Any]] | None = None,
) -> Iterator[tuple[str, Any]]:
    """Stream ('thinking', text), ('content', text), ('tool_calls', list), and ('stats', dict) from a 3rd-party API."""
    api_type = provider.get("api_type", "openai")
    if api_type == "anthropic":
        url, headers, payload = build_anthropic_payload(provider, messages, image_data_url, stream=True, tools=tools)
    else:
        url, headers, payload = build_openai_payload(provider, messages, image_data_url, stream=True, tools=tools)

    req = urllib.request.Request(url, data=json.dumps(payload).encode("utf-8"), headers=headers)
    t0 = time.time()
    chunks_n = 0
    usage_tokens = 0
    label = f"☁ {provider.get('name') or provider.get('model')}"

    # Accumulators for native tool calls
    oa_tool_calls: dict[int, dict[str, str]] = {}
    anth_tool_blocks: dict[int, dict[str, str]] = {}

    try:
        resp_ctx = urllib.request.urlopen(req, timeout=180.0)
    except urllib.error.HTTPError as err:
        err_body = err.read().decode("utf-8", errors="replace")[:500]
        raise RuntimeError(f"Cloud API HTTP {err.code}: {err_body or err.reason}") from err

    with resp_ctx as resp:
        for raw_line in resp:
            if cancel_event is not None and cancel_event.is_set():
                break
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line or not line.startswith("data:"):
                continue
            data_str = line[5:].strip()
            if data_str == "[DONE]":
                break
            try:
                data = json.loads(data_str)
            except json.JSONDecodeError:
                continue

            if api_type == "anthropic":
                ev_type = data.get("type", "")
                if ev_type == "content_block_start":
                    cb = data.get("content_block") or {}
                    if cb.get("type") == "tool_use":
                        idx = int(data.get("index") or 0)
                        anth_tool_blocks[idx] = {
                            "id": str(cb.get("id") or f"anth_{idx}"),
                            "name": str(cb.get("name") or ""),
                            "arguments": "",
                        }
                elif ev_type == "content_block_delta":
                    delta = data.get("delta") or {}
                    if delta.get("type") == "thinking_delta" and delta.get("thinking"):
                        chunks_n += 1
                        yield ("thinking", delta["thinking"])
                    elif delta.get("type") == "text_delta" and delta.get("text"):
                        chunks_n += 1
                        yield ("content", delta["text"])
                    elif delta.get("type") == "input_json_delta":
                        idx = int(data.get("index") or 0)
                        if idx in anth_tool_blocks:
                            anth_tool_blocks[idx]["arguments"] += str(delta.get("partial_json") or "")
                elif ev_type == "message_delta":
                    usage = data.get("usage") or {}
                    if usage.get("output_tokens"):
                        usage_tokens = int(usage["output_tokens"])
                elif ev_type == "error":
                    err_obj = data.get("error") or {}
                    raise RuntimeError(err_obj.get("message") or str(err_obj))
            else:
                if data.get("error"):
                    err_obj = data["error"]
                    msg = err_obj.get("message") if isinstance(err_obj, dict) else str(err_obj)
                    raise RuntimeError(str(msg))
                if isinstance(data.get("usage"), dict) and data["usage"].get("completion_tokens"):
                    usage_tokens = int(data["usage"]["completion_tokens"])
                choices = data.get("choices") or []
                if not choices:
                    continue
                delta = choices[0].get("delta") or {}
                reasoning = delta.get("reasoning_content") or delta.get("reasoning")
                if reasoning:
                    chunks_n += 1
                    yield ("thinking", reasoning)
                content = delta.get("content")
                if content:
                    chunks_n += 1
                    yield ("content", content)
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

    final_calls: list[dict[str, Any]] = []
    raw_slots = [anth_tool_blocks[k] for k in sorted(anth_tool_blocks)] if api_type == "anthropic" else [oa_tool_calls[k] for k in sorted(oa_tool_calls)]
    for s in raw_slots:
        if not s.get("name"):
            continue
        try:
            parsed = json.loads(s["arguments"]) if s.get("arguments") else {}
        except Exception:
            parsed = {}
        final_calls.append({
            "id": s["id"],
            "name": s["name"],
            "arguments": parsed if isinstance(parsed, dict) else {},
        })
    if final_calls:
        yield ("tool_calls", final_calls)

    elapsed = max(0.05, time.time() - t0)
    tokens = usage_tokens or chunks_n
    yield (
        "stats",
        {
            "tokens": tokens,
            "elapsed_s": round(elapsed, 2),
            "tps": round(tokens / elapsed, 1),
            "backend": label,
        },
    )


def test_provider(provider: dict[str, Any]) -> tuple[bool, str]:
    """Send a minimal test prompt to verify connectivity & API key."""
    t0 = time.time()
    cancel_ev = threading.Event()
    gen = None
    try:
        out: list[str] = []
        gen = chat_stream_cloud(
            provider,
            messages=[{"role": "user", "content": "Reply with exactly: OK"}],
            cancel_event=cancel_ev,
        )
        for kind, val in gen:
            if kind == "content":
                out.append(str(val))
                if len("".join(out)) >= 12:
                    cancel_ev.set()
                    break
        dt = time.time() - t0
        preview = "".join(out).strip()[:40] or "connected"
        return True, f"Connected in {dt:.1f}s ({preview})"
    except Exception as exc:
        return False, str(exc)
    finally:
        if gen is not None:
            try:
                gen.close()
            except Exception:
                pass


def transcribe_audio_cloud(provider: dict[str, Any], wav_path: str | os.PathLike[str]) -> str:
    """Transcribe a WAV file using an OpenAI/Groq-compatible /audio/transcriptions endpoint."""
    preset = provider.get("preset", "custom")
    audio_model = PROVIDER_PRESETS.get(preset, {}).get("audio_model") or "whisper-1"
    base = provider["base_url"].rstrip("/")
    if base.endswith("/chat/completions"):
        base = base[: -len("/chat/completions")]
    url = f"{base}/audio/transcriptions"

    boundary = f"----LocalAIForm{uuid.uuid4().hex}"
    wav_bytes = Path(wav_path).read_bytes()
    parts = [
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="model"\r\n\r\n{audio_model}\r\n'.encode("utf-8"),
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="file"; filename="audio.wav"\r\n'
        f"Content-Type: audio/wav\r\n\r\n".encode("utf-8"),
        wav_bytes,
        f"\r\n--{boundary}--\r\n".encode("utf-8"),
    ]
    body = b"".join(parts)
    headers = {
        "Content-Type": f"multipart/form-data; boundary={boundary}",
        "Authorization": f"Bearer {provider.get('api_key', '').strip()}",
    }
    req = urllib.request.Request(url, data=body, headers=headers)
    with urllib.request.urlopen(req, timeout=60.0) as resp:
        data = json.loads(resp.read().decode("utf-8"))
        return str(data.get("text", "")).strip()
