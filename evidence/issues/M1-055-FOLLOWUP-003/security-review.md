# Security review (Tier S, fresh context): issue #393, M1-055-FOLLOWUP-003

Branch `codex/m1-055-followup-003-happy-eyeballs-inbound` (fix `8e2d24d`, evidence `e6783c2`) vs `origin/main` (`8e3c96b`). Read-only review; nothing edited, committed or pushed.

**Verdict: accept with conditions**

No finding blocks the merge. The conditions are C-1 (correct one evidence statement) and C-2 (record the new ordering dependency on issue #400). F-1 and F-3 are recommended, not required.

## Findings

| ID | Severity | File:line | Defect | Concrete scenario | Fix |
| --- | --- | --- | --- | --- | --- |
| F-1 | Low, speculative (not reachable on NIO 2.104.0) | `Packages/LinuxPlatform/Sources/LinuxPlatform/LinuxTLSTransport.swift:421` | The pipeline lookup uses `try?`. If it ever returns nil, the channel is still stored and the session reports connected with `state.inbound == nil`. | A future change to the pipeline or the handler type makes the lookup fail. The connection works until the queue first reaches 256 KiB, then `resumption` returns nil forever and the stream stalls silently. This is the same symptom as #393. It fails on liveness only, not on trust. | Treat nil as a failed connect: close the channel and call `failConnect`, or at least add an `assertionFailure`. |
| F-2 | Info, new coupling (condition C-2) | `LinuxTLSTransport.swift:421-427` | `state.inbound` used to be valid before any channel event. It is now valid only after the connect callback runs, the same ordering assumption #400 questions. | Safe today. On NIO 2.104.0 the callback runs inline when the connect promise is fulfilled, before `channelActive` (or in the same tick on the synchronous-connect path). `received` drops data until `.connected`, which needs later ticks. A #400 fix that moves or delays channel storage without moving `inbound` would bring back a stall. | Note on #400 that `channel` and `inbound` must stay stored together, before `.connected`. |
| F-3 | Low, test gap | `Packages/LinuxPlatform/Tests/LinuxPlatformTests/LinuxTLSTransportTests.swift:608-651` | The seam test runs the losing initializer after the winner connected. Production NIO cannot produce that order: happy eyeballs creates no channel once it has a winner. The production order is winner initializer, loser initializer, winner connects. | A "first initializer wins" implementation with no callback write would pass every test, yet break when the second attempt wins. This is a hypothetical mutant, not the current code. | Optional: add a case that runs the seam on a throwaway channel before `connect()`, then pause and drain. |
| F-4 | Info, pre-existing, latent | `LinuxTLSTransport.swift:639-681` and `:475` | The verification latch and all handler events are per transport, not per channel. A second channel that handshakes during `.connecting` would get the latched `.accepted` without its certificate being evaluated. | Not reachable in production on NIO 2.104.0: only the winner ever becomes active (see notes). The new `package` seam makes it reachable from in-package code that calls it during `.connecting`. No production code calls it. | Follow-up, out of scope for #393: have the transport ignore events and verify callbacks from any handler that is not the owning one. |
| F-5 | Low, test only | `LinuxTLSTransportTests.swift:620-622`, `:649` | The "refused" port is taken from a server that was just stopped, so another process could rebind it. `loopGroup` is not shut down if an earlier `try` throws. | A parallel suite binds the freed port. The loser then connects, its handshake fails in phase `.connected`, the transport terminates with `.reset`, and the test flakes. | Hold the port bound without listening, or accept the risk. Shut the group down in a `defer`. |

Condition C-1 (evidence): `evidence/issues/M1-055-FOLLOWUP-003/summary.md`, "Not verified", last bullet, says a losing attempt that itself connects still delivers close and error events to the transport. The NIO 2.104.0 source contradicts this (see notes). Correct or soften the statement.

## Answers to the review questions

1. **Root cause and ownership.** The root cause is right. On the old code the last initializer to run owned `state.inbound`, so when the first attempt won after a second was created, resume went to a removed handler (no context, no held read). With the fix only the connect callback writes `state.inbound`, under the same lock as `state.channel`, and `terminate` clears it. I found no window where reads pause before it is set: the callback runs in the tick the TCP connect completes, and `received` ignores data until the handshake finishes on later ticks. The channel-storage order #400 is about is unchanged; see F-2.
2. **Trust.** No regression. `resolveConnect(.ready)` still requires `.accepted`, `received` still requires `.connected`, and `send` still requires `.connected` plus a stored channel. The initializer extraction keeps the same steps in the same order (bind, TLS handler, inbound handler). A loser does not deliver events into the winner's session: this is tested for the refused case and derived from the NIO source for the late-connect case.
3. **Pipeline lookup and seam.** The lookup is on the correct event loop: `ClientBootstrap(group: eventLoop)` puts every channel and the happy-eyeballs promise on that one loop, and the `map` and `whenComplete` chain runs inline. The handler cannot have been removed at that point. Failure handling is the weak spot (F-1). The seam is `package` access, has no callers in `Sources` or `Packages/*/Sources`, and is inert unless called (F-4).
4. **RED and mutants.** The RED is a genuine reproduction of the mechanism (a non-winner handler ends up in `state.inbound`), reached through an ordering production cannot produce (F-3). Both mutants are killed in my own runs; see below.
5. **Resource safety.** Losers are closed by NIO. A channel that arrives after termination is still closed (`owned == false`). The old code kept the loser's handler alive through `state.inbound`; the new code does not. The deadline and the phase mapping are untouched. The diff adds no logging, addresses or payload to any error.

## Independent verification

Run in a native arm64 `swift:6.2.3-jammy` container on a copy of the branch tree:

| Run | Result |
| --- | --- |
| The two new tests plus `slowConsumerLargePayload` and `stalledConsumerIsBounded` | 4 of 4 passed |
| Mutant A: the initializer also writes `state.inbound` | Killed by `losingAttemptKeepsWinnerReadGate`: 507904 of 4194304 bytes received |
| Mutant B: the callback does not store `inbound` | Killed by `slowConsumerLargePayload`: stalled at 507904 of 1048576 bytes |
| Full `LinuxTLSTransport` filter, clean rebuild, 3 runs | 43 tests in 3 suites passed, 3 of 3 |

Not run: linux/amd64, a real multi-address host with latency, E2E or owner hardware.

## Notes

- NIO 2.104.0, `BaseSocketChannel.swift:144-170` and `:1414-1418`: the connect promise is fulfilled in `preActivation`, before `fireChannelActive`. A loser closed inside that callback takes `(.preActivation, .close)`, which fires no `channelInactive`.
- `HappyEyeballs.swift:648-690`: a channel is created only while the connector is not complete, and a late connector is closed inside its connect callback. So only one channel ever becomes active or handshakes.
- I could not derive the #400 hypothesis (events running before the channel is stored) from the NIO 2.104.0 source. This fix neither confirms nor worsens it.
- If `state.inbound` were ever nil while reads were paused, `resumption` leaves `readsPaused` set and retries on later dequeues. That recovers only while chunks remain queued.
- Logs: `<scratch>/rv/out.log` and `<scratch>/rv/out2.log`. The "FULL x3" section of `out.log` is invalid (it ran a stale mutant binary); `out2.log` replaces it.
