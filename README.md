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

A sidebar lists Overview, Simulators, Docker, Colima disks, Claude, Xcode, Package caches and
Worktrees. Overview shows free space, what grew and a button that selects every safe item and asks
you to confirm. Items that are in use cannot be ticked. Package caches count as in use while an install or CI job runs. Opening the app shows the window; starting at login does not.

## Menu bar monitor

The menu bar shows free space. Folder sizes are recorded every hour, and the menu lists what grew
over 24 hours or 7 days. You are notified below 30 GB free, after a fall of 5 GB or more, or after a fall of 15 GB over a day.
Photos, Music, Movies and other apps' containers are not measured. macOS may ask for access to
Desktop, Documents and Downloads.

It also offers simulator wallpaper caches, simulators (erase), Xcode DerivedData and device support,
and package caches. Booted simulators are never touched. Docker database volumes are Move only.
Colima VMs are measured but never offered. A leftover Colima data disk, one with no virtual
machine or profile, is offered as "Check first" and can only be deleted.

## Safety rules

* Never offered: your code, worktrees, `memory` folders, settings, plugins, skills,
  `claude_desktop_config.json`, scratch workspaces, the VM's identity files, and any
  folder that contains one of these.
* Worktrees (`<repo>/.claude/worktrees/*`) are listed in a report-only section at the
  bottom: size, branch, uncommitted files and commits on no remote. They have no
  checkbox and are never passed to Delete or Move. Remove one yourself with
  `git worktree remove` once it shows "Clean and pushed".
* Transcripts: the newest 3 per project, anything used in the last 14 days (60 if
  the project folder still exists), and anything changed in the last 24 hours are kept.
  Change the numbers with Rules.
* Docker: if Docker cannot say reliably which images are in use, no images are offered.
* Every action re-scans first and skips anything that changed since you selected it.
* Claude items are refused while Claude Desktop or a Claude Code session is running.
* Move to Backup refuses your Mac's own disk, checks free space, copies with full
  original paths, flushes to the drive, compares every byte, and only then removes
  the original. A RESTORE.txt in each backup folder explains how to put things back.
* Restore (toolbar): pick the drive, pick a backup and what to restore, and it copies
  that back to its original path and compares every byte. It never overwrites anything already
  there, only writes inside your home folder, refuses while Claude is running, and
  never deletes the backup.
* A large move shows its progress and can be cancelled. The item being copied stays on your Mac.
* After Docker removals, Colima's disk is trimmed so macOS gets the space back.

## Notes

* Sizes are real space on disk, in the decimal units Finder uses (1 GB is 1,000,000,000 bytes).
* "Last accessed" comes from macOS, which does not record every read. Folder access
  dates are ignored because listing a folder changes them.
