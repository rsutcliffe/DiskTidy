# Menu bar monitor: short design

**Why.** A disk filled up with nothing to say what used it.

**Goals.** Show free space in the menu bar. Record folder sizes hourly and show what grew over
24 hours and 7 days. Notify on a fast drop or low space. Add cleanup for simulators, Xcode data
and package caches under the existing safety model.

**Non-goals.** No automatic deletion. No removal of code, worktrees or Xcode Archives.
Photos, Music, Movies and other apps' containers are not measured (macOS privacy prompts).

**Approaches.** (1) Extend Disk Tidy: one app, one set of safety rules (chosen).
(2) New app using DiskTidyCore: two apps, new cleanup needs its own screens.

**Decisions.**
- Checks: free space every 5 minutes, folder sizes hourly with `du` at low priority.
- Alerts: below 30 GB free, or a fall of 5 GB or more since the last hourly check. Constants in code.
- History: 30 days, `~/Library/Application Support/DiskTidy/history.json`.
- New safety level "Check first": deleting is allowed but loses something (simulator erase).
- Developer items are deleted only from an allow-list of cache folders. The existing
  protection rules for Claude and Docker items are unchanged.

## Developer machine rules (added 27 December 2026)
- Nothing is ever removed automatically.
- Worktrees stay report only.
- A Docker volume that looks like a database (name contains `supabase`, `_db`, `postgres`, `mysql`
  or `redis`) is Move only: a stopped stack leaves its volume looking unused.
- Colima VMs can hold self-hosted CI runners and databases. They are measured, never offered.
  The one exception, agreed 27 December: a data disk with no virtual machine, no `in_use_by` mark and
  no profile is offered as "Check first" (delete only).
- A booted simulator is never erased or cleared. Erasing is "Check first" and shows the last boot date.
