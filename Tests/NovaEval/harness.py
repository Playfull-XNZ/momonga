#!/usr/bin/env python3
"""The parallel replay and the report of Tests/NovaEval/run.sh.

  harness.py replay --bin B --root R --shared S --data D --work W --out O --jobs N --limit L
                    [--splits "eval0 ..."] --title T --note NOTE -- REPLAY_OPTIONS...
      Types D's sentences with nova-eval's rime_replay B in N processes at once, each in its own
      copy of the deployed Rime folder R, and writes O/out.tsv (id<TAB>first candidate, for
      nova-eval's scorer), O/times.tsv (id<TAB>seconds since the previous answer<TAB>1 for a
      process's first answer, which includes its start) and O/meta.json. With --splits, only
      those values of D's split column, added to the answers O already has.
  harness.py merge --data D NEW INTO
      Adds NEW's rows to INTO's, by id (the first column), in D's order.
  harness.py report --nova NOVA --dist DIST SETUP...
      Scores each DIST/SETUP/out.tsv with the functions of NOVA/nova_eval/score.py, also by
      sentence length, and writes DIST/SETUP/results.tsv, DIST/summary.md and DIST/summary.json.
"""
import argparse
import importlib.util
import json
import os
import shutil
import statistics
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True

LENGTHS = [(5, 6), (7, 8), (9, 10), (11, 12), (13, 15), (16, 20), (21, 99)]


def keys_of(row, keys, sep):
    """The keys rime_replay sends for a row (its pinyin_keys for the pinyin column)."""
    if keys == "zrm":
        return row["zrm"]
    out = []
    for i, syllable in enumerate(row["pinyin"].split(" ")):
        if sep == "auto" and i and syllable[:1] in ("a", "o", "e"):
            out.append("'")
        out.append(syllable)
    return "".join(out)


def option(options, name, default):
    return options[options.index(name) + 1] if name in options else default


def copy_root(source, target):
    # The grammar model is only read, so every copy can share one file and its cached pages.
    def copy(src, dst):
        if src.endswith(".gram"):
            os.link(src, dst)
        else:
            shutil.copy2(src, dst)
    shutil.copytree(source, target, symlinks=True, copy_function=copy)


