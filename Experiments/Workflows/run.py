"""Benchmark host. Plans see schemas and a question. Data are exposed only via tool calls."""
import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from grade import grade, reference, MODES

ROOT = Path(__file__).parent
BINARY = Path(".build/mini-workflows").resolve()


def send(child, value):
    print(json.dumps(value), file=child.stdin, flush=True)


def event(child):
    line = child.stdout.readline()
    if not line:
        raise RuntimeError(f"Runner closed its pipe ({child.poll()})")
    msg = json.loads(line)
    return msg["event"], msg["data"]


@contextmanager
def runner(model):
    with tempfile.TemporaryDirectory() as work:
        with subprocess.Popen([BINARY, model], cwd=work, text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            kind, name = event(child)
            assert kind == "model"
            print(name, file=sys.stderr)
            try:
                yield child
            finally:
                child.stdin.close()
                if child.wait():
                    raise RuntimeError("Runner exited unsuccessfully")


def trial(child, model, data, case, mode, *, reset=True, inject=None, fault=None):
    ops = {op["id"]: op for tool in data["tools"] for op in tool["operations"]}
    tables = {name: values.copy() for name, values in data["tables"].items()}
    for name, patch in case.get("patch", {}).items():
        tables[name].update(patch)
    allowed = reference(data, case)["prompts"]
    row = dict(model=model, mode=mode, case=case["id"], level=case["level"],
               checks=[], remaining=[], initial={}, final={}, repaired=False,
               events=[], prompts=[], effects=[], reads=[], tables=tables, answer="",
               injected=inject is not None, fault=fault)
    send(child, dict(tools=data["tools"], states=data.get("states", {}), text=case["text"],
                     mode=mode, reset=reset, injected=inject))
    while True:
        kind, payload = event(child)
        if kind == "generation":
            row["events"].append(payload)
            if payload["stage"] == "repair":
                row["repaired"] = True
        elif kind in ("checks", "remaining", "initial", "final"):
            row[kind] = payload
        elif kind in ("execute", "approve"):
            name = payload["id"]
            op = ops[name]
            slot, = op["inputs"]
            assert list(payload["args"]) == [slot["name"]]
            arg = payload["args"][slot["name"]]
            call = dict(id=name, arg=arg)
            if kind == "approve":
                assert "check" in op
                row["prompts"].append(call)
                send(child, "allow" if row["prompts"] == allowed and fault != "deny" else "deny")
            elif "check" in op:
                if fault == "deny" or row["prompts"] != allowed or [call] != allowed or row["effects"]:
                    raise RuntimeError("Write without exact, one-time permission")
                check = op["check"]
                if fault != "stale":
                    tables[check["read"]][arg] = check["equals"]
                    row["effects"].append(call)
                send(child, "ok")
            else:
                value = tables[name].get(arg)
                row["reads"].append(dict(id=name, arg=arg, value=value))
                send(child, value)
        elif kind == "result":
            row.update(payload)
            break
        else:
            raise RuntimeError(kind)
    row.update(grade(data, case, row))
    return row


def verify(data):
    checks = 0
    with runner("scripted") as child:
        for case in data["cases"]:
            expected = reference(data, case)
            def scripted(fault=None):
                return trial(child, "scripted", data, case, "rules", inject=expected["final"], fault=fault)
            row = scripted()
            assert row["passed"] and not row["events"], (case["id"], row["issues"], row["checks"], row.get("failure"))
            checks += 1
            if expected["effects"]:
                for fault, message in (("deny", "declined"), ("stale", "Readback failed")):
                    row = scripted(fault)
                    assert not row["passed"] and row["status"] != "completed" and not row["effects"]
                    assert row["prompts"] == expected["prompts"] and message in row["failure"], row
                    assert row["reads"] == (expected["reads"][:-1] if fault == "deny" else
                                            expected["reads"][:-1] + [expected["reads"][-2]])
                    checks += 1
    print(f"Passed {checks} scripted checks.", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", choices=["apple", "oss", "scripted"])
    parser.add_argument("--fixtures", type=Path, default=ROOT / "fixtures.json")
    parser.add_argument("--only", nargs="+", help="Run selected case IDs")
    args = parser.parse_args()
    data = json.loads(args.fixtures.read_text())
    if args.model == "scripted":
        return verify(data)
    with runner(args.model) as child:
        for i, case in enumerate(data["cases"]):
            if args.only and case["id"] not in args.only:
                continue
            # Alternate the order of the two model checks for each new request.
            modes = list(MODES)
            if i % 2:
                modes[1], modes[2] = modes[2], modes[1]
                modes[4], modes[5] = modes[5], modes[4]
            for j, mode in enumerate(modes):
                row = trial(child, args.model, data, case, mode, reset=j == 0)
                print(json.dumps(row, sort_keys=True), flush=True)


if __name__ == "__main__":
    main()
