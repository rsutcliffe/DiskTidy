# Disk Tidy: handover for Claude Code

Version 1.0, 16 October 2026. Written at the end of the session that built the app, for whoever continues it. Sections 2, 3, 4 and 6 were updated on 6 November 2026 (build verified, icon, worktree report, Restore); the filename keeps v1.0 because CLAUDE.md points to it.

## 1. What this is

A small native macOS app (SwiftUI, macOS 14+) that finds disk space taken by Claude Desktop, Claude Code and Docker (Colima, mostly local Supabase stacks). It explains each item, orders items largest first, and lets the user delete them, or move them to an external backup drive, one at a time or as a group.

It grew out of an emergency clean-up on a development Mac. The SSD filled up, and the main causes were:

| Source | Notes |
|---|---|
| Colima (`~/.colima`) | Data disk that grew and was never trimmed. `fstrim` and an image prune released most of it |
| Claude Desktop `vm_bundles` | `rootfs.img` (rebuildable) and `sessiondata.img` (Cowork data, keep) |
| Claude Code `~/.claude/projects` | Transcripts, mostly old worktree sessions |
| Claude Desktop caches | `Cache`, `Code Cache` |

The app automates the analysis from that session, with the same safety rules.

## 2. Status

| Area | State |
|---|---|
| Core library `DiskTidyCore` | Compiles. All 78 XCTest tests pass on macOS (Xcode 27, Swift 6.4) |
| App target `DiskTidy` (SwiftUI) | **Compiles and launches** with Xcode 27 (`xcodebuild` and `swift build`), no warnings. Compiled with Xcode only; the Command Line Tools alone are untested |
| `build-app.sh` | Runs on the Mac: tests, release build, icon, `.app` bundle, signing with the Apple Development certificate (ad-hoc if none) |
| Docker actions (save, export, rm, load, volume restore) | Logic written. **Never run against a real Docker daemon** (Colima was stopped) |
| UI | Sidebar window seen in light and dark mode, including result toasts, Worktrees and the Restore sheet (27 December 2026) |
| Move to Backup on a real drive | Run end to end on an ExFAT **disk image**. **Not yet run** to a physical drive |
| Restore | Run end to end in the app against a backup on an ExFAT disk image |

```
cd DiskTidy           # the repository folder
swift test            # core safety tests, must pass
./build-app.sh        # tests, release build, icon, .app bundle, ad-hoc signing
open "build/Disk Tidy.app"
```

The project is under git since 27 December 2026. It has no remote, so this Mac holds the only copy.

## 3. Layout

```
Package.swift                 tools 5.9 (Swift 5 language mode). App target only declared on macOS
Sources/DiskTidyCore/         Foundation only; builds and tests on Linux
  Models.swift                Safety, ItemCategory, ItemKind, CleanupItem, TranscriptRules, AppPreferences, DeleteCost
  FileStats.swift             POSIX fts_open sizes (allocated blocks, like du), access/modify dates, free space, device id
  SHA256Digest.swift          Hardware-accelerated CryptoKit SHA-256 on Apple platforms with pure-Swift fallback on Linux
  BackupManifest.swift        Structured manifest.json (v2) with titles, byte sizes and SHA-256 hashes
  ClaudeScanner.swift         Claude Desktop + Claude Code discovery, extra caches, old native versions and protection rules
  DockerScanner.swift         Unused images (unique + full backup size), dangling volumes, BuildKit cache and local tar helper
  DeveloperScanner.swift      Simulators, simulator runtimes, SwiftUI previews, dyld caches, Xcode, package & AI/ML caches, leftover Colima disks
  SystemStorage.swift         APFS local snapshots, purgeable space, Colima live VM reclaimable space, container runtime detection, dormant repo artefacts (report only)
  WorktreeScanner.swift       Report-only list of .claude/worktrees and linked git worktrees with copyable remove commands
  Monitor.swift               Hourly one-walk du tracking, 7-day/30-day compaction, growth and alerts
  Diagnosis.swift             TrackedItem snapshots, Cleanup history (cleanups.json), regrowth and cause attribution
  Rescan.swift                Category-scoped re-checks before acting and instant remaining-item filtering
  Cleaner.swift               Delete; chunked cancellable move-to-backup (copy, flush, F_NOCACHE compare + SHA-256, remove); Docker export; Colima trim
  Restorer.swift              Reads manifest.json or MANIFEST.txt, verifies SHA-256, selective chunked restore with running-app guards
  Shell.swift                 Process runner with timeouts and child signalling, tool lookup, running-app / install / Docker build checks
  Format.swift                Decimal sizes, UK relative dates, Docker size parsing
Sources/DiskTidy/             SwiftUI app
  DiskTidyApp.swift           Entry point, MenuBarExtra with low-space badge, Settings scene and keyboard commands
  AppModel.swift              @Observable state, concurrent TaskGroup scan, cached derived lists, selection, actions, trim & snapshot thinning
  MonitorModel.swift          Adaptive free-space polling (5 s visible, 60 s background), cached growth lists, hourly checks and alerts
  MountedVolumes.swift        External drive auto-detection with mount/unmount notifications
  ContentView.swift           Main window coordinator, sidebar, DeleteSheet, ActionBar with external drive menu, Toast
  OverviewAndListViews.swift  Overview (hero, APFS snapshots, Colima trim, interactive chart), All items (largest first), AreaPage, search/filter
  InspectorView.swift         Collapsible right-hand item inspector with exact actions, paths and Always keep toggle
  WorktreesAndHistoryViews.swift Report-only Worktrees + dormant artefacts (with copy command and Open in Terminal), Cleanup History view
  RestoreSheet.swift          ProgressSheet (bytes, MB/s, ETA, cancel) and RestoreSheet (drive pills, SHA-256 Verify, rich selective restore)
  SettingsView.swift          Tabbed Settings (Transcripts, Alerts, Code folders, Always keep) and RulesPopover
  MenuView.swift              Menu bar popover with 7-day sparkline, Colima trim shortcut and clickable GrowthSection
Tests/DiskTidyCoreTests/      mock home folder tests
Tools/make-icon.swift         draws the app icon and writes Resources/AppIcon.icns (swift Tools/make-icon.swift)
Resources/AppIcon.icns        bundled by build-app.sh
build-app.sh, README.md
```

