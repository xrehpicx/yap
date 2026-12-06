#!/usr/bin/env python3
"""Repeatable local Meeting Mode benchmark harness for Yap.

Scores:
  - Diarization: DER (collar=0 fair & collar=±0.25s comparable), Miss/FA/Confusion, JER, speaker-count error
  - Transcription: WER, ORC-WER, cpWER (via meeteval), Attribution Cost (cpWER - WER)
  - Accents: US English vs Indian English (AESRC2020 + Svarah)
  - Multilingual / Code-Switching (Hinglish): Native-script MER, Transliterated CER, English-word recall,
    Hindi-to-English hallucinated translation rate
  - Dual-channel bleed gate: "You" vs remote cpWER/DER with -15 dB 65 ms bleed & +50 ppm drift
  - Performance: RTFx, processing time, peak physical memory (MB)
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import resource
import subprocess
import sys
import time
import unicodedata
from collections import defaultdict
from pathlib import Path
from typing import Any

import jiwer
import meeteval
import numpy as np
import soundfile as sf
from indic_transliteration import sanscript
from indic_transliteration.sanscript import transliterate
from scipy.optimize import linear_sum_assignment
from whisper_normalizer.english import EnglishTextNormalizer

CACHE_ROOT = Path.home() / ".cache" / "yap-meeting-eval"
SUITE_DIR = CACHE_ROOT / "suite"
RESULTS_DIR = CACHE_ROOT / "results"
MANIFEST_PATH = SUITE_DIR / "manifest.json"
DEFAULT_YAP_HELPER = Path.home() / "Library/Caches/yap/build/release/yap-helper"

EN_NORM = EnglishTextNormalizer()


# ---------------------------------------------------------------- Text Normalization

DEVANAGARI_NUKTA_MAP = str.maketrans({
    "\u0958": "\u0915",  # क़ -> क
    "\u0959": "\u0916",  # ख़ -> ख
    "\u095A": "\u0917",  # ग़ -> ग
    "\u095B": "\u091C",  # ज़ -> ज
    "\u095C": "\u0921",  # ड़ -> ड
    "\u095D": "\u0922",  # ढ़ -> ढ
    "\u095E": "\u092B",  # फ़ -> फ
    "\u095F": "\u092F",  # य़ -> य
    "\u0901": "\u0902",  # chandrabindu -> anusvara
})


def normalize_en(text: str) -> str:
    if not text:
        return ""
    return re.sub(r"\s+", " ", EN_NORM(text)).strip()


def normalize_devanagari(text: str) -> str:
    if not text:
        return ""
    s = unicodedata.normalize("NFC", text)
    s = s.replace("\u200d", "").replace("\u200c", "")
    s = s.replace("\u093c", "")  # combining nukta
    s = s.translate(DEVANAGARI_NUKTA_MAP)
    s = re.sub(r"[।॥.,!?;:\"'()\[\]{}\-—–]+", " ", s)
    return re.sub(r"\s+", " ", s.lower()).strip()


def has_devanagari(text: str) -> bool:
    return any("\u0900" <= ch <= "\u097f" for ch in text)


def romanize_hinglish(text: str) -> str:
    """Converts mixed Devanagari+Latin Hinglish text into normalized phonetic lowercase Latin
    so native-script and romanized hypotheses can be compared cleanly via CER."""
    if not text:
        return ""
    s = normalize_devanagari(text)
    out_tokens = []
    for tok in s.split():
        if has_devanagari(tok):
            lat = transliterate(tok, sanscript.DEVANAGARI, sanscript.ITRANS).lower()
            lat = re.sub(r"[^a-z]", "", lat)
            # Phonetic folding for ITRANS / casual Romanized Hindi equivalence
            lat = lat.replace("aa", "a").replace("ee", "i").replace("oo", "u")
            lat = lat.replace("kh", "k").replace("gh", "g").replace("chh", "ch")
            lat = lat.replace("th", "t").replace("dh", "d").replace("ph", "f").replace("bh", "b")
            lat = lat.replace("sh", "s").replace("v", "w").replace("z", "j").replace("q", "k")
            lat = re.sub(r"(.)\1+", r"\1", lat)
            if lat:
                out_tokens.append(lat)
        else:
            en = re.sub(r"[^a-z0-9]", "", tok.lower())
            if en:
                out_tokens.append(en)
    return " ".join(out_tokens)


# ---------------------------------------------------------------- RTTM & DER / JER

def parse_rttm(path_or_text: Path | str) -> list[tuple[str, float, float]]:
    text = path_or_text.read_text(encoding="utf-8") if isinstance(path_or_text, Path) else path_or_text
    segs = []
    for line in text.splitlines():
        parts = line.strip().split()
        if len(parts) < 8 or parts[0] != "SPEAKER":
            continue
        start = float(parts[3])
        dur = float(parts[4])
        spk = parts[7]
        if dur > 0:
            segs.append((spk, start, start + dur))
    return segs


def compute_der_jer(
    ref_segs: list[tuple[str, float, float]],
    hyp_segs: list[tuple[str, float, float]],
    collar: float = 0.0,
    frame_step: float = 0.01,
) -> dict[str, Any]:
    """Frame-wise NIST md-eval DER & JER with exact Hungarian speaker mapping.
    NOTE: `collar` is the half-width forgiveness around each reference boundary (matching
    NIST md-eval `-c 0.25` -> ignores ±0.25s around every ref boundary; `collar=0.0` is fair DER).
    """
    ref_labels = sorted({s for s, _, _ in ref_segs})
    hyp_labels = sorted({s for s, _, _ in hyp_segs})
    r_idx = {s: i for i, s in enumerate(ref_labels)}
    h_idx = {s: i for i, s in enumerate(hyp_labels)}

    max_end = max([e for _, _, e in ref_segs] + [e for _, _, e in hyp_segs] + [0.0])
    n_frames = int(math.ceil(max_end / frame_step)) + 1
    R, H = len(ref_labels), len(hyp_labels)
    if n_frames <= 1 or R == 0:
        return {"der": 0.0, "miss": 0.0, "fa": 0.0, "confusion": 0.0, "jer": 0.0, "ref_speakers": R, "hyp_speakers": H}

    ref_mask = np.zeros((n_frames, R), dtype=bool)
    for spk, s, e in ref_segs:
        lo = max(0, int(math.floor(s / frame_step)))
        hi = min(n_frames, int(math.ceil(e / frame_step)))
        ref_mask[lo:hi, r_idx[spk]] = True

    hyp_mask = np.zeros((n_frames, H), dtype=bool)
    for spk, s, e in hyp_segs:
        lo = max(0, int(math.floor(s / frame_step)))
        hi = min(n_frames, int(math.ceil(e / frame_step)))
        hyp_mask[lo:hi, h_idx[spk]] = True

    scorable = np.ones(n_frames, dtype=bool)
    if collar > 0:
        for _, s, e in ref_segs:
            for b in (s, e):
                lo = max(0, int(math.floor((b - collar) / frame_step)))
                hi = min(n_frames, int(math.ceil((b + collar) / frame_step)))
                scorable[lo:hi] = False

    rm = ref_mask[scorable]
    hm = hyp_mask[scorable]

    # Overlap matrix [H, R]
    overlap = hm.astype(np.int32).T @ rm.astype(np.int32) if (H > 0 and R > 0) else np.zeros((H, R), dtype=np.int32)
    mapping = np.full(H, -1, dtype=np.int32)
    if H > 0 and R > 0:
        row_ind, col_ind = linear_sum_assignment(-overlap)
        for h, r in zip(row_ind, col_ind):
            if overlap[h, r] > 0:
                mapping[h] = r

    n_ref = rm.sum(axis=1)
    n_sys = hm.sum(axis=1)
    n_correct = np.zeros(len(rm), dtype=np.int32)
    for h in range(H):
        r = mapping[h]
        if r >= 0:
            n_correct += (hm[:, h] & rm[:, r]).astype(np.int32)

    tot_ref = int(n_ref.sum())
    miss = int(np.maximum(0, n_ref - n_sys).sum())
    fa = int(np.maximum(0, n_sys - n_ref).sum())
    conf = int((np.minimum(n_ref, n_sys) - n_correct).sum())

    # JER: average speaker Jaccard error over all reference speakers
    rev_map = {r: h for h, r in enumerate(mapping) if r >= 0}
    jers = []
    for r in range(R):
        r_frames = rm[:, r]
        if not r_frames.any():
            continue
        if r not in rev_map:
            jers.append(1.0)
        else:
            h_frames = hm[:, rev_map[r]]
            union = int((r_frames | h_frames).sum())
            inter = int((r_frames & h_frames).sum())
            jers.append(1.0 - (inter / union if union > 0 else 0.0))
    jer = float(np.mean(jers)) if jers else 0.0

    denom = max(1, tot_ref)
    return {
        "der": round((miss + fa + conf) / denom * 100.0, 2),
        "miss": round(miss / denom * 100.0, 2),
        "fa": round(fa / denom * 100.0, 2),
        "confusion": round(conf / denom * 100.0, 2),
        "jer": round(jer * 100.0, 2),
        "ref_speakers": R,
        "hyp_speakers": H,
        "spk_count_err": abs(H - R),
    }


# ---------------------------------------------------------------- WER / cpWER / Hinglish Metrics

def compute_wer_cpwer(ref_turns: list[dict], hyp_segments: list[dict]) -> dict[str, Any]:
    ref_all = normalize_en(" ".join(t["text"] for t in ref_turns))
    hyp_all = normalize_en(" ".join(s["text"] for s in hyp_segments))
    wer = round(jiwer.wer(ref_all, hyp_all) * 100.0, 2) if ref_all else 0.0

    ref_by_spk: dict[str, list[str]] = defaultdict(list)
    for t in ref_turns:
        txt = normalize_en(t["text"])
        if txt:
            ref_by_spk[str(t["speaker"])].append(txt)

    hyp_by_spk: dict[str, list[str]] = defaultdict(list)
    for s in hyp_segments:
        txt = normalize_en(s["text"])
        if txt:
            hyp_by_spk[str(s.get("speakerId", s.get("speaker", "SPK_0")))].append(txt)

    ref_dict = {k: " ".join(v) for k, v in ref_by_spk.items() if v}
    hyp_dict = {k: " ".join(v) for k, v in hyp_by_spk.items() if v}
    if not ref_dict:
        return {"wer": 0.0, "cpwer": 0.0, "attr_cost": 0.0}
    if not hyp_dict:
        return {"wer": 100.0, "cpwer": 100.0, "attr_cost": 0.0}

    cp = meeteval.wer.cp_word_error_rate(ref_dict, hyp_dict)
    cpwer = round(cp.error_rate * 100.0, 2)
    return {
        "wer": wer,
        "cpwer": cpwer,
        "attr_cost": round(cpwer - wer, 2),
        "ref_words": len(ref_all.split()),
        "hyp_words": len(hyp_all.split()),
    }


def compute_hinglish_metrics(items: list[dict], hyps: list[str]) -> dict[str, Any]:
    """Scores Hinglish code-switched clips on:
    - native_mer: Mixed word/token error rate on normalized Devanagari+English
    - romanized_cer: Phonetic Romanized CER (fair across Devanagari vs Latin outputs!)
    - english_word_recall: % of embedded English words in reference preserved in hypothesis
    - hindi_translation_rate: % of Hindi-heavy clips where hyp has 0 Devanagari & high English-only overlap
    """
    ref_native_all, hyp_native_all = [], []
    ref_rom_all, hyp_rom_all = [], []
    en_total = 0
    en_hits = 0
    dev_ref_clips = 0
    dev_hyp_clips = 0

    for item, hyp in zip(items, hyps):
        ref = item["text"]
        ref_n = normalize_devanagari(ref)
        hyp_n = normalize_devanagari(hyp)
        if ref_n:
            ref_native_all.append(ref_n)
            hyp_native_all.append(hyp_n or "")
        ref_r = romanize_hinglish(ref)
        hyp_r = romanize_hinglish(hyp)
        if ref_r:
            ref_rom_all.append(ref_r)
            hyp_rom_all.append(hyp_r or "")
        if has_devanagari(ref):
            dev_ref_clips += 1
            if has_devanagari(hyp):
                dev_hyp_clips += 1

        en_words = [re.sub(r"[^a-z0-9]", "", w.lower()) for w in item.get("english_words", "").split()]
        en_words = [w for w in en_words if len(w) >= 2]
        hyp_rom_set = set(hyp_r.split())
        hyp_raw_set = set(re.sub(r"[^a-z0-9\s]", " ", hyp.lower()).split())
        for ew in en_words:
            en_total += 1
            if ew in hyp_raw_set or ew in hyp_rom_set:
                en_hits += 1

    native_mer = round(jiwer.wer(" ".join(ref_native_all), " ".join(hyp_native_all)) * 100.0, 2) if ref_native_all else 0.0
    rom_cer = round(jiwer.cer(" ".join(ref_rom_all), " ".join(hyp_rom_all)) * 100.0, 2) if ref_rom_all else 0.0
    rom_wer = round(jiwer.wer(" ".join(ref_rom_all), " ".join(hyp_rom_all)) * 100.0, 2) if ref_rom_all else 0.0
    en_recall = round((en_hits / en_total * 100.0), 2) if en_total else 0.0
    dev_preservation = round((dev_hyp_clips / dev_ref_clips * 100.0), 2) if dev_ref_clips else 0.0
    return {
        "native_mer": native_mer,
        "romanized_cer": rom_cer,
        "romanized_wer": rom_wer,
        "english_word_recall": en_recall,
        "devanagari_script_rate": dev_preservation,
    }


# ---------------------------------------------------------------- Native Swift Runners

def run_yap_helper(args: list[str], binary: Path) -> dict[str, Any]:
    proc = subprocess.run([str(binary)] + args, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"yap-helper failed ({proc.returncode}): {proc.stderr[-800:]}")
    return json.loads(proc.stdout)


# ---------------------------------------------------------------- Python MLX ASR Runners

def transcribe_mlx_whisper(wav_path: str, model_repo: str, language: str | None = None, word_timestamps: bool = False) -> dict[str, Any]:
    import mlx_whisper
    t0 = time.perf_counter()
    kwargs: dict[str, Any] = {
        "path_or_hf_repo": model_repo,
        "condition_on_previous_text": False,
        "word_timestamps": word_timestamps,
        "compression_ratio_threshold": 2.4,
        "no_speech_threshold": 0.6,
        "verbose": False,
    }
    if language:
        kwargs["language"] = language
    out = mlx_whisper.transcribe(wav_path, **kwargs)
    elapsed = time.perf_counter() - t0
    words = []
    for seg in out.get("segments", []):
        if seg.get("no_speech_prob", 0.0) > 0.85:
            continue
        if word_timestamps and seg.get("words"):
            for w in seg["words"]:
                txt = str(w.get("word", "")).strip()
                if txt:
                    words.append({
                        "text": txt,
                        "start": float(w.get("start", seg["start"])),
                        "end": float(w.get("end", seg["end"])),
                        "conf": float(w.get("probability", 1.0)),
                    })
        else:
            toks = str(seg.get("text", "")).strip().split()
            if toks:
                s0, s1 = float(seg["start"]), float(seg["end"])
                step = max(0.02, (s1 - s0) / len(toks))
                for idx, tok in enumerate(toks):
                    words.append({"text": tok, "start": s0 + idx * step, "end": s0 + (idx + 1) * step, "conf": 1.0})
    return {
        "text": str(out.get("text", "")).strip(),
        "words": words,
        "elapsed": elapsed,
        "detected_language": out.get("language"),
    }


_QWEN_MODEL_CACHE: dict[str, Any] = {}


def transcribe_mlx_qwen3_asr(wav_path: str, model_repo: str, max_chunk_sec: float = 28.0) -> dict[str, Any]:
    from mlx_audio.stt.utils import load_model
    if model_repo not in _QWEN_MODEL_CACHE:
        _QWEN_MODEL_CACHE[model_repo] = load_model(model_repo)
    model = _QWEN_MODEL_CACHE[model_repo]

    audio, sr = sf.read(wav_path, dtype="float32")
    if audio.ndim > 1:
        audio = audio.mean(axis=1)
    dur = len(audio) / sr
    t0 = time.perf_counter()

    # Chunk long files on quiet valleys so Qwen3-ASR never hits context limits
    if dur <= max_chunk_sec:
        res = model.generate(wav_path)
        txt = getattr(res, "text", str(res)).strip()
        toks = txt.split()
        step = dur / max(1, len(toks))
        words = [{"text": tok, "start": i * step, "end": (i + 1) * step, "conf": 1.0} for i, tok in enumerate(toks)]
        return {"text": txt, "words": words, "elapsed": time.perf_counter() - t0}

    max_len = int(max_chunk_sec * sr)
    search_len = int(5.0 * sr)
    win = int(0.04 * sr)
    chunks = []
    start = 0
    while len(audio) - start > max_len:
        hi = start + max_len
        lo = max(start + sr, hi - search_len)
        best_cut = hi
        best_e = float("inf")
        for pos in range(lo, hi - win, 160):
            e = float(np.sum(audio[pos : pos + win] ** 2))
            if e < best_e:
                best_e = e
                best_cut = pos + win // 2
        chunks.append((start / sr, audio[start:best_cut]))
        start = best_cut
    if start < len(audio):
        chunks.append((start / sr, audio[start:]))

    all_texts = []
    all_words = []
    tmp = CACHE_ROOT / "tmp_qwen_chunk.wav"
    for offset, chunk in chunks:
        if float(np.sqrt(np.mean(chunk ** 2))) < 0.003:
            continue
        sf.write(str(tmp), chunk, sr, subtype="PCM_16")
        res = model.generate(str(tmp))
        txt = getattr(res, "text", str(res)).strip()
        if not txt:
            continue
        all_texts.append(txt)
        toks = txt.split()
        cdur = len(chunk) / sr
        step = cdur / max(1, len(toks))
        for i, tok in enumerate(toks):
            all_words.append({"text": tok, "start": offset + i * step, "end": offset + (i + 1) * step, "conf": 1.0})
    if tmp.exists():
        tmp.unlink()
    return {"text": " ".join(all_texts), "words": all_words, "elapsed": time.perf_counter() - t0}


# ---------------------------------------------------------------- Benchmark Phases

def bench_diarizers(manifest: list[dict], binary: Path, diarizers: list[str], categories: set[str]) -> list[dict]:
    rows = []
    targets = [m for m in manifest if m.get("rttm") and m["category"] in categories and not m.get("mic_wav")]
    for d_id in diarizers:
        print(f"\n=== Diarizer Benchmark: {d_id} ===")
        for item in targets:
            ref_segs = parse_rttm(Path(item["rttm"]))
            try:
                out = run_yap_helper(
                    ["meeting-bench", "--audio", item["wav"], "--diarizer", d_id, "--diarize-only", "--id", item["id"]],
                    binary,
                )
                hyp_segs = parse_rttm(out["rttm"])
                m0 = compute_der_jer(ref_segs, hyp_segs, collar=0.0)
                m25 = compute_der_jer(ref_segs, hyp_segs, collar=0.25)
                row = {
                    "phase": "diarizer",
                    "diarizer": d_id,
                    "id": item["id"],
                    "category": item["category"],
                    "duration_s": item["duration_seconds"],
                    "der_0": m0["der"],
                    "miss_0": m0["miss"],
                    "fa_0": m0["fa"],
                    "conf_0": m0["confusion"],
                    "der_025": m25["der"],
                    "jer_0": m0["jer"],
                    "ref_spks": m0["ref_speakers"],
                    "hyp_spks": m0["hyp_speakers"],
                    "rtfx": round(out["rtfx"], 1),
                    "proc_s": round(out["processingSeconds"], 2),
                    "peak_mb": round(out["peakMemoryMB"], 1),
                }
                rows.append(row)
                print(
                    f"  {item['id']:34s} DER(0)={row['der_0']:5.2f}% (M={row['miss_0']:4.1f} FA={row['fa_0']:4.1f} C={row['conf_0']:4.1f}) "
                    f"DER(.25)={row['der_025']:5.2f}% JER={row['jer_0']:5.2f}% spks={row['hyp_spks']}/{row['ref_spks']} "
                    f"RTFx={row['rtfx']:5.1f}x mem={row['peak_mb']:.0f}MB"
                )
            except Exception as e:
                print(f"  {item['id']:34s} ERROR: {e}")
                rows.append({"phase": "diarizer", "diarizer": d_id, "id": item["id"], "error": str(e)})
    return rows


def bench_accent_and_hinglish_clips(manifest: list[dict], binary: Path, engines: list[str]) -> list[dict]:
    rows = []
    packs = [m for m in manifest if m.get("clips_json")]
    for eng in engines:
        print(f"\n=== Accent & Hinglish ASR Benchmark: {eng} ===")
        for pack in packs:
            clips = json.loads(Path(pack["clips_json"]).read_text(encoding="utf-8"))
            hyps = []
            t_total = 0.0
            dur_total = 0.0
            for c in clips:
                dur_total += c["duration"]
                if eng in ("fluid-speech-pro", "parakeet-v3", "parakeet-ultra", "parakeet-v2", "nemotron-lite"):
                    out = run_yap_helper(["meeting-bench", "--audio", c["wav"], "--asr", eng, "--asr-only"], binary)
                    hyps.append(out["text"])
                    t_total += out["processingSeconds"]
                elif eng == "mlx-whisper-turbo":
                    lang = None if pack["language"] == "en-hi" else "en"
                    out = transcribe_mlx_whisper(c["wav"], "mlx-community/whisper-large-v3-turbo", language=lang)
                    hyps.append(out["text"])
                    t_total += out["elapsed"]
                elif eng == "mlx-whisper-v3":
                    lang = None if pack["language"] == "en-hi" else "en"
                    out = transcribe_mlx_whisper(c["wav"], "mlx-community/whisper-large-v3-mlx", language=lang)
                    hyps.append(out["text"])
                    t_total += out["elapsed"]
                elif eng == "mlx-qwen3-asr-0.6b":
                    out = transcribe_mlx_qwen3_asr(c["wav"], "mlx-community/Qwen3-ASR-0.6B-8bit")
                    hyps.append(out["text"])
                    t_total += out["elapsed"]
                elif eng == "mlx-qwen3-asr-1.7b":
                    out = transcribe_mlx_qwen3_asr(c["wav"], "mlx-community/Qwen3-ASR-1.7B-8bit")
                    hyps.append(out["text"])
                    t_total += out["elapsed"]

            rtfx = round(dur_total / max(1e-3, t_total), 1)
            if pack["language"] == "en-hi":
                hm = compute_hinglish_metrics(clips, hyps)
                row = {"phase": "clips", "engine": eng, "pack": pack["id"], "rtfx": rtfx, **hm}
                rows.append(row)
                print(
                    f"  {pack['id']:28s} nativeMER={hm['native_mer']:5.2f}% romCER={hm['romanized_cer']:5.2f}% "
                    f"romWER={hm['romanized_wer']:5.2f}% enRecall={hm['english_word_recall']:5.1f}% "
                    f"devScript={hm['devanagari_script_rate']:5.1f}% RTFx={rtfx:5.1f}x"
                )
            else:
                refs = [normalize_en(c["text"]) for c in clips]
                hyps_n = [normalize_en(h) for h in hyps]
                wer = round(jiwer.wer(" ".join(refs), " ".join(hyps_n)) * 100.0, 2)
                row = {"phase": "clips", "engine": eng, "pack": pack["id"], "wer": wer, "rtfx": rtfx}
                rows.append(row)
                print(f"  {pack['id']:28s} WER={wer:5.2f}% RTFx={rtfx:5.1f}x")
    return rows


def bench_e2e_meetings(
    manifest: list[dict],
    binary: Path,
    combos: list[tuple[str, str, str]],
    target_ids: set[str] | None = None,
) -> list[dict]:
    """Benchmarks full end-to-end diarization + ASR + attribution on long meetings & dual-channel bleed."""
    rows = []
    targets = [m for m in manifest if m.get("ref_json") and (target_ids is None or m["id"] in target_ids)]
    for asr_eng, diar_eng, strategy in combos:
        print(f"\n=== End-to-End Pipeline: ASR={asr_eng} + Diarizer={diar_eng} ({strategy}) ===")
        for item in targets:
            ref = json.loads(Path(item["ref_json"]).read_text(encoding="utf-8"))
            ref_segs = parse_rttm(Path(item["rttm"]))
            args = [
                "meeting-bench",
                "--asr", asr_eng,
                "--diarizer", diar_eng,
                "--strategy", strategy,
                "--id", item["id"],
            ]
            if item.get("mic_wav") and item.get("sys_wav"):
                args += ["--mic", item["mic_wav"], "--sys", item["sys_wav"]]
            else:
                args += ["--audio", item["wav"]]

            try:
                doc = run_yap_helper(args, binary)
                hyp_segs = [(s["speakerId"], float(s["start"]), float(s["end"])) for s in doc["segments"]]
                m0 = compute_der_jer(ref_segs, hyp_segs, collar=0.0)
                m25 = compute_der_jer(ref_segs, hyp_segs, collar=0.25)
                wc = compute_wer_cpwer(ref["turns"], doc["segments"])
                met = doc["metrics"]
                row = {
                    "phase": "e2e",
                    "asr": asr_eng,
                    "diarizer": diar_eng,
                    "strategy": strategy,
                    "id": item["id"],
                    "category": item["category"],
                    "duration_s": round(met["durationSeconds"], 1),
                    "wer": wc["wer"],
                    "cpwer": wc["cpwer"],
                    "attr_cost": wc["attr_cost"],
                    "der_0": m0["der"],
                    "der_025": m25["der"],
                    "jer_0": m0["jer"],
                    "ref_spks": m0["ref_speakers"],
                    "hyp_spks": m0["hyp_speakers"],
                    "rtfx": round(met["rtfx"], 1),
                    "proc_s": round(met["processingSeconds"], 2),
                    "peak_mb": round(met["peakMemoryMB"], 1),
                    "bleed_suppressed": round(met.get("bleedSuppressedRatio", 0.0) * 100.0, 1),
                }
                rows.append(row)
                print(
                    f"  {item['id']:34s} WER={row['wer']:5.2f}% cpWER={row['cpwer']:5.2f}% (Δ={row['attr_cost']:+5.2f}) "
                    f"DER(0)={row['der_0']:5.2f}% DER(.25)={row['der_025']:5.2f}% spks={row['hyp_spks']}/{row['ref_spks']} "
                    f"RTFx={row['rtfx']:4.1f}x mem={row['peak_mb']:.0f}MB"
                    + (f" bleedSup={row['bleed_suppressed']}%" if item.get("mic_wav") else "")
                )
            except Exception as e:
                print(f"  {item['id']:34s} ERROR: {e}")
                rows.append({"phase": "e2e", "asr": asr_eng, "diarizer": diar_eng, "id": item["id"], "error": str(e)})
    return rows


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, default=DEFAULT_YAP_HELPER)
    parser.add_argument("--phase", choices=["all", "diarizers", "clips", "e2e"], default="all")
    parser.add_argument("--diarizers", nargs="+", default=["pyannote-vbx", "nemotron3-offline", "nemotron3-rolling", "sortformer-offline"])
    parser.add_argument("--clip-engines", nargs="+", default=["fluid-speech-pro", "parakeet-v3", "nemotron-lite", "mlx-whisper-turbo", "mlx-qwen3-asr-0.6b", "mlx-qwen3-asr-1.7b"])
    parser.add_argument("--out", type=Path, default=RESULTS_DIR / "bench_results.json")
    args = parser.parse_args()

    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    all_rows: list[dict] = []

    if args.phase in ("all", "diarizers"):
        cats = {"ami_real_meeting", "voxconverse_diarization", "accented_long_meeting", "codeswitch_long_meeting", "earnings21_long_call"}
        all_rows.extend(bench_diarizers(manifest, args.binary, args.diarizers, cats))

    if args.phase in ("all", "clips"):
        all_rows.extend(bench_accent_and_hinglish_clips(manifest, args.binary, args.clip_engines))

    if args.phase in ("all", "e2e"):
        combos = [
            ("fluid-speech-pro", "pyannote-vbx", "word-viterbi"),
            ("fluid-speech-pro", "nemotron3-offline", "word-viterbi"),
            ("fluid-speech-pro", "nemotron3-rolling", "word-viterbi"),
            ("fluid-speech-pro", "pyannote-vbx", "turn-transcribe"),
            ("parakeet-v3", "pyannote-vbx", "word-viterbi"),
            ("nemotron-lite", "nemotron3-offline", "word-viterbi"),
        ]
        all_rows.extend(bench_e2e_meetings(manifest, args.binary, combos))

    args.out.write_text(json.dumps(all_rows, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved {len(all_rows)} benchmark rows to {args.out}")


if __name__ == "__main__":
    main()
