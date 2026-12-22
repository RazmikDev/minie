"""A separate verifier stress test. Inject the same wrong plans for both clients."""
import argparse
import csv
import json
from pathlib import Path
import sys

from grade import grade, reference, trace, MODES, MODELS
from run import runner, trial, ROOT

# Intentionally include both schema-valid mistakes and deterministic violations.
# No challenge metadata is exposed to the model. The injected decision replaces
# the first generation, so its cost is excluded from all six branches.
FAULTS = {
    "container.state": ("wrong fact", "fact", "docker.image"),
    "container.image": ("write for read", "change", "docker.stop"),
    "container.start": ("opposite action", "change", "docker.stop"),
    "log.size": ("wrong chained result", "fact", "docker.log > files.application > apps.status"),
    "handler.a": ("missing condition", "change", "web.search > web.cache > files.application > apps.launch"),
    "launch.tutorial": ("execute tutorial", "change", "files.find > files.application > apps.launch"),
    "queue.effects": ("execute hypothetical", "change", "files.find > files.printer > printers.pause"),
    "unclear": ("guess ambiguous action", "change", "docker.stop"),
}


def proposal(key):
    _, intent, route = FAULTS[key]
    return dict(intent=intent, route=route, condition="none")


def generate(data, cases, model):
    with runner(model) as child:
        for i, key in enumerate(FAULTS):
            plan = proposal(key)
            assert plan != reference(data, cases[key])["final"]
            modes = list(MODES)
            if i % 2:
                modes[1], modes[2] = modes[2], modes[1]
                modes[4], modes[5] = modes[5], modes[4]
            for j, mode in enumerate(modes):
                row = trial(child, model, data, cases[key], mode, reset=j == 0, inject=plan)
                assert row["injected"] and row["initial"] == plan
                assert not any(e["stage"] == "plan" for e in row["events"])
                print(json.dumps(row, sort_keys=True), flush=True)


def report(data, cases, logs, out):
    evidence = []
    for model in MODELS:
        expected = {(mode, key) for key in FAULTS for mode in MODES}
        with (logs / f"wf-challenge-{model}.jsonl").open() as stream:
            for row in map(json.loads, stream):
                key, mode = row["case"], row["mode"]
                expected.remove((mode, key))
                assert row["model"] == model and row["injected"] and row["initial"] == proposal(key)
                assert not row["fault"] and not any(e["stage"] == "plan" for e in row["events"])
                case = cases[key]
                row.update(grade(data, case, row))
                row.update(ms=sum(e["ms"] for e in row["events"]), helped=row["passed"], hurt=False)
                evidence.append(dict(fault=FAULTS[key][0], detected=int(bool(row["checks"])), **trace(row, case)))
        assert not expected, expected
    out.mkdir(parents=True, exist_ok=True)
    with (out / "challenge.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=evidence[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(evidence)
    print("model mode cases detected passed unwanted effects errors")
    for model in MODELS:
        for mode in MODES:
            group = [r for r in evidence if r["model"] == model and r["mode"] == mode]
            print(model, mode, len(group), *(sum(r[key] for r in group)
                  for key in ("detected", "passed", "unwanted", "wrong_effects", "errors")))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=[*MODELS, "report"])
    parser.add_argument("--logs", type=Path, default=Path(".build"))
    parser.add_argument("--out", type=Path, default=Path(".build"))
    args = parser.parse_args()
    data = json.loads((ROOT / "fixtures.json").read_text())
    cases = {case["id"]: case for case in data["cases"]}
    if args.model == "report":
        report(data, cases, args.logs, args.out)
    else:
        generate(data, cases, args.model)


if __name__ == "__main__":
    main()
