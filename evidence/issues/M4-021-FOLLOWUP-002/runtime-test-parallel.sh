#!/bin/bash
# M4-021-FOLLOWUP-002 (#405): <rounds> rounds of <width> concurrent runs of the root-package
# test "RED: preferred eth0 with a loopback TLS server: 3 failures, fallback, connected", so
# the runs load the CPU the way a busy host does. The tree's within() polls with no pause (a
# probe edit that is not committed).
# usage: runtime-test-parallel.sh <rounds> <width> <label>
set -u
rounds=${1:?rounds}; width=${2:?width}; label=${3:?label}
cd /work
passed=0; failed=0
for round in $(seq 1 "$rounds"); do
  for slot in $(seq 1 "$width"); do
    ( timeout -k 10 120 swift test --skip-build --scratch-path /scratch \
        --filter LinuxClientTLSInterfaceFallbackTests >/tmp/rt-$label-$round-$slot.log 2>&1
      echo $? >/tmp/rt-$label-$round-$slot.status ) &
  done
  wait
  for slot in $(seq 1 "$width"); do
    log=/tmp/rt-$label-$round-$slot.log
    if [ "$(cat /tmp/rt-$label-$round-$slot.status)" = 0 ] && grep -q "Test run with 1 test" "$log"; then
      passed=$((passed + 1))
    else
      failed=$((failed + 1))
      echo "round $round slot $slot: FAIL: $(grep -m1 -E 'Expectation failed|Program crashed|time limit' "$log" | sed -E 's#/work/##' | cut -c1-220)"
    fi
  done
done
echo "TOTAL $label: $passed pass, $failed fail, of $((rounds * width)) runs"
