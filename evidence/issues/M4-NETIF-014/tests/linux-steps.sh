#!/bin/bash
# M4-NETIF-014 native arm64 Linux steps. Usage: linux-steps.sh red|green
set -o pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq --no-install-recommends libx11-dev libxtst-dev libxrandr-dev libxfixes-dev xvfb xauth openssl python3 >/dev/null
swift --version 2>&1 | head -1
uname -m
mkdir -p /work
tar -C /src --exclude=./.build --exclude=./.build-linux --exclude=./artifacts --exclude=./.git -cf - . | tar -C /work -xf -
cd /work
if [ "$1" = red ]; then
  # origin/main implementation with the M4-NETIF-014 tests.
  cp /red-src/Apps/Linux/MacKVMClient/*.swift Apps/Linux/MacKVMClient/
  rm Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxDefaultRoutes.swift
  swift build --build-tests --scratch-path /scratch 2>&1 | grep -E "error:" | sed 's#/work/##' | sort -u
  echo "build exit: ${PIPESTATUS[0]}"
  exit 0
fi
echo "== build"
swift build --build-tests --scratch-path /scratch 2>&1 | grep -E "warning:|error:|Build complete" | tail -5
echo "== root package tests"
swift test --skip-build --scratch-path /scratch --xunit-output /out/linux-xunit.xml 2>&1 | grep -E "^(✔|✘) Test run|Executed .* tests|✘ Test " | tail -8
echo "== M4-NETIF-014 focused"
swift test --skip-build --scratch-path /scratch --filter 'LinuxDefaultRoutes|interfacesDetails|interfacesOutput|usageMatrix|liveInterfaces' 2>&1 | grep -E "^(✔|✘) Test run|✘ Test " | tail -5
echo "== X11 tests under Xvfb"
MACKVM_X11_TESTS=1 timeout -k 30 10m xvfb-run -a -s "-screen 0 1600x900x24 +extension RANDR" swift test --skip-build --scratch-path /scratch --filter LinuxPlatformTests --xunit-output /out/linux-x11-xunit.xml 2>&1 | grep -E "^(✔|✘) Test run|✘ Test " | tail -3
echo "LinuxPlatformTests cases under Xvfb: $(grep -o '<testcase ' /out/linux-x11-xunit-swift-testing.xml | wc -l) (minimum 15)"
echo "== zenity settings tests (GNU bash)"
bash --version | head -1
python3 -m unittest discover -s Tools/LinuxClientSettings/tests -p 'test_*.py' 2>&1 | tail -3
echo "== live interfaces --details (counts only)"
bin=$(swift build --scratch-path /scratch --show-bin-path)
out=$(runuser -u nobody -- "$bin/mackvm-client" interfaces --details); echo "exit: $?"
echo "rows: $(printf '%s\n' "$out" | wc -l); route values: $(printf '%s\n' "$out" | cut -f4 | sort | uniq -c | tr -s ' \n' ' ')"
