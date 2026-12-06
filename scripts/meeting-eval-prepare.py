#!/usr/bin/env python3
"""Downloads and prepares the repeatable local Meeting Mode evaluation suite under
~/.cache/yap-meeting-eval/suite/ (outside git).

Covers:
  1. Real unedited long-form AMI meetings (20-40 min, 4 speakers, overlap + backchannels)
  2. Real unedited Earnings-21 long-form corporate earnings calls (30-55 min, many speakers, jargon)
  3. Real unedited VoxConverse conversations (3-8 speakers, music/non-speech, overlaps)
  4. Real Svarah + AESRC2020 American & Indian English accent benchmarks
  5. Real MUCS-Hinglish Hindi-English code-switched speech
  6. Realistic composed US+Indian English (6-speaker, ~10 min) and Hinglish+English (5-speaker, ~8 min)
     long meetings with shared room acoustics, loudness normalization, VAD-trimmed RTTM, Opus coding,
     and ~10-12% overlapping speech
  7. Realistic dual-channel ("You" mic + remote system audio) test with -15 dB 65 ms speaker bleed
     and +50 ppm hardware clock drift
"""

from __future__ import annotations

import io
import json
import math
import os
import random
import subprocess
import tarfile
from collections import defaultdict
from pathlib import Path

import numpy as np
import pyarrow.parquet as pq
import soundfile as sf
from huggingface_hub import hf_hub_download
from scipy.signal import fftconvolve, resample_poly

CACHE_ROOT = Path.home() / ".cache" / "yap-meeting-eval"
RAW_DIR = CACHE_ROOT / "raw"
SUITE_DIR = CACHE_ROOT / "suite"
SR = 16_000


def ensure_raw_downloads() -> None:
    RAW_DIR.mkdir(parents=True, exist_ok=True)
    downloads = [
        ("diarizers-community/ami_ihm_with_transcripts", "data/test-00000-of-00003.parquet"),
        ("diarizers-community/voxconverse", "data/dev-00000-of-00005.parquet"),
        ("argmaxinc/earnings21", "data/test-00000-of-00019.parquet"),
        ("dianavdavidson/MUCS-Hinglish", "data/test-00000-of-00002.parquet"),
        ("saisundaresan01/svarah-eval", "data/audio.tar.gz"),
        ("saisundaresan01/svarah-eval", "data/test.jsonl"),
        ("pengyizhou/accented_english", "data/test-00000-of-00004.parquet"),
        ("pengyizhou/accented_english", "data/test-00002-of-00004.parquet"),
        ("pengyizhou/accented_english", "data/test-00003-of-00004.parquet"),
    ]
    for repo, fname in downloads:
        local = RAW_DIR / repo.replace("/", "__")
        target = local / fname
        if target.exists() and target.stat().st_size > 0:
            continue
        print(f"Downloading {repo}/{fname} ...")
        hf_hub_download(repo_id=repo, filename=fname, repo_type="dataset", local_dir=str(local))


