# What OMNIS does with your information

OMNIS has no analytics, no accounts of its own, and no server. It reports nothing about how you use it.

## What leaves your Mac

| Goes to | What | When |
|---|---|---|
| Claude (Anthropic), through Claude Code on your plan | Your question, the chat so far, what you asked OMNIS to remember, files you attach, and whatever is read for the answer (calendar, reminders, email, notes, files in your folder, a web page, where you are) | When Claude is answering |
| Claude | Unread email, to write the dashboard's summaries | Every few minutes while the dashboard and the Mail app are open, if you chose the Mail add-on |
| Search engines | Search words | When an answer needs a search. In a chat that holds something personal you are asked first. |
| Apple | Your position, to name the place | When you ask about somewhere nearby |
| Spotify, GitHub | The name of what to play; a request for what is waiting for you | When you ask |
| A tool server you added | What you allowed it to be sent | When you allow it |

With the model on your Mac answering, your questions and what is read for them stay on your Mac.

## What never leaves

- The microphone's sound, and turning speech into words
- OMNIS's own voice
- Saved chats, your to-do list, and the list of what OMNIS remembers
- The record of what OMNIS did

## What is kept on your Mac

In `~/Library/Application Support/OMNIS`, readable only by you: saved chats, the remembered list, the to-do list, your connections, and a record of actions (what was done, never the words). An answer about an email, a file, a note or a web page is not saved with its text. Secrets are in the macOS Keychain, not in files.

The dashboard's **What leaves this Mac** panel shows all of this live, with counts for the last seven days.
