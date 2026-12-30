"""Extensible Native macOS & Personal Assistant Tool Registry + Agent Loop Helpers."""

from __future__ import annotations

import datetime
import json
import re
import sys
import urllib.parse
import urllib.request
from typing import Any

TOOL_GROUPS: list[dict[str, str]] = [
    {"id": "weather", "name": "Weather", "description": "Live local weather & 7-day forecast for your location or any city"},
    {"id": "calendar", "name": "Apple Calendar", "description": "Read upcoming schedule and create events in Calendar.app"},
    {"id": "reminders", "name": "Apple Reminders", "description": "List, add, and complete tasks in Reminders.app"},
    {"id": "notes", "name": "Apple Notes", "description": "Search, read, and save notes in Notes.app"},
    {"id": "mail", "name": "Apple Mail", "description": "Search recent inbox messages in Mail.app"},
    {"id": "browser", "name": "Active Browser Tab", "description": "Read the active tab URL/title/content from Safari, Chrome, Arc, Brave, or Edge"},
    {"id": "contacts", "name": "Contacts", "description": "Look up emails, phone numbers, and companies in Contacts.app"},
    {"id": "finder", "name": "Finder Selection", "description": "Inspect currently selected files and folders in Finder"},
    {"id": "files", "name": "My Files", "description": "Search your locally indexed documents, PDFs, and notes"},
    {"id": "system", "name": "Mac System Status", "description": "Check battery level, RAM, disk space, and thermal state"},
]

DEFAULT_ENABLED_GROUPS: dict[str, bool] = {g["id"]: True for g in TOOL_GROUPS}

