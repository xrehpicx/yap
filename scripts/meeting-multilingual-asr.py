#!/usr/bin/env python3
"""Optional local Apple Silicon MLX multilingual / code-switched ASR worker for Yap Meeting Mode.

Uses Qwen3-ASR-0.6B-8bit (or any mlx-audio STT model) to transcribe diarized speaker turns or
long-form audio with faithful native mixed-script preservation (e.g. Hinglish: Devanagari Hindi +
Latin English words, zero Urdu mis-detection, zero Whisper hallucination loops).

Input modes:
  1. Turn-guided (best with Nemotron 3 diarization):
     meeting-multilingual-asr.py --audio <wav> --turns <turns.json> [--model mlx-community/Qwen3-ASR-0.6B-8bit]
  2. Standalone long-form (energy-valley chunked):
     meeting-multilingual-asr.py --audio <wav> [--model mlx-community/Qwen3-ASR-0.6B-8bit]

Outputs JSON on stdout:
  {"model": "...", "durationSeconds": ..., "processingSeconds": ..., "words": [{"text", "start", "end", "speakerId", "confidence"}]}
"""

from __future__ import annotations

import argparse
import contextlib
import json
import math
import sys
import tempfile
import time
from pathlib import Path

import numpy as np
import soundfile as sf

SR = 16_000


