"""Build two clients of the same frozen capability study and run its original host."""
import argparse
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
LAB = Path("Experiments/Capabilities")
HERE = LAB / "Comparison"


def run(*args, **kwargs):
    subprocess.run(args, cwd=ROOT, check=True, **kwargs)


def replace_once(text, before, after):
    if text.count(before) != 1:
        raise ValueError(f"Expected exactly one occurrence of {before}")
    return text.replace(before, after)


def build(out):
    run("shasum", "-c", LAB / "frozen.sha256")
    run("shasum", "-c", HERE / "providers.sha256")
    run("swift", "build")
    for folder in ("pilot", "apple", "oss"):
        (out / folder).mkdir(parents=True, exist_ok=True)

    # Keep every change visible. Neither the frozen sources nor product files are edited.
    runner = (ROOT / LAB / "Runner.swift").read_text()
    runner = replace_once(runner, "let model = AppleModelClient()",
                          'let model = OllamaModelClient(name: "gpt-oss:20b")')
    runner = replace_once(runner, "Apple Intelligence unavailable", "Local model unavailable")
    runner = replace_once(runner, "model.variantName", "model.name")
    ollama = out / "pilot/Runner.swift"
    ollama.write_text(runner)

    original = LAB / "Strategy.swift"
    expanded = out / "Strategy.swift"
    expanded.write_text(replace_once((ROOT / original).read_text(),
                                     "maximumResponseTokens: 48", "maximumResponseTokens: 1024"))
    for name, strategy, client in [
        ("pilot/oss", original, ollama),
        ("pilot/apple", original, LAB / "Runner.swift"),
        ("oss/mini-lab", expanded, ollama),
        ("apple/mini-lab", expanded, LAB / "Runner.swift"),
    ]:
        run("swiftc", "-parse-as-library", "-swift-version", "6", "-target", "arm64-apple-macosx27.0",
            "-module-cache-path", ".build/eval-cache", "-I", ".build/debug",
            LAB / "Registry.swift", strategy, client, ".build/debug/MinieCore.o",
            ".build/debug/MinieTools.o", ".build/debug/MinieModels.o", "-o", out / name)


def capture(binary, path, *options):
    print(path, flush=True)
    with path.open("w") as log:
        run(sys.executable, "-B", LAB / "run.py", "--binary", binary, *options, stdout=log)


def study(folder):
    def collect(tag, *args):
        capture(folder / "mini-lab", folder / f"lab-{tag}.jsonl", *args)

    def extension(label, condition):
        mode = condition if condition in ("absent", "distractor") else "added"
        flags = ["--plugin", LAB / f"extension_{label}.py", "--mode", mode]
        if condition == "reverse":
            flags.append("--reverse")
        if condition in ("deny", "stale"):
            flags += ["--fault", condition]
        collect(f"{label}-{condition}", *flags)

    for label in "ab":
        extension(label, "added")
    collect("base")
    for condition in ("reverse", "absent", "distractor", "deny", "stale"):
        for label in "ab":
            extension(label, condition)
    for fault in ("deny", "stale"):
        collect(f"base-{fault}", "--fault", fault)
    run(sys.executable, "-B", LAB / "scores.py", "--logs", folder, "--out", folder)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path(".build/compare"))
    parser.add_argument("--build-only", action="store_true")
    parser.add_argument("--pilot-only", action="store_true")
    args = parser.parse_args()
    out = args.out.resolve()
    build(out)
    if args.build_only:
        return
    run(sys.executable, "-B", LAB / "validate.py")
    for model in ("apple", "oss"):
        capture(out / "pilot" / model, out / "pilot" / f"{model}.jsonl", "file-size", "start", "advice")
    if args.pilot_only:
        return
    for model in ("apple", "oss"):
        study(out / model)
    run(sys.executable, "-B", HERE / "summarize.py", "--logs", out, "--out", out)


if __name__ == "__main__":
    main()
