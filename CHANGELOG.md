# Changelog

## Unreleased

### Fixed

- **`wake` could resume a days-old snapshot after a crash.** On macOS the
  boot id was `kern.boottime` seconds. macOS shifts that value when it
  corrects the clock, so one boot could record two ids 1 s apart. An old
  snapshot from the same boot was then saved as `prev-boot.json`. After a
  crash with no reboot (every session killed by a memory or disk-full event),
  `wake` preferred it to the newest snapshot. Boots are now identified by
  `kern.bootsessionuuid`; Linux still uses `/proc/sys/kernel/random/boot_id`.
  The boottime seconds are kept in a new `boot_time` field. Snapshots from
  1.1, which have only the seconds, match the current boot when they are
  within 120 s of it, so upgrading never turns a same-boot snapshot into a
  "previous boot".
- An unwoken `prev-boot.json` no longer stays preferred indefinitely. `wake`
  falls back to it only while every session in the newest snapshot is still
  running, and waking any newer snapshot supersedes it.

### Added

- **`pre-drop.json`.** In the same boot, when a new snapshot would replace
  one that lost at least half of its sessions (and at least 2), the old one
  is saved first. So an auto-snapshot taken after a crash can't overwrite
  the sessions that died. If sessions die in waves, the snapshot from before
  the first wave is kept until it is woken. `--from pre-drop` picks it.
- `list` and `wake --dry-run` show which snapshot is used and why, plus a
  table of the newest snapshots: time, session count, how many would wake,
  and the path to pass to `--from`. When `wake` uses a snapshot older than
  the newest one, it says so: a note, or a `WARNING` with both times and
  counts once the gap is 30 minutes or more.

### Changed

- Default snapshot choice: the newest snapshot, unless all of its sessions
  are still running. In that case `wake` uses the newest unwoken
  `pre-drop.json` or `prev-boot.json` that still has sessions to wake.
- Snapshots record `boot_time` next to `boot_id` (still schema 3).
  Downgrading to 1.1 after a snapshot has been written makes 1.1 see one
  spurious reboot: it compares the new `boot_id` with boottime seconds.

## 1.1.0 — 2026-12-04

Brings detection up to date with Claude Code 2.1.33x, and restores your exact
terminal layout.

### Added

- **Exact detection from Claude Code's session registry.** Claude Code now
  keeps `<config>/sessions/<pid>.json` for every running session (pid,
  *current* session id, cwd, kind, name). That is the primary source now. It
  needs no hooks or heuristics, is validated against pid reuse, and is ~3x
  faster. The process heuristics remain as a fallback for older versions.