def load_mono_16k(path: str) -> np.ndarray:
    p = Path(path)
    if p.is_dir():
        wavs = sorted(p.glob("*.wav"))
        if not wavs:
            return np.zeros(0, dtype=np.float32)
        parts = [load_mono_16k(str(w)) for w in wavs]
        return np.concatenate(parts) if parts else np.zeros(0, dtype=np.float32)
    audio, sr = sf.read(str(p), dtype="float32")
    if audio.ndim > 1:
        audio = audio.mean(axis=1)
    if sr != SR:
        from scipy.signal import resample_poly
        g = math.gcd(sr, SR)
        audio = resample_poly(audio, SR // g, sr // g).astype(np.float32)
    return audio.astype(np.float32)


def has_speech(samples: np.ndarray, thr: float = 0.004) -> bool:
    if len(samples) < 320:
        return False
    n = len(samples) // 320
    rms = np.sqrt(np.mean(samples[: n * 320].reshape(n, 320) ** 2, axis=1))
    return int(np.sum(rms >= thr)) >= 2


def split_quiet_valleys(samples: np.ndarray, offset_sec: float, max_sec: float = 25.0, search_sec: float = 5.0) -> list[tuple[float, np.ndarray]]:
    max_len = int(max_sec * SR)
    if len(samples) <= max_len:
        return [(offset_sec, samples)]
    search_len = int(search_sec * SR)
    win = int(0.04 * SR)
    chunks = []
    start = 0
    while len(samples) - start > max_len:
        hi = start + max_len
        lo = max(start + SR, hi - search_len)
        best_cut = hi
        best_e = float("inf")
        for pos in range(lo, hi - win, 160):
            e = float(np.sum(samples[pos : pos + win] ** 2))
            if e < best_e:
                best_e = e
                best_cut = pos + win // 2
        chunks.append((offset_sec + start / SR, samples[start:best_cut]))
        start = best_cut
    if start < len(samples):
        chunks.append((offset_sec + start / SR, samples[start:]))
    return chunks


def merge_turns(turns: list[dict], max_gap: float = 0.45, max_dur: float = 24.0) -> list[dict]:
    ordered = sorted(turns, key=lambda t: (float(t["start"]), float(t["end"])))
    merged = []
    for t in ordered:
        s0, s1 = float(t["start"]), float(t["end"])
        spk = str(t.get("speakerId", t.get("speaker", "SPEAKER_00")))
        if s1 - s0 < 0.12:
            continue
        if (
            merged
            and merged[-1]["speakerId"] == spk
            and s0 - merged[-1]["end"] <= max_gap
            and s1 - merged[-1]["start"] <= max_dur
        ):
            merged[-1]["end"] = max(merged[-1]["end"], s1)
        else:
            merged.append({"speakerId": spk, "start": s0, "end": s1})
    return merged


def distribute_words(text: str, start: float, end: float, speaker_id: str) -> list[dict]:
    tokens = [tok for tok in text.strip().split() if tok]
    if not tokens:
        return []
    # Character-weighted proportional timing (more accurate than uniform for long English/Hindi words).
    weights = [max(1, len(tok)) for tok in tokens]
    total_w = float(sum(weights))
    dur = max(0.05, end - start)
    cursor = start
    out = []
    for tok, w in zip(tokens, weights):
        w_dur = dur * (w / total_w)
        out.append({
            "text": tok,
            "start": round(cursor, 3),
            "end": round(cursor + w_dur, 3),
            "speakerId": speaker_id,
            "confidence": 1.0,
        })
        cursor += w_dur
    return out


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--audio", required=True)
    parser.add_argument("--turns", default=None, help="Optional JSON list of {speakerId, start, end}")
    parser.add_argument("--model", default="mlx-community/Qwen3-ASR-0.6B-8bit")
    parser.add_argument("--pad", type=float, default=0.14)
    args = parser.parse_args()

    # Redirect all library prints (HF download progress, mlx_audio logs) to stderr so stdout
    # remains strictly valid JSON.
    with contextlib.redirect_stdout(sys.stderr):
        from mlx_audio.stt.utils import load_model

        audio = load_mono_16k(args.audio)
        duration = len(audio) / SR
        t0 = time.perf_counter()
        model = load_model(args.model)

        words: list[dict] = []
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=True) as tmp:
            tmp_path = tmp.name
            if args.turns:
                raw_turns = json.loads(Path(args.turns).read_text(encoding="utf-8"))
                turns = merge_turns(raw_turns)
                for turn in turns:
                    dur_turn = turn["end"] - turn["start"]
                    # Keep short interjections ("haan", "yeah") isolated by padding with silence to 1.0s
                    # instead of pulling neighboring speaker audio.
                    pad = 0.04 if dur_turn < 1.0 else args.pad
                    t_start = max(0.0, turn["start"] - pad)
                    t_end = min(duration, turn["end"] + pad)
                    s0 = int(round(t_start * SR))
                    s1 = min(len(audio), int(round(t_end * SR)))
                    if s1 <= s0:
                        continue
                    seg_audio = audio[s0:s1]
                    if len(seg_audio) < SR:
                        seg_audio = np.pad(seg_audio, (0, SR - len(seg_audio)))
                    for off, chunk in split_quiet_valleys(seg_audio, t_start):
                        if not has_speech(chunk):
                            continue
                        sf.write(tmp_path, chunk, SR, subtype="PCM_16")
                        res = model.generate(tmp_path)
                        txt = getattr(res, "text", str(res)).strip()
                        if not txt:
                            continue
                        c_end = min(turn["end"], off + len(chunk) / SR)
                        c_start = max(turn["start"], off)
                        if c_end <= c_start:
                            c_start, c_end = off, off + len(chunk) / SR
                        words.extend(distribute_words(txt, c_start, c_end, turn["speakerId"]))
            else:
                for off, chunk in split_quiet_valleys(audio, 0.0):
                    if not has_speech(chunk):
                        continue
                    sf.write(tmp_path, chunk, SR, subtype="PCM_16")
                    res = model.generate(tmp_path)
                    txt = getattr(res, "text", str(res)).strip()
                    if not txt:
                        continue
                    words.extend(distribute_words(txt, off, off + len(chunk) / SR, "SPEAKER_00"))

    elapsed = time.perf_counter() - t0
    print(json.dumps({
        "model": args.model,
        "durationSeconds": round(duration, 3),
        "processingSeconds": round(elapsed, 3),
        "rtfx": round(duration / max(1e-3, elapsed), 2),
        "words": words,
    }, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
