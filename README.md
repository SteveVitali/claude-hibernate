# claude-hibernate

[![CI](https://github.com/SteveVitali/claude-hibernate/actions/workflows/ci.yml/badge.svg)](https://github.com/SteveVitali/claude-hibernate/actions/workflows/ci.yml)

Hibernate your running Claude Code sessions before shutdown; wake them after
reboot.

Claude Code does not record which sessions are currently running — a machine
shutdown kills every session process, and after reboot you're left
reconstructing what was open where. `claude-hibernate` is OS hibernation for
those sessions: write the running set to disk before power-off, restore it at
boot.

```
$ claude-hibernate hibernate --all
Hibernated 8 session(s) (scope=all) to ~/.local/state/claude-hibernate/snapshot.json

  ... reboot ...

$ claude-hibernate wake
Restoring the captured iTerm2 layout...
Rebuilt 1 window(s), 14 pane(s) via the iTerm2 Python API.
Restarted 12 of 12 background session(s) (claude agents lists them).
```

Each session comes back **in its original directory, on its original session
id, with its original launch flags** (`--model`,
`--dangerously-skip-permissions`, ...) and **its original account/config dir**.
In iTerm2 it also returns **in its original pane**: the same windows, tabs and
split layout, at the same sizes. Background (`claude --bg`) sessions go back
to the background.

![claude-hibernate demo: hibernate, list, wake --dry-run](docs/demo.gif)

**Why not just `claude --continue`?** It resumes only the *most recent* session per
directory — so it can't bring back the dozen sessions you had spread across a dozen
repos, and it can't disambiguate several concurrent sessions in one worktree. `wake`
restores *all* of them, unattended, each on its own id ([more in the FAQ](#faq)).

## Install

**Homebrew** (via tap):

```bash
brew install SteveVitali/tap/claude-hibernate
```

**curl:**

```bash
curl -fsSL https://raw.githubusercontent.com/SteveVitali/claude-hibernate/main/install.sh | bash
```

**Manual** — it's one self-contained bash script:

```bash
git clone https://github.com/SteveVitali/claude-hibernate.git
cp claude-hibernate/scripts/claude-hibernate.sh ~/.local/bin/claude-hibernate
```

Requires `bash` 3.2+ (macOS system bash works), `python3`, and standard Unix
tools. Then:

```bash
claude-hibernate doctor   # verify your environment end-to-end
```

## Quick start

```bash
# --- Before shutdown ---
claude-hibernate hibernate --all       # capture every session on the machine
claude-hibernate hibernate             # ... or just this repo's worktrees
claude-hibernate hibernate --dry-run   # preview the table; writes nothing

# --- After reboot (or a crash) ---
claude-hibernate list                  # which snapshot wake will use, and why
claude-hibernate wake --dry-run        # print the resume commands first
claude-hibernate wake                  # reopen + resume everything

# --- Optional: set and forget ---
claude-hibernate auto enable           # snapshot every 10 min, forever
claude-hibernate iterm setup           # iTerm2: capture + restore exact pane layouts
```

## Commands

| Command | What it does |
|---|---|
| `hibernate` | Capture running sessions to the snapshot file |
| `wake` | Reopen + resume every snapshotted session |
| `list` | Show the snapshot (`--live`: currently-running sessions) |
| `doctor` | Verify environment assumptions; `ok`/`warn`/`FAIL` per check |
| `hooks install\|uninstall\|status` | Exact session tracking via Claude Code hooks |
| `auto enable\|disable\|status` | Periodic auto-snapshot (launchd/systemd/cron) |
| `iterm setup\|status` | Install/check the iTerm2 Python API runtime used for exact layouts |

Scope flags (`hibernate`, `list --live`, `wake --live`): `--repo` (current
repo's worktrees, default), `--here` (`$PWD` only), `--all` (whole machine).

Wake flags: `--dry-run` (print commands), `--fork` (resume with
`--fork-session`, fresh ids), `--live` (source running sessions instead of the
snapshot), `--launcher <name>` (force a terminal backend), `--no-layout`
(plain grid instead of the captured layout), `--no-bg` (leave background
sessions stopped), `--from current|pre-drop|prev-boot|PATH` (which snapshot;
[default](#auto-snapshot)), `--profile <name>` (resume everything under one
claude-as profile), `--quiet`.

## How detection works

**Claude Code's session registry (exact).** Claude Code 2.1.x keeps a record
per running session in `<config>/sessions/<pid>.json`: the pid, the session's
*current* id (it follows `/clear`, `/resume` and `--fork-session`), cwd, kind
(`interactive` or `bg`) and name. `claude-hibernate` reads it from every config
dir: `$CLAUDE_CONFIG_DIR` (default `~/.claude`), its sibling profile dirs
(`~/.claude-<name>`, the layout `claude-as` and similar multi-account wrappers
use), and any in `CLAUDE_HIBERNATE_CONFIG_DIRS`. Records are checked against
the live process table (pid alive, same start time), so stale files and
recycled pids are ignored. Headless SDK / `claude -p` children are skipped.
The `SRC` column shows `registry`.

**Process heuristics (fallback for older Claude Code).** Finding running
sessions from the process table alone is tricky: `pgrep -x claude` misses
most real installs. The process is named after the *version* (e.g.
`2.1.202`) for native installs, and on Linux Claude rewrites both the process
name and command line. Four classification rules apply:

1. **Name**: the process basenames to `claude` (Homebrew/npm on macOS).
2. **Binary path**: a version-shaped name whose executable path contains
   `claude` (native installer).
3. **Project correlation**: a version-shaped name whose working directory
   maps to a real `~/.claude/projects/<mangled-cwd>` directory.
4. **Args**: the command line starts with `claude`.

Background infrastructure (`claude daemon`, `--bg-pty-host`/`--bg-spare`
helpers, the Claude-in-Chrome `--chrome-native-host`) is excluded. Ids then
resolve by precedence: optional hook records (`hooks install`), then
`--session-id <uuid>` or `--resume <uuid>` in the args (not with
`--fork-session`, which runs on a new id), then the newest unclaimed
transcript in that directory (`heuristic`).

`hibernate` records all of it to the snapshot; `wake` reads only the snapshot
(the processes are gone by then).

### Multiple accounts (claude-as)

The config dir a session was running under is recorded with it. With
transcripts shared across profiles, that live registry entry is the only
reliable record of which account a session belongs to. On wake:

- a session from a [claude-as](https://github.com/SteveVitali/claude-as)
  profile (`~/.claude-<name>` containing `.claude-as`) resumes through
  claude-as: `claude-as <name> --resume <id>` (or `--bg --resume` for
  background sessions). It gets claude-as's permission hook for shared
  `projects/`, `CLAUDE_AS_PROFILE`, and the exact config path its Keychain
  login is keyed to;
- a session from any other non-default config dir gets
  `CLAUDE_CONFIG_DIR=<dir> claude --resume <id>`;
- `wake --profile <name>` resumes *every* session under one claude-as
  profile instead, e.g. when an account is rate-limited. This needs
  transcripts visible to that profile (shared `projects/` or `claude-as
  import`).

## Terminal layouts (iTerm2)

`hibernate --all` (which is what `auto` runs) also records every iTerm2
window: its frame, whether it is full screen, its tabs, and each tab's exact
split tree with every pane's size, profile and font. Each pane is matched to
the Claude session running in it by tty. A pane running something else
records its cwd and foreground command.

`wake` rebuilds those windows and resumes each session in its own pane. The
other panes get their cwd back and their previous command **typed but not
run** (press Enter to start it again). Sessions that had no pane in the
captured layout (e.g. they ran in another terminal) open in an extra grid
window.

Reading the split tree needs iTerm2's Python API (AppleScript only exposes a
flat pane list, which can't tell a 2x2 grid split by columns from one split
by rows):

```bash
claude-hibernate iterm setup    # private venv with the `iterm2` package
claude-hibernate iterm status   # checks the API server + a live capture
```

Also enable iTerm2 › Settings › General › Magic › *Enable Python API*. If the
runtime is missing at wake time, an already-captured layout is rebuilt via
AppleScript (same tree, default pane sizes). Other terminals keep the
per-session behavior described next.

## Terminal launchers

`wake` auto-detects your terminal, or force one with `--launcher` /
`CLAUDE_HIBERNATE_LAUNCHER`:

| Launcher | Platform | Behavior |
|---|---|---|
| `tmux` | anywhere | Windows in your current session, or a detached `claude-wake` session |
| `iterm2` | macOS | The captured windows/tabs/split layout ([above](#terminal-layouts-iterm2)); otherwise a 2-column pane grid in one new window |
| `terminal` | macOS | One Terminal.app window per session |
| `kitty` / `wezterm` / `alacritty` | any | OS windows / native tabs per session |
| `gnome-terminal` / `konsole` | Linux | Tabs per session |
| `print` | anywhere | Just prints the `cd … && claude --resume …` commands |

Inside tmux, tmux always wins. Everything falls back to `print` — wake never
strands you.

## Auto-snapshot

```bash
claude-hibernate auto enable              # every 10 minutes
claude-hibernate auto enable --interval 5
claude-hibernate auto status
claude-hibernate auto disable
```

Installs a launchd agent (macOS), systemd user timer, or crontab entry
(Linux) running `hibernate --all --quiet`. Snapshots are cheap, atomic, and
keep 10 timestamped generations in `history/`, so even an unplanned power
loss costs you at most the last interval.

Snapshots are crash- and reboot-aware. Before a snapshot replaces
`snapshot.json`, the old one is saved when the new capture shows that its
sessions died:

- as `prev-boot.json` when it was taken in an earlier boot (an unplanned
  restart);
- as `pre-drop.json` when, in the same boot, at least half of its sessions
  (and at least two) are gone (a crash or a memory event). If sessions die in
  waves, the snapshot from before the first wave is kept until it is woken.

So an auto-snapshot that runs after your sessions died can't overwrite them.

`wake` uses the **newest** snapshot by default. Only when every session in
it is still running (so it was taken after the others died) does it fall back
to the newer of `pre-drop.json` and `prev-boot.json` that still has sessions
to wake. A fallback is used once: after you wake it, or any newer snapshot,
the newest snapshot is used again. `list` and `wake --dry-run` show which
snapshot was chosen and why, followed by the newest alternatives (time,
session count, how many would wake, path). When the snapshot wake uses is
more than 30 minutes older than the newest one, it prints a warning with both
times and counts. `--from current|pre-drop|prev-boot|PATH` picks one
explicitly.

A boot is identified by macOS's `kern.bootsessionuuid` (Linux:
`/proc/sys/kernel/random/boot_id`). Version 1.1 recorded `kern.boottime`
seconds instead. That value shifts by a second or so within one boot when
macOS corrects the clock, so v1.1 snapshots count as the same boot when they
are within 120 s of the current boot time.

## State layout

```
${XDG_STATE_HOME:-~/.local/state}/claude-hibernate/
├── snapshot.json    # current snapshot (schema 3, atomic writes)
├── prev-boot.json   # last snapshot of the previous boot (see Auto-snapshot)
├── pre-drop.json    # last snapshot before most sessions died in this boot
├── woken.json       # which snapshot was last woken
├── history/         # last 10 timestamped snapshots
└── live/            # hook-maintained per-pid session records (optional)

${XDG_DATA_HOME:-~/.local/share}/claude-hibernate/venv   # `iterm setup` runtime
```

Overrides: `CLAUDE_HIBERNATE_STATE_DIR`, `CLAUDE_HIBERNATE_FILE`,
`CLAUDE_CONFIG_DIR`, `CLAUDE_HIBERNATE_HISTORY_KEEP`. A legacy v0 snapshot
(`~/.local/state/claude-hibernate.json`) is still read if no new-style
snapshot exists.

## Using as an Agent Skill

The repo doubles as a [skill directory](https://agentskills.io) (`SKILL.md`),
so Claude Code can drive it conversationally:

```bash
ln -s /path/to/claude-hibernate ~/.claude/skills/claude-hibernate
```

Then: *"hibernate my sessions"* / *"wake my sessions"* in any conversation.

## Related projects

| | needs tmux? | needs pre-setup? | rescues already-running sessions? | exact session ids? | platforms |
|---|---|---|---|---|---|
| **claude-hibernate** | no | no | **yes** | yes (Claude Code's session registry; heuristic on old versions) | macOS + Linux, 9 terminal backends; exact iTerm2 layouts |
| [tmux-resurrect](https://github.com/tmux-plugins/tmux-resurrect) / [continuum](https://github.com/tmux-plugins/tmux-continuum) | yes | yes (plugin) | no | n/a (restores panes, not Claude sessions) | anywhere tmux runs |
| tmux-assistant-resurrect | yes | yes (plugin) | no | yes (parses pane content) | tmux only |
| agent-resume-style wrappers | no | yes (must launch claude through the wrapper) | no | yes | varies |

If you already live entirely inside tmux with resurrect/continuum configured,
a tmux-centric tool restores your whole tmux layout and is a good fit. Pair it
with `claude --continue` per pane. `claude-hibernate` is for everyone else:
no wrapper, no plugin, works on sessions that are *already running* when you
first install it.

## FAQ

**Why not just `claude --continue`?** It resumes only the most recent session
*per directory*, you must remember which directories were live, and it can't
disambiguate N concurrent sessions in one worktree. `wake` restores all of
them, unattended.

**Will this break when Claude Code updates?** Possibly. The session registry
and transcript internals are unsupported surfaces. That's why `doctor` exists
(it reports whether the registry is found), why registry-tracked sessions
bypass the heuristics entirely, and why every heuristic degrades soft (empty
summary, `heuristic` source tag) rather than failing. Run `doctor` after
upgrading Claude Code.

**macOS asked me to allow Automation on first wake.** That's the one-time
osascript → iTerm2/Terminal permission prompt; approve it and wake proceeds.

**Why bash?** Zero-install portability: one file, runs on the macOS system
bash (3.2) and any Linux, with python3 only for JSON.

**Does hibernate stop the sessions?** No — it's a snapshot, not a freeze.
Your shutdown kills the processes; the snapshot is what lets `wake` bring
them back.

**What about Codex / other agents?** Out of scope for 1.0 — see Roadmap.

## Roadmap

Candidates for later: exact layout restore for tmux (`window_layout`
strings), WezTerm (`wezterm cli list` pane geometry) and kitty (`kitty @ ls`).
Today these get the per-session behavior. Also: Ghostty automation (not
scriptable yet; use tmux inside Ghostty), Codex/other-agent support, and
Windows/WSL.

## Caveats

- **Unsupported surface**: Anthropic documents transcript internals as subject
  to change on any release. This tool touches them minimally (filenames for
  session ids, best-effort summaries), and `hooks install` avoids the
  heuristics entirely — but a Claude Code update can still break detection.
  `claude-hibernate doctor` after upgrades tells you exactly what still works.
- Waking while the original sessions still run would attach two processes to
  one session id — `wake` detects this and skips those sessions (`--fork`
  overrides by branching to fresh ids).
- Flag capture reads process args, which Linux Claude rewrites — on Linux,
  flags come back only for sessions tracked via hooks.
- If macOS reopens iTerm2's old windows at login, they come back as plain
  shells; `wake` opens the restored layout in a new window, so close the old
  ones.
- Background sessions are resumed in their original directory, which Claude
  Code must trust (it does if a session ever ran there).

## Uninstall

```bash
claude-hibernate auto disable     # remove launchd/systemd/cron job, if enabled
claude-hibernate hooks uninstall  # remove Claude Code hooks, if installed
rm -rf ~/.local/share/claude-hibernate         # iterm setup venv
rm -f ~/.local/bin/claude-hibernate            # or: brew uninstall claude-hibernate
rm -rf ~/.local/state/claude-hibernate         # snapshots + history
```

## Development

```bash
shellcheck -x scripts/claude-hibernate.sh   # lint
bats tests/                                 # 65 tests, fully isolated
```

See [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/SPEC.md](docs/SPEC.md) for
architecture and design decisions, and [RELEASING.md](RELEASING.md) for the
release process.

## Related

Extracted from [agent-skills](https://github.com/SteveVitali/agent-skills),
a collection of research-grounded, harness-agnostic process skills for AI
coding agents — this tool is Claude Code-specific by nature, so it lives on
its own.

## License

[MIT](LICENSE)