`ItemCategory` was deliberately not called `Category`, which clashes with the Objective-C runtime typedef on macOS.

## 4. Safety rules (do not weaken without the user agreeing)

Every one of these exists because of something found during the session.

1. **Never offered for deletion or backup:**
   - code and worktrees (worktrees are listed in a report-only section with no checkbox; see `WorktreeScanner.swift`)
   - any `memory` folder
   - `~/.claude/settings*`, `plugins`, `skills` and `~/.claude.json`
   - `claude_desktop_config.json`
   - `scratch-workspaces`
   - VM identity and session files anywhere under `vm_bundles/`: `sessiondata.img`, `macAddress`, `gvisorMacAddress`, `machineIdentifier`, `efivars.fd`, `vmIP`

   `ClaudeScanner.protectedPath(within:)` checks every file inside a folder before acting on it.
2. **`sessiondata.img` is Move only.** It holds Cowork session history, tasks and installed packages, and Delete is refused in both the UI and `Cleaner`. The source for its contents is a community article (lilting.ch, "claudevm.bundle taking 10GB+ on macOS"), not Anthropic.
3. **Unknown files in `claudevm.bundle` are Back up first**, not Safe. Only files named in `vmDescriptions` are Safe.
4. **Transcript rules (defaults, adjustable in the UI):**
   - always keep the newest 3 per project
   - keep anything changed in the last 14 days
   - keep anything under 60 days old if the project's `cwd` still exists
   - keep anything changed in the last 24 hours, whatever the settings say

   The `cwd` and first prompt are read from the JSONL **after** measuring sizes and dates, so the scan can't change access dates.
5. **Docker:**
   - Images used by any container, running or stopped, are excluded.
   - If `docker ps` or `docker inspect` fails, no images are offered at all.
   - Images are removed by tag (no `-f`), so Docker itself refuses anything in use.
   - Volumes are only ever `Back up first`. Named volumes such as `supabase_db_*` can be real databases.
6. **Move to Backup:**
   - Refuses the internal disk (same `st_dev`), and checks free space before creating the backup folder.
   - Copies with the full original path under `DiskTidyBackup/<timestamp>/files/`.
   - Runs `F_FULLFSYNC`, then a byte compare with `F_NOCACHE` on the copy.
   - Only then removes **only the paths it copied**.
   - Writes `MANIFEST.txt` and `RESTORE.txt`.
7. **Every action re-scans first** and acts only on items whose `paths`, `safety` and `kind` are unchanged. Anything else is reported as "changed since the scan".
8. **Running-app guard:**
   - Claude items are refused while Claude Desktop runs. The bundle ID `com.anthropic.claudefordesktop` is a guess, so the check also matches the app name "Claude".
   - Code items are refused while any Claude Code process matches the `pgrep -f` pattern in `Shell.isClaudeCodeRunning()`. If `pgrep` is missing, it refuses to proceed.
9. **After any Docker removal, `colima ssh -- sudo fstrim -a`** runs. Without it, the space freed inside Colima never returns to macOS.
10. Sizes are real allocated blocks, not file length. `rootfs.img` is sparse.
11. **Restore** (`Restorer`): never overwrites anything already at the original path, only writes inside the home folder (manifest paths outside it, or containing `..`, are refused), copies then byte-compares and removes only its own failed copy, refuses while Claude Desktop or Claude Code runs, and never deletes the backup. A Docker volume is only restored if no volume of that name exists.

12. **Developer items** (added 27 December 2026) are deleted only from the allow-list in `DeveloperScanner.isAllowed`. Booted simulators are refused. Xcode data is refused while Xcode runs. Database volumes are Move only. A Colima disk is offered only when it has no virtual machine, `in_use_by` mark or profile. Design: `docs/superpowers/specs/2026-12-27-menu-bar-monitor-design.md`.

