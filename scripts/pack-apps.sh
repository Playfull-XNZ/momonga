#!/usr/bin/env bash
set -euo pipefail
INPUT="$1"
# v1.2.0 attempts to re-sign the input method from any ZIP release asset.
# USTAR keeps modes and excludes extended records with local metadata.
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$2" --format=ustar \
  --uid 0 --gid 0 --numeric-owner --no-acls --no-fflags --no-xattrs --no-mac-metadata \
  --exclude '.DS_Store' --exclude '._*' -C "$INPUT" 小飞鼠.app Momonga.app
