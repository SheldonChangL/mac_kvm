#!/bin/bash
# M4-021-FOLLOWUP-002 (#405): runs only the XGE regression test (XlibDisplayLifecycleX11Tests)
# <runs> times from the tree <work> built into <scratch>, under Xvfb.
# usage: lifecycle-test-loop.sh <runs> <work> <scratch>
set -u
runs=${1:?runs}; work=${2:?work}; scratch=${3:?scratch}
cd "$work"
passed=0; failed=0
for run in $(seq 1 "$runs"); do
  log=/tmp/lifecycle-$(basename "$work")-$run.log
  MACKVM_X11_TESTS=1 timeout -k 10 180 xvfb-run -a -s "-screen 0 1600x900x24 +extension RANDR" \
    swift test --skip-build --scratch-path "$scratch" --filter XlibDisplayLifecycleX11Tests >"$log" 2>&1
  status=$?
  if [ "$status" -eq 0 ] && grep -q "Test run with 1 test" "$log"; then
    passed=$((passed + 1)); echo "run $run: pass ($(grep -o 'passed after [0-9.]* seconds' "$log" | tail -1))"
  else
    failed=$((failed + 1))
    echo "run $run: FAIL ($status): $(grep -m1 'Program crashed' "$log") $(grep -m1 -E 'free\(\)|malloc\(\)|double free|corrupted' "$log")"
  fi
  pkill -9 -x Xvfb 2>/dev/null
  rm -f /tmp/.X*-lock /tmp/.X11-unix/X* 2>/dev/null
done
echo "TOTAL $work: $passed pass, $failed fail, of $runs runs"
