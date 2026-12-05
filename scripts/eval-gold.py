#!/usr/bin/env python3
"""Evaluates Yap against the Gemini audio-verified True-Gold benchmark (`gold-dev.json`),
scoring BOTH word accuracy (1 - WER) AND formatting quality (paragraph F1, wall-of-text rate,
bad-break rate, quote F1, and latency) side by side with Wispr Flow."""

import argparse
import importlib.util
import json
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("ew", ROOT / "scripts/eval-wispr.py")
ew = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ew)

DEFAULT_GOLD = Path.home() / "Library/Caches/yap/wispr-bench/gold-dev.json"
DEFAULT_MANIFEST = Path.home() / "Library/Caches/yap/wispr-bench/manifest.json"


def para_break_positions(text):
    """Normalized word indices right before each paragraph break (\n\n)."""
    parts = [p.strip() for p in re.split(r"\n\s*\n", text.strip()) if p.strip()]
    if len(parts) <= 1:
        return []
    pos, total = [], 0
    for p in parts[:-1]:
        total += len(ew.normalize(p))
        pos.append(total)
    return pos


def paragraph_metrics(pairs):
    """Computes paragraph-break F1 (within ±15 words tolerance), wall-of-text rate (>=90w),
    and bad-break rate (<50w or mid-sentence breaks)."""
    tp = fp = fn = 0
    long_total = long_walls = 0
    short_total = short_bad = 0
    mid_sentence_breaks = 0

    for ref, hyp in pairs:
        ref_words = len(ew.normalize(ref))
        hyp_words = len(ew.normalize(hyp))
        r_pos = para_break_positions(ref)
        h_pos = para_break_positions(hyp)

        if ref_words >= 90:
            long_total += 1
            if not h_pos:
                long_walls += 1
        if hyp_words < 50:
            short_total += 1
            if h_pos:
                short_bad += 1

        # Check mid-sentence breaks (paragraph ending without . ! ? : or quote after punctuation)
        parts = [p.strip() for p in re.split(r"\n\s*\n", hyp.strip()) if p.strip()]
        for p in parts[:-1]:
            if p and not re.search(r'[.!?:"\']$', p):
                mid_sentence_breaks += 1

        # Match predicted breaks to reference breaks within ±15 normalized words
        used = set()
        for hp in h_pos:
            best = None
            for ri, rp in enumerate(r_pos):
                if ri in used:
                    continue
                if abs(hp - rp) <= 15:
                    if best is None or abs(hp - rp) < abs(hp - r_pos[best]):
                        best = ri
            if best is not None:
                used.add(best)
                tp += 1
            else:
                fp += 1
        fn += len(r_pos) - len(used)

    prec = tp / (tp + fp) if (tp + fp) else 1.0
    rec = tp / (tp + fn) if (tp + fn) else 1.0
    f1 = 2 * prec * rec / (prec + rec) if (prec + rec) else 0.0
    return {
        "paraF1": round(f1, 3),
        "paraP": round(prec, 3),
        "paraR": round(rec, 3),
        "tp": tp, "fp": fp, "fn": fn,
        "wallOfText": f"{long_walls}/{long_total}",
        "shortBadBreaks": f"{short_bad}/{short_total}",
        "midSentenceBreaks": mid_sentence_breaks,
    }


def quote_spans(text):
    return [" ".join(ew.normalize(m)) for m in re.findall(r'"([^"\n]{1,140})"', text) if ew.normalize(m)]


