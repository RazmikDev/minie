"""Display the saved comparison, optionally revealing one difficulty level at a time."""
import argparse
import os
from pathlib import Path
import sys
import time

from bench import HERE, MODELS
from report import load, stats


def style(text, code):
    if sys.stdout.isatty() and "NO_COLOR" not in os.environ:
        return f"\033[{code}m{text}\033[0m"
    return text


def cell(rows):
    s = stats(rows)
    outcomes = s["passed"]
    precise = s["matched"]
    n = s["trials"]
    bar = (style("▰" * precise, "36") + style("◆" * (outcomes-precise), "33")
           + style("▱" * (n-outcomes), "90"))
    return bar + " " * (13-n) + style(f"{outcomes:>2}/{n:<2}", "1") + style(f"{s['median']:>6.2f}s", "94")


def board(folder, animate=False):
    routes = load("routes", folder)[1]
    sequences = load("sequences", folder)[1] + load("continuations", folder)[1]
    control = load("capacity", folder)[1]
    scores = [("Choose a tool route", "hops", routes),
              ("Build an ordered plan   /   8 slots", "steps", sequences),
              ("Repeat the last level   /   9 slots   ·   separate control, one pass", "steps", control)]

    def line(text="", delay=0):
        print(text, flush=True)
        if animate and delay:
            time.sleep(delay)

    line()
    line(" " + style(" MINIE ", "1;7;36") + style("   Local model comparison", "1")
         + style("   /   48 tasks  ·  2 passes + control  ·  M4 Max", "37"))
    line()
    line(" " * 13 + "   ".join(style(f"{s:<25}", "1;95") for s in
                               ["Apple on device", "GPT-OSS 20B", "GPT-OSS 120B"]))
    line(" " * 13 + "   ".join([style("Trials        Pass Median", "37")] * 3), .5)
    for label, units, trials in scores:
        rows = [r for r in trials if r["position"]]
        line()
        line(" " + style(label, "1") + "  " + style("─" * (90-len(label)), "90"), .35)
        for depth in sorted({r["depth"] for r in rows}):
            cells = [cell([r for r in rows if r["model"] == model and r["depth"] == depth])
                     for model in MODELS]
            line(f" {depth:>2} {units:<9}" + "   ".join(cells), .52)
    line()
    line(" " + style("▰", "36") + " Pass with reference plan     " + style("◆", "33")
         + " Right outcome only     " + style("▱", "90") + " Miss")
    line(" " + style("Saved trials  ·  Simulated tools  ·  Timings include failures and exclude warmups", "37"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, default=HERE)
    parser.add_argument("--animate", action="store_true")
    args = parser.parse_args()
    board(args.folder, args.animate)
