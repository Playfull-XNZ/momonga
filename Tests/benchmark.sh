#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "${1:-$here/..}"
work="$(mktemp -d /private/tmp/momonga-bench.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
sources=()
while IFS= read -r -d '' source; do sources+=("$source"); done < <(find Momonga/Sources -name '*.swift' -print0)
if [[ -f MomongaIME/sources/CandidateAppearance.swift ]]; then
  sources+=(MomongaIME/sources/CandidateAppearance.swift)
fi
if [[ -f MomongaIME/sources/CapsuleStyle.swift ]]; then
  sources+=(MomongaIME/sources/{CapsuleStyle,SquirrelCapsuleView}.swift)
fi
flags=(-D MOMONGA_TESTS)
# Only omit newer probes when comparing against a checkout predating diagnostics.
if [[ $# -gt 0 && ! -f Momonga/Sources/ProductDiagnostics.swift ]]; then
  flags+=(-D BENCHMARK_LEGACY)
fi
swiftc -Osize -j 6 -parse-as-library "${flags[@]}" -target "$(uname -m)-apple-macos15.0" \
  -Xlinker -weak_framework -Xlinker FoundationModels -lz -larchive \
  MomongaIME/sources/IMKTransport.swift "${sources[@]}" "$here/TestDefaults.swift" "$here/Benchmark.swift" -o "$work/test"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/test" "$work"
