#!/bin/bash
# M4-NETIF-014 review fix RED: LinuxDefaultRoutes.swift from 947af63 with the new lo test.
set -o pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq --no-install-recommends libx11-dev libxtst-dev libxrandr-dev libxfixes-dev >/dev/null
mkdir -p /work && tar -C /src --exclude=./.build --exclude=./.build-linux --exclude=./artifacts --exclude=./.git -cf - . | tar -C /work -xf -
cd /work
cp /red2-src/LinuxDefaultRoutes.swift Packages/LinuxPlatform/Sources/LinuxPlatform/
swift --version 2>&1 | head -1; uname -m
swift build --build-tests --scratch-path /scratch 2>&1 | grep -E "error:|Build complete" | tail -3
swift test --skip-build --scratch-path /scratch --filter LinuxDefaultRoutes 2>&1 | grep -E "^(✔|✘) Test run|✘ Test |Expectation failed" | sed 's#/work/##'
