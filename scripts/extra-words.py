#!/usr/bin/env python3
"""Whole words 雾凇 has and 万象 lacks, as a table 万象's dictionary can import.

万象 splits names such as 机械迷城 into common words and gets them wrong. Only words of four or
more characters are taken: they appear only when the whole word is typed, so shorter input keeps
万象's own order. Readings are 雾凇's, with the tones 万象 gives each character.

  python3 -I extra-words.py rime-wanxiang-base.zip full.zip momonga_words.dict.yaml
"""
import io
import re
import sys
import unicodedata
import zipfile

NAME = "momonga_words"
NUMBERS = re.compile("[〇零一二三四五六七八九十百千万亿两点年月日号]+")
WORD = re.compile("[\u4e00-\u9fff]{4,}")


def rows(archive, path):
    body = False
    with archive.open(path) as raw:
        for line in io.TextIOWrapper(raw, encoding="utf-8"):
            line = line.rstrip("\r\n")
            if line == "...":
                body = True
            elif body and line and not line.startswith("#"):
                yield line.split("\t")


def plain(syllable):
    # ü keeps its dots: 万象 and 雾凇 both write it as v or ü.
    text = unicodedata.normalize("NFD", syllable.replace("v", "ü"))
    return unicodedata.normalize("NFC", "".join(c for c in text if c not in "\u0300\u0301\u0304\u030c"))


def main(wanxiang_zip, ice_zip, output):
    with zipfile.ZipFile(wanxiang_zip) as wanxiang, zipfile.ZipFile(ice_zip) as ice:
        have, tones = set(), {}
        for path in sorted(wanxiang.namelist()):
            if not re.fullmatch(r"dicts/[a-z0-9_]+\.dict\.yaml", path):
                continue
            for row in rows(wanxiang, path):
                have.add(row[0])
                if path == "dicts/zi.dict.yaml" and len(row) > 1 and len(row[0]) == 1:
                    weight = float(row[2]) if len(row) > 2 and row[2] else 0
                    key = (row[0], plain(row[1]))
                    if key not in tones or tones[key][1] < weight:
                        tones[key] = (row[1], weight)
        words = {}
        for row in rows(ice, "cn_dicts/ext.dict.yaml"):
            word = row[0]
            if word in have or len(row) < 2 or not WORD.fullmatch(word) or NUMBERS.fullmatch(word):
                continue
            syllables = row[1].split(" ")
            if len(syllables) != len(word):
                continue
            found = [tones.get((char, plain(s))) for char, s in zip(word, syllables)]
            if all(found):
                words.setdefault((word, " ".join(f[0] for f in found)), None)
    with open(output, "w", encoding="utf-8", newline="\n") as file:
        file.write("# Words from 雾凇拼音 (https://github.com/iDvel/rime-ice, GPL-3.0) that 万象拼音 lacks.\n"
                   f'---\nname: {NAME}\nversion: "1"\nsort: by_weight\n...\n')
        for word, reading in sorted(words):
            file.write(f"{word}\t{reading}\t1\n")
    print(f"{len(words)} extra words")


if __name__ == "__main__":
    main(*sys.argv[1:])
