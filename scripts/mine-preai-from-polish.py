#!/usr/bin/env python3
"""Measures how much of what local AI polish changes could be done by rule before it runs.

Reads Yap's dictation history, never writes it, and prints counts only: no transcript, word, name,
app or date leaves this script. Pass --unsafe-show-local-examples to print dictated text to this
terminal, on your own machine, for your own eyes.

Two comparisons, over the rows that have both sides:
  raw -> text              everything Yap did to what the recognizer heard
  rawBeforePolish -> text  what polish alone still had to change

With --eval-preai-cmd, `raw` is run through that command and the result is compared with `text`.
"Closure" is the share of dictations polish changed that the command alone already gets right.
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
from collections import Counter
from pathlib import Path

DEFAULT_INPUT = Path.home() / "Library/Application Support/yap/history.jsonl"
BUCKETS = [(0, 0, "0"), (1, 1, "1"), (2, 2, "2"), (3, 5, "3-5"), (6, 10, "6-10"), (11, 20, "11-20"), (21, None, "21+")]
TOKEN = re.compile(r"\w+(?:['’]\w+)*|[^\w\s]")
FILLERS = {"um", "uh", "uhm", "erm", "hmm", "like", "basically", "actually", "so", "well", "okay"}
GREETINGS = {"hello", "hey", "hi"}


def read_rows(path):
    """History rows and the number of lines that were not one. The file is only ever opened to read."""
    rows, bad = [], 0
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if not line.strip():
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                bad += 1
                continue
            if isinstance(row, dict) and isinstance(row.get("text"), str) and row["text"].strip():
                rows.append(row)
            else:
                bad += 1
    return rows, bad


def field(row, name):
    value = row.get(name)
    return value if isinstance(value, str) and value.strip() else None


def tokens(text):
    return TOKEN.findall(text.replace("’", "'"))


def is_word(token):
    return token[0].isalnum() or token[0] == "_"


def distance(before, after):
    """Levenshtein distance in tokens."""
    if before == after:
        return 0
    previous = list(range(len(after) + 1))
    for i, a in enumerate(before, 1):
        current = [i]
        for j, b in enumerate(after, 1):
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
    for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, lower_a, lower_b, autojunk=False).get_opcodes():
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


def compare(title, pairs, examples):
    changed = [(a, b) for a, b in pairs if a.strip() != b.strip()]
    print(f"\n{title}")
    print(f"  compared {len(pairs)}, changed {len(changed)} ({percent(len(changed), len(pairs))})")
    if not changed:
        return
    counts, kinds = Counter(), Counter()
    for before, after in changed:
        edits = distance(tokens(before), tokens(after))
        counts[next(label for low, high, label in BUCKETS if edits >= low and (high is None or edits <= high))] += 1
        kinds.update(families(before, after) or {"other"})
    print("  edit distance in tokens")
    for _, _, label in BUCKETS:
        if counts[label]:
            print(f"    {label:>5}  {counts[label]:>5}  {'#' * max(1, round(40 * counts[label] / len(changed)))}")
    print("  kinds of edit (a dictation can have several)")
    for kind, count in sorted(kinds.items(), key=lambda item: (-item[1], item[0])):
        print(f"    {kind:<26}{count:>5}  {percent(count, len(changed))}")
    for before, after in changed[:examples]:
        print(f"    - {json.dumps(before, ensure_ascii=False)}\n    + {json.dumps(after, ensure_ascii=False)}")


def run_command(command, said, timeout):
    """`command`'s answer to every text in `said`. Nothing it prints is repeated: it may quote a dictation."""
    feed = "".join(json.dumps(text) + "\n" for text in said)
    try:
        done = subprocess.run(
            shlex.split(command), input=feed, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=timeout)
    except (OSError, ValueError) as error:
        sys.exit(f"--eval-preai-cmd could not be started ({type(error).__name__})")
    except subprocess.TimeoutExpired:
        sys.exit(f"--eval-preai-cmd took longer than {timeout:g} seconds")
    if done.returncode != 0:
        sys.exit(f"--eval-preai-cmd failed with exit code {done.returncode}")
    try:
        answers = [json.loads(line) for line in done.stdout.splitlines() if line.strip()]
    except json.JSONDecodeError:
        sys.exit("--eval-preai-cmd must print one JSON string per line")
    if len(answers) != len(said) or not all(isinstance(answer, str) for answer in answers):
        sys.exit(f"--eval-preai-cmd was given {len(said)} lines and gave back {len(answers)}")
    return answers


