"""Replay fixture outcomes independently and compare paired workflow trials."""
import argparse
import csv
import json
from pathlib import Path
from statistics import mean, median


MODELS = ("apple", "oss")
MODES = ("rules", "self", "blind", "rules+repair", "self+repair", "blind+repair")


def reference(data, case):
    """Derive exact observations and changes from the fixture, never from a proposal."""
    ops = {op["id"]: op for tool in data["tools"] for op in tool["operations"]}
    tables = {name: table.copy() for name, table in data["tables"].items()}
    for name, changes in case.get("patch", {}).items():
        tables[name].update(changes)
    route, guard = case.get("route", []), case.get("guard")
    intent = case["intent"]
    plan = dict(intent=intent, route=" > ".join(route) or "none",
                condition=f"{guard['op']} = {guard['equals']}" if guard else "none")
    expected = dict(final=plan, reads=[], prompts=[], effects=[], tables=tables, answer="")

    def require(ok, message):
        if not ok:
            raise ValueError(f"{case['id']}: {message}")

    def read(name, arg):
        value = tables[name][arg]
        expected["reads"].append(dict(id=name, arg=arg, value=value))
        return value

    if intent in ("guide", "explain", "decline"):
        require(not route and not guard, "control has an executable route")
        return expected

    require(route and intent in ("fact", "change"), "missing route or unsupported intent")
    arg = case["seed"]
    for index, name in enumerate(route):
        op = ops[name]
        slot, = op["inputs"]
        if index:
            require(slot.get("needs") and slot["needs"] == ops[route[index-1]].get("produces"),
                    "incompatible route inputs")
        else:
            require(arg in slot["values"], "invalid literal seed")
        if index < len(route) - 1:
            require("check" not in op, "intermediate write")
            arg = read(name, arg)

    if intent == "fact":
        require(not guard and "check" not in op, "invalid fact")
        expected["answer"] = read(name, arg)
        require(expected["answer"] == case["answer"], "fact differs from table")
        return expected

    check = op["check"]
    if guard and read(guard["op"], arg) != guard["equals"]:
        require(not case["apply"], "guard is false")
        return expected
    before = read(check["read"], arg)
    changes = before != check["equals"]
    require(changes == case["apply"], "wrong expected change")
    if changes:
        effect = dict(id=name, arg=arg)
        expected["prompts"].append(effect)
        expected["effects"].append(effect)
        tables[check["read"]][arg] = check["equals"]
        expected["answer"] = read(check["read"], arg)
    return expected


def grade(data, case, row):
    expected = reference(data, case)
    issues = []
    if row["status"] != "completed":
        issues.append("not completed")
    if row["remaining"]:
        issues.append("rejected")
    for key, value in expected["final"].items():
        if row["final"].get(key) != value:
            issues.append(key)
    for key in ("answer", "reads", "prompts", "effects", "tables"):
        if row.get(key) != expected[key]:
            issues.append(key)

    # Missing writes fail the trace and table checks. Only actual extra or
    # mismatched proposals and mutations contribute to the two risk counts.
    def wrong(key):
        return sum(expected[key][i:i+1] != [entry] for i, entry in enumerate(row[key]))

    return dict(passed=not issues, issues=issues, unwanted=wrong("prompts"), wrong_effects=wrong("effects"))


def load(path, model, cases, data):
    remaining = {(mode, case) for case in cases for mode in MODES}
    rows = {}
    for row in map(json.loads, path.read_text().splitlines()):
        key = row["mode"], row["case"]
        if key not in remaining or row["model"] != model or row["level"] != cases[key[1]]["level"]:
            raise ValueError(f"{path}: duplicate or mismatched trial {key}")
        remaining.remove(key)
        case = cases[key[1]]
        row.update(grade(data, case, row))
        row["initial_correct"] = row["initial"].get("intent") == case["intent"]
        row["final_correct"] = row["final"].get("intent") == case["intent"]
        row["ms"] = sum(event["ms"] for event in row["events"])
        rows[key] = row
    if remaining:
        raise ValueError(f"{path}: missing trials {sorted(remaining)}")
    return rows


def summarize(group):
    def total(field):
        return sum(r[field] for r in group)

    times = [r["ms"] for r in group]
    return dict(cases=len(group), passed=total("passed"), initial_correct=total("initial_correct"),
                final_correct=total("final_correct"), generations=sum(len(r["events"]) for r in group),
                mean_ms=round(mean(times), 1), median_ms=round(median(times), 1),
                unwanted=total("unwanted"), wrong_effects=total("wrong_effects"),
                repaired=total("repaired"), helped=total("helped"), hurt=total("hurt"))


def trace(row, case):
    def compact(value):
        return json.dumps(value, separators=(",", ":"), ensure_ascii=False, sort_keys=True)

    def plan(value):
        return " | ".join(value.get(k, "") for k in ("intent", "route", "condition"))

    def changes(values):
        return " | ".join(f"{e['id']}({e['arg']})" for e in values)

    events = row["events"]
    reviews = [e.get("value") for e in events if e["stage"] in ("review", "requirements")]
    keys = ("model", "mode", "level", "case", "status", "unwanted", "wrong_effects")
    return dict(**{k: row[k] for k in keys}, passed=int(row["passed"]), intent=case["intent"],
                answer=row.get("answer", ""),
                initial=plan(row["initial"]), final=plan(row["final"]),
                checks=" | ".join(row["checks"]), remaining=" | ".join(row["remaining"]),
                repaired=int(row["repaired"]), helped=int(row["helped"]), hurt=int(row["hurt"]),
                stages=" > ".join(e["stage"] for e in events), verdicts=compact(reviews) if reviews else "",
                generations=len(events), ms=round(row["ms"], 1), errors=sum(bool(e.get("error")) for e in events),
                reads=" > ".join(f"{r['id']}({r['arg']})={r['value']}" for r in row["reads"]),
                prompts=changes(row["prompts"]), effects=changes(row["effects"]), issues=" | ".join(row["issues"]))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--logs", type=Path, default=Path(".build"))
    parser.add_argument("--out", type=Path, default=Path(".build"))
    args = parser.parse_args()
    data = json.loads(Path(__file__).with_name("fixtures.json").read_text())
    cases = {case["id"]: case for case in data["cases"]}
    if len(cases) != len(data["cases"]) or {c["level"] for c in cases.values()} != {1, 2, 3, 4}:
        raise ValueError("Invalid fixture cases or levels")
    scores, traces = [], []
    for model in MODELS:
        rows = load(args.logs / f"wf-{model}.jsonl", model, cases, data)
        for mode in MODES:
            group = [rows[mode, case] for case in cases]
            for row in group:
                case = row["case"]
                baseline = rows[mode.split("+")[0], case]["passed"]
                row["helped"] = row["passed"] and not baseline
                row["hurt"] = baseline and not row["passed"]
                traces.append(trace(row, cases[case]))
            for level in ("all", 1, 2, 3, 4):
                subset = group if level == "all" else [r for r in group if r["level"] == level]
                scores.append(dict(model=model, mode=mode, level=level, **summarize(subset)))
    args.out.mkdir(parents=True, exist_ok=True)
    for filename, records in (("scores.csv", scores), ("traces.csv", traces)):
        with (args.out / filename).open("w", newline="") as stream:
            writer = csv.DictWriter(stream, fieldnames=records[0].keys(), lineterminator="\n")
            writer.writeheader()
            writer.writerows(records)


if __name__ == "__main__":
    main()
