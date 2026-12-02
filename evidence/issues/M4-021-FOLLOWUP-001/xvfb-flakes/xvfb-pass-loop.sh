#!/bin/bash
# M4-021-FOLLOWUP-001 (#396): loops the `make verify-linux` X11 pass (LinuxPlatformTests under
# Xvfb with MACKVM_X11_TESTS=1), natively on arm64 inside swift:6.2.3-jammy, after the tests are
# built into /scratch from the tree in /work. Each run is bounded by RUN_LIMIT seconds, so a
# hang counts as one failed run instead of stalling the loop.
#
# usage: xvfb-pass-loop.sh <runs> <label>     (prints one line per run, then a total)
# X11=0 runs the same filter the way the root pass does: no Xvfb, MACKVM_X11_TESTS unset.
set -u
runs=${1:?runs}
label=${2:?label}
RUN_LIMIT=${RUN_LIMIT:-240}
log_dir=/tmp/xvfb-loop-$label
rm -rf "$log_dir" && mkdir -p "$log_dir"
cd /work
passed=0
failed=0
hung=0
for run in $(seq 1 "$runs"); do
  log=$log_dir/run-$run.log
  if [ "${X11:-1}" = 0 ]; then
    timeout -k 10 "$RUN_LIMIT" \
      swift test --skip-build --scratch-path /scratch --filter LinuxPlatformTests >"$log" 2>&1
  else
    MACKVM_X11_TESTS=1 timeout -k 10 "$RUN_LIMIT" \
      xvfb-run -a -s "-screen 0 1600x900x24 +extension RANDR" \
      swift test --skip-build --scratch-path /scratch --filter LinuxPlatformTests >"$log" 2>&1
  fi
  status=$?
  if [ "$status" -eq 0 ]; then
    passed=$((passed + 1))
    echo "run $run: pass"
  elif [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    hung=$((hung + 1))
    # The tests that started and never finished.
    unfinished=$(python3 - "$log" <<'PY'
import re, sys
started, ended = [], set()
for line in open(sys.argv[1], errors="replace"):
    m = re.search(r'Test "(.*)" started\.', line)
    if m: started.append(m.group(1))
    m = re.search(r'Test "(.*)" (passed|failed|skipped)', line)
    if m: ended.add(m.group(1))
print(" | ".join(t for t in started if t not in ended))
PY
)
    echo "run $run: HUNG after ${RUN_LIMIT}s; unfinished: $unfinished"
  else
    failed=$((failed + 1))
    names=$(grep -E '^✘ Test "' "$log" | sed -E 's/^✘ Test "([^"]*)".*/\1/' | sort -u | paste -sd'|' -)
    grep -q "Program crashed" "$log" && names="crash: $(grep -m1 'Program crashed' "$log") $names"
    echo "run $run: FAIL ($status): $names"
  fi
  # Leftover X servers from a killed run would skew the next one.
  pkill -9 -x Xvfb 2>/dev/null
  rm -f /tmp/.X*-lock /tmp/.X11-unix/X* 2>/dev/null
done
echo "TOTAL $label: $passed pass, $failed fail, $hung hang, of $runs runs"
