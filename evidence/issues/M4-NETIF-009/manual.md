# M4-NETIF-009 verification and reviewer checklist

Issue [#387](https://github.com/SheldonChangL/mac_kvm/issues/387), Tier A/H.
The independent Ubuntu 22.04 desktop and real systemd user service acceptance is pending.
Record the reviewed commit, OS and architecture, reviewer, and sanitized observations.

## Automated verification

- The focused test suite failed before the settings launcher was added.
- All 13 focused tests passed in Ubuntu 22.04 and in the macOS repository environment.
  The suite exercises the frontend with executable stubs for the client, Zenity and systemctl.
  It covers strict and Automatic selection, restart confirmation, cancellation, malformed
  catalog rows, unknown kinds, unusable settings files, concurrent edits, stale and busy
  status, and command failures. Ubuntu uses the real GNU file metadata command. The
  macOS harness provides the same fixture format for its repository test gate.
- The Ubuntu 22.04 test environment reported Zenity 3.42.1 and confirmed the
  `--no-markup` split between message dialogs and the list dialog. A real Xvfb dialog
  returned the expected hidden value after the selection was confirmed.
- ShellCheck, Bash syntax, desktop-file validation, manifest, documentation, and
  architecture checks passed.
- The artifact build checks the shell frontend with the focused suite and validates the
  desktop entry before packaging the files. The release checksums include the UI files.

## Independent desktop verification

| Case | Procedure | Expected result | Actual |
| --- | --- | --- | --- |
| Artifact and launcher | Verify the checksums, install the settings files, and open the desktop menu entry as the client user. | The menu opens the interface picker, with the status header and interface kinds visible. | Pending reviewer |
| Keep the current session | Choose a different interface and a mode. Decline the restart. | The saved setting changes. The process keeps operating until its next start. | Pending reviewer |
| Apply to the running client | Reopen, select the named interface and strict mode, then confirm the restart. | The user service restarts. Its next session uses the new choice. | Pending reviewer |
| Cancel before saving | Cancel the interface picker and repeat by canceling the mode picker. | The existing preference and client process stay unchanged. | Pending reviewer |
| Stale and missing state | Open the dialog with the user service stopped and an old status file present. | The header shows Status unknown. The saved settings can still be edited. | Pending reviewer |
| Unavailable or changed kind | Open with a previously saved interface currently unavailable. Repeat if that name now reports another known kind. | The saved selection stays selected. A known kind change warns. | Pending reviewer |
| Refused and unreadable settings | In a test account, use a settings file that the client refuses or cannot decode. | The dialog explains the state and leaves the file intact. | Pending reviewer |
