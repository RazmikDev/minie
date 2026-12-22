#!/bin/sh
# Run from the repository root. Add the second local tag only in build copies.
set -eu
shasum -c Experiments/Workflows/frozen.sha256
shasum -c Experiments/Adaptive/frozen.sha256
swift build
mkdir -p .build/depth
for task in Adaptive Workflows; do
    src=Experiments/$task
    test "$(grep -c 'case "oss":' "$src/Runner.swift")" = 1
    test "$(grep -c 'OllamaModelClient(name: "gpt-oss:20b")' "$src/Runner.swift")" = 1
    sed -e 's/case "oss":/case "oss", "large":/' \
        -e 's/OllamaModelClient(name: "gpt-oss:20b")/OllamaModelClient(name: CommandLine.arguments[1] == "large" ? "gpt-oss:120b" : "gpt-oss:20b")/' \
        "$src/Runner.swift" > ".build/depth/$task.swift"
    case "$task" in
        Adaptive) set -- "$src/Contract.swift" "$src/Machine.swift" ;;
        Workflows) set -- Experiments/Capabilities/Registry.swift "$src/Routes.swift" "$src/Workflow.swift" ;;
    esac
    swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
        -module-cache-path .build/eval-cache -I .build/debug \
        "$@" "$src/Planner.swift" ".build/depth/$task.swift" \
        .build/debug/MinieCore.o .build/debug/MinieModels.o -o ".build/depth/$task"
done
sh Experiments/Adaptive/Audit/build.sh

# Exploratory control. Only the initial batch size changes, in both the
# guided generation schema and the corresponding admission check.
src=Experiments/Adaptive
test "$(grep -c 'single ? 1 : 8' "$src/Planner.swift")" = 2
sed 's/single ? 1 : 8/single ? 1 : 9/g' "$src/Planner.swift" > .build/depth/ExtraSlot.swift
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
    -module-cache-path .build/eval-cache -I .build/debug \
    "$src/Contract.swift" "$src/Machine.swift" .build/depth/ExtraSlot.swift .build/depth/Adaptive.swift \
    .build/debug/MinieCore.o .build/debug/MinieModels.o -o .build/depth/Adaptive9
