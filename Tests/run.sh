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
# Run every suite even after a failure, then report all failures together.
# Pass suite names to run a subset, e.g. `bash Tests/run.sh controller sync`.
suites=(bundles release instances input-sources lifecycle core support-server fallback schemes imk-bridge palette controller continuous-input capsule appearance audio-devices local-asr scrollbars sync updates benchmark)
[[ $# -eq 0 ]] || suites=("$@")
failed=()
for suite in "${suites[@]}"; do
  echo "==> $suite"
  status=0
  case "$suite" in
    support-server) python3 -B -m unittest discover -s SupportServer || status=$? ;;
    continuous-input) bash Tests/test-controller.sh --continuous-input || status=$? ;;
    capsule) bash Tests/test-capsule.sh --benchmark || status=$? ;;
    benchmark) bash Tests/benchmark.sh || status=$? ;;
    *) bash "Tests/test-$suite.sh" || status=$? ;;
  esac
  [[ $status -eq 0 ]] || failed+=("$suite")
done
if [[ ${#failed[@]} -gt 0 ]]; then
  echo "Failed suites: ${failed[*]}" >&2
  exit 1
fi
echo "All ${#suites[@]} suites passed"
