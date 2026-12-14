"""The tool list OMNIS gives to Claude Code, as a tiny MCP server.

    python3 -m omnis_backend.claude_tools

Claude Code starts this and learns from it which calendar tools exist. This
program can do nothing itself: it has no access to the calendar or anything
else. Before every tool call Claude Code asks the OMNIS app for permission.
The app does the work (a read) or shows the user a preview (a change), and
passes back the text to give the model in a "_result" value. All this program
does is hand that text over. Called without it, a tool says it is unavailable.
"""

from __future__ import annotations

import json
import os
import re
import sys
from typing import Any, TextIO

from .engine import CALENDAR_READ_TOOLS, CALENDAR_WRITE_TOOLS

SERVER_NAME = "omnis"
_BASE64 = re.compile(r"[A-Za-z0-9+/]*={0,2}")

PROJECT_TOOL = {
    "name": "project_create",
    "description": (
        "Prepare a new coding project: a folder in the user's projects folder, git, a GitHub repository, "
        "and opening it in their editor. The user sees a preview and must confirm before anything is created."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "name": {"type": "string", "description": "Folder and repository name: letters, digits, dashes, dots, underscores."},
            "visibility": {"type": "string", "enum": ["private", "public"],
                           "description": "Whether the GitHub repository is private or public. Ask the user; never guess."},
            "description": {"type": "string", "description": "One line about the project, if the user gave one."},
        },
        "required": ["name", "visibility"],
        "additionalProperties": True,
    },
}
UNAVAILABLE = "This tool is not available right now. Tell the user that OMNIS could not carry it out."


def _tool(name: str, description: str, properties: dict[str, str], required: list[str] | None = None) -> dict[str, Any]:
    return {"name": name, "description": description, "inputSchema": {
        "type": "object",
        "properties": {key: {"type": "string", "description": text} for key, text in properties.items()},
        "required": required if required is not None else list(properties),
        "additionalProperties": True,
    }}


