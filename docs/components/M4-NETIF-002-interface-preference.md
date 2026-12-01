# M4-NETIF-002 Interface Preference and Fallback Policy

## Outcome

`KVMCore` now has the pure types that
[`M4-NETIF-001`](../adr/M4-NETIF-001-interface-selection.md) defines for interface
selection: `InterfaceName`, `InterfacePreference`, `InterfaceFallbackPolicy` (the frozen
numbers and the error classification), `ClientInterfacePolicy` and
`ServerInterfacePolicy`. Declarations are `package`. Nothing here touches a socket, a
clock or a log; the owners (M4-NETIF-004 on the Mac, M4-NETIF-007 on Linux) feed events
and times in and act on the result.

## Preference

| Item | Rule |
| --- | --- |
| `InterfaceName` | 1–15 bytes of `[A-Za-z0-9._-]`, first byte a letter or digit; `auto` is reserved and never valid. Its `description`, `debugDescription` and mirror redact the name. |
| `InterfacePreference` | `.automatic` or `.named(name, fallback:)`; `fallback` is the inverse of strict. |
| `commandLine(interface:modifier:end:)` | Server: a name alone is strict, the modifier (`--allow-interface-fallback`) opts in. Client: a name alone falls back, the modifier (`--strict-interface`) opts out. Absent or `auto` is automatic. A modifier without a name is `.modifierWithoutInterface`; a name that fails the rule is `.invalidName`. Both are usage errors (exit 64) for the caller. |
| `settings(interface:strict:)` | Empty or absent name is automatic. `strict` is required: a missing `strict`, a bad name, the string `auto`, or strict without a name returns `nil`, which is the "unreadable" case (automatic, not strict, its own status line). |
| `unusableSettingsFile` | `.automatic`: a corrupt, refused or invalid settings file is automatic and not strict. |

## Classification

`InterfaceFallbackPolicy.counting(for:)` is an exhaustive `switch` over every frozen
`CoreErrorCode` with no `default`. Counted: `transport(.unavailable)`,
`transport(.refused)`, `timeout(.connect)`. Every other code never counts, including all
`security` codes, `timeout(.handshake)`, `transport(.disconnected)`, `transport(.reset)`
and `transport(.resourceExhausted)`.

## Client policy

- `nextAttempt(chosenInterfaceAvailable:)` returns a plan: a `ClientAttemptToken` and an
  attempt, one of `automatic`, `chosenInterface(name)`, `automaticInterfaceMissing`,
  `automaticAfterFailures` or `strictWaitingForInterface`.
- `attemptFailed(_:token:)`, `sessionEstablished(token:)` and `sessionEnded(token:)`
  carry that token. A report for anything but the latest planned attempt of the current
  generation is ignored, so an attempt cancelled by `ReconnectManager.connect()` that
  reports late never counts against the new generation.
- A failure counts only for an attempt that used the chosen interface and had not
  established a session, once per attempt. After 3 counted failures a fallback
  preference switches to `automaticAfterFailures`. Automatic attempts and never-counted
  codes leave the counter unchanged.
- `sessionEnded(token:)` (only after `sessionEstablished` for the same token) and
  `beginGeneration()` (a new `ReconnectManager` generation; every earlier token becomes
  stale) reset the counter and return to the chosen interface. The policy never ends a
  session.
- Ordering (M4-NETIF-007): report `sessionEnded(token:)` before planning the next
  attempt. Once `nextAttempt` has issued a newer token the end is stale and ignored; the
  reset is lost and a client that had fallen back stays automatic until the next
  generation. `ReconnectManager` returns from the attempt closure before it plans the
  next one, so reporting the end inside the closure meets this.
- Strict never plans an automatic attempt.

## Server policy

Times are monotonic readings passed in as `Duration`; a reading that goes backwards
counts as no time passing. The owner calls `advance(to:)` at `nextDeadline`.

Boundaries are inclusive: the fallback starts at exactly 10.000 s of absence, and a
listener failure becomes fatal at exactly 2.000 s; path evidence that arrives at that
instant is too late (the non-widening side, owner decision on PR #391).

| From | Event | To |
| --- | --- | --- |
| `init(fallbackAllowed:now:)` (the only initializer) | — | `awaitingPath`: not listening, no hysteresis |
| `awaitingPath` or `listening` | path absent | strict: `strictWaiting`; opted in: `waitingBeforeFallback(since: now)` |
| `awaitingPath` | path available | `listening` |
| `waitingBeforeFallback` | 10 s elapsed | `fallbackListening` |
| any waiting or fallback state | path available | `listening` at once |
| `listening` | listener failure, `EADDRINUSE` | `stopped(.addressInUse)` |
| `listening` | other listener failure | `classifyingListenerFailure(since: now)` |
| `classifyingListenerFailure` | path absent within 2 s | strict: `strictWaiting`; opted in: `waitingBeforeFallback(since: failure)` |
| `classifyingListenerFailure` | 2 s elapsed | `stopped(.listenerFailed)` |
| `fallbackListening` | any listener failure | `stopped` (unknown failures never widen) |

`listener` is `none` in every state except `listening` (chosen interface) and
`fallbackListening` (all interfaces). `liveSessionStarted(acceptedBy:)` takes the
listener that accepted the connection, not the current state: `.allInterfaces` records
`acceptedDuringFallback` even when the handshake completes after a restore, and
`.chosenInterface` is never flagged, even while a strict server waits. The flag survives
a restore until `liveSessionEnded()`.

## Wiring for M4-NETIF-004

- Build the policy with `init(fallbackAllowed:now:)` before the first `NWPathMonitor`
  update, so no hysteresis starts on non-evidence.
- Read times from `InterfacePolicyTimeSource` (`.continuous()` in production, a closure
  in tests). `KVMClock` is unchanged; sleep with it until `nextDeadline`, then call
  `advance(to:)`.
- Compare `listener` before and after every call. Start or stop the one listener it
  names; a change from `allInterfaces` to `chosenInterface` is a restore, when the
  supervisor closes every fallback connection that is not the live session.
- Tag each accepted connection with the listener that accepted it, and pass that tag to
  `liveSessionStarted(acceptedBy:)`.

## Tests

`InterfacePreferenceTests` and `InterfaceFallbackPolicyTests` cover the name rule and its
15/16-byte boundary, both ends' defaults and usage errors, settings values, every frozen
code's classification, the threshold boundary, the return points, failure idempotency,
stale tokens from superseded attempts and generations, the 9.9 s / 10 s and 2 s
boundaries, the listener-failure-before-path race, an available-then-absent report
inside the grace, the start without path evidence, port in use, a backwards clock, the
flagged live session (including a fallback handshake completing after restore and a
scoped one completing while waiting), the time source, and seeded random sequences that
show strict never falls back and that fallback comes only from path evidence.

## Known limitations

- The exact status-line strings are frozen by M4-NETIF-004 and M4-NETIF-007; here each
  state or attempt case maps to one ADR meaning.
- The policy does not decide whether a listener failure is `EADDRINUSE`; M4-NETIF-004
  supplies that.

## Rollback

Revert the five M4-NETIF-002 files and `evidence/issues/M4-NETIF-002/`.
