# claude-hibernate v1.0 — Design & Implementation Spec

Status: **authoritative** — this document is the contract for the v1.0 implementation.
Scope: everything required to take the current single-commit prototype to a public-ready
open-source release. Derived from a first-principles review + competitive research
(2026-07-16). Base commit: `3565000`.

---

## 0. Context & goals

`claude-hibernate` snapshots the set of *running* Claude Code sessions before a shutdown
(`hibernate`) and reopens/resumes them after reboot (`wake`). The prototype works on the
author's machine (macOS, Homebrew-installed Claude Code, iTerm2) but has correctness and
portability gaps that will dominate community reception if shipped as-is.

### Goals (v1.0)

1. **Detection that works for every install method and OS** (the prototype's `pgrep -x
   claude` finds zero sessions for native-installer users and on Linux).
2. **Cross-platform wake** via a launcher abstraction — tmux first (macOS + Linux +
   headless/SSH), plus iTerm2, Terminal.app, kitty, WezTerm, Alacritty, GNOME Terminal,
   Konsole, and a portable `print` fallback.
3. **Exact session tracking (opt-in)** via Claude Code `SessionStart`/`SessionEnd` hooks,
   with the zero-setup heuristic as fallback.
4. **Auto-snapshot ("continuum mode")** so users don't have to remember to run
   `hibernate` before shutdown.
5. **Operational credibility**: `list` and `doctor` subcommands, duplicate-wake guard,
   flag capture/replay, atomic writes, snapshot history.
6. **Distribution & trust**: shellcheck-clean, bats test suite, GitHub Actions CI,
   curl installer, Homebrew formula, rewritten README with prior-art comparison, demo
   tape, CHANGELOG, CONTRIBUTING.

### Non-goals (v1.0) — explicitly out of scope

- Interactive selection on wake (`--select` / fzf), wake layout options
  (`--layout grid|tabs|windows`), max-panes-per-window.
- Warp Launch Configuration emitter; Ghostty backend (no scripting API yet — document
  tmux-inside-Ghostty as the path).
- Multi-agent support (Codex / opencode / Gemini CLI) — stays Claude-specific; the
  detection/launcher seams should not *preclude* it, but no plugin machinery is built.
- `hibernate --kill` (graceful termination of live sessions).
- Windows native support (WSL users get tmux/print).
- Actually recording the demo GIF (a `vhs` tape is committed; recording is manual).
- Publishing the Homebrew tap as a separate repo, tagging releases, pushing to origin.

These MUST appear in the README roadmap and MUST NOT be implemented (scope creep is a
spec violation).

### Identity constraints (invariant)

- **Single file**: all runtime logic lives in `scripts/claude-hibernate.sh`.
- **Bash 3.2 compatible** (macOS system bash): no arrays-of-arrays, no `declare -A`, no
  `${var,,}`, no `mapfile`.
- **Dependencies**: bash ≥ 3.2, `python3`, standard Unix tools (`ps`, `sed`, `awk`,
  `mktemp`); `lsof` on macOS only; `osascript`/`tmux`/terminal CLIs only for the
  launcher actually used. No jq requirement.
- **Honest about the unsupported surface**: transcript formats are internal to Claude
  Code; every parse degrades gracefully to empty strings; `doctor` verifies assumptions.

---

## 1. CLI surface (v1.0)

```
claude-hibernate <command> [options]

Commands:
  hibernate   Capture running Claude Code sessions to the snapshot file
  wake        Reopen + resume sessions from the snapshot file
  list        Show the snapshot (or currently-running sessions with --live)
  doctor      Verify environment assumptions; report ✓/✗ per check
  hooks       install | uninstall | status   — exact session tracking via CC hooks
  auto        enable | disable | status      — periodic auto-snapshot
  help        Print usage (also -h/--help)
  version     Print version (also --version)

Scope options (hibernate, list --live, wake --live):
  --repo      Sessions in the current git repo's worktrees (default)
  --here      Sessions under $PWD only
  --all       Every Claude session on the machine

Common options:
  --dry-run   Preview without side effects
  --quiet     Suppress non-error output (for cron/launchd)

wake options:
  --fork      Resume with --fork-session (fresh session ids; also bypasses the
              duplicate-session guard)
  --live      Source currently-running sessions instead of the snapshot file
              (requires --dry-run or --fork, as before)
  --launcher <auto|tmux|iterm2|terminal|kitty|wezterm|alacritty|gnome-terminal|konsole|print>

auto options:
  --interval <minutes>   Snapshot period (default 10)
  --scope <repo|here|all>  Scope for the periodic snapshot (default all)

hidden (internal) commands:
  _hook-session-start    Invoked by the Claude Code SessionStart hook (stdin: JSON)
  _hook-session-end      Invoked by the Claude Code SessionEnd hook (stdin: JSON)
```

Argument parsing rules:

- First non-flag argument is the command. Unknown arguments → usage error, exit 2.
- `hibernate`/`wake` with no valid command → usage, exit 2 (unchanged).
- `--help` works both bare and after a command.
- Replace the current help implementation (`sed` over the file header) with an explicit
  `usage()` heredoc function. The file header comment shrinks to a short pointer; the
  full documentation lives in `usage()` and README.

Environment variables (all honored everywhere):

| Var | Meaning | Default |
|---|---|---|
| `CLAUDE_CONFIG_DIR` | Claude Code config dir | `~/.claude` |
| `CLAUDE_HIBERNATE_STATE_DIR` | State dir | `${XDG_STATE_HOME:-~/.local/state}/claude-hibernate` |
| `CLAUDE_HIBERNATE_FILE` | Snapshot file path (overrides STATE_DIR/snapshot.json) | — |
| `CLAUDE_HIBERNATE_LAUNCHER` | Default launcher | `auto` |
| `CLAUDE_HIBERNATE_HISTORY_KEEP` | History generations to keep | `10` |
| `CLAUDE_HIBERNATE_OSA_CMD` | Command to execute AppleScript (test seam) | `/usr/bin/osascript` |
| `CLAUDE_HIBERNATE_LAUNCHD_DIR` | LaunchAgents dir (test seam) | `~/Library/LaunchAgents` |
| `CLAUDE_HIBERNATE_SYSTEMD_DIR` | systemd user-unit dir (test seam) | `~/.config/systemd/user` |

Exit codes: `0` success (including "nothing to do"), `1` operational failure (no
snapshot, doctor failures), `2` usage error / refused operation (e.g. plain
`wake --live`).

---

## 2. State layout & snapshot schema

### 2.1 State directory

```
$STATE_DIR/                     (default ~/.local/state/claude-hibernate/)
  snapshot.json                 canonical snapshot ("the hibernation image")
  history/
    snapshot_<UTC yyyymmddTHHMMSSZ>.json     one per successful hibernate
  live/
    <pid>.json                  hook-maintained records of live sessions
```

- `CLAUDE_HIBERNATE_FILE`, when set, overrides the **snapshot file path only**
  (history and live stay under `$STATE_DIR`). This preserves the documented v0 override.
- **Legacy migration**: v0 wrote `~/.local/state/claude-hibernate.json`. If the new
  snapshot path does not exist but the legacy file does, `wake`/`list` read the legacy
  file (with a one-line notice). `hibernate` always writes the new path. No automatic
  deletion of the legacy file. The `.prev` mechanism is **removed**, superseded by
  `history/`.

### 2.2 Snapshot schema (v2)

```json
{
  "schema": 2,
  "tool_version": "1.0.0",
  "snapshot_at": "2026-07-16T20:30:00-04:00",
  "scope": "all",
  "trigger": "manual",              // "manual" | "auto"
  "count": 2,
  "sessions": [
    {
      "session_id": "5d96ab21-…",
      "cwd": "/Users/x/proj",
      "branch": "main",             // "" when not a git dir
      "summary": "Fix flaky test",  // best-effort, "" when unknown
      "flags": ["--dangerously-skip-permissions"],   // replayable launch flags
      "pid": 7866,                  // informational; stale after reboot
      "source": "hook"              // "hook" | "heuristic"
    }
  ]
}
```

- **Writes are atomic**: write to `mktemp` in the same directory, then `mv` over.
- **Reader accepts schema 1** (the v0 format: no `schema`, sessions lacking
  `flags`/`pid`/`source`) — missing fields default to `[]`/absent.
- After writing `snapshot.json`, copy it to `history/snapshot_<ts>.json` and prune the
  history dir to the newest `$CLAUDE_HIBERNATE_HISTORY_KEEP` files.

### 2.3 Live-record schema (hook-maintained)

`$STATE_DIR/live/<claude-pid>.json`:

```json
{
  "pid": 7866,
  "session_id": "5d96ab21-…",
  "cwd": "/Users/x/proj",
  "transcript_path": "/Users/x/.claude/projects/-Users-x-proj/5d96ab21-….jsonl",
  "updated_at": "2026-07-16T20:30:00-04:00"
}
```

- Written by `_hook-session-start` on every SessionStart (startup, resume, `/clear`,
  compaction — i.e. every session-id rotation), keyed by the hook process's `$PPID`
  (the `claude` process).
- Deleted by `_hook-session-end`.
- **Pruned opportunistically**: every `hibernate`/`list`/`wake` run deletes records
  whose `pid` fails `kill -0` (handles SIGKILL/crash where SessionEnd never fired).
- Hook handlers must **never** fail the parent: both exit 0 unconditionally, tolerate
  malformed/absent stdin, and create `live/` on demand.

---

## 3. Session detection (the core rewrite)

### 3.1 Why the v0 approach is wrong

`pgrep -x claude` only matches when the OS-level process name is exactly `claude`:

- **Native installer** (`curl … claude.ai/install.sh`, Anthropic's recommended method):
  the binary is `~/.local/share/claude/versions/<X.Y.Z>` — the process name is the
  version string (anthropics/claude-code#12433).
- **Linux (all installs)**: Claude Code sets `process.title` to its version string,
  which rewrites `/proc/<pid>/comm` and `/proc/<pid>/cmdline` (anthropics/claude-code#49852).
- BSD `pgrep` excludes its own ancestors (so the invoking session is skipped) but Linux
  `pgrep` does not — the tool would snapshot its own session on Linux.

### 3.2 New algorithm — `collect_running`

**Step 1 — enumerate + classify candidate PIDs.** One `ps` pass:

```bash
ps -axww -o pid=,comm=,args=
```

A PID is classified as a Claude Code session process when ANY rule matches:

- **Rule A (name)**: `basename(comm)` == `claude`. Covers macOS Homebrew/npm installs
  (macOS `ps -o comm` reports the executable path; basename it).
- **Rule B (versioned binary)**: `basename(comm)` matches `^[0-9][0-9.]*$` AND
  (`comm` contains `claude` — covers macOS native install where comm is the full
  versioned path — OR the PID's *exe* resolves into a Claude install: on Linux,
  `readlink /proc/<pid>/exe` contains `claude`).
- **Rule C (cwd correlation)**: `basename(comm)` matches `^[0-9][0-9.]*$` AND the PID's
  cwd (step 2) mangles to an existing directory under `$PROJECTS_DIR`. Covers Linux
  npm installs where the exe is `node` and both comm and cmdline were rewritten to the
  version string. (Applied after step 2; acceptable false-positive risk is documented.)
- **Rule D (args)**: first token of `args`, basenamed, == `claude`. Belt-and-suspenders
  for platforms that don't rewrite argv.

**Step 2 — self-exclusion.** Build the ancestor PID chain of `$$` by walking
`ps -o ppid= -p <pid>` up to init, and exclude every ancestor (plus `$$` itself) from
the candidate set. This is portable (works on Linux, unlike relying on BSD pgrep
behavior) and prevents a session from snapshotting itself when the skill runs inside
Claude Code.

**Step 2b — infrastructure exclusion.** Since Claude Code 2.1.x a session spins up a
background helper tree that shares the `claude` process name and thus passes Rule A/B,
but represents no user session:

- `claude daemon run …` — the session daemon (parented to `launchd`/`init`, cwd is
  arbitrary, so the newest-transcript heuristic would stamp it with whatever session id
  is freshest in that dir — the observed false positive).
- `… --bg-pty-host …` / `… --bg-spare …` — pty-host and spare/claim helpers it forks.
- The session subprocess a `--bg-pty-host` helper forks carries an ordinary session
  cmdline and **no marker of its own**, so it is excluded by *ancestry*: any PID with a
  daemon/`--bg-*` process anywhere in its ancestor chain is dropped.

Detection matches the `daemon` **subcommand token** (2nd argv token) and the internal
`--bg-*` flags — none of which can appear from a user prompt — so real sessions
(descended from a login shell, never the daemon) are never excluded. See T5b.

**Step 3 — cwd resolution.** Per candidate PID:
- Linux: `readlink /proc/<pid>/cwd`
- macOS/BSD: `lsof -a -p <pid> -d cwd -Fn` (as v0)
PIDs whose cwd cannot be resolved are dropped. Scope filtering (`--repo|--here|--all`)
applies to the resolved cwd (see §3.6).

**Step 4 — session-id resolution.** Per PID, first match wins:

1. **Hook record**: `live/<pid>.json` exists, its `pid` is alive, and its `cwd` matches
   the resolved cwd → use its `session_id`. `source="hook"`.
2. **Args**: `args` contains `--resume <uuid>` (uuid-shaped token: `8-4-4-4-12` hex)
   → that uuid. `source="heuristic"`.
3. **Newest-transcript heuristic** (v0 behavior, kept): the N processes sharing a cwd
   map to the N newest `.jsonl` transcripts in `$PROJECTS_DIR/<mangled-cwd>/` checking
   both layouts (`<project>/*.jsonl` and `<project>/sessions/*.jsonl`).
   `source="heuristic"`.

PIDs with no resolvable session id are dropped (with a stderr notice in non-quiet mode).

**Step 5 — metadata.** Per session: `branch` via `git -C <cwd> rev-parse
--abbrev-ref HEAD` (empty on failure); `summary` per §3.4; `flags` per §3.5.

Output format (internal): one record per line,
`pid|cwd|session_id|branch|source|flags_json|summary` — summary last since it's the
only field that may contain `|`-adjacent free text; the field count is fixed and
`split("|", 6)` is used on the Python side.

### 3.3 Path mangling

Unchanged behavior: every non-alphanumeric character of the absolute cwd becomes `-`
(`sed 's/[^a-zA-Z0-9]/-/g'`). **Fix the header comment** that wrongly says "each run of
non-alphanumeric chars" — the replacement is per-character, matching Claude Code.

### 3.4 Summary extraction (rewrite)

v0 read line 1 of the transcript and looked for a `summary` key — line 1 is typically a
`{"type":"mode"…}` record, so summaries were almost always empty. New approach
(python3 helper, streaming, first 250 lines, graceful on any error):

Priority: 1. first `{"type":"ai-title"}` record → `aiTitle` (Claude's own session
title); 2. last `{"type":"summary"}` record in the window → `summary`; 3. first
`{"type":"user"}` record → `message.content` flattened to text (string or
`[{type:"text",…}]` array). Truncate to 120 chars, strip newlines/pipes. Empty string
when nothing matches.

### 3.5 Flag capture & replay

From the classified PID's `args`, capture a **whitelist** of replayable launch flags:

- boolean: `--dangerously-skip-permissions`
- valued: `--model <v>`, `--permission-mode <v>`, `--settings <v>`, `--add-dir <v>`
  (repeatable)

Everything else (including `--resume`, `--continue`, `-p`, positional prompts) is
ignored. Captured flags are stored in the snapshot (`flags` array) and appended to the
resume command on wake, values shell-quoted. Best-effort: on platforms where argv was
rewritten, `flags` is simply empty. Never fail detection because of flag parsing.

### 3.6 Scope filtering — bug fix

`cwd_allowed` currently does `for p in $ALLOWED_PREFIXES` (IFS word-splitting) — breaks
for worktree paths containing spaces. Rewrite to iterate newline-delimited prefixes
with a `while IFS= read -r` loop. Semantics unchanged: allowed iff cwd == prefix or is
under `prefix/`.

---

## 4. Wake pipeline

### 4.1 Source resolution (unchanged semantics)

- Default: read the snapshot file (new path → legacy fallback per §2.1). Missing file →
  error, exit 1.
- `--live`: re-run detection instead; **refuses** without `--dry-run` or `--fork`
  (exit 2) — unchanged safety rail.
- Sessions whose `cwd` no longer exists are skipped with a stderr notice.

### 4.2 Duplicate-session guard (new)

Before launching (not in `--dry-run`, not in `--live` mode which is inherently
"already running"), run detection with scope `all` and build the set of live session
ids (hook records first, heuristics otherwise). Any snapshot session whose
`session_id` is currently live is **skipped** with a notice
(`already running — skipped (use --fork to duplicate)`). `--fork` disables the skip
(forking a live session is safe: fresh id, no dual-writer).

### 4.3 Resume command construction

Per session: `cd <cwd printf-%q-quoted> && claude --resume <sid> [flags…] [--fork-session]`.
Commands are NUL-delimited in a temp file (as v0). The session records (TSV:
`cwd \t sid \t flags`) are ALSO written to a parallel temp file so launchers that spawn
with a `--working-directory`-style flag can avoid the `cd` prefix.

### 4.4 Launcher abstraction (new)

```
resolve_launcher():
  1. --launcher flag, else $CLAUDE_HIBERNATE_LAUNCHER, if set and != auto → validate & use
  2. $TMUX set                          → tmux    (user is inside tmux — any platform)
  3. macOS:  iTerm2 app present         → iterm2
             kitty on PATH or app       → kitty
             wezterm on PATH            → wezterm
             alacritty on PATH          → alacritty
             Terminal.app present       → terminal
  4. Linux:  gnome-terminal on PATH     → gnome-terminal
             konsole on PATH            → konsole
             kitty on PATH              → kitty
             wezterm on PATH            → wezterm
             alacritty on PATH          → alacritty
             tmux on PATH               → tmux
  5. otherwise                          → print
```

An explicitly requested launcher that is unavailable → error, exit 1 (never silently
fall through). `print` prints the commands (newline-delimited) and exits 0 — it is both
the universal fallback and scriptable output.

Backends (each a `launch_<name>` function consuming the temp files):

| Backend | Mechanism | Grouping |
|---|---|---|
| `tmux` | inside tmux (`$TMUX`): `tmux new-window -c <cwd> -n <dirname> <cmd>` per session in the current session. Outside: `tmux new-session -d -s claude-wake[-N] -c <cwd> <cmd>` for the first, `new-window` for the rest; then print `tmux attach -t <name>`. Name collision → append `-2`, `-3`, … | one window per session |
| `iterm2` | v0's Python-generated AppleScript 2-column grid, unchanged, except the osascript binary comes from `$CLAUDE_HIBERNATE_OSA_CMD` (test seam) | pane grid in one window |
| `terminal` | `do script <cmd>` — **one window per session**. Docs/messages must say windows, not tabs (v0 mislabel; scripted tabs need System Events accessibility permissions — rejected) | window per session |
| `kitty` | macOS app: `open -na kitty.app --args --directory <cwd> <shell> -lc <resume-cmd>`; else `kitty --detach --directory <cwd> <shell> -lc <resume-cmd>` | OS window per session |
| `wezterm` | if `wezterm cli list` succeeds (mux running): `wezterm cli spawn --cwd <cwd> -- <shell> -lc <resume-cmd>` (tab in existing window); else `wezterm start --cwd <cwd> -- <shell> -lc <resume-cmd> &` | tabs, or window per session |
| `alacritty` | `alacritty msg create-window --working-directory <cwd> -e <shell> -lc <resume-cmd>`; on failure (no live instance): `alacritty --working-directory <cwd> -e <shell> -lc <resume-cmd> &` | window per session |
| `gnome-terminal` | `gnome-terminal --tab --working-directory=<cwd> -- <shell> -lc <resume-cmd>` | tabs |
| `konsole` | `konsole --new-tab --workdir <cwd> -e <shell> -lc <resume-cmd> &` | tabs |
| `print` | `tr '\0' '\n'` the command file | — |

`<shell>` = `${SHELL:-/bin/sh}`. `<resume-cmd>` for cwd-aware backends is
`claude --resume <sid> [flags]` (no `cd` prefix). Backends must not block the invoking
shell (background or detach GUI spawns).

---

## 5. Hooks (exact tracking, opt-in)

### 5.1 `hooks install`

Merges into `$CLAUDE_CONFIG_DIR/settings.json` (python3, JSON-safe, key order
preserved where possible):

```json
{
  "hooks": {
    "SessionStart": [ { "hooks": [ { "type": "command",
      "command": "<abs-path-to-script> _hook-session-start" } ] } ],
    "SessionEnd":   [ { "hooks": [ { "type": "command",
      "command": "<abs-path-to-script> _hook-session-end" } ] } ]
  }
}
```

- `<abs-path-to-script>` is the resolved absolute path of the running script.
- **Idempotent**: entries recognized by the substring `claude-hibernate` in `command`;
  install replaces any existing claude-hibernate entries rather than duplicating.
- Creates `settings.json` (`{}` base) if missing. Writes a one-time backup
  `settings.json.claude-hibernate-backup` **only if** no backup exists yet.
- Preserves all unrelated settings and any user hooks (appends to existing arrays).
- Prints: what was written, where, and a note that new sessions (or `/hooks` reload)
  pick it up.

### 5.2 `hooks uninstall`

Removes claude-hibernate entries (same recognition rule) from both arrays; removes
empty arrays/objects it leaves behind; leaves everything else untouched. Also removes
all `live/*.json` records. No-op with notice when nothing is installed.

### 5.3 `hooks status`

Reports: installed or not (per event), settings path, number of live records (after
pruning), and — when detection finds running sessions without live records — a hint
that those sessions predate the hook install.

### 5.4 Hook handlers

`_hook-session-start`: read stdin JSON `{session_id, cwd, transcript_path, …}`; write
`live/$PPID.json` atomically (schema §2.3). `_hook-session-end`: delete
`live/$PPID.json`. Both: create dirs on demand, swallow all errors, always exit 0,
never write to stdout (Claude Code interprets hook stdout).

---

## 6. Auto-snapshot ("continuum mode")

### 6.1 `auto enable [--interval <min>] [--scope <s>]`

- **macOS**: write `$CLAUDE_HIBERNATE_LAUNCHD_DIR/com.claude-hibernate.autosnapshot.plist`
  — a LaunchAgent with `ProgramArguments = [<abs-script>, hibernate, --<scope>,
  --quiet]`, `StartInterval = interval*60`, `RunAtLoad = false`, stdout/err to
  `$STATE_DIR/auto.log`. Then `launchctl unload <plist> 2>/dev/null; launchctl load
  <plist>`. Re-running `auto enable` rewrites + reloads (idempotent).
- **Linux, systemd available** (`systemctl --user` responds): write
  `claude-hibernate-auto.service` + `.timer` (OnUnitActiveSec=`<min>`min,
  OnBootSec=2min) into `$CLAUDE_HIBERNATE_SYSTEMD_DIR`, then `systemctl --user
  daemon-reload && systemctl --user enable --now claude-hibernate-auto.timer`.
- **Linux, no systemd**: install a crontab line `*/<min> * * * * <abs-script>
  hibernate --<scope> --quiet # claude-hibernate-auto` (marker comment; replace any
  existing marked line; preserve the rest of the crontab).