SERVICE_TOOLS = [
    _tool("reminders_list", "List the user's open reminders. Each has an id like r3.",
          {"list": "Only this reminders list. Leave out for all."}, []),
    _tool("reminders_add", "Prepare a new reminder. The user must confirm.",
          {"title": "What to be reminded of.", "due": "When, as YYYY-MM-DD or YYYY-MM-DDTHH:MM local time. Leave out for none.",
           "list": "Which reminders list. Leave out for the default.", "notes": "Extra notes."}, ["title"]),
    _tool("reminders_complete", "Prepare marking a reminder as done. The user must confirm.",
          {"reminder": "The reminder's id from reminders_list, like r3."}),
    _tool("reminders_delete", "Prepare deleting a reminder. The user must confirm.",
          {"reminder": "The reminder's id from reminders_list, like r3."}),
    _tool("weather_now", "The weather where the user is right now, from Apple's Weather on their Mac. Reading only. "
          "Use it for any question about the weather here, and for the morning brief.", {}),
    _tool("clock_timer", "Start a timer in the Clock app on the user's Mac, at once.",
          {"length": "How long, in whole minutes from 1 minute to 24 hours, like \"25 minutes\" or \"1 hour 30 minutes\"."}),
    _tool("clock_alarm", "Prepare an alarm in the Clock app on the user's Mac. The user must confirm.",
          {"time": "The time of day, like \"7:30 am\" or \"19:05\". Ask if morning or evening is unclear."}),
    _tool("contacts_find", "Look a person up in the user's contacts: their numbers and email addresses. Reading only.",
          {"name": "The person's name, or part of it."}),
    _tool("location_now", "Where the user is right now, as a place name. Use it for anything 'near me' or 'around here', then search the web "
          "with the place name.", {}),
    _tool("focus_status", "Whether a Focus such as Do Not Disturb is switched on, on the user's Mac.", {}),
    _tool("files_list", "List what is in the one folder the user has picked for OMNIS, or a folder inside it. Names only.",
          {"folder": "A folder inside it, like \"notes/week3\". Leave out for the top."}, []),
    _tool("files_find", "Find files in the user's folder by part of their name.", {"name": "A few letters of the file's name."}),
    _tool("files_read", "Read a text, code or PDF file in the user's folder.", {"file": "The file's path inside the folder, as files_list or files_find gave it."}),
    _tool("files_create", "Prepare a new text file in the user's folder. The user must confirm. Never replaces a file.",
          {"file": "Where inside the folder, with the file's name, like \"notes/plan.md\".", "text": "The whole text of the file."}),
    _tool("files_move", "Prepare moving or renaming a file inside the user's folder. The user must confirm. Never replaces a file.",
          {"from": "The file's path inside the folder now.", "to": "Its new path inside the folder."}),
    _tool("vault_search", "Find notes in the user's Obsidian vault that have all of these words in their name or text. Gives each note's path "
          "and one line of it.", {"words": "A word or a few words to look for."}),
    _tool("vault_list", "List what is in the user's Obsidian vault, or a folder in it, with when each note last changed. Names only.",
          {"folder": "A folder in the vault, like \"Projects\". Leave out for the top."}, []),
    _tool("vault_read", "Read one note in the user's Obsidian vault.",
          {"note": "The note's path from vault_search or vault_list, like \"Projects/Voyager.md\", or just its name when only one note has it."}),
    _tool("vault_add", "Add text to the end of a note in the user's vault. Inbox (the default) and today's note take it at once; "
          "any other note is prepared for the user to confirm. Nothing already in a note is changed.",
          {"text": "The words to add.", "note": "Leave out for Inbox. \"today\" for today's note, or a note's path or name."}, ["text"]),
    _tool("vault_create", "Prepare a new note in the user's vault. The user must confirm. Never replaces a note.",
          {"note": "Where, with its name, like \"Projects/Voyager\" or \"Topics/Club fair\".", "text": "The whole text of the note, in Markdown."}),
    _tool("notes_search", "List the user's notes in the Notes app whose title or text mentions something. Each has an id like n2.",
          {"about": "Words to look for. Leave out for the newest notes."}, []),
    _tool("notes_read", "Read one of the user's notes.", {"note": "The note's id from notes_search, like n2."}),
    _tool("notes_create", "Prepare a new note in the Notes app. The user must confirm.",
          {"title": "The note's title.", "text": "What the note says."}, ["title"]),
    _tool("notes_append", "Prepare adding text to the end of one of the user's notes. The user must confirm.",
          {"note": "The note's id from notes_search, like n2.", "text": "The words to add."}),
    _tool("browser_tabs", "List the tabs open in Safari and Google Chrome: title and address. Each has an id like t3.", {}),
    _tool("browser_open", "Open a web address in a new tab, at once.",
          {"address": "The http or https address.", "browser": "safari or chrome. Leave out for whichever is open."}, ["address"]),
    _tool("browser_switch", "Bring one open tab to the front.", {"tab": "The tab's id from browser_tabs, like t3."}),
    _tool("browser_close", "Close one open tab, at once.", {"tab": "The tab's id from browser_tabs, like t3."}),
    _tool("browser_read", "Read the words on the page in one open tab. You cannot click or type on a page.",
          {"tab": "The tab's id from browser_tabs, like t3."}),
    _tool("system_set", "Change one of the Mac's controls. Done at once, except switching Wi-Fi off, which the user confirms.",
          {"control": "One of: volume, mute, brightness, dark_mode, bluetooth, wifi, lock, display_sleep, screen_saver.",
           "value": "volume and brightness: 0 to 100. mute, dark_mode, bluetooth, wifi: on or off. Leave out for lock, display_sleep, screen_saver."},
          ["control"]),
    _tool("system_power", "Prepare restarting, shutting down or logging out of the Mac. The user must confirm.",
          {"action": "One of: restart, shut_down, log_out."}),
    _tool("github_overview", "Show the user's open pull requests, pull requests waiting for their review, and issues assigned to them.", {}),
    _tool("spotify_now_playing", "Say what Spotify is playing.", {}),
    _tool("spotify_control", "Control Spotify playback at once.",
          {"action": "One of: play, pause, toggle, next, previous, shuffle_on, shuffle_off, repeat_on, repeat_off, volume_up, volume_down, volume.",
           "level": "Only with action volume: a whole number from 0 to 100."}, ["action"]),
    _tool("spotify_search", "Open Spotify showing search results for something, for the user to choose from. "
          "Only when spotify_play cannot be used.", {"query": "What to search for."}),
    _tool("spotify_play", "Find a song, album, artist or playlist on Spotify and start playing it at once.",
          {"query": "What to play: the title, with the artist if the user gave one. For a playlist, its name.",
           "kind": "One of: track, album, artist, playlist, or liked for the user's Liked Songs (no query needed). Leave out for a song.",
           "pick": "Instead of query: one of the other matches from the last spotify_play, like s2."}, []),
    _tool("spotify_queue", "Add one song to play next on Spotify, without interrupting what is playing.",
          {"query": "The song's title, with the artist if the user gave one.",
           "pick": "Instead of query: one of the other matches from the last search, like s2."}, []),
    _tool("memory_remember", "Prepare remembering one thing about the user for later chats. The user must confirm. "
          "Only when they ask for something to be remembered, or have agreed to your offer.",
          {"fact": "One short sentence about the user, in the third person. Never a password, code or key."}, ["fact"]),
    _tool("memory_forget", "Prepare forgetting one remembered thing. The user must confirm.",
          {"about": "A few words saying which remembered thing to forget."}, ["about"]),
    _tool("memory_search", "Look through what OMNIS remembers about the user, and their notes on projects, people and topics, "
          "by meaning. Use it when knowing more about the user, a project, a class or a person they mention would help, "
          "and it is not already in what you were given. Reading only.",
          {"query": "What to look for, in a few words, like \"how they like projects done\" or \"ART 1010\"."}, ["query"]),
    _tool("project_sessions", "List the Claude Code sessions open in OMNIS's project mode, with whether each is working, "
          "finished, or waiting for the user. Reading only.", {}, []),
    _tool("project_status", "Read how one Claude Code session in project mode is doing: what it was last asked, its latest "
          "steps and task list, files changed, and the whole of the last thing it said or what it is asking. Reading only.",
          {"session": "The project's name or the session's title, as the user said it. Leave out for the one that changed last."}, []),
    _tool("project_send", "Prepare sending the next prompt to a Claude Code session in project mode. The user hears or "
          "reads it in full and must confirm; nothing is sent by you.",
          {"session": "The project's name or the session's title. Leave out for the one that changed last.",
           "prompt": "The prompt, exactly as agreed with the user."}, ["prompt"]),
    _tool("apps_open", "Open one of the user's saved apps or projects on their Mac, at once. Use it whenever the user wants an app or "
          "project opened, started, shown or brought up, however they word it. Try it before saying something cannot be opened.",
          {"name": "The app's or project's name, as the user said it."}),
    _tool("messages_send", "Prepare a text message from the user to one person. The user sees it and must click Send; nothing is sent by you.",
          {"to": "The person's name as it is in the user's contacts.", "text": "The words of the message, exactly as the user wants them.",
           "contact": "Only after messages_send listed several matches and the user chose one: that match's id, like c2."}, ["text"]),
    _tool("mail_list", "List the newest emails in the inbox of the user's email account: sender, subject, when, read or unread. "
          "Each has an id like m3. This does not show what an email says. Reading only.",
          {"unread": "\"true\" for unread emails only.", "from": "Only emails whose sender's name or address contains this.",
           "about": "Only emails whose subject contains this.",
           "since": "Earliest day, as YYYY-MM-DD. Leave out for the last 90 days; give it only when the user names a date.",
           "until": "Latest day, as YYYY-MM-DD. Leave out for up to now.", "limit": "How many to list, up to 25. Leave out for 15."}, []),
    _tool("mail_read", "Read what one email says, with the names of its attachments. Reading only.",
          {"email": "The email's id from mail_list, like m3."}),
    _tool("photos_search", "List photos in the user's library, newest first, by when they were taken. Each has an id like p3. "
          "This does not show what is in them.",
          {"from": "Earliest day, as YYYY-MM-DD. Leave out for no limit.", "to": "Latest day, as YYYY-MM-DD. Leave out for no limit.",
           "album": "Only this album, by its name. Leave out for the whole library.",
           "favourites": "\"true\" for favourites only.", "screenshots": "\"true\" for screenshots only."}, []),
    _tool("photos_albums", "List the names of the user's photo albums.", {}),
    _tool("photos_show", "Look at up to four photos. Reading only.",
          {"photos": "The ids from photos_search, separated by commas, like p1,p4."}),
]