def decode_audio_bytes(audio_struct: dict) -> tuple[np.ndarray, int]:
    """Decodes HuggingFace parquet audio struct (`bytes` or `path`) to float32 mono 16 kHz."""
    raw_bytes = audio_struct.get("bytes")
    if raw_bytes is not None:
        try:
            data, sr = sf.read(io.BytesIO(raw_bytes), dtype="float32")
        except Exception:
            # Fallback to ffmpeg for MP3/M4A/Opus blobs
            proc = subprocess.run(
                ["ffmpeg", "-v", "error", "-i", "pipe:0", "-ac", "1", "-ar", str(SR), "-f", "f32le", "pipe:1"],
                input=raw_bytes,
                capture_output=True,
                check=True,
            )
            return np.frombuffer(proc.stdout, dtype=np.float32).copy(), SR
    else:
        data, sr = sf.read(audio_struct["path"], dtype="float32")

    if data.ndim > 1:
        data = data.mean(axis=1)
    if sr != SR:
        g = math.gcd(sr, SR)
        data = resample_poly(data, SR // g, sr // g).astype(np.float32)
    return data.astype(np.float32), SR


def write_wav_16k(path: Path, audio: np.ndarray) -> float:
    path.parent.mkdir(parents=True, exist_ok=True)
    peak = float(np.max(np.abs(audio))) if len(audio) else 0.0
    if peak > 0.99:
        audio = audio * (0.98 / peak)
    sf.write(str(path), audio, SR, subtype="PCM_16")
    return len(audio) / SR


def write_rttm(path: Path, uri: str, segments: list[tuple[str, float, float]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = []
    for spk, t0, t1 in sorted(segments, key=lambda x: (x[1], x[2], x[0])):
        dur = t1 - t0
        if dur <= 0.01:
            continue
        spk_clean = str(spk).replace(" ", "_")
        lines.append(f"SPEAKER {uri} 1 {t0:.3f} {dur:.3f} <NA> <NA> {spk_clean} <NA> <NA>")
    path.write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")


def vad_trim(audio: np.ndarray, threshold_rms: float = 0.012, pad_sec: float = 0.08) -> np.ndarray:
    """Trims leading/trailing silence so composed meeting RTTMs reflect real speech bounds."""
    frame = int(0.02 * SR)
    n = len(audio) // frame
    if n <= 2:
        return audio
    rms = np.sqrt(np.mean(audio[: n * frame].reshape(n, frame) ** 2, axis=1))
    peak = float(np.max(rms)) if len(rms) else 0.0
    thr = max(threshold_rms, peak * 0.08)
    active = np.where(rms >= thr)[0]
    if len(active) == 0:
        return audio
    pad = int(pad_sec * SR)
    s0 = max(0, int(active[0]) * frame - pad)
    s1 = min(len(audio), int(active[-1] + 1) * frame + pad)
    return audio[s0:s1]


def normalize_rms(audio: np.ndarray, target_rms: float = 0.08) -> np.ndarray:
    rms = float(np.sqrt(np.mean(audio ** 2))) if len(audio) else 0.0
    if rms < 1e-5:
        return audio
    gain = min(10.0, target_rms / rms)
    out = audio * gain
    peak = float(np.max(np.abs(out)))
    if peak > 0.92:
        out = out * (0.92 / peak)
    return out.astype(np.float32)


def make_room_ir(seed: int = 42, rt60: float = 0.18) -> np.ndarray:
    """Synthetic short conference-room impulse response so composed clips share identical acoustics."""
    rng = np.random.default_rng(seed)
    n = int(rt60 * SR)
    t = np.arange(n, dtype=np.float32) / SR
    decay = np.exp(-6.9 * t / rt60)
    ir = rng.standard_normal(n).astype(np.float32) * decay * 0.12
    ir[0] = 1.0
    # Add two early reflections
    if n > 120:
        ir[55] += 0.25
        ir[110] += 0.15
    ir /= np.sqrt(np.sum(ir ** 2))
    return ir


def apply_opus_roundtrip(audio: np.ndarray, bitrate: str = "24k") -> np.ndarray:
    """Simulates Zoom/Meet Opus codec compression so remote audio is realistic."""
    buf = io.BytesIO()
    sf.write(buf, audio, SR, format="WAV", subtype="PCM_16")
    wav_bytes = buf.getvalue()
    p1 = subprocess.run(
        ["ffmpeg", "-v", "error", "-i", "pipe:0", "-c:a", "libopus", "-b:a", bitrate, "-f", "ogg", "pipe:1"],
        input=wav_bytes,
        capture_output=True,
        check=True,
    )
    p2 = subprocess.run(
        ["ffmpeg", "-v", "error", "-i", "pipe:0", "-ac", "1", "-ar", str(SR), "-f", "f32le", "pipe:1"],
        input=p1.stdout,
        capture_output=True,
        check=True,
    )
    out = np.frombuffer(p2.stdout, dtype=np.float32).copy()
    if len(out) > len(audio):
        out = out[: len(audio)]
    elif len(out) < len(audio):
        out = np.pad(out, (0, len(audio) - len(out)))
    return out


def prepare_ami(entries: list[dict]) -> None:
    path = RAW_DIR / "diarizers-community__ami_ihm_with_transcripts/data/test-00000-of-00003.parquet"
    table = pq.read_table(path)
    out_dir = SUITE_DIR / "ami"
    # Pick 3 real meetings of varied length (up to 3 rows from test shard 0)
    for i in range(min(3, len(table))):
        row = {c: table[c][i].as_py() for c in table.column_names}
        name = row["file_name"]
        uri = f"ami_{name}"
        wav_path = out_dir / f"{uri}.wav"
        rttm_path = out_dir / f"{uri}.rttm"
        ref_path = out_dir / f"{uri}.ref.json"

        audio, _ = decode_audio_bytes(row["audio"])
        dur = write_wav_16k(wav_path, audio)

        starts = row["timestamps_start"]
        ends = row["timestamps_end"]
        speakers = row["speakers"]
        texts = row["transcripts"]

        rttm_segs = []
        ref_turns = []
        for s, e, spk, txt in zip(starts, ends, speakers, texts):
            s_f, e_f = float(s), float(e)
            if e_f <= s_f:
                continue
            rttm_segs.append((str(spk), s_f, e_f))
            t = str(txt).strip()
            if t:
                ref_turns.append({"speaker": str(spk), "start": round(s_f, 3), "end": round(e_f, 3), "text": t})

        write_rttm(rttm_path, uri, rttm_segs)
        ref_path.write_text(json.dumps({"id": uri, "duration": dur, "turns": ref_turns}, indent=2), encoding="utf-8")
        entries.append({
            "id": uri,
            "category": "ami_real_meeting",
            "language": "en",
            "wav": str(wav_path),
            "rttm": str(rttm_path),
            "ref_json": str(ref_path),
            "duration_seconds": round(dur, 2),
            "num_speakers": len(set(speakers)),
        })
        print(f"Prepared AMI {uri}: {dur/60:.1f} min, {len(set(speakers))} speakers, {len(ref_turns)} turns")


def prepare_earnings21(entries: list[dict]) -> None:
    path = RAW_DIR / "argmaxinc__earnings21/data/test-00000-of-00019.parquet"
    table = pq.read_table(path)
    out_dir = SUITE_DIR / "earnings21"
    # Take 1 full 30-55 min earnings call (long-form many-speaker stress + WER/cpWER)
    for i in range(min(1, len(table))):
        row = {c: table[c][i].as_py() for c in table.column_names}
        uri = f"earnings21_{i:02d}"
        wav_path = out_dir / f"{uri}.wav"
        rttm_path = out_dir / f"{uri}.rttm"
        ref_path = out_dir / f"{uri}.ref.json"

        audio, _ = decode_audio_bytes(row["audio"])
        dur = write_wav_16k(wav_path, audio)

        starts = row["timestamps_start"]
        ends = row["timestamps_end"]
        seg_speakers = row["speakers"]
        words = row["transcript"]
        word_speakers = row["word_speakers"]

        rttm_segs = [(f"SPK_{spk}", float(s), float(e)) for s, e, spk in zip(starts, ends, seg_speakers) if float(e) > float(s)]
        write_rttm(rttm_path, uri, rttm_segs)

        # Group consecutive words by word_speakers for clean cpWER / WER scoring
        ref_turns = []
        cur_spk = None
        cur_words = []
        for w, spk in zip(words, word_speakers):
            s = f"SPK_{spk}"
            if cur_spk is not None and s != cur_spk:
                ref_turns.append({"speaker": cur_spk, "text": " ".join(cur_words)})
                cur_words = []
            cur_spk = s
            cur_words.append(str(w))
        if cur_spk is not None and cur_words:
            ref_turns.append({"speaker": cur_spk, "text": " ".join(cur_words)})

        ref_path.write_text(json.dumps({"id": uri, "duration": dur, "turns": ref_turns}, indent=2), encoding="utf-8")
        entries.append({
            "id": uri,
            "category": "earnings21_long_call",
            "language": "en",
            "wav": str(wav_path),
            "rttm": str(rttm_path),
            "ref_json": str(ref_path),
            "duration_seconds": round(dur, 2),
            "num_speakers": len(set(seg_speakers)),
        })
        print(f"Prepared Earnings21 {uri}: {dur/60:.1f} min, {len(set(seg_speakers))} speakers, {len(words)} words")


def prepare_voxconverse(entries: list[dict]) -> None:
    path = RAW_DIR / "diarizers-community__voxconverse/data/dev-00000-of-00005.parquet"
    meta = pq.read_table(path, columns=["timestamps_start", "timestamps_end", "speakers"])
    # Pick 4 longer multi-speaker clips (3 to 8 speakers, > 4 minutes)
    candidates = []
    for i in range(len(meta)):
        spks = set(meta["speakers"][i].as_py())
        ends = meta["timestamps_end"][i].as_py()
        dur = max(ends) if ends else 0.0
        if 3 <= len(spks) <= 8 and dur >= 200.0:
            candidates.append((dur, len(spks), i))
    candidates.sort(reverse=True)
    chosen_indices = [idx for _, _, idx in candidates[:4]]
    if not chosen_indices:
        chosen_indices = list(range(min(4, len(meta))))

    table = pq.read_table(path)
    out_dir = SUITE_DIR / "voxconverse"
    for rank, idx in enumerate(chosen_indices):
        row = {c: table[c][idx].as_py() for c in table.column_names}
        uri = f"voxconverse_{rank:02d}_idx{idx}"
        wav_path = out_dir / f"{uri}.wav"
        rttm_path = out_dir / f"{uri}.rttm"
        audio, _ = decode_audio_bytes(row["audio"])
        dur = write_wav_16k(wav_path, audio)
        rttm_segs = [
            (str(spk), float(s), float(e))
            for s, e, spk in zip(row["timestamps_start"], row["timestamps_end"], row["speakers"])
            if float(e) > float(s)
        ]
        write_rttm(rttm_path, uri, rttm_segs)
        entries.append({
            "id": uri,
            "category": "voxconverse_diarization",
            "language": "en",
            "wav": str(wav_path),
            "rttm": str(rttm_path),
            "ref_json": None,
            "duration_seconds": round(dur, 2),
            "num_speakers": len(set(row["speakers"])),
        })
        print(f"Prepared VoxConverse {uri}: {dur/60:.1f} min, {len(set(row['speakers']))} speakers")


def load_accented_clips() -> tuple[dict[str, list[dict]], dict[str, list[dict]]]:
    """Loads real American and Indian English clips grouped by speaker ID."""
    us_by_spk: dict[str, list[dict]] = defaultdict(list)
    in_by_spk: dict[str, list[dict]] = defaultdict(list)

    # 1. AESRC2020 shard 0 (AMERICAN)
    p0 = RAW_DIR / "pengyizhou__accented_english/data/test-00000-of-00004.parquet"
    t0 = pq.read_table(p0)
    for i in range(len(t0)):
        if t0["accent"][i].as_py() != "AMERICAN":
            continue
        spk = t0["speaker"][i].as_py()
        if len(us_by_spk) >= 8 and spk not in us_by_spk:
            continue
        if len(us_by_spk[spk]) >= 55:
            continue
        audio, _ = decode_audio_bytes(t0["audio"][i].as_py())
        audio = vad_trim(audio)
        if 1.0 <= len(audio) / SR <= 12.0:
            us_by_spk[spk].append({
                "id": t0["id"][i].as_py(),
                "speaker": spk,
                "accent": "US",
                "text": str(t0["transcription"][i].as_py()).strip(),
                "audio": audio,
            })

    # 2. AESRC2020 shards 2 & 3 (INDIAN)
    for shard in ["test-00002-of-00004.parquet", "test-00003-of-00004.parquet"]:
        p = RAW_DIR / "pengyizhou__accented_english/data" / shard
        if not p.exists():
            continue
        t = pq.read_table(p)
        for i in range(len(t)):
            if t["accent"][i].as_py() != "INDIAN":
                continue
            spk = t["speaker"][i].as_py()
            if len(in_by_spk) >= 8 and spk not in in_by_spk:
                continue
            if len(in_by_spk[spk]) >= 55:
                continue
            audio, _ = decode_audio_bytes(t["audio"][i].as_py())
            audio = vad_trim(audio)
            if 1.0 <= len(audio) / SR <= 12.0:
                in_by_spk[spk].append({
                    "id": t["id"][i].as_py(),
                    "speaker": spk,
                    "accent": "IN",
                    "text": str(t["transcription"][i].as_py()).strip(),
                    "audio": audio,
                })

    return us_by_spk, in_by_spk


def load_svarah_clips() -> list[dict]:
    """Extracts Svarah Indian English eval clips."""
    tar_path = RAW_DIR / "saisundaresan01__svarah-eval/data/audio.tar.gz"
    jsonl_path = RAW_DIR / "saisundaresan01__svarah-eval/data/test.jsonl"
    extract_dir = RAW_DIR / "saisundaresan01__svarah-eval/extracted"
    if not extract_dir.exists():
        extract_dir.mkdir(parents=True, exist_ok=True)
        with tarfile.open(tar_path, "r:gz") as tf:
            tf.extractall(extract_dir)

    wav_map = {p.name: p for p in extract_dir.rglob("*.wav")}
    clips = []
    for line in jsonl_path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        fname = Path(row["audio_filepath"]).name
        wp = wav_map.get(fname)
        if wp is None:
            continue
        audio, sr = sf.read(str(wp), dtype="float32")
        if audio.ndim > 1:
            audio = audio.mean(axis=1)
        if sr != SR:
            g = math.gcd(sr, SR)
            audio = resample_poly(audio, SR // g, sr // g).astype(np.float32)
        parts = fname.split("_")
        spk = parts[1] if len(parts) > 1 else "svarah_0"
        clips.append({
            "id": fname,
            "speaker": f"SVARAH_{spk}",
            "accent": "IN_SVARAH",
            "text": row["reference_transcription"].strip(),
            "audio": vad_trim(audio),
        })
    return clips


def load_hinglish_clips() -> dict[str, list[dict]]:
    """Loads real MUCS-Hinglish code-switched clips grouped by speaker ID."""
    p = RAW_DIR / "dianavdavidson__MUCS-Hinglish/data/test-00000-of-00002.parquet"
    t = pq.read_table(p)
    by_spk: dict[str, list[dict]] = defaultdict(list)
    for i in range(len(t)):
        spk = f"HING_{t['speaker_id'][i].as_py()}"
        ratio_en = float(t["ratio_english_words"][i].as_py() or 0.0)
        # Prefer genuine mid-sentence code-switching (15% to 75% English words)
        if not (0.15 <= ratio_en <= 0.75):
            continue
        if len(by_spk) >= 8 and spk not in by_spk:
            continue
        if len(by_spk[spk]) >= 18:
            continue
        audio, _ = decode_audio_bytes(t["audio"][i].as_py())
        audio = vad_trim(audio)
        if 1.5 <= len(audio) / SR <= 14.0:
            by_spk[spk].append({
                "id": t["segment_id"][i].as_py(),
                "speaker": spk,
                "accent": "HINGLISH",
                "text": str(t["transcript"][i].as_py()).strip(),
                "english_words": str(t["english_words"][i].as_py() or "").strip(),
                "audio": audio,
            })
    return by_spk


def compose_meeting(
    uri: str,
    category: str,
    language: str,
    speaker_clips: dict[str, list[dict]],
    target_seconds: float,
    overlap_prob: float,
    seed: int,
    out_dir: Path,
    apply_opus: bool = True,
) -> dict:
    """Composes a realistic multi-speaker meeting with shared room acoustics, loudness matching,
    natural inter-turn pauses, ~10-12% overlapping speech, and exact RTTM + transcripts."""
    rng = random.Random(seed)
    np_rng = np.random.default_rng(seed)
    room_ir = make_room_ir(seed=seed)

    # Flatten pools per speaker
    pools = {spk: list(clips) for spk, clips in speaker_clips.items() if len(clips) >= 3}
    spk_list = sorted(pools.keys())
    for spk in spk_list:
        rng.shuffle(pools[spk])

    # Build turn schedule avoiding immediate same-speaker repeats ~80% of the time
    turns_meta = []
    cursor = 0.6
    last_spk = None
    total_samples_est = int((target_seconds + 30) * SR)
    canvas = np.zeros(total_samples_est, dtype=np.float32)

    indices = {spk: 0 for spk in spk_list}
    while cursor < target_seconds:
        avail = [s for s in spk_list if indices[s] < len(pools[s])]
        if not avail:
            break
        others = [s for s in avail if s != last_spk]
        spk = rng.choice(others if (others and rng.random() < 0.85) else avail)
        clip = pools[spk][indices[spk]]
        indices[spk] += 1

        seg_audio = normalize_rms(clip["audio"], target_rms=rng.uniform(0.065, 0.095))
        # Convolve with shared conference room IR so diarizers cannot cheat on source channel noise
        seg_audio = fftconvolve(seg_audio, room_ir, mode="full")[: len(seg_audio)].astype(np.float32)
        dur = len(seg_audio) / SR

        if turns_meta and spk != last_spk and rng.random() < overlap_prob:
            # Realistic interruption / backchannel overlap (0.25 to 0.75 s)
            prev_dur = turns_meta[-1]["end"] - turns_meta[-1]["start"]
            ov = min(rng.uniform(0.25, 0.75), prev_dur * 0.45, dur * 0.45)
            t0 = max(0.2, cursor - ov)
        else:
            t0 = cursor + rng.uniform(0.12, 0.55)

        t1 = t0 + dur
        s0 = int(round(t0 * SR))
        s1 = s0 + len(seg_audio)
        if s1 >= len(canvas):
            canvas = np.pad(canvas, (0, s1 - len(canvas) + SR * 5))
        canvas[s0:s1] += seg_audio

        turns_meta.append({
            "speaker": spk,
            "accent": clip["accent"],
            "start": round(t0, 3),
            "end": round(t1, 3),
            "text": clip["text"],
            "english_words": clip.get("english_words", ""),
        })
        cursor = max(cursor, t1)
        last_spk = spk

    final_len = int(round((cursor + 1.0) * SR))
    canvas = canvas[:final_len]
    # Add uniform subtle conference-room pink-ish background noise (-42 dBFS) across entire meeting
    noise = np_rng.standard_normal(final_len).astype(np.float32)
    noise = np.convolve(noise, np.array([0.25, 0.5, 0.25], dtype=np.float32), mode="same") * 0.0045
    canvas = canvas + noise
    if apply_opus:
        canvas = apply_opus_roundtrip(canvas, bitrate="24k")

    wav_path = out_dir / f"{uri}.wav"
    rttm_path = out_dir / f"{uri}.rttm"
    ref_path = out_dir / f"{uri}.ref.json"
    dur = write_wav_16k(wav_path, canvas)
    write_rttm(rttm_path, uri, [(t["speaker"], t["start"], t["end"]) for t in turns_meta])
    ref_path.write_text(json.dumps({"id": uri, "duration": dur, "turns": turns_meta}, indent=2, ensure_ascii=False), encoding="utf-8")

    return {
        "id": uri,
        "category": category,
        "language": language,
        "wav": str(wav_path),
        "rttm": str(rttm_path),
        "ref_json": str(ref_path),
        "duration_seconds": round(dur, 2),
        "num_speakers": len(set(t["speaker"] for t in turns_meta)),
    }


def prepare_dual_channel_bleed(
    us_by_spk: dict[str, list[dict]], in_by_spk: dict[str, list[dict]], entries: list[dict]
) -> None:
    """Builds a realistic 2-channel online call test:
    - sys.wav: 3 remote speakers (US + Indian English), Opus 24k coded
    - mic.wav: 1 local speaker ("YOU") + -15 dB room-filtered 65 ms delayed remote bleed + 50 ppm clock drift
    """
    out_dir = SUITE_DIR / "dual_channel"
    out_dir.mkdir(parents=True, exist_ok=True)
    us_spks = sorted(us_by_spk.keys(), key=lambda k: -len(us_by_spk[k]))
    in_spks = sorted(in_by_spk.keys(), key=lambda k: -len(in_by_spk[k]))

    you_spk = us_spks[0]
    remote_spks = [in_spks[0], in_spks[1], us_spks[1]]

    rng = random.Random(101)
    np_rng = np.random.default_rng(101)
    ir = make_room_ir(seed=101, rt60=0.22)

    target_sec = 210.0
    total = int((target_sec + 25) * SR)
    mic = np.zeros(total, dtype=np.float32)
    sys = np.zeros(total, dtype=np.float32)

    pools = {
        "YOU": list(us_by_spk[you_spk]),
        remote_spks[0]: list(in_by_spk[remote_spks[0]]),
        remote_spks[1]: list(in_by_spk[remote_spks[1]]),
        remote_spks[2]: list(us_by_spk[remote_spks[2]]),
    }
    for p in pools.values():
        rng.shuffle(p)
    idx = {k: 0 for k in pools}
    order = ["YOU"] + remote_spks

    cursor = 0.5
    last = None
    turns = []
    while cursor < target_sec:
        avail = [s for s in order if idx[s] < len(pools[s])]
        if not avail:
            break
        others = [s for s in avail if s != last]
        spk = rng.choice(others if others else avail)
        clip = pools[spk][idx[spk]]
        idx[spk] += 1

        seg = normalize_rms(clip["audio"], target_rms=0.085)
        dur = len(seg) / SR
        if turns and spk != last and rng.random() < 0.15:
            ov = min(rng.uniform(0.25, 0.7), dur * 0.4)
            t0 = max(0.2, cursor - ov)
        else:
            t0 = cursor + rng.uniform(0.15, 0.5)
        s0 = int(round(t0 * SR))
        s1 = s0 + len(seg)
        if s1 >= len(mic):
            pad = s1 - len(mic) + SR * 5
            mic = np.pad(mic, (0, pad))
            sys = np.pad(sys, (0, pad))
        if spk == "YOU":
            mic[s0:s1] += seg
        else:
            sys[s0:s1] += seg
        turns.append({
            "speaker": spk,
            "channel": "mic" if spk == "YOU" else "system",
            "start": round(t0, 3),
            "end": round(t0 + dur, 3),
            "text": clip["text"],
        })
        cursor = max(cursor, t0 + dur)
        last = spk

    n = int(round((cursor + 1.0) * SR))
    mic = mic[:n]
    sys = apply_opus_roundtrip(sys[:n], bitrate="24k")

    # Add -15 dB (linear ~0.178) room-filtered, 65 ms delayed remote bleed into mic channel
    delay_samples = int(round(0.065 * SR))
    bleed = fftconvolve(sys, ir, mode="full")[:n].astype(np.float32) * 0.178
    if delay_samples < n:
        mic[delay_samples:] += bleed[: n - delay_samples]
    # Add low noise floor to both channels
    mic += np_rng.standard_normal(n).astype(np.float32) * 0.0025
    sys += np_rng.standard_normal(n).astype(np.float32) * 0.0015

    # Simulate +50 ppm hardware clock drift on mic stream (written slightly faster/slower)
    drifted_len = int(round(n * (1.0 + 50e-6)))
    x_old = np.linspace(0, n - 1, n, dtype=np.float64)
    x_new = np.linspace(0, n - 1, drifted_len, dtype=np.float64)
    mic_drifted = np.interp(x_new, x_old, mic).astype(np.float32)

    uri = "dual_channel_bleed_4spk"
    mic_path = out_dir / f"{uri}.mic.wav"
    sys_path = out_dir / f"{uri}.sys.wav"
    rttm_path = out_dir / f"{uri}.rttm"
    ref_path = out_dir / f"{uri}.ref.json"
    dur_sys = write_wav_16k(sys_path, sys)
    write_wav_16k(mic_path, mic_drifted)
    write_rttm(rttm_path, uri, [(t["speaker"], t["start"], t["end"]) for t in turns])
    ref_path.write_text(json.dumps({
        "id": uri,
        "duration": dur_sys,
        "bleed_db": -15.0,
        "bleed_delay_ms": 65.0,
        "mic_drift_ppm": 50.0,
        "turns": turns,
    }, indent=2), encoding="utf-8")

    entries.append({
        "id": uri,
        "category": "dual_channel_bleed",
        "language": "en",
        "wav": str(sys_path),
        "mic_wav": str(mic_path),
        "sys_wav": str(sys_path),
        "rttm": str(rttm_path),
        "ref_json": str(ref_path),
        "duration_seconds": round(dur_sys, 2),
        "num_speakers": 4,
    })
    print(f"Prepared Dual-Channel {uri}: {dur_sys/60:.1f} min, 4 speakers (YOU + 3 remote, -15 dB 65ms bleed)")


def prepare_clip_subsets(
    us_by_spk: dict[str, list[dict]],
    in_by_spk: dict[str, list[dict]],
    svarah_clips: list[dict],
    hing_by_spk: dict[str, list[dict]],
    entries: list[dict],
) -> None:
    """Exports clean short-clip accent & Hinglish suites (30-40 clips each) for crisp ASR WER/CER breakdowns."""
    out_dir = SUITE_DIR / "clips"

    def save_pack(pack_id: str, category: str, language: str, clips: list[dict]) -> None:
        pdir = out_dir / pack_id
        pdir.mkdir(parents=True, exist_ok=True)
        items = []
        total_dur = 0.0
        for i, c in enumerate(clips):
            wp = pdir / f"{i:03d}.wav"
            dur = write_wav_16k(wp, normalize_rms(c["audio"], target_rms=0.08))
            total_dur += dur
            items.append({
                "id": c["id"],
                "wav": str(wp),
                "speaker": c["speaker"],
                "accent": c["accent"],
                "text": c["text"],
                "english_words": c.get("english_words", ""),
                "duration": round(dur, 3),
            })
        manifest = pdir / "clips.json"
        manifest.write_text(json.dumps(items, indent=2, ensure_ascii=False), encoding="utf-8")
        entries.append({
            "id": pack_id,
            "category": category,
            "language": language,
            "clips_json": str(manifest),
            "clip_count": len(items),
            "duration_seconds": round(total_dur, 2),
        })
        print(f"Prepared clip pack {pack_id}: {len(items)} clips, {total_dur:.1f} s")

    us_flat = [c for spk in sorted(us_by_spk) for c in us_by_spk[spk][:5]][:30]
    in_flat = [c for spk in sorted(in_by_spk) for c in in_by_spk[spk][:5]][:30]
    hing_flat = [c for spk in sorted(hing_by_spk) for c in hing_by_spk[spk][:6]][:35]
    save_pack("accent_us_en", "accent_clips", "en", us_flat)
    save_pack("accent_indian_en_aesrc", "accent_clips", "en", in_flat)
    save_pack("accent_indian_en_svarah", "accent_clips", "en", svarah_clips[:35])
    save_pack("codeswitch_hinglish_mucs", "codeswitch_clips", "en-hi", hing_flat)


def main() -> None:
    SUITE_DIR.mkdir(parents=True, exist_ok=True)
    ensure_raw_downloads()

    entries: list[dict] = []
    prepare_ami(entries)
    prepare_earnings21(entries)
    prepare_voxconverse(entries)

    print("Loading accented English, Svarah, and MUCS-Hinglish clips...")
    us_by_spk, in_by_spk = load_accented_clips()
    svarah_clips = load_svarah_clips()
    hing_by_spk = load_hinglish_clips()
    print(f"Loaded US speakers={len(us_by_spk)}, Indian speakers={len(in_by_spk)}, Svarah={len(svarah_clips)}, Hinglish speakers={len(hing_by_spk)}")

    prepare_clip_subsets(us_by_spk, in_by_spk, svarah_clips, hing_by_spk, entries)

    # Composed 6-speaker US + Indian English long meeting (~8 min)
    us_top = sorted(us_by_spk.keys(), key=lambda k: -len(us_by_spk[k]))[:3]
    in_top = sorted(in_by_spk.keys(), key=lambda k: -len(in_by_spk[k]))[:3]
    us_in_pool = {k: us_by_spk[k] for k in us_top}
    for k in in_top:
        us_in_pool[k] = in_by_spk[k]
    m1 = compose_meeting(
        uri="meeting_us_indian_6spk",
        category="accented_long_meeting",
        language="en",
        speaker_clips=us_in_pool,
        target_seconds=480.0,
        overlap_prob=0.14,
        seed=42,
        out_dir=SUITE_DIR / "composed",
        apply_opus=True,
    )
    entries.append(m1)
    print(f"Prepared composed {m1['id']}: {m1['duration_seconds']/60:.1f} min, {m1['num_speakers']} speakers")

    # Composed 5-speaker Hinglish + Indian English + US English code-switched meeting (~7 min)
    hing_top = sorted(hing_by_spk.keys(), key=lambda k: -len(hing_by_spk[k]))[:3]
    cs_pool = {k: hing_by_spk[k] for k in hing_top}
    if in_top:
        cs_pool[in_top[0]] = in_by_spk[in_top[0]]
    if us_top:
        cs_pool[us_top[0]] = us_by_spk[us_top[0]]
    m2 = compose_meeting(
        uri="meeting_hinglish_multilingual_5spk",
        category="codeswitch_long_meeting",
        language="en-hi",
        speaker_clips=cs_pool,
        target_seconds=420.0,
        overlap_prob=0.12,
        seed=77,
        out_dir=SUITE_DIR / "composed",
        apply_opus=True,
    )
    entries.append(m2)
    print(f"Prepared composed {m2['id']}: {m2['duration_seconds']/60:.1f} min, {m2['num_speakers']} speakers")

    prepare_dual_channel_bleed(us_by_spk, in_by_spk, entries)

    manifest_path = SUITE_DIR / "manifest.json"
    manifest_path.write_text(json.dumps(entries, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSuite ready: {len(entries)} items written to {manifest_path}")


if __name__ == "__main__":
    main()
