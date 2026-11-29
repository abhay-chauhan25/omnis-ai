# Security

## How OMNIS is built to be safe

- **A model can only ask.** It names a tool and its inputs. OMNIS on your Mac decides whether to run it.
- **Changes wait for your click.** Adding an event, sending a message, making a file, restarting: each is a preview until you confirm it.
- **Text from outside is not trusted.** An email, a file, a note, a web page and anything a tool server returns can try to give a model instructions. After OMNIS reads one, that chat stops opening apps, sending, deleting and changing settings.
- **Sending outside asks first** in a chat that holds something personal.
- **Scripts are fixed text.** What a model writes is handed to other apps as a value, never as part of a command.
- **Secrets are in the Keychain.**

## What you should know before using it

- **Read the cards.** In a chat that already holds outside text, your click is the safeguard.
- **A tool server is a program running as you.** OMNIS controls what a model may ask of it and treats what it returns as outside text. It cannot control what the program itself does. Only add a server you would run yourself, and give an exact version in its command.
- **A shortcut you connect can do whatever that shortcut does.** Leave "ask me before it runs" on unless it is harmless.
- **Hostile text can still cause more reading in the same chat**, such as another note. It cannot send what it read anywhere without your say-so.
- OMNIS uses a few undocumented parts of macOS for brightness, locking, Bluetooth and the energy reading.

## Reporting a problem

Open an issue on the repository. For something that should not be public yet, use GitHub's private vulnerability reporting on the repository.