# Each entry maps tool -> group + OpenAI-compatible function schema
TOOL_DEFINITIONS: list[dict[str, Any]] = [
    {
        "group": "system",
        "mac_only": False,
        "schema": {
            "type": "function",
            "function": {
                "name": "get_current_datetime",
                "description": "Get the exact current local date, day of week, time, and timezone.",
                "parameters": {"type": "object", "properties": {}, "required": []},
            },
        },
    },
    {
        "group": "weather",
        "mac_only": False,
        "schema": {
            "type": "function",
            "function": {
                "name": "get_weather",
                "description": "Get live current weather and multi-day forecast for the user's current location or any specified city.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "location": {"type": "string", "description": "City name (e.g. 'Hanoi', 'Tokyo'). Leave empty for user's current location."},
                        "days": {"type": "integer", "description": "Forecast days (1 to 7, default 3)."},
                    },
                    "required": [],
                },
            },
        },
    },
    {
        "group": "calendar",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "get_calendar_events",
                "description": "Read events from Apple Calendar (including synced iCloud/Google/Exchange calendars).",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "start_date": {"type": "string", "description": "Optional start date YYYY-MM-DD (defaults to today)."},
                        "end_date": {"type": "string", "description": "Optional end date YYYY-MM-DD."},
                        "days_ahead": {"type": "integer", "description": "Number of days ahead from start_date (default 7)."},
                    },
                    "required": [],
                },
            },
        },
    },
    {
        "group": "calendar",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "create_calendar_event",
                "description": "Create a new event in Apple Calendar.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "title": {"type": "string", "description": "Event title."},
                        "start": {"type": "string", "description": "Start datetime in local 'YYYY-MM-DD HH:mm' or ISO-8601 format."},
                        "end": {"type": "string", "description": "Optional end datetime 'YYYY-MM-DD HH:mm'."},
                        "duration_minutes": {"type": "integer", "description": "Duration in minutes if end is omitted (default 60)."},
                        "location": {"type": "string", "description": "Optional event location."},
                        "notes": {"type": "string", "description": "Optional notes."},
                        "calendar": {"type": "string", "description": "Optional Apple Calendar name."},
                    },
                    "required": ["title", "start"],
                },
            },
        },
    },
    {
        "group": "reminders",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "get_reminders",
                "description": "List tasks from Apple Reminders.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "include_completed": {"type": "boolean", "description": "Include completed reminders (default false)."},
                        "list_name": {"type": "string", "description": "Optional Reminder list name filter."},
                    },
                    "required": [],
                },
            },
        },
    },
    {
        "group": "reminders",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "create_reminder",
                "description": "Create a new task in Apple Reminders.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "title": {"type": "string", "description": "Reminder title."},
                        "due": {"type": "string", "description": "Optional due datetime 'YYYY-MM-DD HH:mm' or 'YYYY-MM-DD'."},
                        "list_name": {"type": "string", "description": "Optional Reminder list name."},
                        "notes": {"type": "string", "description": "Optional notes."},
                    },
                    "required": ["title"],
                },
            },
        },
    },
    {
        "group": "reminders",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "complete_reminder",
                "description": "Mark an incomplete Apple Reminder as completed by matching its title.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "title": {"type": "string", "description": "Full or partial title of the reminder to complete."},
                    },
                    "required": ["title"],
                },
            },
        },
    },
    {
        "group": "notes",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "search_notes",
                "description": "Search Apple Notes by keyword or list recent notes (leave query empty to list recent notes).",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "query": {"type": "string", "description": "Search keyword (empty string lists recent notes)."},
                        "limit": {"type": "integer", "description": "Max notes to return (default 12)."},
                    },
                    "required": [],
                },
            },
        },
    },
    {
        "group": "notes",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "read_note",
                "description": "Read the full plain text of a specific Apple Note by its title.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "title": {"type": "string", "description": "Exact or partial title of the Apple Note."},
                    },
                    "required": ["title"],
                },
            },
        },
    },
    {
        "group": "notes",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "create_note",
                "description": "Create and save a new note in Apple Notes.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "title": {"type": "string", "description": "Title of the new note."},
                        "body": {"type": "string", "description": "Plain text body of the note."},
                        "folder": {"type": "string", "description": "Optional Apple Notes folder name."},
                    },
                    "required": ["title", "body"],
                },
            },
        },
    },
    {
        "group": "contacts",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "search_contacts",
                "description": "Search Apple Contacts by name, email, phone, or company.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "query": {"type": "string", "description": "Name, email, or organization to look up."},
                    },
                    "required": ["query"],
                },
            },
        },
    },
    {
        "group": "browser",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "get_active_browser_tab",
                "description": "Get the active tab title, URL, and (in Safari) page text from the user's open web browser.",
                "parameters": {"type": "object", "properties": {}, "required": []},
            },
        },
    },
    {
        "group": "finder",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "get_finder_selection",
                "description": "Get the file and folder paths currently selected in macOS Finder.",
                "parameters": {"type": "object", "properties": {}, "required": []},
            },
        },
    },
    {
        "group": "mail",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "search_mail",
                "description": "Search recent Apple Mail inbox emails by sender, subject, or leave query empty for latest emails.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "query": {"type": "string", "description": "Keyword, sender, or subject filter."},
                        "limit": {"type": "integer", "description": "Max emails to return (default 8)."},
                    },
                    "required": [],
                },
            },
        },
    },
    {
        "group": "files",
        "mac_only": False,
        "schema": {
            "type": "function",
            "function": {
                "name": "search_my_files",
                "description": "Search the user's locally indexed folders, notes, PDFs, and code files in My Files.",
                "parameters": {
                    "type": "object",
                    "properties": {
                        "query": {"type": "string", "description": "Search terms."},
                    },
                    "required": ["query"],
                },
            },
        },
    },
    {
        "group": "system",
        "mac_only": True,
        "schema": {
            "type": "function",
            "function": {
                "name": "get_system_status",
                "description": "Get the Mac's battery percentage, charging status, RAM, free disk space, and thermal state.",
                "parameters": {"type": "object", "properties": {}, "required": []},
            },
        },
    },
]


def get_active_tool_schemas(
    enabled_groups: dict[str, bool] | None = None,
    has_native_bridge: bool = False,
    has_indexed_files: bool = False,
) -> list[dict[str, Any]]:
    groups = dict(DEFAULT_ENABLED_GROUPS)
    if isinstance(enabled_groups, dict):
        for k, v in enabled_groups.items():
            groups[str(k)] = bool(v)

    schemas: list[dict[str, Any]] = []
    for entry in TOOL_DEFINITIONS:
        grp = entry["group"]
        if not groups.get(grp, True):
            continue
        if entry["mac_only"] and not (sys.platform == "darwin" and has_native_bridge):
            continue
        if grp == "files" and not has_indexed_files:
            continue
        schemas.append(entry["schema"])
    return schemas


