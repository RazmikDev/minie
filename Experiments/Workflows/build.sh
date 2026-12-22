#!/bin/sh
# Use the common capability registry and the same on-device clients as Minie.
set -eu
swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
  -module-cache-path .build/eval-cache -I .build/debug \
  Experiments/Capabilities/Registry.swift Experiments/Workflows/*.swift \
  .build/debug/MinieCore.o .build/debug/MinieModels.o -o .build/mini-workflows
