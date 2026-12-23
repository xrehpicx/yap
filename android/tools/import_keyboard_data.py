#!/usr/bin/env python3
"""Copies the keyboard data Yap for iPhone keeps in Swift into files the Android app reads.

    python3 android/tools/import_keyboard_data.py --unicode DIR [--ios DIR]

Writes, under android/app/src/main/assets:

    dict/en_glide.txt    the words a swipe can spell, commonest first   (YapGlideWordList.swift)
    dict/en_pairs.txt    which words tend to follow which               (YapGlideContextPairs.swift)
    emoji/emoji.txt      every emoji, its name and what finds it        (YapEmojiCatalogData.swift)

and, under android/app/src/test/resources, real_swipes.txt (YapGlideRealSwipes.swift).

The iPhone's emoji stop at Unicode 15.0, which is all its oldest iOS can draw. Android can ask
whether a phone can draw one, so newer ones are added here. --unicode holds `emoji-test.txt` from
https://unicode.org/Public/emoji/latest and `annotations.json` from cldr-annotations-full/en in
https://github.com/unicode-org/cldr-json.

A line of emoji.txt is `emoji|in the lightest skin tone|Name|words people type|other aliases`.
The other four tones are that one with its tone swapped.
"""
import argparse
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "android/app/src"
CORE = "YapCore/Sources/YapCore/Keyboard"
SWIPES = "YapCore/Tests/YapCoreTests/KeyboardGestureTests/YapGlideRealSwipes.swift"

# The iPhone's drawer order, and Unicode's names for the same groups.
CATEGORIES = [
    ("smileys", "Smileys & Emotion"),
    ("people", "People & Body"),
    ("animals", "Animals & Nature"),
    ("food", "Food & Drink"),
    ("activities", "Activities"),
    ("travel", "Travel & Places"),
    ("objects", "Objects"),
    ("symbols", "Symbols"),
    ("flags", "Flags"),
]
TONES = re.compile("[\U0001F3FB-\U0001F3FF]")
LIGHT = "\U0001F3FB"


def bare(emoji):
    """An emoji without its skin tones, or the mark that asks for the picture and not the text."""
    return re.sub("[\ufe0f\U0001F3FB-\U0001F3FF]", "", emoji)


def listed(folder):
    """Every emoji Unicode lists, as (group, emoji, name), and the all-light form of those with tones."""
    group, rows, light = None, [], {}
    for line in (folder / "emoji-test.txt").read_text("utf-8").split("\n"):
        if line.startswith("# group:"):
            group = line.split(":", 1)[1].strip()
        elif "; fully-qualified" in line:
            emoji, name = re.search(r"# (\S+) E[\d.]+ (.+)$", line).groups()
            tones = TONES.findall(emoji)
            if not tones:
                rows.append((group, emoji, name))
            # Everyone in the picture gets the tone.
            elif set(tones) == {LIGHT} and len(tones) > light.get(bare(emoji), "").count(LIGHT):
                light[bare(emoji)] = emoji
    return rows, light


def literals(path):
    """The multi-line string literals of a Swift file, by the name each is given."""
    found = re.findall(r'let (\w+)(?:: \w+)? = """\n(.*?)\n[ \t]*"""', path.read_text("utf-8"), re.S)
    return {name: [line.strip() for line in body.split("\n")] for name, body in found}


def newer_emoji(folder, rows, known):
    """Those of `rows` that `known` lacks, as (group, line), in Unicode's order."""
    names = json.loads((folder / "annotations.json").read_text("utf-8"))["annotations"]["annotations"]
    known = {bare(emoji) for emoji in known}
    for group, emoji, name in rows:
        # "… facing right" is the same picture turned round: one of each is enough.
        if bare(emoji) in known or "facing right" in name:
            continue
        aliases = names.get(bare(emoji), names.get(emoji, {})).get("default", [])
        aliases = [alias for alias in aliases if alias.lower() != name.lower()]
        yield group, f"{emoji}||{name[0].upper() + name[1:]}||{','.join(aliases)}"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ios", type=Path, default=ROOT / "ios")
    parser.add_argument("--unicode", type=Path, required=True)
    args = parser.parse_args()

    dictionary = APP / "main/assets/dict"
    glide = args.ios / CORE / "Glide"
    for source, target in (("YapGlideWordList", "en_glide.txt"), ("YapGlideContextPairs", "en_pairs.txt")):
        lines = literals(glide / f"{source}.swift")["source"]
        (dictionary / target).write_text("\n".join(lines) + "\n", "utf-8")
        print(target, len(lines), "lines")

    tables = literals(args.ios / CORE / "PowerPack/YapEmojiCatalogData.swift")
    if set(tables) != {key for key, _ in CATEGORIES}:
        raise SystemExit(f"The iPhone's emoji groups have changed: {sorted(tables)}")
    known = {line.split("|", 1)[0] for lines in tables.values() for line in lines}
    rows, light = listed(args.unicode)
    keys = {title: key for key, title in CATEGORIES}
    for group, line in newer_emoji(args.unicode, rows, known):
        tables[keys[group]].append(line)
    for lines in tables.values():
        for i, line in enumerate(lines):
            emoji, _, rest = line.split("|", 2)
            lines[i] = f"{emoji}|{light.get(bare(emoji), '')}|{rest}"
    emoji = APP / "main/assets/emoji"
    emoji.mkdir(exist_ok=True)
    lines = [line for key, _ in CATEGORIES for line in (f"#{key}", *tables[key])]
    (emoji / "emoji.txt").write_text("\n".join(lines) + "\n", "utf-8")
    print("emoji.txt", len(lines) - len(CATEGORIES), "emoji,", len(known), "from the iPhone")

    swift = args.ios / SWIPES
    notice = re.search(r"((?:^//.*\n)+)", swift.read_text("utf-8"), re.M).group(1)
    resources = APP / "test/resources"
    resources.mkdir(exist_ok=True)
    swipes = literals(swift)["source"]
    (resources / "real_swipes.txt").write_text(re.sub("^// ?", "# ", notice, flags=re.M) + "\n".join(swipes) + "\n", "utf-8")
    print("real_swipes.txt", len(swipes), "swipes")


if __name__ == "__main__":
    main()
