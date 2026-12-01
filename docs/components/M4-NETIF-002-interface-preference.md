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
| `settings(interface:strict:)` | Empty or absent name is automatic; `strict` absent is false. A bad name, the string `auto`, or strict without a name returns `nil`. |
| `unusableSettingsFile` | `.automatic`: a corrupt, refused or invalid settings file is automatic and not strict. |

## Classification

`InterfaceFallbackPolicy.counting(for:)` is an exhaustive `switch` over every frozen
`CoreErrorCode` with no `default`. Counted: `transport(.unavailable)`,
`transport(.refused)`, `timeout(.connect)`. Every other code never counts, including all
`security` codes, `timeout(.handshake)`, `transport(.disconnected)`, `transport(.reset)`
and `transport(.resourceExhausted)`.

## Client policy

- `nextAttempt(chosenInterfaceAvailable:)` returns `automatic`, `chosenInterface(name)`,
  `automaticInterfaceMissing`, `automaticAfterFailures` or `strictWaitingForInterface`.
- `attemptFailed(_:)` counts a failure only for an attempt that used the chosen interface
  and had not established a session, once per attempt. After 3 counted failures a
  fallback preference switches to `automaticAfterFailures`. Automatic attempts and
  never-counted codes leave the counter unchanged.
- `sessionEnded()` and `beginGeneration()` (a new `ReconnectManager` generation) reset
  the counter and return to the chosen interface. The policy never ends a session.
- Strict never plans an automatic attempt.

## Server policy

Times are monotonic readings passed in as `Duration`; a reading that goes backwards
counts as no time passing. The owner calls `advance(to:)` at `nextDeadline`.

| From | Event | To |
| --- | --- | --- |
| start | interface available | `listening` |
| start | interface missing | strict: `strictWaiting`; opted in: `waitingBeforeFallback(since: now)` |
| `listening` | path absent | strict: `strictWaiting`; opted in: `waitingBeforeFallback(since: now)` |
| `waitingBeforeFallback` | 10 s elapsed | `fallbackListening` |
| any waiting or fallback state | path available | `listening` at once |
| `listening` | listener failure, `EADDRINUSE` | `stopped(.addressInUse)` |
| `listening` | other listener failure | `classifyingListenerFailure(since: now)` |
| `classifyingListenerFailure` | path absent within 2 s | strict: `strictWaiting`; opted in: `waitingBeforeFallback(since: failure)` |
| `classifyingListenerFailure` | 2 s elapsed | `stopped(.listenerFailed)` |
| `fallbackListening` | any listener failure | `stopped` (unknown failures never widen) |

`listener` is `none` in every state except `listening` (chosen interface) and
`fallbackListening` (all interfaces). `liveSessionStarted()` records
`acceptedDuringFallback` unless the state is `listening`; the flag survives a restore
until `liveSessionEnded()`.

## Tests

`InterfacePreferenceTests` and `InterfaceFallbackPolicyTests` cover the name rule and its
15/16-byte boundary, both ends' defaults and usage errors, settings values, every frozen
code's classification, the threshold boundary, the return points, failure idempotency,
the 9.9 s / 10 s and 2 s boundaries, the listener-failure-before-path race, port in use,
a backwards clock, the flagged live session, and seeded random sequences that show strict
never falls back and that fallback comes only from path evidence.

## Known limitations

- The exact status-line strings are frozen by M4-NETIF-004 and M4-NETIF-007; here each
  state or attempt case maps to one ADR meaning.
- The policy does not decide whether a listener failure is `EADDRINUSE`; M4-NETIF-004
  supplies that.

## Rollback

Revert the five M4-NETIF-002 files and `evidence/issues/M4-NETIF-002/`.
