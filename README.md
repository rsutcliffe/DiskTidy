# Disk Tidy 1.0

A small macOS app that finds disk space taken by Claude Desktop, Claude Code and
Docker (Colima/Supabase), explains each item, and lets you delete it or move it to
a backup drive.

## Build and open

    cd ~/Code/DiskTidy
    ./build-app.sh
    open "build/Disk Tidy.app"

Needs macOS 14 or later and Xcode or the Command Line Tools. The build script runs
the safety tests first and stops if any fail.

## What it looks for

| Group | Safety | Why |
|---|---|---|
| Claude Desktop VM image (rootfs.img etc.) | Safe | Re-downloaded when needed |
| Claude Desktop caches and logs | Safe | Rebuilt automatically |
| Claude Code debug logs over 14 days old | Safe | Diagnostic only |
| Unused Docker images | Safe | No container uses them, re-downloaded on demand |
| Claude Code transcripts | Back up first | Only lose the ability to resume old sessions |
| Unused Docker volumes | Back up first | May hold an old database |
| Cowork session data (sessiondata.img) | Move only | Cannot be rebuilt; Delete is disabled |

## The window

A sidebar lists Overview, All items (largest first), Simulators, Docker, Colima disks, Claude,
Xcode, Package caches, Worktrees and History. Overview shows free space, purgeable space, local
APFS snapshots (with an optional confirmed Thin Snapshots action), active Colima reclaimable space
with a one-click Trim Colima button, an interactive 24 h / 7 d / 30 d trend chart, what grew and a
button that selects every safe item and asks you to confirm.

You can search (`⌘F`) and filter by safety level, inspect any item in the right-hand Inspector
(full paths, dates, regrowth history, exact actions and an Always keep pin), and configure
transcript rules, alert thresholds, custom code folders and ignored items in Settings (`⌘,`).
Items that are in use cannot be ticked. Package caches count as in use while an install or CI job
runs, and Docker build cache counts as in use while a Docker build runs. Opening the app shows the
window; starting at login does not.

## Menu bar monitor

The menu bar shows free space (switching to a warning icon when below your low-space limit) and a
7-day sparkline in the popover. Folder sizes are recorded every hour, and the menu lists what grew
over 24 hours or 7 days. Alert limits default to below 30 GB free, a fall of 5 GB or more, or a
fall of 15 GB over a day (adjustable in Settings). Photos, Music, Movies and other apps' containers
are not measured. macOS may ask for access to Desktop, Documents and Downloads.

It also offers simulator wallpaper caches, simulator dyld caches, SwiftUI Preview simulators,
simulators (erase), simulator runtimes, Xcode DerivedData, device support and caches, package and
AI/ML caches (npm, pnpm, Yarn, Bun, uv, pip, Homebrew, SwiftPM, CocoaPods, Cargo, Go, Gradle,
Playwright, Hugging Face, Ollama and MLX), Docker build cache, and leftover Colima disks. Booted
simulators are never touched. Docker database volumes are Move only. Active Colima VMs are measured
and can be trimmed non-destructively, never offered for deletion. A leftover Colima data disk, one
with no virtual machine or profile, is offered as "Check first" and can only be deleted.

## Safety rules

* Never offered: your code, worktrees, `memory` folders, settings, plugins, skills,
  `claude_desktop_config.json`, scratch workspaces, the VM's identity files, and any
  folder that contains one of these.
* Worktrees (`<repo>/.claude/worktrees/*` and linked worktrees reported by `git worktree list`)
  and dormant build folders (`node_modules`, `.build`, `build/xcode`, `.next`, `target`, `.venv`
  untouched for 60+ days) are listed in a report-only section: size, branch, uncommitted files and
  commits on no remote. They have no checkbox and are never passed to Delete or Move. Copy the
  `git worktree remove` command once a worktree shows "Clean and pushed".
* Transcripts: the newest 3 per project, anything used in the last 14 days (60 if
  the project folder still exists), and anything changed in the last 24 hours are kept.
  Change the numbers in Settings (`⌘,`) or Rules.
* Docker: if Docker cannot say reliably which images are in use, no images are offered.
* Every action re-scans the selected categories first and skips anything that changed since you selected it.
* Claude items are refused while Claude Desktop or a Claude Code session is running.
* Move to Backup auto-detects mounted external drives, refuses your Mac's own disk, checks free
  space (using full Docker archive size for images), copies in cancellable 4 MB chunks with full
  original paths, flushes to the drive, compares every byte with `F_NOCACHE`, writes SHA-256
  checksums to `manifest.json` alongside `MANIFEST.txt` and `RESTORE.txt`, and only then removes
  the original.
* Restore: pick a mounted external drive or folder, optionally run Verify to check SHA-256
  checksums, pick a backup and what to restore, and it copies that back in cancellable chunks and
  compares every byte. It never overwrites anything already there, only writes inside your home
  folder, refuses while Claude, Xcode or a package install is running, and never deletes the backup.
* A large move or restore shows live byte progress, speed, ETA and can be cancelled mid-file. The
  item being copied stays on your Mac.
* After Docker removals, running Colima profiles are trimmed with `fstrim -av` so macOS gets the
  space back. You can also trim Colima at any time without deleting anything.

## Notes

* Sizes are real space on disk, in the decimal units Finder uses (1 GB is 1,000,000,000 bytes).
* "Last accessed" comes from macOS, which does not record every read. Folder access
  dates are ignored because listing a folder changes them.
