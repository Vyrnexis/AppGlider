#!/usr/bin/env bash
# Runs every tests/t*.nim, or only the ones named on the command line
# (bash scripts/test.sh tests/tversions.nim). Files are compiled and run in
# parallel, one job per CPU; -j N changes that. Other options such as -d: flags
# pass through to the compiler. Each test binary gets an empty HOME and XDG
# folders of its own. Output goes to build/test-logs/<name>.log. A test binary
# that runs longer than TEST_TIMEOUT seconds (default 300) is stopped and fails.
set -euo pipefail
cd "$(dirname "$0")/.."

usage_error() {
  echo "test.sh: $1" >&2
  exit 2
}

jobs=$(nproc)
flags=()
files=()
while [ $# -gt 0 ]; do
  case "$1" in
    -j)
      [ $# -ge 2 ] || usage_error "-j needs a number"
      jobs=$2
      shift
      ;;
    -j*) jobs=${1#-j} ;;
    -*) flags+=("$1") ;;
    *) files+=("$1") ;;
  esac
  shift
done
[[ $jobs =~ ^[1-9][0-9]*$ ]] || usage_error "-j needs a number above zero, not '$jobs'"
if [ ${#files[@]} -eq 0 ]; then
  # Largest first, so the slowest compiles do not start last.
  mapfile -t files < <(ls -S tests/t*.nim)
fi

logs=build/test-logs
mkdir -p "$logs"
run_root=$(mktemp -d -t appglider-run.XXXXXX)
cleanup() {
  chmod -R u+rwX "$run_root" 2>/dev/null || true
  rm -rf "$run_root"
}
trap cleanup EXIT
# Stop the running jobs before the folder they use is removed.
stop_jobs() {
  trap - INT TERM
  pkill -TERM -P $$ 2>/dev/null || true
  wait 2>/dev/null || true
  exit "$1"
}
trap 'stop_jobs 130' INT
trap 'stop_jobs 143' TERM

# Milliseconds since the epoch, without GNU date's %N.
now_ms() {
  local t=${EPOCHREALTIME:-}
  if [ -n "$t" ]; then
    t=${t/,/.}
    echo $(( ${t%.*} * 1000 + 10#${t#*.} / 1000 ))
  else
    echo $(( $(date +%s) * 1000 ))
  fi
}

# Compiles one file with the caller's environment (the compiler finds its
# packages under HOME), then runs the binary in a clean one. Each binary has a
# folder to itself: tprocesses expects nothing else to be running from it.
run_one() {
  local file=$1
  shift
  local name bin log started status=0 built=1 ok failed skipped verdict note=""
  name=$(basename "$file" .nim)
  bin=build/test-bin/$name
  log=$logs/$name.log
  started=$(now_ms)

  if nim c --hints:off -d:appgliderTesting --nimcache:"build/nimcache/$name" \
      --outdir:"$bin" "$@" "$file" >"$log" 2>&1 </dev/null; then
    local home=$run_root/$name/home runtime=$run_root/$name/runtime variable
    local unset_args=(-u GITHUB_TOKEN)
    for variable in $(compgen -e); do
      case $variable in
        APPGLIDER_* | LC_*) unset_args+=(-u "$variable") ;;
      esac
    done
    mkdir -p "$home/data" "$home/config" "$home/cache"
    mkdir -m 700 "$runtime"
    # The subshell puts the shell's own "Segmentation fault" notice in the log.
    (
      env "${unset_args[@]}" HOME="$home" XDG_DATA_HOME="$home/data" \
        XDG_CONFIG_HOME="$home/config" XDG_CACHE_HOME="$home/cache" \
        XDG_RUNTIME_DIR="$runtime" LANG=C.UTF-8 \
        timeout --kill-after=5 "${TEST_TIMEOUT:-300}" "$bin/$name"
      exit $?
    ) >>"$log" 2>&1 </dev/null || status=$?
  else
    built=0
  fi

  ok=$(grep -ac '^ *\[OK\]' "$log" || true)
  failed=$(grep -ac '^ *\[FAILED\]' "$log" || true)
  skipped=$(grep -ac '^ *\[SKIPPED\]' "$log" || true)
  if [ "$built" -eq 0 ]; then
    verdict=FAIL note="  build failed"
  elif [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    verdict=FAIL note="  timed out after ${TEST_TIMEOUT:-300}s"
  elif [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
    verdict=FAIL note="  crashed (exit $status)"
  elif [ "$status" -ne 0 ] || [ "$failed" -ne 0 ]; then
    verdict=FAIL
  else
    verdict=ok
  fi
  echo "$verdict $ok $failed $skipped" >"$run_root/$name.result"

  local tenths=$((($(now_ms) - started) / 100))
  printf '%-4s %-18s OK %4d  FAILED %3d  %4d.%ds%s\n' "$verdict" "$name" "$ok" "$failed" \
    $((tenths / 10)) $((tenths % 10)) "$note"
}
export -f run_one now_ms
export logs run_root

SECONDS=0
printf '%s\0' "${files[@]}" |
  xargs -0 -P "$jobs" -I'{}' bash -c 'run_one "$@"' run_one '{}' ${flags[@]+"${flags[@]}"} ||
  true

total_ok=0
total_failed=0
total_skipped=0
broken=()
for file in "${files[@]}"; do
  name=$(basename "$file" .nim)
  if ! read -r verdict ok failed skipped 2>/dev/null <"$run_root/$name.result"; then
    verdict=FAIL ok=0 failed=0 skipped=0  # the job itself never finished
  fi
  total_ok=$((total_ok + ok))
  total_failed=$((total_failed + failed))
  total_skipped=$((total_skipped + skipped))
  [ "$verdict" = ok ] || broken+=("$name")
done

for name in ${broken[@]+"${broken[@]}"}; do
  echo
  echo "== $name ($logs/$name.log)"
  cat "$logs/$name.log" 2>/dev/null || echo "(no output)"
done

echo
echo "${#files[@]} files, $total_ok OK, $total_failed FAILED, $total_skipped SKIPPED in ${SECONDS}s"
if [ ${#broken[@]} -ne 0 ]; then
  echo "Failed files: ${broken[*]}"
  exit 1
fi
