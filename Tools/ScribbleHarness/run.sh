#!/bin/sh
# Offline tests for Scribble to Erase. Compiles the pure scribble core straight
# out of Ruled/Editor/PenGestures.swift (between its "Scribble core" markers)
# together with the synthetic scenes in main.swift, for macOS, and runs them.
#
#   Tools/ScribbleHarness/run.sh                 # PASS/FAIL matrix
#   DEBUG_SCENE="filling a checkbox" Tools/ScribbleHarness/run.sh   # details
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:-$HERE/../../Ruled/Editor/PenGestures.swift}"
OUT="${TMPDIR:-/tmp}/ruled-scribble-harness"
mkdir -p "$OUT"
{
  echo "import CoreGraphics"
  echo "import Foundation"
  awk '/^\/\/ MARK: - Scribble core/{on=1} on{print} /^\/\/ MARK: - End scribble core/{on=0}' "$SRC"
} > "$OUT/core.swift"
swiftc -O "$OUT/core.swift" "$HERE/main.swift" -o "$OUT/harness"
"$OUT/harness"
