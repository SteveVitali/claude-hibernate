# Changelog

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