def build_tool_system_prompt(active_schemas: list[dict[str, Any]], include_xml_guide: bool = False) -> str:
    now = datetime.datetime.now().astimezone()
    now_str = now.strftime("%A, %Y-%m-%d %H:%M %Z")
    lines = [
        f"Current local date and time: {now_str}.",
        "You have live access to the user's local apps and tools. "
        "Whenever the user asks about weather, their schedule/calendar, reminders, Apple Notes, emails, contacts, "
        "browser tabs, Finder selection, system status, or local files—or asks to create an event, reminder, or note—"
        "call the appropriate tool(s) first instead of guessing. You may call multiple tools across steps until you have everything needed, then give a concise, helpful final answer.",
    ]
    if include_xml_guide and active_schemas:
        lines.append(
            "To invoke a tool, output ONLY a block like: "
            '<tool_call>{"name": "tool_name", "arguments": {...}}</tool_call>\nAvailable tools:'
        )
        for s in active_schemas:
            fn = s["function"]
            props = fn.get("parameters", {}).get("properties", {})
            pnames = ", ".join(props.keys())
            lines.append(f"- {fn['name']}({pnames}): {fn['description']}")
    return "\n".join(lines)


def friendly_tool_label(name: str, args: dict[str, Any]) -> str:
    q = str(args.get("query") or args.get("title") or args.get("location") or "").strip()
    labels = {
        "get_current_datetime": "Checking local date & time…",
        "get_weather": f"Checking weather{f' for {q}' if q else ''}…",
        "get_calendar_events": "Checking Apple Calendar…",
        "create_calendar_event": f"Creating Calendar event{f' “{q}”' if q else ''}…",
        "get_reminders": "Checking Apple Reminders…",
        "create_reminder": f"Adding Apple Reminder{f' “{q}”' if q else ''}…",
        "complete_reminder": f"Completing Reminder{f' “{q}”' if q else ''}…",
        "search_notes": f"Searching Apple Notes{f' for “{q}”' if q else ''}…",
        "read_note": f"Reading Apple Note{f' “{q}”' if q else ''}…",
        "create_note": f"Saving note to Apple Notes…",
        "search_contacts": f"Searching Contacts{f' for “{q}”' if q else ''}…",
        "get_active_browser_tab": "Reading active browser tab…",
        "get_finder_selection": "Checking Finder selection…",
        "search_mail": f"Searching Apple Mail{f' for “{q}”' if q else ''}…",
        "search_my_files": f"Searching My Files{f' for “{q}”' if q else ''}…",
        "get_system_status": "Checking Mac system status…",
    }
    return labels.get(name, f"Running {name}…")


_XML_TOOL_RX = re.compile(r"<tool_call>\s*(\{[\s\S]*?\})\s*</tool_call>", re.IGNORECASE)


def extract_xml_tool_calls(text: str) -> list[dict[str, Any]]:
    calls: list[dict[str, Any]] = []
    for idx, m in enumerate(_XML_TOOL_RX.finditer(text or "")):
        try:
            obj = json.loads(m.group(1))
            if isinstance(obj, dict) and isinstance(obj.get("name"), str):
                args = obj.get("arguments")
                if isinstance(args, str):
                    try:
                        args = json.loads(args)
                    except Exception:
                        args = {}
                calls.append({
                    "id": f"xmlcall_{idx}_{obj['name']}",
                    "name": obj["name"],
                    "arguments": args if isinstance(args, dict) else {},
                })
        except Exception:
            continue
    return calls


def strip_xml_tool_calls(text: str) -> str:
    return _XML_TOOL_RX.sub("", text or "").strip()


