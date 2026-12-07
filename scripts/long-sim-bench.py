#!/usr/bin/env python3
"""Unified Long-Session & 24/7 Meeting Simulator + A/B Benchmark Harness for Yap.

Runs Yap's real compiled `yap-helper` binary head-to-head in:
  1. `baseline_offline` — Current full-session offline pipeline (`meeting-bench` on full audio)
  2. `unified_sliced`   — Proposed unified streaming-slice engine:
       * Two-stage VAD (300-3400 Hz adaptive DSP pre-gate + 256 ms voice confirmation)
       * 3.0 s RAM pre-roll (zero clipped first syllables)
       * Silence-triggered incremental slice cuts (T_slice_silence, default 35 s)
       * Bounded rolling windows (10-12 min soft/hard cap with 25 s overlap)
       * Two-timer episode grouping (T_episode_gap, default 240 s)
       * Cross-slice speaker stitching (Overlap Hungarian + WeSpeaker centroid + cannot-link)
       * Native CoreAudio Tier 2 transcoding (`afconvert` Opus 16k .caf & AAC 24k .m4a)
         + immediate Tier 1 hot WAV deletion
  3. `codec_ablation`   — Quality & size benchmark across PCM16 WAV, Opus 12/16/24k, AAC 24/48k

Measures:
  - Accuracy: WER, cpWER, Attribution Cost, DER (0s & 0.25s), JER, Speaker Count
  - Long-Session / Rejoin: Rejoin Speaker ID Preservation %, Host-Away False "YOU" Words,
    Host-Return Recall, Noise-Trap False Wakes & Hallucinated Words, First-Word Clip Rate
  - Resources: Peak RAM (MB), Stop-to-Ready Wait (s), Total Proc Time, Raw vs Skipped vs
    Opus/AAC Disk Usage (MB), and Days-per-2GB retention estimate.
"""

from __future__ import annotations

import argparse
import gzip
import json
import math
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np
import soundfile as sf
from scipy.optimize import linear_sum_assignment
from scipy.signal import butter, sosfilt

# Reuse exact scoring functions from Yap's existing meeting benchmark harness
sys.path.insert(0, str(Path(__file__).resolve().parent))
import importlib.util

_bench_spec = importlib.util.spec_from_file_location(
    "meeting_eval_bench", Path(__file__).resolve().parent / "meeting-eval-bench.py"
)
assert _bench_spec and _bench_spec.loader
MEB = importlib.util.module_from_spec(_bench_spec)
_bench_spec.loader.exec_module(MEB)

CACHE_ROOT = Path.home() / ".cache" / "yap-meeting-eval"
SIM_DIR = CACHE_ROOT / "long_sim"
RESULTS_DIR = CACHE_ROOT / "results"
SIM_MANIFEST = SIM_DIR / "manifest.json"
DEFAULT_YAP_HELPER = Path.home() / "Library/Caches/yap/build/release/yap-helper"
SR = 16_000


# ---------------------------------------------------------------- Two-Stage Streaming VAD + Pre-Roll

@dataclass
class SliceSpec:
    index: int
    episode_index: int
    start_sec: float          # Wall-clock start of the slice audio (including pre-roll or overlap)
    end_sec: float            # Wall-clock end of the slice audio
    overlap_prefix_sec: float # Leading seconds shared with previous slice (0 for silence-triggered)
    trigger: str              # "silence" | "rolling_pause" | "rolling_hard" | "eof"
    confirmed_speech_sec: float
    mic_wav: Path | None = None
    sys_wav: Path | None = None
    mono_wav: Path | None = None


@dataclass
class VADSimStats:
    total_wall_sec: float = 0.0
    stage1_woke_sec: float = 0.0
    stage2_speech_sec: float = 0.0
    written_hot_audio_sec: float = 0.0
    discarded_short_bursts: int = 0
    slice_count: int = 0
    episode_count: int = 0


class StreamingTwoStageVAD:
    """Simulates Yap's proposed two-stage streaming VAD in exact 256 ms (4096-sample) ticks,
    mirroring FluidAudio.VadManager chunk framing."""

    CHUNK_SAMPLES = 4096  # 256 ms @ 16 kHz
    SUBFRAME = 320        # 20 ms @ 16 kHz

    def __init__(self, sr: int = SR, two_stage: bool = True) -> None:
        self.sr = sr
        self.two_stage = two_stage
        # 300-3400 Hz voice-band bandpass filter (matches telephone/speech formant band)
        self.bp_sos = butter(2, [300.0, 3400.0], btype="bandpass", fs=sr, output="sos")
        self.noise_floor = 0.0025
        self.stage1_cooldown = 0.0

    def analyze_chunk(self, chunk: np.ndarray) -> tuple[bool, bool, float]:
        """Returns (stage1_awake, is_speech, speech_score) for one 256 ms chunk."""
        if len(chunk) < self.SUBFRAME:
            return False, False, 0.0

        bp = sosfilt(self.bp_sos, chunk).astype(np.float32)
        n_sub = len(chunk) // self.SUBFRAME
        sub_full = chunk[: n_sub * self.SUBFRAME].reshape(n_sub, self.SUBFRAME)
        sub_bp = bp[: n_sub * self.SUBFRAME].reshape(n_sub, self.SUBFRAME)

        full_rms = np.sqrt(np.mean(sub_full ** 2, axis=1) + 1e-12)
        bp_rms = np.sqrt(np.mean(sub_bp ** 2, axis=1) + 1e-12)

        chunk_full_rms = float(np.sqrt(np.mean(chunk ** 2) + 1e-12))
        chunk_bp_rms = float(np.sqrt(np.mean(bp ** 2) + 1e-12))
        voice_ratio = chunk_bp_rms / max(chunk_full_rms, 1e-6)

        # Asymmetric adaptive noise floor update on low-energy chunks
        p25_bp = float(np.percentile(bp_rms, 25))
        if p25_bp < self.noise_floor * 1.8:
            self.noise_floor = self.noise_floor * 0.94 + p25_bp * 0.06
        else:
            self.noise_floor = min(0.012, self.noise_floor * 1.002)
        self.noise_floor = max(0.0012, min(0.012, self.noise_floor))

        # Stage 1: Fast vDSP pre-gate
        s1_thr = max(self.noise_floor * 2.4, 0.0055)
        s1_hit = (float(np.max(bp_rms)) >= s1_thr) and (voice_ratio >= 0.42)
        if s1_hit:
            self.stage1_cooldown = 5.0
        else:
            self.stage1_cooldown = max(0.0, self.stage1_cooldown - (len(chunk) / self.sr))

        stage1_awake = s1_hit or (self.stage1_cooldown > 0.0)
        if not stage1_awake:
            return False, False, 0.0

        if not self.two_stage:
            return True, s1_hit, 1.0 if s1_hit else 0.0

        # Stage 2: Speech vs non-speech discrimination (harmonicity / spectral flatness + ZCR +
        # syllable-scale envelope structure). Rejects steady fans, hiss, rain, and isolated clicks.
        active_subs = bp_rms >= max(self.noise_floor * 2.2, 0.005)
        active_frac = float(np.mean(active_subs))
        if active_frac < 0.25:
            return True, False, 0.1

        # Spectral flatness in 300-3400 Hz (voiced speech has tonal harmonics -> low flatness < 0.35;
        # broadband noise/rain/hiss/typing has higher flatness)
        win = chunk * np.hanning(len(chunk)).astype(np.float32)
        spec = np.abs(np.fft.rfft(win)) ** 2 + 1e-12
        freqs = np.fft.rfftfreq(len(chunk), d=1.0 / self.sr)
        vb = spec[(freqs >= 300.0) & (freqs <= 3400.0)]
        flatness = float(np.exp(np.mean(np.log(vb))) / np.mean(vb))

        # Low-to-mid voice band energy ratio (speech concentrates energy in 300-1800 Hz formants)
        f_lo = float(np.sum(spec[(freqs >= 150.0) & (freqs <= 1800.0)]))
        f_hi = float(np.sum(spec[(freqs > 3400.0) & (freqs <= 7800.0)]))
        formant_ratio = f_lo / max(f_lo + f_hi, 1e-12)

        # Zero-crossing rate on voice band (vowels ~0.04-0.25; high-freq clicks/hiss >0.35)
        zcr = float(np.mean(bp[:-1] * bp[1:] < 0))

        # Temporal modulation (speech varies across 20ms frames; steady machinery is flat)
        mod_cv = float(np.std(bp_rms) / max(np.mean(bp_rms), 1e-6))

        score = 0.0
        if flatness < 0.32:
            score += 0.38
        elif flatness < 0.45:
            score += 0.18
        if formant_ratio >= 0.62:
            score += 0.28
        elif formant_ratio >= 0.48:
            score += 0.14
        if 0.03 <= zcr <= 0.32:
            score += 0.18
        if 0.15 <= mod_cv <= 1.65:
            score += 0.16

        # Require both reasonable level and speech-like spectral profile
        is_speech = (score >= 0.62) and (chunk_bp_rms >= max(self.noise_floor * 2.0, 0.005))
        return True, is_speech, round(score, 3)