- **Multiple config dirs / accounts.** Sibling profile dirs of
  `$CLAUDE_CONFIG_DIR` (`~/.claude-<name>`, as created by `claude-as` and
  similar wrappers) are scanned automatically; add more with
  `CLAUDE_HIBERNATE_CONFIG_DIRS`. Each session wakes under the account it was
  running under. Sessions from a [claude-as](https://github.com/SteveVitali/claude-as)
  profile wake *through* claude-as (`claude-as <profile> --resume <id>`), so
  they get its shared-`projects/` permission hook and `CLAUDE_AS_PROFILE`.
  Other non-default dirs get `CLAUDE_CONFIG_DIR=…`. `wake --profile <name>`
  moves every session onto one profile (e.g. when an account is
  rate-limited).
- **Background sessions.** `claude --bg` / agent-view sessions (`kind: bg`)
  are captured and restarted with `claude --bg --resume <id>` (same id).
  `wake --no-bg` skips them.
- **iTerm2 layout capture & restore.** `hibernate --all` records every iTerm2
  window: frame, full-screen state, tabs, and the exact split tree with each
  pane's size, profile and font. Each pane is tied to the session running in
  it (by tty). `wake` rebuilds the same windows and resumes each session in
  its own pane. Panes that ran something else get their cwd back, with their
  previous command *typed but not run*. Sessions that had no pane in the
  layout open in a grid window as before. Exact capture/restore uses iTerm2's
  Python API (`claude-hibernate iterm setup` installs a private venv). Without
  it, an existing layout is rebuilt via AppleScript (same tree, default
  sizes). `--no-layout` opts out. If a capture fails (iTerm2 busy, runtime
  missing), the previous layout from the same boot is carried forward
  (marked `stale`) instead of being dropped.
- **Reboot-safe snapshots.** Snapshots record a `boot_id`. The first snapshot
  written after a reboot first preserves the previous one as
  `prev-boot.json`, so an auto-snapshot right after an unplanned restart can
  never clobber the sessions you had. `wake` prefers that previous-boot
  snapshot until it has been woken; `--from current|prev-boot|PATH` picks
  explicitly.
- `iterm setup|status` command; `doctor` checks for the registry, scanned
  config dirs and iTerm2 layout capture; `CLAUDE_HIBERNATE_CLAUDE_CMD` to wake
  through a wrapper command; the `list` table shows KIND and PROFILE columns
  plus a layout summary.
- More replayable flags: `--chrome`, `--no-chrome`, `--effort`, `--agent`,
  `--mcp-config`, `--strict-mcp-config`,
  `--allow-dangerously-skip-permissions`.

### Fixed

- Sessions launched with `--fork-session` were recorded under their *parent*
  id (`--resume <uuid>` was trusted even though the fork runs on a new id).
  `--session-id <uuid>` is now honored.
- Directories with non-ASCII names (e.g. `~/Rhēma`) never matched their
  project dir. Claude Code mangles per UTF-16 code unit to ASCII; the old
  `isalnum()` kept `ē`.
- Resume commands for non-ASCII paths were corrupted: bash 3.2's `printf %q`
  mangles multibyte characters. Commands are now built with plain
  single-quote quoting.
- Headless `claude -p` runs (e.g. orchestrator children) and the
  Claude-in-Chrome native host (`--chrome-native-host`) were captured as
  sessions.
- Daemon-injected inline `--settings {json}` is no longer replayed.
- Scheduled snapshots now run with a PATH containing `python3`/`claude`
  (launchd/systemd/cron start jobs with a minimal PATH).

### Changed

- Snapshot schema 3 (adds `boot_id`, per-session `kind`, `config_dir`, `tty`,
  and `layouts`). Schemas 1 and 2 are still read.
- Sessions found via the registry are captured even when they are an ancestor
  of the `hibernate` process, so running "hibernate" from inside a Claude
  session includes that session.

## 1.0.0 — 2026-07-16

First stable release. Complete rewrite of the v0 prototype.

### Added

- **Robust detection**: four-rule process classification (claude-named,
  versioned native binary, project-dir correlation, args) replacing
  `pgrep -x claude`, which found nothing for native installs and on Linux.
  Portable self/ancestor exclusion (Linux `pgrep` does not exclude ancestors).
- **Exact session tracking (opt-in)**: `hooks install` registers
  SessionStart/SessionEnd hooks so Claude Code itself reports session ids —
  no transcript heuristics. Merge is idempotent and preserves user hooks.
- **Launch-flag capture & replay**: `--model`, `--permission-mode`,
  `--settings`, `--add-dir`, `--dangerously-skip-permissions` survive the
  hibernate/wake cycle.
- **Terminal launcher abstraction**: tmux, iTerm2 (pane grid), Terminal.app,
  kitty, WezTerm, Alacritty, GNOME Terminal, Konsole, `print`; auto-detection
  with `--launcher`/`CLAUDE_HIBERNATE_LAUNCHER` override. Linux support.
- **Auto-snapshot**: `auto enable|disable|status` — launchd agent (macOS),
  systemd user timer, or cron entry snapshotting every N minutes.
- **New commands**: `list` (snapshot or `--live`), `doctor` (10 environment
  checks), `version`, `--quiet`.
- **Duplicate-session guard**: `wake` skips sessions that are still running
  instead of attaching a second process to a live session id.
- **State layout**: `~/.local/state/claude-hibernate/` with atomic
  `snapshot.json` (schema 2: adds flags, source, trigger, tool_version),
  10 timestamped history generations, hook-maintained `live/` records.
  Legacy v0 snapshots are still read.
- **Summary extraction** that actually works on current Claude Code
  (`ai-title` > `summary` > first user message; v0 read line 1, which is a
  `{"type":"mode"}` record — nearly always empty).
- **Packaging**: `install.sh` (curl-able), Homebrew formula (`--HEAD`
  installable via tap), CI (shellcheck + 44 bats tests on macOS + Linux +
  bash 3.2 parse check).

### Fixed

- **Daemon/subagent false positives**: Claude Code 2.1.x runs a background
  helper tree (`claude daemon`, `--bg-pty-host`, `--bg-spare`) that shares the
  `claude` process name and was being snapshotted as phantom sessions — the
  daemon, running from an arbitrary cwd, got a bogus session id from the
  newest-transcript heuristic. Detection now excludes these and any process
  descending from them, while leaving real shell-parented sessions untouched.
- Scope filtering broke for worktree paths containing spaces.
- Terminal.app fallback claimed "tabs" but opened windows (now documented
  behavior, one window per session).
- Project-dir mangling comment described per-run replacement; Claude Code
  mangles per-character.
