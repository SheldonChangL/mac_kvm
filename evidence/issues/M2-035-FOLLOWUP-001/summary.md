# M2-035-FOLLOWUP-001 Evidence Summary

## Scope

Issue #419, Tier B. Base `8e3c96b` (`main`). Files:
`Packages/MacPlatform/Sources/MacPlatform/SecureInputGate.swift`,
`Packages/MacPlatform/Tests/MacPlatformTests/SecureInputGateTests.swift`,
`Apps/macOS/MacKVM/MacKVMApplication.swift` (`SecureInputWatch`), and this directory.

## Problem

The owner's server log on 2026-12-08 showed secure keyboard entry switching on and off about
every 22 ms. `SecureInputWatch` read `IsSecureEventInputEnabled()` on every 20 ms tick and
reported every change, and each "on" reading made `ServerCoordinator.tick` dispatch
`captureFailure`. A sub-second flap therefore ended remote control and printed a pair of lines
per tick. Nothing in the repository enables secure input; the app that flapped is unknown.

## Change

- `SecureInputGate` (MacPlatform, pure): an "on" reading blocks at once and reports `blocked`
  once; capture is allowed again only after secure input has read off continuously for
  `releaseDelay`, then reports `released` once. A reading earlier than the start of the wait
  never releases.
- `SecureInputWatch` feeds it `MacSecureInput.isEnabled` and the monotonic `uptime()` with a
  500 ms release delay, and prints the same two fixed lines as before, once per episode.
- Unchanged: blocking is immediate, so input never goes to the remote while secure input is on.

## Acceptance mapping

| Outcome (#419) | Evidence |
| --- | --- |
| On: input stays local at once | `onBlocksAtOnce`, `onAtFirstReading` |
| Capture again only after 500 ms off | `releaseAfterDelay` (519 ms blocked, 520 ms released), `onDuringWaitRestarts`, `backwardsClockDoesNotRelease` |
| One line per episode | `flappingIsOneEpisode`: 50 ticks flapping every tick give `[blocked]`, then one `released` |
| Pure type with tests; the app only feeds it | `SecureInputGate.swift`; app diff |

## Gates

- RED: `tests/red.log` (compile failure: `SecureInputGate` not in scope).
- GREEN: `tests/green.log`, 7 tests in 1 suite passed (`-warnings-as-errors`).
- `make verify`: 26 of 26 gates passed, exit 0 (`tests/make-verify.log`).

## Not verified

- Not run against a real app flapping secure input, and the running server was not rebuilt or
  restarted (its `.build/release` binary was left untouched; `make verify` builds debug only).
