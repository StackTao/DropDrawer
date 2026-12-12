---
name: dropdrawer-push
description: Push an explicitly requested local artifact to the user's private DropDrawer so their phone or another signed-in computer can download it later. Use when asked to send a file to their drawer or deliver a named build output through DropDrawer.
---

Resolve the file the user named. If several build variants match and context does not identify one, ask which one to send. Building a project on its own does not request an upload.

<!-- installed-executable -->

Run the installed `dropdrawer` executable with `push --json -- "<file>"`. Pass the file path as one literal argument. When the destination account is unclear, use `status --json` first. Prefer the installed absolute path above when available. If only the skill was copied, use the current user's installed CLI on PATH, or ask them to run the standalone CLI installer for their platform.

Success requires exit code zero and a JSON receipt with `cloud_ready: true`. Report the file name and that it is available in the same account's drawer. This receipt confirms availability for download, not that another device has downloaded it. Do not create a public link or select additional files.

Desktop delivery uses the running DropDrawer app’s current account. For `desktop_login` or `desktop_unavailable`, ask the user to open the desktop app, sign in there and enable AI file delivery in Preferences. For `account_changed`, check the intended account before retrying. Use `--standalone` only when the user explicitly wants the independently signed-in CLI account.

If independent CLI sign-in is required, give the user a copy-ready terminal command using the resolved path, e.g. `dropdrawer login` (add `--google` for Google). Leave passwords, confirmation codes, and saved sessions with the user. On failure, read `error.code` and `error.message` from stderr. Exit code 4 requires signing in to the indicated client. The CLI reconciles an ambiguous upload and retries once itself. Surface a persistent error to the user; if they request another attempt, reuse the same file. Stop on cancellation (exit code 130).

The same executable is also an MCP server: `dropdrawer mcp` speaks MCP over stdio with the tools `list_items`, `push_file`, `send_text` and `pull_item` (downloads a cloud copy into `~/Downloads/DropDrawer` by default and checks its SHA-256). If the user wants to add it to an AI tool, run `dropdrawer mcp --print-config` and show them the printed `mcpServers` entry to paste into that tool's MCP settings; do not edit other apps' configuration files yourself. `list_items`, `send_text` and `pull_item` use the account from `dropdrawer login`.
