#!/bin/bash
# M4-NETIF-007: the `make verify-linux` script steps, run natively on arm64 inside
# swift:6.2.3-jammy (the Makefile forces --platform linux/amd64), as root.
set -o pipefail
ISSUE=M4-NETIF-007
OUT=/work/evidence/issues/M4-NETIF-007/tests
swift --version 2>&1 | head -1
uname -srm
rm -rf /vwork && mkdir -p /vwork /artifacts/ci/linux
tar -C /work --exclude=./.build --exclude=./.build-linux --exclude=./artifacts --exclude=./.git -cf - . | tar -C /vwork -xf -
cd /vwork
echo "== build"
swift build --build-tests --scratch-path /scratch 2>&1 | grep -E "warning:|error:|Compiling|Build complete" | grep -v Compiling | tail -5 || exit 1
echo "== root package tests (root)"
swift test --skip-build --scratch-path /scratch --xunit-output /artifacts/ci/linux/$ISSUE-xunit.xml 2>&1 | grep -E "^(✔|✘) Test run|Executed .* tests" | tail -3
echo "== KVMContracts package tests"
swift test --package-path /vwork/Packages/KVMContracts --scratch-path /scratch/contracts 2>&1 | grep -E "Test run with|Executed .* tests" | tail -2
echo "== BarrierCompatibility package tests"
swift test --package-path /vwork/Packages/BarrierCompatibility --scratch-path /scratch/barrier 2>&1 | grep -E "Test run with|Executed .* tests" | tail -2
echo "== X11 tests under Xvfb"
MACKVM_X11_TESTS=1 xvfb-run -a -s "-screen 0 1600x900x24 +extension RANDR" swift test --skip-build --scratch-path /scratch --filter LinuxPlatformTests --xunit-output /artifacts/ci/linux/$ISSUE-x11-xunit.xml 2>&1 | grep -E "^(✔|✘) Test run" | tail -2
echo "LinuxPlatformTests cases under Xvfb: $(grep -o '<testcase ' /artifacts/ci/linux/$ISSUE-x11-xunit-swift-testing.xml | wc -l) (minimum 15)"
cp /artifacts/ci/linux/$ISSUE-xunit-swift-testing.xml $OUT/linux-root-xunit-swift-testing.xml
cp /artifacts/ci/linux/$ISSUE-x11-xunit-swift-testing.xml $OUT/linux-x11-xunit-swift-testing.xml
echo "verify-linux-native done (non-root and filtered runs: verify-linux-nonroot.sh)"
