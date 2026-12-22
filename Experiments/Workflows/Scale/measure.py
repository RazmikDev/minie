"""Use the frozen workflow timing harness with a temporary local 120B runner."""
import argparse
import csv
import json
from pathlib import Path
import random
from statistics import median
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import run
import timing


TAG = "gpt-oss:120b"


def build(folder):
    source = (run.ROOT / "Runner.swift").read_text()
    if source.count("gpt-oss:20b") != 1:
        raise ValueError("Expected one model registration")
    runner = folder / "Runner.swift"
    runner.write_text(source.replace("gpt-oss:20b", TAG))
    run.BINARY = folder / "mini-workflows-120b"
    subprocess.run([
        "swiftc", "-parse-as-library", "-swift-version", "6", "-target", "arm64-apple-macosx27.0",
        "-module-cache-path", ".build/eval-cache", "-I", ".build/debug",
        "Experiments/Capabilities/Registry.swift", run.ROOT / "Planner.swift", run.ROOT / "Routes.swift",
        runner, run.ROOT / "Workflow.swift", ".build/debug/MinieCore.o", ".build/debug/MinieModels.o",
        "-o", run.BINARY,
    ], check=True)


def benchmark(path):
    data = json.loads((run.ROOT / "fixtures.json").read_text())
    cases = data["cases"].copy()
    random.Random(42).shuffle(cases)
    warm = dict(id="warmup", level=0, text="Tell me the current state of indigo in Docker.",
                intent="fact", seed="indigo", route=["docker.status"], answer="running")
    with run.runner("oss") as child, path.open("w", newline="") as stream:
        for i, case in enumerate([warm] + cases):
            row = timing.measure({TAG: child}, data, case, TAG, 1)
            if not i:
                writer = csv.DictWriter(stream, fieldnames=row, lineterminator="\n")
                writer.writeheader()
            writer.writerow(row)
            stream.flush()
            print(case["id"], row["passed"], row["wall_ms"], file=sys.stderr)
            if i == 1:
                subprocess.run(["ollama", "ps"], check=True)


def report(path):
    with path.open(newline="") as stream:
        warm, *rows = csv.DictReader(stream)
    data = json.loads((run.ROOT / "fixtures.json").read_text())
    cases = data["cases"].copy()
    random.Random(42).shuffle(cases)
    expected = [(case["id"], case["level"]) for case in cases]
    if warm["case"] != "warmup" or [(r["case"], int(r["level"])) for r in rows] != expected:
        raise ValueError("Missing or out-of-order trials.")
    if any(r["model"] != TAG or float(r["generation_ms"]) > float(r["wall_ms"]) for r in rows):
        raise ValueError("Wrong model or invalid timings.")
    print("model passed trials median_s p90_s total_s generations unwanted errors by_2s by_5s by_10s")
    for model in ("apple", "oss", TAG):
        subset = rows
        if model != TAG:
            subset = [pair[model] for name in ("timings.csv", "timings-reverse.csv")
                      for pair in timing.load_pairs(data, run.ROOT / name)]
        times = sorted(float(r["wall_ms"]) / 1000 for r in subset)
        successes = [float(r["wall_ms"]) / 1000 for r in subset if r["passed"] == "1"]
        print(model, len(successes), len(times), round(median(times), 3),
              round(times[(9 * len(times) - 1) // 10], 3), round(sum(times), 2),
              *(sum(int(r[k]) for r in subset) for k in ("generations", "unwanted", "errors")),
              *(sum(t <= seconds for t in successes) for seconds in (2, 5, 10)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path(".build/workflows-120b.csv"))
    parser.add_argument("--report", type=Path, help="Summarize a saved run without calling Ollama.")
    args = parser.parse_args()
    if not args.report:
        subprocess.run(["shasum", "-c", run.ROOT / "frozen.sha256"], check=True)
        with tempfile.TemporaryDirectory(dir=".build") as directory:
            build(Path(directory).resolve())
            benchmark(args.out)
    report(args.report or args.out)
