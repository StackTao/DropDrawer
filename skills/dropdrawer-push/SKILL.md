---
name: dropdrawer-push
description: Push an explicitly requested local artifact to the user's private DropDrawer so their phone or another signed-in computer can download it later. Use when asked to send a file to their drawer or deliver a named build output through DropDrawer.
---

Resolve the file the user named. If several build variants match and context does not identify one, ask which one to send. Building a project on its own does not request an upload.

The CLI ships with this skill at `scripts/dropdrawer.py` and needs Python 3.9+ (standard library only). Resolve its **absolute path relative to this SKILL.md**, regardless of the user's working directory. In the commands below, replace `<cli>` with that path. Use `python3` on macOS/Linux or `py -3` on Windows.

Run `python3 "<cli>" push --json -- "<file>"`, passing the script path and file path as separate literal arguments. When the destination account is unclear, first run `python3 "<cli>" status --json`. The bundled script works independently of PATH, a source checkout, or a globally installed DropDrawer command.

Success requires exit code zero and a JSON receipt with `cloud_ready: true`. Report the file name and that it is available in the same account's drawer. This receipt confirms availability for download, not that another device has downloaded it. Do not create a public link or select additional files.

Desktop delivery uses the running DropDrawer app’s current account. For `desktop_login` or `desktop_unavailable`, ask the user to open the desktop app, sign in there and enable AI file delivery in Preferences. For `account_changed`, check the intended account before retrying. Use `--standalone` only when the user explicitly wants the independently signed-in CLI account.

If independent CLI sign-in is required, give the user a copy-ready terminal command using the resolved path, e.g. `python3 "<cli>" login` (add `--google` for Google). Leave passwords, confirmation codes, and saved sessions with the user. On failure, read `error.code` and `error.message` from stderr. Exit code 4 requires signing in to the indicated client. The CLI reconciles an ambiguous upload and retries once itself. Surface a persistent error to the user; if they request another attempt, reuse the same file. Stop on cancellation (exit code 130).
