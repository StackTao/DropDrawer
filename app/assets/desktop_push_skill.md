---
name: dropdrawer-push
description: Send a local file the user requests to their private DropDrawer for download on their other devices.
---

Use the desktop helper installed with this app. Its absolute executable path, encoded as a JSON string, is:

```json
__HELPER_PATH__
```

Execute the helper directly. For delivery pass `push`, `--json`, `--`, and the explicitly requested file path as separate arguments. If the destination account is unclear, use `status --json` first. A zero exit status and a receipt with `cloud_ready: true` confirm availability in the same account’s drawer.

If the helper is missing or reports `desktop_unavailable`, ask the user to open DropDrawer and enable AI file delivery in Preferences. For `desktop_login`, sign in through the desktop app. For `account_changed`, check the intended account before retrying. For `forbidden`, cloud delivery is disabled for this account. Surface other errors without claiming delivery. Use only the requested file and keep it private.
