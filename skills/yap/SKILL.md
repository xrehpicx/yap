---
name: yap
description: Read and search local Yap meeting transcripts, notes, moments, and dictation history on macOS; transcribe audio files locally; and control Yap meeting or ambient recordings. Use whenever the user asks about a recent meeting, conversation, voice note, dictation, or wants to transcribe audio or control Yap.
---

<!-- yap-skill-version: 1.0.0 -->

# Yap (Local macOS Dictation & Meeting Notetaker)

Yap runs 100% locally on Apple Silicon macOS. Use the CLI or inspect Yap's local files directly—nothing leaves this Mac.

## Invoking Yap

Prefer `yap <command>` if `yap` is on `$PATH`. If `yap` is not installed on `$PATH` (DMG install), invoke the bundled helper binary directly:

```bash
YAP_BIN="/Applications/Yap.app/Contents/MacOS/Yap"
```

Both interfaces share the same local store and config.

## Reading & Searching Meetings

### List meetings
```bash
yap meeting list --json
# or via app binary:
"$YAP_BIN" meeting list
```
Returns JSON array with `id`, `title`, `createdAt`, `durationSeconds`, `speakerCount`, `wordCount`, `status`, `captureMode`, `isAmbient`, `isCollaborative`, and `directoryPath`.

### Read a meeting transcript
```bash
yap meeting show <id> --markdown
yap meeting show <id> --json
# or via app binary:
"$YAP_BIN" meeting show <id> --format markdown
"$YAP_BIN" meeting show <id> --format json
```

### Direct local files (fast, read-only)
Every meeting lives under `~/Library/Application Support/yap/Meetings/<id>/`:
- `transcript.json` — structured diarized segments (`speakerId`, `speakerLabel`, `start`, `end`, `text`, `words`), `speakers`, `metrics`, and `collab` metadata.
- `notes.md` — user's scratchpad notes and timestamped moments.
- `moments.json` — bookmarked timestamps and quick notes taken during the meeting.

### Full-text search across all meetings (SQLite FTS5)
```bash
sqlite3 "$HOME/Library/Application Support/yap/Meetings/meetings.sqlite" \
  "SELECT id, title, speaker_names, snippet(sessions_fts, 4, '[', ']', '…', 18) FROM sessions_fts WHERE sessions_fts MATCH 'roadmap' LIMIT 20;"
```

### Rename a speaker in a meeting
```bash
yap meeting rename <id> <speaker-id> "<New Name>"
# or: "$YAP_BIN" meeting rename <id> <speaker-id> "<New Name>"
```

## Controlling Recordings & Always-On Ambient Mode

```bash
yap meeting status
yap meeting start --title "Design Review" [--mode dual-channel|single-mic] [--lang auto|en|multilingual]
yap meeting stop
yap meeting recover

yap ambient status
yap ambient on | off
yap ambient pause [minutes]
yap ambient resume
yap ambient forget [15m|1h|episode]
```

## Local Audio Transcription

Transcribe any local audio file fully offline on Apple Silicon:
```bash
# Single-track dictation/speech transcription
yap transcribe /path/to/audio.wav --json
# or: "$YAP_BIN" transcribe /path/to/audio.wav

# Multi-speaker diarized meeting transcription
yap meeting transcribe /path/to/recording.m4a --markdown
yap meeting transcribe --mic mic.wav --sys sys.wav --json
```

## Dictation History & Configuration

- **Recent dictations:** `yap history 20` or read `~/Library/Application Support/yap/history.jsonl` (one JSON object per line with `timestamp`, `text`, `app`, `model`, `durationSeconds`).
- **Status & diagnostics:** `yap status`, `yap doctor`, `yap on`, `yap off`.
- **Configuration:** `~/.config/yap/config.json` (hotkeys, models, vocabulary, replacements, voice commands, meetings, ambient settings, and `agentSkills` detection rules).
- **Live daemon state:** `~/Library/Application Support/yap/state.json`.
- **Logs:** `~/Library/Logs/yap/yap.log`.

## Tips for Agents

1. When the user mentions "my last meeting" or a meeting by topic/person, run `yap meeting list --json` (or `"$YAP_BIN" meeting list`) first to find the exact `id`, then read both the transcript (`meeting show <id> --markdown`) and `notes.md` if present.
2. Use `notes.md` and `moments.json` alongside `transcript.json`—moments mark the exact timestamps the user considered important.
3. Never transmit raw audio or private transcripts externally unless the user explicitly asks.