def segment_stream_into_slices(
    mono_or_sys_path: Path,
    mic_path: Path | None,
    work_dir: Path,
    silence_timeout_sec: float = 35.0,
    episode_gap_sec: float = 240.0,
    soft_max_slice_sec: float = 600.0,
    hard_max_slice_sec: float = 720.0,
    overlap_sec: float = 25.0,
    pre_roll_sec: float = 3.0,
    min_slice_speech_sec: float = 1.2,
    two_stage_vad: bool = True,
) -> tuple[list[SliceSpec], VADSimStats]:
    """Streams an arbitrarily long audio file (single- or dual-channel) in 256 ms blocks through
    the Two-Stage VAD + 3.0 s RAM pre-roll + Two-Timer Slice/Episode state machine, writing ONLY
    active Tier 1 hot slice WAVs to `work_dir`."""
    dual = mic_path is not None
    sf_primary = sf.SoundFile(str(mono_or_sys_path), mode="r")
    sf_mic = sf.SoundFile(str(mic_path), mode="r") if dual else None

    chunk_n = StreamingTwoStageVAD.CHUNK_SAMPLES
    chunk_dur = chunk_n / SR
    pre_roll_chunks = max(1, int(math.ceil(pre_roll_sec / chunk_dur)))
    overlap_chunks = max(1, int(math.ceil(overlap_sec / chunk_dur)))

    vad_primary = StreamingTwoStageVAD(SR, two_stage=two_stage_vad)
    vad_mic = StreamingTwoStageVAD(SR, two_stage=two_stage_vad) if dual else None

    stats = VADSimStats()
    slices: list[SliceSpec] = []

    # Fixed-capacity RAM pre-roll buffers (Tier 0)
    pre_primary: list[np.ndarray] = []
    pre_mic: list[np.ndarray] = []

    # Active slice RAM accumulator (simulating Hot Slice WAV writer; flushed to disk on seal)
    state = "IDLE"  # IDLE | ACTIVE
    onset_streak = 0
    silence_run_sec = 0.0
    slice_confirmed_speech = 0.0
    slice_start_sec = 0.0
    slice_overlap_prefix = 0.0
    buf_primary: list[np.ndarray] = []
    buf_mic: list[np.ndarray] = []

    episode_idx = 0
    last_speech_end_sec: float | None = None
    cursor_sec = 0.0

    def seal_slice(trigger: str, keep_rolling_tail: bool) -> None:
        nonlocal state, buf_primary, buf_mic, slice_confirmed_speech, slice_start_sec
        nonlocal slice_overlap_prefix, silence_run_sec, episode_idx, last_speech_end_sec

        if not buf_primary:
            state = "IDLE"
            return

        # Trim excess trailing silence beyond 1.5 s on silence-triggered cuts so WAVs stay tight
        trim_chunks = 0
        if trigger == "silence" and silence_run_sec > 2.0:
            trim_chunks = max(0, int((silence_run_sec - 1.5) / chunk_dur))
            if trim_chunks > 0 and trim_chunks < len(buf_primary) - 4:
                out_p = buf_primary[:-trim_chunks]
                out_m = buf_mic[:-trim_chunks] if dual else []
            else:
                out_p, out_m = buf_primary, buf_mic
        else:
            out_p, out_m = buf_primary, buf_mic

        if slice_confirmed_speech < min_slice_speech_sec and trigger != "rolling_hard":
            stats.discarded_short_bursts += 1
            buf_primary = []
            buf_mic = []
            slice_confirmed_speech = 0.0
            silence_run_sec = 0.0
            state = "IDLE"
            return

        arr_p = np.concatenate(out_p).astype(np.float32)
        end_sec = slice_start_sec + len(arr_p) / SR
        idx = len(slices)
        sdir = work_dir / f"slice_{idx:04d}"
        sdir.mkdir(parents=True, exist_ok=True)

        spec = SliceSpec(
            index=idx,
            episode_index=episode_idx,
            start_sec=round(slice_start_sec, 3),
            end_sec=round(end_sec, 3),
            overlap_prefix_sec=round(slice_overlap_prefix, 3),
            trigger=trigger,
            confirmed_speech_sec=round(slice_confirmed_speech, 2),
        )
        if dual:
            arr_m = np.concatenate(out_m).astype(np.float32)
            # Align lengths safely
            n_min = min(len(arr_p), len(arr_m))
            sys_w = sdir / "sys.wav"
            mic_w = sdir / "mic.wav"
            sf.write(str(sys_w), np.clip(arr_p[:n_min], -0.99, 0.99), SR, subtype="PCM_16")
            sf.write(str(mic_w), np.clip(arr_m[:n_min], -0.99, 0.99), SR, subtype="PCM_16")
            spec.sys_wav = sys_w
            spec.mic_wav = mic_w
            stats.written_hot_audio_sec += (n_min / SR) * 2.0
        else:
            mono_w = sdir / "mono.wav"
            sf.write(str(mono_w), np.clip(arr_p, -0.99, 0.99), SR, subtype="PCM_16")
            spec.mono_wav = mono_w
            stats.written_hot_audio_sec += len(arr_p) / SR

        slices.append(spec)
        last_speech_end_sec = end_sec

        if keep_rolling_tail:
            # Carry forward overlap_chunks (25 s) into next slice of SAME episode
            tail_p = buf_primary[-overlap_chunks:]
            tail_m = buf_mic[-overlap_chunks:] if dual else []
            tail_dur = sum(len(c) for c in tail_p) / SR
            buf_primary = list(tail_p)
            buf_mic = list(tail_m)
            slice_start_sec = cursor_sec - tail_dur
            slice_overlap_prefix = tail_dur
            slice_confirmed_speech = min(tail_dur, 5.0)
            silence_run_sec = 0.0
            state = "ACTIVE"
        else:
            buf_primary = []
            buf_mic = []
            slice_confirmed_speech = 0.0
            slice_overlap_prefix = 0.0
            silence_run_sec = 0.0
            state = "IDLE"

    try:
        while True:
            c_p = sf_primary.read(chunk_n, dtype="float32", always_2d=False)
            if len(c_p) == 0:
                break
            if c_p.ndim > 1:
                c_p = c_p.mean(axis=1)
            if dual and sf_mic is not None:
                c_m = sf_mic.read(len(c_p), dtype="float32", always_2d=False)
                if len(c_m) < len(c_p):
                    c_m = np.pad(c_m, (0, len(c_p) - len(c_m)))
                elif c_m.ndim > 1:
                    c_m = c_m.mean(axis=1)
            else:
                c_m = None

            cdur = len(c_p) / SR
            stats.total_wall_sec += cdur

            s1_p, sp_p, _ = vad_primary.analyze_chunk(c_p)
            if dual and vad_mic is not None and c_m is not None:
                s1_m, sp_m, _ = vad_mic.analyze_chunk(c_m)
            else:
                s1_m, sp_m = False, False

            if s1_p or s1_m:
                stats.stage1_woke_sec += cdur
            is_speech = sp_p or sp_m
            if is_speech:
                stats.stage2_speech_sec += cdur

            if state == "IDLE":
                pre_primary.append(c_p)
                if len(pre_primary) > pre_roll_chunks:
                    pre_primary.pop(0)
                if dual and c_m is not None:
                    pre_mic.append(c_m)
                    if len(pre_mic) > pre_roll_chunks:
                        pre_mic.pop(0)

                if is_speech:
                    onset_streak += 1
                    if onset_streak >= 2:  # >= 512 ms confirmed speech onset
                        # Decide whether this starts a NEW episode or continues the open episode
                        if last_speech_end_sec is not None and (cursor_sec - last_speech_end_sec) >= episode_gap_sec:
                            episode_idx += 1
                        pre_dur = sum(len(x) for x in pre_primary) / SR
                        slice_start_sec = max(0.0, cursor_sec + cdur - pre_dur)
                        slice_overlap_prefix = 0.0
                        buf_primary = list(pre_primary)
                        buf_mic = list(pre_mic) if dual else []
                        pre_primary.clear()
                        pre_mic.clear()
                        slice_confirmed_speech = onset_streak * cdur
                        silence_run_sec = 0.0
                        onset_streak = 0
                        state = "ACTIVE"
                else:
                    onset_streak = 0
            else:
                buf_primary.append(c_p)
                if dual and c_m is not None:
                    buf_mic.append(c_m)

                if is_speech:
                    slice_confirmed_speech += cdur
                    silence_run_sec = 0.0
                else:
                    silence_run_sec += cdur

                slice_dur = sum(len(x) for x in buf_primary) / SR

                # 1. Silence-triggered flush
                if silence_run_sec >= silence_timeout_sec:
                    cursor_sec += cdur
                    seal_slice(trigger="silence", keep_rolling_tail=False)
                    continue

                # 2. Bounded rolling cut (soft cut at >=1.5s natural pause after 10 min, hard cut at 12 min)
                if slice_dur >= soft_max_slice_sec and silence_run_sec >= 1.5:
                    cursor_sec += cdur
                    seal_slice(trigger="rolling_pause", keep_rolling_tail=True)
                    continue
                if slice_dur >= hard_max_slice_sec:
                    cursor_sec += cdur
                    seal_slice(trigger="rolling_hard", keep_rolling_tail=True)
                    continue

            cursor_sec += cdur

        if state == "ACTIVE":
            seal_slice(trigger="eof", keep_rolling_tail=False)
    finally:
        sf_primary.close()
        if sf_mic is not None:
            sf_mic.close()

    stats.slice_count = len(slices)
    stats.episode_count = len({s.episode_index for s in slices})
    return slices, stats


