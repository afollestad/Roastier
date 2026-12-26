#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"

"$repo_root/scripts/build.sh"

if pgrep -x "$app_name" >/dev/null; then
  for pid in $(pgrep -x "$app_name"); do
    executable=$(ps -o comm= -p "$pid") || continue
    case "$executable" in
      "$repo_root"/*) ;;
      *) echo "Stopping ${executable%/Contents/MacOS/*}, which ends any Stay awake session; reopen it when you're done." ;;
    esac
  done
  pkill -x "$app_name"
  attempt=0
  while pgrep -x "$app_name" >/dev/null && [ "$attempt" -lt 50 ]; do
    sleep 0.1
    attempt=$((attempt + 1))
  done
  if pgrep -x "$app_name" >/dev/null; then
    pkill -9 -x "$app_name"
  fi
fi

open "$(app_path debug)"
