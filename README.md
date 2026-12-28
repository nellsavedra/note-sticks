# NoteSticks

A yellow sticky note that floats over every app and appears with a global shortcut. Several notes in the same window. Built so that what you write is never lost.

macOS 13 or later. Swift and AppKit, no dependencies.

## Install

With [Homebrew](https://brew.sh):

```sh
brew install nellsavedra/tap/notesticks
notesticks
```

Homebrew downloads the source, builds it on your Mac in about a minute and puts `NoteSticks.app` in `/Applications`; there are no prebuilt downloads. `notesticks` opens the app. `brew upgrade notesticks` updates it: it closes the app, which saves first, and opens it again. If `/Applications` already has a copy that did not come from Homebrew, add `--force` to the first command to replace it.

Or from a copy of this repository, without Homebrew:

```sh
scripts/install.sh
```

That builds the app, copies `NoteSticks.app` to `/Applications` and opens it. The same command updates it.

Either way the notes are not inside the app, so updating or removing it does not touch them. The app is not signed with an Apple developer certificate: after an update macOS asks for the microphone again.

The first launch opens Settings so you can record the global shortcut. There is a second one there, to record a voice note from any app; it is optional. Both work with a Hyper key (Caps Lock remapped to ⌃⌥⇧⌘).

## Shortcuts

| | |
|---|---|
| The shortcut you record | show / hide the note |
| A second one, if you want it | show the note and record / stop and transcribe |
| ⌘N | new note |
| ⌘← · ⌘→ | previous / next note (also a two-finger swipe, and ⌃⇧⇥ · ⌃⇥) |
| ⌘F | search all notes |
| ⇧⌘F | find and replace in this note |
| ⌘D | move to trash |
| ⌘P | stay on top / hide when it loses focus |
| ⌘R | record a voice note / stop and transcribe it |
| ⌘↩ | open the link the cursor is in |
| ⇧⌘L | show long links in full / shortened |
| Esc · ⌘W | hide |
| ⌘M | the note's menu: history, trash, audio files, folders |
| ⌘, | settings: General, Voice Notes and Storage; Esc closes them |

The trash, each note's history and the settings are in the note's `···` menu and behind the menu bar icon. "Show Shortcuts" there lists the main ones on the note; Esc, or any of them, puts the list away.

Nothing but moving and resizing the note needs the mouse. ⌘M opens the menu: the arrows or the first letters of an item choose, Return takes it, Esc leaves. In Settings, ⌘1 ⌘2 ⌘3 open the sections, Tab and ⇧Tab go through the controls of one, and Space presses the one with the ring around it.

New notes go at the end, so the last note is the newest. ⌘→ or a swipe past it starts a new one. A note left without anything written in it is cleared away. A swipe goes the way your Mac scrolls: without "natural scrolling", fingers to the left bring the note on the left.

The note comes back as you left it. With "Always open on an empty note", in Settings → General, it comes back empty every time it is called up: with the shortcut, from the menu bar icon, by opening the app or with `notesticks show`. ⌘← goes to the notes before it, and ⌘→ past the last one to an empty note again. While AutoPaste is on, the note it adds to comes back instead.

The note stays on top of every app, on every Space and over full-screen apps, until you hide it. A pin on the note shows that it does. ⌘P, a click on the pin or Settings make it hide as soon as it loses focus instead; the pin is then gone, and ⌘P brings both back.

In find and replace, Return goes to the next match and ⇧Return to the previous one. Tab goes to the replace field under it, where Return replaces the current match and ⇧Return all of them. "Aa" off ignores capitals and accents; ⌥⌘C switches it.

## Links

Web addresses are shown as links. A click opens one in the browser. A long address is drawn short, as `site.com/…its-ending`; the note itself always keeps the whole address, and that is what is saved, searched and copied.

A link is drawn in full while the cursor is in it, after a ⇧⌘-click on it (again to shorten it), and for all links with ⇧⌘L. Resting the pointer on a link shows the whole address.

## Small formats

A line of three or more hyphens, `---`, is drawn as a line across the note as soon as you press Return or the space bar after them. The note keeps the hyphens: they are what is saved, searched and copied, and they show while you type them and while find and replace is open. To the cursor the line is one thing: the arrow keys pass over it, a click on it puts the cursor in the text above or under it, a double click selects it whole, and ⌫ from the start of the line under it deletes it. Only when it is the first or the last line of a note can the cursor stop in it, which shows its hyphens: that is where you press Return to write before or after it.

## Symbols

Some pairs of characters become a symbol as you type the last one:

| You type | `->` | `<-` | `<->` | `=>` | `<=>` | `!=` | `<=` | `>=` | `+-` | `~=` |
|---|---|---|---|---|---|---|---|---|---|---|
| You get | → | ← | ↔ | ⇒ | ⇔ | ≠ | ≤ | ≥ | ± | ≈ |

The symbol is what the note keeps: it is saved, searched and copied. ⌘Z right after one gives back the characters you typed, and you go on typing after them. Only what you type is changed: text that is pasted, added by AutoPaste or written from the command line stays as it is, and so does a run of the same character in front, as in `-->` or `>>=`. To write commands or code as typed, switch it off in Settings → General.

## AutoPaste

Type `paste` on a line and press Return. From then on, every piece of text you copy in any app is added to the end of that note, one per line, without switching back to it. `paste(, )` puts what is in the brackets between the pieces instead of a new line.

A band under the top of the note and the menu bar icon show that it is on. It stops when you type `paste` and Return again, click Stop, move to another note, or quit. What a password manager copies is not added.

## Voice notes

⌘R, the microphone on the note or the menu starts a recording; the same again stops it. It opens an empty note to record on, so nothing you wrote is touched. What you said arrives there a little later, in the language you spoke.

You can write on that note, go to another or hide it while it records or transcribes. The text then arrives as a note of its own, after the others, and does not take the screen from what you are doing: a band says "Voice note ready", with "Open" to go to it.

When more than one person speaks, the note says who: each turn is a paragraph that starts with `Speaker A:`, `Speaker B:`…

To start one from any app, set a shortcut for it in Settings → Voice Notes. It shows the note and starts recording; pressed again, it stops. If you hid the note meanwhile, it goes on recording, and the shortcut brings the note back without cutting it; once more stops it.

It needs an [AssemblyAI](https://www.assemblyai.com) API key, which you paste once in Settings. It is stored in your macOS keychain. Settings is also where you choose the microphone.

- The audio is saved on this Mac only, in `Recordings/` next to the notes, as `.m4a` (about 0.5 MB per minute). It is not in the database, so it is in none of the backups, and nothing deletes it for you.
- To be transcribed, the audio is uploaded to AssemblyAI, which uses its model AssemblyAI-STT-3.7. As soon as the text is back, NoteSticks deletes the transcript and the uploaded file from AssemblyAI.
- If the transcription fails, the recording is still in `Recordings/`: "Transcribe Audio File…" in the menu tries again, and works with any audio file.
- A recording of less than a second is taken for a slip: it is not sent and makes no note.
- Quitting or updating the app ends the recording, and so does putting the Mac to sleep. It is transcribed when the app opens again or the Mac wakes up.
- A band on the note and a red menu bar icon show that it is recording, also while the note is hidden. The band draws the sound as it comes in: bars while it hears you, a row of dots in silence.

## Where the notes are

`~/Library/Application Support/NoteSticks/`

| | |
|---|---|
| `notes.db` | the notes (SQLite) |
| `Backups/` | one backup for every day with changes; the newest 60 are kept |
| `Recordings/` | the audio of your voice notes |
| `Damaged/` | a corrupted file is moved here instead of being deleted |

In Settings you can choose a second folder, on another disk or on a server. Every backup is also copied there as soon as the folder is available, and the menu warns when that copy is pending. Without it, the notes and their backups depend on a single disk.

What it does to avoid losing anything:

- It saves at most 0.4 s after each keystroke, and when the note is hidden, when you switch notes, when the Mac sleeps and on quit. Each save is one transaction with `F_FULLFSYNC`.
- Deleting a note moves it to the trash. The only thing that erases is "Empty Trash", and it writes a backup first.
- Overwritten text is kept as history: one version every 2 minutes while you type, and whenever a change removes more than half of the note.
- A note left empty goes to the trash holding its last text.
- Text that a script or an AI agent replaces is kept in the note's history too, every time.
- If the file is damaged when the app opens, it is set aside and the newest healthy backup is restored.

## Limits

There is no limit on the number of notes or on their length set by the app. SQLite allows up to 1 GB of text per note. Measured on the command line with 5,000 notes of 2 KB each (a 21 MB file): listing them takes 0.3 s and searching all of them 0.6 s; saving a 1 MB note takes under 0.1 s. An hour of speech is about 60 KB of text.

## Command line and AI agents

`notesticks` is the app's own program. Homebrew installs the command; `scripts/install.sh` puts it in `~/.local/bin` when the folder exists. Without it: `/Applications/NoteSticks.app/Contents/MacOS/NoteSticks`.

```sh
notesticks list --json                  # every note: id, number, title, dates, length
notesticks get NOTE --json              # one note, with its text
notesticks search "text" --json         # notes and lines that contain it
notesticks add --text "New note"        # or: notesticks add file.txt, or text piped in
notesticks append NOTE --text "More"    # adds at the end
notesticks set NOTE file.txt            # replaces the text
notesticks trash NOTE                   # and: notesticks restore NOTE
notesticks transcribe audio.m4a         # audio to a new note, through AssemblyAI
notesticks toggle                       # show, hide, new, quit
notesticks backup                       # and: notesticks mirror /Volumes/Server/Backups/NoteSticks
notesticks help
```

`NOTE` is an id, the first characters of one (4 or more), or the note's number in `list`. Ids never change; numbers do when notes are added or removed, so a script or an agent should use ids. Without `--json` the answers are plain text. A command that fails says why on standard error and exits with 1.

For an AI agent, this is the way in, for reading and for writing:

- The app picks up every change at once, without restarting, and without moving the note you are looking at.
- Nothing an agent does is final. `set` and `append` keep the text they replace in the note's history, `trash` is the same trash as ⌘D, and there is no command that erases.
- If you are typing in a note at the moment an agent writes to it, your text is saved first and the agent's lands after it. If the two still collide, what you typed stays in the note and the agent's text goes to the note's history.
- Reading the file directly is fine: `sqlite3 -readonly ~/Library/Application\ Support/NoteSticks/notes.db "SELECT id, content FROM notes WHERE deleted_at IS NULL ORDER BY position"`. Do not write to it directly: that skips the history and the app would not know.

## Development

```sh
swift test               # storage tests
swift build && NOTESTICKS_DATA_DIR=/tmp/notes .build/debug/NoteSticks
```

`NOTESTICKS_DATA_DIR` points the app at another folder, to try things without touching the real notes.

- `Sources/NoteSticksCore`: storage. No AppKit.
- `Sources/NoteSticks`: the app.

## License

[MIT](LICENSE)
