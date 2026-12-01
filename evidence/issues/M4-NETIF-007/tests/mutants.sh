#!/bin/bash
# Mutation check for M4-NETIF-007 (run inside the dev container; not committed).
set -u
rm -rf /mut && mkdir -p /mut
tar -C /work --exclude=./.build --exclude=./.build-linux --exclude=./artifacts --exclude=./.git -cf - . | tar -C /mut -xf -
cd /mut
F=Apps/Linux/MacKVMClient/ClientRuntime.swift
cp $F /tmp/orig.swift
run() {
  name="$1"; shift
  cp /tmp/orig.swift $F
  perl -0pi -e "$1" $F
  if cmp -s /tmp/orig.swift $F; then echo "MUTANT $name: NOT APPLIED"; return; fi
  if ! swift build --build-tests --scratch-path /scratch-mut >/tmp/build.txt 2>&1; then
    echo "MUTANT $name: BUILD FAILED"; grep error: /tmp/build.txt | head -3; return
  fi
  out=$(swift test --skip-build --scratch-path /scratch-mut --filter "M4-NETIF-007|LinuxClientInterfaceFallbackTests|LinuxClientTLSInterfaceFallbackTests|LinuxClientStatusCommandTests" 2>&1)
  echo "MUTANT $name: $(echo "$out" | grep -E '^✘ Test run|^✔ Test run')"
  echo "$out" | grep -E '^✘ Test "' | grep -E 'failed after' | sed 's/ with [0-9]* issues*\.//' | sort -u | head -12
}
run ignore-preference 's/let plan = lock\.withLock \{ \(\) -> ClientInterfacePlan\? in\n      guard !Task\.isCancelled else \{ return nil \}\n      return interfacePolicy\.nextAttempt\(chosenInterfaceAvailable: index != nil\)\n    \}/let plan = lock.withLock { () -> ClientInterfacePlan? in\n      guard !Task.isCancelled else { return nil }\n      var automatic = ClientInterfacePolicy(preference: .automatic)\n      return automatic.nextAttempt(chosenInterfaceAvailable: index != nil)\n    }/'
run no-generation-reset 's/if !refusing \{ interfacePolicy\.beginGeneration\(\) \}/if !refusing {}/'
run no-session-end-report 's/if session\.claimed \{ reportInterface \{ \$0\.sessionEnded\(token: token\) \} \}\n  \}/  }/'
run count-every-failure 's/if !session\.claimed \{ reportInterface \{ \$0\.attemptFailed\(error\.code, token: token\) \} \}/if !session.claimed { reportInterface { \$0.attemptFailed(.timeout(.connect), token: token) } }/'
run strict-wait-connects 's/if route\.waitWithoutConnecting \{/if false {/'
run eperm-silent 's/status = \.interfaceBindingNotPermitted/status = .interfaceChosen/'
cp /tmp/orig.swift $F