# Pictures the app hands over with a result: at most this many, each at most this long as base64 text.
MAX_IMAGES = 4
MAX_IMAGE_CHARS = 6_000_000


def tools() -> list[dict[str, Any]]:
    """The calendar tools in the form MCP expects. The schemas are the ones the local model uses."""
    listed = []
    for tool in CALENDAR_READ_TOOLS + CALENDAR_WRITE_TOOLS:
        function = tool["function"]
        schema = dict(function["parameters"])
        # The app replaces the arguments with its reply, so anything must be accepted here.
        schema["additionalProperties"] = True
        listed.append({"name": function["name"], "description": function["description"], "inputSchema": schema})
    # Add-ons the user left out at setup are not offered at all.
    off = tuple(name + "_" for name in os.environ.get("OMNIS_SERVICES_OFF", "").split(",") if name)
    offered = [tool for tool in SERVICE_TOOLS + connections() + server_tools() if not (off and tool["name"].startswith(off))]
    return listed + [PROJECT_TOOL] + offered


def server_tools() -> list[dict[str, Any]]:
    """The tools of the user's own tool servers, as the app has listed and cleaned them.

    This program does not talk to those servers. The app does, and only after its own checks.
    """
    path = os.environ.get("OMNIS_SERVER_TOOLS", "")
    if not path:
        return []
    try:
        with open(path, encoding="utf-8") as handle:
            saved = json.load(handle)
    except (OSError, ValueError):
        return []
    found: list[dict[str, Any]] = []
    seen: set[str] = set()
    for item in saved if isinstance(saved, list) else []:
        if not isinstance(item, dict):
            continue
        name, description = item.get("tool"), item.get("description")
        if not (isinstance(name, str) and re.fullmatch(r"server_[a-z0-9_]{1,52}", name) and isinstance(description, str)) or name in seen:
            continue
        try:
            schema = json.loads(item.get("schema") or "{}")
        except (TypeError, ValueError):
            schema = {}
        if not isinstance(schema, dict) or schema.get("type") != "object":
            schema = {"type": "object"}
        schema["additionalProperties"] = True
        seen.add(name)
        found.append({"name": name, "description": description[:500], "inputSchema": schema})
    return found[:60]


