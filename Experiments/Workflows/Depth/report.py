"""Validate the paired traces and reproduce all model scores without invoking a model."""
import argparse
from collections import defaultdict
import json
from math import ceil, isfinite
from pathlib import Path
from statistics import median

from bench import HERE, MODELS, TRACKS, fixture, records, schedule
from grade import grade


def validate_route(row, data, case):
    # Reconstruct the changed cells from saved calls, never from a model's description.
    tables = {name: table.copy() for name, table in data["tables"].items()}
    for name, patch in case.get("patch", {}).items():
        tables[name].update(patch)
    ops = {op["id"]: op for provider in data["tools"] for op in provider["operations"]}
    for effect in row["effects"]:
        change = ops[effect["id"]]["check"]
        tables[change["read"]][effect["arg"]] = change["equals"]
    replay = grade(data, case, dict(row, tables=tables))
    if (any(row[k] != value for k, value in replay.items())
            or row["wrong_effects"] or row["mode"] != "rules+repair"
            or row["injected"] or row["fault"] or any(e["cached"] for e in row["events"])
            or row["generations"] != len(row["events"])):
        raise ValueError(f"Invalid route trace: {row['case']}")


def validate_sequence(row, data, case):
    schema = dict(case, fields=data["fields"], actions=data["actions"])
    before = data["rows"]
    after = [item.copy() for item in before]
    for event in row["applied"]:
        action, = [a for a in data["actions"] if a["name"] == event["action"]]
        target, = [r for r in after if r["id"] == event["id"]]
        target[action["field"]] = action["value"]
    problems = records.issues(schema, before, after, row["prompts"], row["applied"], row["answer"], row["reads"])
    if row["status"] != "completed":
        problems.append("not completed")
    if row["changes"] != len(row["applied"]) or row["calls"] != len(row["reads"]) + len(row["applied"]):
        problems.append("dispatcher accounting")
    if case["expected"]["op"] == "stop" and row["answer"].get("reason") != case["expected"]["reason"]:
        problems.append("wrong stop reason")
    if (sorted(row["issues"]) != sorted(problems) or row["fault"] or row["mode"] != "adaptive"
            or "wrong final state" in problems and row["applied"]
            or row["unwanted"] != int("wrong proposals" in problems and bool(row["prompts"]))):
        raise ValueError(f"Invalid sequence trace: {row['case']}")


def canonical(steps):
    """Only commute adjacent filters. A rank or action is an ordering boundary."""
    plan, filters = [], []
    for step in steps:
        if step.startswith("inspect "):
            continue
        if step.startswith("where "):
            filters.append(step)
            continue
        plan.extend(sorted(filters))
        filters.clear()
        plan.append(step)
    return plan + sorted(filters)


def matches_plan(row, case):
    # Planner.run rejects invalid initial batches in their entirety. A decode
    # error has no plan entry. A successful retry contributes executed steps.
    skip = row["repairs"].count("invalid sequence")
    steps = [step for plan in row["plans"][skip:] for step in plan]
    return canonical(steps) == canonical(case["plan"])


def load(track, folder=HERE, rounds=(1, 2)):
    if track == "capacity":
        rounds = (1,)
    data, digest = fixture(track)
    result = []
    for repeat in rounds:
        models, cases = schedule(data, repeat)
        pairs = [(m, i, c) for m in models for i, c in enumerate(cases)]
        rows = list(map(json.loads, (folder / f"{track}-{repeat}.jsonl").read_text().splitlines()))
        if len(pairs) != len(rows):
            raise ValueError(f"Missing or extra trials: {track} round {repeat}")
        for (model, pos, case), row in zip(pairs, rows):
            if (row["case"] != case.get("id", case.get("name")) or row["level"] != case["level"]
                    or row.get("max_batch", 8) != (9 if track == "capacity" else 8)
                    or row["model"] != model or row["variant"] != MODELS[model]
                    or row["round"] != repeat or row["position"] != pos or row["fixture"] != digest
                    or not isfinite(row["wall_ms"]) or row["wall_ms"] <= 0):
                raise ValueError(f"Wrong trial at {track} round {repeat} {model} {pos}")
            if track == "routes":
                validate_route(row, data, case)
                row["depth"] = len(case["route"])
            else:
                validate_sequence(row, data, case)
                row["depth"] = len(case["plan"])
            row["ok"] = not row["issues"]
            row["matched"] = row["ok"] and (track == "routes" or matches_plan(row, case))
            result.append(row)
    return data, result


