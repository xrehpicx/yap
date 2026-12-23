#!/usr/bin/env python3
"""Measures how much of what local AI polish changes could be done by rule before it runs.

Reads Yap's dictation history, never writes it, and prints counts only: no transcript, word, name,
app or date leaves this script, and no option changes that.

Two comparisons, over the rows that have both sides:
  raw -> text              everything Yap did to what the recognizer heard
  rawBeforePolish -> text  what polish alone still had to change

With --eval-preai-cmd, `raw` is run through that command and the result is compared with `text`.
"Closure" is the share of dictations polish changed that the command alone already gets right.
A history line over 64 KiB is skipped, and two texts that differ over a stretch of more than 200 tokens
are counted as too long to measure, so no single dictation can take up much memory or time.

The command gets one JSON string per line on stdin and answers with one JSON string per line:

  scripts/mine-preai-from-polish.py \\
      --eval-preai-cmd "native/.build/release/yap-helper lab format --stdin"

Needs Python 3.9 and nothing else.
"""

import argparse
import difflib
import json
import re
import shlex
import subprocess
import sys
from collections import Counter, deque
from pathlib import Path

DEFAULT_INPUT = Path.home() / "Library/Application Support/yap/history.jsonl"
BUCKETS = [(0, 0, "0"), (1, 1, "1"), (2, 2, "2"), (3, 5, "3-5"), (6, 10, "6-10"), (11, 20, "11-20"), (21, None, "21+")]
TOKEN = re.compile(r"\w+(?:['’]\w+)*|[^\w\s]")
FILLERS = {"um", "uh", "uhm", "erm", "hmm", "like", "basically", "actually", "so", "well", "okay"}
GREETINGS = {"hello", "hey", "hi"}
MAX_LINE_BYTES = 64 * 1024
MAX_COMPARED_TOKENS = 200
TOO_LONG = "too long"


def read_lines(handle):
    """Every line of a binary file, or None for one over MAX_LINE_BYTES, which is never held in full."""
    while True:
        line = handle.readline(MAX_LINE_BYTES + 1)
        if not line:
            return
        if line.endswith(b"\n") or len(line) <= MAX_LINE_BYTES:
            yield line
            continue
        while line and not line.endswith(b"\n"):
            line = handle.readline(MAX_LINE_BYTES)
        yield None


def read_rows(path, limit=0):
    """The newest `limit` dictations (0 is all) as (raw, rawBeforePolish or None, text), then the number of
    lines that were not one, and of lines that were too long. The file is only ever opened to read."""
    rows, bad, oversized = deque(maxlen=limit or None), 0, 0
    with open(path, "rb") as handle:
        for line in read_lines(handle):
            if line is None:
                oversized += 1
                continue
            if not line.strip():
                continue
            try:
                row = json.loads(line.decode("utf-8"))
            except (ValueError, RecursionError):
                bad += 1
                continue
            text = field(row, "text") if isinstance(row, dict) else None
            if text is None:
                bad += 1
                continue
            # `raw` is left out of the history when it is the same as `text`, `rawBeforePolish` when polish changed nothing.
            rows.append((field(row, "raw") or text, field(row, "rawBeforePolish"), text))
    return list(rows), bad, oversized


def field(row, name):
    value = row.get(name)
    return value if isinstance(value, str) and value.strip() else None


def tokens(text):
    return TOKEN.findall(text.replace("’", "'"))


def is_word(token):
    return token[0].isalnum() or token[0] == "_"


def differing(before, after):
    """(start, end in before, end in after) of what is left without the tokens both begin and end with."""
    start, shorter = 0, min(len(before), len(after))
    while start < shorter and before[start] == after[start]:
        start += 1
    end = 0
    while end < shorter - start and before[-1 - end] == after[-1 - end]:
        end += 1
    return start, len(before) - end, len(after) - end


def comparable(start, end_a, end_b):
    """Whether a stretch is short enough for work that grows with the product of its lengths."""
    return max(end_a, end_b) - start <= MAX_COMPARED_TOKENS


