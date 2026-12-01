# M4-NETIF-003 Independent Review

- Reviewer: fresh-context agent, Tier B
- Date: 2026-12-01
- Target: PR #394 at `8d35b7f`, re-reviewed at `ff6c665`
- Verdict: APPROVE (first review: approve after F1)

## Review

Initial review: schema matches the ADR (name, kind, state only); listing and lookup both use the
injected name rule; the app passes `InterfaceName.isValid`; `getifaddrs` parsing frees correctly;
4 mutations were all killed. Re-review at `ff6c665` checked every fix, including the race analysis
of the first-update wait (single lock-guarded once; neither `stop` nor `resume` runs under the lock)
and both link-local classifiers (prefix bytes only).

## What the reviewer ran

- Detached worktree at `8d35b7f`: catalog filter 19 tests passed; 4 mutations (drop listing name
  filter, add an `index` field, drop the lookup name check, `up` without `IFF_RUNNING`), each killed
  and reverted.
- A scratch comparison of the fixture regex with a copy of `InterfaceName.isValid` on 11 edge inputs: 11 agreed.
- A scratch run of 5 `NWPathMonitor` instances: first update within 4 ms; 0 of 5 alive after cancel.
- Worktree at `ff6c665`: catalog filter 32 tests passed. CI at `ff6c665`: `build-test-manifest`,
  `verify-linux`, `dist-linux-x86_64` all passed.
- Not rerun by the reviewer: MacPlatform 362, root 389, `make verify`.

## Findings and disposition

| Finding | Severity | Summary | Disposition |
| --- | --- | --- | --- |
| F1 | Medium | The failure line went to stdout with a timestamp, not stderr as documented | Fixed (`9501891`): `MacNetworkInterfaceCatalogOutput.run` writes only the fixed line to stderr; two tests |
| F2 | Low | No test ties the app to `InterfaceName.isValid`; the fixture rule could drift | Doc note only (host decision): the Wiring section of the component doc states the one-line wiring and that review checks it |
| F3 | Low | Link-local-only IPv6 reported `up` | Fixed with O1: link-local families no longer count as an address |
| F4 | Low | No timeout or cancellation on the path-monitor wait | Fixed: 2 s deadline plus task-cancellation handler; tests for timeout, cancel during, cancel before, late update |
| F5 | Info | The `.other` monitor reports the Wi-Fi interface; "one per type" overstated | Fixed (doc): monitors overlap, kind comes from `NWInterface.type`; wired lookup unverified, see O3 |
| F6 | Info | Evidence recorded on the code commit, not the head | No action: the head added only evidence files |
| O1 | Owner | Should `up` mean any address or a non link-local address | Decided: link-local-only (`fe80::/10`, `169.254.0.0/16`) is `noAddress`; implemented in `9501891` and `42a070d` with boundary tests |
| O2 | Owner | `unknown` kind and the launcher | Decided: the launcher never persists `unknown` and gives no kind warning if either side is `unknown` (doc; binds M4-NETIF-008) |
| O3 | Owner | Wired Ethernet unverified | Deferred to #382, to be verified with a real adapter |
| N1 | Low | Header comment still said the probe never reads an address | Fixed in the closing commit: the comment now says it reads only the prefix to classify link-local and never stores or outputs an address. Comment-only change |
| N2 | Info | Cancel after install but before `start` still calls `monitor.start` on a cancelled monitor | No action (host decision): cancel is terminal and later deliveries are ignored |