# ---------------------------------------------------------------- Cross-Slice Speaker Stitcher

def _l2_norm(v: np.ndarray) -> np.ndarray:
    n = float(np.linalg.norm(v))
    return (v / n) if n > 1e-8 else np.zeros_like(v)


def _cosine(a: np.ndarray | None, b: np.ndarray | None) -> float:
    if a is None or b is None or len(a) != len(b) or len(a) == 0:
        return -1.0
    return float(np.dot(a, b))


@dataclass
class CanonicalSpeaker:
    global_id: str
    centroid: np.ndarray | None = None
    clean_seconds: float = 0.0
    seen_slices: set[int] = field(default_factory=set)
    is_you: bool = False


class CrossSliceSpeakerStitcher:
    """Maintains speaker identity continuity across bounded rolling slices AND across
    long silence gaps / participant & host leave-rejoin cycles using:
      Tier 1: Exact overlap-region Hungarian temporal matching (for rolling cuts)
      Tier 2: Global WeSpeaker centroid matching with cannot-link constraints (for rejoins!)
    """

    def __init__(self, embed_merge_threshold: float = 0.56) -> None:
        self.embed_merge_threshold = embed_merge_threshold
        self.canonical: dict[str, CanonicalSpeaker] = {}
        self.next_id = 0
        self.prev_slice_end: float = -1.0
        self.prev_slice_segments: list[dict[str, Any]] = []
        self.committed_words: list[dict[str, Any]] = []
        self.committed_segments: list[dict[str, Any]] = []

    def _new_speaker(self, emb: np.ndarray | None, sec: float, slice_idx: int, is_you: bool = False) -> str:
        if is_you:
            gid = "YOU"
        else:
            gid = f"GLOBAL_SPK_{self.next_id:02d}"
            self.next_id += 1
        self.canonical[gid] = CanonicalSpeaker(
            global_id=gid,
            centroid=_l2_norm(emb) if emb is not None else None,
            clean_seconds=max(0.5, sec),
            seen_slices={slice_idx},
            is_you=is_you,
        )
        return gid

    def _update_centroid(self, gid: str, emb: np.ndarray | None, sec: float, slice_idx: int) -> None:
        cs = self.canonical[gid]
        cs.seen_slices.add(slice_idx)
        if emb is None or len(emb) == 0:
            return
        u = _l2_norm(emb)
        w = max(0.5, sec)
        if cs.centroid is None:
            cs.centroid = u
            cs.clean_seconds = w
        else:
            merged = cs.centroid * cs.clean_seconds + u * w
            cs.centroid = _l2_norm(merged)
            cs.clean_seconds += w

    def _extract_speaker_embeddings(self, doc: dict[str, Any]) -> dict[str, tuple[np.ndarray | None, float, bool]]:
        out: dict[str, tuple[np.ndarray | None, float, bool]] = {}
        for spk in doc.get("speakers", []):
            sid = str(spk["id"])
            raw_emb = spk.get("embedding")
            emb = _l2_norm(np.array(raw_emb, dtype=np.float32)) if raw_emb else None
            sec = float(spk.get("totalSpeakingSeconds", 1.0))
            is_you = bool(spk.get("isYou", False)) or sid == "YOU"
            out[sid] = (emb, sec, is_you)
        return out

    def ingest_slice(self, spec: SliceSpec, doc: dict[str, Any]) -> dict[str, str]:
        """Maps slice-local speaker IDs -> global speaker IDs and commits deduplicated
        words & segments onto the master wall-clock timeline."""
        local_spks = self._extract_speaker_embeddings(doc)
        local_to_global: dict[str, str] = {}
        used_globals: set[str] = set()

        # 0. Dedicated dual-channel "YOU" always maps to canonical "YOU"
        for sid, (emb, sec, is_you) in local_spks.items():
            if is_you:
                if "YOU" not in self.canonical:
                    self._new_speaker(emb, sec, spec.index, is_you=True)
                else:
                    self._update_centroid("YOU", emb, sec, spec.index)
                local_to_global[sid] = "YOU"
                used_globals.add("YOU")

        # Shift slice segments onto wall-clock timeline for overlap matching
        curr_segs_abs = []
        for seg in doc.get("segments", []):
            curr_segs_abs.append({
                "speakerId": str(seg["speakerId"]),
                "start": spec.start_sec + float(seg["start"]),
                "end": spec.start_sec + float(seg["end"]),
            })

        # Tier 1: Exact temporal overlap Hungarian matching (for rolling cuts)
        if spec.overlap_prefix_sec >= 5.0 and self.prev_slice_segments:
            ov_start = spec.start_sec
            ov_end = min(spec.start_sec + spec.overlap_prefix_sec, self.prev_slice_end)
            if ov_end - ov_start >= 3.0:
                prev_gids = sorted({
                    s["speakerId"] for s in self.prev_slice_segments
                    if s["speakerId"] != "YOU" and s["end"] > ov_start and s["start"] < ov_end
                })
                curr_sids = sorted({
                    s["speakerId"] for s in curr_segs_abs
                    if s["speakerId"] not in local_to_global and s["end"] > ov_start and s["start"] < ov_end
                })
                if prev_gids and curr_sids:
                    mat = np.zeros((len(curr_sids), len(prev_gids)), dtype=np.float64)
                    for i, csid in enumerate(curr_sids):
                        c_iv = [(max(ov_start, s["start"]), min(ov_end, s["end"])) for s in curr_segs_abs if s["speakerId"] == csid and s["end"] > ov_start and s["start"] < ov_end]
                        for j, pgid in enumerate(prev_gids):
                            p_iv = [(max(ov_start, s["start"]), min(ov_end, s["end"])) for s in self.prev_slice_segments if s["speakerId"] == pgid and s["end"] > ov_start and s["start"] < ov_end]
                            # Co-active overlap seconds
                            co = 0.0
                            for a0, a1 in c_iv:
                                for b0, b1 in p_iv:
                                    d = min(a1, b1) - max(a0, b0)
                                    if d > 0:
                                        co += d
                            mat[i, j] = co
                    row_i, col_j = linear_sum_assignment(-mat)
                    for r, c in zip(row_i, col_j):
                        co_sec = mat[r, c]
                        if co_sec < 1.5:
                            continue
                        csid = curr_sids[r]
                        pgid = prev_gids[c]
                        if pgid in used_globals:
                            continue
                        c_emb = local_spks.get(csid, (None, 1.0, False))[0]
                        p_emb = self.canonical[pgid].centroid if pgid in self.canonical else None
                        # Guard against cross-merging distinct voices with WeSpeaker when available
                        if c_emb is not None and p_emb is not None and _cosine(c_emb, p_emb) < 0.45:
                            continue
                        local_to_global[csid] = pgid
                        used_globals.add(pgid)
                        self._update_centroid(pgid, c_emb, local_spks.get(csid, (None, 1.0, False))[1], spec.index)

        # Tier 2: Global WeSpeaker centroid matching with cannot-link constraints (handles rejoins across hours!)
        unmatched_local = [sid for sid in sorted(local_spks) if sid not in local_to_global]
        avail_global = [
            gid for gid, cs in sorted(self.canonical.items())
            if gid not in used_globals and not cs.is_you and cs.centroid is not None
        ]
        if unmatched_local and avail_global:
            sim = np.full((len(unmatched_local), len(avail_global)), -1.0, dtype=np.float64)
            for i, sid in enumerate(unmatched_local):
                emb = local_spks[sid][0]
                if emb is None:
                    continue
                for j, gid in enumerate(avail_global):
                    sim[i, j] = _cosine(emb, self.canonical[gid].centroid)
            row_i, col_j = linear_sum_assignment(-sim)
            for r, c in zip(row_i, col_j):
                score = sim[r, c]
                if score >= self.embed_merge_threshold:
                    sid = unmatched_local[r]
                    gid = avail_global[c]
                    local_to_global[sid] = gid
                    used_globals.add(gid)
                    self._update_centroid(gid, local_spks[sid][0], local_spks[sid][1], spec.index)

        # Create fresh global IDs for genuinely new speakers
        for sid in sorted(local_spks):
            if sid not in local_to_global:
                emb, sec, is_you = local_spks[sid]
                gid = self._new_speaker(emb, sec, spec.index, is_you=is_you)
                local_to_global[sid] = gid
                used_globals.add(gid)

        # Commit words & segments with word-accurate overlap-seam cut (never dropping the pre-cut
        # half of a long segment straddling t_cut!).
        t_cut = spec.start_sec
        if spec.overlap_prefix_sec >= 2.0 and self.committed_words:
            # Snap t_cut to the widest inter-word pause inside the safe middle band of the overlap
            ov_lo = spec.start_sec + min(6.0, spec.overlap_prefix_sec * 0.25)
            ov_hi = spec.start_sec + max(spec.overlap_prefix_sec - 6.0, spec.overlap_prefix_sec * 0.75)
            t_cut = spec.start_sec + spec.overlap_prefix_sec * 0.5
            ov_words = sorted(
                [w for w in self.committed_words if ov_lo <= w["start"] <= ov_hi],
                key=lambda w: w["start"],
            )
            best_gap = 0.0
            for a, b in zip(ov_words, ov_words[1:]):
                gap = b["start"] - a["end"]
                if gap > best_gap:
                    best_gap = gap
                    t_cut = 0.5 * (a["end"] + b["start"])

            # Trim committed_words and word-trim straddling committed_segments cleanly at t_cut
            self.committed_words = [
                w for w in self.committed_words if 0.5 * (w["start"] + w["end"]) < t_cut
            ]
            trimmed_segs = []
            for s in self.committed_segments:
                if s["end"] <= t_cut:
                    trimmed_segs.append(s)
                elif s["start"] < t_cut:
                    swords = s.get("words") or []
                    if swords:
                        kept = [w for w in swords if 0.5 * (w["start"] + w["end"]) < t_cut]
                        if kept:
                            trimmed_segs.append({
                                "speakerId": s["speakerId"],
                                "start": kept[0]["start"],
                                "end": kept[-1]["end"],
                                "text": " ".join(w["text"] for w in kept),
                                "words": kept,
                            })
                    elif 0.5 * (s["start"] + s["end"]) < t_cut:
                        trimmed_segs.append(s)
            self.committed_segments = trimmed_segs

        mapped_segs = []
        for seg in doc.get("segments", []):
            gid = local_to_global.get(str(seg["speakerId"]), str(seg["speakerId"]))
            seg_words = seg.get("words") or []
            kept_words = []
            if seg_words:
                for w in seg_words:
                    ws = spec.start_sec + float(w["start"])
                    we = spec.start_sec + float(w["end"])
                    if 0.5 * (ws + we) >= t_cut:
                        kw = {
                            "text": w["text"],
                            "start": round(ws, 3),
                            "end": round(we, 3),
                            "speakerId": gid,
                        }
                        kept_words.append(kw)
                        self.committed_words.append(kw)
                if kept_words:
                    new_seg = {
                        "speakerId": gid,
                        "start": kept_words[0]["start"],
                        "end": kept_words[-1]["end"],
                        "text": " ".join(w["text"] for w in kept_words),
                        "words": kept_words,
                    }
                    self.committed_segments.append(new_seg)
                    mapped_segs.append(new_seg)
            else:
                ss = spec.start_sec + float(seg["start"])
                se = spec.start_sec + float(seg["end"])
                if 0.5 * (ss + se) >= t_cut:
                    new_seg = {
                        "speakerId": gid,
                        "start": round(ss, 3),
                        "end": round(se, 3),
                        "text": seg["text"],
                        "words": [],
                    }
                    self.committed_segments.append(new_seg)
                    mapped_segs.append(new_seg)

        # Save all mapped segments of this slice (pre-cut included) for next slice's overlap matching
        self.prev_slice_segments = [
            {
                "speakerId": local_to_global.get(s["speakerId"], s["speakerId"]),
                "start": s["start"],
                "end": s["end"],
            }
            for s in curr_segs_abs
        ]
        self.prev_slice_end = spec.end_sec
        return local_to_global


