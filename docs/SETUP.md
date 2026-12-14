# Setting OMNIS up

`./setup.sh` does most of this for you. This page explains each step and covers what the script cannot do: the shortcuts, and the permissions macOS asks for.

## 1. Before you start

| Need | How to get it |
|---|---|
| macOS 26, Apple silicon | |
| Xcode 26 | App Store. Open it once so it finishes installing. |
| Python 3.11+ | `brew install python` |
| Claude Code | https://claude.com/claude-code. Run `claude` once and sign in with your Claude plan. |

## 2. Run setup

```bash
./setup.sh
```

It will:

1. Check the list above.
2. Offer to make a **signing identity** called "OMNIS Local Signing". macOS ties permissions to an app's signature, so without this it asks for every permission again after each rebuild. The identity only works on your Mac.
3. Build the app into `macos/build/OMNIS.app`.
4. Ask which add-ons you want. Your choices are kept in `~/Library/Application Support/OMNIS/features.json`.
5. Set up the add-ons that need downloads (voice, the model on this Mac), asking first.
6. Run the checkup.

## 3. Open it

```bash
open macos/build/OMNIS.app
```

- **Control-Space** opens the chat window.
- **Control-Command-U** starts listening at once, if you chose Voice.
- The menu-bar icon opens the dashboard.

## 4. Permissions

macOS asks for each of these the first time OMNIS needs it. You can change any of them later in System Settings, Privacy & Security.

| Asked for | By which add-on |
|---|---|
| Calendars, Reminders | the core |
| Microphone, Speech Recognition | Voice |
| Contacts | Messages, Contacts |
| Photos | Photos |
| Location | Location |
| Automation (Mail, Messages, Notes, Safari, Chrome, Spotify, System Events) | each of those add-ons |

OMNIS never asks for Full Disk Access.

## 5. The three shortcuts

Apple's Weather and Clock apps cannot be asked by another app, but the Shortcuts app can reach them. OMNIS runs a shortcut you make. In the Shortcuts app:

**OMNIS Weather** (for the Weather add-on)
1. New shortcut, named exactly `OMNIS Weather`.
2. Add the action **Get Current Weather**.
3. Run it once yourself and allow location if asked.

**OMNIS Timer** (for Timers and alarms)
1. New shortcut, named exactly `OMNIS Timer`.
2. Add **Start Timer**. Where it asks for the length, choose **Shortcut Input**, and set the unit to minutes.

**OMNIS Alarm** (for Timers and alarms)
1. New shortcut, named exactly `OMNIS Alarm`.
2. Add **Create Alarm**. Where it asks for the time, choose **Shortcut Input**.

Choose **Shortcut Input**, never **Ask Each Time**: OMNIS cannot answer a question a shortcut stops to ask.

## 6. Add-on notes

- **Mail.** Add your account to the Mail app. The first time you ask about email, OMNIS picks the one account that is switched on and reads only its inbox from then on. Type `/mail forget` to make it choose again. The dashboard's mail panel only looks while Mail is open.
- **Files.** On the dashboard, System panel, click **Choose folder**. OMNIS refuses the whole disk, your home folder and system folders.
- **Chrome.** To let OMNIS read a page in Chrome: View, Developer, Allow JavaScript from Apple Events.
- **Spotify.** Playing something by name needs a free Spotify developer app; OMNIS walks you through it when you first ask.
- **Model on this Mac.** `ollama pull gemma4:12b`, and `ollama pull qwen3-embedding:0.6b` for finding memories by meaning (without it, memory matches words only). For that model to search the web, Docker Desktop must be running. Claude searches by itself.
- **Obsidian vault.** On the dashboard, System panel, click **Choose vault** and pick your vault's folder. The first time, OMNIS adds Inbox, Daily, Projects, People, Topics and OMNIS folders, and moves what it remembers into `OMNIS/Memory.md`. Models can add to your notes but never write in the `OMNIS` folder.
- **ChatGPT.** Install OpenAI's Codex tool, run `codex login` and sign in with your ChatGPT account. Then choose ChatGPT in the chat's Model menu, or type `/chatgpt on`. `/chatgpt <model>` picks a model by name.
- **Project mode notifications.** The first time a session finishes or needs you, macOS asks whether OMNIS may show notifications.
- **Connections.** The Connections page has its own instructions. Read [SECURITY.md](../SECURITY.md) first.

## 7. If something is wrong

```bash
macos/build/OMNIS.app/Contents/MacOS/OMNIS --checkup
```

Each line says `ok`, `off` (an add-on you left out) or `MISSING`, with the fix underneath.

## Removing OMNIS

Delete the folder you cloned and `~/Library/Application Support/OMNIS`. In Keychain Access, delete the items named "OMNIS". Remove OMNIS from the lists in System Settings, Privacy & Security.
