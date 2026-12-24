---
name: claude-hibernate
description: "Hibernate running Claude Code sessions before shutdown, wake them after reboot"
inputs:
  - name: mode
    required: true
    description: "'hibernate' (capture running sessions to the snapshot file) or 'wake' (reopen + resume every session in it). Other maintenance modes: list, doctor, hooks, auto."
---

# Claude Hibernate

> **Claude Code specific.** This skill is tied to Claude Code: it reads
> `$CLAUDE_CONFIG_DIR/projects` and invokes `claude --resume`. It is otherwise
> repo/company agnostic — it works on any machine and any project.

Claude Code does not record which sessions are "currently running", and a
machine shutdown kills every session. This skill is OS hibernation for those
sessions: write state to disk before power-off, restore it at boot. Two core
modes, decoupled by a snapshot file so waking survives a full power-off:

- **`hibernate`**: capture running sessions (cwd, session id, branch, launch
  flags, config dir, interactive vs background, summary) to the snapshot
  file. With `--all` it also captures the iTerm2 window/tab/split-pane
  layout. `--dry-run` previews the table.
- **`wake`**: reopen and resume every session in the snapshot file, each in
  its original directory with its original flags and config dir. In iTerm2,
  each session goes back into its original pane of the rebuilt layout.
  Otherwise the best available terminal is used (tmux, Terminal.app, kitty,
  WezTerm, Alacritty, GNOME Terminal, Konsole, or printed commands).
  Background sessions restart with `claude --bg --resume`.

The CLI is `scripts/claude-hibernate.sh` in this directory (installed systems
have it on PATH as `claude-hibernate`).

## Recommended procedure

1. **Before shutdown:** run `hibernate --all` (or plain `hibernate` for just
   the current repo's worktrees). Confirm the reported count looks right —
   `hibernate --all --dry-run` first if unsure.
2. **After a reboot or crash:** run `list` to see which snapshot `wake` will
   use and why (plus the newest alternatives), `wake --dry-run` to eyeball
   the exact resume commands, then `wake`. By default `wake` uses the
   newest snapshot. Only if every session in it is still running (an
   auto-snapshot ran after the others died) does it fall back to the
   snapshot saved before they died: `pre-drop.json` after a crash in this
   boot, `prev-boot.json` after an unplanned reboot. It warns, with times
   and counts, when the snapshot it uses is older than the newest one;
   `--from` picks explicitly.
3. If anything looks off at any point: `doctor` pinpoints what's broken
   (detection, transcript layout, launcher, state dir) as ok/warn/FAIL lines.

## Command reference

```bash
claude-hibernate hibernate [--all|--repo|--here] [--dry-run] [--quiet]
claude-hibernate wake [--dry-run] [--fork] [--live] [--launcher <name>]
                      [--no-layout] [--no-bg]
                      [--from current|pre-drop|prev-boot|PATH]
                      [--profile <claude-as profile>]
claude-hibernate list [--live] [--from ...]
claude-hibernate iterm setup|status
claude-hibernate doctor
claude-hibernate hooks install|uninstall|status
claude-hibernate auto enable [--interval <min>] | disable | status
```

Key semantics:

- **Scope**: `--repo` (default) = all worktrees of the current repo; `--here`
  = under `$PWD`; `--all` = whole machine.
- **`wake` duplicate guard**: sessions still running are skipped (waking them
  would attach two processes to one session id); `--fork` resumes with
  `--fork-session` (fresh ids) and bypasses the guard.
- **`wake --live`** sources currently-RUNNING sessions instead of the
  snapshot; it refuses to run without `--dry-run` or `--fork` for the same
  duplicate-session reason.
- **`hooks install`** registers SessionStart/SessionEnd hooks in Claude Code
  settings so session ids are exact (recorded by Claude itself) instead of
  heuristic. Idempotent; preserves existing user hooks; `hooks uninstall`
  reverts cleanly.
- **`auto enable`** installs a launchd/systemd/cron job snapshotting
  `--all --quiet` every 10 minutes (configurable), so a forgotten hibernate
  or power loss costs at most one interval.

## How detection works (when explaining to the user)

Primary source: Claude Code's own session registry,
`<config>/sessions/<pid>.json`, read from `~/.claude` and every sibling
profile dir (`~/.claude-<name>`). It gives the exact current session id,
cwd, and kind (`interactive` or `bg`). `SRC` = `registry`.

Fallback for older Claude Code: four process-classification rules
(claude-named comm; version-named binary with claude in its path;
version-named process whose cwd maps to a `~/.claude/projects/` dir;
claude-leading args). Ids then come from hook records, then
`--session-id`/`--resume <uuid>` in args (ignored with `--fork-session`),
then the newest-transcript heuristic.

## Caveats

- **Unsupported surface**: transcript internals can change on any Claude Code
  release. Hooks-tracked sessions don't depend on them; heuristic detection
  does. After Claude Code upgrades, re-verify with `doctor` and
  `hibernate --all --dry-run`.
- The newest-transcript heuristic is only ambiguous when several untracked
  sessions share one directory.
- Flag capture reads process args, which Linux Claude rewrites — on Linux,
  launch flags come back only for hook-tracked sessions.
- Respects `CLAUDE_CONFIG_DIR`, `CLAUDE_HIBERNATE_STATE_DIR`,
  `CLAUDE_HIBERNATE_FILE`, and `CLAUDE_HIBERNATE_LAUNCHER` overrides.