def closure(rows, answers, examples):
    """`rows` are (raw, rawBeforePolish or None, text)."""
    exact = sum(1 for (_, _, text), answer in zip(rows, answers) if answer.strip() == text.strip())
    print("\nRules alone (--eval-preai-cmd) -> text")
    print(f"  dictations {len(rows)}, already exactly right {exact} ({percent(exact, len(rows))})")
    polished = [(before, text, answer) for (_, before, text), answer in zip(rows, answers)
                if before and before.strip() != text.strip()]
    closed = [row for row in polished if row[2].strip() == row[1].strip()]
    print(f"  changed by polish {len(polished)}, closed by the rules {len(closed)}")
    print(f"  closure rate {percent(len(closed), len(polished))}")
    total = lambda pick: sum(distance(tokens(pick(row)), tokens(row[1])) for row in polished)
    if polished:
        print(f"  tokens polish still had to edit: {total(lambda r: r[0])} recorded, {total(lambda r: r[2])} with these rules")
    # Rules that stray from a text polish left alone are the ones to worry about.
    kept = [(text, answer) for (_, before, text), answer in zip(rows, answers) if not before]
    strayed = sum(1 for text, answer in kept if answer.strip() != text.strip())
    print(f"  not changed by polish {len(kept)}, different with these rules {strayed} ({percent(strayed, len(kept))})")
    left = Counter(kind for _, text, answer in polished if answer.strip() != text.strip() for kind in families(answer, text) or {"other"})
    if left:
        print("  kinds of edit left for polish")
        for kind, count in sorted(left.items(), key=lambda item: (-item[1], item[0])):
            print(f"    {kind:<26}{count:>5}")
    for _, text, answer in [row for row in polished if row[2].strip() != row[1].strip()][:examples]:
        print(f"    - {json.dumps(answer, ensure_ascii=False)}\n    + {json.dumps(text, ensure_ascii=False)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--input", type=Path, default=DEFAULT_INPUT, help="history to read (default: Yap's own)")
    parser.add_argument("--limit", type=int, default=0, metavar="N", help="only the newest N dictations")
    parser.add_argument("--eval-preai-cmd", metavar="CMD", help="command that formats text by rule, see above")
    parser.add_argument("--eval-timeout", type=float, default=600, metavar="SECONDS")
    parser.add_argument("--unsafe-show-local-examples", type=int, nargs="?", const=5, default=0, metavar="N",
                        help="PRINTS DICTATED TEXT: up to N examples per section (default 5)")
    options = parser.parse_args()

    try:
        rows, bad = read_rows(options.input)
    except OSError as error:
        sys.exit(f"cannot read the history: {error.strerror}")
    if options.limit > 0:
        rows = rows[-options.limit:]
    examples = max(0, options.unsafe_show_local_examples)
    if examples:
        print("WARNING: dictated text follows. Do not share this output.", file=sys.stderr)

    print(f"dictations {len(rows)}, unreadable lines {bad}")
    if not rows:
        return
    # `raw` is left out of the history when it is the same as `text`, and `rawBeforePolish` when polish changed nothing.
    compare("raw -> text", [(field(r, "raw") or r["text"], r["text"]) for r in rows], examples)
    polished = [(field(r, "rawBeforePolish"), r["text"]) for r in rows if field(r, "rawBeforePolish")]
    print(f"\npolish changed {len(polished)} of {len(rows)} dictations ({percent(len(polished), len(rows))})")
    compare("rawBeforePolish -> text", polished, examples)
    if options.eval_preai_cmd:
        said = [field(r, "raw") or r["text"] for r in rows]
        answers = run_command(options.eval_preai_cmd, said, options.eval_timeout)
        closure([(a, field(r, "rawBeforePolish"), r["text"]) for a, r in zip(said, rows)], answers, examples)


if __name__ == "__main__":
    main()
