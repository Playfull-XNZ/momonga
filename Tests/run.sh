#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for suite in bundles core fallback schemes imk-bridge local-asr scrollbars sync updates; do
  echo "==> $suite"
  bash "Tests/test-$suite.sh"
done