def replay(a):
    with open(a.data, encoding="utf-8", newline="") as f:
        lines = f.read().split("\n")
    header, rows = lines[0], [line for line in lines[1:] if line]
    order = [row.split("\t", 1)[0] for row in rows]
    if a.splits:
        column, wanted = header.split("\t").index("split"), set(a.splits.split())
        rows = [row for row in rows if row.split("\t")[column] in wanted]
    if a.limit > 0:
        rows = rows[:a.limit]
    options = a.options[1:] if a.options[:1] == ["--"] else a.options
    meta_path = os.path.join(a.out, "meta.json")
    earlier = None
    if a.splits and os.path.exists(meta_path):
        with open(meta_path, encoding="utf-8") as f:
            earlier = json.load(f)
        if earlier["options"] != options:
            sys.exit(f"{a.out} has answers typed with {' '.join(earlier['options'])}")
    jobs = max(1, min(a.jobs, len(rows)))
    shards = []
    for k in range(jobs):
        folder = os.path.join(a.work, f"shard-{k}")
        os.makedirs(folder)
        copy_root(a.root, os.path.join(folder, "user"))
        with open(os.path.join(folder, "data.tsv"), "w", encoding="utf-8") as f:
            f.write("\n".join([header] + rows[k::jobs]) + "\n")
        shards.append(folder)

    def read(proc, sink):
        for line in proc.stdout:
            sink.append((time.monotonic(), line.rstrip("\n")))

    started = time.time()
    load = os.getloadavg()[0]
    running = []
    for folder in shards:
        command = ["nice", "-n", "15", a.bin] + options + [
            "--shared", a.shared, os.path.join(folder, "user"), os.path.join(folder, "data.tsv")]
        stderr = open(os.path.join(folder, "stderr.log"), "w")
        sink = []
        begin = time.monotonic()
        proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=stderr, text=True, encoding="utf-8")
        reader = threading.Thread(target=read, args=(proc, sink))
        reader.start()
        running.append((proc, reader, sink, begin, stderr))
    shown = time.monotonic()
    while any(proc.poll() is None for proc, *_ in running):
        time.sleep(1)
        if time.monotonic() - shown >= 60:
            shown = time.monotonic()
            done = sum(len(sink) for _, _, sink, _, _ in running)
            print(f"  {done}/{len(rows)} sentences after {time.time() - started:.0f} s", flush=True)
    answers = {}
    failed = False
    for k, (proc, reader, sink, begin, stderr) in enumerate(running):
        proc.wait()
        reader.join()
        stderr.close()
        if proc.returncode:
            print(f"rime_replay failed in {shards[k]} (exit {proc.returncode})", file=sys.stderr)
            failed = True
        previous = begin
        for i, (when, line) in enumerate(sink):
            sid, _, text = line.partition("\t")
            answers[sid] = (text, when - previous, i == 0)
            previous = when
    wall = time.time() - started

    # librime's errors, such as a Lua script that couldn't load, change what a setup types.
    errors = {}
    for folder in shards:
        with open(os.path.join(folder, "stderr.log"), encoding="utf-8", errors="replace") as f:
            for line in f:
                if line[:1] in "EF" and line[1:2].isdigit():
                    message = line.split("] ", 1)[-1].strip()
                    errors[message] = errors.get(message, 0) + 1
    os.makedirs(a.out, exist_ok=True)
    if earlier:
        for count, message in read_tsv(os.path.join(a.out, "errors.txt")):
            errors[message] = errors.get(message, 0) + int(count)
    with open(os.path.join(a.out, "errors.txt"), "w", encoding="utf-8") as f:
        for message, count in sorted(errors.items(), key=lambda item: -item[1]):
            f.write(f"{count}\t{message}\n")
    if errors:
        print(f"librime reported {sum(errors.values())} errors, see {a.out}/errors.txt", file=sys.stderr)

    ids = [row.split("\t", 1)[0] for row in rows]
    missing = [sid for sid in ids if sid not in answers]
    if failed or missing:
        print(f"{len(missing)} sentences have no answer", file=sys.stderr)
        sys.exit(1)
    lines = {"out.tsv": {sid: f"{sid}\t{answers[sid][0]}\n" for sid in ids},
             "times.tsv": {sid: f"{sid}\t{answers[sid][1]:.4f}\t{int(answers[sid][2])}\n" for sid in ids}}
    for name, new in lines.items():
        merge_lines(order, os.path.join(a.out, name), new, keep=earlier is not None)
    part = {"splits": a.splits or "all", "sentences": len(ids), "jobs": jobs, "note": a.note,
            "started": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(started)),
            "wall_seconds": round(wall, 1), "load": [round(load, 1), round(os.getloadavg()[0], 1)]}
    parts = (earlier.get("parts", []) if earlier else []) + [part]
    with open(os.path.join(a.out, "out.tsv"), encoding="utf-8") as f:
        typed = sum(1 for line in f if line.strip())
    meta = {"title": a.title, "note": a.note, "options": options, "jobs": jobs, "sentences": typed,
            "started": parts[0]["started"], "wall_seconds": round(sum(p["wall_seconds"] for p in parts), 1),
            "load": [x for p in parts for x in p["load"]], "librime_errors": sum(errors.values()), "parts": parts}
    with open(meta_path, "w", encoding="utf-8") as f:
        json.dump(meta, f, ensure_ascii=False, indent=1)
    print(f"{len(ids)} sentences in {wall:.0f} s with {jobs} processes; {typed} typed in all")


def merge_lines(order, path, new, keep):
    """Writes path with new's lines and, if keep, the lines it had for other ids, in data order."""
    lines = {}
    if keep and os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            lines = {line.split("\t", 1)[0]: line for line in f if line.strip()}
    lines.update(new)
    with open(path, "w", encoding="utf-8") as f:
        f.writelines(lines[sid] for sid in order if sid in lines)


def merge(a):
    with open(a.data, encoding="utf-8") as f:
        order = [line.split("\t", 1)[0] for line in f.read().split("\n")[1:] if line]
    with open(a.new, encoding="utf-8") as f:
        new = {line.split("\t", 1)[0]: line for line in f if line.strip()}
    merge_lines(order, a.into, new, keep=True)