# ---------------------------------------------------------------- Tier 2 Native CoreAudio Compression

def transcode_slice_coreaudio(wav_path: Path, out_dir: Path) -> dict[str, Any]:
    """Runs native macOS `afconvert` (same AudioToolbox codecs as Swift AVAudioFile) for both
    Opus 16 kbps (.caf) and AAC 24 kbps (.m4a) and reports exact bytes and encode time."""
    opus_path = out_dir / (wav_path.stem + ".opus16.caf")
    aac_path = out_dir / (wav_path.stem + ".aac24.m4a")
    t0 = time.perf_counter()
    subprocess.run(
        ["afconvert", "-f", "caff", "-d", "opus@16000", "-b", "16000", str(wav_path), str(opus_path)],
        check=True,
        capture_output=True,
    )
    t_opus = time.perf_counter() - t0
    t1 = time.perf_counter()
    subprocess.run(
        ["afconvert", "-f", "m4af", "-d", "aac@16000", "-b", "24000", str(wav_path), str(aac_path)],
        check=True,
        capture_output=True,
    )
    t_aac = time.perf_counter() - t1
    opus_b = opus_path.stat().st_size
    aac_b = aac_path.stat().st_size
    opus_path.unlink(missing_ok=True)
    aac_path.unlink(missing_ok=True)
    return {"opus16_bytes": opus_b, "aac24_bytes": aac_b, "opus_sec": t_opus, "aac_sec": t_aac}


