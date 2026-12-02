# M4-021-FOLLOWUP-001 Xvfb flakes: Independent Review (Tier C)

Reviewer: fresh-context reviewer. PR #404 (issue #396), reviewed at `31f2893` by reading the code,
the diff and the evidence. The reviewer did not run anything. No Barrier or Deskflow source was
opened.

## Verdict

At `31f2893`: APPROVE, no blocker. Tier C. A separate security review is not needed: trust, TLS
and store code are unchanged, and the fix removes a path that wrote stray bytes into those files
and sockets.

## Checked and found correct

- **Lock order.** No caller of `wake()` holds the engine lock, and the worker thread only closes the
  pipe while holding it. There is no deadlock.
- **Stale fds.**
  - The init failure path closes once.
  - The engine has no `deinit`, so there is no double close.
  - `LinuxScreenBackend` writes its wake pipe once under a `stopped` flag, then joins the thread,
    then closes, so it is safe.
  - Packages and Apps contain no other `pipe(`, `socketpair(` or `eventfd(`.
- **Injector.** `Thread.start()` cannot throw. The lock is released after `start()` returns, and
  `condition.wait` releases it. There is no deadlock.
- **Stray-write test.** It fails without the fix (red: 20/20). It can pass falsely only if a
  parallel suite takes the fd numbers first.
- **Evidence numbers.** They match the PR: 130/7/3 on origin/main and 196/4/0 on the branch.
- **Privacy.** The evidence has no absolute paths, user names, host names or IP addresses.

## Findings and dispositions

| # | Severity | Finding | Disposition |
| --- | --- | --- | --- |
| F1 | Low | When `timeout -k 30` escalates to KILL, the exit code is 137 and no hang message was printed. | Fixed in `f5ede6b`. Exits 124 and 137 both print the hang message and keep the exit code. Four stub processes were checked (`timeout-handler-probe.txt`). |
| F2 | Low, pre-existing | `XCloseDisplay` ran before `ClipboardXErrorScope.unregister`. A new display at the reused address could lose its error-handler entry. | Fixed in `f5ede6b` on both the init-failure and shutdown paths. The change rests on ordering reasoning; no deterministic test exists. |
| F3 | Medium, judgment | The remaining crash of about 2% is a different bug. The suggested lead was that `XInitThreads` might run after the first `XOpenDisplay`. | Tried: gate order confirmed, 3/200 crashes against 4/200 without it. Reverted (`xinitthreads-attempt.diff`). Tracked in #405. |
| F4 | Low | Hand annotations on crash lines, and a total recomputed mid-loop. | Fixed in `f5ede6b`. Annotations are marked as manual reading, and the recount method is stated. |

## Fix round

The host reviewed the `31f2893..f5ede6b` delta: the Makefile handler, the unregister order and
evidence notes. Per the implementer, `make verify` passed 25 of 25. A native arm64 `verify-linux`
run without host load reported `verify-linux OK`. One run under host load failed a 5-second wait
in `LinuxClientRuntimeTests.swift:2651`. That test is outside this change and is noted in #405.
