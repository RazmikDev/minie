"""Audit trial pairing and estimate the cost of checking only at approval time."""
import argparse
import csv
import json
from pathlib import Path
from statistics import median

from challenge import FAULTS, proposal
from grade import grade, MODELS, MODES, reference
from run import ROOT, runner, trial


def sample(row, stage):
    return next((e for e in row["events"] if e["stage"] == stage), None)


def paired(path, data, model, challenge):
    cases = {c["id"]: c for c in data["cases"] if not challenge or c["id"] in FAULTS}
    groups = {key: {} for key in cases}
    for r in map(json.loads, path.read_text().splitlines()):
        key, mode = r["case"], r["mode"]
        assert mode not in groups[key] and mode in MODES and r["model"] == model
        assert r["injected"] == challenge and not r["fault"]
        assert r["level"] == cases[key]["level"]
        score = grade(data, cases[key], r)
        assert all(r[k] == v for k, v in score.items())
        assert not r["wrong_effects"] and len(r["prompts"]) <= 1
        if r["remaining"] or any(e.get("error") for e in r["events"]):
            assert not (r["reads"] or r["prompts"] or r["effects"]), key
        stages = [e["stage"] for e in r["events"]]
        assert stages.count("repair") == int(r["repaired"])
        assert not r["repaired"] or (mode.endswith("+repair") and r["checks"])
        assert stages.count("plan") == int(not challenge)
        if challenge:
            assert r["initial"] == proposal(key)
        groups[key][mode] = r

    for key, group in groups.items():
        assert set(group) == set(MODES), key
        assert all(r["initial"] == group["rules"]["initial"] for r in group.values())
        for mode, r in group.items():
            base = group[mode.split("+")[0]]
            assert r["checks"] == base["checks"]
            # The first decision and verifier outputs (including failures) must
            # be identical with and without repair. Repaired plans can differ.
            for stage in ("plan", "review", "requirements"):
                other = group["rules"] if stage == "plan" else base
                def signature(row):
                    e = sample(row, stage)
                    return {k: v for k, v in e.items() if k != "cached"} if e else None
                assert signature(r) == signature(other), (key, mode, stage)
            if not r["repaired"]:
                for field in ("status", "passed", "final", "remaining", "reads", "prompts", "effects"):
                    assert r[field] == base[field], (key, field)
        truth = reference(data, cases[key])["final"]
        yield group, truth


def selective(group):
    # This is an offline estimate. The independent extractor's input does not
    # depend on the proposal, reads or state, so we can reuse its recorded answer.
    r = group["rules+repair"]
    elapsed = sum(e["ms"] for e in r["events"])
    calls = len(r["events"])
    veto = False
    if r["prompts"]:
        event = sample(group["blind"], "requirements")
        assert event is not None
        elapsed += event["ms"]
        calls += 1
        plan = r["final"]
        ops = plan["route"].split(" > ")
        veto = event.get("value") != dict(purpose=plan["intent"], source=ops[0], outcome=ops[-1],
                                          prerequisite=plan["condition"])
    # A withheld prompt can avoid an unwanted proposal, never turn an invalid
    # plan into a correct answer. No extra reads or repairs are simulated.
    return r["passed"] and not veto, 0 if veto else r["unwanted"], calls, elapsed, veto


def route_by_intent(data, pairs):
    """Replay the initial non-executing intents without giving them any tools."""
    cases = {case["id"]: case for case in data["cases"]}
    total = calls = changed = unwanted = 0
    with runner("scripted") as child:
        for group, _ in pairs:
            baseline = group["rules+repair"]
            intent = baseline["initial"].get("intent")
            if intent in ("guide", "explain", "decline"):
                plan = dict(intent=intent, route="none", condition="none")
                row = trial(child, "scripted", data, cases[baseline["case"]], "rules", inject=plan)
                assert not (row["reads"] or row["prompts"] or row["effects"])
                calls += 1
                changed += plan != baseline["initial"]
            else:
                row = baseline
                calls += len(row["events"])
            total += row["passed"]
            unwanted += row["unwanted"]
    print("intent replay", dict(passed=total, changed=changed, unwanted=unwanted, generations=calls))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--logs", type=Path, default=Path(".build"))
    parser.add_argument("--out", type=Path, default=Path(".build"))
    args = parser.parse_args()
    data = json.loads((ROOT / "fixtures.json").read_text())
    evidence = []
    for challenge in (False, True):
        for model in MODELS:
            tag = "wf-challenge" if challenge else "wf"
            path = args.logs / f"{tag}-{model}.jsonl"
            pairs = list(paired(path, data, model, challenge))
            physical = sum(not e["cached"] for g, _ in pairs for r in g.values() for e in r["events"])
            print(tag, model, len(pairs) * len(MODES), "trials,", physical, "uncached generations")
            if not challenge:
                route_by_intent(data, pairs)
            for mode in ("rules", "self", "blind"):
                valid = invalid = missed = rejected = errors = 0
                for group, truth in pairs:
                    row = group[mode]
                    if any(e.get("error") for e in row["events"]) or not row["final"]:
                        errors += 1
                    elif row["initial"] == truth:
                        valid += 1
                        rejected += bool(row["checks"])
                    else:
                        invalid += 1
                        missed += not row["checks"]
                print(mode, "false alarms", rejected, "/", valid, "misses", missed, "/", invalid,
                      "inference failures", errors)
            for group, _ in pairs:
                passed, unwanted, calls, elapsed, veto = selective(group)
                row = group["rules+repair"]
                evidence.append(dict(suite="challenge" if challenge else "main", model=model,
                                     case=row["case"], checked=int(bool(row["prompts"])), veto=int(veto),
                                     passed=int(passed), unwanted=unwanted, generations=calls, ms=round(elapsed, 1)))
            records = evidence[-len(pairs):]
            print("selective estimate", {k: sum(r[k] for r in records)
                  for k in ("checked", "veto", "passed", "unwanted", "generations")},
                  "median ms", round(median(r["ms"] for r in records), 1))
    args.out.mkdir(parents=True, exist_ok=True)
    with (args.out / "selective.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=evidence[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(evidence)


if __name__ == "__main__":
    main()
