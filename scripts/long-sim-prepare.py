#!/usr/bin/env python3
"""Prepares multi-hour realistic simulation & stress-test scenarios for Yap's
unified long-session / 24-7 meeting architecture under ~/.cache/yap-meeting-eval/long_sim/
(outside git).

Scenarios built from REAL speech corpora + REAL environmental noise (MUSAN):
  1. earnings_96min_continuous  — 95.6 min (1.6 hr) real unedited 15-speaker Earnings-21 call
  2. workday_4hr_sparse_noise   — 4.0 hr workday (~48 min real AMI speech + 3h 12m silence &
                                  real MUSAN noise traps: HVAC, typing, footsteps, door knocks)
  3. rejoin_host_away_2hr       — 2.0 hr dual-channel call (mic + sys, -15 dB 65 ms bleed,
                                  +50 ppm drift) where participants leave & rejoin 3x AND the
                                  host steps away for 20+ min and returns later
  4. codec_ablation_ami         — 12 min real AMI meeting transcoded via native macOS CoreAudio
                                  (`afconvert`) to Opus 12/16/24k (.caf) & AAC 24/48k (.m4a)
"""

from __future__ import annotations

import io
import json
import math
import random
import subprocess
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any

import numpy as np
import pyarrow.parquet as pq
import soundfile as sf
from huggingface_hub import HfApi, hf_hub_download
from scipy.signal import fftconvolve, resample_poly

CACHE_ROOT = Path.home() / ".cache" / "yap-meeting-eval"
RAW_DIR = CACHE_ROOT / "raw"
SIM_DIR = CACHE_ROOT / "long_sim"
MUSAN_DIR = RAW_DIR / "FluidInference__musan"
SR = 16_000


