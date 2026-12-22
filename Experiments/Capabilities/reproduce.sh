#!/bin/sh
# Run from the repository root with the macOS 27 Command Line Tools.
set -eu
root=Experiments/Capabilities
swift build
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
  -module-cache-path .build/eval-cache -I .build/debug "$root"/*.swift \
  .build/debug/MinieCore.o .build/debug/MinieTools.o .build/debug/MinieModels.o \
  -o .build/mini-lab

shasum -a 256 .build/mini-lab "$root"/*.swift "$root"/run.py "$root"/known.py > .build/current-run.sha256
python3 -B "$root"/validate.py

capture_trials() {
    tag=$1
    shift
    python3 -B "$root"/run.py "$@" > ".build/lab-$tag.jsonl"
}

capture_trials base
for fault in deny stale
do
    capture_trials "base-$fault" --fault "$fault"
done
for id in a b
do
    module="$root/extension_$id.py"
    for mode in absent added distractor
    do
        capture_trials "$id-$mode" --mode "$mode" --plugin "$module"
    done
    capture_trials "$id-reverse" --mode added --plugin "$module" --reverse
    for fault in deny stale
    do
        capture_trials "$id-$fault" --mode added --plugin "$module" --fault "$fault"
    done
done
shasum -c .build/current-run.sha256
python3 -B "$root"/scores.py
