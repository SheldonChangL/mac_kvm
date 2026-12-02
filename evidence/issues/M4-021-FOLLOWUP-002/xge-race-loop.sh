#!/bin/bash
# M4-021-FOLLOWUP-002 (#405): runs the C probe xge_race <runs> times against DISPLAY and prints
# one line per run with the exit status and the first glibc/kernel message.
# usage: xge-race-loop.sh <runs> <threads> <iterations>   (LOCKED=1 to serialize)
set -u
runs=${1:?runs}; threads=${2:?threads}; iterations=${3:?iterations}
crashed=0
for run in $(seq 1 "$runs"); do
  out=$(timeout -k 5 120 /xge_race "$threads" "$iterations" 2>&1)
  status=$?
  if [ "$status" -eq 0 ]; then echo "run $run: ok"; else
    crashed=$((crashed + 1))
    msg=$(printf '%s\n' "$out" | grep -v '^done' | head -1)
    case $status in 134) sig="SIGABRT";; 139) sig="SIGSEGV";; *) sig="exit $status";; esac
    echo "run $run: CRASH ($sig) $msg"
  fi
done
echo "TOTAL locked=${LOCKED:-0} threads=$threads iterations=$iterations: $crashed crashed of $runs runs"