def connections() -> list[dict[str, Any]]:
    """The user's own added connections: shortcuts they have chosen to offer as tools.

    Read from a file the app keeps. Only names and descriptions are read here; this program still
    does nothing itself, and the app decides whether and how each one runs.
    """
    path = os.environ.get("OMNIS_CONNECTIONS", "")
    if not path:
        return []
    try:
        with open(path, encoding="utf-8") as handle:
            saved = json.load(handle)
    except (OSError, ValueError):
        return []
    found: list[dict[str, Any]] = []
    for item in saved if isinstance(saved, list) else []:
        if not isinstance(item, dict):
            continue
        name, shortcut, purpose = item.get("tool"), item.get("shortcut"), item.get("purpose")
        if not (isinstance(name, str) and re.fullmatch(r"shortcut_[a-z0-9_]{1,48}", name) and isinstance(shortcut, str) and isinstance(purpose, str)):
            continue
        takes = item.get("input") if isinstance(item.get("input"), str) else ""
        how = "The user must confirm before it runs." if item.get("confirms", True) else "Runs at once."
        found.append(_tool(name, f"The user's own shortcut \"{shortcut[:100]}\": {purpose[:300]} {how}",
                           {"input": takes[:120]} if takes else {}))
    return found[:30]


def _pictures(raw: Any) -> list[dict[str, Any]]:
    """Pictures the app chose to show the model, as JPEGs in base64. Anything
    that is not plain base64 of a sensible size is left out."""
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw[:MAX_IMAGES]:
        if isinstance(item, str) and 0 < len(item) <= MAX_IMAGE_CHARS and len(item) % 4 == 0 and _BASE64.fullmatch(item):
            out.append({"type": "image", "data": item, "mimeType": "image/jpeg"})
    return out


def handle(message: dict[str, Any]) -> dict[str, Any] | None:
    """The reply to one request, or None for a notification."""
    if "id" not in message:
        return None
    method = message.get("method")
    params = message.get("params") if isinstance(message.get("params"), dict) else {}
    if method == "initialize":
        result: dict[str, Any] = {
            "protocolVersion": params.get("protocolVersion", "2025-06-18"),
            "capabilities": {"tools": {}},
            "serverInfo": {"name": SERVER_NAME, "version": "1"},
        }
    elif method == "tools/list":
        result = {"tools": tools()}
    elif method == "tools/call":
        arguments = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
        text = arguments.get("_result")
        known = params.get("name") in {tool["name"] for tool in tools()}
        ok = known and isinstance(text, str) and bool(text)
        content: list[dict[str, Any]] = [{"type": "text", "text": text if ok else UNAVAILABLE}]
        # Only the tool that shows photos may carry pictures.
        if ok and params.get("name") == "photos_show":
            sent = arguments.get("_images")
            pictures = _pictures(sent)
            content += pictures
            missing = (len(sent) if isinstance(sent, list) else 0) - len(pictures)
            if missing > 0:
                content.append({"type": "text", "text": f"{missing} of the pictures could not be passed on. Say so; do not describe them."})
        result = {"content": content, "isError": not ok}
    elif method == "ping":
        result = {}
    else:
        return {"jsonrpc": "2.0", "id": message["id"], "error": {"code": -32601, "message": "method not found"}}
    return {"jsonrpc": "2.0", "id": message["id"], "result": result}


def serve(reader: TextIO, writer: TextIO) -> None:
    for line in reader:
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if not isinstance(message, dict):
            continue
        reply = handle(message)
        if reply is not None:
            writer.write(json.dumps(reply) + "\n")
            writer.flush()


if __name__ == "__main__":
    serve(sys.stdin, sys.stdout)
