#!/usr/bin/env python3
"""Tests for mine-preai-from-polish.py, on made-up dictations only: python3 scripts/test_mine_preai_from_polish.py"""

import importlib.util
import json
import random
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("mine-preai-from-polish.py")
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("mine_preai", SCRIPT)
mine = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mine)

ECHO = f'"{sys.executable}" -c "import sys; sys.stdout.write(sys.stdin.read())"'
SECRETS = ["zanzibar", "quokka", "Quokka", "com.example.secretapp", "2026-01-02"]
ROWS = [
    {"text": "Zanzibar is ready.", "raw": "um zanzibar is ready", "rawBeforePolish": "Zanzibar is ready",
     "appBundleID": "com.example.secretapp", "at": "2026-01-02T03:04:05Z"},
    {"text": "Is the quokka here?", "raw": "is the the quokka here", "rawBeforePolish": "Is the quokka here"},
    {"text": "Quokka notes"},
]


def full_distance(a, b):
    """The textbook table, to check the shortened one against."""
    table = [[i + j if i * j == 0 else 0 for j in range(len(b) + 1)] for i in range(len(a) + 1)]
    for i in range(1, len(a) + 1):
        for j in range(1, len(b) + 1):
            table[i][j] = min(table[i - 1][j] + 1, table[i][j - 1] + 1, table[i - 1][j - 1] + (a[i - 1] != b[j - 1]))
    return table[-1][-1]


class MinePreAITests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.history = Path(folder.name) / "history.jsonl"

    def write(self, *lines):
        self.history.write_bytes(b"\n".join(line if isinstance(line, bytes) else json.dumps(line).encode() for line in lines) + b"\n")

    def run_script(self, *arguments):
        return subprocess.run([sys.executable, str(SCRIPT), "--input", str(self.history), *arguments],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", timeout=120)

    def test_only_counts_are_printed_and_the_history_is_untouched(self):
        self.write(*ROWS, b'{"text": "zanzibar')
        before = self.history.read_bytes()
        for arguments in [], ["--limit", "2"], ["--eval-preai-cmd", ECHO], ["--eval-preai-cmd", "false"]:
            done = self.run_script(*arguments)
            for secret in SECRETS:
                self.assertNotIn(secret, done.stdout + done.stderr)
        self.assertEqual(self.history.read_bytes(), before)
        done = self.run_script("--eval-preai-cmd", ECHO)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("dictations 3, unreadable lines 1, lines over 64 KiB 0", done.stdout)
        self.assertIn("polish changed 2 of 3 dictations", done.stdout)
        self.assertIn("closure rate 0.0%", done.stdout)

    def test_there_is_no_option_that_prints_dictations(self):
        self.write(*ROWS)
        for flag in "--unsafe-show-local-examples", "--unsafe-show-local-examples=5", "--unsafe":
            done = self.run_script(flag)
            self.assertEqual(done.returncode, 2)
            self.assertIn("unrecognized arguments", done.stderr)
            self.assertEqual(done.stdout, "")
        self.assertNotIn("unsafe", self.run_script("--help").stdout)

    def test_a_line_over_the_limit_is_skipped_and_the_next_one_is_read(self):
        def line(size):
            return json.dumps({"text": "a" * (size - len('{"text": ""}'))}).encode()

        limit = mine.MAX_LINE_BYTES
        self.assertEqual(len(line(limit)), limit)
        self.write(line(limit), line(limit + 1), line(limit * 2), line(limit * 3 + 7), ROWS[2])
        rows, bad, oversized = mine.read_rows(self.history)
        self.assertEqual([len(text) for _, _, text in rows], [limit - 12, len("Quokka notes")])
        self.assertEqual((bad, oversized), (0, 3))
        self.history.write_bytes(line(limit + 1))
        self.assertEqual(mine.read_rows(self.history), ([], 0, 1), "without a newline at the end")

    def test_broken_lines_are_counted(self):
        self.write(b"[" * 60_000, b'{"text": "\xff"}', b"[]", {"text": " "}, {"raw": "x"}, b"", *ROWS)
        rows, bad, oversized = mine.read_rows(self.history)
        self.assertEqual((len(rows), bad, oversized), (3, 5, 0))
        self.assertEqual(mine.read_rows(self.history, 1)[0], [("Quokka notes", None, "Quokka notes")])

    def test_the_distance_is_exact_up_to_the_limit(self):
        chance = random.Random(7)
        for _ in range(300):
            a, b = ([chance.choice("abc") for _ in range(chance.randrange(12))] for _ in range(2))
            self.assertEqual(mine.distance(a, b), full_distance(a, b), (a, b))
        most = mine.MAX_COMPARED_TOKENS
        self.assertEqual(mine.distance(["a"] * most, ["b"] * most), most)
        self.assertIsNone(mine.distance(["a"] * (most + 1), ["b"]))
        self.assertIsNone(mine.distance([], ["b"] * (most + 1)))
        long = ["a", "b"] * 5_000
        self.assertEqual(mine.distance(long, long[:4_000] + ["c"] + long[4_000:]), 1, "one edit in a long dictation")

    def test_the_kinds_of_edit(self):
        for before, after, kinds in [
            ("hello hello this is it", "hello this is it", {"greeting said twice"}),
            ("we go go now", "we go now", {"repeat removed"}),
            ("so we go", "we go", {"fillers removed"}),
            ("open github", "open GitHub", {"capitals only"}),
            ("is it on", "is it on?", {"punctuation", "question mark at the end"}),
        ]:
            self.assertEqual(mine.families(before, after), kinds, before)
        self.assertEqual(mine.families("a " * 300, "b " * 300), {"words changed, too long to sort"})

    def test_long_dictations_take_no_quadratic_time(self):
        # Without a limit these need about 10^9 steps, which is minutes.
        a, b = " ".join(["ab"] * 10_000), " ".join(["cd"] * 10_000)
        self.write(*[{"text": a, "raw": b}] * 20, *ROWS)
        start = time.process_time()
        rows, _, _ = mine.read_rows(self.history)
        self.assertEqual(len(rows), 23)
        for raw, _, text in rows:
            mine.distance(mine.tokens(raw), mine.tokens(text))
            mine.families(raw, text)
        self.assertLess(time.process_time() - start, 5)
        done = self.run_script("--eval-preai-cmd", ECHO)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertRegex(done.stdout, r"too long +20 ")

    def test_an_answer_may_hold_a_line_separator(self):
        self.assertEqual(mine.run_command(f"\"{sys.executable}\" -c \"print('\\\"a' + chr(0x2028) + 'b\\\"')\"", ["x"], 30), ["a b"])


if __name__ == "__main__":
    unittest.main()
