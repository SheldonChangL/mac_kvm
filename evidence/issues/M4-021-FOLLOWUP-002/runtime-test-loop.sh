#!/bin/bash
# M4-021-FOLLOWUP-002 (#405): runs the root-package test "RED: preferred eth0 with a loopback TLS
# server: 3 failures, fallback, connected" <runs> times. The tree's within() polls with no pause
# (a probe edit that is not committed), so the test's status-file reads overlap the client's
# writes as they do under host load.
# usage: runtime-test-loop.sh <runs> <label>
set -u
runs=${1:?runs}; label=${2:?label}
cd /work
passed=0; failed=0
for run in $(seq 1 "$runs"); do
  log=/tmp/runtime-$label-$run.log
  timeout -k 10 120 swift test --skip-build --scratch-path /scratch \
    --filter LinuxClientTLSInterfaceFallbackTests >"$log" 2>&1
  status=$?
  if [ "$status" -eq 0 ] && grep -q "Test run with 1 test" "$log"; then
    passed=$((passed + 1)); echo "run $run: pass"
  else
    failed=$((failed + 1))
    echo "run $run: FAIL ($status): $(grep -m1 -E 'Expectation failed|Program crashed|timeLimit|time limit' "$log" | sed -E 's#/work/##' | cut -c1-200)"
  fi
done
echo "TOTAL $label: $passed pass, $failed fail, of $runs runs"