def quote_metrics(pairs):
    tp = fp = fn = 0
    for ref, hyp in pairs:
        r_spans = quote_spans(ref)
        h_spans = quote_spans(hyp)
        used = set()
        for hs in h_spans:
            matched = None
            for ri, rs in enumerate(r_spans):
                if ri in used:
                    continue
                if hs == rs:
                    matched = ri
                    break
            if matched is not None:
                used.add(matched)
                tp += 1
            else:
                fp += 1
        fn += len(r_spans) - len(used)
    p = tp / (tp + fp) if (tp + fp) else 1.0
    r = tp / (tp + fn) if (tp + fn) else 1.0
    f1 = 2 * p * r / (p + r) if (p + r) else 0.0
    return {"tp": tp, "fp": fp, "fn": fn, "f1": round(f1, 3)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gold", type=Path, default=DEFAULT_GOLD)
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--helper", type=Path, default=None)
    parser.add_argument("--model", default="fluid-speech-pro")
    parser.add_argument("--track", choices=["A", "B"], default="B")
    parser.add_argument("--reuse-raw", type=Path, default=None, help="Reuse raw transcripts JSON (id -> {raw})")
    parser.add_argument("--show-long", action="store_true")
    args = parser.parse_args()

    gold = json.loads(args.gold.read_text())
    manifest = {c["id"]: c for c in json.loads(args.manifest.read_text())}
    helper = args.helper or ew.find_helper()
    reuse = json.loads(args.reuse_raw.read_text()) if args.reuse_raw else None

    reqs = []
    for rec in gold:
        c = manifest[rec["id"]]
        r = {"id": rec["id"]}
        if reuse is not None and rec["id"] in reuse:
            r["transcript"] = reuse[rec["id"]]["raw"]
        else:
            r["wav"] = rec["wavPath"]
        if args.track == "B":
            r["screen"] = c.get("axContext") or []
            r["vocabulary"] = c.get("dictionaryContext") or []
        reqs.append(r)

    rows, elapsed = ew.run_helper(helper, args.model, 1, reqs)

    w_all, y_all, w_long, y_long, w_short, y_short = [], [], [], [], [], []
    times, fmt_times = [], []
    for rec in gold:
        g = rec["gold"]
        w = rec["wispr"]
        row = rows[rec["id"]]
        y = row["text"]
        if "transcribeMs" in row:
            times.append(row["transcribeMs"])
        if "formatMs" in row:
            fmt_times.append(row["formatMs"])
        w_all.append((g, w)); y_all.append((g, y))
        if len(g.split()) >= 40:
            w_long.append((g, w)); y_long.append((g, y))
        else:
            w_short.append((g, w)); y_short.append((g, y))

    pm_w = paragraph_metrics(w_all)
    pm_y = paragraph_metrics(y_all)
    qm_w = quote_metrics(w_all)
    qm_y = quote_metrics(y_all)

    print(f"=== GEMINI TRUE-GOLD BENCHMARK ({len(gold)} clips, Track {args.track}, {args.model}) ===")
    print(f"{'System':<14} {'All 19':>8} {'Long 11':>9} {'Short 8':>9} | {'Para F1':>8} {'Wall>=90w':>10} {'Bad<50w':>8} {'MidBrk':>7} {'QuoteF1':>12}")
    print("-" * 93)
    print(f"{'Wispr Flow':<14} {ew.closeness(w_all):7.2f}% {ew.closeness(w_long):8.2f}% {ew.closeness(w_short):8.2f}% | {pm_w['paraF1']:8.3f} {pm_w['wallOfText']:>10} {pm_w['shortBadBreaks']:>8} {pm_w['midSentenceBreaks']:>7} {qm_w['f1']:5.3f} ({qm_w['tp']}/{qm_w['tp']+qm_w['fn']})")
    print(f"{'Yap':<14} {ew.closeness(y_all):7.2f}% {ew.closeness(y_long):8.2f}% {ew.closeness(y_short):8.2f}% | {pm_y['paraF1']:8.3f} {pm_y['wallOfText']:>10} {pm_y['shortBadBreaks']:>8} {pm_y['midSentenceBreaks']:>7} {qm_y['f1']:5.3f} ({qm_y['tp']}/{qm_y['tp']+qm_y['fn']},+{qm_y['fp']}fp)")
    if times:
        print(f"Latency: total med={statistics.median(times):.1f}ms p95={ew.percentile(times, 0.95):.1f}ms | format med={statistics.median(fmt_times):.1f}ms")
    elif fmt_times:
        print(f"Format latency (text-only): med={statistics.median(fmt_times):.1f}ms p95={ew.percentile(fmt_times, 0.95):.1f}ms")

    if args.show_long:
        for rec in gold:
            if rec["index"] in (9, 14, 130, 136, 148):
                y = rows[rec["id"]]["text"]
                print(f"\n--- #{rec['index']} (Yap={ew.closeness([(rec['gold'], y)]):.1f}% vs Wispr={ew.closeness([(rec['gold'], rec['wispr'])]):.1f}%, paras={y.count(chr(10)+chr(10))+1}) ---")
                print(y)


if __name__ == "__main__":
    main()