def decode_audio_bytes(audio_struct: dict) -> np.ndarray:
    raw_bytes = audio_struct.get("bytes")
    if raw_bytes is not None:
        try:
            data, sr = sf.read(io.BytesIO(raw_bytes), dtype="float32")
        except Exception:
            proc = subprocess.run(
                ["ffmpeg", "-v", "error", "-i", "pipe:0", "-ac", "1", "-ar", str(SR), "-f", "f32le", "pipe:1"],
                input=raw_bytes,
                capture_output=True,
                check=True,
            )
            return np.frombuffer(proc.stdout, dtype=np.float32).copy()
    else:
        data, sr = sf.read(audio_struct["path"], dtype="float32")

    if data.ndim > 1:
        data = data.mean(axis=1)
    if sr != SR:
        g = math.gcd(sr, SR)
        data = resample_poly(data, SR // g, sr // g).astype(np.float32)
    return data.astype(np.float32)


def normalize_rms(audio: np.ndarray, target_rms: float = 0.08) -> np.ndarray:
    rms = float(np.sqrt(np.mean(audio ** 2))) if len(audio) else 0.0
    if rms < 1e-6:
        return audio.astype(np.float32)
    gain = min(10.0, target_rms / rms)
    out = audio * gain
    peak = float(np.max(np.abs(out)))
    if peak > 0.92:
        out = out * (0.92 / peak)
    return out.astype(np.float32)


def vad_trim(audio: np.ndarray, threshold_rms: float = 0.012, pad_sec: float = 0.08) -> np.ndarray:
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


def make_room_ir(seed: int = 42, rt60: float = 0.18) -> np.ndarray:
    rng = np.random.default_rng(seed)
    n = int(rt60 * SR)
    t = np.arange(n, dtype=np.float32) / SR
    decay = np.exp(-6.9 * t / rt60)
    ir = rng.standard_normal(n).astype(np.float32) * decay * 0.12
    ir[0] = 1.0
    if n > 120:
        ir[55] += 0.25
        ir[110] += 0.15
    ir /= np.sqrt(np.sum(ir ** 2))
    return ir


def ensure_musan_noise_clips() -> list[tuple[str, np.ndarray]]:
    """Loads curated real MUSAN noise clips (downloading ~15 MB on first run if absent)."""
    MUSAN_DIR.mkdir(parents=True, exist_ok=True)
    existing = sorted((MUSAN_DIR / "noise").rglob("*.wav")) if (MUSAN_DIR / "noise").exists() else []
    if len(existing) < 20:
        print("Downloading curated MUSAN real-world noise clips (~15 MB)...")
        api = HfApi()
        info = api.dataset_info("FluidInference/musan", files_metadata=True)
        all_files = [f.rfilename for f in (info.siblings or [])]
        sb = sorted([f for f in all_files if f.startswith("noise/sound-bible/") and f.endswith(".wav")])[:15]
        fs = sorted([f for f in all_files if f.startswith("noise/free-sound/") and f.endswith(".wav")])[:15]
        for fn in sb + fs:
            target = MUSAN_DIR / fn
            if not target.exists():
                hf_hub_download("FluidInference/musan", filename=fn, repo_type="dataset", local_dir=str(MUSAN_DIR))
        existing = sorted((MUSAN_DIR / "noise").rglob("*.wav"))

    clips: list[tuple[str, np.ndarray]] = []
    for p in existing:
        try:
            data, sr = sf.read(str(p), dtype="float32")
            if data.ndim > 1:
                data = data.mean(axis=1)
            if sr != SR:
                g = math.gcd(sr, SR)
                data = resample_poly(data, SR // g, sr // g).astype(np.float32)
            if len(data) >= SR:
                clips.append((p.stem, data.astype(np.float32)))
        except Exception:
            continue
    print(f"Loaded {len(clips)} real MUSAN noise clips ({sum(len(c)/SR for _, c in clips):.1f} s total)")
    return clips


def render_noise_bed(
    duration_sec: float,
    noise_clips: list[tuple[str, np.ndarray]],
    rng: np.random.Generator,
    base_floor_rms: float = 0.0012,
    burst_count: int = 0,
    burst_rms_range: tuple[float, float] = (0.012, 0.045),
    start_offset_sec: float = 0.0,
) -> tuple[np.ndarray, list[dict[str, Any]]]:
    """Renders realistic quiet room tone + optional real MUSAN environmental noise bursts
    (keyboard typing, footsteps, door knocks, HVAC, traffic) without any speech."""
    n = int(round(duration_sec * SR))
    # Subtle pink-ish room tone (filtered Gaussian noise)
    white = rng.standard_normal(n).astype(np.float32)
    # 1-pole lowpass for realistic room-tone spectrum
    alpha = 0.15
    bed = np.empty_like(white)
    acc = 0.0
    # Vectorized approximation via short FIR
    kernel = np.exp(-np.arange(32, dtype=np.float32) * alpha)
    kernel /= np.sqrt(np.sum(kernel ** 2))
    bed = fftconvolve(white, kernel, mode="same").astype(np.float32)
    bed = normalize_rms(bed, target_rms=base_floor_rms)

    traps: list[dict[str, Any]] = []
    if burst_count > 0 and noise_clips and duration_sec >= 12.0:
        margin = min(4.0, duration_sec * 0.1)
        slots = np.linspace(margin, duration_sec - margin - 4.0, burst_count)
        for slot in slots:
            jitter = float(rng.uniform(-min(3.0, duration_sec * 0.03), min(3.0, duration_sec * 0.03)))
            t0 = max(1.0, min(duration_sec - 5.0, float(slot) + jitter))
            name, clip = noise_clips[int(rng.integers(0, len(noise_clips)))]
            burst_dur = min(float(rng.uniform(2.0, 6.5)), len(clip) / SR, duration_sec - t0 - 0.5)
            if burst_dur < 1.0:
                continue
            b_len = int(round(burst_dur * SR))
            c_start = int(rng.integers(0, max(1, len(clip) - b_len)))
            seg = clip[c_start : c_start + b_len].copy()
            # Cosine fade in/out (50 ms)
            fade = min(int(0.05 * SR), b_len // 4)
            if fade > 1:
                w = 0.5 * (1 - np.cos(np.linspace(0, np.pi, fade, dtype=np.float32)))
                seg[:fade] *= w
                seg[-fade:] *= w[::-1]
            target = float(rng.uniform(*burst_rms_range))
            seg = normalize_rms(seg, target_rms=target)
            s0 = int(round(t0 * SR))
            bed[s0 : s0 + b_len] += seg
            traps.append({
                "noise_clip": name,
                "start": round(start_offset_sec + t0, 2),
                "end": round(start_offset_sec + t0 + burst_dur, 2),
                "rms": round(target, 4),
            })
    return bed, traps


# ---------------------------------------------------------------- Scenario 1: Real 96-min Continuous Call

def prepare_earnings_96min(entries: list[dict]) -> None:
    path = RAW_DIR / "argmaxinc__earnings21/data/test-00000-of-00019.parquet"
    if not path.exists():
        print(f"Skipping earnings_96min_continuous: missing {path}")
        return
    meta = pq.read_table(path, columns=["timestamps_end", "speakers"])
    best_i = max(range(len(meta)), key=lambda i: max(meta["timestamps_end"][i].as_py() or [0.0]))
    table = pq.read_table(path)
    row = {c: table[c][best_i].as_py() for c in table.column_names}

    uri = "earnings_96min_continuous"
    out_dir = SIM_DIR / uri
    wav_path = out_dir / f"{uri}.wav"
    rttm_path = out_dir / f"{uri}.rttm"
    ref_path = out_dir / f"{uri}.ref.json"

    audio = decode_audio_bytes(row["audio"])
    dur = write_wav_16k(wav_path, audio)

    starts = row["timestamps_start"]
    ends = row["timestamps_end"]
    seg_speakers = row["speakers"]
    words = row["transcript"]
    word_speakers = row["word_speakers"]

    rttm_segs = [
        (f"SPK_{spk}", float(s), float(e))
        for s, e, spk in zip(starts, ends, seg_speakers)
        if float(e) > float(s)
    ]
    write_rttm(rttm_path, uri, rttm_segs)

    # Identify real speakers who disappear for >= 5 minutes and return later (natural rejoin test!)
    spk_spans: dict[str, list[tuple[float, float]]] = defaultdict(list)
    for spk, s, e in sorted(rttm_segs, key=lambda x: x[1]):
        spk_spans[spk].append((s, e))
    natural_rejoins = []
    for spk, spans in sorted(spk_spans.items()):
        for a, b in zip(spans, spans[1:]):
            gap = b[0] - a[1]
            if gap >= 300.0:
                natural_rejoins.append({
                    "speaker": spk,
                    "left_at": round(a[1], 1),
                    "returned_at": round(b[0], 1),
                    "gap_seconds": round(gap, 1),
                })

    ref_turns = []
    cur_spk = None
    cur_words: list[str] = []
    for w, spk in zip(words, word_speakers):
        s = f"SPK_{spk}"
        if cur_spk is not None and s != cur_spk:
            ref_turns.append({"speaker": cur_spk, "text": " ".join(cur_words)})
            cur_words = []
        cur_spk = s
        cur_words.append(str(w))
    if cur_spk is not None and cur_words:
        ref_turns.append({"speaker": cur_spk, "text": " ".join(cur_words)})

    ref_path.write_text(
        json.dumps(
            {
                "id": uri,
                "duration": round(dur, 2),
                "speech_duration": round(sum(e - s for _, s, e in rttm_segs), 2),
                "natural_rejoins": natural_rejoins,
                "turns": ref_turns,
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    entries.append({
        "id": uri,
        "category": "continuous_marathon",
        "wav": str(wav_path),
        "rttm": str(rttm_path),
        "ref_json": str(ref_path),
        "duration_seconds": round(dur, 2),
        "num_speakers": len(set(seg_speakers)),
        "natural_rejoin_count": len(natural_rejoins),
    })
    print(
        f"Prepared {uri}: {dur/60:.1f} min, {len(set(seg_speakers))} speakers, "
        f"{len(words)} words, {len(natural_rejoins)} natural >=5m speaker rejoins"
    )


# ---------------------------------------------------------------- Scenario 2: 4-Hour Sparse Workday + Real Noise

def _load_ami_row(row_idx: int) -> tuple[np.ndarray, list[tuple[str, float, float]], list[dict], str]:
    path = RAW_DIR / "diarizers-community__ami_ihm_with_transcripts/data/test-00000-of-00003.parquet"
    table = pq.read_table(path)
    row = {c: table[c][row_idx].as_py() for c in table.column_names}
    audio = decode_audio_bytes(row["audio"])
    name = str(row["file_name"])
    segs = []
    turns = []
    for s, e, spk, txt in zip(row["timestamps_start"], row["timestamps_end"], row["speakers"], row["transcripts"]):
        s_f, e_f = float(s), float(e)
        if e_f <= s_f:
            continue
        spk_id = f"{name}_{spk}"
        segs.append((spk_id, s_f, e_f))
        t = str(txt).strip()
        if t:
            turns.append({"speaker": spk_id, "start": s_f, "end": e_f, "text": t})
    return audio, segs, turns, name


def _slice_ami_segment(
    audio: np.ndarray,
    segs: list[tuple[str, float, float]],
    turns: list[dict],
    t_start: float,
    t_end: float,
    dest_offset: float,
) -> tuple[np.ndarray, list[tuple[str, float, float]], list[dict]]:
    s0 = max(0, int(round(t_start * SR)))
    s1 = min(len(audio), int(round(t_end * SR)))
    clip = audio[s0:s1].copy()
    # Gentle 50 ms edge fade so splice is click-free
    fade = min(int(0.05 * SR), len(clip) // 4)
    if fade > 1:
        w = 0.5 * (1 - np.cos(np.linspace(0, np.pi, fade, dtype=np.float32)))
        clip[:fade] *= w
        clip[-fade:] *= w[::-1]

    out_segs = []
    for spk, a, b in segs:
        ca, cb = max(a, t_start), min(b, t_end)
        if cb - ca >= 0.05:
            out_segs.append((spk, dest_offset + (ca - t_start), dest_offset + (cb - t_start)))
    out_turns = []
    for tr in turns:
        mid = 0.5 * (tr["start"] + tr["end"])
        if t_start <= mid <= t_end:
            out_turns.append({
                "speaker": tr["speaker"],
                "start": round(dest_offset + max(0.0, tr["start"] - t_start), 3),
                "end": round(dest_offset + min(t_end - t_start, tr["end"] - t_start), 3),
                "text": tr["text"],
            })
    return clip, out_segs, out_turns


def prepare_workday_4hr_sparse_noise(
    noise_clips: list[tuple[str, np.ndarray]], entries: list[dict]
) -> None:
    """4.0-hour realistic workday: ~44 min real AMI speech across 3 episodes (with a 90 s mid-episode
    thinking pause AND a 30 min break before the same speakers reconvene) + ~3h 16m quiet room tone
    and real MUSAN environmental noise bursts (keyboard, footsteps, door knocks, traffic, HVAC)."""
    ami_path = RAW_DIR / "diarizers-community__ami_ihm_with_transcripts/data/test-00000-of-00003.parquet"
    if not ami_path.exists():
        print(f"Skipping workday_4hr_sparse_noise: missing {ami_path}")
        return

    rng = np.random.default_rng(101)
    a0, segs0, turns0, name0 = _load_ami_row(0)  # ~30 min, 4 speakers
    a1, segs1, turns1, name1 = _load_ami_row(2)  # ~39 min, 4 different speakers

    uri = "workday_4hr_sparse_noise"
    out_dir = SIM_DIR / uri
    wav_path = out_dir / f"{uri}.wav"
    rttm_path = out_dir / f"{uri}.rttm"
    ref_path = out_dir / f"{uri}.ref.json"

    # Build timeline sequentially (written in streaming chunks directly to WAV to keep RAM low!)
    # Block plan: (kind, duration_or_tuple, metadata)
    plan = [
        ("noise", 300.0, {"bursts": 3, "label": "morning_idle"}),               # 0:00 - 0:05 (5m idle)
        ("ami0", (60.0, 780.0), {"episode": "EP_1", "slice_group": "ep1"}),     # 0:05 - 0:17 (12m speech, group A)
        ("noise", 1800.0, {"bursts": 14, "label": "coding_break_30m"}),         # 0:17 - 0:47 (30m silence+MUSAN noise)
        ("ami0", (780.0, 1320.0), {"episode": "EP_2", "slice_group": "ep2a"}),  # 0:47 - 0:56 (9m speech, SAME group A!)
        ("noise", 90.0, {"bursts": 1, "label": "mid_meeting_pause_90s"}),       # 0:56 - 0:57:30 (90s pause inside EP_2!)
        ("ami0", (1320.0, 1740.0), {"episode": "EP_2", "slice_group": "ep2b"}), # 0:57:30 - 1:04:30 (7m speech, EP_2 cont.)
        ("noise", 3600.0, {"bursts": 24, "label": "lunch_focus_60m"}),          # 1:04:30 - 2:04:30 (60m silence+noise)
        ("ami1", (120.0, 1080.0), {"episode": "EP_3", "slice_group": "ep3"}),   # 2:04:30 - 2:20:30 (16m speech, NEW group B)
        ("noise", 5970.0, {"bursts": 30, "label": "afternoon_quiet_99m"}),      # 2:20:30 - 4:00:00 (99.5m silence+noise)
    ]

    out_dir.mkdir(parents=True, exist_ok=True)
    all_segs: list[tuple[str, float, float]] = []
    all_turns: list[dict] = []
    all_traps: list[dict] = []
    expected_episodes: dict[str, dict[str, Any]] = {}
    cursor = 0.0
    speech_wall_sec = 0.0

    with sf.SoundFile(str(wav_path), mode="w", samplerate=SR, channels=1, subtype="PCM_16") as wf:
        for kind, spec, meta in plan:
            if kind == "noise":
                dur_s = float(spec)
                # Render in <= 600 s chunks so generator RAM stays tiny
                rem = dur_s
                n_bursts_total = int(meta["bursts"])
                chunk_idx = 0
                n_chunks = max(1, int(math.ceil(dur_s / 600.0)))
                while rem > 0.01:
                    step = min(600.0, rem)
                    b_here = n_bursts_total // n_chunks + (1 if chunk_idx < (n_bursts_total % n_chunks) else 0)
                    bed, traps = render_noise_bed(
                        step, noise_clips, rng,
                        base_floor_rms=0.0012, burst_count=b_here,
                        burst_rms_range=(0.010, 0.040), start_offset_sec=cursor,
                    )
                    wf.write(np.clip(bed, -0.99, 0.99))
                    all_traps.extend(traps)
                    cursor += len(bed) / SR
                    rem -= step
                    chunk_idx += 1
            else:
                t0, t1 = spec
                src_a, src_s, src_t = (a0, segs0, turns0) if kind == "ami0" else (a1, segs1, turns1)
                clip, segs, turns = _slice_ami_segment(src_a, src_s, src_t, t0, t1, dest_offset=cursor)
                # Mix subtle consistent room tone underneath so speech-to-silence transition is realistic
                bed, _ = render_noise_bed(len(clip) / SR, noise_clips, rng, base_floor_rms=0.0012, burst_count=0)
                if len(bed) >= len(clip):
                    clip = clip + bed[: len(clip)]
                wf.write(np.clip(clip, -0.99, 0.99))
                ep_end = cursor + len(clip) / SR
                ep_id = meta["episode"]
                if ep_id not in expected_episodes:
                    expected_episodes[ep_id] = {"id": ep_id, "start": round(cursor, 2), "end": round(ep_end, 2)}
                else:
                    expected_episodes[ep_id]["end"] = round(ep_end, 2)
                all_segs.extend(segs)
                all_turns.extend(turns)
                speech_wall_sec += len(clip) / SR
                cursor = ep_end

    write_rttm(rttm_path, uri, all_segs)
    ref_path.write_text(
        json.dumps(
            {
                "id": uri,
                "duration": round(cursor, 2),
                "active_speech_block_seconds": round(speech_wall_sec, 2),
                "silence_noise_seconds": round(cursor - speech_wall_sec, 2),
                "expected_episodes": list(expected_episodes.values()),
                "noise_traps": all_traps,
                "rejoin_group": {
                    "speakers": sorted({s for s, _, _ in all_segs if s.startswith(name0)}),
                    "first_episode": expected_episodes["EP_1"],
                    "return_episode": expected_episodes["EP_2"],
                },
                "turns": all_turns,
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    entries.append({
        "id": uri,
        "category": "workday_sparse_noise",
        "wav": str(wav_path),
        "rttm": str(rttm_path),
        "ref_json": str(ref_path),
        "duration_seconds": round(cursor, 2),
        "speech_seconds": round(speech_wall_sec, 2),
        "num_speakers": len({s for s, _, _ in all_segs}),
        "noise_trap_count": len(all_traps),
    })
    print(
        f"Prepared {uri}: {cursor/60:.1f} min total ({speech_wall_sec/60:.1f} min speech + "
        f"{(cursor-speech_wall_sec)/60:.1f} min silence/MUSAN noise, {len(all_traps)} noise traps)"
    )


# ---------------------------------------------------------------- Scenario 3: 2-Hour Dual-Channel Rejoin & Host-Away Call

def _load_accented_speaker_pools() -> dict[str, list[dict]]:
    pools: dict[str, list[dict]] = defaultdict(list)
    for fname in ["data/test-00000-of-00004.parquet", "data/test-00002-of-00004.parquet"]:
        p = RAW_DIR / "pengyizhou__accented_english" / fname
        if not p.exists():
            continue
        table = pq.read_table(p)
        for i in range(len(table)):
            spk = str(table["speaker"][i].as_py())
            txt = str(table["transcription"][i].as_py()).strip()
            if len(txt.split()) < 3:
                continue
            if len(pools[spk]) >= 140:
                continue
            audio = vad_trim(decode_audio_bytes(table["audio"][i].as_py()))
            if len(audio) < int(0.8 * SR):
                continue
            pools[spk].append({"audio": audio, "text": txt})
    return pools


def prepare_rejoin_host_away_2hr(
    noise_clips: list[tuple[str, np.ndarray]], entries: list[dict]
) -> None:
    """2.0-hour dual-channel call (`mic.wav` + `sys.wav`) testing:
    - Participants leaving and rejoining 3 times across 2 hours (`SPK_B`, `SPK_C`, `SPK_D`)
    - Host (`YOU`) leaving for 20 minutes mid-call while remote participants keep talking
      (with -15 dB 65 ms speaker bleed still hitting the laptop mic!)
    - Host returning 32 minutes later (after a 12-min silent break)
    - +50 ppm hardware clock drift & real MUSAN ambient room noise.
    """
    pools = _load_accented_speaker_pools()
    top_spks = sorted(pools.keys(), key=lambda k: -len(pools[k]))[:5]
    if len(top_spks) < 5:
        print(f"Skipping rejoin_host_away_2hr: need >=5 accented speakers, found {len(top_spks)}")
        return

    role_map = {
        "YOU": pools[top_spks[0]],
        "SPK_A": pools[top_spks[1]],
        "SPK_B": pools[top_spks[2]],
        "SPK_C": pools[top_spks[3]],
        "SPK_D": pools[top_spks[4]],
    }
    rng_py = random.Random(2026)
    rng_np = np.random.default_rng(2026)
    clip_idx = {k: 0 for k in role_map}
    ir = make_room_ir(seed=99, rt60=0.18)

    def next_clip(role: str) -> dict:
        arr = role_map[role]
        item = arr[clip_idx[role] % len(arr)]
        clip_idx[role] += 1
        return item

    # Timeline phases (total = 120 min = 7200 s)
    phases = [
        # (name, duration_s, active_speakers, host_present, noise_bursts)
        ("phase1_all_present",      10 * 60.0, ["YOU", "SPK_A", "SPK_B", "SPK_C"], True,  0),
        ("phase2_spkB_left",         5 * 60.0, ["YOU", "SPK_A", "SPK_C"],          True,  0),
        ("phase3a_host_away_noB",    8 * 60.0, ["SPK_A", "SPK_C"],                 False, 2),
        ("phase3b_host_away_B_back", 10 * 60.0, ["SPK_A", "SPK_B", "SPK_C"],       False, 2),
        ("phase4_silent_break_12m", 12 * 60.0, [],                                 False, 6),
        ("phase5_host_back_D_joins", 14 * 60.0, ["YOU", "SPK_A", "SPK_C", "SPK_D"], True, 0),
        ("phase6_long_idle_35m",    35 * 60.0, [],                                 False, 16),
        ("phase7_B_rejoins_3rd",    16 * 60.0, ["YOU", "SPK_A", "SPK_B", "SPK_D"], True,  0),
        ("phase8_tail_quiet_10m",   10 * 60.0, [],                                 False, 4),
    ]

    total_sec = sum(p[1] for p in phases)
    n_total = int(round(total_sec * SR))
    mic = np.zeros(n_total, dtype=np.float32)
    sys_buf = np.zeros(n_total, dtype=np.float32)

    turns: list[dict[str, Any]] = []
    phase_meta: list[dict[str, Any]] = []
    host_away_spans: list[dict[str, float]] = []
    noise_traps: list[dict[str, Any]] = []

    cursor = 0.0
    for pname, pdur, active_spks, host_present, n_bursts in phases:
        p_start = cursor
        p_end = cursor + pdur
        phase_meta.append({
            "name": pname,
            "start": round(p_start, 2),
            "end": round(p_end, 2),
            "active_speakers": active_spks,
            "host_present": host_present,
        })
        if not host_present and active_spks:
            host_away_spans.append({"start": round(p_start, 2), "end": round(p_end, 2)})

        # Lay down room tone + optional MUSAN bursts on mic during this phase
        bed, traps = render_noise_bed(
            pdur, noise_clips, rng_np,
            base_floor_rms=0.0018,
            burst_count=n_bursts,
            burst_rms_range=(0.010, 0.035),
            start_offset_sec=p_start,
        )
        ps0 = int(round(p_start * SR))
        ps1 = min(n_total, ps0 + len(bed))
        mic[ps0:ps1] += bed[: ps1 - ps0]
        noise_traps.extend(traps)

        if active_spks:
            t = p_start + 1.0
            last_spk = None
            while t < p_end - 3.0:
                choices = [s for s in active_spks if s != last_spk] or active_spks
                spk = rng_py.choice(choices)
                clip = next_clip(spk)
                seg = normalize_rms(clip["audio"], target_rms=0.085)
                dur = len(seg) / SR
                if t + dur > p_end - 0.5:
                    break
                # 12% realistic conversational overlap
                if last_spk is not None and spk != last_spk and rng_py.random() < 0.12:
                    ov = min(rng_py.uniform(0.25, 0.65), dur * 0.35)
                    t0 = max(p_start + 0.5, t - ov)
                else:
                    t0 = t + rng_py.uniform(0.20, 0.90)
                if t0 + dur > p_end - 0.5:
                    break
                s0 = int(round(t0 * SR))
                s1 = min(n_total, s0 + len(seg))
                if spk == "YOU":
                    mic[s0:s1] += seg[: s1 - s0]
                else:
                    sys_buf[s0:s1] += seg[: s1 - s0]
                turns.append({
                    "speaker": spk,
                    "channel": "mic" if spk == "YOU" else "system",
                    "phase": pname,
                    "start": round(t0, 3),
                    "end": round(t0 + (s1 - s0) / SR, 3),
                    "text": clip["text"],
                })
                t = max(t, t0 + dur)
                last_spk = spk
        cursor = p_end

    # Add subtle floor to system audio & -15 dB (0.178) 65 ms delayed room-filtered bleed onto mic
    sys_buf += rng_np.standard_normal(n_total).astype(np.float32) * 0.0010
    delay_samples = int(round(0.065 * SR))
    bleed = fftconvolve(sys_buf, ir, mode="full")[:n_total].astype(np.float32) * 0.178
    mic[delay_samples:] += bleed[: n_total - delay_samples]

    # Simulate +50 ppm hardware clock drift on mic stream
    drifted_len = int(round(n_total * (1.0 + 50e-6)))
    x_old = np.linspace(0, n_total - 1, n_total, dtype=np.float64)
    x_new = np.linspace(0, n_total - 1, drifted_len, dtype=np.float64)
    mic_drifted = np.interp(x_new, x_old, mic).astype(np.float32)

    uri = "rejoin_host_away_2hr"
    out_dir = SIM_DIR / uri
    mic_path = out_dir / f"{uri}.mic.wav"
    sys_path = out_dir / f"{uri}.sys.wav"
    rttm_path = out_dir / f"{uri}.rttm"
    ref_path = out_dir / f"{uri}.ref.json"

    dur_sys = write_wav_16k(sys_path, sys_buf)
    write_wav_16k(mic_path, mic_drifted)
    write_rttm(rttm_path, uri, [(t["speaker"], t["start"], t["end"]) for t in turns])

    # Track exact rejoin appearances per speaker across phases
    appearances: dict[str, list[str]] = defaultdict(list)
    for pm in phase_meta:
        for s in pm["active_speakers"]:
            appearances[s].append(pm["name"])

    ref_path.write_text(
        json.dumps(
            {
                "id": uri,
                "duration": round(dur_sys, 2),
                "bleed_db": -15.0,
                "bleed_delay_ms": 65.0,
                "mic_drift_ppm": 50.0,
                "phases": phase_meta,
                "host_away_spans": host_away_spans,
                "speaker_phase_appearances": dict(appearances),
                "noise_traps": noise_traps,
                "turns": turns,
            },
            indent=2,
        ),
        encoding="utf-8",
    )
    entries.append({
        "id": uri,
        "category": "dual_channel_rejoin_host_away",
        "wav": str(sys_path),
        "mic_wav": str(mic_path),
        "sys_wav": str(sys_path),
        "rttm": str(rttm_path),
        "ref_json": str(ref_path),
        "duration_seconds": round(dur_sys, 2),
        "num_speakers": 5,
        "host_away_minutes": round(sum(s["end"] - s["start"] for s in host_away_spans) / 60.0, 1),
    })
    print(
        f"Prepared {uri}: {dur_sys/60:.1f} min dual-channel, 5 speakers (YOU + 4 remote), "
        f"{len(turns)} turns, host away {sum(s['end']-s['start'] for s in host_away_spans)/60:.1f} min"
    )


# ---------------------------------------------------------------- Scenario 4: Native CoreAudio Codec Ablation

def prepare_codec_ablation(entries: list[dict]) -> None:
    """Exports a real 12-min AMI meeting slice in PCM16 WAV + native macOS CoreAudio Opus/AAC
    bitrates so we can measure exact WER/cpWER/DER/size trade-offs of Tier 2 compression."""
    ami_path = RAW_DIR / "diarizers-community__ami_ihm_with_transcripts/data/test-00000-of-00003.parquet"
    if not ami_path.exists():
        return
    a0, segs0, turns0, _ = _load_ami_row(1)  # ami_TS3003a (~25 min)
    clip, segs, turns = _slice_ami_segment(a0, segs0, turns0, 60.0, 780.0, dest_offset=0.0)

    uri = "codec_ablation_ami_12m"
    out_dir = SIM_DIR / uri
    wav_path = out_dir / f"{uri}.pcm16.wav"
    rttm_path = out_dir / f"{uri}.rttm"
    ref_path = out_dir / f"{uri}.ref.json"

    dur = write_wav_16k(wav_path, clip)
    write_rttm(rttm_path, uri, segs)
    ref_path.write_text(json.dumps({"id": uri, "duration": round(dur, 2), "turns": turns}, indent=2), encoding="utf-8")

    variants = [
        {"name": "pcm16_wav", "ext": "wav", "path": str(wav_path), "bitrate_kbps": 256, "bytes": wav_path.stat().st_size},
    ]

    # Native macOS CoreAudio `afconvert` encodings (exact same AudioToolbox codecs used by Swift AVAudioFile)
    codec_specs = [
        ("opus_12k_caf", "caf", ["afconvert", "-f", "caff", "-d", "opus@16000", "-b", "12000"]),
        ("opus_16k_caf", "caf", ["afconvert", "-f", "caff", "-d", "opus@16000", "-b", "16000"]),
        ("opus_24k_caf", "caf", ["afconvert", "-f", "caff", "-d", "opus@16000", "-b", "24000"]),
        ("aac_24k_m4a",  "m4a", ["afconvert", "-f", "m4af", "-d", "aac@16000",  "-b", "24000"]),
        ("aac_48k_m4a",  "m4a", ["afconvert", "-f", "m4af", "-d", "aac@16000",  "-b", "48000"]),
    ]

    for cname, ext, cmd in codec_specs:
        enc_path = out_dir / f"{uri}.{cname}.{ext}"
        dec_wav = out_dir / f"{uri}.{cname}.decoded.wav"
        try:
            subprocess.run(cmd + [str(wav_path), str(enc_path)], check=True, capture_output=True)
            # Decode back to 16k PCM WAV via afconvert so yap-helper can re-transcribe compressed archive
            subprocess.run(
                ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(enc_path), str(dec_wav)],
                check=True,
                capture_output=True,
            )
            enc_bytes = enc_path.stat().st_size
            variants.append({
                "name": cname,
                "ext": ext,
                "encoded_path": str(enc_path),
                "path": str(dec_wav),
                "bytes": enc_bytes,
                "mb_per_hour": round((enc_bytes / dur) * 3600.0 / 1e6, 2),
                "ratio_vs_wav": round(wav_path.stat().st_size / max(1, enc_bytes), 1),
            })
        except subprocess.CalledProcessError as e:
            print(f"  WARN: {cname} failed: {e.stderr.decode(errors='ignore')[:200]}")

    entries.append({
        "id": uri,
        "category": "codec_ablation",
        "wav": str(wav_path),
        "rttm": str(rttm_path),
        "ref_json": str(ref_path),
        "duration_seconds": round(dur, 2),
        "num_speakers": len({s for s, _, _ in segs}),
        "variants": variants,
    })
    summary = ", ".join(
        f"{v['name']}={v.get('mb_per_hour', round(v['bytes']/dur*3600/1e6, 1))}MB/hr"
        for v in variants
    )
    print(f"Prepared {uri} ({dur/60:.1f} min): {summary}")


def main() -> None:
    SIM_DIR.mkdir(parents=True, exist_ok=True)
    noise_clips = ensure_musan_noise_clips()

    entries: list[dict] = []
    prepare_earnings_96min(entries)
    prepare_workday_4hr_sparse_noise(noise_clips, entries)
    prepare_rejoin_host_away_2hr(noise_clips, entries)
    prepare_codec_ablation(entries)

    manifest_path = SIM_DIR / "manifest.json"
    manifest_path.write_text(json.dumps(entries, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nLong-session simulation suite ready: {len(entries)} scenarios -> {manifest_path}")


if __name__ == "__main__":
    main()