def _call_native_rpc(bridge_url: str, auth_token: str, path: str, payload: dict[str, Any], timeout: float = 25.0) -> dict[str, Any]:
    url = f"{bridge_url.rstrip('/')}{path}"
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "X-LocalAI-Token": auth_token,
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _fallback_weather(args: dict[str, Any]) -> dict[str, Any]:
    """Cross-platform zero-key live weather via Open-Meteo (used if native macOS bridge is absent)."""
    loc = str(args.get("location") or "").strip()
    days = max(1, min(7, int(args.get("days") or 3)))
    lat = lon = None
    label = loc
    try:
        if loc:
            q = urllib.parse.quote(loc)
            with urllib.request.urlopen(
                urllib.request.Request(
                    f"https://geocoding-api.open-meteo.com/v1/search?name={q}&count=1&language=en&format=json",
                    headers={"User-Agent": "LocalAI/2.5"},
                ),
                timeout=8.0,
            ) as r:
                geo = json.loads(r.read().decode("utf-8"))
            results = geo.get("results") or []
            if not results:
                return {"ok": False, "error": f"City '{loc}' not found."}
            first = results[0]
            lat, lon = first["latitude"], first["longitude"]
            label = f"{first.get('name', loc)}, {first.get('country', '')}".strip(", ")
        else:
            with urllib.request.urlopen(
                urllib.request.Request("https://ipwho.is/", headers={"User-Agent": "LocalAI/2.5"}),
                timeout=6.0,
            ) as r:
                ip = json.loads(r.read().decode("utf-8"))
            lat, lon = ip.get("latitude"), ip.get("longitude")
            label = f"{ip.get('city', 'Current Area')}, {ip.get('country', '')}".strip(", ")

        if lat is None or lon is None:
            return {"ok": False, "error": "Could not determine location. Please pass a city name."}

        w_url = (
            f"https://api.open-meteo.com/v1/forecast?latitude={lat}&longitude={lon}"
            "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m"
            "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"
            f"&timezone=auto&forecast_days={days}"
        )
        with urllib.request.urlopen(urllib.request.Request(w_url, headers={"User-Agent": "LocalAI/2.5"}), timeout=10.0) as r:
            data = json.loads(r.read().decode("utf-8"))
        cur = data.get("current") or {}
        daily = data.get("daily") or {}
        dates = daily.get("time") or []
        tmax = daily.get("temperature_2m_max") or []
        tmin = daily.get("temperature_2m_min") or []
        probs = daily.get("precipitation_probability_max") or []
        forecast = [
            {
                "date": dates[i],
                "high_c": tmax[i],
                "low_c": tmin[i],
                "rain_chance_pct": probs[i] if i < len(probs) else 0,
            }
            for i in range(min(len(dates), len(tmax), len(tmin)))
        ]
        temp = cur.get("temperature_2m")
        return {
            "ok": True,
            "location": label,
            "current": cur,
            "forecast": forecast,
            "summary": f"{label}: {temp}°C",
        }
    except Exception as exc:
        return {"ok": False, "error": f"Weather lookup failed: {exc}"}


def execute_tool(
    name: str,
    arguments: dict[str, Any],
    store: Any,
    native_bridge_url: str = "",
    auth_token: str = "",
) -> dict[str, Any]:
    args = arguments if isinstance(arguments, dict) else {}

    if name == "get_current_datetime":
        now = datetime.datetime.now().astimezone()
        return {
            "ok": True,
            "iso": now.isoformat(),
            "formatted": now.strftime("%A, %B %d, %Y %I:%M %p %Z"),
            "summary": now.strftime("%A, %b %d, %H:%M"),
        }

    if name == "search_my_files":
        q = str(args.get("query") or "").strip()
        if not q:
            return {"ok": False, "error": "query is required."}
        store.refresh_if_stale()
        hits = store.search(q, limit=5)
        return {
            "ok": True,
            "count": len(hits),
            "hits": hits,
            "summary": f"Found {len(hits)} match{'es' if len(hits) != 1 else ''} in My Files",
        }

    if native_bridge_url:
        try:
            return _call_native_rpc(
                native_bridge_url,
                auth_token,
                "/native/tool",
                {"name": name, "arguments": args},
            )
        except Exception as exc:
            if name == "get_weather":
                return _fallback_weather(args)
            return {"ok": False, "error": f"Native macOS tool error: {exc}"}

    if name == "get_weather":
        return _fallback_weather(args)

    return {"ok": False, "error": f"Tool '{name}' requires the native Local AI macOS app."}