# ---------------------------------------------------------------- Long-Session & Rejoin Scorers

def score_rejoin_consistency(
    ref_segs: list[tuple[str, float, float]],
    hyp_segs: list[tuple[str, float, float]],
    min_gap_sec: float = 300.0,
) -> dict[str, Any]:
    """Measures whether speakers who leave for >= `min_gap_sec` and rejoin later receive the
    SAME hypothesis speaker ID across their pre-leave and post-rejoin appearances."""
    # Group each reference speaker's segments into contiguous episodes separated by >= min_gap_sec
    by_spk: dict[str, list[tuple[float, float]]] = defaultdict(list)
    for spk, s, e in sorted(ref_segs, key=lambda x: x[1]):
        by_spk[spk].append((s, e))

    def dominant_hyp_for_spans(spans: list[tuple[float, float]]) -> tuple[str | None, float]:
        ov: dict[str, float] = defaultdict(float)
        for a0, a1 in spans:
            for hspk, b0, b1 in hyp_segs:
                d = min(a1, b1) - max(a0, b0)
                if d > 0:
                    ov[hspk] += d
        if not ov:
            return None, 0.0
        best = max(ov.items(), key=lambda kv: kv[1])
        return best[0], best[1]

    # Build global 1-to-1 optimal speaker assignment so a single merged hypothesis speaker
    # cannot game the rejoin metric into scoring 100%.
    ref_ids = sorted({s for s, _, _ in ref_segs})
    hyp_ids = sorted({s for s, _, _ in hyp_segs})
    global_ref_to_hyp: dict[str, str] = {}
    if ref_ids and hyp_ids:
        ov_mat = np.zeros((len(ref_ids), len(hyp_ids)), dtype=np.float64)
        for ri, rspk in enumerate(ref_ids):
            r_iv = [(s, e) for spk, s, e in ref_segs if spk == rspk]
            for hi, hspk in enumerate(hyp_ids):
                h_iv = [(s, e) for spk, s, e in hyp_segs if spk == hspk]
                co = 0.0
                for a0, a1 in r_iv:
                    for b0, b1 in h_iv:
                        d = min(a1, b1) - max(a0, b0)
                        if d > 0:
                            co += d
                ov_mat[ri, hi] = co
        r_ind, h_ind = linear_sum_assignment(-ov_mat)
        for ri, hi in zip(r_ind, h_ind):
            if ov_mat[ri, hi] > 0:
                global_ref_to_hyp[ref_ids[ri]] = hyp_ids[hi]

    checks = 0
    preserved = 0
    details = []
    for spk, spans in sorted(by_spk.items()):
        groups: list[list[tuple[float, float]]] = []
        for sp in spans:
            if not groups or sp[0] - groups[-1][-1][1] >= min_gap_sec:
                groups.append([sp])
            else:
                groups[-1].append(sp)
        if len(groups) < 2:
            continue
        # Only score groups with >= 4 s of speech so tiny backchannels don't skew ID matching
        major = [g for g in groups if sum(b - a for a, b in g) >= 4.0]
        if len(major) < 2:
            continue
        assigned_hyp = global_ref_to_hyp.get(spk)
        first_hyp, _ = dominant_hyp_for_spans(major[0])
        for g_idx, g in enumerate(major[1:], start=1):
            ret_hyp, _ = dominant_hyp_for_spans(g)
            gap = g[0][0] - major[g_idx - 1][-1][1]
            # Must match BOTH the speaker's own 1-to-1 mapped ID AND its pre-leave ID (blocks over-merging!)
            ok = (
                assigned_hyp is not None
                and first_hyp == assigned_hyp
                and ret_hyp == assigned_hyp
            )
            checks += 1
            if ok:
                preserved += 1
            details.append({
                "ref_speaker": spk,
                "gap_min": round(gap / 60.0, 1),
                "assigned_hyp": assigned_hyp,
                "initial_hyp": first_hyp,
                "return_hyp": ret_hyp,
                "preserved": ok,
            })

    rate = round(100.0 * preserved / checks, 1) if checks > 0 else None
    return {"rejoin_checks": checks, "rejoin_preserved": preserved, "rejoin_rate_pct": rate, "details": details}


