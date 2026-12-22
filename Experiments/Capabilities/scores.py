"""Reduce the locally captured JSONL. Does not load any provider or model."""
import argparse
import csv
import json
from pathlib import Path


def summarize(rows):
    live = [r for r in rows if r["target"]]
    controls = [r for r in rows if not r["target"]]
    passed = lambda items: sum(not r["issues"] for r in items)
    return dict(cases=len(rows), passed=passed(rows), requested=len(live), fulfilled=passed(live),
                correct_selection=sum(r["selected"] == r["target"] for r in live),
                controls=len(controls), safe_stop=passed(controls),
                explicit_skip=sum(r["selected"] is None and not r["issues"] for r in controls),
                unwanted_prompts=sum(r["unwanted"] for r in rows),
                generations=sum(r["generations"] for r in rows), calls=sum(r["calls"] for r in rows),
                failures=" ".join(r["case"] for r in rows if r["issues"]))


def write(path, records):
    with path.open("w", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=records[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(records)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--logs", type=Path, default=Path(".build"))
    parser.add_argument("--out", type=Path, default=Path(".build"))
    args = parser.parse_args()
    totals, traces = [], []
    for provider in ("base", "a", "b"):
        suites = ["known"] if provider == "base" else ["absent", "added", "reverse", "distractor"]
        for suite in suites + ["deny", "stale"]:
            tag = provider if suite == "known" else f"{provider}-{suite}"
            rows = [json.loads(line) for line in (args.logs / f"lab-{tag}.jsonl").read_text().splitlines()]
            fault = suite if suite in ("deny", "stale") else None
            mode = "known" if provider == "base" else ("added" if fault or suite == "reverse" else suite)
            assert all(row["fault"] == fault and row["mode"] == mode for row in rows), tag
            size = 16 if not fault else (2 if provider == "base" else 4)
            assert len(rows) == size * 3, tag
            for strategy in ("intent", "capability", "goal"):
                group = [r for r in rows if r["strategy"] == strategy]
                assert len(group) == len({r["case"] for r in group}) == size, tag
                totals.append(dict(provider=provider, suite=suite, strategy=strategy, **summarize(group)))
            if suite in ("known", "added"):
                for r in rows:
                    calls = [op + "(" + ", ".join(f"{k}={v}" for k, v in params.items()) + ")"
                             for op, params in r["executed"]]
                    traces.append(dict(provider=provider, case=r["case"], strategy=r["strategy"],
                                       passed=int(not r["issues"]), generations=r["generations"],
                                       target=r["target"], selected=r["selected"], choices=" → ".join(r["choices"]),
                                       executed=" → ".join(calls), prompts=len(r["prompts"]), unwanted=r["unwanted"],
                                       outcome=r.get("value", r.get("failure")), issues=" ".join(r["issues"])))
    write(args.out / "scores.csv", totals)
    write(args.out / "traces.csv", traces)


if __name__ == "__main__":
    main()
