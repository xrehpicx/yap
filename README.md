<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Yap app icon: a glowing orange text cursor with concentric pulse rings on obsidian">
</p>

<h1 align="center">yap</h1>

<p align="center">
  Hold a key, talk, let go. Your words land where you are typing.<br>
  Local ~50 ms dictation and bot-free Zoom, Meet &amp; Teams meeting notes on your Mac's Neural Engine.
</p>

<p align="center">
  <a href="https://yap.raj.how"><strong>Website &amp; Demo Video (yap.raj.how)</strong></a> ·
  <a href="https://github.com/xrehpicx/yap/releases/latest"><strong>Download DMG (v0.1.31)</strong></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/pill-dark.png">
    <img src="docs/images/pill-light.png" width="240" alt="The Yap pill: sound bars flowing into a blinking orange text cursor">
  </picture>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache 2.0" src="https://img.shields.io/badge/license-Apache%202.0-blue"></a>
  <img alt="macOS 14+ on Apple Silicon" src="https://img.shields.io/badge/macOS-14%2B%20%C2%B7%20Apple%20Silicon-lightgrey">
  <a href="https://yap.raj.how"><img alt="Website" src="https://img.shields.io/badge/website-yap.raj.how-ff5a1f"></a>
</p>

<p align="center">
  <img src="docs/images/art-hero.png" width="880" alt="Hold fn, talk, let go: the sentence appears in the message you were writing">
</p>

- **100% local.** Audio and screen context stay on your Mac. The only network request is the one-time speech model download—turn Wi-Fi off afterward to verify.
- **~50 ms on Apple's Neural Engine.** Fluid Speech Pro / NVIDIA Parakeet on Core ML transcribes short takes in ~50 ms on Apple Silicon, followed by a bundled 65M int8 Core ML tagger and 22M self-repair model.
- **Bot-free meeting notes.** Record Zoom, Google Meet, and Teams directly from your Mac (dual-channel mic + system audio, LocalVQE voice isolation, CAM++ speaker stitching, SenseVoice sound/mood cues, and structured notes) with no bot joining the call.
- **Knows your screen.** Names, file paths, and ticket IDs visible in your front window (`Supabase`, `RE-727`, `FormatterTests.swift`) come out spelled right, verified acoustically against your voice.
- **Tidy output.** Filler words, stutters, and false starts are cleaned up; long takes split into paragraphs; spoken lists, emails, and developer code spans format cleanly.
- **Built for developers & agents.** CLI (`yap`), Auto-Send for Claude Code / Cursor / Slack, local event hooks, dynamic per-meeting agent UI panels, and local Read Aloud (`yap speak`).
- **Free and open source.** Native Swift + Core ML under Apache 2.0. No account, no subscription, no telemetry.

## Install

Requires macOS 14+ on Apple Silicon.

### Download the macOS app (recommended)

