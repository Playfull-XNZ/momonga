#!/usr/bin/env bash
# Prepare fresh, isolated Rime roots using the application's pinned assets.
# MOMONGA_PREPARE_TOOL: build the tool there once and use it from there on.
set -euo pipefail
umask 077
[[ $# -ge 1 ]] || { echo "Usage: $0 OUTPUT_DIRECTORY [ROOT...]" >&2; exit 2; }
cache="${MOMONGA_TEST_ASSETS:-$HOME/Library/Caches/app.momonga.tests/pinyin}"
mkdir -p "$1" "$cache"
out=$(cd "$1" && pwd -P)
cache=$(cd "$cache" && pwd -P)
work=$(mktemp -d "$out/prepare.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/tmp"
cd "$(dirname "$0")/../.."
tool="${MOMONGA_PREPARE_TOOL:-$work/prepare}"
if [[ ! -x "$tool" ]]; then
  sources=()
  while IFS= read -r -d '' file; do sources+=("$file"); done < <(find Momonga/Sources -name '*.swift' -print0)
  swiftc -j 4 -parse-as-library -D MOMONGA_TESTS -target "$(uname -m)-apple-macos15.0" \
    -Xlinker -weak_framework -Xlinker FoundationModels -lz -larchive \
    MomongaIME/sources/{IMKTransport,CandidateAppearance,CapsuleStyle,SquirrelCapsuleView}.swift \
    "${sources[@]}" Tests/Dictionary/PreparePinyin.swift -o "$tool"
fi
HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" \
  "$tool" "$cache" "$work" "$out" "${@:2}"
