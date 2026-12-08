# M1-055-FOLLOWUP-003 Evidence Summary

## Scope

Files: `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxTLSTransport.swift`,
`Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxTLSTransportTests.swift`,
`docs/platform/linux/M1-055-FOLLOWUP-001-linux-tls-transport.md`, and this directory.
Issue #393 (found by the security review of PR #392, finding I-1; pre-existing). Tier S (TLS
transport). Base `8e3c96b`; fix commit `8e2d24d`.

Unchanged: trust and pinning, the connect deadline and its phase mapping, `SO_BINDTOIFINDEX`
binding, the flow-control limits, and where the channel is stored (see "Issue #400").

## Defect

NIO's happy eyeballs runs the bootstrap's channel initializer for every address a host name
resolves to. The initializer created the inbound handler (the read gate) and wrote it to the
shared `state.inbound` each time, so the last attempt set up won, not the attempt that connected.
When a losing attempt was set up after the winner, `state.inbound` pointed at the loser's handler,
which NIO removes when it closes the loser. After backpressure paused reads, the resume went to that
dead handler (no held read, no context), the winner's held read was never re-issued, and the stream
stalled once the consumer drained the queue. An IP literal resolves to one address, so the E2E and
owner setups (IP literals) never hit it.

## Fix

- The initializer (extracted to `initialize(_:context:interfaceIndex:strict:)`, same steps in the
  same order) still adds an inbound handler to every channel but no longer records it.
- The connect success callback, which runs on the winning channel's event loop and already stores
  the channel, reads that channel's `InboundHandler` from its pipeline and stores it as
  `state.inbound` in the same locked block. Only the channel that won and became active owns it.
- Test seam `runChannelInitializerForTesting(on:)` (package access, same pattern as
  `injectChannelErrorForTesting`): runs the real initializer on another channel.

## Why a seam for the RED

A loopback peer cannot order the attempts. With `localhost` and only 127.0.0.1 listening, the IPv6
attempt is refused at once and the IPv4 attempt is set up after it, so the winner is also the last
initializer to run and the old code happened to keep the right handler (`dualStackNameLargePayload`
passes on the old code too). The bug needs a loser set up after the winner while the winner is still
connecting, which takes a round trip longer than NIO's 250 ms connection delay.

`losingAttemptKeepsWinnerReadGate` makes that ordering deterministic: it connects the transport on a
one-thread event loop group, waits until the 4 MiB payload has paused reads, then opens a real socket
on the same event loop whose initializer is the transport's own (through the seam), connects it to a
refused port so NIO closes it like a happy-eyeballs loser, and drains the stream with a 15 s bound.

## Acceptance mapping

| Acceptance (issue #393) | Evidence |
| --- | --- |
| RED: a host name with two addresses and a payload that pauses and resumes shows the stall or the wrong handler kept | `red` and `red-repeat-5`: the late-loser test received 376832 to 507904 of 4194304 bytes and failed in 6 of 6 runs. The literal `localhost` setup passes on the old code; see "Why a seam". |
| GREEN: only the winning, active channel owns `state.inbound`; losing channels never overwrite it | Fix above; `green`; `repeat-25`. |
| The #373 backpressure tests and the M4-NETIF-006 bind tests stay green | `linux-focused-transport` (43 tests in 3 suites), `repeat-25` (includes `slowConsumerLargePayload`, `stalledConsumerIsBounded`, `dualStackEverySocketBound`), `verify-linux`. |

## RED

`red` in `commands.json` (exit 1, expected): the seam and both tests with the old ownership (the
initializer writes `state.inbound`). `M1-055-FOLLOWUP-003: a happy-eyeballs attempt that loses
later cannot take over the read gate` failed with `(received.count → 425984) == (size → 4194304)`,
`intact` false, and the follow-up `send` failed because the bounded read had cancelled the consumer.
The dual-stack test passed. `red-repeat-5`: the same failure in 5 of 5 runs.

## GREEN

Linux `swift:6.2.3-jammy`, native linux/arm64 container (`tests/`):

- `green`: `✔ Test run with 2 tests in 1 suite passed`.
- `linux-focused-transport` (filter `LinuxTLSTransport`): `✔ Test run with 43 tests in 3 suites passed`.
- `repeat-25` (the two new tests, `slowConsumerLargePayload`, `stalledConsumerIsBounded`,
  `dualStackEverySocketBound`): `25 ✔ Test run with 5 tests in 2 suites passed`.
- `verify-linux` (`make verify-linux ISSUE=M1-055-FOLLOWUP-003` with a DOCKER wrapper that drops
  `--platform linux/amd64` and uses an arm64 scratch volume, as in M4-NETIF-004): exit 0; root 702
  tests in 70 suites, KVMContracts 118, BarrierCompatibility 374, X11 under Xvfb 250 tests passed;
  `verify-linux OK`.

macOS: `make verify` exit 0, 26 of 26 gates passed (`tests/make-verify.log`).

## Mutation check

`mutant` (the connect callback does not record the winner's handler, so `state.inbound` stays nil):
killed; `M1-055-FOLLOWUP-002: a slow consumer receives a 1 MiB payload in order, unended` failed
with `(received.count → 425984) == (size → 1048576)`.

## Issue #400 (matching-pin flake)

Not fixed here. The channel is stored in the same locked block of the connect callback as before;
the only addition there is `state.inbound`, read from the pipeline just before the lock. The order in
which the channel becomes visible relative to `.connected` and `send` is unchanged.

## Not verified

- No run against a real multi-address host with network latency (the case where happy eyeballs
  really sets up a loser after the winner); covered by the deterministic seam test only.
- verify-linux ran on linux/arm64, not the Makefile's linux/amd64 (CI runs amd64).
- No E2E or owner hardware run; the E2E and owner setups use IP literals, which never had the bug.
- A losing attempt that itself connects (both addresses listening) was not run. The security review
  reads NIO 2.104.0's happy-eyeballs source as closing such a loser without delivering its close or
  error events to the winner's session; this is derived from source, not tested. Unchanged and out
  of scope.
- No independent or security review was run by the implementing agent.
