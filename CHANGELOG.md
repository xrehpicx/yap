# Changelog

## 0.1.54

- Switch tabs faster and keep the interface responsive while Yap prepares artwork, transcripts, search results and history.
- Listen before confirming a speaker in Ambient. Short, overlapping and provisional turns are available when clean samples are scarce. Unlocked recordings play from memory.
- Keep Nearby Ambient status consistent between Home and Ambient. Follow-ups now distinguish yesterday and older dates.
- Use the earlier-day arrow beside landscape artwork, see aligned cue rows and keep the original conversation layout with a softly blurred day cover.
- Fix stale meeting details, delayed conversation jumps, hidden-tab shortcuts and late unlock responses.

## 0.1.14

- **Native Multitrack + Scratchpad Meeting Workspace with Real Audio Waveforms:** Redesigned the Home & Meeting views in native SwiftUI with a live Notes scratchpad + transcript rail, a Today activity ribbon, and a Multitrack review timeline backed by real per-channel (`MIC` / `SYS`) RMS waveforms, `S` solo speaker filtering, scrubbing, and synchronized word-level karaoke highlighting during meeting audio playback (`audio.m4a`).
- **Resume Recording into Existing Meetings:** Resume recording directly into any completed or interrupted meeting from the review header, recovery view, or Meetings context menu — sample-aligning `mic/` and `sys/` channels across the resume boundary, preserving notes, speaker renames, and prior transcript turns, and regenerating combined playback audio on stop.
- **Pause/Mute Meeting Recording & Quick Notes Floating HUD Overlay:** Pause and resume meetings cleanly without injecting dead air, jot synced Quick Notes right from the floating meeting chip, drag the chip flush to any screen edge (fixed invisible left-side panel padding and left/right edge anchoring), and stop immediately in one click from the chip (fixing the truncated `"..."` stop button).
- **Empty Meeting Auto-Discard & Multi-Sample Speaker Profiles:** Automatically discards accidental silent meetings (`0` words & empty notes), adds speaker autocomplete + editable profiles + multi-sample voice signatures, and updates the macOS app icon to **Caret Halo**.
- **Stability & Dictation Accuracy Fixes:** Fixed a `SIGTRAP` crash in `MeetingBleedGate` when mic audio started at frame 0 or on short tail windows, prevented `YapFormatter-65M` from deleting `"I mean"` / `"you know"` on short sentences or after quoting verbs, and blocked local AI polish (`LFM2.5`) from inventing leading greetings (`"Hey, "`) or closers in chat apps.
- **213 passing Swift tests.**

## 0.1.13

- **Home-integrated Meeting Notetaker & Speaker Diarization:** Record full online calls (`Online Call` dual-channel mic + CoreAudio system audio tap) or in-person discussions (`Room Mic`) directly from the **Home** tab with a live transcript, a Granola-style **Notes** scratchpad (`notes.md`), inline title & speaker renaming, transcript search, one-click Markdown/transcript copy, crash-resilient 60 s WAV chunking, and offline NVIDIA Nemotron 3 + WeSpeaker diarization.
- **Continue hands-free dictation into a Meeting Note:** When locked into hands-free dictation (`fn + Space` or double-tap `fn`), the bottom HUD pill now includes a one-click **Meeting** button that seamlessly promotes your in-progress recording into a live Meeting Note — preserving all audio already spoken, sample-aligning dual-channel capture, continuing the timer seamlessly on the floating meeting chip, and populating live transcript immediately.
- **Independent draggable Meeting Chip, global hotkey, voiceprint memory, & model setup:** Adds a separate draggable top-right `MeetingHUD` chip so hold-to-talk `fn` dictation keeps working simultaneously during meetings, a customizable global **Meeting toggle** shortcut in Settings → Hotkey, automatic cross-meeting speaker recognition via enrolled WeSpeaker voiceprints (`voiceprints.json`), and a one-click Home setup banner + background pre-download for diarization models (`yap-helper meeting-setup`).
- **Redesigned Settings → Speech Model & layout polish:** Groups speech models into **Speed & Accuracy** presets (**Instant**, **Fast & Light**, **Most Accurate**) with visual latency/accuracy metrics and live on-Mac median speed from your history, removes the redundant `Use` button on cached models, and fixes Settings & History scroll views to span the full window width.
- **Spoken `"dot"` filename snapping:** Spoken filenames like *"core ml data dot bin"* now snap cleanly to visible on-screen code/model filenames (`.bin`, `.mlmodelc`, `.wav`, `.log`, `.p8`, etc.).
- **Release & notarization docs (`RELEASING.md`) + 200 passing Swift tests.**