Snapshots written by auto mode set `"trigger": "auto"`. Because scope `repo` is
meaningless from a daemon cwd, `auto enable --scope repo` is rejected (exit 2) —
allowed scopes: `all` (default), `here` is also rejected. (Rationale: the daemon has no
meaningful cwd; document it.)

### 6.2 `auto disable`

Reverses whichever mechanism is installed (unload+rm plist / disable+rm units / remove
marked crontab line). No-op with notice when nothing is installed.

### 6.3 `auto status`

Reports mechanism, installed/not, interval, target scope, last snapshot time + trigger
from `snapshot.json` if present.

### 6.4 `--quiet`

Suppresses all non-error stdout in `hibernate` (and is accepted, ignored-if-irrelevant,
elsewhere). Errors still go to stderr.

---

## 7. `list` and `doctor`

### 7.1 `list`

- `list` (default): read snapshot (with legacy fallback), print header
  (`snapshot_at`, `scope`, `trigger`, count) + table: `CWD  SESSION ID  BRANCH  FLAGS
  SOURCE  SUMMARY` (cwd `~`-abbreviated). Missing snapshot → notice, exit 1.
- `list --live [scope]`: run detection and print the same table with a `PID` column
  (replaces the v0 `wake --live --dry-run` idiom for inspection; that idiom keeps
  working).

