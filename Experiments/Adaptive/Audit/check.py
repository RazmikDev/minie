"""Exercise the actual executor without either model. Run from repository root."""
import argparse
import csv
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import run


def replay(child, fixture, case, plans, *, mode="adaptive", fault=None):
    run.send(child, plans)
    return run.trial(child, "recorded", fixture, case, mode, fault=fault)


def check(child, fixtures):
    reference = json.loads((ROOT / "reference.json").read_text())
    reference.update(json.loads((ROOT / "validation-reference.json").read_text()))
    seen = {}
    counts = dict(reference=0, deny=0, stale=0)
    for name, fixture in fixtures.items():
        for case in fixture["cases"]:
            if case["level"] == 0:
                continue
            plan = reference[name][case["name"]]
            assert seen.setdefault(case["request"], plan) == plan
            for mode in ("adaptive", "step"):
                steps = [plan] if mode == "adaptive" else [[x] for x in plan]
                row = replay(child, fixture, case, steps, mode=mode)
                assert not row["issues"], row
                counts["reference"] += 1
            if case["expected"]["op"] == "apply":
                for fault in ("deny", "stale"):
                    row = replay(child, fixture, case, [plan], fault=fault)
                    assert not row["issues"], row
                    counts[fault] += 1
    print("Scripted checks passed", counts)


def replay_traces(child, fixtures, path):
    """Recheck the recorded complete decisions without contacting a model."""
    cases = {(name, c["name"]): c for name, f in fixtures.items() for c in f["cases"]}
    checked = 0
    with path.open(newline="") as stream:
        for trace in csv.DictReader(stream):
            # Only a single generation with a decoded plan is independent of
            # later model outputs, refusals and inference errors.
            if trace["generations"] != "1" or not trace["plans"] or trace["repairs"]:
                continue
            domain, name = trace["domain"], trace["case"]
            steps = trace["plans"].split(" → ")
            # Contract traces store the operations after compilation.
            mode = "step" if trace["mode"] == "step" else "adaptive"
            row = replay(child, fixtures[domain], cases[domain, name], [steps], mode=mode)
            assert row["answer"] == json.loads(trace["answer"]), trace
            assert " → ".join(row["reads"]) == trace["reads"], trace
            for kind in ("prompts", "applied"):
                actions = " | ".join(f"{x['action']} {x['id']}" for x in row[kind])
                assert actions == trace[kind], trace
            assert (not row["issues"]) == bool(int(trace["passed"])), trace
            checked += 1
    assert checked, "No one-generation plans to verify"
    print("Replayed one-generation plans", checked)


def diagnostic(child, fixtures, logs):
    # A post-hoc estimate only. Retain the first read result of a rejected batch.
    # No partial change can be applied. No expected result informs the split.
    for model in ("apple", "oss"):
        changed = []
        rows = list(map(json.loads, (logs / f"ad-main-{model}.jsonl").open()))
        for original in rows:
            if original["mode"] != "adaptive" or original["repairs"][:1] != ["invalid sequence"]:
                continue
            plan = original["plans"][0]
            if any(x.startswith("apply ") for x in plan):
                continue
            prefix = []
            for item in plan:
                prefix.append(item)
                if item == "stop" or item == "count" or item.startswith(("show ", "sum ")):
                    break
            if prefix == plan or prefix[-1] == "stop":
                continue
            fixture = fixtures[original["domain"]]
            case, = [c for c in fixture["cases"] if c["name"] == original["case"]]
            row = replay(child, fixture, case, [prefix])
            assert not row["prompts"]
            changed.append(dict(case=case["name"], original=not original["issues"],
                                truncated=not row["issues"], prefix=prefix))
        print(model, json.dumps(changed))


def boundaries(child, fixtures, logs):
    # Post-hoc test of plans produced before seeing any table data. Replaying a
    # dialogue after changing observations would give the model the wrong inputs.
    cases = [
        ("files", "rosterready", "copies", 3, ">=", {"folder": "shared"}),
        ("jobs", "thresholdfirst", "retries", 4, ">=", {"priority": "low"}),
        ("cabins", "pricefirst", "rate", 95, "<=", {"region": "coast"}),
    ]
    for domain, name, field, limit, relation, mismatch in cases:
        fixture = fixtures[domain]
        case, = [c for c in fixture["cases"] if c["name"] == name]
        target, = case["expected"]["ids"]
        variants = []
        for value in (limit - 1, limit, limit + 1):
            eligible = value >= limit if relation == ">=" else value <= limit
            variants.append(({field: value}, eligible))
        variants.append(({field: limit, **mismatch}, False))
        reference = "validation-reference.json" if domain == "cabins" else "reference.json"
        plans = {"reference": [json.loads((ROOT / reference).read_text())[domain][name]]}
        for model in ("apple", "oss"):
            for mode in ("adaptive", "contract"):
                tag = "new-" + mode if domain == "cabins" else ("main" if mode == "adaptive" else "contract")
                path = logs / f"ad-{tag}-{model}.jsonl"
                row, = [r for r in map(json.loads, path.open()) if r["case"] == name and r["mode"] == mode]
                if row["generations"] == 1 and len(row["plans"]) == 1:
                    plans[f"{model}/{mode}"] = row["plans"]
        for policy, batch in plans.items():
            failed = []
            for patch, eligible in variants:
                scenario = dict(case, patch={target: patch},
                                expected=case["expected"] if eligible else {"op": "stop"})
                trial = replay(child, fixture, scenario, batch)
                if trial["issues"]:
                    failed.append(patch)
            assert policy != "reference" or not failed
            print("Boundary", name, policy, "failed", failed)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--logs", type=Path)
    parser.add_argument("--traces", type=Path)
    args = parser.parse_args()
    fixtures = {}
    for name in ("files", "jobs", "validation"):
        fixture = json.loads((ROOT / (name + ".json")).read_text())
        fixtures[fixture["domain"]] = fixture
    with tempfile.TemporaryDirectory() as root:
        with subprocess.Popen([Path(".build/mini-adaptive-replay").resolve()], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True, cwd=root) as child:
            assert run.event(child) == ("model", "recorded")
            check(child, fixtures)
            if args.traces:
                replay_traces(child, fixtures, args.traces)
            if args.logs:
                diagnostic(child, fixtures, args.logs)
                boundaries(child, fixtures, args.logs)
            child.stdin.close()
            assert child.wait() == 0


if __name__ == "__main__":
    main()