## 0.1.12

- **Dictation accuracy & reliability overhaul:** Fixed streaming cold-start blank-output deadlocks (`LabNativeRNNT` / `LabStream`, gated by voiced-speech detection with zero no-speech hallucinations), replaced wall-clock speculative validity checks with a sample-clock `CaptureTimeline` + noise-floor-anchored quiet-speech threshold (`App` / `Recorder`), and added speculative pre-transcription during held silence for `fluid-speech-pro` and `fluid-speech-mini` (up to 15 s takes).
- **Safer text cleanup & vocabulary snapping:** Hardened `Formatter.restarts()`, `Formatter.fragments()`, `DisfluencyCleaner`, and `SentenceRepairer` against clause deletions, polarity flips, broken `"an"`/`"a"` articles, and code-switching word drops; stopped unverified screen-context distractors from overwriting everyday English words (`"start"` → `"Stuart"`, `"links"` → `"Linux"`) while keeping explicit user dictionary terms intact.
- **Opt-in local AI polish & formatting (`localPolish`):** Added a **Polish & format with local AI** toggle in Settings → Text and the menu bar (off by default) backed by the shared local `LFM2.5-1.2B` `llama-server` (`DictationRewriter`), with app-aware tone (`casual chat`, `email`, `technical`, `standard`), raw-speech formatting support, speculative pre-polish, and deterministic safety guardrails against chatbot drift, negation flips, or dropped numbers/code tokens.
- **Expanded test coverage:** 175 passing Swift tests covering speculative invariants, formatter safety, vocabulary snapping, and local AI rewrite guardrails.

## 0.1.11

- **Sub-millisecond speculative streaming dictation (`parakeet-unified-streaming`):** Streams audio live via `Parakeet Unified 0.6B Streaming` with a forkable virtual-pad engine, Native Accelerate RNNT decoder, Apple Silicon AMX formatters (zero ANE contention), pre-armed `⌘V`, and speculative pre-flush during held silence so key-up → paste drops from ~350–450 ms to ~0–2 ms on normal pauses (~18 ms on tight releases).
- **Compact `fluid-speech-mini` model:** Adds Fluid Speech Mini (~253 MB ANE) as a lightweight English option alongside Fluid Speech Pro and Parakeet.
- **Audio & paste reliability upgrades (credited to FluidVoice & Handy):** Adds off-main serial `AVAudioEngine` retirement drain for faster Bluetooth A2DP recovery, `mach_absolute_time()` host-time boundary trimming, 45-tap Kaiser `vDSP` 3:1 FIR decimation, adaptive VAD release tail, and event-driven `NSPasteboardOwner` promised pasteboard receipts for reliable clipboard restoration and auto-send.
- **Local realtime clipboard-to-speech narration:** Adds menu-bar `Read Clipboard` / `Read Clipboard (Verbatim)` using `SpeechFormatter`, optional local `LFM2.5-1.2B` rewrite (`SpeechRewriter`), and Gradium `Phonon 31M` streaming playback (`Speaker`) with live HUD waveform and Esc/hotkey interruption.
- **Rich dictation timing telemetry:** Records per-take path (`speculative_hit`, `speculative_join`, `streaming`, `offline`), `keyUpMs`, `tailMs`, `asrMs`, `formatMs`, `insertMs`, `speculateMs`, `silenceAtKeyUpMs`, model, and focused app in `history.jsonl`.
- **Security, focus, updater, and reliability hardening:** Locks auto-send to the focused app/element captured at dictation end, hardens hotkey/modifier handling and Electron edit learning, improves atomic updater verification and CLI reliability, and expands tests to 164 passing cases.

## 0.1.10

