#!/usr/bin/env bash
set -eu
entry=backend.py
for arg in "$@"; do
  if [[ "$arg" == "--with-infra" ]]; then
    entry=launcher.py
    break
  fi
done
exec python3 -E -s "$(dirname "$0")/$entry" "$@"