def distance(before, after):
    """Levenshtein distance in tokens, or None when the texts differ over too long a stretch to measure."""
    start, end_a, end_b = differing(before, after)
    if not comparable(start, end_a, end_b):
        return None
    longer, shorter = sorted((before[start:end_a], after[start:end_b]), key=len, reverse=True)
    previous = list(range(len(shorter) + 1))
    for i, a in enumerate(longer, 1):
        current = [i]
        for j, b in enumerate(shorter, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a != b)))
        previous = current
    return previous[-1]


def families(before, after):
    """The kinds of edit between two texts, each counted once per dictation."""
    a, b = tokens(before), tokens(after)
    found = set()
    if a == b:
        return {"spacing"} if before.strip() != after.strip() else set()
    if before.count("\n") != after.count("\n"):
        found.add("line breaks and lists")
    words_a, words_b = [t for t in a if is_word(t)], [t for t in b if is_word(t)]
    if [t for t in a if not is_word(t)] != [t for t in b if not is_word(t)]:
        found.add("punctuation")
        if after.rstrip().endswith("?") and not before.rstrip().endswith("?"):
            found.add("question mark at the end")
        if after.rstrip().endswith(".") and before.rstrip()[-1:].isalnum():
            found.add("period at the end")
    lower_a, lower_b = [t.lower() for t in words_a], [t.lower() for t in words_b]
    if lower_a == lower_b:
        if words_a != words_b:
            found.add("capitals only")
        return found
    pair = lambda words: sum(1 for x, y in zip(words, words[1:]) if (x, y) == ("i", "mean"))
    if pair(lower_a) > pair(lower_b):
        found.add('"I mean" removed')
    start, end_a, end_b = differing(lower_a, lower_b)
    if not comparable(start, end_a, end_b):
        return found | {"words changed, too long to sort"}
    matcher = difflib.SequenceMatcher(None, lower_a[start:end_a], lower_b[start:end_b], autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        i1, i2, j1, j2 = i1 + start, i2 + start, j1 + start, j2 + start
        gone, new = lower_a[i1:i2], lower_b[j1:j2]
        if tag == "delete":
            if set(gone) <= FILLERS:
                found.add("fillers removed")
            elif gone == lower_a[i2:i2 + len(gone)] or gone == lower_a[max(0, i1 - len(gone)):i1]:
                found.add("greeting said twice" if set(gone) <= GREETINGS else "repeat removed")
            else:
                found.add("words removed")
        elif tag == "insert":
            found.add("article added" if set(new) <= {"a", "an", "the"} else "words added")
        elif tag == "replace":
            if "".join(gone) == "".join(new):
                found.add("joined or split word")
            elif any(c.isdigit() for t in gone + new for c in t):
                found.add("numbers")
            else:
                found.add("words swapped")
    return found


def percent(part, total):
    return f"{100 * part / total:.1f}%" if total else "n/a"


def bucket(edits):
    if edits is None:
        return TOO_LONG
    return next(label for low, high, label in BUCKETS if edits >= low and (high is None or edits <= high))


def compare(title, pairs):
    changed = [(a, b) for a, b in pairs if a.strip() != b.strip()]
    print(f"\n{title}")
    print(f"  compared {len(pairs)}, changed {len(changed)} ({percent(len(changed), len(pairs))})")
    if not changed:
        return
    counts, kinds = Counter(), Counter()
    for before, after in changed:
        counts[bucket(distance(tokens(before), tokens(after)))] += 1
        kinds.update(families(before, after) or {"other"})
    print("  edit distance in tokens")
    for label in [label for _, _, label in BUCKETS] + [TOO_LONG]:
        if counts[label]:
            print(f"    {label:>8}  {counts[label]:>5}  {'#' * max(1, round(40 * counts[label] / len(changed)))}")
    print("  kinds of edit (a dictation can have several)")
    for kind, count in sorted(kinds.items(), key=lambda item: (-item[1], item[0])):
        print(f"    {kind:<32}{count:>5}  {percent(count, len(changed))}")


def run_command(command, said, timeout):
    """`command`'s answer to every text in `said`. Nothing it prints is repeated: it may quote a dictation."""
    feed = "".join(json.dumps(text) + "\n" for text in said)
    try:
        done = subprocess.run(
            shlex.split(command), input=feed, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            encoding="utf-8", timeout=timeout)
    except (OSError, ValueError) as error:
        sys.exit(f"--eval-preai-cmd could not be started ({type(error).__name__})")
    except subprocess.TimeoutExpired:
        sys.exit(f"--eval-preai-cmd took longer than {timeout:g} seconds")
    if done.returncode != 0:
        sys.exit(f"--eval-preai-cmd failed with exit code {done.returncode}")
    try:
        answers = [json.loads(line) for line in done.stdout.split("\n") if line.strip()]
    except json.JSONDecodeError:
        sys.exit("--eval-preai-cmd must print one JSON string per line")
    if len(answers) != len(said) or not all(isinstance(answer, str) for answer in answers):
        sys.exit(f"--eval-preai-cmd was given {len(said)} lines and gave back {len(answers)}")
    return answers


def closure(rows, answers):
    """`rows` are (raw, rawBeforePolish or None, text)."""
    exact = sum(1 for (_, _, text), answer in zip(rows, answers) if answer.strip() == text.strip())
    print("\nRules alone (--eval-preai-cmd) -> text")
    print(f"  dictations {len(rows)}, already exactly right {exact} ({percent(exact, len(rows))})")
    polished = [(before, text, answer) for (_, before, text), answer in zip(rows, answers)
                if before and before.strip() != text.strip()]
    closed = [row for row in polished if row[2].strip() == row[1].strip()]
    print(f"  changed by polish {len(polished)}, closed by the rules {len(closed)}")
    print(f"  closure rate {percent(len(closed), len(polished))}")
    edits = [(distance(tokens(before), tokens(text)), distance(tokens(answer), tokens(text))) for before, text, answer in polished]
    measured = [pair for pair in edits if None not in pair]
    if measured:
        recorded, now = (sum(side) for side in zip(*measured))
        print(f"  tokens polish still had to edit: {recorded} recorded, {now} with these rules")
    if len(measured) < len(edits):
        print(f"  too long to count tokens in {len(edits) - len(measured)}")
    # Rules that stray from a text polish left alone are the ones to worry about.
    kept = [(text, answer) for (_, before, text), answer in zip(rows, answers) if not before]
    strayed = sum(1 for text, answer in kept if answer.strip() != text.strip())
    print(f"  not changed by polish {len(kept)}, different with these rules {strayed} ({percent(strayed, len(kept))})")
    left = Counter(kind for _, text, answer in polished if answer.strip() != text.strip() for kind in families(answer, text) or {"other"})
    if left:
        print("  kinds of edit left for polish")
        for kind, count in sorted(left.items(), key=lambda item: (-item[1], item[0])):
            print(f"    {kind:<32}{count:>5}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--input", type=Path, default=DEFAULT_INPUT, help="history to read (default: Yap's own)")
    parser.add_argument("--limit", type=int, default=0, metavar="N", help="only the newest N dictations")
    parser.add_argument("--eval-preai-cmd", metavar="CMD", help="command that formats text by rule, see above")
    parser.add_argument("--eval-timeout", type=float, default=600, metavar="SECONDS")
    options = parser.parse_args()

    try:
        rows, bad, oversized = read_rows(options.input, max(0, options.limit))
    except OSError as error:
        sys.exit(f"cannot read the history: {error.strerror}")

    print(f"dictations {len(rows)}, unreadable lines {bad}, lines over {MAX_LINE_BYTES // 1024} KiB {oversized}")
    if not rows:
        return
    compare("raw -> text", [(raw, text) for raw, _, text in rows])
    polished = [(before, text) for _, before, text in rows if before]
    print(f"\npolish changed {len(polished)} of {len(rows)} dictations ({percent(len(polished), len(rows))})")
    compare("rawBeforePolish -> text", polished)
    if options.eval_preai_cmd:
        closure(rows, run_command(options.eval_preai_cmd, [raw for raw, _, _ in rows], options.eval_timeout))


if __name__ == "__main__":
    main()