def score_noise_and_host_away(
    ref_doc: dict[str, Any],
    hyp_segments: list[dict[str, Any]],
) -> dict[str, Any]:
    """Scores:
      1. Hallucinated words inside pure silence / MUSAN noise-trap intervals
      2. False 'YOU' words during host_away_spans (bleed while host stepped away)
      3. Host-return recovery (recall of YOU turns after returning from host_away_spans)
    """
    out: dict[str, Any] = {}

    # 1. Noise-trap false wakes / hallucinations
    traps = ref_doc.get("noise_traps", [])
    if traps:
        hallucinated_words = 0
        traps_triggered = 0
        for tr in traps:
            t0, t1 = float(tr["start"]), float(tr["end"])
            w_in = 0
            for seg in hyp_segments:
                if float(seg["end"]) >= t0 and float(seg["start"]) <= t1:
                    words = seg.get("words") or []
                    if words:
                        w_in += sum(1 for w in words if t0 <= 0.5 * (float(w["start"]) + float(w["end"])) <= t1)
                    else:
                        w_in += len(str(seg.get("text", "")).split())
            if w_in > 0:
                traps_triggered += 1
                hallucinated_words += w_in
        out["noise_traps_total"] = len(traps)
        out["noise_traps_triggered"] = traps_triggered
        out["noise_hallucinated_words"] = hallucinated_words

    # 2. Host-away false YOU attribution & post-return YOU recovery
    away_spans = ref_doc.get("host_away_spans", [])
    if away_spans:
        false_you_words = 0
        for sp in away_spans:
            a0, a1 = float(sp["start"]), float(sp["end"])
            for seg in hyp_segments:
                if str(seg.get("speakerId")) != "YOU":
                    continue
                if float(seg["end"]) >= a0 and float(seg["start"]) <= a1:
                    words = seg.get("words") or []
                    if words:
                        false_you_words += sum(1 for w in words if a0 <= 0.5 * (float(w["start"]) + float(w["end"])) <= a1)
                    else:
                        false_you_words += len(str(seg.get("text", "")).split())
        out["host_away_false_you_words"] = false_you_words

        # Check YOU words after the first host-away span ends
        return_after = max(float(sp["end"]) for sp in away_spans)
        ref_you_after = [
            t for t in ref_doc.get("turns", [])
            if t.get("speaker") == "YOU" and float(t.get("start", 0)) >= return_after
        ]
        hyp_you_after = [
            s for s in hyp_segments
            if str(s.get("speakerId")) == "YOU" and float(s.get("start", 0)) >= return_after
        ]
        ref_txt = MEB.normalize_en(" ".join(t["text"] for t in ref_you_after))
        hyp_txt = MEB.normalize_en(" ".join(s["text"] for s in hyp_you_after))
        out["host_return_you_ref_words"] = len(ref_txt.split())
        out["host_return_you_hyp_words"] = len(hyp_txt.split())
        out["host_return_you_wer"] = round(MEB.jiwer.wer(ref_txt, hyp_txt) * 100.0, 2) if ref_txt else 0.0

    # 3. Episode boundary & onset first-word preservation check (when expected_episodes present)
    expected_eps = ref_doc.get("expected_episodes", [])
    if expected_eps:
        onsets_hit = 0
        for ep in expected_eps:
            e0 = float(ep["start"])
            # Check whether hypothesis emitted speech within 4.0 s of expected episode onset
            if any(float(s["start"]) <= e0 + 4.0 and float(s["end"]) >= e0 - 2.0 for s in hyp_segments):
                onsets_hit += 1
        out["expected_episodes"] = len(expected_eps)
        out["episode_onsets_captured"] = onsets_hit

    return out


# ---------------------------------------------------------------- Runner Modes

def run_baseline_offline(item: dict[str, Any], binary: Path, asr: str, diarizer: str, compute: str) -> dict[str, Any]:
    ref = json.loads(Path(item["ref_json"]).read_text(encoding="utf-8"))
    ref_segs = MEB.parse_rttm(Path(item["rttm"]))

    args = [
        "meeting-bench",
        "--asr", asr,
        "--diarizer", diarizer,
        "--compute", compute,
        "--id", item["id"],
    ]
    if item.get("mic_wav") and item.get("sys_wav"):
        args += ["--mic", item["mic_wav"], "--sys", item["sys_wav"]]
        raw_bytes = Path(item["mic_wav"]).stat().st_size + Path(item["sys_wav"]).stat().st_size
    else:
        args += ["--audio", item["wav"]]
        raw_bytes = Path(item["wav"]).stat().st_size

    t0 = time.perf_counter()
    doc = MEB.run_yap_helper(args, binary)
    wall_proc = time.perf_counter() - t0

    hyp_segs = [(s["speakerId"], float(s["start"]), float(s["end"])) for s in doc["segments"]]
    m0 = MEB.compute_der_jer(ref_segs, hyp_segs, collar=0.0)
    m25 = MEB.compute_der_jer(ref_segs, hyp_segs, collar=0.25)
    wc = MEB.compute_wer_cpwer(ref["turns"], doc["segments"])
    rejoin = score_rejoin_consistency(ref_segs, hyp_segs)
    extra = score_noise_and_host_away(ref, doc["segments"])
    met = doc["metrics"]

    # Current Yap retains raw WAVs + writes 48 kbps M4A
    dur = float(item["duration_seconds"])
    m4a_48k_bytes = int(dur * 6000)
    unmanaged_mb = round((raw_bytes + m4a_48k_bytes) / 1e6, 2)

    return {
        "mode": "baseline_offline",
        "id": item["id"],
        "duration_min": round(dur / 60.0, 1),
        "wer": wc["wer"],
        "cpwer": wc["cpwer"],
        "attr_cost": wc["attr_cost"],
        "der_0": m0["der"],
        "der_025": m25["der"],
        "jer_0": m0["jer"],
        "ref_spks": m0["ref_speakers"],
        "hyp_spks": m0["hyp_speakers"],
        "rejoin_rate_pct": rejoin["rejoin_rate_pct"],
        "rejoin_checks": rejoin["rejoin_checks"],
        "peak_ram_mb": round(float(met["peakMemoryMB"]), 1),
        "total_proc_s": round(wall_proc, 2),
        "stop_to_ready_s": round(wall_proc, 2),
        "disk_mb": unmanaged_mb,
        "bleed_suppressed_pct": round(float(met.get("bleedSuppressedRatio", 0.0)) * 100.0, 1),
        **extra,
    }


