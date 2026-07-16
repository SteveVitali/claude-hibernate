# claude-hibernate

Hibernate your running Claude Code sessions before shutdown; wake them after
reboot.

Claude Code does not record which sessions are currently running — a machine
shutdown kills every session process, and after reboot you're left
reconstructing what was open where. `claude-hibernate` is OS hibernation for
those sessions: write the running set to disk before power-off, restore it at
boot. Two modes, decoupled by a snapshot file so waking survives a full
power-off:

- **`hibernate`** — detect every running `claude` process, resolve each to its
  working directory, git branch, and newest transcript, and capture the set to
  a snapshot file.
- **`wake`** — reopen every snapshotted session, resumed in its original
  directory: a 2-column pane grid in a new iTerm2 window, Terminal.app tabs as
  fallback, or printed commands to paste anywhere.

## Install

```bash
git clone https://github.com/SteveVitali/claude-hibernate.git ~/claude-hibernate
```

Use it directly as a CLI:

```bash
~/claude-hibernate/scripts/claude-hibernate.sh hibernate
```

Or as an [Agent Skill](https://agentskills.io) — the repo root doubles as a
skill directory (`SKILL.md`), so Claude Code can drive it conversationally:

```bash
ln -s ~/claude-hibernate ~/.claude/skills/claude-hibernate
```

Then: *"hibernate my sessions"* / *"wake my sessions"* in any conversation.

## Usage

```bash
# --- Before shutdown ---
scripts/claude-hibernate.sh hibernate            # this repo's worktrees (default)
scripts/claude-hibernate.sh hibernate --all      # every Claude session on the machine
scripts/claude-hibernate.sh hibernate --here     # sessions under $PWD only
scripts/claude-hibernate.sh hibernate --dry-run  # preview table; writes nothing

# --- After reboot ---
scripts/claude-hibernate.sh wake             # opens a pane per session, resuming each
scripts/claude-hibernate.sh wake --dry-run   # just print the resume commands first
scripts/claude-hibernate.sh wake --fork      # resume with --fork-session (new ids)

# --- Source LIVE sessions instead of the snapshot file ---
scripts/claude-hibernate.sh wake --live --dry-run  # paste-able `cd ... && claude --resume ...` lines
scripts/claude-hibernate.sh wake --live --fork     # open forked duplicates of running sessions
```

Snapshot file: `${XDG_STATE_HOME:-~/.local/state}/claude-hibernate.json`
(override with `CLAUDE_HIBERNATE_FILE`; one `.prev` backup generation is kept).

## How it works

Three signals, cross-referenced:

1. **Live processes** — `pgrep -x claude` (on macOS/BSD this auto-excludes the
   session you are typing in).
2. **Working directory** — `lsof -p <pid> -d cwd` maps each process to its cwd.
3. **Transcript** — the newest `.jsonl` in the matching
   `~/.claude/projects/<mangled-cwd>/` folder is that process's session; when
   several sessions share a directory, the N newest transcripts map to the N
   processes there.

`hibernate` records this to the snapshot file; `wake` reads *only* the file
(the live processes are gone by then — except with `--live`, which re-runs the
detection instead).

## Caveats

- **Unsupported surface**: Anthropic documents the transcript format as
  internal and subject to change on any release. This tool touches it as
  lightly as possible (filenames for session ids, best-effort first-line
  summary), but a Claude Code update can still break detection — re-verify
  with `hibernate --dry-run` after upgrades.
- Waking while the original sessions are still running attaches two `claude`
  processes to the same session id — pass `--fork` (and `wake --live` refuses
  to run without `--dry-run` or `--fork` for exactly this reason).
- The pane/tab automation is macOS-only (iTerm2/Terminal via `osascript`);
  `wake --dry-run` prints portable commands everywhere else.
- Requires `bash` 3.2+, `python3`, and standard Unix tools.

See [`SKILL.md`](SKILL.md) for the full procedure and
[`scripts/claude-hibernate.sh --help`](scripts/claude-hibernate.sh) for
complete flag documentation.

## Related

Extracted from [agent-skills](https://github.com/SteveVitali/agent-skills),
a collection of research-grounded, harness-agnostic process skills for AI
coding agents — this tool is Claude Code-specific by nature, so it lives on
its own.

## License

[MIT](LICENSE)
