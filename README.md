# OMNIS

A personal assistant for your Mac. It opens your apps and projects, answers questions with Claude or ChatGPT, works with your calendar, reminders, mail and notes, remembers what matters to you, and can talk. It runs on your Mac, on your own accounts.

![The OMNIS dashboard: today's events, a to-do list with priorities, mail summaries, an ask box, apps to launch, and panels showing what the Mac is doing and what leaves it](docs/images/dashboard.png)

*Every picture on this page is drawn from made-up sample data.*

OMNIS is built around one rule: **a model can only ask.** OMNIS on your Mac does the work, and anything that changes or sends something waits for your click.

## What it does

**Always there**
- Chat, in a small window (Control-Space) or a full dashboard
- A panel at the MacBook's notch: rest the pointer there for your next event, reminders due today, what is playing, and a box to ask from. It also shows a voice conversation as it happens, and anything waiting for your click
- Opening apps and projects by name
- Calendar and Reminders: read, add and change, each change after a preview you confirm
- A to-do list with priorities, and a focus timer
- Memory that learns: after a chat it keeps a few things you said about yourself, waits for your OK on anything sensitive, and brings the right ones to each question, found by meaning
- A choice of model: Claude (Auto, Haiku, Sonnet, Opus or Fable, as your plan allows), or ChatGPT on your own ChatGPT plan
- Project mode: Claude Code sessions for your projects in tabs, with a Mac notification when one finishes or needs you

**Add-ons you choose at setup**

| Add-on | What it gives you |
|---|---|
| Voice | Talk to it ("Hey OMNIS") and hear it answer. Speech stays on your Mac. |
| Model on this Mac | Answers with no internet, through Ollama |
| Mail | Reads your inbox through the Mail app; summarises unread email on the dashboard |
| Messages | Sends a text you confirm |
| Contacts, Photos, Notes | Look up a person, find photos, read and add to notes |
| Files | Reads files in one folder you pick |
| Obsidian vault | Keeps what OMNIS remembers as a note you can edit, searches and reads your notes, takes brain dumps into your Inbox, and keeps a running note for each project |
| Safari and Chrome | Lists and opens tabs, reads the page you are on |
| Spotify, GitHub | Plays music; shows what is waiting for you |
| Timers, alarms, weather | Through three shortcuts you make |
| Location | For "near me" questions |
| Mac controls | Volume, brightness, Wi-Fi, lock, and restart after you confirm |
| Connections | Add your own shortcuts and tool servers (MCP) as tools |

### Chat

![The chat view: saved chats on the left, a conversation on the right, with a reminder that was confirmed](docs/images/chat.png)

Chats are saved on your Mac and can be searched, pinned and renamed. Each answer says which model wrote it.

### Memory

What OMNIS remembers is a list you can read and change. With the Obsidian vault add-on it is a note, `OMNIS/Memory.md`, that you edit in Obsidian like any other.

- **It learns.** A few minutes after a chat ends, it reads what you said and keeps up to five facts about you. Sensitive ones wait for you to press Keep, and every change is written down in `OMNIS/Changes.md`.
- **It finds things by meaning.** A small model on your Mac matches your question to what it remembers, so "another project" can bring back how you like projects done.
- **It knows your notes by name.** Mention a note in Projects, People or Topics, by its name or one of its `aliases`, and that note comes with your question. A note marked `private: true` keeps the chat from searching the web without asking.
- **Organise into notes** has Claude group the remembered list into proposed notes. You read them in Obsidian, then apply or discard them. Applying only ever adds to your notes.

### Project mode

Open a project and OMNIS starts Claude Code in it, beside a chat about that project.

- One tab strip holds every session across your projects; **+ New** starts another in any project. Tabs open when you quit come back paused and resume where they left off when clicked.
- When a session finishes or stops to ask you something, its tab changes colour and your Mac shows a notification.
- Ask OMNIS, by voice or in chat, how a session went, talk over what to do next, and have it send the next prompt. It reads the whole prompt back and sends it only when you say "send it" or click.
- With the vault add-on, each finished session adds a dated entry to that project's note.

### ChatGPT

With OpenAI's [Codex](https://github.com/openai/codex) tool installed and signed in with your ChatGPT account, the Model menu can switch a chat to ChatGPT and pick any model Codex offers you. ChatGPT only answers: Codex runs with its tools switched off, and it gets the question, the chat and files you attach, never OMNIS's tools or what it remembers. A chat that holds something personal stays with Claude.

### Connections

![The Connections page: two of the user's own shortcuts added as tools, a form to add another, and the list of what is built in](docs/images/connections.png)

Add one of your own shortcuts, or a tool server, as something Claude can use, without changing OMNIS. Each one asks before it runs unless you say otherwise.

### The notch panel

On a MacBook with a notch, OMNIS draws a small panel around it. It is an overlay drawn by OMNIS, not a change to the notch.

- **Hover** to open it: your next event, reminders due or overdue, the song that is playing, and an ask box.
- **During voice**, it shows what OMNIS is hearing and saying, so you can talk to it without the dashboard open.
- **When something needs you**, such as a new event to confirm, it opens with the same buttons as the chat.
- It appears only on the built-in screen, and stays away over full-screen apps.

![The notch panel during a voice conversation](docs/images/notch-voice.png)

### The model on this Mac

With the "Model on this Mac" add-on, OMNIS can answer with no internet, using a local model through Ollama. The model and its settings were chosen by benchmarking on an Apple silicon MacBook: how much it holds in mind at once, how long it stays loaded, when it may search, and how it is prompted. It takes over by itself when you are offline, and OMNIS says so.

## What you need

- A Mac with Apple silicon, on macOS 26 or newer
- Xcode 26
- Python 3.11 or newer
- [Claude Code](https://claude.com/claude-code), signed in with your own Claude plan. OMNIS answers through it.

Optional, for add-ons: Ollama (the model on this Mac, and finding memories by meaning), Docker Desktop (web search for that model), `uv` (voice), `gh` (GitHub), [Obsidian](https://obsidian.md) (the vault), Codex (ChatGPT).

## Set it up

```bash
git clone https://github.com/abhay-chauhan25/omnis-ai.git
cd omnis-ai
./setup.sh
```

The script checks your Mac, builds the app, asks which add-ons you want, sets those up, and ends with a checkup that says what, if anything, is still missing. Run it again at any time to change your choices. `./setup.sh --core` skips the questions; `./setup.sh --all` takes everything.

Then open the app:

```bash
open macos/build/OMNIS.app
```

[docs/SETUP.md](docs/SETUP.md) has every step in detail, including the shortcuts and the permissions macOS will ask for.

## Your privacy

- OMNIS has no analytics and reports nothing about how you use it.
- Your questions, and what is read to answer them, go to Claude when Claude is answering. In a chat you switch to ChatGPT, the question, the chat and files you attach go to OpenAI. With the model on your Mac, they stay on your Mac.
- The dashboard has a panel, **What leaves this Mac**, listing every way anything can leave and how often it did.
- Secrets are kept in the macOS Keychain.

[docs/PRIVACY.md](docs/PRIVACY.md) has the full list.

## Limits, said plainly

- It is built from source. There is no installer and no automatic updates.
- It is one person's project, shared as it is. It has tests (several hundred), but it has been used on few Macs.
- A few controls (screen brightness, locking, Bluetooth, the energy reading) use parts of macOS that Apple does not document and could change.
- Tools that reach your accounts run with your permissions. Read [SECURITY.md](SECURITY.md) before adding a tool server.

## Checking it

```bash
macos/build/OMNIS.app/Contents/MacOS/OMNIS --checkup     # what is ready and what is missing
cd macos && swift test                                    # the Swift tests
cd backend && python3 -m unittest discover -s tests -t .  # the Python tests
```

## Licence

MIT. See [LICENSE](LICENSE).
