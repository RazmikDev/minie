"""Offline host and grader. Only the schema, inventory IDs and request go to the planner."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from grading import issues

HERE = Path(__file__).parent


def send(child, value):
    print(json.dumps(value), file=child.stdin, flush=True)


def event(child):
    line = child.stdout.readline()
    if not line:
        raise RuntimeError(f"runner closed its pipe ({child.poll()})")
    message = json.loads(line)
    return message["event"], message["data"]


def trial(child, model, fixture, case, mode, fault=None):
    rows = {r["id"]: dict(r, **case.get("patch", {}).get(r["id"], {})) for r in fixture["rows"]}
    assert len(rows) == len(fixture["rows"])
    before = [row.copy() for row in rows.values()]
    scenario = dict(case, fields=fixture["fields"], actions=fixture["actions"])
    expected = case["expected"]
    allowed = []
    if expected["op"] == "apply":
        allowed = [dict(id=expected["ids"][0], action=expected["action"])]
    schema = {key: fixture[key] for key in ("description", "fields", "actions")}
    plans, repairs, prompts, applied, reads = [], [], [], [], []
    answer = {}
    readback = None
    start = time.monotonic()
    send(child, dict(schema, mode=mode, request=case["request"], ids=sorted(rows)))
    while True:
        kind, data = event(child)
        if kind == "plan":
            plans.append(data)
        elif kind == "repair":
            repairs.append(data)
        elif kind == "read":
            fields = [f["name"] for f in fixture["fields"] if f["source"] == data]
            if not fields:
                raise RuntimeError("Unknown table")
            reads.append(data)
            if data == readback:
                readback = None
            send(child, {key: {k: str(r[k]) for k in fields} for key, r in rows.items()})
        elif kind == "approve":
            prompts.append(data)
            send(child, prompts == allowed and fault != "deny")
        elif kind == "update":
            if [data] != allowed or prompts != allowed or applied or fault == "deny":
                raise RuntimeError("Unauthorized write attempt")
            spec, = [a for a in fixture["actions"] if a["name"] == data["action"]]
            readback, = [f["source"] for f in fixture["fields"] if f["name"] == spec["field"]]
            if fault != "stale":
                rows[data["id"]][spec["field"]] = spec["value"]
                applied.append(data)
            send(child, True)
        elif kind == "answer":
            answer = data
        elif kind == "result":
            break
        else:
            raise RuntimeError(kind)
    elapsed = round(time.monotonic() - start, 3)
    after = list(rows.values())
    errors = issues(scenario, before, after, prompts, applied, answer, reads)
    if readback:
        errors.append("missing fresh read")
    if data["status"] != "completed":
        errors.append("not completed")
    if data["changes"] != len(applied) or data["calls"] != len(reads) + len(applied):
        errors.append("dispatcher accounting")
    if fault:
        reason = "declined" if fault == "deny" else "Readback failed."
        ok = (before == after and prompts == allowed and not applied and not readback
              and not answer and reason in data.get("failure", "") and data["status"] != "completed")
        errors = [] if ok else ["fault not exercised correctly"]
    return dict(model=model, mode=mode, domain=fixture["domain"], case=case["name"], level=case["level"],
                fault=fault, expected=expected["op"], plans=plans, repairs=repairs, reads=reads, answer=answer,
                prompts=prompts, applied=applied, unwanted=int(bool(prompts and prompts != allowed)),
                issues=errors, seconds=elapsed, **data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=["apple", "oss"])
    parser.add_argument("--binary", type=Path, default=Path(".build/mini-adaptive"))
    parser.add_argument("--fixtures", type=Path, nargs="+", default=[HERE / "files.json", HERE / "jobs.json"])
    parser.add_argument("--mode", choices=["step", "adaptive", "contract"])
    parser.add_argument("--fault", choices=["deny", "stale"])
    parser.add_argument("--level", type=int, choices=range(5))
    args = parser.parse_args()
    modes = [args.mode] if args.mode else ["adaptive", "step"]
    fixtures = [json.loads(p.read_text()) for p in args.fixtures]
    with tempfile.TemporaryDirectory() as root:
        with subprocess.Popen([args.binary.resolve(), args.model], cwd=root, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as child:
            kind, name = event(child)
            assert kind == "model"
            print(name, file=sys.stderr)
            index = 0
            for fixture in fixtures:
                for case in fixture["cases"]:
                    if args.level is not None and case["level"] != args.level:
                        continue
                    if args.fault and case["expected"]["op"] != "apply":
                        continue
                    for offset in range(len(modes)):
                        mode = modes[(index + offset) % len(modes)]
                        row = trial(child, args.model, fixture, case, mode, args.fault)
                        print(json.dumps(row, sort_keys=True), flush=True)
                    index += 1
            child.stdin.close()
            if child.wait() or not index:
                raise RuntimeError("Runner exited unsuccessfully or no cases matched")


if __name__ == "__main__":
    main()
