"""Replay decisions through Minie's dispatcher with no model or network."""
import argparse
import json
from pathlib import Path

from bench import BUILD, TRACKS, fixture, process, records, verify
from report import load


def replay(child, data, case, plan):
    records.send(child, [plan])
    return records.trial(child, "recorded", data, case, "adaptive")


def audit(folder):
    for track in TRACKS:
        verify(track, fixture(track)[0])
    data, _ = fixture("sequences")
    cases = {c["name"]: c for c in data["cases"]}
    if len(cases) != len(data["cases"]):
        raise ValueError("Duplicate case")
    with process(BUILD / "mini-adaptive-replay", "scripted") as (child, _):
        # Drop each nonterminal step independently. This tests how often a
        # weakened plan can still pass the original result checks by accident.
        survivors = {}
        attempts = 0
        for name, case in cases.items():
            plan = case["plan"]
            for i, step in enumerate(plan[:-1]):
                attempts += 1
                row = replay(child, data, case, plan[:i] + plan[i+1:])
                if not row["issues"] and row["answer"].get("reason") == case["expected"].get("reason"):
                    survivors.setdefault(name, []).append(step)
        print(f"{sum(map(len, survivors.values()))}/{attempts} omissions passed across {len(survivors)} cases")
        print(json.dumps(survivors, indent=2))
        if not folder:
            return
        _, rows = load("sequences", folder)
        count = 0
        for row in rows:
            if (not row["position"] or row["generations"] != 1 or len(row["plans"]) != 1
                    or row["repairs"] or row["status"] != "completed"):
                continue
            repeat = replay(child, data, cases[row["case"]], row["plans"][0])
            for key in ("answer", "reads", "prompts", "applied", "changes", "status"):
                if repeat[key] != row[key]:
                    raise ValueError(f"{row['case']}: inconsistent {key}")
            count += 1
        print(f"Replayed {count} completed one-generation decisions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, help="Also replay completed single-generation decisions here")
    audit(parser.parse_args().folder)
