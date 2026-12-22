"""Run one complete, serial, three-model pass. The original hosts own tool access and grading."""
import argparse
from contextlib import contextmanager
import hashlib
from importlib.util import module_from_spec, spec_from_file_location
import json
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
BUILD = HERE.parents[2] / ".build"
MODELS = {"apple": "AFM 3 Core Advanced", "oss": "gpt-oss:20b", "large": "gpt-oss:120b"}
TRACKS = ("routes", "sequences", "continuations")


def fixture(track):
    if track == "capacity":
        track = "continuations"
    base = "sequences" if track == "continuations" else track
    raw = (HERE / f"{base}.json").read_bytes()
    data = json.loads(raw)
    if track == "continuations":
        extra = (HERE / "continuations.json").read_bytes()
        data["cases"] = json.loads(extra)
        raw += extra
    return data, hashlib.sha256(raw).hexdigest()


def host(name):
    folder = HERE.parents[1] / name
    sys.path.insert(0, str(folder))
    try:
        spec = spec_from_file_location(name, folder / "run.py")
        module = module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    finally:
        sys.path.pop(0)


routes, records = host("Workflows"), host("Adaptive")
routes.BINARY = BUILD / "depth/Workflows"


@contextmanager
def process(binary, model):
    with tempfile.TemporaryDirectory() as work, subprocess.Popen(
            [binary, model], cwd=work, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        try:
            event, name = routes.event(child)
            if event != "model" or (model in MODELS and model != "apple" and name != MODELS[model]):
                raise RuntimeError(f"Unexpected handshake {event} {name}")
            print(f"{model}: {name}", flush=True)
            yield child, name
        finally:
            child.stdin.close()
            if child.wait():
                raise RuntimeError("Runner exited unsuccessfully")


def verify(track, data):
    if track == "routes":
        routes.verify(dict(data, cases=[data["warmup"]] + data["cases"]))
        return
    checks = 0
    with process(BUILD / "mini-adaptive-replay", "scripted") as (child, _):
        for case in [data["warmup"]] + data["cases"]:
            if len(case["plan"]) != case["level"]:
                raise ValueError(f"Bad depth: {case['name']}")
            faults = [None, "deny", "stale"] if case["expected"]["op"] == "apply" else [None]
            for fault in faults:
                steps = case["plan"]
                records.send(child, [steps[:8]] + [[s] for s in steps[8:]])
                row = records.trial(child, "recorded", data, case, "adaptive", fault=fault)
                if row["issues"] or (not fault and row["answer"].get("reason") != case["expected"].get("reason")):
                    raise ValueError(row)
                checks += 1
    print("Sequence replay checks passed", checks, flush=True)


def schedule(data, repeat):
    cases = data["cases"].copy()
    random.Random(4242).shuffle(cases)
    if repeat == 2:
        cases.reverse()
    models = list(MODELS)
    if repeat == 2:
        models.reverse()
    return models, [data["warmup"]] + cases


def measure(child, track, model, data, case):
    start = time.perf_counter_ns()
    if track == "routes":
        row = routes.trial(child, model, data, case, "rules+repair", reset=True)
        if any(e["cached"] for e in row["events"]):
            raise RuntimeError("Cached decision")
        row["generations"] = len(row["events"])
        # The full table is independently reproducible from the immutable fixture and effects.
        row.pop("tables")
    else:
        row = records.trial(child, model, data, case, "adaptive")
        if case["expected"]["op"] == "stop" and row["answer"].get("reason") != case["expected"]["reason"]:
            row["issues"].append("wrong stop reason")
    row["wall_ms"] = round((time.perf_counter_ns() - start) / 1e6, 2)
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("track", choices=TRACKS + ("capacity",))
    parser.add_argument("--round", type=int, choices=[1, 2])
    parser.add_argument("--out", type=Path, default=BUILD / "depth")
    args = parser.parse_args()
    data, digest = fixture(args.track)
    verify(args.track, data)
    if not args.round:
        return
    models, cases = schedule(data, args.round)
    binary = routes.BINARY if args.track == "routes" else BUILD / "depth/Adaptive"
    if args.track == "capacity":
        binary = BUILD / "depth/Adaptive9"
    args.out.mkdir(exist_ok=True, parents=True)
    with (args.out / f"{args.track}-{args.round}.jsonl").open("x") as stream:
        for model in models:
            with process(binary, model) as (child, name):
                for i, case in enumerate(cases):
                    row = measure(child, args.track, model, data, case)
                    if args.track == "capacity":
                        row["max_batch"] = 9
                    row.update(round=args.round, position=i, variant=name, fixture=digest)
                    print(json.dumps(row, separators=(",", ":"), sort_keys=True), file=stream, flush=True)
                    print(i, row["case"], row["wall_ms"], row["issues"] or "OK", flush=True)
                    if i == 0 and model != "apple":
                        subprocess.run(["ollama", "ps"], check=True)


if __name__ == "__main__":
    main()
