# 100× dictation latency lab (R&D, not for release)

Branch `raj/extreme-dictation-latency-rnd`. Opus built the speculative engine, the native RNNT, the app integration and the 46-clip harness. The Neon thread built the AUHAL capture, vDSP decimation, CPU/AMX formatters and the pre-armed Inserter (merged from `neon/frontend-fmt-insert`, 5048ffa). Everything was measured on an M4 Max running macOS 27.0.1.

## Method

- **Corpus** (`/tmp/yap-lab/manifest.json`, 46 clips, rebuilt by `lab/make_corpus.py [bench-manifest.json]`): 40 TTS renderings of real dictation texts in 6 voices, plus the 6 existing bench clips. There are no live human microphone takes yet.
- **Simulator** (`yap-helper lab e2e`): audio is fed in real time in 21.3 ms blocks, the same as the 1024-frame tap. A −54 dBFS noise floor is added, and the VAD is the same as Recorder's.
  - Key-up is placed at speech end + `--lag` ms.
  - At key-up the simulator measures three strategies: **BASE** (main: adaptive 50–150 ms tail, then flush and format), **NOTAIL** (skip the tail when there is already ≥100 ms of silence) and **SPEC** (the speculative result computed during the held silence; key-up only waits for in-flight work).
- **Metrics:** WER is word-level against the reference text, after formatting. "Key-up → text ready" excludes the target app's own paste handling, which could not be measured here (no AX trust in this shell).

## Leaderboard: key-up → formatted text ready

| Strategy | Release lag | Median | p90 | Hit rate | WER | vs. BASE |
|---|---|---:|---:|---:|---:|---|
| **SPEC** (fused branch, 30 ms trigger) | 100 ms | **0.0 ms** | 6.6 ms | 46/46 | 10.60% | 10.91% |
| **SPEC** pre-flush + format during held silence | 150 ms | **0.0 ms** | 0.1 ms | 46/46 | 10.70% | = (10.70%) |
| SPEC | 250 ms | **0.1 ms** | 0.1 ms | 46/46 | 11.01% | 11.11% |
| SPEC + in-flight join (30 ms trigger) | 60 ms | 18.4 ms | 32.6 ms | 46/46 | 11.42% | = (11.42%) |
| SPEC, 60 ms trigger (no early start) | 60 ms | 29.5 ms | 47.5 ms | 46/46 | 10.80% | 10.49% |
| NOTAIL (skip tail if already silent) | 150 ms | 22–30 ms | 40 ms | n/a | 10.49% | ≈ |
| BASE (simulated current main) | 150 ms | 73–80 ms | 84–87 ms | n/a | 10.70% | — |
| Apple SpeechTranscriber (macOS 27, streaming) | 150 ms | 65 ms | 138 ms | n/a | **16.85%** | worse |
| Apple DictationTranscriber | 150 ms | 139 ms | 523 ms | n/a | **21.67%** | worse |

The TTS corpus contains many names and jargon, so absolute WER is high. The comparisons between strategies run on the same audio.

The lag-100 row was measured with the final fused binary, which includes Neon's merge. Raw per-clip JSONL is in `/tmp/yap-lab/*.jsonl`. It is not committed because the corpus is generated from local dictation history.

## Components

| Piece | Result |
|---|---|
| Native Accelerate RNNT (fp16 weights read out of the Core ML `weight.bin`) | 46/46 transcripts identical to Core ML; decode per window drops from 2.2 to 1.2 ms. |
| Encoder pass (int8, ANE, 70/7/7) | 12.7 ms with a hot clock, 14–21 ms in real-time takes because of clock-down. This is the floor for any flush that is not speculative. |
| Single-pass virtual-pad `finish()` | Removes the second encoder pass that happens when real pad samples cross a chunk seam (Neon found this). Speculative and real flushes now agree, and their WER is identical. |
| Formatting (rules + 65M + 22M) | 2.6 ms median, 4.6 ms p90. Hidden entirely by speculation. |
| Resampling 48→16 kHz | AVAudioConverter 1–25 µs per buffer; vDSP 3:1 FIR 0.5 µs. Irrelevant to latency. |
| Input pipeline | Theoretical: about 33 ms worst case with the 1024-frame tap, about 3.7 ms with 64-frame AUHAL. |
| Insertion | Pasteboard write 0.1 ms; posting Cmd+V costs microseconds. Neon measured 0.064 ms for a pre-armed Cmd+V. |
| Live typing of formatted partials (offline analysis, not wired into the app) | 91% of characters are on screen before key-up. At key-up the median fix is 0 backspaces plus 11 characters; 43/46 takes need no backspaces. Mid-take rewrites reach up to 712 characters, so a stability guard is required. |

## What broke or surprised

- **Punctuation depends on trailing silence.** Speculating with only the 160 ms pad dropped or added the final period relative to the real flush. Fixed by giving both paths the same 460 ms virtual pad, after which SPEC WER equals BASE.
- **Clock-down.** In real-time takes the encoder, decoder and formatter run 1.5–2× slower than in a hot benchmark loop. Real key-up compute is therefore about 23–30 ms, not 16 ms.
- **AUHAL VAD semantics.** At 64-frame callbacks the per-buffer RMS VAD would have shifted the speech threshold and marker behaviour. It now integrates over 20 ms windows. AUHAL is opt-in because it has not been verified with a live microphone. The 64-frame I/O size is requested per process, but while Yap records, the device runs at the smallest size any client asks for. Bluetooth inputs skip AUHAL, and a crash marker restores the size after an unclean exit.
- **Accessibility.** This shell is not AX-trusted, so the cross-app paste round trip, the TextEdit test, and the AX direct-insert comparison were not measured.

## Try it (does not touch /Applications)

```sh
node scripts/build-native.mjs          # → dist/Yap.app (no --install)
# quit the installed Yap first, then:
YAP_LAB_SPECULATE=1 [YAP_LAB_AUHAL=1] dist/Yap.app/Contents/MacOS/Yap
tail -f ~/Library/Logs/yap/yap.log | grep -E "speculative (hit|join)|from key-up"
```

Requires the `parakeet-unified-streaming` model. If `dist/Yap.app` is ad-hoc signed (no Developer ID on the machine), macOS will ask for Microphone and Accessibility again. Re-run the benches with `yap-helper lab e2e --native --lag 150 [--spec-silence 30]`, then summarize with `python3 lab/summ.py out.jsonl`. Other modes: `lab rnnt|format|audio|paste|apple|livetype`.
