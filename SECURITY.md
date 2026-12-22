# Security and privacy

## What Yap can access

Yap needs two macOS permissions:

- **Microphone.** Audio is captured only while you hold the hotkey or during a hands-free take. It is transcribed in memory. While `history` is on, the audio of each dictation is also kept on this Mac for 24 hours so a take that came out wrong can be heard again, then deleted. With `history` off, while Ambient is on Privacy Mute, or while Ambient is encrypted with Touch ID (`ambientEncryptWithSecureEnclave`), no dictation audio is written to disk; a clip still being encoded when one of these takes effect is discarded.
- **Accessibility.** Used for four things:
  - Watching for the hotkey with an event tap. Yap only reacts to its hotkey, Space while the hotkey is held, and Esc while recording, and does not record other keys.
  - Asking which element has focus, to decide between pasting and copying.
  - Reading the text visible in the front window when you start dictating, to pick out names and terms to listen for (screen context). The text is kept in memory for that one dictation and is never written to disk, logged, or sent anywhere. Turn it off with `yap config set screenContext false`.
  - Sending ⌘V, and Return when auto-send is on.

For Electron apps (Slack, VS Code, Discord…), Yap asks the app to build its accessibility tree so its text can be read; this is the same switch screen readers use.

## What Yap stores

| Path | Contents |
| --- | --- |
| `~/.config/yap/config.json` | Your settings (permissions `0600`) |
| `~/Library/Application Support/yap/history.jsonl` | Transcripts, unless `history` is off (permissions `0600`) |
| `~/Library/Application Support/yap/dictation-audio/` | The audio of each dictation in the history, as plain (unencrypted) AAC, unless `history` is off, Ambient is on Privacy Mute, or Ambient is encrypted with Touch ID. A clip is deleted after 24 hours, when its history entry is deleted, or when the history is cleared; the oldest go early if the folder passes 250 MB (folder `0700`, files `0600` from the moment they are created). Yap never follows a symbolic link in place of this folder or of a clip |
| `~/Library/Application Support/yap/learned.json` | Candidate spelling corrections from edit learning, unless `learnFromEdits` is off (permissions `0600`) |
| `~/Library/Application Support/yap/phone-sync-devices.json` | Paired iPhones, with a SHA-256 of each one's token (permissions `0600`). iPhone Sync is encrypted with keys derived from that hash, so treat this file as a secret. Yap never follows a symbolic link in its place |
| `~/Library/Logs/yap/yap.log` | Timings and events, without transcript text unless `debug` is enabled (rotated at 5 MB, permissions `0600`) |
| `~/Library/Application Support/FluidAudio/Models/` | Downloaded speech models, including the small model used for screen context |

## Network

Yap makes two optional, transparent network requests:
- **Model downloads** from Hugging Face on first use or after switching models.
- **Release update checks** against GitHub Releases (`checkForUpdates`, enabled by default; turn off in Settings or with `yap config set checkForUpdates false`). Updates are verified by SHA-256 and pinned Apple-notarized Developer ID code signature before installation.

There is no telemetry, analytics, or cloud transcription. Your audio and transcripts never leave your Mac.

## iPhone Sync

Between a Mac and an iPhone that both support it, everything a paired iPhone sends and is told is encrypted and authenticated (ChaCha20-Poly1305, with keys derived from the pairing's token by HKDF-SHA256), each request is accepted once, and the token itself is no longer sent. Once a pairing has been encrypted, both sides refuse to go back to plain HTTP, also after a restart: each writes that down before it relies on it, and stops syncing if it cannot. An unencrypted refusal never makes the iPhone forget such a pairing, since anyone on the network could send one. The price is that unpairing on the Mac does not remove the Mac from the iPhone: sync stops with a message, and it is unpaired there by hand. What it does not cover:

- Pairing itself is plain HTTP, and so is all of iPhone Sync with an iPhone or Mac on an older version. Someone recording the network then sees the token, and with it can read what is encrypted later. After updating both sides, pair again on a network you trust to get a token nobody has seen.
- Which endpoint is asked for, when, and how large it is stay visible.
- There is no forward secrecy: someone who later gets hold of the token, or of `phone-sync-devices.json`, can read traffic recorded before.

## Reporting a vulnerability

Please report security issues privately via [GitHub's private vulnerability reporting](https://github.com/xrehpicx/yap/security/advisories/new) rather than a public issue. You will get a reply within a week.
