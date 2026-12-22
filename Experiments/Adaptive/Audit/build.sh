#!/bin/sh
# Compile a test-only dispatcher using the frozen runner and a recorded policy.
set -eu
dir=Experiments/Adaptive
sed '/^        let model: any ModelClient/,/^        while let line = readLine()/c\
        try Wire.send("model", "recorded")\
        while let programs = readLine(), let line = readLine() {\
            let model = try Recorded(programs)
' "$dir/Runner.swift" > .build/AdaptiveReplay.swift
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
  -module-cache-path .build/eval-cache -I .build/debug \
  "$dir/Machine.swift" "$dir/Planner.swift" "$dir/Contract.swift" "$dir/Audit/Recorded.swift" .build/AdaptiveReplay.swift \
  .build/debug/MinieCore.o -o .build/mini-adaptive-replay