- **Fixed `fn` / Globe key opening the macOS Emoji Picker:** When `fn` is your dictation key, Yap now intercepts bare `fn` presses at the HID event tap and swallows them before macOS can pop up the Emoji & Symbols picker — even when no text input is focused.
- **Spoken hashtag & issue numbers + contextual screen-phrase fixes:** Spoken issue references like *"Finish hashtag 1, 2, 5, 4, 9"* now become `#12549`, and short misheard words flanked by matching on-screen words (*"Round or picker"* when *"Round org picker"* is on screen) snap cleanly to the on-screen spelling.
- **Fixed automatic learning from your edits in Electron & rich-text apps:** `EditObserver` now reads Chromium/Electron `contenteditable` fields (T3 Code, Slack, Linear, Notion, Chrome) via `AXTextMarkerRange` and child text nodes, normalizes non-breaking spaces and rendered backticks, watches for 30 s with retry, and safely learns contextual phrases + acoustic vocabulary terms even when a stop-word was misheard.
- **Lower memory footprint & smaller binary:** Stripped the release executable (`25 MB → 17 MB`), freed idle audio recording buffers and closed-window SwiftUI view trees, added `autoreleasepool` scopes around Core ML warm-up, and serialized startup model loading to avoid memory spikes.

## 0.1.9

