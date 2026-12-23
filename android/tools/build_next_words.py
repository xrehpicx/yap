#!/usr/bin/env python3
"""Builds app/src/main/assets/dict/en_next.tsv, the keyboard's built-in next-word guesses.

  curl -O https://downloads.tatoeba.org/exports/per_language/eng/eng_sentences.tsv.bz2
  python3 -I tools/build_next_words.py eng_sentences.tsv.bz2 app/src/main/assets/dict

Each line is "context<TAB>word chance word chance ...", with chances out of 1000. A context is the
last two words, the last word, or "*" for words we know nothing about (mostly names).
"""
import bz2, re, sys, zlib
from collections import Counter, defaultdict
from multiprocessing import Pool

src, dict_dir = sys.argv[1], sys.argv[2]
MIN_ONE, MIN_TWO = 25, 14      # how often a context must occur to be worth a line
KEEP_ONE, KEEP_TWO = 6, 4      # guesses stored per context
LEAST = 0.005                  # rarer guesses than this are noise
TRUST = 8                      # sightings before two words of context count more than one

CASED = {w.lower(): w for w in """I I'm I'll I've I'd English Monday Tuesday Wednesday Thursday Friday
Saturday Sunday January February April June July August September October November December
Christmas""".split()}
best = {}
offensive = set()
for line in open(f"{dict_dir}/en_words.tsv", encoding="utf-8"):
    p = line.rstrip("\n").split("\t")
    low, f = p[0].lower(), int(p[1])
    if len(p) > 2 and p[2] == "o": offensive.add(low)
    if low not in best or f > best[low][1]: best[low] = (p[0], f)
ok = {l for l, (w, _) in best.items() if w == l and (len(l) > 1 or l == "a")} | set(CASED)
ok -= offensive

split = re.compile(r"[^\w\s'-]+|\s-+\s")
word = re.compile(r"[a-z][a-z'-]*")


def count(lines):
    one, two, held = Counter(), Counter(), []
    for raw in lines:
        text = raw.rstrip("\n").split("\t")[-1].replace("\u2019", "'").lower()
        test = zlib.crc32(text.encode()) % 100 == 0
        for part in split.split(text):
            t = part.split()
            if test:
                held.append(t); continue
            fine = [word.fullmatch(w) is not None for w in t]
            for i in range(1, len(t)):
                if not (fine[i] and fine[i-1]): continue
                one[t[i-1], t[i]] += 1
                if i > 1 and fine[i-2]: two[t[i-2] + " " + t[i-1], t[i]] += 1
    return one, two, held

def chunks(size=120_000):
    with bz2.open(src, "rt", encoding="utf-8") as f:
        while lines := f.readlines(size * 45): yield lines

if __name__ == "__main__":
    one, two, held = defaultdict(Counter), defaultdict(Counter), []
    with Pool(4) as pool:
        for o, w, h in pool.imap_unordered(count, chunks()):
            for (ctx, nxt), k in o.items(): one[ctx][nxt] += k
            for (ctx, nxt), k in w.items(): two[ctx][nxt] += k
            held += h

    rows, unknown = {}, Counter()
    for ctx, c in one.items():
        n = sum(c.values())
        known = ctx in ok or ctx in offensive
        if n < MIN_ONE or not known:
            unknown.update(c); continue
        top = [(w, k / n) for w, k in c.most_common(60) if w in ok][:12]
        if top: rows[ctx] = top
    n = sum(unknown.values())
    rows["*"] = [(w, k / n) for w, k in unknown.most_common(60) if w in ok][:12]

    pairs = {}
    for ctx, c in two.items():
        n = sum(c.values())
        if n < MIN_TWO: continue
        base = dict(rows.get(ctx.split()[1], rows["*"]))
        trust = n / (n + TRUST)
        p = {w: trust * k / n for w, k in c.most_common(40) if w in ok}
        for w, b in base.items(): p[w] = p.get(w, 0) + (1 - trust) * b
        top = [x for x in sorted(p.items(), key=lambda x: (-x[1], x[0]))[:KEEP_TWO] if x[1] >= LEAST]
        if [w for w, _ in top[:3]] != [w for w in base][:3]: pairs[ctx] = top
    rows = {k: [x for x in v[:KEEP_ONE] if x[1] >= LEAST] or v[:1] for k, v in rows.items()}
    pairs = {k: v for k, v in pairs.items() if v}

    with open(f"{dict_dir}/en_next.tsv", "w", encoding="utf-8") as out:
        # One sorted run: the keyboard binary-searches the file as it is.
        for ctx, guesses in sorted((rows | pairs).items()):
            cells = " ".join(f"{CASED.get(w, w)} {max(1, round(p * 1000))}" for w, p in guesses)
            out.write(f"{ctx}\t{cells}\n")

    hit1 = hit3 = total = filled = 0
    for t in held:
        for i in range(1, len(t)):
            guess = (pairs.get(f"{t[i-2]} {t[i-1]}") if i > 1 else None) or rows.get(t[i-1])
            filled += guess is not None
            g = [w for w, _ in (guess or rows["*"])[:3]]
            total += 1; hit1 += g[:1] == [t[i]]; hit3 += t[i] in g
    print(f"{len(rows)} words, {len(pairs)} pairs; on {total} unseen words: first guess right {hit1/total:.1%}, "
          f"in the three shown {hit3/total:.1%}, specific context known {filled/total:.1%}")
