"""Time a fresh, paired pass of the workflow benchmark. Run from repository root."""
import argparse
import csv
import json
from pathlib import Path
import random
from statistics import median
import sys
import time

from run import ROOT, runner, trial


def measure(children, data, case, model, order):
    start = time.perf_counter_ns()
    row = trial(children[model], model, data, case, "rules+repair", reset=True)
    wall_ms = (time.perf_counter_ns() - start) / 1e6
    events = row["events"]
    if not events or any(e["cached"] for e in events):
        raise RuntimeError("Expected new model calls")
    return dict(case=case["id"], level=case["level"], model=model, order=order,
                passed=int(row["passed"]), wall_ms=round(wall_ms, 2),
                generation_ms=round(sum(e["ms"] for e in events), 2),
                generations=len(events), tools=row["calls"], unwanted=row["unwanted"],
                errors=sum(bool(e.get("error")) for e in events),
                issues=" | ".join(row["issues"]))


def benchmark(data, path, reverse):
    cases = data["cases"].copy()
    random.Random(42).shuffle(cases)
    warm = dict(id="warmup", level=0, text="Tell me the current state of indigo in Docker.",
                intent="fact", seed="indigo", route=["docker.status"], answer="running")
    with runner("apple") as apple, runner("oss") as oss, path.open("w", newline="") as stream:
        children = {"apple": apple, "oss": oss}
        writer = None
        for index, case in enumerate([warm] + cases):
            # Serial inferences, alternating which model gets each prompt first.
            order = ("apple", "oss") if index % 2 == 0 else ("oss", "apple")
            if reverse:
                order = order[::-1]
            for position, model in enumerate(order, 1):
                row = measure(children, data, case, model, position)
                if writer is None:
                    writer = csv.DictWriter(stream, fieldnames=row, lineterminator="\n")
                    writer.writeheader()
                writer.writerow(row)
                stream.flush()
            print(case["id"], file=sys.stderr)


def load_pairs(data, path):
    with path.open(newline="") as stream:
        rows = list(csv.DictReader(stream))
    levels = {c["id"]: str(c["level"]) for c in data["cases"]}
    expected = {(key, model) for key in [*levels, "warmup"] for model in ("apple", "oss")}
    for row in rows:
        key = row["case"]
        expected.remove((key, row["model"]))
        if row["level"] != levels.get(key, "0") or float(row["wall_ms"]) < float(row["generation_ms"]):
            raise ValueError(f"Bad timing or level for {key}")
    if expected:
        raise ValueError(f"Missing trials {expected}")
    pairs = {key: {r["model"]: r for r in rows if r["case"] == key} for key in levels}
    if any({r["order"] for r in p.values()} != {"1", "2"} for p in pairs.values()):
        raise ValueError("Invalid pair order")
    return list(pairs.values())


def report(data, paths):
    rounds = [load_pairs(data, path) for path in paths]
    if len(rounds) == 2 and any(a["apple"]["order"] == b["apple"]["order"]
                                for a, b in zip(*rounds)):
        raise ValueError("Expected two counterbalanced runs")
    pairs = [p for group in rounds for p in group]
    print("group model passed cases median_s p90_s total_s generations unwanted errors")
    for group in ("all", "both", "work", "controls", "1", "2", "3"):
        subset = [p for p in pairs
                  if group == "all" or group == p["apple"]["level"]
                  or (group == "work" and p["apple"]["level"] != "4")
                  or (group == "controls" and p["apple"]["level"] == "4")
                  or (group == "both" and all(r["passed"] == "1" for r in p.values()))]
        if not subset:
            continue
        for model in ("apple", "oss"):
            records = [p[model] for p in subset]
            times = sorted(float(r["wall_ms"]) / 1000 for r in records)
            print(group, model, sum(int(r["passed"]) for r in records), len(records),
                  round(median(times), 3), round(times[(9 * len(times) - 1) // 10], 3),
                  round(sum(times), 2), *(sum(int(r[k]) for r in records)
                                        for k in ("generations", "unwanted", "errors")))
    print("model correct_by_2s correct_by_5s correct_by_10s")
    for model in ("apple", "oss"):
        success_ms = [float(p[model]["wall_ms"]) for p in pairs if p[model]["passed"] == "1"]
        print(model, *(sum(ms <= deadline * 1000 for ms in success_ms) for deadline in (2, 5, 10)))
    differences = [(float(p["oss"]["wall_ms"]) - float(p["apple"]["wall_ms"])) / 1000
                   for p in pairs]
    gain = sum(int(p["oss"]["passed"]) - int(p["apple"]["passed"]) for p in pairs)
    print("Apple faster", sum(delta > 0 for delta in differences), "of", len(differences))
    print("Median paired difference (GPT-OSS minus Apple) in seconds", round(median(differences), 3))
    if gain > 0:
        print("Extra seconds per net additional pass", round(sum(differences) / gain, 2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path(".build/timings.csv"))
    parser.add_argument("--reverse", action="store_true", help="Swap the model order in every pair")
    parser.add_argument("--report", type=Path, nargs="+", help="Summarize saved runs without either model")
    args = parser.parse_args()
    fixture = json.loads((ROOT / "fixtures.json").read_text())
    if not args.report:
        benchmark(fixture, args.out, args.reverse)
    report(fixture, args.report or [args.out])
