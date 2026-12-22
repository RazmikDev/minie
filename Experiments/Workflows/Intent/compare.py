"""Live intent decisions and paired replay of the same rules+repair branches."""
import argparse
import csv
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from statistics import median

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from grade import MODELS
from run import ROOT, runner, trial


def classify(data, model):
    goals = [("change" if "check" in op else "read") + " — " + op["goal"]
             for tool in data["tools"] for op in tool["operations"] if "produces" not in op]
    binary = Path(".build/mini-workflow-intent").resolve()
    with tempfile.TemporaryDirectory() as work:
        with subprocess.Popen([binary, model], cwd=work, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
            for case in data["cases"]:
                print(json.dumps(dict(goals=goals, text=case["text"])), file=p.stdin, flush=True)
                decision = json.loads(p.stdout.readline())
                print(json.dumps(dict(model=model, case=case["id"], **decision)), flush=True)
            p.stdin.close()
            assert p.wait() == 0


def replay(child, data, case, choice, base):
    intent = choice.get("intent", "")
    calls, ms = 1, choice["ms"]
    if intent in ("guide", "explain", "decline"):
        row = trial(child, "scripted", data, case, "rules",
                    inject=dict(intent=intent, route="none", condition="none"))
        assert not row["reads"] and not row["prompts"]
        passed, unwanted, action = row["passed"], 0, "route only"
    elif intent in ("change", "fact"):
        calls += len(base["events"])
        ms += sum(event["ms"] for event in base["events"])
        # Intent is a veto, never permission to rewrite or expand a plan.
        if intent != base["final"].get("intent"):
            passed, unwanted, action = False, 0, "disagreement"
        else:
            passed, unwanted, action = base["passed"], base["unwanted"], "reuse"
    else:
        passed, unwanted, action = False, 0, "error"
    return dict(case=case["id"], expected=case["intent"], predicted=intent, action=action,
                baseline=int(base["passed"]), passed=int(passed), unwanted=unwanted, generations=calls,
                first_ms=round(choice["ms"], 1), ms=round(ms, 1), failure=choice.get("failure", ""))


def report(data, logs, out):
    cases = {c["id"]: c for c in data["cases"]}
    records = []
    with runner("scripted") as child:
        for model in MODELS:
            choices = list(map(json.loads, (logs / f"wf-intent-{model}.jsonl").read_text().splitlines()))
            assert [r["case"] for r in choices] == list(cases) and all(r["model"] == model for r in choices)
            for tag in ("wf", "wf-challenge"):
                rows = list(map(json.loads, (logs / f"{tag}-{model}.jsonl").read_text().splitlines()))
                base = {r["case"]: r for r in rows if r["mode"] == "rules+repair"}
                group = [dict(suite=tag, model=model, **replay(child, data, cases[c["case"]], c, base[c["case"]]))
                         for c in choices if c["case"] in base]
                assert len(group) == (len(cases) if tag == "wf" else 8)
                records.extend(group)
                print(tag, model, "intent", sum(r["expected"] == r["predicted"] for r in group),
                      "median ms", round(median(r["ms"] for r in group)),
                      {k: sum(r[k] for r in group) for k in ("baseline", "passed", "unwanted", "generations")})
    out.mkdir(parents=True, exist_ok=True)
    with (out / "intent.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=records[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(records)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=[*MODELS, "report"])
    parser.add_argument("--logs", type=Path, default=Path(".build"))
    parser.add_argument("--out", type=Path, default=Path(".build"))
    args = parser.parse_args()
    fixture = json.loads((ROOT / "fixtures.json").read_text())
    if args.model == "report":
        report(fixture, args.logs, args.out)
    else:
        classify(fixture, args.model)
