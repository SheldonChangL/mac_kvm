# M4-NETIF-009 verification and reviewer checklist

Issue [#387](https://github.com/SheldonChangL/mac_kvm/issues/387), Tier A/H.
Hardware acceptance passed on 2026-12-02 at the owner's request via SSH.
The tested PR head was `9aeff810d73ad610c0817bc0ce99724296d49f1a`, using its
downloaded x86_64 CI artifact with all six checksums verified.

The test used Ubuntu 22.04.5 LTS x86_64, Linux 6.8, systemd 249, and Zenity 3.42.1.
The original desktop entry opened inside a nested X server on the active Xorg desktop.
The packaged client ran under the real systemd user manager against a disposable
MacKVM TLS peer. The peer observed two completed handshakes. The temporary unit,
display, and fixture were removed, and the existing Barrier client was still running.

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
| Artifact and launcher | Verify the checksums, install the settings files, and open the desktop menu entry as the client user. | The menu opens the interface picker, with the status header and interface kinds visible. | Pass. The downloaded checksums matched. The original entry opened with the connected status and catalog kinds. |
| Keep the current session | Choose a different interface and a mode. Decline the restart. | The saved setting changes. The process keeps operating until its next start. | Pass. Settings saved strict mode. The original process and its automatic-mode connection stayed active. |
| Apply to the running client | Reopen, select the named interface and strict mode, then confirm the restart. | The user service restarts. Its next session uses the new choice. | Pass. The process ID changed and the replacement client connected through the selected interface. |
| Cancel before saving | Cancel the interface picker and repeat by canceling the mode picker. | The existing preference and client process stay unchanged. | Pass. Canceling each picker left the settings bytes and running process unchanged. |
| Stale and missing state | Open the dialog with the user service stopped and an old status file present. | The header shows Status unknown. The saved settings can still be edited. | Pass. The stopped unit had a valid stale record, and the header displayed Status unknown. |
| Unavailable or changed kind | Open with a previously saved interface currently unavailable. Repeat if that name now reports another known kind. | The saved selection stays selected. A known kind change warns. | Pass. The missing selection stayed selected. A known kind change displayed the warning. |
| Refused and unreadable settings | In a test account, use a settings file that the client refuses or cannot decode. | The dialog explains the state and leaves the file intact. | Pass. Both file states had distinct error dialogs, and their contents and modes were preserved. |
