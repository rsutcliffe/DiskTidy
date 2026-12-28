# One-click fix: design

27 December 2026. Status: approved and built. Not yet seen: a real notification click.

## Intent
When space goes, Disk Tidy says what took it, from its own records, and puts you one confirmation away from the fix.

**Not goals:** automatic deletion, sending data off the Mac, predictions or scoring.

## Approaches
1. **Diagnose and offer a one-click fix (chosen).** Names the cause and opens it, ticked. You confirm.
2. Also clean approved repeat offenders automatically. Faster, but deletes without asking and weakens the safety rules.
3. Diagnose only. Least work, slowest to fix.

## Design
1. **Record item sizes.** Each hourly check also stores the size of each cleanup item (simulator caches, simulators, Xcode data, package caches, Colima disks, Docker images and volumes, Claude VM, caches and logs). Older history still loads.
2. **Record cleanups.** After a successful delete, erase or move, append date, item, size and action to `cleanups.json` beside the history. It stays on the Mac.
3. **Name the cause.** An alert names the item that grew most since the last check, for example: "Free space fell by 6 GB. iPad Air wallpaper cache grew by 5.2 GB." If no item explains it, it names the folder that grew most.
4. **Spot repeat offenders.** An item cleaned before that has grown back to at least half the cleaned size, and at least 1 GB, is labelled "Back to 8 GB, 12 days after you cleared it", in its row and in the alert.
5. **Open it ticked.** Clicking the notification, or a growth row, opens the window on that item's page with only that item ticked. Nothing runs until you press Delete or Move and confirm.

## Safety
- The existing safety rules are unchanged.
- An item that is in use is shown but not ticked.
- A row with no matching item opens the folder in Finder, as now.

## Left to the builder (my calls)
- Claude Code transcripts are not tracked: reading them hourly would disturb their access dates.
- The hourly check scans at low priority, and skips Docker when it is not running.
- Cleanup records are kept for one year.
- Tests cover cause naming, regrowth and loading old history.
