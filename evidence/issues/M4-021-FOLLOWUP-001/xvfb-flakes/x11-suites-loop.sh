#!/bin/bash
# M4-021-FOLLOWUP-001 (#396): loops only the three suites that call Xlib against a real X server
# (clipboard, injector, screen backend), under Xvfb, to isolate the heap-corruption crash.
# usage: x11-suites-loop.sh <runs> <label>
set -u
runs=${1:?runs}
label=${2:?label}
filter='LinuxX11ClipboardX11Tests|LinuxX11InjectorXvfbTests|LinuxScreenBackendX11Tests'
log_dir=/tmp/x11-suites-$label
rm -rf "$log_dir" && mkdir -p "$log_dir"
cd /work
passed=0 failed=0 hung=0
for run in $(seq 1 "$runs"); do
  log=$log_dir/run-$run.log
  MACKVM_X11_TESTS=1 timeout -k 10 180 xvfb-run -a -s "-screen 0 1600x900x24 +extension RANDR" \
    swift test --skip-build --scratch-path /scratch --filter "$filter" >"$log" 2>&1
  status=$?
  if [ "$status" -eq 0 ]; then passed=$((passed + 1))
  elif [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then hung=$((hung + 1)); echo "run $run: HUNG"
  else
    failed=$((failed + 1))
    echo "run $run: FAIL ($status): $(grep -m1 'Program crashed' "$log") $(grep -E '^✘ Test "' "$log" | sed -E 's/^✘ Test "([^"]*)".*/\1/' | sort -u | paste -sd'|' -)"
  fi
  pkill -9 -x Xvfb 2>/dev/null
  rm -f /tmp/.X*-lock /tmp/.X11-unix/X* 2>/dev/null
done
echo "TOTAL $label: $passed pass, $failed fail, $hung hang, of $runs runs"
