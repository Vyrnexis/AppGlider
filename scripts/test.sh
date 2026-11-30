#!/usr/bin/env bash
# Runs every tests/t*.nim, or only the ones named on the command line
# (bash scripts/test.sh tests/tversions.nim). Extra -d: flags pass through.
set -euo pipefail
cd "$(dirname "$0")/.."
flags=()
files=()
for arg in "$@"; do
  case "$arg" in
    -*) flags+=("$arg") ;;
    *) files+=("$arg") ;;
  esac
done
if [ ${#files[@]} -eq 0 ]; then
  mapfile -t files < <(ls tests/t*.nim)
fi
failed=0
for f in "${files[@]}"; do
  echo "== $f"
  if ! nim r --hints:off -d:appgliderTesting --nimcache:build/nimcache/"$(basename "$f" .nim)" \
      --outdir:build/tests "${flags[@]}" "$f"; then
    failed=1
  fi
done
exit $failed
