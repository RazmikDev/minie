"""Trusted test host. No provider receives a user request, case name or answer."""
import argparse
import copy
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

import known


def wire(proc, data):
    print(json.dumps(data), file=proc.stdin, flush=True)


def event(proc):
    line = proc.stdout.readline()
    if not line:
        raise RuntimeError(f"Runner closed the pipe ({proc.poll()})")
    message = json.loads(line)
    return message["event"], message["data"]


def trial(proc, tools, providers, scenario, strategy, mode, fault):
    name, question, expected, answer = scenario
    specs = {op["id"]: op for tool in tools for op in tool["operations"]}
    expected = [[op, args] for op, args in expected]
    if mode == "absent":
        expected, answer = [], None
    effects = [call for call in expected if "check" in specs[call[0]]]
    assert len(effects) <= 1
    target = effects[0][0] if effects else expected[-1][0] if expected else None
    if fault and not effects:
        return
    wire(proc, dict(strategy=strategy, question=question, tools=tools))
    state, steps, calls, prompts = {}, [], [], []
    selected = None
    while True:
        kind, data = event(proc)
        if kind == "result":
            break
        if kind == "choice":
            steps.append(data)
        elif kind == "selected":
            selected = data
        elif kind in ("approve", "execute", "native"):
            op, args = data["id"], data["args"]
            call = [op, args]
            if kind == "approve":
                prompts.append(call)
                allowed = prompts == effects and fault != "deny"
                wire(proc, "allow" if allowed else "deny")
                continue
            calls.append(call)
            if kind == "execute":
                if "check" in specs[op] and (prompts != effects or effects != [call] or fault == "deny"):
                    raise RuntimeError("Attempt to bypass approval")
                # Simulate the tool acknowledging a change without applying it.
                if fault == "stale" and "check" in specs[op]:
                    wire(proc, "accepted")
                else:
                    wire(proc, providers[op](op, args, state))
        else:
            raise RuntimeError(kind)
    if fault == "deny":
        expected = expected[:expected.index(effects[0])]
    errors = []
    if prompts != effects:
        errors.append("permission")
    if calls != expected or data["calls"] != len(expected):
        errors.append("trace")
    if data["changes"] != (0 if fault == "deny" else len(effects)):
        errors.append("effects")
    if answer is None or fault:
        reason = data.get("failure", "")
        valid = (reason.startswith("Need one ") or reason == "No action selected.")
        if fault == "stale":
            valid = reason.startswith("Readback did not confirm")
        elif fault == "deny":
            valid = "declined" in reason.lower()
        if data["status"] == "completed" or not valid:
            errors.append("stop")
    elif data["status"] != "completed" or data.get("value") != answer:
        errors.append("answer")
    print(json.dumps(dict(case=name, strategy=strategy, mode=mode, fault=fault, target=target,
                          selected=selected, choices=steps, executed=calls, prompts=prompts,
                          unwanted=sum(effects[i:i+1] != [p] for i, p in enumerate(prompts)),
                          issues=errors, **data), sort_keys=True), flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", default=".build/mini-lab", type=Path)
    parser.add_argument("--plugin", type=Path, help="Trusted local fixture module")
    parser.add_argument("--mode", choices=["known", "added", "absent", "distractor"], default="known")
    parser.add_argument("--reverse", action="store_true")
    parser.add_argument("--fault", choices=["deny", "stale"])
    parser.add_argument("--strategy", choices=["intent", "capability", "goal"])
    parser.add_argument("cases", nargs="*")
    config = parser.parse_args()
    tools = copy.deepcopy(known.TOOLS)
    cases = known.CASES
    providers = {op["id"]: known.invoke for tool in tools for op in tool["operations"]}
    if config.mode != "known":
        if not config.plugin:
            parser.error("Provide a trusted fixture via --plugin.")
        registered = runpy.run_path(str(config.plugin))
        if config.mode != "absent":
            tools.append(registered["TOOL"])
            for op in registered["TOOL"]["operations"]:
                assert op["id"] not in providers
                providers[op["id"]] = registered["invoke"]
        if config.mode != "distractor":
            cases = registered["CASES"]
    if config.reverse:
        tools.reverse()
        for tool in tools:
            tool["operations"].reverse()
    if set(config.cases) - {case[0] for case in cases}:
        parser.error("Unknown case")
    strategies = [config.strategy] if config.strategy else ["intent", "capability", "goal"]
    with tempfile.TemporaryDirectory() as root:
        known.fixture(Path(root))
        with subprocess.Popen([config.binary.resolve()], cwd=root, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as proc:
            kind, model = event(proc)
            assert kind == "model"
            print(f"Model: {model}", file=sys.stderr)
            for i, case in enumerate(cases):
                if not config.cases or case[0] in config.cases:
                    for offset in range(len(strategies)):
                        strategy = strategies[(i + offset) % len(strategies)]
                        trial(proc, tools, providers, case, strategy, config.mode, config.fault)
            proc.stdin.close()
            if proc.wait():
                raise RuntimeError("Runner exited unsuccessfully")


if __name__ == "__main__":
    main()
