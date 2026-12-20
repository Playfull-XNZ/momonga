#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
inventory="$(mktemp -d /private/tmp/momonga-inventory.XXXXXXXX)"
verify_sources() {
  local result=$?
  trap - EXIT
  if [[ -s "$inventory/ready" ]]; then
    if ! "$inventory/check" > "$inventory/after" || ! cmp -s "$inventory/before" "$inventory/after"; then
      echo "The Momonga input source inventory changed during testing." >&2
      result=1
    else
      echo "Input source IDs, multiplicities, enabled flags and icon URLs unchanged"
    fi
  fi
  rm -rf "$inventory"
  exit "$result"
}
trap verify_sources EXIT
swiftc Tests/IMK/InputInventory.swift -o "$inventory/check"
"$inventory/check" > "$inventory/before"
echo yes > "$inventory/ready"
for suite in bundles release instances input-sources core support-server fallback schemes imk-bridge palette controller continuous-input capsule appearance audio-devices local-asr scrollbars sync updates benchmark; do
  echo "==> $suite"
  case "$suite" in
    support-server) python3 -B -m unittest discover -s SupportServer ;;
    continuous-input) bash Tests/test-controller.sh --continuous-input ;;
    capsule) bash Tests/test-capsule.sh --benchmark ;;
    benchmark) bash Tests/benchmark.sh ;;
    *) bash "Tests/test-$suite.sh" ;;
  esac
done