### 7.2 `doctor`

Checks (each prints `ok` / `warn` / `FAIL` + one-line detail; exit 0 iff no FAIL):

1. bash version ≥ 3.2; `python3` on PATH and runs.
2. `claude` on PATH; `claude --version` parses.
3. `$CLAUDE_CONFIG_DIR` and `$PROJECTS_DIR` exist.
4. Mangling round-trip: `$PWD` mangles to a directory that exists under
   `$PROJECTS_DIR` (warn, not fail, if absent — user may never have run claude here).
5. Transcript layout probe: newest project dir contains `*.jsonl` at top level or
   under `sessions/` (warn if neither).
6. Detection sanity: classification finds ≥ 0 processes; **warn** if a raw scan finds
   version-shaped or claude-named processes that classification dropped.
7. State dir writable (create + delete a probe file).
8. Launcher resolution result (informational) + `osascript` present on macOS.
9. Hooks: installed? live records count vs. detected running count (warn on mismatch).
10. Snapshot file: present? schema? age (warn if > 7 days old).

---

## 8. Files & repo layout (target state)

```
claude-hibernate/
  scripts/claude-hibernate.sh      the tool (single file, rewritten)
  install.sh                       curl installer (downloads script → ~/.local/bin)
  Formula/claude-hibernate.rb      Homebrew formula (head-based; stable URL at release)
  docs/SPEC.md                     this document
  docs/RELEASING.md                tag → release → formula-sha workflow
  tests/
    claude-hibernate.bats          bats suite
    helpers.bash                   fixture builders + assertions
    shims/                         fake ps/lsof/pgrep/tmux/launchctl/… (PATH-prepended)
  .github/workflows/ci.yml         shellcheck + bats (ubuntu + macos)
  demo/demo.tape                   vhs script for the README GIF
  README.md                        rewritten (see §10)
  SKILL.md                         updated to the new CLI
  CHANGELOG.md                     1.0.0
  CONTRIBUTING.md                  dev setup, test invocation, shellcheck, PR rules
  LICENSE                          MIT (unchanged)
  .gitignore                       + .scratch/
```

