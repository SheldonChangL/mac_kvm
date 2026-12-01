# M4-NETIF-004 Independent Review (Tier C)

Reviewer: fresh-context Opus. PR #397, reviewed at `c59648a`, re-reviewed at `998cdfe`
(`595ee8e`, `b3593c7`, `998cdfe`; the merge of M4-NETIF-007 was out of scope). Spec: the ADR, the
issue, `KVMCore` `InterfaceFallbackPolicy.swift`, and the M4-NETIF-002/003 component docs. No
Barrier or Deskflow source was opened. Security was reviewed separately.

## Verdicts

- At `c59648a`: APPROVE with nits.
- At `998cdfe`: APPROVE.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Medium | `flapping` test raced `FakeListener.start()`; 3 of 50 runs failed under load. | Fixed in `595ee8e` (`waitUntilRunning`). Reviewer: 50 of 50 pass, idle and with every core busy. |
| F2 | Low | A restore can close a fallback session that just became live. | Accepted by the host, documented as a known limitation in the component doc. |
| F3 | Low | Supervised fatal stops exited 0, automatic mode exits 69. | Fixed in `595ee8e`: every supervised fatal stop exits 69 with a fixed reason. |
| F4 | Low | Adapter and reference policy could drift from `KVMCore` with no failing test. | Fixed in `595ee8e`: `ServerPolicyDifferentialTests` via symlinks. Reviewer's KVMCore 9 s mutant fails it. |
| F5 | Info | ADR says resolution uses the interface catalog; the PR uses its own monitor. | Component doc updated in `595ee8e`. Non-live connections are now closed whenever the all-interfaces listener stops. |

Nits at `998cdfe`, fixed in `a31e168`: the kernel-poll comment and doc said the poll runs only
without a monitor handle but it always runs; the opted-in unconfirmed state showed "waiting
before fallback" with no countdown (now `unconfirmedNotListening`); and the ADR "Then" sentence
(fixed in `a31e168`).

## Host decisions

- Edits outside the Exact Files (ADR amendment, adapter, reference policy, symlinks, differential
  test): accepted.
- Tier C F2: accepted and documented.

## Checks that passed

- Strict never widens; fallback only from path evidence and a 10 s threshold; `EADDRINUSE` and
  unknown failures fatal; one listener at a time; generation guard on the merged accept stream;
  timers by token.
- CLI order of checks, all 64 cases; status lines match the ADR byte for byte.
- Kernel check: `SIOCGIFFLAGS` value correct, name length bounded, socket closed by `defer`,
  single serial queue.
- Reviewer mutants (supervisor suite): unknown failure widens, grace 0, `EADDRINUSE` not
  distinguished, restore keeps fallback connections, rebind without awaiting `stopped()`; 5 of 5
  killed.
- No IP, host name, user name or interface list in the diff.

## What the reviewer ran

At `c59648a`: 39 tests in 3 suites pass; 47 of 50 repeated runs passed (F1). At `998cdfe`:
supervisor and listener suites 50 of 50 (25 idle, 25 under full load, 37 tests each); root
`swift test --filter ServerPolicyDifferentialTests` 2 of 2; `gh pr checks 397` all pass.