Thanks to [@nandanhere](https://github.com/nandanhere) for reporting the crash ([#2](https://github.com/xrehpicx/yap/issues/2)).

- **Fixed a crash on some Macs:** Yap could quit with a Metal error shortly after launch, usually around the first dictation, on macOS 26.6 with an M3 Pro. The formatter and YapRepair models let Core ML use the GPU, and preparing them there could abort the app. Both now run only on the Neural Engine and CPU, which is also faster: on an M4 Max, formatting takes 2.9 ms at the median instead of 7.2 ms, and 4.7 ms instead of 15.7 ms at p90.
- **Faster first dictation after launch:** both models now make one throwaway prediction while Yap starts, so the first take no longer pays for Core ML's setup. Before, that setup added up to about 1.3 s.

## 0.1.8

Thanks to [@AR13570](https://github.com/AR13570) for all of this release ([#1](https://github.com/xrehpicx/yap/pull/1)), their first contribution.

- **Up to five hotkeys:** keep fn and add more keys or shortcuts alongside it, such as Right ⌥ or ⌃⌥Space. Any of them starts a dictation. Add them in Settings, where they sit on one line (click + to add, click a key to change it, hover it to remove it, and each preset chip adds or removes its key), or with `yap hotkey add <keys>` and `yap hotkey remove <keys>`.
- **Double-tap for hands-free:** double-tap the dictation key, whichever it is, to start a hands-free take. Holding fn (or another modifier hotkey) and tapping Space still works too. Tap it again, or click the pill's stop button, to finish.
- **New sounds:** a short mechanical click when a take starts and a softer one when it ends, replacing Tink and Pop. A double tap answers its second tap with a brighter click as hands-free turns on.
- **Mouse buttons as hotkeys:** the middle button and the side buttons (`middle_click`, `mouse_back`, `mouse_forward`), alone or with modifiers. They are stored in the new `extraHotkeys` config key, and existing configs keep working unchanged.

## 0.1.7

- **Comprehensive spoken self-corrections (single, inline, chained, and multi-correction clips):**
  - Supports all natural spoken repair cues (`I mean`, `I meant`, `sorry`, `actually`, `wait`, `no`, `no wait`, `wait no`, `actually no`, `my bad`, `or rather`, `make it`, `scratch that`) without wiping the whole sentence when only a single slot or phrase was revised.
  - Adds inline mid-sentence parenthetical repairs (*"Can you send it to John, sorry, Sarah, before standup?"*), delayed interior slot repairs (*"Let's meet on Tuesday in the conference room. I mean Wednesday."*), `"not X"` retractions without `"I mean"` (*"Update App.swift, not App.swift, Updater.swift."*), trailing `"X, I mean."` / `"X, sorry."`, and multi-step chained or independent corrections inside a single voice clip.
  - Upgraded `YapRepair-22M` to v2 with multi-pass 3-attempt false-start collapse and equal-length 1-slot uncued revisions (*"Meet me at 5. Meet me at 6."*, *"Open the settings tab. Open the history tab."*) while keeping parallel multi-platform commands (*"Let's test it on macOS 14. Let's test it on macOS 15."*) and two-step instructions untouched.
  - Prevented `Vocabulary.unifyWithinNote` from rewriting prose verbs like `"Update"` into code filename stems like `"Updater"` (from `Updater.swift`), and prevented stray sentence breaks after dotted code filenames.

## 0.1.6

- **Phrase & slot-level `"I mean …"` self-corrections:** Handles spoken mid-phrase corrections like *"Is there season three in Chainsaw Man? In I mean season two in Chainsaw Man?"* → *"Is there season two in Chainsaw Man?"*, *"Let's meet on Tuesday at 5. I mean Wednesday at 5."*, and *"Send it to John. I mean Sarah."* before filler cleanup strips `"I mean"`.

## 0.1.5

- **Uncued sentence-level self-corrections (`YapRepair-22M`):** Bundled a fast (~2 ms) 22M int8 Core ML cross-encoder alongside `YapFormatter-65M` so when you start a sentence, change your mind, and immediately restate it without saying "scratch that" (e.g. *"Can you run auto update? Can you create an auto-update thing…"*), Yap cleanly drops the false start while keeping legitimate multi-step instructions untouched. Zero overhead on single-sentence dictations.

## 0.1.4

- **Built-in auto-updater & update notifications:** Yap checks GitHub Releases automatically and notifies you when a new version is out via a macOS notification, a slim in-window banner, and an "Update to …" item in the menu bar. **Install & Restart** verifies both the SHA-256 checksum and Developer ID signature (same team ID) before swapping the bundle. Opt into **Install updates automatically** in Settings ▸ Updates (or `yap config set autoUpdate true`) to install silently when you've been idle for ~90 seconds so dictation is never interrupted.
- **Improved spoken self-correction handling:** Catches cross-punctuation verbatim restarts (`"Fix the crash. Fix the crash that happens when..."`), dangling abandoned clauses (`"Can you add an option to? Can you add a setting..."`), and unambiguous spoken retraction cues (`"wait, no,"`, `"no, wait,"`, `"actually, no,"`, `"never mind,"`), plus sentence-atomic neural repair decoding in `DisfluencyCleaner`.
- Aligned `yap-helper batch-eval` / `batch-transcribe` formatting order with live dictation.

## 0.1.3

- An on/off switch at the top of the menu turns Yap off without quitting: the hotkey goes back to macOS, the screen is not read, and the microphone is released. The model stays loaded, so switching back on is instant. Also `yap on` and `yap off`; `yap status` and `yap doctor` show it. The setting survives restarts.
- The menu's status line lines up with the items below it.
- Text on screen no longer rewrites everyday words. With `YAP_CODESIGN_IDENTITY` in a terminal, "I don't know" came out as "IDENTITY know"; a phrase now has to be close in letters as well as sound, and contractions are read as whole words.
- A name on screen that sounds exactly like an everyday word is checked against the audio, so "cloud" can become Claude when Claude is on screen. A corrected name keeps its possessive.
- Formatting removes "like" as a filler, cut-off words ("th if" → "if"), phrases started twice ("you should you should" → "you should"), "that okay, …", a trailing "I mean" or "basically", and "So" opening a sentence. "Gonna" becomes "going to", and measurements are written in digits ("thirty-five minutes" → "35 minutes").
- FluidAudio 0.18.4.
- For contributors: `yap-helper batch-eval` runs many recordings through the app's own steps, and `scripts/eval-wispr.py` scores them against reference transcripts with and without text on screen.

## 0.1.0

First release.

- Hold-to-talk dictation with NVIDIA Parakeet on the Neural Engine, about 50 ms from release to text.
- Pastes into the focused text field, or copies when nothing editable has focus.
- Formatting: filler words, stutters, spoken and natural lists, numbers said in pieces ("seven two seven" → 727), "new line", "new paragraph", "scratch that", spoken punctuation.
- Screen context: names and jargon visible on screen are checked against the audio and spelled right, with no added delay unless a correction is made. Identifiers such as RE-727 or python3 are matched exactly.
- Hands-free mode (hold fn, tap Space) with a stop button.
- Auto-send: press Return after pasting, per app or everywhere.
- Menu bar app with status, recent dictations, and quick settings.
- `yap` CLI: start, stop, doctor, hotkey, model, config, send, transcribe, history, logs, login item.