`install.sh`: POSIX sh; downloads the raw script from
`https://raw.githubusercontent.com/SteveVitali/claude-hibernate/main/scripts/claude-hibernate.sh`
(overridable ref via `CLAUDE_HIBERNATE_REF`) to `${CLAUDE_HIBERNATE_PREFIX:-$HOME/.local/bin}/claude-hibernate`,
chmod +x, runs `--version` to verify, warns if the prefix is not on `$PATH`.

`Formula/claude-hibernate.rb`: `head "https://github.com/SteveVitali/claude-hibernate.git"`,
installs `scripts/claude-hibernate.sh` as `bin/"claude-hibernate"`; `test do` runs
`--version`. Stable `url`/`sha256` stanzas are added at first tagged release
(documented in RELEASING.md). Installable today via
`brew install --HEAD SteveVitali/claude-hibernate/claude-hibernate` after
`brew tap SteveVitali/claude-hibernate https://github.com/SteveVitali/claude-hibernate`.

---

## 9. Testing & CI

### 9.1 Principles

- Tests never touch the real `~/.claude`, real state dir, or real processes: every test
  sets `CLAUDE_CONFIG_DIR`, `CLAUDE_HIBERNATE_STATE_DIR`, `HOME` (where needed) to a
  `$BATS_TEST_TMPDIR` fixture, and PATH-prepends `tests/shims`.