def run_unified_sliced(
    item: dict[str, Any],
    binary: Path,
    asr: str,
    diarizer: str,
    compute: str,
    silence_timeout: float,
    soft_max_slice: float,
    hard_max_slice: float,
    overlap_sec: float,
    two_stage_vad: bool,
) -> dict[str, Any]:
    ref = json.loads(Path(item["ref_json"]).read_text(encoding="utf-8"))
    ref_segs = MEB.parse_rttm(Path(item["rttm"]))
    dual = bool(item.get("mic_wav") and item.get("sys_wav"))
    primary_wav = Path(item["sys_wav"] if dual else item["wav"])
    mic_wav = Path(item["mic_wav"]) if dual else None
    raw_input_bytes = primary_wav.stat().st_size + (mic_wav.stat().st_size if mic_wav else 0)

    with tempfile.TemporaryDirectory(prefix=f"yap-sim-{item['id']}-") as tmp:
        work_dir = Path(tmp)
        t_vad0 = time.perf_counter()
        slices, vstats = segment_stream_into_slices(
            mono_or_sys_path=primary_wav,
            mic_path=mic_wav,
            work_dir=work_dir,
            silence_timeout_sec=silence_timeout,
            soft_max_slice_sec=soft_max_slice,
            hard_max_slice_sec=hard_max_slice,
            overlap_sec=overlap_sec,
            two_stage_vad=two_stage_vad,
        )
        vad_elapsed = time.perf_counter() - t_vad0

        stitcher = CrossSliceSpeakerStitcher(embed_merge_threshold=0.56)
        peak_ram_mb = 0.0
        peak_hot_wav_bytes = 0
        total_opus16_bytes = 0
        total_aac24_bytes = 0
        total_transcode_s = 0.0
        slice_proc_times: list[float] = []
        total_proc_s = 0.0

        for spec in slices:
            # Measure hot slice WAV size before transcode + deletion
            if dual:
                assert spec.mic_wav and spec.sys_wav
                hot_b = spec.mic_wav.stat().st_size + spec.sys_wav.stat().st_size
                args = [
                    "meeting-bench", "--mic", str(spec.mic_wav), "--sys", str(spec.sys_wav),
                    "--asr", asr, "--diarizer", diarizer, "--compute", compute,
                    "--id", f"{item['id']}_s{spec.index:03d}",
                ]
            else:
                assert spec.mono_wav
                hot_b = spec.mono_wav.stat().st_size
                args = [
                    "meeting-bench", "--audio", str(spec.mono_wav),
                    "--asr", asr, "--diarizer", diarizer, "--compute", compute,
                    "--id", f"{item['id']}_s{spec.index:03d}",
                ]
            peak_hot_wav_bytes = max(peak_hot_wav_bytes, hot_b)

            t0 = time.perf_counter()
            doc = MEB.run_yap_helper(args, binary)
            dt = time.perf_counter() - t0
            slice_proc_times.append(dt)
            total_proc_s += dt
            peak_ram_mb = max(peak_ram_mb, float(doc["metrics"]["peakMemoryMB"]))

            stitcher.ingest_slice(spec, doc)

            # Tier 2 transcoding (for dual, mix mono playback track just like MeetingStore.mixForPlayback)
            if dual and spec.mic_wav and spec.sys_wav:
                m_a, _ = sf.read(str(spec.mic_wav), dtype="float32")
                s_a, _ = sf.read(str(spec.sys_wav), dtype="float32")
                n = min(len(m_a), len(s_a))
                mixed = np.tanh((m_a[:n] + s_a[:n]) * 0.85).astype(np.float32)
                mix_wav = spec.mic_wav.parent / "mix.wav"
                sf.write(str(mix_wav), mixed, SR, subtype="PCM_16")
                tc = transcode_slice_coreaudio(mix_wav, work_dir)
                mix_wav.unlink(missing_ok=True)
                # Delete Tier 1 hot WAVs immediately after Tier 2 commit!
                spec.mic_wav.unlink(missing_ok=True)
                spec.sys_wav.unlink(missing_ok=True)
            elif spec.mono_wav:
                tc = transcode_slice_coreaudio(spec.mono_wav, work_dir)
                spec.mono_wav.unlink(missing_ok=True)
            else:
                tc = {"opus16_bytes": 0, "aac24_bytes": 0, "opus_sec": 0.0, "aac_sec": 0.0}

            total_opus16_bytes += tc["opus16_bytes"]
            total_aac24_bytes += tc["aac24_bytes"]
            total_transcode_s += tc["opus_sec"]

        # Measure Tier 3 compact transcript size (gzipped JSON)
        compact_json = json.dumps({"segments": stitcher.committed_segments}, separators=(",", ":")).encode("utf-8")
        tier3_gz_bytes = len(gzip.compress(compact_json))

    hyp_segs = [(s["speakerId"], float(s["start"]), float(s["end"])) for s in stitcher.committed_segments]
    m0 = MEB.compute_der_jer(ref_segs, hyp_segs, collar=0.0)
    m25 = MEB.compute_der_jer(ref_segs, hyp_segs, collar=0.25)
    wc = MEB.compute_wer_cpwer(ref["turns"], stitcher.committed_segments)
    rejoin = score_rejoin_consistency(ref_segs, hyp_segs)
    extra = score_noise_and_host_away(ref, stitcher.committed_segments)

    dur = float(item["duration_seconds"])
    opus_total_mb = round((total_opus16_bytes + tier3_gz_bytes) / 1e6, 2)
    aac_total_mb = round((total_aac24_bytes + tier3_gz_bytes) / 1e6, 2)
    unmanaged_mb = round((raw_input_bytes + int(dur * 6000)) / 1e6, 2)
    # Retention estimate: at this scenario's speech density, how many days fit in a 2 GB cap?
    mb_per_24h_opus = (opus_total_mb / max(1e-3, dur)) * 86400.0
    days_per_2gb = round(2000.0 / max(0.01, mb_per_24h_opus), 1)

    return {
        "mode": "unified_sliced",
        "id": item["id"],
        "duration_min": round(dur / 60.0, 1),
        "slices": vstats.slice_count,
        "episodes": vstats.episode_count,
        "discarded_bursts": vstats.discarded_short_bursts,
        "silence_skipped_pct": round(max(0.0, 1.0 - (vstats.written_hot_audio_sec / (2.0 if dual else 1.0)) / max(1.0, dur)) * 100.0, 1),
        "wer": wc["wer"],
        "cpwer": wc["cpwer"],
        "attr_cost": wc["attr_cost"],
        "der_0": m0["der"],
        "der_025": m25["der"],
        "jer_0": m0["jer"],
        "ref_spks": m0["ref_speakers"],
        "hyp_spks": m0["hyp_speakers"],
        "rejoin_rate_pct": rejoin["rejoin_rate_pct"],
        "rejoin_checks": rejoin["rejoin_checks"],
        "rejoin_details": rejoin["details"],
        "peak_ram_mb": round(peak_ram_mb, 1),
        "total_proc_s": round(total_proc_s, 2),
        "vad_scan_s": round(vad_elapsed, 2),
        "transcode_s": round(total_transcode_s, 2),
        "stop_to_ready_s": round(slice_proc_times[-1], 2) if slice_proc_times else 0.0,
        "peak_hot_wav_mb": round(peak_hot_wav_bytes / 1e6, 2),
        "disk_opus16_mb": opus_total_mb,
        "disk_aac24_mb": aac_total_mb,
        "disk_tier3_mb": round(tier3_gz_bytes / 1e6, 3),
        "unmanaged_baseline_mb": unmanaged_mb,
        "storage_reduction_x": round(unmanaged_mb / max(0.01, opus_total_mb), 1),
        "days_per_2gb_cap": days_per_2gb,
        **extra,
    }


