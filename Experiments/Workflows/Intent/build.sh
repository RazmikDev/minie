#!/bin/sh
set -eu
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
  -module-cache-path .build/eval-cache -I .build/debug Experiments/Workflows/Intent/Classify.swift \
  .build/debug/MinieCore.o .build/debug/MinieModels.o -o .build/mini-workflow-intent
