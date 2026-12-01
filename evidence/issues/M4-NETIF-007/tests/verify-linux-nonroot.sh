#!/bin/bash
# M4-NETIF-007: the new and changed suites as a non-root user (uid 1500), and the resolver suite
# under the unit's address-family filter. Runs the test binary that verify-linux-native.sh built
# (SwiftPM's /tmp lock belongs to root, so `swift test` is not used here).
set -o pipefail
OUT=/work/evidence/issues/M4-NETIF-007/tests
BIN=/scratch/debug/MacKVMPackageTests.xctest
FILTER='LinuxInterfaceResolverTests|LinuxClientStatusFileTests|LinuxClientInterfaceFallbackTests|LinuxClientTLSInterfaceFallbackTests|LinuxClientStatusCommandTests|LinuxClientInterfaceSettingsTests|LinuxClientInterfaceCommandLineTests|LinuxClientPlatformTests|LinuxTLSTransportInterfaceBindingTests'
chmod -R a+rwX /scratch /vwork
echo "== new suites as non-root: $(su tester -c id)"
su tester -c "cd /vwork && HOME=/home/tester $BIN --testing-library swift-testing --filter '$FILTER' --xunit-output /tmp/nonroot.xml" 2>&1 | grep -E "^(✔|✘) Test run|^✘" | tail -8
cp /tmp/nonroot.xml $OUT/linux-nonroot-xunit-swift-testing.xml
echo "== resolver suite under the unit's address-family filter (non-root)"
su tester -c "cd /vwork && HOME=/home/tester /usr/local/bin/restrict-address-families $BIN --testing-library swift-testing --filter LinuxInterfaceResolverTests" 2>&1 | grep -E "filter installed|getifaddrs|loopback:|non-loopback|^(✔|✘) Test run|^✘" | tail -8
echo "verify-linux-nonroot done"
