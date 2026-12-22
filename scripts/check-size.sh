#!/usr/bin/env bash
set -euo pipefail

# Count logical bytes, including the companion's embedded input method.
stage="${1:?Expected a staging directory}"
limit=90000000
bytes=$(find "$stage/小飞鼠.app" "$stage/Momonga.app" -type f -exec stat -f '%z' {} + |
  awk '{ n += $1 } END { printf "%.0f", n }')
echo "Combined app size: $bytes bytes"
[[ "$bytes" -gt 0 && "$bytes" -lt "$limit" ]] || { echo "Combined app size must be below 90 MB." >&2; exit 1; }
if [[ $# -eq 2 ]]; then
  bytes=$(stat -f '%z' "$2")
  echo "Archive size: $bytes bytes"
  [[ "$bytes" -gt 0 && "$bytes" -lt "$limit" ]] || { echo "Archive must be below 90 MB." >&2; exit 1; }
fi
