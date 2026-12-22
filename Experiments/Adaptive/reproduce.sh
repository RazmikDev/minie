#!/bin/sh
# Run from the repository root with Apple Intelligence and local gpt-oss:20b.
set -eu
dir=Experiments/Adaptive
shasum -c "$dir/frozen.sha256"
swift build
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
  -module-cache-path .build/eval-cache -I .build/debug "$dir"/*.swift \
  .build/debug/MinieCore.o .build/debug/MinieModels.o -o .build/mini-adaptive
sh "$dir/Audit/build.sh"
python3 -B "$dir/Audit/check.py"
for model in apple oss
do
    python3 -B "$dir/run.py" "$model" > ".build/ad-main-$model.jsonl"
    for mode in contract adaptive
    do
        python3 -B "$dir/run.py" "$model" --mode "$mode" --fixtures "$dir/validation.json" \
            > ".build/ad-new-$mode-$model.jsonl"
    done
    python3 -B "$dir/run.py" "$model" --mode contract > ".build/ad-contract-$model.jsonl"
done
python3 -B "$dir/summarize.py"
python3 -B "$dir/Audit/check.py" --logs .build --traces .build/traces.csv
