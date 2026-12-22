"""Builds a long-context test set, in nova-eval's format, from HC3-Chinese's human answers.

nova-eval's context column stops at 30 characters, so it cannot show whether 50, 120 or 150
characters before the cursor help. HC3-Chinese (Hello-SimpleAI, CC-BY-SA-4.0) has long answers
written by people. Each row here is one clause of an answer: a run of 6 to 30 Han characters with
punctuation on both sides and at least 150 characters of the same answer before it.

  python3 -I longctx.py [--lib DIR] OUT.tsv FILE.jsonl... [--per-file 200] [--seed 1]

--lib puts a folder with pypinyin first on the module path (python3 -I ignores PYTHONPATH).
Tests/NovaEval/run.sh runs it for the long set with HC3-Chinese 09a687b's baike, open_qa and
psychology files and pypinyin 0.55.0, and checks that the rows are the ones the nova-lm prototype
(prototypes/nova-lm/longctx.py, where this comes from) scored.

The pinyin comes from pypinyin's lazy_pinyin, as nova-eval made its own (pypinyin's mistakes on
polyphones hit every setup alike). Columns: id, split ("long"), domain (the file's name),
sentence, zrm (empty), pinyin, context (the 150 characters before the clause, white space folded).
"""
import json
import random
import re
import sys
from pathlib import Path

if "--lib" in sys.argv:
    i = sys.argv.index("--lib")
    sys.path.insert(0, sys.argv[i + 1])
    del sys.argv[i:i + 2]
sys.dont_write_bytecode = True

from pypinyin import Style, lazy_pinyin  # noqa: E402

HAN = re.compile(r"[\u4e00-\u9fff]{6,30}")
PUNCT = set("，。！？；：、“”‘’（）《》「」…—,.!?;:()")
SPACE = re.compile(r"\s+")
CONTEXT = 150


def clauses(text):
    for m in HAN.finditer(text):
        a, b = m.start(), m.end()
        if a < CONTEXT or text[a - 1] not in PUNCT or (b < len(text) and text[b] not in PUNCT):
            continue
        if a > 0 and "\u4e00" <= text[a - 1] <= "\u9fff":  # not the tail of a longer run
            continue
        yield a, b


def main():
    args = sys.argv[1:]
    per_file, seed = 200, 1
    if "--per-file" in args:
        i = args.index("--per-file")
        per_file = int(args[i + 1])
        del args[i:i + 2]
    if "--seed" in args:
        i = args.index("--seed")
        seed = int(args[i + 1])
        del args[i:i + 2]
    out, files = args[0], args[1:]
    rng = random.Random(seed)
    rows, seen = [], set()
    for path in files:
        domain = Path(path).stem
        picks = []
        with open(path, encoding="utf-8") as f:
            for line in f:
                for answer in json.loads(line).get("human_answers") or []:
                    if isinstance(answer, list):
                        answer = "".join(a for a in answer if isinstance(a, str))
                    if not isinstance(answer, str):
                        continue
                    text = SPACE.sub(" ", answer).strip()
                    spans = list(clauses(text))
                    if spans:
                        a, b = rng.choice(spans)
                        picks.append((text[a:b], text[a - CONTEXT:a]))
        rng.shuffle(picks)
        n = 0
        for sentence, context in picks:
            if n == per_file or sentence in seen:
                continue
            syllables = lazy_pinyin(sentence, style=Style.NORMAL, v_to_u=False)
            if len(syllables) != len(sentence) or not all(s.isascii() and s.isalpha() for s in syllables):
                continue
            seen.add(sentence)
            rows.append((domain, sentence, " ".join(syllables), context))
            n += 1
    with open(out, "w", encoding="utf-8") as f:
        f.write("id\tsplit\tdomain\tsentence\tzrm\tpinyin\tcontext\n")
        for i, (domain, sentence, pinyin, context) in enumerate(rows, 1):
            f.write(f"{i}\tlong\t{domain}\t{sentence}\t\t{pinyin}\t{context}\n")
    print(f"{len(rows)} rows", file=sys.stderr)


if __name__ == "__main__":
    main()
