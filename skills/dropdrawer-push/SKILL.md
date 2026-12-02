---
name: dropdrawer-push
description: Push an explicitly requested local artifact to the user's private DropDrawer so their phone or another signed-in computer can download it later. Use when asked to send a file to their drawer or deliver a named build output through DropDrawer.
---

Resolve the file the user named. If several build variants match and context does not identify one, ask which one to send. Building a project on its own does not request an upload.

Run `dropdrawer push --json -- "<path>"`, passing the path as one literal argument. If the command is outside PATH, the default executable is `~/.local/bin/dropdrawer` on macOS/Linux or `%LOCALAPPDATA%\DropDrawerCLI\bin\dropdrawer.cmd` on Windows.

When the destination account is unclear, run `dropdrawer status --json` to verify the username, server and upload permission before sending.

Success requires exit code zero and a JSON receipt with `cloud_ready: true`. Report the file name and that it is available in the same account's drawer. This receipt confirms availability for download, not that another device has downloaded it. Do not create a public link or select additional files.

If sign-in is required, ask the user to run `dropdrawer login` in their terminal (or `dropdrawer login --google`). Leave passwords, confirmation codes, and saved sessions with the user. On failure, read `error.code` and `error.message` from stderr. Exit code 4 requires user sign-in. The CLI reconciles an ambiguous upload and retries once itself. Surface a persistent error to the user; if they request another attempt, reuse the same file. Stop on cancellation (exit code 130).
