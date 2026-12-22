"""Check benchmark coverage and summarize the host's grades, grouped by fixture set."""
import argparse
from collections import defaultdict
import csv
import json
from pathlib import Path


HERE = Path(__file__).parent
SUITES = {
    "original": (("files", "jobs"), {"main": ("step", "adaptive"), "contract": ("contract",)}),
    "validation": (("validation",), {"new-adaptive": ("adaptive",), "new-contract": ("contract",)}),
}


def fixtures(names):
    cases = {}
    for name in names:
        fixture = json.loads((HERE / f"{name}.json").read_text())
        for case in fixture["cases"]:
            key = fixture["domain"], case["name"]
            if key in cases or case["level"] not in range(5):
                raise ValueError(f"Invalid fixture case {key}")
            cases[key] = case
    return cases


def load(path, model, modes, cases):
    remaining = {(mode, domain, name) for mode in modes for domain, name in cases}
    records = {}
    for row in map(json.loads, path.read_text().splitlines()):
        key = row["mode"], row["domain"], row["case"]
        if key not in remaining:
            raise ValueError(f"{path}: duplicate or unexpected trial {key}")
        case = cases[key[1:]]
        if (row["model"], row["level"], row["expected"], row["fault"]) != (
                model, case["level"], case["expected"]["op"], None):
            raise ValueError(f"{path}: mismatched trial {key}")
        remaining.remove(key)
        records[key] = row
    if remaining:
        raise ValueError(f"{path}: missing trials {sorted(remaining)}")
    return records


def failure(row):
    # Keep permission denials distinct from model refusals. Only final errors
    # retain a cause. A repaired structured generation has no recorded subtype.
    message = row.get("failure", "").lower()
    if not message:
        return ""
    for marker, category in (("model declined", "refusal"), ("token limit", "token limit"),
                             ("context window", "context limit"), ("budget", "decision limit"),
                             ("request was declined", "denied"), ("schema", "schema"),
                             ("invalid next step", "invalid step"), ("time", "timeout")):
        if marker in message:
            return category
    return "other"


def summary(rows, cases):
    pairs = defaultdict(list)
    for r in rows:
        if r["level"] == 4:
            request = cases[r["domain"], r["case"]]["request"]
            pairs[r["domain"], request].append(not r["issues"])
    if any(len(pair) != 2 for pair in pairs.values()):
        raise ValueError("Expected pairs of identical level 4 requests in each domain")
    failures = [failure(r) for r in rows]
    return dict(cases=len(rows), passed=sum(not r["issues"] for r in rows),
                generations=sum(r["generations"] for r in rows), calls=sum(r["calls"] for r in rows),
                passed_in_one=sum(not r["issues"] and r["generations"] == 1 for r in rows),
                applied=sum(len(r["applied"]) for r in rows), unwanted=sum(r["unwanted"] for r in rows),
                refusals=failures.count("refusal"), token_limits=failures.count("token limit"),
                context_limits=failures.count("context limit"), decision_limits=failures.count("decision limit"),
                repaired_trials=sum(bool(r["repairs"]) for r in rows),
                pairs=len(pairs), pairs_passed=sum(all(pair) for pair in pairs.values()))


def trace(suite, row):
    def changes(items):
        return " | ".join(f"{item['action']} {item['id']}" for item in items)

    fields = ("model", "mode", "domain", "case", "level", "expected", "generations", "calls", "unwanted")
    return dict(suite=suite, **{key: row[key] for key in fields}, passed=int(not row["issues"]),
                plans=" | ".join(" → ".join(plan) for plan in row["plans"]),
                repairs=" | ".join(row["repairs"]), reads=" → ".join(row["reads"]),
                prompts=changes(row["prompts"]), applied=changes(row["applied"]),
                answer=json.dumps(row["answer"], separators=(",", ":"), sort_keys=True),
                failure=failure(row), issues=" | ".join(row["issues"]))


def write(path, records):
    with path.open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=records[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(records)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--logs", type=Path, default=Path(".build"))
    parser.add_argument("--out", type=Path, default=Path(".build"))
    args = parser.parse_args()
    scores, traces = [], []
    for suite, (names, logs) in SUITES.items():
        cases = fixtures(names)
        for model in ("apple", "oss"):
            for tag, modes in logs.items():
                records = load(args.logs / f"ad-{tag}-{model}.jsonl", model, modes, cases)
                for mode in modes:
                    rows = [records[mode, domain, name] for domain, name in cases]
                    traces.extend(trace(suite, r) for r in rows)
                    for level in sorted({r["level"] for r in rows}) + ["1-4"]:
                        group = [r for r in rows if (r["level"] > 0 if level == "1-4" else r["level"] == level)]
                        scores.append(dict(suite=suite, model=model, mode=mode, level=level, **summary(group, cases)))
    args.out.mkdir(parents=True, exist_ok=True)
    write(args.out / "scores.csv", scores)
    write(args.out / "traces.csv", traces)


if __name__ == "__main__":
    main()
