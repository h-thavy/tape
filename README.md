# Tape

Records your calls on a Mac and turns each one into a meeting recap: Gemini writes the transcript
(Khmer and English as spoken) and recap out of the box, or switch recaps to Claude in Settings. No account,
no sign-in: you add your own API keys.

## Install

Paste this into Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/h-thavy/tape/main/scripts/install.sh | bash
```

Then open **Settings** in Tape and add a [Gemini API key](https://aistudio.google.com/apikey) (handles both
transcription and recaps by default; an [Anthropic API key](https://console.anthropic.com/settings/keys) is
optional if you switch Recap provider to Claude). Needs macOS 14.2 or later on Apple Silicon.

<details>
<summary><b>Uninstall</b></summary>

```sh
curl -fsSL https://raw.githubusercontent.com/h-thavy/tape/main/scripts/install.sh | bash -s -- --uninstall
# also delete settings, the saved API keys and the recordings index (recordings themselves are kept):
curl -fsSL https://raw.githubusercontent.com/h-thavy/tape/main/scripts/install.sh | bash -s -- --uninstall --purge
```
</details>

## What it does

- **Asks when a call starts.** Zoom, Teams, FaceTime, Webex, Google Meet or any call in a browser, Slack
  huddles, Discord, WhatsApp, Telegram, Signal… and any other app that uses the microphone and plays audio at
  the same time for 3 seconds. The camera notch grows into a "Meeting detected" island (also over full-screen
  calls; on a Mac without a notch it drops from the top edge), with the platform's icon: the call app's own,
  or for a call in a browser, the platform's (its desktop app's when installed, else its web icon, fetched
  once). Or turn on *Record calls without asking*.
- **Lives in the notch.** Hover over the notch for quick actions: record, import, open Tape, the latest
  recording. While recording, the notch shows the time and your mic's level (a crossed-out mic while you're
  muted). Drag recordings to the notch to import them. The island stays off screen shares and screen
  recordings: people you share your whole screen with don't see it.
- **Stops when the call ends.** The recording is encoded while you talk, so it's saved the moment the call
  ends, trimmed to where the call left the microphone.
- **Writes the recap when you ask.** Press *Make recap* on a recording (or on the "Recording saved" card, or
  for several at once) and it goes to Gemini, converted first to 16 kHz mono (what Gemini works from; about a
  third of the upload) (`gemini-helium` by default, configurable in Settings) for a timestamped transcript,
  then to Gemini (`gemini-helium` by default) or Claude (`claude-opus-5-5`, optional in Settings) for the
  recap: what the meeting was, one section per topic with the decisions, details and open questions, and the
  next steps. Recordings over 6 minutes go to Gemini in 5-minute parts: part 1 establishes speaker labels,
  then up to 3 parts run in parallel with per-part checkpoints so a failure resumes without repeating
  completed work. When the primary model won't transcribe a part, Gemini 3.5 Flash gets the same upload; a
  stretch that still fails is split smaller, and only what fails at under a minute is left as a marked gap,
  so one bad stretch never costs the recording. Both are saved next to the
  recording and shown in the app. The recap opens with **សង្ខេប**, 2 to 4 key points in Khmer, then the
  detailed recap in English; in the app, a map of the meeting shows who spoke when and where each topic
  starts (click to play from there). Recaps use your keys' credits, so none is made until you ask, unless
  you turn on *Make recaps automatically* in Settings:

  ```
  ~/Documents/Tape/2026-10-30 14.05 Google Meet in Opera GX.m4a
  ~/Documents/Tape/2026-10-30 14.05 Google Meet in Opera GX.transcript.txt
  ~/Documents/Tape/2026-10-30 14.05 Google Meet in Opera GX.recap.md
  ```

- **Recaps recordings you already have.** Use **Import** (or drop files on the window) for recordings from
  before Tape or from anywhere else: audio (m4a, mp3, wav, aac, flac, ogg…) or video (the sound is taken out).
  Recordings already in `~/Documents/Tape` show up by themselves, with a "Make recap" button.
- **Follows the call's mute button.** Muted in the meeting: your mic is left out entirely. Unmuted: it's
  recorded. The introduction doesn't go on until all three permissions are allowed; after that, Tape asks for
  them at every launch while one is missing, and again whenever one is
  turned off; while it can't see the mute button, the notch and the window say so. (Needs Accessibility. A browser shows only its visible tab, so while a browser call's tab is in
  the background Tape keeps the last state it saw.)
- **Names itself.** A recording takes the meeting's title when its window shows one ("Meet – Weekly sync",
  "Pricing review | Microsoft Teams"), else the topic from its recap. Click the title to rename it. Its files
  take the name (`<name>.m4a`, `.transcript.txt`, `.recap.md`), and Claude sees it.
- **Library.** ⌘-click or ⇧-click to pick several recordings, then move them to the Trash (Finder's Put Back
  restores them). *Copy recording* puts the audio file on the clipboard, to paste into a chat, an email or
  Finder; recordings can also be dragged out of the library.
- **Updates itself.** Tape checks GitHub for a new version and updates in one click (never during a recording
  or a recap), keeping your recordings, keys and settings. No need to run the install command again. A new
  version puts a dot on the menu bar icon; click the icon and *Update to Tape x.y.z* is at the top.
- **Switching devices mid-call is seamless.** Speakers → AirPods, a new mic, a headset going into call mode:
  the other people keep recording without a break, and your mic hands over with a 10 ms cross-fade.

## Why it sounds like the call

| | What Tape does |
| --- | --- |
| The other people | Captured with a Core Audio process tap, **in stereo**, before the volume control: exactly what the call app played. Encoded **once** (48 kHz AAC, 128 kbps); never decoded and re-encoded. |
| Timing | The call is read through a private device clocked by the Mac's built-in output, which never changes, so plugging in headphones never restarts it. Your mic is read on its own and placed on the call's timeline by timestamp, with clock drift absorbed by stretching it by at most 0.2 % (never by jumping). |
| Bluetooth headsets | Using a headset's mic switches it into call mode (mono, 16–24 kHz) for everything you hear. Tape uses it only once the call does; until then your voice comes from the Mac's mic and the headset stays in full quality. For the best recording, pick the Mac's microphone in the call app. |
| Your mic on speakers | The other side's voice also reaches your mic from the room, ~60 ms later. Tape recognises that echo (its loudness follows the call's) and turns your mic down while it's only echo, so voices aren't heard twice. Talking over them keeps your mic open. |
| Your mic in general | Gently levelled, and lowered between your words so room hiss doesn't sit under everyone. |
| Your voice coming back | With another device near you in the same call, your voice comes back through the call 0.1–1.5 s later. Tape turns the call down for those moments (unless you're muted, when the call's copy is the only one). |

## Design

Black and white, with colour only where it means something: one per speaker, green/amber/red for a recap's
status, red for a recording. Every text colour passes WCAG AA (4.5:1) and every speaker colour 3:1
(`python3 scripts/contrast.py` checks the values in `Theme.swift`). Controls have VoiceOver labels, the
meeting map is adjustable with VoiceOver (15 s steps), and animations stop under Reduce Motion. Type is
[Geist](https://github.com/vercel/geist-font) (OFL), bundled.

## Privacy

Recordings, transcripts and recaps stay in `~/Documents/Tape`. Audio is sent to Google (Gemini) for
transcription, and the transcript goes to Google or Anthropic depending on your recap provider in Settings,
using your keys; uploaded audio is deleted from Google right after. Temporary transcription checkpoints live
under `~/Library/Application Support/Tape/Transcription` while unfinished and are removed once the full
transcript is saved (or if the recording is deleted). The keys are kept in the macOS Keychain.

## Build from source

```sh
scripts/build-app.sh        # → build/Tape.app, signed with your Apple Development identity
open build/Tape.app
swift test                  # the mixer, mic alignment, prompts, transcripts and recaps
scripts/release.sh          # dist/Tape.zip for a GitHub release (--publish to upload it)
swift scripts/make-icon.swift   # the cassette icon (same geometry as TapeMark, which also draws the menu bar icon)
```

Test hooks: `open --env TAPE_TEST_RECORD=10 build/Tape.app` records for 10 s, saves and quits;
`--env TAPE_TEST_IMPORT=<file>,<file>` imports files and quits;
`--env TAPE_TEST_TRANSCRIBE=<file> --env TAPE_TEST_OUT=<file>` transcribes a file with Gemini and quits;
`--env TAPE_ONBOARDING=1` shows the introduction; `--env TAPE_DEBUG_TRACKS=1` also keeps the raw `mic.caf` and `call.caf` (in
`~/Library/Application Support/Tape/Recording`); `--env TAPE_DEBUG_AX=1` logs what the mute-button search
sees; `--env TAPE_SNAPSHOT=<folder>` saves the window's pages (light and dark), the introduction and the notch
island's states as PNGs, and quits; `--env TAPE_TEST_VERSION=0.1.0
--env TAPE_TEST_AUTOUPDATE=1` runs the self-update from GitHub.

## Layout

- `Sources/TapeCore`: pure logic, unit tested. `TapeMix.swift` (mixer, echo handling, mute timeline),
  `MicLine.swift` (lining the mic up with the call, cross-fades), `Recap.swift` (the Gemini and Claude
  prompts, the recap's Markdown and topics), `Transcript.swift` (lines, speakers and turns, parts' times), `CallRules.swift` (which apps are calls, mute button wording).
- `Sources/Tape`: the app. `CallCapture` (tap + aggregate device, microphones), `TapeWriter` (mix and
  encode), `Recordings` (folder, repackaging, crash recovery), `Library` (recordings and their files),
  `Processing/` (Gemini, Claude, the Keychain, the pipeline), `CallWatcher`, `MuteWatcher`, `Recorder`,
  `Toast` (the notch island's cards), `NotchBar` (the notch's quick actions and live strip), `UI/` (window,
  library and reader, Settings, the introduction, theme),
  `TapeApp` (app and menu bar).
- `scripts/`: build, release, install and icon scripts.

## Export a recap as PDF

Open a recording's **Recap** tab and choose **Export PDF**. Pick a filename and location in the native
Save dialog. The exported A4 document includes the introduction, Khmer key points, numbered topics,
topic timestamps, next steps and source note. It is generated locally, without contacting either AI
provider or changing the original Markdown. Cancel leaves no exported file; a failed export shows an error.

The print layout follows [anthropic-pdf-style](https://github.com/sopenlaz0/skills/tree/main/anthropic-pdf-style):
warm off-white pages, a serif title, hairline rules and three metadata tiles. Tape uses locally installed
Anthropic Sans and Serif from `/Applications/Claude.app/Contents/Resources/fonts` or `~/Library/Fonts`
when available. These proprietary fonts are **not redistributed with Tape**. They are embedded in the
exported PDF, so check your permission before distributing those PDFs outside your company. Without
these fonts, export still works with the template's system-font fallbacks; the typography will differ.
Khmer uses the Mac's available Khmer fallback font. No Chrome installation is required.

For repeatable offline PDF checks on macOS:

```sh
swift test
scripts/test-recap-pdf.sh  # sample, system-font fallback and long multi-page synthetic recaps
```

This smoke test does not open the recording library, access API keys, or call AI providers. Outputs are
written under ignored `build/pdf-qa/`. The fixture contains invented meeting content only.

## Find recaps in Claude Desktop

The optional [Tape Recaps extension](integrations/claude-desktop/README.md) lets
Claude Desktop search and read local Markdown recaps in a regular chat. It does
not read recordings or transcripts or upload files in the background.

## Optional native Blood companion CLI & MCP server

For power users with [Blood](https://github.com/anomalyco/blood) installed,
[integrations/tape-blood](integrations/tape-blood/README.md) provides a
self-contained optional companion binary (`tape-blood`) for sub-millisecond
Khmer/English `bsqlite` + fuzzy search, stdio MCP access, pure-Blood Markdown
to PDF export, and a headless folder watcher — without adding any Blood
dependency to `Tape.app`.
