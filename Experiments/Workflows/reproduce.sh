#!/bin/sh
# Run from the repository root. Runs sequentially so the two clients do not compete.
set -eu
dir=Experiments/Workflows
shasum -c "$dir/frozen.sha256"
shasum -c "$dir/challenge.sha256"
shasum -c "$dir/Intent/frozen.sha256"
swift build
sh "$dir/build.sh"
sh "$dir/Intent/build.sh"
python3 -B "$dir/run.py" scripted
python3 -B "$dir/test.py"
for model in oss apple
do
    python3 -B "$dir/run.py" "$model" > ".build/wf-$model.jsonl"
done
for model in oss apple
do
    python3 -B "$dir/challenge.py" "$model" > ".build/wf-challenge-$model.jsonl"
done
for model in apple oss
do
    python3 -B "$dir/Intent/compare.py" "$model" > ".build/wf-intent-$model.jsonl"
done
python3 -B "$dir/grade.py"
python3 -B "$dir/challenge.py" report
python3 -B "$dir/audit.py"
python3 -B "$dir/Intent/compare.py" report
shasum -c "$dir/frozen.sha256"
shasum -c "$dir/challenge.sha256"
shasum -c "$dir/Intent/frozen.sha256"