- Shims: `ps`, `lsof`, `readlink`-free (Linux paths are exercised via the `ps` shim +
  fake `/proc` is NOT attempted — Linux-specific /proc reads are guarded so the macOS
  code path is testable everywhere; detection classification logic itself is
  OS-independent and fully covered), `tmux` (records invocations to a log),
  `launchctl`, `systemctl`, `crontab`, `git` is real (fixtures `git init` tiny repos),
  `claude` (records args; used by tmux-backend integration test).
- The AppleScript path is tested by setting `CLAUDE_HIBERNATE_OSA_CMD=cat` and
  asserting on the generated AppleScript.
- Every shim invocation that matters appends to `$SHIM_LOG` for assertions.

### 9.2 Test matrix (AC → test)

| # | Behavior under test | Type |
|---|---|---|
| T1 | Classification Rule A: comm `/opt/homebrew/…/claude` → detected | unit (ps shim) |
| T2 | Rule B: comm `/Users/x/.local/share/claude/versions/2.1.202` → detected | unit |
| T3 | Rule C: comm `2.1.202`, cwd maps to existing project dir → detected | unit |
| T4 | Version-shaped comm with NO claude evidence → NOT detected | unit (negative) |
| T5 | Self/ancestor exclusion: candidate pid in own ancestor chain → excluded | unit |
| T6 | Newest-transcript heuristic: 2 pids same cwd → 2 newest transcripts, order stable | unit |
| T7 | `sessions/` subdir layout is found | unit |
| T8 | Args `--resume <uuid>` beats transcript heuristic | unit |
| T9 | Hook record beats args + heuristic; stale hook record (dead pid) pruned | unit |
| T10 | Summary: ai-title > summary > first user text; malformed JSON → "" | unit |
| T11 | Flag capture: `--dangerously-skip-permissions --model opus` captured; `--resume`/junk ignored; replayed on wake commands | unit |
| T12 | Scope filter: prefix with spaces works; `--here`; `--all` | unit |
| T13 | Mangling: `/a/b.c` → `-a-b-c` (per-char) | unit |
| T14 | hibernate writes schema-2 snapshot atomically; history file created; pruned to KEEP | integration |
| T15 | hibernate --dry-run writes nothing | integration |
| T16 | wake --dry-run prints correct `cd … && claude --resume …` incl. flags + %q quoting for cwd with spaces | integration |
| T17 | wake reads legacy v0 snapshot (schema 1) | integration |
| T18 | wake skips sessions with missing cwd; notice on stderr | integration |
| T19 | Duplicate guard: live session id in snapshot → skipped; `--fork` overrides | integration |
| T20 | `wake --live` plain → exit 2; with `--fork`/`--dry-run` → proceeds | integration |
| T21 | tmux backend: outside tmux → new-session + new-window per session + attach hint; inside tmux ($TMUX set) → new-window in current session (shim log) | integration |
| T22 | iterm2 backend: generated AppleScript has rows=ceil(n/2), write text per cmd, escaping of `"` and `\` | integration |
| T23 | launcher resolution: explicit unavailable → exit 1; `$TMUX` → tmux; env var honored; fallback print | integration |
| T24 | hooks install: fresh settings.json created; existing settings preserved; idempotent re-install; uninstall removes only ours; backup created once | integration |
| T25 | `_hook-session-start` writes live/<ppid>.json; `_hook-session-end` removes; malformed stdin → exit 0 | integration |
| T26 | auto enable/disable/status on macOS path (launchctl shim) + crontab path (crontab shim); `--scope repo` rejected | integration |
| T27 | list: snapshot table renders; `list --live` includes PID; missing snapshot → exit 1 | integration |
| T28 | doctor: healthy fixture → exit 0; missing python3/claude → FAIL, exit 1 | integration |
| T29 | usage/exit codes: unknown arg → 2; bare invocation → 2; `--version` prints semver | unit |
| T30 | shellcheck: `shellcheck -x scripts/claude-hibernate.sh install.sh` clean | lint |

### 9.3 CI (`.github/workflows/ci.yml`)

- Trigger: push + PR on all branches.
- Job `lint` (ubuntu-latest): install shellcheck, run T30.
- Job `test` (matrix: ubuntu-latest, macos-latest): install bats-core (brew on macOS,
  apt on ubuntu), run `bats tests/`.

---

## 10. Documentation

### 10.1 README rewrite — required sections, in order

1. Hero: one-paragraph pitch + demo GIF (`demo/demo.gif`; placeholder note + the tape
   until recorded).
2. Install: Homebrew tap, curl installer, plain clone (+ Agent Skill symlink).
3. Quickstart: hibernate → reboot → wake in 6 lines.
4. Usage: full command/flag reference (concise tables).
5. How it works: 3-signal detection, the hook-based exact mode, snapshot file.
6. Supported terminals matrix (launcher table from §4.4, including auto-detect order;
   Ghostty row: "not scriptable yet — use tmux inside Ghostty").
7. Never lose a session again: `auto enable` + `hooks install` (the recommended setup).
8. Comparison ("Related projects"): honest table vs `tmux-resurrect`/`tmux-continuum`,
   `tmux-assistant-resurrect`, `agent-resume`, `show-must-go-on`, Quil — dimensions:
   needs tmux?, needs a shim/hook?, works after-the-fact?, exact session ids?,
   platforms, terminal support. State plainly when a tmux-centric tool is the better
   fit.
9. FAQ: why not `claude --continue`? (per-dir recency; N concurrent sessions;
   you don't know which dirs were live) · will this break when Claude Code updates?
   (unsupported surface, doctor, graceful degradation) · macOS Automation permission
   prompt on first osascript run · why bash? · what about Codex/other agents? (roadmap)
   · "hibernate doesn't actually stop anything" (snapshot semantics).
10. Caveats (kept honest, updated for hooks/auto).
11. Roadmap (= §0 non-goals).
12. Uninstall (script, hooks uninstall, auto disable, state dir).
13. Contributing + License.

### 10.2 SKILL.md

Update to the new CLI: modes list gains `list`/`doctor`/`hooks`/`auto`; the "how
detection works" section describes the layered rules + hook precedence; recommended
procedure gains `doctor` (first run) and mentions `auto enable`. Frontmatter shape
unchanged (`name`, `description`, `inputs`).

### 10.3 CHANGELOG.md

Keep-a-Changelog format; `1.0.0` entry summarizing everything in this spec vs the
prototype. Future releases append.

### 10.4 CONTRIBUTING.md

Dev setup (`brew install bats-core shellcheck`), running tests (`bats tests/`),
shellcheck invocation, bash-3.2 compatibility rule, single-file constraint, PR
expectations (tests for behavior changes; CI green).

### 10.5 demo/demo.tape

`vhs` tape: `hibernate --dry-run` (table) → `hibernate` → clear → `wake --dry-run` →
`wake --launcher print`. Recording instructions in a comment header.

---

## 11. Acceptance criteria (the Phase-4 gap-analysis contract)

- **AC1** Detection classifies all four install shapes (T1–T4) and never detects a
  version-shaped process with no Claude evidence.
- **AC2** Detection excludes the invoking session portably (T5).
- **AC3** Session-id resolution precedence is hook > `--resume` arg > newest-transcript
  (T6–T9), and stale hook records are pruned.
- **AC4** Summaries use ai-title/summary/user-text fallback (T10); never crash on
  malformed transcripts.
- **AC5** Whitelisted launch flags are captured and replayed; junk is never replayed
  (T11).
- **AC6** Scope filtering handles paths with spaces (T12); mangling comment matches
  behavior (T13).
- **AC7** Snapshots: schema 2, atomic write, history with pruning, legacy read
  fallback, `.prev` removed (T14, T17).
- **AC8** `wake` skips already-running sessions unless `--fork` (T19); `wake --live`
  safety rail preserved (T20).
- **AC9** tmux backend works inside and outside tmux (T21); iTerm2 grid preserved
  (T22); Terminal.app messaging says windows; kitty/wezterm/alacritty/gnome-terminal/
  konsole/print backends exist per §4.4 and are selected per resolution order (T23).
- **AC10** `hooks install|uninstall|status` are idempotent, non-destructive to user
  settings, with one-time backup (T24); handlers never fail the parent and maintain
  `live/` correctly (T25).
- **AC11** `auto enable|disable|status` works via launchd (macOS) and
  systemd-or-cron (Linux), rejects repo/here scopes, writes `trigger:"auto"` (T26).
- **AC12** `list` and `doctor` behave per §7 (T27, T28).
- **AC13** CLI: usage errors exit 2; `--version`/`version` prints the semver; `--help`
  prints usage from a `usage()` function (T29).
- **AC14** `shellcheck -x` clean on all shipped shell (T30); bash-3.2-only constructs.
- **AC15** CI workflow runs lint + bats on ubuntu and macos.
- **AC16** README contains every §10.1 section, including the comparison table and
  FAQ; SKILL.md/CHANGELOG/CONTRIBUTING/RELEASING exist per §10.
- **AC17** install.sh + Formula install a working `claude-hibernate` binary name.
- **AC18** No non-goal (§0) was implemented.
- **AC19** All state/config paths honor their env overrides (table in §1) — verified
  implicitly by the test suite's isolation strategy.
- **AC20** Every subcommand is safe under `set -u` and never leaves partial temp files
  (traps clean up).

---

## 12. Implementation order (commit plan)

1. `docs/SPEC.md` (this file) + `.gitignore` scratch entry.
2. Core rewrite of `scripts/claude-hibernate.sh`: state layout, detection, scope fix,
   summary, flags, hibernate/wake/list/version/help + print/tmux/iterm2/terminal
   launchers. (Largest commit; keeps tool working end-to-end.)
3. Remaining launchers (kitty/wezterm/alacritty/gnome-terminal/konsole) + resolution.
4. Hooks subsystem.
5. Auto subsystem.
6. Doctor.
7. Tests + shims + shellcheck fixes.
8. CI workflow.
9. Packaging: install.sh, Formula, RELEASING, demo tape.
10. Docs: README, SKILL.md, CHANGELOG, CONTRIBUTING.

Each commit leaves the tool functional (`hibernate`/`wake` never regress mid-sequence).


---

## 10. v1.1 addendum (2026-12-04)

Driven by Claude Code 2.1.33x on a real 25-session machine: 12 interactive
iTerm2 panes, 12 background sessions across 3 config dirs. v1.0 misattributed
or missed about half of them.

### 10.1 Session registry (primary detection)
- Source: `<cfg>/sessions/<pid>.json` for each `cfg` in `config_dirs`:
  `$CLAUDE_CONFIG_DIR`, the sibling dirs `$CLAUDE_CONFIG_DIR-*` that hold
  `sessions/` or `projects/`, and `CLAUDE_HIBERNATE_CONFIG_DIRS`.
- A record is live iff `kill -0 pid` succeeds and `procStart` matches the
  process start from `ps -o lstart` within 2 s. `procStart` is UTC and `ps`
  prints local time; both readings are accepted.
- Excluded, and fenced off from the heuristics: `entrypoint` starting with
  `sdk` (headless `-p` children), kinds other than `interactive`/`bg`, and
  malformed ids.
- Registry sessions skip the ancestor self-exclusion. The data is exact, and
  `hibernate` from inside a session must capture it; the wake duplicate guard
  also then sees the invoking session as running.

### 10.2 Record & schema changes
- `collect_running` record: `pid|cwd|sid|branch|source|flags|kind|config_dir|tty|summary`.
- Snapshot schema 3 adds `boot_id`, per-session `kind`, `config_dir` and
  `tty`, and an optional top-level `layouts`. After v1.1, an optional
  `boot_time` too (§10.5). State also holds `prev-boot.json`,
  `pre-drop.json` and `woken.json`.
- Wake records use the ASCII unit separator (`\x1f`), because a tab-IFS
  `read` collapses empty fields. Shell quoting uses POSIX single quotes
  (`shq`): bash 3.2's `printf %q` corrupts multibyte characters.

### 10.3 Layouts (`layouts.iterm2`)
```
{"captured_at": ..., "windows": [{"frame": [x,y,w,h], "fullscreen": bool, "current_tab": i,
  "tabs": [{"root": NODE}]}]}