Grab the latest Apple Silicon DMG from **[yap.raj.how](https://yap.raj.how)** or [GitHub Releases](https://github.com/xrehpicx/yap/releases/latest) (`Yap-0.1.31-arm64.dmg`), drag **Yap.app** to **Applications**, and open it.

The DMG bundles both the 65M Core ML formatting tagger and the 22M uncued sentence self-repair model inside `Yap.app`. On first launch, Yap downloads the default speech model (**Fluid Speech Pro**, ~652 MB, 25 European languages) and asks for two permissions:

- **Microphone**, to hear you.
- **Accessibility**, to notice the hotkey, read screen context when enabled, and paste into the app you are using.

### Build from source (CLI)

If you prefer building locally (requires Node.js 20.11+ and Xcode Command Line Tools via `xcode-select --install`):

```sh
npm install -g github:xrehpicx/yap
yap start
```

`yap doctor` checks the whole setup and tells you what to fix. `yap install` starts Yap at login. To update from source, run the install command again; the next `yap` command rebuilds the app.

## Use

Hold **fn**, speak, release.

| Where your cursor is | What happens |
| --- | --- |
| A text field | The text is pasted there. Your clipboard is left as it was. |
| Nothing editable | The text is copied, and the pill says **Copied ⌘V to paste**. |
| An app that hides its text fields (some Electron apps and terminals) | Yap pastes and also leaves the text on the clipboard, so nothing is lost. |

Press **Esc** while recording to cancel. If a dictation went somewhere unexpected, find it under **Recent Dictations** in the menu bar, or run `yap history`.

### Hands-free

**Double-tap fn**, or tap **Space** while holding it. Let go and keep talking; stop with the button on the pill or another tap of fn. Double-tapping works with whatever your dictation key is, including shortcuts and mouse buttons; Space only works with keys like fn and Right ⌥ that are held on their own.

<p align="center">
  <img src="docs/images/art-hands-free.png" width="880" alt="Hold fn and tap Space, then keep talking; the pill shows a stop button">
</p>

### Auto-send

Yap can press Return after pasting, so dictating into Slack or Claude Code sends the message. In the menu bar choose **Auto-Send**, then the app in front or **In Every App**. From the terminal: `yap send add Slack`.

<p align="center">
  <img src="docs/images/art-auto-send.png" width="880" alt="A dictated reply sent straight into a chat">
</p>

## Screen context

Parakeet has never heard of your teammates or your stack. When you start talking, Yap reads the words visible in the front window and picks out the unusual ones: names, products, identifiers. If the transcript contains something that looks like a mishearing of one of them, Yap checks it against the audio with a second, small model and corrects it only if the sound agrees.

| On screen | Parakeet heard | You get |
| --- | --- | --- |
| Supabase, Vercel | "the superbase and Versal migration" | the Supabase and Vercel migration |
| shadcn | "a PR in the Shaden repo" | a PR in the shadcn repo |
| FluidAudio | "whether Fluid Audio runs" | whether FluidAudio runs |

Phrases on screen are also matched by sound: with `yap logs` visible, "Yeah, plugs" becomes yap logs, and "open div" becomes open diff. A single ordinary word is never swapped for another, so "the locks" stays "the locks" even with "the logs" on screen.

Identifiers are matched by their letters and digits: with `RE-727` or `python3` on screen, saying "re seven two seven" or "python three" gives exactly `RE-727` or `python3`, instantly.

Everyday words are only replaced when the audio strongly suggests it: "refactor" stays "refactor" even with React on screen, while "change lock" becomes changelog. Reading the screen happens while you talk, so dictations with nothing to correct are exactly as fast as before; a dictation that does get a correction takes about 150 ms longer. The screen text stays in memory and is never stored or logged.

Words you always want recognised, whatever is on screen: `yap config set vocabulary '["xrehpicx", "Pooja"]'`. Turn screen reading off with **Use Screen Context** in the menu bar or `yap config set screenContext false`. The first time it is used, Yap downloads the small model it needs (106 MB).

## Meeting notes (no bot)

Yap records Zoom, Google Meet, Microsoft Teams, or any call straight from your Mac—capturing your mic and system audio on separate channels without inviting a bot into the meeting.

- **LocalVQE voice isolation & CAM++ speaker stitching** keep multi-speaker timelines clean and searchable.
- **SenseVoice sound & mood cues** annotate the zoomable timeline alongside your structured notes.
- **Per-meeting agent panels & local event hooks** let coding agents (Claude Code, Codex, custom scripts) read local transcripts and render structured panels inside Yap.
- **Also included:** Read Aloud (`yap speak`), Nearby Rooms for local peer-to-peer rooms, and Ambient capture.

## Formatting

Parakeet already writes punctuation, capitals and numbers ("$25", "3 o'clock"). Yap tidies what it leaves verbatim.

<p align="center">
  <img src="docs/images/art-formatting.png" width="880" alt="A spoken sentence with a filler word becomes a clean bulleted list">
</p>

| You say | You get |
| --- | --- |
| "Um, so we should, uh, ship it" | We should ship it |
| "The the build failed" | The build failed |
| "It should like be able to, like, retry" | It should be able to retry |
| "Enable it for the ta enable it for the workspace" | Enable it for the workspace |
| "It took thirty-five minutes" | It took 35 minutes |
| "I need three things from the store: milk, eggs and bread" | I need three things from the store:<br>- Milk<br>- Eggs<br>- Bread |
| "Three things. One milk, two eggs, three bread." | Three things:<br>1. Milk<br>2. Eggs<br>3. Bread |
| "First, refactor. Second, migrate." | 1. Refactor<br>2. Migrate |
| "Dear team, new paragraph, it shipped, new line, thanks, Raj" | Dear team,<br><br>It shipped.<br>Thanks, Raj |
| "Meet at five, scratch that, meet at six" | Meet at six |
| "Does it pass question mark" | Does it pass? |
| "Look at seven two seven, it's a four oh four" | Look at 727, it's a 404 |
| "The window is one twenty eight k" | The window is 128k |

"Like" stays where it means something ("feels like", "I like", "something like this"). Deterministic text rules handle restarts, spoken commands, emails, paths, and lists in under a millisecond; then a bundled 65M int8 Core ML token tagger handles nuanced disfluencies, quotes, and paragraph breaks without rewriting or hallucinating words. In supported Markdown/chat desktop apps (T3 Code, Claude, ChatGPT, Slack, Discord, Linear, Notion, Obsidian), unambiguous code filenames (`.env`, `Transcriber.swift`) and routes (`/pricing`) are wrapped in backticks, while shells, code editors, iMessage, and WhatsApp stay plain text. Turn formatting off with **Format Text** in the menu bar or `yap config set format false`.

## Menu bar

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/menubar-dark.png">
  <img src="docs/images/menubar-light.png" width="300" alt="Menu bar icons: ready, listening, transcribing, needs attention, off">
</picture>

Ready, listening, transcribing, needs attention (a permission is missing), and off. The switch at the top of the menu turns Yap off without quitting: the hotkey goes back to macOS, nothing reads the screen, and the microphone is released. The model stays loaded, so turning it back on is instant. Below the switch are the status, recent dictations, and switches for formatting, auto-send and sounds.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/pill-states-dark.png">
  <img src="docs/images/pill-states-light.png" width="300" alt="The pill while listening, listening hands-free with a stop button, transcribing, and after copying">
</picture>

The pill follows your system appearance: ink on paper in light mode, paper on ink in dark mode.

## Commands

| Command | What it does |
| --- | --- |
| `yap start` / `stop` / `restart` | Control the background app |
| `yap status` | Show state and permissions |
| `yap on` / `off` | Switch Yap on or off without quitting, like the menu's switch |
| `yap doctor` | Check the whole setup and say what to fix |
| `yap install` / `uninstall` | Start at login, or stop doing so |
| `yap hotkey [keys]` | Show the hotkeys, or set the main one |
| `yap hotkey add\|remove <keys>` | Add or remove another hotkey (up to five in all) |
| `yap send` | List auto-send apps; `send add <app>`, `send remove <app>`, `send all`, `send off` |
| `yap model [id]` | List models, or switch to one |
| `yap config` | Print the config; `config set <key> <value>` changes it |
| `yap transcribe <file>` | Transcribe an audio file (`--model`, `--runs`, `--raw` to skip formatting, `--json`) |
| `yap download [model]` | Fetch a model ahead of time |
| `yap history [n]` | Show recent dictations, with what the model heard when formatting changed it |
| `yap logs [-f]` | Show the log |

## Hotkey

`yap hotkey right_option`, `yap hotkey ctrl+opt+space`, `yap hotkey f18`.

You can have up to five hotkeys, and any of them starts a dictation. Add them in Settings (click + and press a key or click a mouse button; click a key to change it, or hover it to remove it; each preset chip adds or removes its key), or with `yap hotkey add right_option` and `yap hotkey remove right_option`. `yap hotkey` lists them, the main one first. The main one is what Yap's menu and hints show.

- A modifier on its own: `fn`, `ctrl`, `opt`, `cmd`, `shift`, or one side only, such as `right_option` or `left_command`.
- Modifiers plus a key: letters, digits, `space`, `tab`, `return`, `f1`–`f20`.
- A mouse button, alone or with modifiers: `middle_click`, `mouse_back` or `mouse_forward` (the side buttons), e.g. `yap hotkey add middle_click`. Yap takes that button over, so a middle-click hotkey no longer opens links in new tabs.

With a modifier-only hotkey, pressing any key other than Space while you hold it cancels the take, so shortcuts like fn+arrow keep working.

If you use **fn**, set System Settings → Keyboard → "Press 🌐 key to" to **Do Nothing**. `yap doctor` checks this.

## Configuration

Stored in `~/.config/yap/config.json`. Change it with `yap config set <key> <value>`; Yap restarts itself to pick it up.

| Key | Default | Meaning |
| --- | --- | --- |
| `hotkey` | `fn` | The main hotkey. See above |
| `extraHotkeys` | `[]` | Up to four more hotkeys that also start a dictation, e.g. `["right_option", "f18"]` |
| `mode` | `hold` | `hold` records while the key is down. `toggle` starts on one press and stops on the next |
| `model` | `fluid-speech-pro` | See below |
| `paste` | `auto` | `auto` pastes into text fields and copies otherwise. `always` always pastes. `clipboard` only copies |
| `format` | `true` | Apply the formatting rules above |
| `localPolish` | `false` | Use the local `LFM2.5-1.2B` language model (`llama-server`) for grammar, formatting, and app-aware tone |
| `sendApps` | `[]` | Bundle IDs of apps where Yap presses Return after pasting; `"*"` means every app |
| `screenContext` | `true` | Listen for unusual words visible on screen (see [Screen context](#screen-context)) |
| `vocabulary` | `[]` | Words to always listen for, such as names |
| `debug` | `false` | Also log the words picked from the screen, to see why a word was or was not corrected |
| `restoreClipboard` | `true` | Put your previous clipboard back after pasting into a text field |
| `trailingSpace` | `true` | Add a space after pasted text so consecutive dictations do not run together |
| `sounds` | `true` | Play a sound when recording starts and stops |
| `hud` | `true` | Show the pill at the bottom of the screen |
| `history` | `true` | Keep dictations in `~/Library/Application Support/yap/history.jsonl` |
| `replacements` | `{}` | Fix words the model gets wrong: `yap config set replacements '{"clod code": "Claude Code"}'` |

## Models

Yap runs Core ML speech models on Apple's Neural Engine via [FluidAudio](https://github.com/FluidInference/FluidAudio). They download from Hugging Face on first use. Switch anytime in Settings or with `yap model <id>`.

| Model | Languages | Download |
| --- | --- | --- |
| `fluid-speech-pro` (default) | 25 European languages | ~652 MB |
| `parakeet-v2` | English | ~450 MB |
| `parakeet-ultra` | 25 European languages | ~630 MB |
| `parakeet-v3` | 25 European languages | ~480 MB |
| `parakeet-unified` | English | ~600 MB |

Warm transcription time on an M4 Max (before pasting):

| Clip | `parakeet-v2` | `parakeet-ultra` | Apple SpeechAnalyzer |
| --- | --- | --- | --- |
| 5 s | 45 ms | 51 ms | 100 ms |
| 14 s | 65 ms | 75 ms | 277 ms |
| 29 s | 100 ms | 151 ms | 450 ms |

On the same clips v2 got every technical term right (Redis, Kubernetes, PostgreSQL, TypeScript). [docs/models.md](docs/models.md) has the full comparison, including why Yap does not use Whisper.

## Privacy

Audio is recorded only while you hold the hotkey (or during a hands-free take). Audio and screen context are processed on your Mac; audio is transcribed in memory and never uploaded. Transcripts stay on your Mac in `history.jsonl` unless you turn history off, and quick post-paste corrections are stored locally when edit learning is enabled. Yap has no analytics and no account.

The Accessibility permission is used to watch the hotkey, detect focused text fields, read screen context when enabled (skipping focused secure password fields), and paste text. Screen text stays in memory unless `debug` logging is turned on. Yap does not log keystrokes. See [SECURITY.md](SECURITY.md).

## Troubleshooting

- **Nothing happens when I hold fn.** Run `yap doctor`. Usually Accessibility is not granted yet, or "Press 🌐 key to" is set to something other than Do Nothing.
- **macOS asks for permissions again after updating.** Grants are tied to the app's code signature. Builds signed with a Developer ID or Apple Development certificate keep them. Ad-hoc builds (no certificate in your keychain) are asked again after every reinstall.
- **The text went somewhere else.** Open **Recent Dictations** in the menu bar, or run `yap history`.
- **A word on screen still comes out wrong.** Run `yap config set debug true`, dictate again, and `yap logs` lists the words Yap picked from the screen. If it is there, the transcript was too far from it to be sure; add a replacement for it.
- **A word keeps coming out wrong.** Add a replacement: `yap config set replacements '{"wrong": "right"}'`.
- **Something else.** `yap logs` shows what Yap did and how long each step took. Please include it when you [open an issue](https://github.com/xrehpicx/yap/issues).

## How it works

`yap` is a small Node CLI around `Yap.app`, a Swift menu bar app built from [`native/`](native). The app keeps the model loaded, watches the hotkey with an event tap, records with AVAudioEngine, transcribes with FluidAudio, formats the text, and pastes it. [docs/architecture.md](docs/architecture.md) walks through each step and the tricks that keep it fast.

## Contributing

Issues and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) covers building from source, running the tests, and regenerating the icon and images. Maintainers can follow [RELEASING.md](RELEASING.md) for signing, notarization, GitHub Releases, and local reinstalls.

## License

App code is licensed under Apache License 2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE). Speech models are downloaded separately and carry their authors' respective licenses.

## Credits

- [FluidVoice Labs](https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-coreml) for Fluid Speech Pro Core ML.
- [NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) for the Parakeet speech models.
- [FluidAudio](https://github.com/FluidInference/FluidAudio) for the Core ML conversions and Swift runtime.
- [Wispr Flow](https://wisprflow.ai) for showing how good push-to-talk dictation can feel.