def load_scorer(nova):
    spec = importlib.util.spec_from_file_location("nova_eval_score", os.path.join(nova, "nova_eval", "score.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_tsv(path):
    with open(path, encoding="utf-8") as f:
        return [line.rstrip("\n").split("\t") for line in f if line.strip()]


def pct(x):
    return f"{100 * x:.1f}%"


def report(a):
    score = load_scorer(a.nova)
    rows = score.load_data(os.path.join(a.nova, "data", "nova-eval.tsv"))
    setups = []
    for name in a.setups:
        folder = os.path.join(a.dist, name)
        with open(os.path.join(folder, "meta.json"), encoding="utf-8") as f:
            meta = json.load(f)
        typed = {fields[0]: fields[1] if len(fields) > 1 else "" for fields in read_tsv(os.path.join(folder, "out.tsv"))}
        times = {fields[0]: (float(fields[1]), fields[2] == "1") for fields in read_tsv(os.path.join(folder, "times.tsv"))}
        subset = [row for row in rows if row["id"] in typed]
        outputs = [typed[row["id"]] for row in subset]
        keys, sep = option(meta["options"], "--keys", "zrm"), option(meta["options"], "--sep", "none")
        result = {"name": name, "title": meta["title"], "meta": meta, "n": len(subset)}
        for strict in (False, True):
            total, domains = score.score(subset, outputs, strict)
            label = "strict" if strict else "normalized"
            result[label] = total
            result[label + "_domains"] = domains
            result[label + "_lengths"] = {}
            for low, high in LENGTHS:
                pairs = [(row, out) for row, out in zip(subset, outputs) if low <= len(row["sentence"]) <= high]
                if pairs:
                    result[label + "_lengths"][f"{low}-{high}"] = score.score(*zip(*pairs), strict)[0]
        # Each sentence, as the scorer compares it.
        with open(os.path.join(folder, "results.tsv"), "w", encoding="utf-8") as f:
            f.write("id\tdomain\tchars\tkeys\texact\texact_strict\tedits\tseconds\texpected\ttyped\n")
            for row, out in zip(subset, outputs):
                got = score.SPACE.sub("", out)
                gold, typed_norm = score.norm(row["sentence"]), score.norm(got)
                f.write("\t".join([row["id"], row["domain"], str(len(row["sentence"])),
                                   str(len(keys_of(row, keys, sep))), str(int(gold == typed_norm)),
                                   str(int(row["sentence"] == got)), str(score.lev(typed_norm, gold)),
                                   f"{times[row['id']][0]:.3f}", row["sentence"], got]) + "\n")
        steady = [(times[row["id"]][0], len(keys_of(row, keys, sep))) for row in subset if not times[row["id"]][1]]
        if steady:
            seconds = sorted(s for s, _ in steady)
            result["replay"] = {"mean": statistics.mean(seconds), "median": statistics.median(seconds),
                                "p90": seconds[int(0.9 * (len(seconds) - 1))],
                                "per_key_ms": 1000 * sum(seconds) / sum(k for _, k in steady)}
        timing_path = os.path.join(folder, "timing.tsv")
        if os.path.exists(timing_path):
            timed = read_tsv(timing_path)
            totals = sorted(float(t[1]) for t in timed)
            slowest = sorted(float(t[2]) for t in timed)
            by_id = {row["id"]: row for row in rows}
            all_keys = sum(len(keys_of(by_id[t[0]], keys, sep)) for t in timed)
            same = sum(1 for t in timed if t[0] in typed and (t[3] if len(t) > 3 else "") == typed[t[0]])
            load_path = os.path.join(folder, "timing-load.txt")
            load = None
            if os.path.exists(load_path):
                with open(load_path, encoding="utf-8") as f:
                    loads = [float(line.split()[1]) for line in f if line.strip()]
                load = f"{min(loads):.1f}–{max(loads):.1f}" if loads else None
            result["typing"] = {"n": len(timed), "load": load, "mean_ms": statistics.mean(totals),
                                "median_ms": statistics.median(totals),
                                "p90_ms": totals[int(0.9 * (len(totals) - 1))],
                                "per_key_ms": sum(totals) / all_keys,
                                "slowest_key_median_ms": statistics.median(slowest),
                                "slowest_key_p99_ms": slowest[int(0.99 * (len(slowest) - 1))],
                                "slowest_key_max_ms": slowest[-1],
                                "same_as_replay": same}
        setups.append(result)

    with open(os.path.join(a.dist, "summary.json"), "w", encoding="utf-8") as f:
        json.dump(setups, f, ensure_ascii=False, indent=1)
    commit = os.path.basename(os.path.normpath(a.nova)).rsplit("-", 1)[-1]
    out = ["# nova-eval: whole sentences in one go", "",
           f"nova-eval {commit}, data/nova-eval.tsv. nova-eval's replay/rime_replay types every sentence key by "
           "key into a new librime session, and the first candidate after the last key is the answer. No setup "
           "reads the context column. nova_eval/score.py scores the answers: normalized counts 她/它 as 他, "
           "地/得 as 的 and 其它 as 其他; strict compares every character. Character accuracy is normalized."]
    out += ["", "| Setup | Exact, normalized | Exact, strict | Characters right | Sentences |", "|---|---|---|---|---|"]
    for s in setups:
        n, st = s["normalized"], s["strict"]
        out.append(f"| {s['name']}: {s['title']} | {pct(n['exact_rate'])} ({n['exact']}) | "
                   f"{pct(st['exact_rate'])} ({st['exact']}) | {100 * n['char_acc']:.2f}% | {s['n']} |")
    for label, title in (("normalized", "normalized"), ("strict", "strict")):
        out += ["", f"## Exact match by sentence length, {title}", ""]
        out.append("| Setup | " + " | ".join(f"{low}–{high} chars" if high < 99 else f"{low}+ chars"
                                             for low, high in LENGTHS) + " |")
        out.append("|---" * (len(LENGTHS) + 1) + "|")
        counts = None
        for s in setups:
            lengths = s[label + "_lengths"]
            out.append(f"| {s['name']} | " + " | ".join(
                pct(lengths[f"{low}-{high}"]["exact_rate"]) if f"{low}-{high}" in lengths else "–"
                for low, high in LENGTHS) + " |")
            counts = counts or lengths
        out.append("| sentences | " + " | ".join(str(counts.get(f"{low}-{high}", {}).get("n", 0))
                                                  for low, high in LENGTHS) + " |")
    out += ["", "## Speed", "",
            "Replay: nova-eval's rime_replay, which opens a new session for every sentence (librime loads the "
            "schema twice), in parallel processes. Typing: Tests/NovaEval/timing.c, one session as in the input "
            "method, the context read after every key; a sample of the sentences, one process at normal "
            "priority. Both depend on how busy the machine was (load averages under Runs).", "",
            "| Setup | Replay, s per sentence (median) | Typing, ms per sentence (median / p90) | Typing, ms per key "
            "| Slowest key, ms (median / p99 / max) | Same first candidate as the replay |",
            "|---|---|---|---|---|---|"]
    for s in setups:
        r, t = s.get("replay"), s.get("typing")
        replay_text = f"{r['median']:.3f} ({s['meta']['jobs']} processes)" if r else "–"
        if t:
            out.append(f"| {s['name']} | {replay_text} | {t['median_ms']:.0f} / {t['p90_ms']:.0f} | {t['per_key_ms']:.1f} | "
                       f"{t['slowest_key_median_ms']:.0f} / {t['slowest_key_p99_ms']:.0f} / {t['slowest_key_max_ms']:.0f} | "
                       f"{t['same_as_replay']}/{t['n']} |")
        else:
            out.append(f"| {s['name']} | {replay_text} | – | – | – | – |")
    out += ["", "## Exact match by domain, normalized", "",
            "| Domain | Sentences | " + " | ".join(s["name"] for s in setups) + " |",
            "|---|---" + "|---" * len(setups) + "|"]
    for domain, stats in setups[0]["normalized_domains"].items():
        out.append(f"| {domain} | {stats['n']} | " + " | ".join(
            pct(s["normalized_domains"][domain]["exact_rate"]) if domain in s["normalized_domains"] else "–"
            for s in setups) + " |")
    out += ["", "## Runs", ""]
    for s in setups:
        m = s["meta"]
        # Runs from before 0289984 recorded neither the load nor the note.
        load = m.get("load")
        load = f"load {min(load):.1f}–{max(load):.1f}" if load else "load not recorded"
        parts = f" in {len(m['parts'])} parts" if len(m.get("parts", [])) > 1 else ""
        note = f"; {m['note']}" if m.get("note") else ""
        out.append(f"- {s['name']}: {' '.join(m['options'])}; {m['sentences']} sentences{parts}, {m['jobs']} processes, "
                   f"{m['wall_seconds']:.0f} s from {m['started']}, {load}; "
                   f"librime errors: {m['librime_errors']}{note}")
        if "typing" in s:
            out.append(f"  - timing: {s['typing']['n']} sentences, load {s['typing'].get('load') or 'not recorded'}")
    with open(os.path.join(a.dist, "summary.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    print("\n".join(out[:out.index("## Exact match by sentence length, normalized") - 1]))


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("replay")
    for name in ("bin", "root", "shared", "data", "work", "out", "title", "note"):
        p.add_argument("--" + name, required=True)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--limit", type=int, default=0)
    p.add_argument("--splits", default="")
    p.add_argument("options", nargs=argparse.REMAINDER)
    p.set_defaults(run=replay)
    p = sub.add_parser("merge")
    p.add_argument("--data", required=True)
    p.add_argument("new")
    p.add_argument("into")
    p.set_defaults(run=merge)
    p = sub.add_parser("report")
    p.add_argument("--nova", required=True)
    p.add_argument("--dist", required=True)
    p.add_argument("setups", nargs="+")
    p.set_defaults(run=report)
    a = parser.parse_args()
    a.run(a)


if __name__ == "__main__":
    main()