13. **One-click fix** (added 27 December 2026) only selects. A notification or growth row opens one item, ticked unless it is in use; nothing is removed without your confirmation. Item sizes (`history.json`) and cleanups (`cleanups.json`) stay in `~/Library/Application Support/DiskTidy`. Claude Code transcripts are not tracked. Design: `docs/superpowers/specs/2026-12-27-one-click-fix-design.md`.

14. **Added after the second code review** (27 December 2026):
15. **Package caches are not removed during an install** (added 27 December 2026). Nothing in Package caches is offered or deleted while npm, pnpm, Yarn, uv, pip or Homebrew is installing, or a self-hosted runner job is running. If that cannot be told, they are left alone.
    - The backup list (`MANIFEST.txt`) is written before anything is removed. A path with a line break is not moved.
    - The re-check before an action (rule 7) scans only the kinds of item selected.
    - `Restorer` itself refuses Claude folders while Claude runs, and refuses a path that a link leads outside home.
    - If `pgrep` fails in any way other than "no match", the app counts as running.
    - Docker volumes are read and written with `tar` from a local image where `alpine` is absent, with no network.
16. **Hardening, speed, coverage and UX passes** (30 December 2026):
    - Chunked 4 MB file copy in `Cleaner` and `Restorer` with mid-file cancellation, ExFAT-friendly writes, live byte/speed/ETA progress, and `manifest.json` with SHA-256 checksums + on-demand `Restorer.verify`.
    - Docker backups use full image size for free-space checks, collision-proof `<name>_<shortID>.tar` filenames, gzip-verified local `tar` helper probing, and an active Docker build guard before `builder prune`.
    - `Restorer` also refuses Xcode paths while Xcode runs and package caches while an install/CI job runs.
    - `FileStats.usage` uses POSIX `fts_open`; `AppModel` scans concurrently via `TaskGroup`; `Rescan.current` scopes per developer sub-category; `Monitor.compact` compacts history beyond 7 days to daily snapshots; `MonitorModel` polls every 5 s while visible and 60 s in the background.
    - Expanded allow-listed coverage: simulator runtimes, SwiftUI Preview simulators, simulator dyld caches, visionOS/tvOS DeviceSupport, Xcode app cache, SwiftPM/CocoaPods/Cargo/Go/Bun/Gradle/Playwright caches, AI/ML caches (Hugging Face, Ollama, MLX as Check first), Claude Code extra caches and old native versions (keeping newest), APFS local snapshots (confirmed thin action), live Colima reclaimable space with one-click Trim Colima, linked `git worktree list`, and report-only dormant repo build folders.
    - Modular SwiftUI UI: All items (largest first) with search (`⌘F`) and safety filters, collapsible right-hand Inspector, Worktrees copy-command and Open in Terminal, Cleanup History view, mounted external drive auto-detection, tabbed Settings (`⌘,`) and Always keep pins.

## 5. Unverified assumptions to check on the Mac

Checked on real Docker on 27 December 2026 with a throwaway volume and image: move to backup, restore (contents intact) and delete. Build cache prune ran on an empty cache. Progress and Cancel were checked on screen with a disk image.

Still unchecked: starting at login, clicking a real notification, and a backup on a physical drive.

- **Access dates:** APFS behaviour. The app ignores folder access dates and keeps the earliest date seen per item within a session.
- **Claude Desktop bundle ID** (see rule 8).
- **The Claude Code `pgrep -f` pattern:** test it with a session running in a terminal, and with one running inside Claude Desktop.
- **Copying onto ExFAT (a typical external drive format):** `FileManager.copyItem` hasn't been tested there. If it fails on extended attributes, consider `ditto`.
- **Docker output formats:**
  - `docker image ls --format '{{json .}}'` fields: `ID`, `Repository`, `Tag`, `Size`, `CreatedAt`
  - the text table in `docker system df -v`, which is parsed for volume sizes (volumes show 0 B if parsing fails)
  - `docker volume inspect` JSON
- **The volume export command**, `docker run --rm -v vol:/data:ro alpine tar czf - -C /data .`, needs network access the first time to pull `alpine`.
- **The backup space check** counts a Docker volume as its listed size, which is 0 if parsing failed. That understates the space needed.

## 6. Suggested next work

1. Run Move to Backup, then Restore, on a physical drive.
2. Add tests for `DockerScanner` and the Docker side of `Cleaner` and `Restorer`, using a fake `docker` script placed first on `PATH`.
3. Possibly add `~/.colima` reporting (size before and after a trim), and a one-click "Trim Colima" button.

## 7. User preferences for this work

- UK English. No em dashes. Plain, direct wording.
- File outputs are named `YYYYMMDD_OrganisationOrProjectCode_DocumentTitle_v1.0` (this project uses `Personal`).
- Prefer verified backups over deletion. Never delete user data without explicit confirmation.
