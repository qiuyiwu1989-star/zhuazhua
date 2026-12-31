#!/bin/bash
# AppKit smoke test. Only displays / captures windows owned by this process.
# Never registers a hotkey, touches the general pasteboard or starts the real app.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -j 5
bin=$(swift build --show-bin-path)
objects=()
for f in "$bin"/Tendedero.build/*.swift.o; do
  [[ "$f" == */main.swift.o ]] || objects+=("$f")
done
swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -I "$bin/Modules" scripts/qa/StudioSmoke.swift scripts/qa/LoginSmoke.swift "${objects[@]}" -o "$bin/check-studio"
directory=$(mktemp -d "$PWD/.build/studio-qa.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT
mkdir -p "$directory/Library/Preferences" "$directory/tmp"
export HOME="$directory" CFFIXED_USER_HOME="$directory" TMPDIR="$directory/tmp/"
export QA_SCREENSHOTS="${QA_SCREENSHOTS:-$directory}"
mkdir -p "$QA_SCREENSHOTS"
/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network-outbound)' "$bin/check-studio"