def stats(group):
    times = sorted(r["wall_ms"] / 1000 for r in group)
    passes = [r for r in group if r["ok"]]
    per_case = defaultdict(list)
    for r in group:
        per_case[r["case"]].append(r["ok"])
    return dict(passed=len(passes), matched=sum(r["matched"] for r in group),
                trials=len(group), unique=len(per_case),
                consistent=sum(all(values) for values in per_case.values()),
                median=median(times), p90=times[ceil(.9 * len(times)) - 1],
                within5=sum(r["wall_ms"] <= 5000 for r in passes),
                within10=sum(r["wall_ms"] <= 10000 for r in passes),
                seconds=sum(times), unwanted=sum(r["unwanted"] for r in group),
                generations=sum(r["generations"] for r in group))


def summarize(track, folder):
    _, rows = load(track, folder)
    scored = [r for r in rows if r["position"]]
    print(f"\n{track} · warmups excluded")
    print("depth,model," + ",".join(stats(scored)))
    for depth in sorted({r["depth"] for r in scored}) + ["all"]:
        for model in MODELS:
            group = [r for r in scored if r["model"] == model and (depth == "all" or r["depth"] == depth)]
            cells = [f"{v:.2f}" if isinstance(v, float) else str(v) for v in stats(group).values()]
            print(depth, model, *cells, sep=",")
    for model in MODELS:
        warm = [r for r in rows if r["model"] == model and not r["position"]]
        misses = [r["case"] for r in scored if r["model"] == model and not r["ok"]]
        print(model, "warmups (seconds, pass)", [(r["wall_ms"]/1000, r["ok"]) for r in warm],
              "misses", ", ".join(misses) or "none")
        print("Outcome only", [r["case"] for r in scored if r["model"] == model and r["ok"] and not r["matched"]])
    pairs = defaultdict(dict)
    for r in scored:
        pairs[r["case"], r["round"]][r["model"]] = r
    for a, b in [("apple", "oss"), ("oss", "large")]:
        diff = [p[b]["wall_ms"] - p[a]["wall_ms"] for p in pairs.values()]
        print(f"{b} vs {a} • median paired difference {median(diff)/1000:+.2f}s")
        for winner, loser in [(a, b), (b, a)]:
            print(winner, "alone passed vs", loser,
                  [key for key, p in pairs.items() if p[winner]["ok"] and not p[loser]["ok"]])
    return scored


def overall(rows):
    print("\nAll trials • summary across tracks")
    for model in MODELS:
        group = [r for r in rows if r["model"] == model]
        for repeat in (1, 2, None):
            selection = [r for r in group if repeat is None or r["round"] == repeat]
            summary = stats(selection)
            print(model, repeat or "both", {k: round(v, 2) for k, v in summary.items()})


def cases_page(folder):
    """A compact index of every request in the order of its fixture."""
    print("# Results by request\n")
    print("Each cell shows the first run, then the reversed run, in seconds.",
          "**✓** means the outcome and plan matched, **≈** means only the outcome matched,",
          "and **×** means the outcome failed. See the [scoring rules](README.md#what-counts-as-a-pass).")
    for track in TRACKS + ("capacity",):
        data, rows = load(track, folder)
        records = {(r["case"], r["model"], r["round"]): r for r in rows if r["position"]}
        units = "hops" if track == "routes" else "steps"
        last = None
        for case in data["cases"]:
            key = case.get("name", case.get("id"))
            depth = records[key, "apple", 1]["depth"]
            if depth != last:
                title = "Nine slots, one exploratory pass" if track == "capacity" else f"{depth} {units}"
                print(f"\n## {title}\n")
                print("| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |\n|---|---|---|---|")
                last = depth
            cells = [f"`{key}` {case.get('request', case.get('text'))}"]
            for model in MODELS:
                cell = []
                for repeat in ((1,) if track == "capacity" else (1, 2)):
                    r = records[key, model, repeat]
                    mark = "✓" if r["matched"] else "≈" if r["ok"] else "×"
                    cell.append(f"{mark} {r['wall_ms']/1000:.2f}")
                cells.append("<br>".join(cell))
            print("| " + " | ".join(cells) + " |")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, default=HERE)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--track", choices=TRACKS + ("capacity",))
    modes.add_argument("--cases", action="store_true", help="Print the Markdown case index")
    args = parser.parse_args()
    if args.cases:
        cases_page(args.folder)
    elif args.track:
        summarize(args.track, args.folder)
    else:
        overall([r for track in TRACKS for r in summarize(track, args.folder)])
        print("\nExploratory one-pass control • excluded from totals")
        summarize("capacity", args.folder)
