# M4-NETIF-008 verification and reviewer checklist

Issue [#386](https://github.com/SheldonChangL/mac_kvm/issues/386), Tier A/H.
Local checks ran on macOS 26.7.3 (25G342), arm64. The launcher build was installed
in a temporary directory and signed ad hoc. Network and input behavior in the
Launcher UI awaits independent Mac verification.

## Automated and local checks

| Area | Check and result |
| --- | --- |
| Build | `Tools/MacKVMLauncher/build.sh` with a temporary destination passed. `codesign --verify --deep --strict` passed. |
| Backlog and architecture | `python3 Tools/Backlog/validate_package.py` and `make architecture-check` passed. |
| Settings | Four regression assertions failed against the original local draft and passed with the fix. They cover the canonical key, old settings, omission of unknown kind and refusal of an invalid saved name. |
| Launcher behavior | 35 focused checks passed. They cover strict defaults, name boundaries, settings round trips, kind changes, catalog input and nonzero exit, complete status lines, ordinary log lines, and process exits 0, 69, 77 and SIGTERM. |
| Bundled catalog | The signed bundle's catalog command exited 0 with schema version 1, an empty stderr and all three state values. Only state counts were inspected for evidence. |

The focused checks compiled the Launcher source against a temporary Swift entry
point on macOS with warnings treated as errors. Their child processes supplied test
catalog output and termination results. That exercise did not drive the Launcher
window, input permissions, or a live client.

## Independent Mac verification

| Case | Procedure | Expected result | Actual |
| --- | --- | --- | --- |
| Existing settings | Load a config saved before the interface setting existed. Open the network interface picker and choose a named interface. Reopen the Launcher. | Automatic is the initial option. The new choice is retained. Fallback starts off and has an exposure warning. | Pending reviewer |
| Catalog and saved kind | Check the catalog with an interface that is down or has only link-local addressing. Exercise an already saved choice with an unknown kind and a choice whose known kind changes. | The state is shown. Unknown kind is omitted on save and does not trigger a type-change warning. A change between known kinds warns. | Pending reviewer |
| Invalid settings | Start with a malformed config, then repeat with a valid config containing an invalid interface name. | The UI shows the error, the Launcher does not start the server, and the file is preserved until explicitly replaced. | Pending reviewer |
| Strict and fallback | Start with a named interface. Disconnect that interface with fallback off. Repeat with fallback enabled. | The warning remains visible in the window and menu bar. The strict run waits. The opted-in run shows fallback when the server reports it. | Pending reviewer |
| Live fallback session | Connect a client during fallback, restore the chosen interface, and generate ordinary server output while keeping the client connected. Click **Disconnect and return to the chosen interface** once. | The warning stays visible through ordinary output, the current session ends, and the process restarts on the chosen interface. | Pending reviewer |
| Startup failure | Occupy the configured port before starting a named-interface run. | A non-zero server exit appears as a sharing failure in the window and menu bar. No automatic restart occurs. | Pending reviewer |
| Applying settings | While sharing, change the selection or fallback setting and observe the session before using **Restart to apply**. | The old run continues until an explicit restart. The next run uses the new settings. | Pending reviewer |

The reviewer should record the build commit, macOS version, architecture, network
topology using generic interface labels, and sanitized observations. A passing
automated check does not fill in the independent results.
