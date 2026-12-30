#!/bin/bash
set -eu
swift build
bin=$(swift build --show-bin-path)
objects=()
for f in "$bin"/Tendedero.build/*.swift.o; do
  [[ "$f" == */main.swift.o ]] || objects+=("$f")
done
swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -I "$bin/Modules" scripts/qa/SyncTests.swift "${objects[@]}" -o "$bin/check-sync"
"$bin/check-sync"
