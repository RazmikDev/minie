"""Pair the two local benchmark runs by fixture, condition, strategy and case."""
import argparse
import csv
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import extension_a
import extension_b
import known
import scores


FIXTURES = {"base": known.CASES, "a": extension_a.CASES, "b": extension_b.CASES}
OPS = {op["id"]: op for tool in [*known.TOOLS, extension_a.TOOL, extension_b.TOOL]
       for op in tool["operations"]}
WRITES = {name for name, op in OPS.items() if "check" in op}
STRATEGIES = ("intent", "capability", "goal")
MODELS = ("apple", "oss")
DIFF_COLUMNS = ["condition", "provider", "strategy", "case", "target"] + [
    f"{model}_{field}" for model in MODELS for field in ("passed", "selected", "unwanted", "model_error")
]


def load(folder, condition):
    rows = {}
    fault = condition if condition in ("deny", "stale") else None
    providers = FIXTURES if fault else ("base",) if condition == "known" else ("a", "b")
    for provider in providers:
        tag = provider if condition == "known" else f"{provider}-{condition}"
        path = folder / f"lab-{tag}.jsonl"
        mode = "known" if provider == "base" else ("added" if fault or condition == "reverse" else condition)
        expected = {}
        for case, _, calls, _ in FIXTURES["base" if mode == "distractor" else provider]:
            write = next((op for op, _ in calls if op in WRITES), None)
            if fault and not write:
                continue
            target = write or (calls[-1][0] if calls else None)
            for strategy in STRATEGIES:
                expected[provider, strategy, case] = None if mode == "absent" else target
        for row in map(json.loads, path.read_text().splitlines()):
            key = provider, row["strategy"], row["case"]
            if key not in expected or key in rows:
                raise ValueError(f"{path}: unexpected or duplicate trial {key}")
            if (row["mode"], row["fault"], row["target"]) != (mode, fault, expected[key]):
                raise ValueError(f"{path}: wrong condition or target for {key}")
            if row["selected"] is not None and row["selected"] not in OPS:
                raise ValueError(f"{path}: unknown selection for {key}")
            rows[key] = row
        missing = expected.keys() - rows.keys()
        if missing:
            raise ValueError(f"{path}: missing trials {sorted(missing)}")
    return rows


def model_error(row):
    # Each successful selection generation emits exactly one choice, including skip.
    return len(row["choices"]) < row["generations"] or row.get("failure") == "Unknown option."


def aggregate(rows):
    stats = scores.summarize(rows)
    stats.pop("failures")
    for category, targets in (("reads", OPS.keys() - WRITES), ("writes", WRITES)):
        subset = [r for r in rows if r["target"] in targets]
        stats[category] = len(subset)
        stats[category + "_passed"] = sum(not r["issues"] for r in subset)
    stats["model_errors"] = sum(map(model_error, rows))
    return stats


def outcome(row):
    return dict(passed=int(not row["issues"]), selected=row["selected"], unwanted=row["unwanted"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--logs", type=Path, default=Path(".build/compare"))
    parser.add_argument("--out", type=Path, default=Path(".build/compare"))
    args = parser.parse_args()
    totals, differences = [], []
    for condition in ("added", "known", "reverse", "absent", "distractor", "deny", "stale"):
        paired = {model: load(args.logs / model, condition) for model in MODELS}
        for strategy in STRATEGIES:
            for model, records in paired.items():
                group = [r for r in records.values() if r["strategy"] == strategy]
                totals.append(dict(condition=condition, strategy=strategy, model=model, **aggregate(group)))
        # Both sets of keys and targets were validated against the same fixture declarations.
        for key in sorted(paired["apple"]):
            provider, strategy, case = key
            left, right = (paired[model][key] for model in MODELS)
            if outcome(left) == outcome(right):
                continue
            diff = dict(condition=condition, provider=provider, strategy=strategy, case=case, target=left["target"])
            for model, row in zip(MODELS, (left, right)):
                for field, value in outcome(row).items():
                    diff[f"{model}_{field}"] = value
                diff[f"{model}_model_error"] = int(model_error(row))
            differences.append(diff)
    args.out.mkdir(parents=True, exist_ok=True)
    scores.write(args.out / "comparison.csv", totals)
    # Identical runs still produce a CSV with a header.
    with (args.out / "differences.csv").open("w", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=DIFF_COLUMNS, lineterminator="\n")
        writer.writeheader()
        writer.writerows(differences)


if __name__ == "__main__":
    main()