def run_codec_ablation(item: dict[str, Any], binary: Path, asr: str, diarizer: str, compute: str) -> list[dict[str, Any]]:
    ref = json.loads(Path(item["ref_json"]).read_text(encoding="utf-8"))
    ref_segs = MEB.parse_rttm(Path(item["rttm"]))
    dur = float(item["duration_seconds"])
    rows = []
    print(f"\n=== CoreAudio Codec Ablation ({item['id']}, {dur/60:.1f} min real AMI) ===")
    for v in item.get("variants", []):
        doc = MEB.run_yap_helper(
            ["meeting-bench", "--audio", v["path"], "--asr", asr, "--diarizer", diarizer, "--compute", compute, "--id", f"{item['id']}_{v['name']}"],
            binary,
        )
        hyp_segs = [(s["speakerId"], float(s["start"]), float(s["end"])) for s in doc["segments"]]
        m0 = MEB.compute_der_jer(ref_segs, hyp_segs, collar=0.0)
        m25 = MEB.compute_der_jer(ref_segs, hyp_segs, collar=0.25)
        wc = MEB.compute_wer_cpwer(ref["turns"], doc["segments"])
        mb_hr = v.get("mb_per_hour", round((v["bytes"] / dur) * 3600.0 / 1e6, 2))
        row = {
            "mode": "codec_ablation",
            "variant": v["name"],
            "mb_per_hr": mb_hr,
            "ratio_vs_wav": v.get("ratio_vs_wav", 1.0),
            "wer": wc["wer"],
            "cpwer": wc["cpwer"],
            "der_0": m0["der"],
            "der_025": m25["der"],
            "hyp_spks": m0["hyp_speakers"],
            "ref_spks": m0["ref_speakers"],
        }
        rows.append(row)
        print(
            f"  {v['name']:15s} {mb_hr:6.2f} MB/hr ({row['ratio_vs_wav']:4.1f}x) | "
            f"WER={row['wer']:5.2f}% cpWER={row['cpwer']:5.2f}% DER(0)={row['der_0']:5.2f}% "
            f"DER(.25)={row['der_025']:5.2f}% spks={row['hyp_spks']}/{row['ref_spks']}"
        )
    return rows


def print_ab_summary(base: dict[str, Any] | None, sliced: dict[str, Any]) -> None:
    def fmt_rj(row: dict[str, Any]) -> str:
        val = row.get("rejoin_rate_pct")
        return f"{val:5.1f}%" if val is not None else "  N/A "

    print(f"\n--- Results: {sliced['id']} ({sliced['duration_min']} min) ---")
    if base:
        print(
            f"  [Baseline Offline] WER={base['wer']:5.2f}% cpWER={base['cpwer']:5.2f}% DER(0)={base['der_0']:5.2f}% "
            f"DER(.25)={base['der_025']:5.2f}% spks={base['hyp_spks']}/{base['ref_spks']} "
            f"Rejoin={fmt_rj(base)} ({base['rejoin_checks']} chk) | "
            f"RAM={base['peak_ram_mb']:.0f}MB StopWait={base['stop_to_ready_s']:.1f}s Disk={base['disk_mb']:.1f}MB"
        )
    print(
        f"  [Unified Sliced ] WER={sliced['wer']:5.2f}% cpWER={sliced['cpwer']:5.2f}% DER(0)={sliced['der_0']:5.2f}% "
        f"DER(.25)={sliced['der_025']:5.2f}% spks={sliced['hyp_spks']}/{sliced['ref_spks']} "
        f"Rejoin={fmt_rj(sliced)} ({sliced['rejoin_checks']} chk) | "
        f"RAM={sliced['peak_ram_mb']:.0f}MB StopWait={sliced['stop_to_ready_s']:.1f}s "
        f"HotWAV={sliced['peak_hot_wav_mb']:.1f}MB Opus16={sliced['disk_opus16_mb']:.2f}MB "
        f"({sliced['storage_reduction_x']:.1f}x smaller vs {sliced['unmanaged_baseline_mb']:.0f}MB, "
        f"~{sliced['days_per_2gb_cap']}d / 2GB)"
    )
    print(
        f"    Slices={sliced['slices']} Episodes={sliced['episodes']} SilenceSkipped={sliced['silence_skipped_pct']}% "
        f"DiscardedBursts={sliced['discarded_bursts']} VADScan={sliced['vad_scan_s']}s TotalProc={sliced['total_proc_s']}s"
    )
    if "noise_traps_total" in sliced:
        print(
            f"    Noise Traps: triggered {sliced['noise_traps_triggered']}/{sliced['noise_traps_total']}, "
            f"hallucinated words={sliced['noise_hallucinated_words']}"
            + (f" (Baseline: {base['noise_traps_triggered']}/{base['noise_traps_total']}, words={base['noise_hallucinated_words']})" if base and "noise_traps_total" in base else "")
        )
    if "host_away_false_you_words" in sliced:
        print(
            f"    Host-Away Bleed: false YOU words={sliced['host_away_false_you_words']} | "
            f"Host-Return YOU WER={sliced['host_return_you_wer']}% ({sliced['host_return_you_hyp_words']}/{sliced['host_return_you_ref_words']} words)"
            + (f" (Baseline: false YOU={base['host_away_false_you_words']}, return WER={base['host_return_you_wer']}%)" if base and "host_away_false_you_words" in base else "")
        )


def main() -> None:
    parser = argparse.ArgumentParser(description="Yap Long-Session & 24/7 Unified Meeting Benchmark")
    parser.add_argument("--binary", type=Path, default=DEFAULT_YAP_HELPER)
    parser.add_argument("--scenarios", nargs="+", default=["all"], help="Scenario IDs or 'all'")
    parser.add_argument("--asr", default="fluid-speech-pro")
    parser.add_argument("--diarizer", default="nemotron3-rolling")
    parser.add_argument("--compute", choices=["ane", "gpu"], default="ane")
    parser.add_argument("--skip-baseline", action="store_true", help="Skip slow full-offline baseline")
    parser.add_argument("--silence-timeout", type=float, default=35.0)
    parser.add_argument("--soft-max-slice", type=float, default=600.0)
    parser.add_argument("--hard-max-slice", type=float, default=720.0)
    parser.add_argument("--overlap", type=float, default=25.0)
    parser.add_argument("--dsp-only-vad", action="store_true", help="Disable Stage 2 spectral confirmation (for A/B)")
    parser.add_argument("--out", type=Path, default=RESULTS_DIR / "long_sim_results.json")
    args = parser.parse_args()

    if not SIM_MANIFEST.exists():
        print(f"Missing {SIM_MANIFEST}. Run scripts/long-sim-prepare.py first.", file=sys.stderr)
        sys.exit(1)

    manifest = json.loads(SIM_MANIFEST.read_text(encoding="utf-8"))
    wanted = set(args.scenarios)
    all_rows: list[dict[str, Any]] = []

    for item in manifest:
        if "all" not in wanted and item["id"] not in wanted:
            continue
        if item["category"] == "codec_ablation":
            all_rows.extend(run_codec_ablation(item, args.binary, args.asr, args.diarizer, args.compute))
            continue

        print(f"\n================ Scenario: {item['id']} ({item['duration_seconds']/60:.1f} min) ================")
        base_row = None
        if not args.skip_baseline:
            # Guard: skip full-offline baseline on 4h file only if explicitly requested; otherwise run it!
            print(f"Running baseline_offline ({args.asr} + {args.diarizer}, compute={args.compute})...")
            base_row = run_baseline_offline(item, args.binary, args.asr, args.diarizer, args.compute)
            all_rows.append(base_row)

        print(f"Running unified_sliced (silence={args.silence_timeout}s, cap={args.soft_max_slice:.0f}-{args.hard_max_slice:.0f}s, overlap={args.overlap}s)...")
        sliced_row = run_unified_sliced(
            item=item,
            binary=args.binary,
            asr=args.asr,
            diarizer=args.diarizer,
            compute=args.compute,
            silence_timeout=args.silence_timeout,
            soft_max_slice=args.soft_max_slice,
            hard_max_slice=args.hard_max_slice,
            overlap_sec=args.overlap,
            two_stage_vad=not args.dsp_only_vad,
        )
        all_rows.append(sliced_row)
        print_ab_summary(base_row, sliced_row)

    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(all_rows, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nSaved {len(all_rows)} benchmark rows -> {args.out}")


if __name__ == "__main__":
    main()
