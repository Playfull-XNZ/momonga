#!/usr/bin/env bash
set -euo pipefail
INPUT="$1"
# The signed companion contains the input method used for both installation and updates.
# USTAR keeps modes and excludes extended records with local metadata.
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$2" --format=ustar \
  --uid 0 --gid 0 --numeric-owner --no-acls --no-fflags --no-xattrs --no-mac-metadata \
  --exclude '.DS_Store' --exclude '._*' -C "$INPUT" 小飞鼠.app
