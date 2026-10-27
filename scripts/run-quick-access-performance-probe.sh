#!/bin/bash
# CPU, peak RSS and rendered-output checks against production thumbnail code.
# Usage: scripts/run-quick-access-performance-probe.sh [--baseline-ref REV] [--iterations N] [--max-rss-mib N]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$(mktemp -d "${TMPDIR:-/tmp}/snapzy-quick-access-probe.XXXXXX")"
trap 'rm -rf "$BUILD"' EXIT
SOURCE="$ROOT/Snapzy/Features/QuickAccess/Services/QuickAccessThumbnailGenerator.swift"
LEGACY=0
if [ "${1:-}" = --baseline-ref ]; then
  [ "$#" -ge 2 ] || { echo '--baseline-ref requires a revision' >&2; exit 2; }
  git -C "$ROOT" show "$2:Snapzy/Features/QuickAccess/Services/QuickAccessThumbnailGenerator.swift" > "$BUILD/ThumbnailGenerator.swift"
  SOURCE="$BUILD/ThumbnailGenerator.swift"
  LEGACY=1
  shift 2
fi
# Validate options without consuming the arguments forwarded to each case.
validate_options() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --iterations|--max-rss-mib)
        if [ "$#" -lt 2 ] || ! [[ "$2" =~ ^[1-9][0-9]*$ ]]; then
          echo "$1 requires a positive integer" >&2
          return 2
        fi
        shift 2 ;;
      *) echo "Unknown option: $1" >&2; return 2 ;;
    esac
  done
}
validate_options "$@"
printf 'source_sha256=%s\n' "$(shasum -a 256 "$SOURCE" | awk '{print $1}')"
# The app uses SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor. Spell that out in
# the temporary probe copy so Swift 6.1 CLT can reproduce it, too.
python3 - "$SOURCE" "$BUILD/IsolatedThumbnailGenerator.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
marker = "enum ThumbnailGenerator {"
assert source.count(marker) == 1, "Review the actor-isolation shim after a source change"
Path(sys.argv[2]).write_text(source.replace(marker, "@MainActor\n" + marker))
PY
xcrun swiftc -O -swift-version 6 -parse-as-library \
  "$BUILD/IsolatedThumbnailGenerator.swift" \
  "$ROOT/scripts/swift-tools/quick-access-performance/thumbnail-probe.swift" \
  -o "$BUILD/probe"
"$BUILD/probe" --fixtures "$BUILD"
for name in large.jpg large.png wide.png small.png sample.tiff sample.gif; do
  "$BUILD/probe" --measure "$BUILD" "$name" "$@"
done
"$BUILD/probe" --measure "$BUILD" small.png --edge-cases
if [ "$LEGACY" -eq 1 ]; then
  "$BUILD/probe" --functional "$BUILD" --legacy
else
  "$BUILD/probe" --functional "$BUILD"
fi