NODE := {"split": "vertical"|"horizontal", "children": [NODE...]}        (vertical = side by side)
      | {"cols", "rows", "profile", "font", "tty",
         ("session_id", "cwd") | ("cwd", "command")}                     (leaf)
```
- Capture uses the iTerm2 Python API (`tab.root` split tree, `grid_size`,
  the session's profile/font, and the `tty` variable), run under
  `${XDG_DATA_HOME}/claude-hibernate/venv/bin/python` (`iterm setup`).
  Only `--all` snapshots capture layouts, and only while iTerm2 is running:
  requesting an API cookie would otherwise launch it.
- Annotation (system python3): a leaf whose tty matches an interactive
  session's tty gets `session_id`. Otherwise the tty's foreground job (`+`
  in stat, topmost below the login shell) gives `command`, and `lsof` gives
  `cwd`.
- Restore with the Python API: create the window → split each node's first
  pane (n−1) times along the node's axis, then recurse. Then apply per-pane
  fonts, set the window frame, enter full screen (2 s settle), set
  `preferred_size` per pane, call `async_update_layout`, and send text.
  Without the API: AppleScript, same tree, default sizes.
- Leaf text: a wakeable session gets its full `cd … && claude --resume …`
  command. A non-session pane gets `cd <cwd>` plus `command` typed without a
  newline. A session that is already running or not wakeable gets only
  `cd`. Wakeable sessions absent from the layout open in the v1.0 grid
  window.
- Verified live: capture → restore → re-capture of a 14-pane full-screen
  window reproduced the tree and every pane size, apart from a ±1 column
  difference on one column.

### 10.4 Background sessions
`kind: bg` sessions restart with `cd <cwd> && [CLAUDE_CONFIG_DIR=…] claude
--bg --resume <id> [flags]` (same id; verified). Each runs under a 120 s
timeout, with output logged to `wake-bg.log`. `--no-bg` skips them. The
target directory must be trusted by Claude Code.

### 10.5 Reboot and crash safety
*(Revised after v1.1: see CHANGELOG "Unreleased".)*

**Boot identity.** `boot_id` is a stable per-boot id: macOS
`kern.bootsessionuuid`, Linux `/proc/sys/kernel/random/boot_id`, or
`CLAUDE_HIBERNATE_BOOT_ID`. On macOS `boot_time` also records
`kern.boottime` seconds. v1.1 stored those seconds in `boot_id`, but they
are not stable: macOS shifts boottime when it corrects the clock, so one boot
could record ids 1 s apart. `same_boot(a, b)`:
1. both have a non-numeric `boot_id` → equal ids;
2. else both have seconds (a numeric `boot_id` or `boot_time`) → within
   120 s. NTP corrections stay far below that over months of uptime, while
   two boots are apart by at least the first one's whole uptime plus a
   restart;
3. else unknown, which never counts as a different boot.

**Preservation** (`write_snapshot`, before replacing `snapshot.json`):
- positively a different boot → copy it to `prev-boot.json`;
- otherwise, same scope, and at least half of its sessions (and at least 2)
  are absent from the new snapshot (matched by session id, or by pid within
  one boot, since `/clear` changes the id) → copy it to `pre-drop.json`.
  An existing `pre-drop.json` is kept instead when it is from this boot, not
  consumed, and has more sessions than the snapshot being replaced, so a
  crash that kills sessions in waves keeps the snapshot from before the
  first wave.

**Consumed.** A snapshot is consumed when `woken.json` names it or names a
newer snapshot (by `snapshot_at`). `mark_woken` runs after every non-dry,
non-`--live` wake.

**Default selection** (`select_snapshot`, no `--from`). A session is
*running* if its id is live, or (same boot) its pid is a live session pid.
Live sessions come from the session registry when any config dir has one,
else from `collect_running`. A session is *wakeable* if it is not running
and its cwd exists.
1. `snapshot.json`, unless none of its sessions is wakeable.
2. Otherwise, the newest eligible preserved snapshot with a wakeable
   session: `pre-drop.json` (same boot, not consumed) or `prev-boot.json`
   (different boot, not consumed, and `snapshot.json` is from this boot).
3. Otherwise `snapshot.json` (or the legacy v0 file if it is missing).

So the newest snapshot always wins while it still has something to wake,
for example after a crash with no reboot. An eligible snapshot that is passed
over gets a note naming it.

**Reporting.** `select_snapshot` writes a "Using <file> (<time>, <n>
sessions, <k> to wake): <why>" line and a table of the newest snapshots
(current, pre-drop, prev-boot, history; deduplicated) to a report file.
`list` prints the report; `wake --dry-run` prints it as `#` comments; `wake`
prints the "Using" line. When the default choice is older than the newest
snapshot, a note goes to stderr. At 30 minutes or more it is a `WARNING`
block with both times and counts and the `--from` to use instead.

### 10.6 claude-as compatibility
`resume_cmd` picks the account for each session in this order:
1. `--profile <name>` → `claude-as <name>`.
2. A config dir matching `$HOME/.claude-<name>` that contains the
   `.claude-as` marker, with claude-as on PATH → `claude-as <name>`.
   claude-as's launcher also adds a PermissionRequest hook via inline
   `--settings` when `projects/`/`plans/` are shared, exports
   `CLAUDE_AS_PROFILE`, and owns default-profile handling.
3. Any other non-`~/.claude` dir → `CLAUDE_CONFIG_DIR=<dir> claude`.

Inline-JSON `--settings` is never captured: it is the claude-as hook (or a
daemon injection), and claude-as re-adds it. `CLAUDE_HIBERNATE_NO_CLAUDE_AS=1`
disables rule 2.
