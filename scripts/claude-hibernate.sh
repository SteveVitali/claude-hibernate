#!/bin/bash
# claude-hibernate — hibernate & wake Claude Code sessions across reboots.
#
# CLAUDE CODE SPECIFIC: reads $CLAUDE_CONFIG_DIR/projects and invokes
# `claude --resume`; otherwise machine/repo agnostic.
#
# Full documentation: `claude-hibernate help`, README.md, and docs/SPEC.md.
# Compatible with macOS system bash 3.2. Requires python3.
set -u

CLAUDE_HIBERNATE_VERSION="1.1.0"

# --- Paths & environment -----------------------------------------------------
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
[ "$CLAUDE_DIR" != "/" ] && CLAUDE_DIR="${CLAUDE_DIR%/}"
PROJECTS_DIR="$CLAUDE_DIR/projects"
STATE_DIR="${CLAUDE_HIBERNATE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/claude-hibernate}"
SNAPSHOT_FILE="${CLAUDE_HIBERNATE_FILE:-$STATE_DIR/snapshot.json}"
LEGACY_SNAPSHOT_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/claude-hibernate.json"
HISTORY_DIR="$STATE_DIR/history"
LIVE_DIR="$STATE_DIR/live"
PREV_BOOT_FILE="$STATE_DIR/prev-boot.json"
PRE_DROP_FILE="$STATE_DIR/pre-drop.json"
WOKEN_FILE="$STATE_DIR/woken.json"
DATA_DIR="${CLAUDE_HIBERNATE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/claude-hibernate}"
ITERM_VENV="$DATA_DIR/venv"
HISTORY_KEEP="${CLAUDE_HIBERNATE_HISTORY_KEEP:-10}"
OSA_CMD="${CLAUDE_HIBERNATE_OSA_CMD:-/usr/bin/osascript}"
LAUNCHD_DIR="${CLAUDE_HIBERNATE_LAUNCHD_DIR:-$HOME/Library/LaunchAgents}"
SYSTEMD_DIR="${CLAUDE_HIBERNATE_SYSTEMD_DIR:-$HOME/.config/systemd/user}"
OS_NAME=$(uname -s)

LAUNCHERS="tmux iterm2 terminal kitty wezterm alacritty gnome-terminal konsole print"

# --- Usage -------------------------------------------------------------------
usage() {
  cat <<'EOF'
claude-hibernate — hibernate & wake Claude Code sessions across reboots

USAGE
  claude-hibernate <command> [options]

COMMANDS
  hibernate   Capture running Claude Code sessions to the snapshot file
  wake        Reopen + resume every session in the snapshot file
  list        Show the snapshot (or currently-running sessions with --live)
  doctor      Verify environment assumptions; report ok/warn/FAIL per check
  hooks       install | uninstall | status — exact session tracking via
              Claude Code SessionStart/SessionEnd hooks (opt-in)
  auto        enable | disable | status — periodic auto-snapshot
              (launchd on macOS; systemd timer or cron on Linux)
  iterm       setup | status — install/check the iTerm2 Python API runtime
              used to capture and restore exact pane layouts
  help        Show this help (also -h/--help)
  version     Print version (also --version)

SCOPE (hibernate, list --live, wake --live)
  --repo      Sessions in the current repo's worktrees (default)
  --here      Sessions under $PWD only
  --all       Every Claude session on the machine

OPTIONS
  --dry-run   Preview without side effects (hibernate: table; wake: commands)
  --quiet     Suppress non-error output (for cron/launchd)
  --fork      wake: resume with --fork-session (fresh ids; also bypasses the
              already-running skip)
  --live      wake: source currently-RUNNING sessions instead of the snapshot
              (requires --dry-run or --fork)
  --from <current|pre-drop|prev-boot|PATH>
              wake/list: which snapshot to use. Default: the newest one
              (current), unless all of its sessions are still running; then
              the newest unwoken snapshot saved before sessions died
              (pre-drop: a crash this boot; prev-boot: a reboot). wake and
              list say which they chose and why, and warn when it is older
  --no-layout wake: ignore the captured terminal layout (plain grid instead)
  --no-bg     wake: do not restart background (`claude --bg`) sessions
  --profile <name>
              wake: resume EVERY session under this claude-as profile
              (default: each under the profile it was running under)
  --launcher <auto|tmux|iterm2|terminal|kitty|wezterm|alacritty|gnome-terminal|konsole|print>
              wake: force a terminal backend (default: auto-detect)
  --interval <minutes>    auto enable: snapshot period (default 10)
  --scope <all>           auto enable: snapshot scope (only 'all' is allowed)

SNAPSHOT FILE
  ${XDG_STATE_HOME:-~/.local/state}/claude-hibernate/snapshot.json
  (override with CLAUDE_HIBERNATE_FILE; history kept in history/, hook state
  in live/, all under CLAUDE_HIBERNATE_STATE_DIR)

ENVIRONMENT
  CLAUDE_CONFIG_DIR              Override ~/.claude
  CLAUDE_HIBERNATE_STATE_DIR     Override the state directory
  CLAUDE_HIBERNATE_FILE          Override the snapshot file path
  CLAUDE_HIBERNATE_LAUNCHER      Default wake launcher
  CLAUDE_HIBERNATE_HISTORY_KEEP  Snapshot history generations (default 10)
  CLAUDE_HIBERNATE_CONFIG_DIRS   Extra Claude config dirs to scan (':'-separated;
                                 sibling profile dirs such as ~/.claude-work
                                 are found automatically)
  CLAUDE_HIBERNATE_ITERM_PYTHON  Python with the `iterm2` module (default: the
                                 venv made by `claude-hibernate iterm setup`)
  CLAUDE_HIBERNATE_NO_LAYOUT     Set to 1 to never capture terminal layouts
  CLAUDE_HIBERNATE_CLAUDE_CMD    Command wake runs instead of `claude` (e.g. a
                                 wrapper); default: claude

EXAMPLES
  claude-hibernate hibernate --all         # before shutdown
  claude-hibernate wake                    # after reboot
  claude-hibernate wake --dry-run          # print the resume commands first
  claude-hibernate hooks install           # exact session-id tracking
  claude-hibernate auto enable             # snapshot every 10 min, forever
EOF
}

# --- Logging -----------------------------------------------------------------
QUIET=0
info() { [ "$QUIET" = "1" ] || printf '%s\n' "$*"; }
err()  { printf '%s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
usage_err() { err "$*"; err "Run 'claude-hibernate help' for usage."; exit 2; }

# --- Argument parsing --------------------------------------------------------
CMD=""
SUBCMD=""
FILTER_MODE="repo"   # repo | here | all
DRY_RUN=0
FORK=0
LIVE=0
LAUNCHER="${CLAUDE_HIBERNATE_LAUNCHER:-auto}"
WAKE_FROM=""
WAKE_PROFILE=""
NO_LAYOUT=0
NO_BG=0
AUTO_INTERVAL=10
AUTO_SCOPE="all"
WANT_HELP=0

while [ $# -gt 0 ]; do
  case "$1" in
    hibernate|wake|list|doctor|hooks|auto|iterm|help|version|_hook-session-start|_hook-session-end)
      if [ -z "$CMD" ]; then CMD="$1"; else usage_err "Unexpected argument: $1"; fi ;;
    install|uninstall|enable|disable|status|setup)
      case "$CMD" in
        hooks|auto|iterm) SUBCMD="$1" ;;
        *) usage_err "Unexpected argument: $1" ;;
      esac ;;
    --all)     FILTER_MODE="all" ;;
    --repo)    FILTER_MODE="repo" ;;
    --here)    FILTER_MODE="here" ;;
    --dry-run) DRY_RUN=1 ;;
    --fork)    FORK=1 ;;
    --live)    LIVE=1 ;;
    --quiet)   QUIET=1 ;;
    --no-layout) NO_LAYOUT=1 ;;
    --no-bg)   NO_BG=1 ;;
    --profile)
      shift
      [ $# -gt 0 ] || usage_err "--profile requires a value"
      case "$1" in -*|'') usage_err "--profile requires a claude-as profile name" ;; esac
      WAKE_PROFILE="$1" ;;
    --from)
      shift
      [ $# -gt 0 ] || usage_err "--from requires a value"
      WAKE_FROM="$1" ;;
    --launcher)
      shift
      [ $# -gt 0 ] || usage_err "--launcher requires a value"
      LAUNCHER="$1" ;;
    --interval)
      shift
      [ $# -gt 0 ] || usage_err "--interval requires a value"
      AUTO_INTERVAL="$1" ;;
    --scope)
      shift
      [ $# -gt 0 ] || usage_err "--scope requires a value"
      AUTO_SCOPE="$1" ;;
    -h|--help) WANT_HELP=1 ;;
    --version) CMD="version" ;;
    *) usage_err "Unknown argument: $1" ;;
  esac
  shift
done

if [ "$WANT_HELP" = "1" ] || [ "$CMD" = "help" ]; then usage; exit 0; fi
[ -z "$CMD" ] && usage_err "No command given."

# --- Small helpers -----------------------------------------------------------
script_abs_path() {
  # Absolute path of this script (for hooks/auto to call back into it).
  local dir
  dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || dir=""
  if [ -n "$dir" ]; then printf '%s/%s\n' "$dir" "$(basename "$0")"; else printf '%s\n' "$0"; fi
}

ensure_state_dirs() { mkdir -p "$STATE_DIR" "$HISTORY_DIR" "$LIVE_DIR"; }

# Temp files to remove on exit (appended to by the functions that make them).
TMP_FILES=""
# shellcheck disable=SC2086
trap 'rm -f $TMP_FILES' EXIT

is_version_shaped() {
  # e.g. "2.1.202" — digits and dots only, starting with a digit.
  case "$1" in
    [0-9]*) case "$1" in *[!0-9.]*) return 1 ;; *) return 0 ;; esac ;;
    *) return 1 ;;
  esac
}

is_uuid() { printf '%s' "$1" | grep -Eq '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; }

mangle_cwd() {
  # Claude Code project-dir mangling: EACH character of the absolute path that
  # is not an ASCII letter/digit becomes '-' (per UTF-16 code unit, so 'ē' is
  # one '-', an emoji two). Python, not sed: sed's notion of a character
  # depends on the locale, which left non-ASCII dirs (e.g. ~/Rhēma) unmatched.
  python3 -c 'import sys
print("".join(c if (c.isascii() and c.isalnum()) else "-" * (2 if ord(c) > 0xFFFF else 1) for c in sys.argv[1]))' "$1"
}

# config_dirs: every Claude Code config dir whose sessions should be captured,
# one per line: $CLAUDE_CONFIG_DIR (or ~/.claude), its sibling profile dirs
# (<dir>-<name>, e.g. ~/.claude-work — the layout claude-as and similar
# multi-account wrappers use), and any extra CLAUDE_HIBERNATE_CONFIG_DIRS.
config_dirs() {
  local d
  {
    printf '%s\n' "$CLAUDE_DIR"
    for d in "$CLAUDE_DIR"-*; do
      [ -d "$d" ] || continue
      { [ -d "$d/sessions" ] || [ -d "$d/projects" ]; } && printf '%s\n' "$d"
    done
    if [ -n "${CLAUDE_HIBERNATE_CONFIG_DIRS:-}" ]; then
      printf '%s\n' "$CLAUDE_HIBERNATE_CONFIG_DIRS" | tr ':' '\n'
    fi
  } | awk 'NF && !seen[$0]++'
}

# boot_identity: "<boot_id>|<boot_time>" for the current boot, so snapshots
# taken before a reboot can be told apart from ones taken after it.
#   boot_id    a stable per-boot id: macOS kern.bootsessionuuid, Linux
#              /proc/sys/kernel/random/boot_id, or CLAUDE_HIBERNATE_BOOT_ID.
#   boot_time  macOS kern.boottime seconds (empty elsewhere). v1.1 used this
#              as the boot id, but it is NOT stable: macOS shifts it when the
#              clock is corrected, so one boot can report 1795442028 and later
#              1795442029. It is kept only to match v1.1 snapshots (see
#              same_boot in PY_SNAPLIB).
# The sysctl keys are macOS-only; elsewhere they fail fast and /proc is used.
boot_identity() {
  local id="" bt=""
  if [ -n "${CLAUDE_HIBERNATE_BOOT_ID:-}" ]; then
    printf '%s|\n' "$CLAUDE_HIBERNATE_BOOT_ID"
    return
  fi
  # "{ sec = 1795442028, usec = 447610 } Mon Nov 23 …" -> 1795442028
  bt=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/^{ *sec = \([0-9]*\),.*/\1/p')
  id=$(sysctl -n kern.bootsessionuuid 2>/dev/null | tr -d '[:space:]')
  is_uuid "$id" || id=""
  if [ -z "$id" ] && [ -r /proc/sys/kernel/random/boot_id ]; then
    id=$(tr -d '[:space:]' < /proc/sys/kernel/random/boot_id)
  fi
  [ -n "$id" ] || id="$bt"
  printf '%s|%s\n' "$id" "$bt"
}

# registry_scan: Claude Code (2.1.x+) keeps a registry of its running
# sessions, <config>/sessions/<pid>.json, holding the pid, the session's
# CURRENT id (it follows /clear, /resume and --fork-session), cwd, kind
# ("interactive", or "bg" for `claude --bg` / agent-view sessions) and name.
# That makes it the exact source of truth; the process heuristics below are
# only a fallback for older Claude Code versions. Emits
#   pid|cwd|sid|kind|config_dir|tty|name
# per live session, and "pid||||||" for registered pids that must NOT be
# captured (headless SDK / `-p` children), so the heuristics skip them too.
registry_scan() {
  CFG_LIST="$(config_dirs)" python3 - <<'PY'
import calendar, glob, json, os, re, subprocess, time

UUID = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

def ps_map(field):
    try:
        out = subprocess.run(["ps", "-ax", "-o", "pid=," + field + "="],
                             capture_output=True, text=True, timeout=30).stdout
    except Exception:
        return {}
    m = {}
    for line in out.splitlines():
        pid, _, rest = line.strip().partition(" ")
        if pid.isdigit():
            m[int(pid)] = rest.strip()
    return m

def same_start(ps_lstart, proc_start):
    # ps prints local time; Claude records procStart in UTC. Accept either
    # reading (2s slack); reject only a clear mismatch (= a recycled pid).
    fmt = "%a %b %d %H:%M:%S %Y"
    try:
        a = time.strptime(" ".join(ps_lstart.split()), fmt)
        b = time.strptime(" ".join(proc_start.split()), fmt)
    except Exception:
        return True
    local_a = time.mktime(a)
    return (abs(local_a - calendar.timegm(b)) <= 2
            or abs(local_a - time.mktime(b)) <= 2)

lstart = ps_map("lstart")
ttys = ps_map("tty")
seen = set()
for cfg in os.environ.get("CFG_LIST", "").splitlines():
    cfg = cfg.strip()
    if not cfg:
        continue
    for f in sorted(glob.glob(os.path.join(cfg, "sessions", "*.json"))):
        try:
            with open(f) as fh:
                d = json.load(fh)
            pid = int(d.get("pid") or os.path.basename(f)[:-5])
        except Exception:
            continue
        if pid in seen:
            continue
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            continue
        except PermissionError:
            pass
        except Exception:
            continue
        if pid in lstart and d.get("procStart") and not same_start(lstart[pid], d["procStart"]):
            continue                       # stale record: the pid was reused
        seen.add(pid)
        kind = d.get("kind") or "interactive"
        sid = d.get("sessionId") or ""
        cwd = d.get("cwd") or ""
        if (str(d.get("entrypoint") or "").startswith("sdk") or kind not in ("interactive", "bg")
                or not UUID.match(sid) or not cwd or "|" in cwd):
            print("%d||||||" % pid)
            continue
        tty = ttys.get(pid, "")
        if not tty.startswith(("tty", "pts")):
            tty = ""
        name = " ".join(str(d.get("name") or "").split()).replace("|", "/")
        print("%d|%s|%s|%s|%s|%s|%s" % (pid, cwd, sid, kind, cfg, tty, name))
PY
}

# --- Scope filtering ---------------------------------------------------------
ALLOWED_PREFIXES=""
build_prefixes() {
  case "$FILTER_MODE" in
    all)  ALLOWED_PREFIXES="" ;;
    here) ALLOWED_PREFIXES="$PWD" ;;
    repo)
      if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        local wt
        wt=$(git worktree list --porcelain 2>/dev/null | awk '/^worktree /{print substr($0,10)}')
        [ -z "$wt" ] && wt=$(git rev-parse --show-toplevel 2>/dev/null)
        ALLOWED_PREFIXES="$wt"
      else
        err "--repo: not inside a git work tree (use --all or --here)."; exit 2
      fi
      ;;
  esac
}

cwd_allowed() {
  [ "$FILTER_MODE" = "all" ] && return 0
  local cwd="$1" p
  # Newline-delimited iteration: prefixes may contain spaces.
  while IFS= read -r p; do
    [ -z "$p" ] && continue
    case "$cwd" in
      "$p"|"$p"/*) return 0 ;;
    esac
  done <<EOF
$ALLOWED_PREFIXES
EOF
  return 1
}

# --- Process probing ---------------------------------------------------------
pid_cwd() {
  # Working directory of a pid. /proc on Linux; lsof elsewhere (macOS/BSD).
  if [ "$OS_NAME" = "Linux" ] && [ -e "/proc/$1/cwd" ]; then
    readlink "/proc/$1/cwd" 2>/dev/null
  else
    lsof -a -p "$1" -d cwd -Fn 2>/dev/null | awk '/^n/{print substr($0,2); exit}'
  fi
}

pid_args() { ps -p "$1" -ww -o args= 2>/dev/null; }

# is_infra_args: true when a ps args string belongs to Claude Code *background
# infrastructure* rather than an interactive session. Since Claude Code 2.1.x a
# session spins up a helper process tree (see docs/SPEC.md §3.2):
#   - "claude daemon run …"   the (transient or persistent) session daemon
#   - "… --bg-pty-host …"     pty-host helpers it forks
#   - "… --bg-spare …"        spare/claim helpers
#   - "… --chrome-native-host" the Claude-in-Chrome native messaging host
# These are spawned by claude itself, carry no user session of their own, and —
# because the daemon runs from an arbitrary cwd — get misattributed by the
# newest-transcript heuristic to whatever session id is freshest there. They
# must never be snapshotted. The `daemon` test matches the subcommand token
# only (second argv token), so a prompt merely containing the word can't
# trigger it; the `--bg-*` flags are internal and never appear in prose.
is_infra_args() {
  local rest tok2
  rest=${1#* }          # strip the binary (first token)
  tok2=${rest%% *}      # second token == subcommand, if any
  [ "$tok2" = "daemon" ] && return 0
  case " $1 " in
    *" --bg-pty-host "*|*" --bg-spare "*|*" --chrome-native-host "*) return 0 ;;
  esac
  return 1
}

ancestors_of() {
  # Space-separated chain: the given pid and all its ancestors (up to init).
  # Portable: BSD pgrep excludes ancestors, Linux pgrep does not — so we never
  # rely on pgrep for ancestry.
  local pid="$1" out="" i=0
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ "$i" -lt 64 ]; do
    out="$out $pid"
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    i=$((i + 1))
  done
  printf '%s' "$out"
}

ancestor_pids() { ancestors_of "$$"; }  # this process + its ancestors (self-exclusion)

# pid_is_infra: true if the pid — or any ancestor — is Claude Code background
# infrastructure. Walking ancestors (not just the pid) catches the session
# subprocess a --bg-pty-host forks, which carries no marker of its own but
# descends from one. Real sessions descend from a login shell, never the
# daemon, so none are excluded.
pid_is_infra() {
  local p
  for p in $(ancestors_of "$1"); do
    is_infra_args "$(pid_args "$p")" && return 0
  done
  return 1
}

# claude_pid_of_ancestors: nearest ancestor of THIS process that is a Claude
# Code process (used by the hook handlers — hooks may run via an intermediate
# `sh -c`, so $PPID is not always the claude pid).
claude_pid_of_ancestors() {
  local pid=$$ comm base i=0
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && [ "$i" -lt 64 ]; do
    comm=$(ps -p "$pid" -ww -o comm= 2>/dev/null | sed 's/^[[:space:]]*//')
    base=$(basename "$comm" 2>/dev/null || printf '%s' "$comm")
    if [ "$base" = "claude" ]; then printf '%s\n' "$pid"; return 0; fi
    if is_version_shaped "$base"; then
      case "$comm" in *claude*) printf '%s\n' "$pid"; return 0 ;; esac
      if [ "$OS_NAME" = "Linux" ]; then
        case "$(readlink "/proc/$pid/exe" 2>/dev/null)" in
          *claude*) printf '%s\n' "$pid"; return 0 ;;
        esac
      else
        # macOS/BSD with a version-shaped name but no path in comm: version-
        # shaped ancestors are overwhelmingly Claude (native install).
        printf '%s\n' "$pid"; return 0
      fi
    fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    i=$((i + 1))
  done
  return 1
}

# list_candidates: emit "pid<TAB>needs_corr" for every process that might be a
# Claude Code session, deduped (needs_corr=0 wins).
#
# Classification rules (see docs/SPEC.md §3.2). `pgrep -x claude` is NOT
# sufficient: the native installer's binary is literally named after the
# version (e.g. ~/.local/share/claude/versions/2.1.202), and on Linux Claude
# rewrites both comm and cmdline to the version string.
#   A: basename(comm) == "claude"                          (brew/npm on macOS)
#   B: version-shaped basename + claude in comm path/exe    (native installs)
#   C: version-shaped basename + cwd maps to a Claude project dir  (Linux npm;
#      verified later, after cwd resolution — needs_corr=1)
#   D: first args token basenames to "claude"               (belt & braces)
list_candidates() {
  {
    ps -axww -o pid=,comm= 2>/dev/null | while read -r pid comm; do
      [ -z "$pid" ] && continue
      case "$pid" in *[!0-9]*) continue ;; esac
      local base
      base=$(basename "$comm" 2>/dev/null) || continue
      if [ "$base" = "claude" ]; then
        printf '%s\t0\n' "$pid"                                   # Rule A
      elif is_version_shaped "$base"; then
        case "$comm" in
          *claude*) printf '%s\t0\n' "$pid" ;;                    # Rule B (path in comm)
          *)
            if [ "$OS_NAME" = "Linux" ]; then
              case "$(readlink "/proc/$pid/exe" 2>/dev/null)" in
                *claude*) printf '%s\t0\n' "$pid" ;;              # Rule B (exe)
                *)        printf '%s\t1\n' "$pid" ;;              # Rule C candidate
              esac
            else
              printf '%s\t1\n' "$pid"                             # Rule C candidate
            fi
            ;;
        esac
      fi
    done
    ps -axww -o pid=,args= 2>/dev/null | while read -r pid args; do
      [ -z "$pid" ] && continue
      case "$pid" in *[!0-9]*) continue ;; esac
      local tok0
      tok0=${args%% *}
      [ "$(basename "$tok0" 2>/dev/null)" = "claude" ] && printf '%s\t0\n' "$pid"  # Rule D
    done
  } | sort -k1,1n -k2,2n | awk '!seen[$1]++'
}

# capture_flags: pull replayable launch flags out of a ps args string.
# Whitelist only — everything else (including --resume/--continue/-p) is
# ignored. Best-effort: on platforms that rewrite argv this yields nothing.
capture_flags() {
  local out="" tok
  while [ $# -gt 0 ]; do
    tok="$1"
    case "$tok" in
      --dangerously-skip-permissions|--allow-dangerously-skip-permissions|--chrome|--no-chrome|--strict-mcp-config)
        out="$out $tok" ;;
      --settings)
        # A settings FILE replays; inline JSON is what the bg daemon injects
        # for its own permission plumbing (it re-injects it on resume).
        if [ $# -ge 2 ]; then
          case "$2" in '{'*) ;; *) out="$out $tok $2" ;; esac
          shift
        fi ;;
      --model|--permission-mode|--add-dir|--effort|--agent|--mcp-config)
        if [ $# -ge 2 ]; then out="$out $tok $2"; shift; fi ;;
    esac
    shift
  done
  out=${out# }
  printf '%s' "$out" | tr -d '|\n'
}

args_resume_sid() {
  # The session id a process runs under, when its args pin it: an explicit
  # --session-id <uuid>, else --resume <uuid> — but NOT with --fork-session,
  # which resumes into a NEW id (the --resume value is only the parent).
  local prev="" tok resume="" explicit="" fork=0
  for tok in "$@"; do
    if [ "$prev" = "--session-id" ] && is_uuid "$tok"; then explicit="$tok"; fi
    if [ "$prev" = "--resume" ] && is_uuid "$tok"; then resume="$tok"; fi
    [ "$tok" = "--fork-session" ] && fork=1
    prev="$tok"
  done
  if [ -n "$explicit" ]; then printf '%s\n' "$explicit"; return 0; fi
  if [ -n "$resume" ] && [ "$fork" = "0" ]; then printf '%s\n' "$resume"; return 0; fi
  return 1
}

# is_print_args: headless one-shot runs (`claude -p …` / `--print`) are not
# interactive sessions and must not be woken as if they were.
is_print_args() {
  case " $1 " in
    *" -p "*|*" --print "*) return 0 ;;
  esac
  return 1
}

pid_tty() {
  local t
  t=$(ps -p "$1" -o tty= 2>/dev/null | tr -d '[:space:]')
  case "$t" in tty*|pts*) printf '%s' "$t" ;; esac
}

# --- Hook live records -------------------------------------------------------
prune_live_records() {
  [ -d "$LIVE_DIR" ] || return 0
  local f pid
  for f in "$LIVE_DIR"/*.json; do
    [ -e "$f" ] || continue
    pid=$(basename "$f" .json)
    case "$pid" in ''|*[!0-9]*) rm -f "$f"; continue ;; esac
    kill -0 "$pid" 2>/dev/null || rm -f "$f"
  done
}

live_sid_for_pid() {
  # Print the hook-recorded session id for a pid iff the record exists, the
  # pid is alive, and the recorded cwd matches the resolved cwd.
  local pid="$1" cwd="$2" f="$LIVE_DIR/$1.json"
  [ -f "$f" ] || return 1
  kill -0 "$pid" 2>/dev/null || { rm -f "$f"; return 1; }
  python3 - "$f" "$cwd" <<'PY' 2>/dev/null
import json, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
except Exception:
    sys.exit(1)
sid = doc.get("session_id") or ""
if sid and doc.get("cwd") == sys.argv[2]:
    print(sid)
else:
    sys.exit(1)
PY
}

live_record_count() {
  [ -d "$LIVE_DIR" ] || { printf '0'; return; }
  # shellcheck disable=SC2012
  ls "$LIVE_DIR"/*.json 2>/dev/null | wc -l | tr -d '[:space:]'
}

# --- collect_running ---------------------------------------------------------
# Emits one record per running session:
#   pid|cwd|session_id|branch|source|flags|kind|config_dir|tty|summary
# source: registry (exact: Claude Code's own session registry) | hook |
#         heuristic. kind: interactive | bg. config_dir is empty when
# unknown (heuristic records: the default config dir). summary is last and
# sanitized; a cwd containing '|' is unsupported.
collect_running() {
  build_prefixes
  prune_live_records
  local ancestors raw cand reg reg_pids pid needs_corr cwd args flags sid source mangled kind cfg tty name
  ancestors=$(ancestor_pids)
  raw=$(mktemp "${TMPDIR:-/tmp}/ch_raw.XXXXXX")
  cand=$(mktemp "${TMPDIR:-/tmp}/ch_cand.XXXXXX")
  reg=$(mktemp "${TMPDIR:-/tmp}/ch_reg.XXXXXX")
  registry_scan > "$reg" 2>/dev/null
  reg_pids=" $(cut -d'|' -f1 "$reg" | tr '\n' ' ') "

  # 1. Registry sessions: exact ids, interactive and background alike.
  while IFS='|' read -r pid cwd sid kind cfg tty name; do
    [ -z "$sid" ] && continue
    # No self-exclusion here: the registry is exact, and "hibernate" run from
    # inside a Claude session must capture that session too.
    cwd_allowed "$cwd" || continue
    args=$(pid_args "$pid")
    set -f
    # shellcheck disable=SC2086
    flags=$(capture_flags $args)
    set +f
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$pid" "registry" "$kind" "$cfg" "$tty" "$name" "$flags" "$sid" "$cwd" >> "$raw"
  done < "$reg"

  # 2. Process heuristics for anything the registry doesn't know about
  #    (Claude Code versions without a session registry).
  list_candidates > "$cand"
  while IFS="$(printf '\t')" read -r pid needs_corr; do
    [ -z "$pid" ] && continue
    case "$reg_pids" in *" $pid "*) continue ;; esac          # registry knows it
    case " $ancestors " in *" $pid "*) continue ;; esac       # self-exclusion
    pid_is_infra "$pid" && continue                           # daemon/bg-host/subagent
    cwd=$(pid_cwd "$pid")
    [ -z "$cwd" ] && continue
    cwd_allowed "$cwd" || continue
    if [ "$needs_corr" = "1" ]; then
      # Rule C: version-shaped name is only accepted when the cwd correlates
      # with a Claude project directory.
      mangled=$(mangle_cwd "$cwd")
      [ -d "$PROJECTS_DIR/$mangled" ] || continue
    fi
    args=$(pid_args "$pid")
    is_print_args "$args" && continue                          # headless -p run
    # Intentional word-splitting of args; set -f guards against glob expansion.
    set -f
    # shellcheck disable=SC2086
    flags=$(capture_flags $args)
    sid=""
    source="heuristic"
    if sid=$(live_sid_for_pid "$pid" "$cwd"); then
      source="hook"
    else
      # shellcheck disable=SC2086
      sid=$(args_resume_sid $args) || sid=""
    fi
    set +f
    tty=$(pid_tty "$pid")
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$pid" "$source" "interactive" "" "$tty" "" "$flags" "$sid" "$cwd" >> "$raw"
  done < "$cand"

  # Assign transcripts to unresolved pids + extract summaries (python: needs
  # grouping, mtime sorting across two transcript layouts, and JSON parsing).
  local resolved
  resolved=$(mktemp "${TMPDIR:-/tmp}/ch_res.XXXXXX")
  python3 - "$PROJECTS_DIR" "$raw" <<'PY' > "$resolved"
import json, os, sys

default_projects = sys.argv[1]

def mangle(p):
    # Claude Code: every char that is not an ASCII letter/digit -> '-', per
    # UTF-16 code unit.
    return "".join(c if (c.isascii() and c.isalnum()) else "-" * (2 if ord(c) > 0xFFFF else 1)
                   for c in p)

def project_dir(projects_dir, cwd):
    d = os.path.join(projects_dir, mangle(cwd))
    if os.path.isdir(d) or len(mangle(cwd)) <= 200:
        return d
    # Very long paths are truncated (+ a hash suffix) by Claude Code.
    prefix = mangle(cwd)[:200]
    try:
        for name in os.listdir(projects_dir):
            if name.startswith(prefix):
                return os.path.join(projects_dir, name)
    except OSError:
        pass
    return d

def transcripts_for(projects_dir, cwd):
    d = project_dir(projects_dir, cwd)
    files = []
    for pattern_dir in (d, os.path.join(d, "sessions")):
        try:
            for name in os.listdir(pattern_dir):
                if name.endswith(".jsonl"):
                    files.append(os.path.join(pattern_dir, name))
        except OSError:
            continue
    def mtime(f):
        try:
            return os.path.getmtime(f)
        except OSError:
            return 0.0
    files.sort(key=mtime, reverse=True)
    return files

def transcript_path_for_sid(projects_dir, cwd, sid):
    d = project_dir(projects_dir, cwd)
    for cand in (os.path.join(d, sid + ".jsonl"),
                 os.path.join(d, "sessions", sid + ".jsonl")):
        if os.path.isfile(cand):
            return cand
    return None

def summary_for(path):
    # Priority: first ai-title > last summary (in window) > first user text.
    if not path:
        return ""
    ai = summ = user = None
    try:
        with open(path, "r", errors="replace") as fh:
            for i, line in enumerate(fh):
                if i >= 250:
                    break
                try:
                    o = json.loads(line)
                except Exception:
                    continue
                t = o.get("type")
                if t == "ai-title" and ai is None:
                    v = o.get("aiTitle")
                    if v:
                        ai = v
                elif t == "summary":
                    v = o.get("summary")
                    if v:
                        summ = v
                elif t == "user" and user is None:
                    m = o.get("message") or {}
                    c = m.get("content")
                    if isinstance(c, list):
                        parts = [x.get("text", "") for x in c
                                 if isinstance(x, dict) and x.get("type") == "text"]
                        c = " ".join(p for p in parts if p)
                    if isinstance(c, str) and c.strip():
                        user = c.strip()
    except Exception:
        pass
    return ai or summ or user or ""

def clean(s):
    s = " ".join((s or "").split()).replace("|", "/")
    return s[:120]

records = []
with open(sys.argv[2]) as raw_fh:
    raw_lines = raw_fh.readlines()
for line in raw_lines:
    line = line.rstrip("\n")
    if not line:
        continue
    parts = line.split("|", 8)
    if len(parts) < 9:
        continue
    pid, source, kind, cfg, tty, name, flags, sid, cwd = parts
    projects = os.path.join(cfg, "projects") if cfg else default_projects
    records.append({"pid": pid, "source": source, "kind": kind, "cfg": cfg, "tty": tty,
                    "name": name, "flags": flags, "sid": sid, "cwd": cwd,
                    "projects": projects})

groups = {}
for r in records:
    groups.setdefault((r["projects"], r["cwd"]), []).append(r)

dropped = 0
for (projects, cwd), recs in groups.items():
    taken = set(r["sid"] for r in recs if r["sid"])
    avail = [f for f in transcripts_for(projects, cwd)
             if os.path.splitext(os.path.basename(f))[0] not in taken]
    it = iter(avail)
    for r in recs:
        if r["sid"]:
            r["tpath"] = transcript_path_for_sid(projects, cwd, r["sid"])
        else:
            f = next(it, None)
            if f is None:
                r["drop"] = True
                dropped += 1
                continue
            r["sid"] = os.path.splitext(os.path.basename(f))[0]
            r["tpath"] = f

for r in records:
    if r.get("drop") or not r["sid"]:
        continue
    sys.stdout.write("%s|%s|%s|%s|%s|%s|%s|%s|%s\n" % (
        r["pid"], r["cwd"], r["sid"], r["source"], r["flags"], r["kind"],
        r["cfg"], r["tty"], clean(summary_for(r.get("tpath")) or r["name"])))

if dropped:
    sys.stderr.write("Note: %d process(es) had no matching transcript; skipped.\n" % dropped)
PY

  # Final assembly: append the git branch per record.
  local branch summary
  while IFS='|' read -r pid cwd sid source flags kind cfg tty summary; do
    [ -z "$pid" ] && continue
    branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null)
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$pid" "$cwd" "$sid" "$branch" "$source" "$flags" "$kind" "$cfg" "$tty" "$summary"
  done < "$resolved"

  rm -f "$raw" "$cand" "$reg" "$resolved"
}

# --- Snapshot I/O ------------------------------------------------------------
# Python shared by write_snapshot and select_snapshot (prepended to their
# programs): snapshot loading, boot comparison, timestamps, liveness.
IFS= read -r -d '' PY_SNAPLIB <<'PY' || true
import datetime, glob, json, os, shutil, sys, time

# Two boot_time readings (macOS kern.boottime seconds) within this many
# seconds are the same boot. The value jitters within one boot by the clock
# corrections applied since: NTP keeps those to well under a second a day, so
# 120 s covers months of uptime. Two different boots are apart by at least
# the first boot's whole uptime plus a shutdown and startup, and a snapshot
# can only exist after the first boot was up long enough to run one. Used
# only when one side has no stable boot id (snapshots written by v1.1).
BOOT_TOLERANCE = 120

def load_doc(path):
    try:
        with open(path) as fh:
            d = json.load(fh)
        return d if isinstance(d, dict) else {}
    except Exception:
        return {}

def sessions_of(doc):
    return [s for s in (doc.get("sessions") or []) if isinstance(s, dict)]

def boot_key(doc):
    # (stable id, boottime seconds). v1.1 stored kern.boottime seconds in
    # boot_id; this version stores a stable id there, seconds in boot_time.
    bid = str(doc.get("boot_id") or "").strip()
    bt = str(doc.get("boot_time") or "").strip()
    uid = secs = None
    if bid.isdigit():
        secs = int(bid)
    elif bid:
        uid = bid
    if secs is None and bt.isdigit():
        secs = int(bt)
    return uid, secs

def same_boot(a, b):
    # True / False, or None when the two cannot be compared (no boot info).
    (ua, sa), (ub, sb) = boot_key(a), boot_key(b)
    if ua and ub:
        return ua == ub
    if sa is not None and sb is not None:
        return abs(sa - sb) <= BOOT_TOLERANCE
    return None

def snap_time(doc):
    try:
        t = datetime.datetime.fromisoformat(str(doc.get("snapshot_at")))
        if t.tzinfo is None:
            t = t.astimezone()
        return t.timestamp()
    except Exception:
        return None

def consumed(doc, woken):
    # A wake of this snapshot, or of a newer one, has already superseded it.
    if not woken:
        return False
    if [woken.get("snapshot_at"), woken.get("boot_id")] == [doc.get("snapshot_at"), doc.get("boot_id")]:
        return True
    wt, dt = snap_time(woken), snap_time(doc)
    return wt is not None and dt is not None and wt >= dt

def lost_sessions(old, new, same):
    # Sessions of `old` that are absent from `new`. Within one boot a pid
    # match also counts (the session id changes on /clear).
    sids = set(s.get("session_id") for s in sessions_of(new))
    pids = set(str(s["pid"]) for s in sessions_of(new) if s.get("pid")) if same else set()
    return [s for s in sessions_of(old)
            if s.get("session_id") not in sids and not (pids and str(s.get("pid", "")) in pids)]

def is_drop(old, new, same):
    # At least half of the old snapshot's sessions (and at least 2) are gone.
    lost = len(lost_sessions(old, new, same))
    return lost >= 2 and 2 * lost >= len(sessions_of(old))

def preserve(src, dst):
    tmp = dst + ".tmp.%d" % os.getpid()
    shutil.copy2(src, tmp)
    os.replace(tmp, dst)
PY

write_snapshot() {
  # stdin: collect_running records. $1 (optional): layouts JSON file.
  # Atomic write + history copy + prune. Before replacing snapshot.json, it is
  # preserved when the new snapshot suggests its sessions died:
  #   prev-boot.json  it was taken in an EARLIER boot, so an auto-snapshot
  #                   after an unplanned reboot can't clobber your sessions;
  #   pre-drop.json   same boot, but at least half of its sessions (and at
  #                   least 2) are gone from the new one (a crash or memory
  #                   event killed them). An unwoken, larger pre-drop.json is
  #                   kept, so a crash that kills sessions in waves keeps the
  #                   snapshot from before the first wave.
  # Prints the session count, then a line per preserved file.
  local recs ident prog rc
  recs=$(mktemp "${TMPDIR:-/tmp}/ch_snap.XXXXXX")
  cat > "$recs"
  ident=$(boot_identity)
  IFS= read -r -d '' prog <<'PY' || true
snap_file = os.environ["SNAP_FILE"]
hist_dir = os.environ.get("HIST_DIR", "")
keep = int(os.environ.get("HIST_KEEP", "10"))
boot = os.environ.get("BOOT_ID", "")
boot_time = os.environ.get("BOOT_TIME", "")

sessions = []
with open(sys.argv[1]) as fh:
    rec_lines = fh.readlines()
for line in rec_lines:
    line = line.rstrip("\n")
    if not line:
        continue
    parts = line.split("|", 9)
    if len(parts) < 10:
        continue
    pid, cwd, sid, branch, source, flags, kind, cfg, tty, summary = parts
    entry = {
        "session_id": sid,
        "cwd": cwd,
        "branch": branch,
        "summary": summary,
        "flags": flags.split(),
        "source": source,
        "kind": kind or "interactive",
    }
    if cfg:
        entry["config_dir"] = cfg
    if tty:
        entry["tty"] = tty
    if pid.isdigit():
        entry["pid"] = int(pid)
    sessions.append(entry)

layouts = {}
lf = os.environ.get("LAYOUT_FILE", "")
if lf and os.path.isfile(lf):
    try:
        with open(lf) as fh:
            layouts = json.load(fh) or {}
    except Exception:
        layouts = {}

doc = {
    "schema": 3,
    "tool_version": os.environ.get("TOOL_VERSION", ""),
    "snapshot_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "boot_id": boot,
}
if boot_time.isdigit():
    doc["boot_time"] = int(boot_time)
doc.update({
    "scope": os.environ.get("SCOPE", "repo"),
    "trigger": os.environ.get("TRIGGER", "manual"),
    "count": len(sessions),
    "sessions": sessions,
})

old = load_doc(snap_file) if os.path.isfile(snap_file) else {}
old_same = same_boot(old, doc) if old else None

# A failed capture (iTerm2 busy, runtime broken) must not erase the last good
# layout: carry it forward from the snapshot being replaced (same boot only),
# marked stale.
if not layouts and os.environ.get("CARRY_LAYOUT") == "1" and old_same is True and old.get("layouts"):
    layouts = old["layouts"]
    for v in layouts.values():
        if isinstance(v, dict):
            v["stale"] = True
if layouts:
    doc["layouts"] = layouts

d = os.path.dirname(snap_file) or "."
os.makedirs(d, exist_ok=True)

# Preserve the snapshot being replaced when its sessions died (see above).
prev = os.environ.get("PREV_BOOT", "")
drop = os.environ.get("PRE_DROP", "")
notes = []
try:
    if old and prev and old_same is False:
        preserve(snap_file, prev)
        notes.append("prev-boot")
    elif (old and drop and old_same is not False and old.get("scope") == doc["scope"]
          and is_drop(old, doc, old_same is True)):
        kept = load_doc(drop) if os.path.isfile(drop) else {}
        if not (kept and same_boot(kept, doc) is True
                and not consumed(kept, load_doc(os.environ.get("WOKEN", "")))
                and len(sessions_of(kept)) > len(sessions_of(old))):
            preserve(snap_file, drop)
            notes.append("pre-drop %d %d" % (len(lost_sessions(old, doc, old_same is True)),
                                             len(sessions_of(old))))
except Exception:
    pass

tmp = os.path.join(d, ".snapshot.tmp.%d" % os.getpid())
with open(tmp, "w") as fh:
    fh.write(json.dumps(doc, indent=2) + "\n")
os.replace(tmp, snap_file)

if hist_dir:
    os.makedirs(hist_dir, exist_ok=True)
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    shutil.copy2(snap_file, os.path.join(hist_dir, "snapshot_%s.json" % ts))
    hist = sorted(glob.glob(os.path.join(hist_dir, "snapshot_*.json")))
    if keep > 0:
        for f in hist[:-keep]:
            try:
                os.unlink(f)
            except OSError:
                pass

print(len(sessions))
for n in notes:
    print(n)
PY
  SNAP_FILE="$SNAPSHOT_FILE" HIST_DIR="$HISTORY_DIR" HIST_KEEP="$HISTORY_KEEP" \
  PREV_BOOT="$PREV_BOOT_FILE" PRE_DROP="$PRE_DROP_FILE" WOKEN="$WOKEN_FILE" \
  BOOT_ID="${ident%%|*}" BOOT_TIME="${ident#*|}" LAYOUT_FILE="${1:-}" \
  CARRY_LAYOUT="$LAYOUT_CAPTURE_FAILED" \
  SCOPE="$FILTER_MODE" TRIGGER="${CLAUDE_HIBERNATE_TRIGGER:-manual}" \
  TOOL_VERSION="$CLAUDE_HIBERNATE_VERSION" python3 -c "$PY_SNAPLIB$prog" "$recs"
  rc=$?
  rm -f "$recs"
  return $rc
}

# running_index: "pid sid" per running session, machine-wide, for snapshot
# selection. Claude Code's session registry is exact and fast; only when no
# config dir has one (older Claude Code) fall back to the process heuristics,
# which take seconds on a busy machine.
running_index() {
  local d saved_mode="$FILTER_MODE"
  while IFS= read -r d; do
    if [ -d "$d/sessions" ]; then
      registry_scan 2>/dev/null | awk -F'|' '$3!="" {print $1" "$3}'
      return
    fi
  done < <(config_dirs)
  FILTER_MODE="all"
  collect_running 2>/dev/null | awk -F'|' '{print $1" "$3}'
  FILTER_MODE="$saved_mode"
}

# prepare_selection: in the calling shell (select_snapshot runs in a command
# substitution), index the running sessions and create the report file.
RUNNING_INDEX=""
SELECT_REPORT=""
prepare_selection() {
  RUNNING_INDEX=$(mktemp "${TMPDIR:-/tmp}/ch_running.XXXXXX")
  SELECT_REPORT=$(mktemp "${TMPDIR:-/tmp}/ch_select.XXXXXX")
  TMP_FILES="$TMP_FILES $RUNNING_INDEX $SELECT_REPORT"
  running_index > "$RUNNING_INDEX"
}

# select_snapshot: the snapshot wake/list should use. Path on stdout; notes
# and warnings on stderr; a "Using ...: why" line plus a table of the newest
# snapshots in $SELECT_REPORT (see prepare_selection).
#   --from current | pre-drop | prev-boot | <path>   explicit choice
#   default: snapshot.json, the newest snapshot, unless none of its sessions
#     is left to wake (all still running: it was taken AFTER the others died,
#     e.g. by an auto-snapshot right after an unplanned reboot or a crash).
#     Then the newest preserved snapshot that still has sessions to wake and
#     that no wake has used or superseded (by waking a newer snapshot):
#     pre-drop.json (this boot) or prev-boot.json (an earlier boot).
#   Waking a snapshot older than the newest one prints a warning that says
#   so; a preserved snapshot that is passed over gets a note.
select_snapshot() {
  local ident prog
  ident=$(boot_identity)
  IFS= read -r -d '' prog <<'PY' || true
snap_path = os.environ["SNAP"]
legacy = os.environ.get("LEGACY", "")
prev_path = os.environ.get("PREV", "")
drop_path = os.environ.get("DROP", "")
hist_dir = os.environ.get("HIST", "")
frm = os.environ.get("FROM", "")
home = os.environ.get("HOME", "")
now = {"boot_id": os.environ.get("BOOT_ID", ""), "boot_time": os.environ.get("BOOT_TIME", "")}
woken = load_doc(os.environ.get("WOKEN", ""))
verb = "wake will use" if os.environ.get("CMD") == "list" else "waking"
WARN_AFTER = 30 * 60      # "meaningfully older": a few auto-snapshot intervals

pids, sids = set(), set()
try:
    with open(os.environ.get("RUNNING", "")) as fh:
        for line in fh:
            f = line.split()
            if len(f) >= 2:
                pids.add(f[0])
                sids.add(f[1])
except Exception:
    pass

def describe(path, label):
    doc = load_doc(path)
    ss = sessions_of(doc)
    same = same_boot(doc, now) is True
    def running(s):
        return s.get("session_id") in sids or (same and str(s.get("pid", "")) in pids)
    wake = [s for s in ss if s.get("session_id") and s.get("cwd")
            and os.path.isdir(s["cwd"]) and not running(s)]
    return {"path": path, "label": label, "doc": doc, "t": snap_time(doc),
            "count": len(ss), "wake": len(wake)}

def key(c):
    return (c["doc"].get("snapshot_at"), str(c["doc"].get("boot_id")), c["count"]) if c else None

def tilde(p):
    return "~" + p[len(home):] if home and (p == home or p.startswith(home + "/")) else p

def name(c):
    if c["label"] == "history":
        return "history/" + os.path.basename(c["path"])
    if c["label"] in ("current", "prev-boot", "pre-drop"):
        return os.path.basename(c["path"])
    return tilde(c["path"])

def when(c):
    if c["t"] is None:
        return str(c["doc"].get("snapshot_at") or "?")
    return time.strftime("%Y-%m-%d %H:%M:%S %Z", time.localtime(c["t"]))

def n_s(n):
    return "%d session%s" % (n, "" if n == 1 else "s")

def summary(c):
    return "%s, %s, %d to wake" % (when(c), n_s(c["count"]), c["wake"])

def span(sec):
    sec = int(sec)
    d, r = divmod(sec, 86400)
    h, r = divmod(r, 3600)
    m = r // 60
    if d:
        return "%dd %dh" % (d, h)
    if h:
        return "%dh %dm" % (h, m)
    return "%dm" % m if m else "%ds" % sec

def err(msg):
    sys.stderr.write(msg + "\n")

cur = None
if os.path.isfile(snap_path):
    cur = describe(snap_path, "current")
elif legacy and os.path.isfile(legacy):
    cur = describe(legacy, "legacy")
prev = describe(prev_path, "prev-boot") if prev_path and os.path.isfile(prev_path) else None
drop = describe(drop_path, "pre-drop") if drop_path and os.path.isfile(drop_path) else None
hist = []
if hist_dir:
    hist = [describe(f, "history")
            for f in sorted(glob.glob(os.path.join(hist_dir, "snapshot_*.json")), reverse=True)]

pick, why, pending = None, "", []
if frm == "current":
    pick, why = cur, "--from current"
elif frm in ("prev-boot", "pre-drop"):
    pick, why = (prev if frm == "prev-boot" else drop), "--from " + frm
    if not pick:
        err("No %s snapshot (%s)." % (frm, prev_path if frm == "prev-boot" else drop_path))
elif frm:
    if os.path.isfile(frm):
        pick, why = describe(frm, "file"), "--from " + frm
    else:
        err("No snapshot file at %s." % frm)
elif cur:
    pick = cur
    if cur["label"] == "current":
        eligible = []
        if (prev and prev["count"] and same_boot(cur["doc"], now) is True
                and same_boot(prev["doc"], now) is False and not consumed(prev["doc"], woken)):
            eligible.append(prev)
        if (drop and drop["count"] and same_boot(drop["doc"], now) is True
                and not consumed(drop["doc"], woken)):
            eligible.append(drop)
        eligible.sort(key=lambda c: c["t"] or 0, reverse=True)
        if cur["wake"] == 0:
            pick = next((c for c in eligible if c["wake"] > 0), cur)
        pending = [c for c in eligible if c is not pick and c["wake"] > 0]
    if pick is cur and cur["wake"]:
        why = "the newest snapshot; %d of its %s %s not running" % (
            cur["wake"], n_s(cur["count"]), "is" if cur["wake"] == 1 else "are")
    elif pick is cur:
        why = "the newest snapshot (all of its sessions are still running or their directories are gone)"
    elif pick is prev:
        why = ("the snapshot from before the last reboot, not woken yet; the newer %s has "
               "nothing left to wake (its sessions are still running)" % name(cur))
    else:
        lost = len(lost_sessions(pick["doc"], cur["doc"], True))
        why = ("the last snapshot before %d of its %s disappeared, not woken yet; the newer %s "
               "has nothing left to wake (its sessions are still running)"
               % (lost, n_s(pick["count"]), name(cur)))

if not pick:
    sys.exit(0)
if pick["label"] == "legacy":
    err("Note: reading legacy snapshot at %s (new snapshots go to %s)." % (pick["path"], snap_path))

# Loud warning when the default choice is older than the newest snapshot.
dated = [c for c in [cur, drop, prev] + hist if c and c["t"] is not None]
newest = max(dated, key=lambda c: c["t"]) if dated else None
if not frm and newest and pick["t"] is not None and newest["t"] - pick["t"] > 1:
    gap = newest["t"] - pick["t"]
    to_newest = "--from current" if newest is cur else "--from " + tilde(newest["path"])
    if gap >= WARN_AFTER:
        err("")
        err("WARNING: %s an OLDER snapshot, %s older than the newest one." % (verb, span(gap)))
        err("  using : %-16s %s" % (name(pick), summary(pick)))
        err("          (%s)" % why)
        err("  newest: %-16s %s" % (name(newest), summary(newest)))
        err("  To wake the newest instead: claude-hibernate wake %s" % to_newest)
        err("")
    else:
        err("Note: %s %s, %s older than the newest snapshot, %s (%s)."
            % (verb, name(pick), span(gap), name(newest), summary(newest)))
        err("      To wake that one instead: claude-hibernate wake %s" % to_newest)
for c in pending:
    err("Note: %s (%s), saved %s, has not been woken."
        % (name(c), summary(c), "before the last reboot" if c is prev else
           "before most of its sessions disappeared"))
    err("      Wake uses the newer %s. To wake it instead: --from %s" % (name(pick), c["label"]))

# Report: the choice, then the newest snapshots (specials always shown).
rows, seen = [], set()
for c in [cur, drop, prev] + hist:
    if c and key(c) not in seen:
        seen.add(key(c))
        rows.append(c)
rows.sort(key=lambda c: c["t"] if c["t"] is not None else float("-inf"), reverse=True)
shown = [r for i, r in enumerate(rows) if i < 5 or r["label"] != "history" or key(r) == key(pick)]
report = os.environ.get("REPORT", "")
if report:
    with open(report, "w") as fh:
        fh.write("Using %s (%s): %s.\n" % (name(pick), summary(pick), why))
        fh.write("Snapshots, newest first (choose with --from current|pre-drop|prev-boot|PATH):\n")
        for r in shown:
            notes = []
            if r["label"] == "prev-boot":
                notes.append({True: "same boot", False: "earlier boot"}.get(same_boot(r["doc"], now), ""))
            if r["label"] in ("prev-boot", "pre-drop") and consumed(r["doc"], woken):
                notes.append("woken" if woken.get("snapshot_at") == r["doc"].get("snapshot_at")
                             else "superseded by a later wake")
            notes = [n for n in notes if n]
            fh.write("  %s %-9s %-23s %13s %4d to wake  %s%s\n" % (
                "*" if key(r) == key(pick) else " ", r["label"], when(r), n_s(r["count"]),
                r["wake"], tilde(r["path"]), "  (%s)" % ", ".join(notes) if notes else ""))
        if len(rows) > len(shown):
            fh.write("    ... %d older in history/\n" % (len(rows) - len(shown)))
print(pick["path"])
PY
  SNAP="$SNAPSHOT_FILE" LEGACY="$LEGACY_SNAPSHOT_FILE" PREV="$PREV_BOOT_FILE" \
  DROP="$PRE_DROP_FILE" HIST="$HISTORY_DIR" WOKEN="$WOKEN_FILE" FROM="$WAKE_FROM" \
  BOOT_ID="${ident%%|*}" BOOT_TIME="${ident#*|}" RUNNING="$RUNNING_INDEX" \
  REPORT="$SELECT_REPORT" CMD="$CMD" python3 -c "$PY_SNAPLIB$prog"
}

mark_woken() {
  # Remember which snapshot was woken, so select_snapshot stops preferring it
  # (or any older preserved snapshot).
  python3 - "$1" "$WOKEN_FILE" <<'PY' 2>/dev/null || true
import datetime, json, os, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
except Exception:
    sys.exit(0)
rec = {"snapshot_at": doc.get("snapshot_at"), "boot_id": doc.get("boot_id"),
       "woken_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds")}
os.makedirs(os.path.dirname(sys.argv[2]) or ".", exist_ok=True)
tmp = sys.argv[2] + ".tmp"
with open(tmp, "w") as fh:
    fh.write(json.dumps(rec) + "\n")
os.replace(tmp, sys.argv[2])
PY
}

# Field separator for wake records: ASCII unit separator (non-whitespace, so
# empty fields survive `read`).
US=$(printf '\037')

read_snapshot_records() {
  # $1 = snapshot path. Emits "cwd US sid US flags US kind US config_dir" per
  # session (newline-terminated); skips (with a stderr notice) sessions whose
  # cwd no longer exists. Accepts schema 1 (v0), 2 and 3.
  python3 - "$1" <<'PY'
import json, os, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
except Exception as e:
    sys.stderr.write("Could not parse snapshot: %s\n" % e)
    sys.exit(1)
for s in doc.get("sessions", []):
    cwd = s.get("cwd", "")
    sid = s.get("session_id", "")
    flags = s.get("flags", []) or []
    if not cwd or not sid:
        continue
    if not os.path.isdir(cwd):
        sys.stderr.write("Skipping (cwd gone): %s\n" % cwd)
        continue
    sys.stdout.write("\x1f".join([cwd, sid, " ".join(flags), s.get("kind") or "interactive",
                                  s.get("config_dir") or ""]) + "\n")
PY
}

# --- Resume-command construction ----------------------------------------------
# claude-as (github.com/SteveVitali/claude-as) runs one Claude Code account per
# config dir ~/.claude-<name> (marked by a .claude-as file). Its launcher does
# more than set CLAUDE_CONFIG_DIR (a permission hook for shared projects/,
# CLAUDE_AS_PROFILE, default-profile handling), so sessions that ran under a
# claude-as profile are resumed THROUGH it: `claude-as <name> --resume <id>`.
claude_as_profile() {
  # $1=config dir -> claude-as profile name (stdout), when claude-as is on
  # PATH and the dir is one of its profiles.
  [ "${CLAUDE_HIBERNATE_NO_CLAUDE_AS:-0}" = "1" ] && return 1
  command -v claude-as >/dev/null 2>&1 || return 1
  local n
  case "$1" in
    "$HOME"/.claude-*)
      n=${1#"$HOME"/.claude-}
      case "$n" in ''|*/*) return 1 ;; esac
      [ -f "$1/.claude-as" ] || return 1
      printf '%s' "$n" ;;
    *) return 1 ;;
  esac
}

shq() {
  # POSIX single-quote shell quoting; bare when the value is plainly safe.
  # (Not printf %q: bash 3.2's %q corrupts multibyte characters, which broke
  # every resume command for a non-ASCII directory such as ~/Rhēma.)
  case "$1" in
    ''|*[!A-Za-z0-9_./:=@%+,-]*)
      printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}

config_prefix() {
  # $1=config dir. "CLAUDE_CONFIG_DIR=… " when the session lives in a
  # non-default config dir (a claude-as style profile); empty otherwise.
  if [ -n "$1" ] && [ "$1" != "$HOME/.claude" ]; then
    printf 'CLAUDE_CONFIG_DIR=%s ' "$(shq "$1")"
  fi
}

resume_cmd() {
  # $1=sid $2=flags $3=config dir [$4=bg] — the claude invocation (no cd; for
  # cwd-aware backends). Account selection, in order: --profile (everything
  # under one claude-as profile), the session's own claude-as profile, else
  # CLAUDE_CONFIG_DIR=<its config dir> for non-default dirs.
  local out f prof
  if [ -n "$WAKE_PROFILE" ]; then
    out="claude-as $(shq "$WAKE_PROFILE")"
  elif [ -z "${CLAUDE_HIBERNATE_CLAUDE_CMD:-}" ] && prof=$(claude_as_profile "${3:-}"); then
    out="claude-as $(shq "$prof")"
  else
    out="$(config_prefix "${3:-}")${CLAUDE_HIBERNATE_CLAUDE_CMD:-claude}"
  fi
  [ "${4:-}" = "bg" ] && out="$out --bg"
  out="$out --resume $1"
  set -f
  for f in $2; do out="$out $(shq "$f")"; done
  set +f
  [ "$FORK" = "1" ] && out="$out --fork-session"
  printf '%s' "$out"
}

shell_cmd() {
  # $1=cwd $2=sid $3=flags $4=config dir [$5=bg] — full `cd … && claude …`.
  printf 'cd %s && %s' "$(shq "$1")" "$(resume_cmd "$2" "$3" "${4:-}" "${5:-}")"
}

# --- Launchers ----------------------------------------------------------------
launcher_available() {
  case "$1" in
    tmux)      command -v tmux >/dev/null 2>&1 ;;
    iterm2)    { [ -d "/Applications/iTerm.app" ] || [ -d "$HOME/Applications/iTerm.app" ]; } \
                 && command -v "$OSA_CMD" >/dev/null 2>&1 ;;
    terminal)  { [ -d "/Applications/Utilities/Terminal.app" ] || [ -d "/System/Applications/Utilities/Terminal.app" ]; } \
                 && command -v "$OSA_CMD" >/dev/null 2>&1 ;;
    kitty)     command -v kitty >/dev/null 2>&1 || [ -d "/Applications/kitty.app" ] ;;
    wezterm)   command -v wezterm >/dev/null 2>&1 ;;
    alacritty) command -v alacritty >/dev/null 2>&1 ;;
    gnome-terminal) command -v gnome-terminal >/dev/null 2>&1 ;;
    konsole)   command -v konsole >/dev/null 2>&1 ;;
    print)     return 0 ;;
    *)         return 1 ;;
  esac
}

resolve_launcher() {
  if [ "$LAUNCHER" != "auto" ]; then
    case " $LAUNCHERS " in
      *" $LAUNCHER "*) ;;
      *) die "Unknown launcher: $LAUNCHER (valid: $LAUNCHERS auto)" ;;
    esac
    launcher_available "$LAUNCHER" || die "Requested launcher '$LAUNCHER' is not available on this machine."
    printf '%s\n' "$LAUNCHER"; return
  fi
  if [ -n "${TMUX:-}" ] && launcher_available tmux; then printf 'tmux\n'; return; fi
  local order l
  if [ "$OS_NAME" = "Darwin" ]; then
    order="iterm2 kitty wezterm alacritty terminal"
  else
    order="gnome-terminal konsole kitty wezterm alacritty tmux"
  fi
  for l in $order; do
    if launcher_available "$l"; then printf '%s\n' "$l"; return; fi
  done
  printf 'print\n'
}

# Each launcher reads NUL-delimited "cwd US sid US flags US config_dir"
# records from $1 (US = ASCII unit separator).

launch_print() {
  local cwd sid flags cfg
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    printf '%s\n' "$(shell_cmd "$cwd" "$sid" "$flags" "$cfg")"
  done < "$1"
}

launch_tmux() {
  local recfile="$1" cwd sid flags cfg name wname cmd n i
  if [ -n "${TMUX:-}" ]; then
    n=0
    while IFS="$US" read -r -d '' cwd sid flags cfg; do
      wname=$(basename "$cwd")
      cmd="$(resume_cmd "$sid" "$flags" "$cfg"); exec \${SHELL:-/bin/sh}"
      tmux new-window -c "$cwd" -n "$wname" "$cmd"
      n=$((n + 1))
    done < "$recfile"
    info "Opened $n tmux window(s) in the current session."
  else
    name="claude-wake"
    i=2
    while tmux has-session -t "=$name" 2>/dev/null; do
      name="claude-wake-$i"
      i=$((i + 1))
    done
    n=0
    while IFS="$US" read -r -d '' cwd sid flags cfg; do
      wname=$(basename "$cwd")
      cmd="$(resume_cmd "$sid" "$flags" "$cfg"); exec \${SHELL:-/bin/sh}"
      if [ "$n" = "0" ]; then
        tmux new-session -d -s "$name" -c "$cwd" -n "$wname" "$cmd"
      else
        tmux new-window -t "$name" -c "$cwd" -n "$wname" "$cmd"
      fi
      n=$((n + 1))
    done < "$recfile"
    info "Started tmux session '$name' with $n window(s). Attach with:"
    info "  tmux attach -t $name"
  fi
}

# iTerm2: all sessions as a 2-column pane grid in ONE new window. The
# AppleScript is generated by Python because iTerm2 splits form a binary tree —
# an even grid needs per-pane bookkeeping. Test seam: CLAUDE_HIBERNATE_OSA_CMD.
launch_iterm2() {
  local recfile="$1" cmdfile cwd sid flags cfg
  cmdfile=$(mktemp "${TMPDIR:-/tmp}/ch_osacmds.XXXXXX")
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    printf '%s\0' "$(shell_cmd "$cwd" "$sid" "$flags" "$cfg")"
  done < "$recfile" > "$cmdfile"
  python3 - "$cmdfile" <<'PY' | "$OSA_CMD"
import math
import sys

with open(sys.argv[1], "rb") as fh:
    cmds = [c for c in fh.read().decode("utf-8", "replace").split("\0") if c != ""]
if not cmds:
    sys.exit(0)

def esc(s):
    # Escape for an AppleScript double-quoted string literal.
    return s.replace("\\", "\\\\").replace('"', '\\"')

# Build rows FIRST as a stacked column of full-width panes, THEN split each
# row vertically — this keeps rows equal-height (splitting a half-width pane
# horizontally would make one pane span two rows).
n = len(cmds)
rows = math.ceil(n / 2)

lines = ['tell application "iTerm2"', "  activate",
         "  set newWindow to (create window with default profile)",
         "  set row0 to (current session of newWindow)"]

for r in range(1, rows):
    lines.append("  tell row%d to set row%d to (split horizontally with default profile)" % (r - 1, r))

for r in range(rows):
    left_idx = 2 * r
    right_idx = 2 * r + 1
    lines.append('  tell row%d to write text "%s"' % (r, esc(cmds[left_idx])))
    if right_idx < n:
        lines.append("  tell row%d to set row%dR to (split vertically with default profile)" % (r, r))
        lines.append('  tell row%dR to write text "%s"' % (r, esc(cmds[right_idx])))

lines.append("end tell")
print("\n".join(lines))
PY
  rm -f "$cmdfile"
}

launch_terminal() {
  # Terminal.app cannot script arbitrary panes, and scripting real tabs needs
  # System Events accessibility permissions — so: ONE WINDOW per session.
  local recfile="$1" cwd sid flags cfg cmd esc
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    cmd=$(shell_cmd "$cwd" "$sid" "$flags" "$cfg")
    esc=$(printf '%s' "$cmd" | sed 's/\\/\\\\/g; s/"/\\"/g')
    "$OSA_CMD" <<OSA
tell application "Terminal"
  activate
  do script "$esc"
end tell
OSA
  done < "$recfile"
}

launch_kitty() {
  local recfile="$1" cwd sid flags cfg shell
  shell="${SHELL:-/bin/sh}"
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    if command -v kitty >/dev/null 2>&1; then
      kitty --detach --directory "$cwd" "$shell" -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec $shell" 2>/dev/null \
        || open -na kitty.app --args --directory "$cwd" "$shell" -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec $shell"
    else
      open -na kitty.app --args --directory "$cwd" "$shell" -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec $shell"
    fi
  done < "$recfile"
}

launch_wezterm() {
  local recfile="$1" cwd sid flags cfg shell
  shell="${SHELL:-/bin/sh}"
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    if wezterm cli list >/dev/null 2>&1; then
      wezterm cli spawn --cwd "$cwd" -- "$shell" -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec $shell" >/dev/null
    else
      wezterm start --cwd "$cwd" -- "$shell" -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec $shell" >/dev/null 2>&1 &
    fi
  done < "$recfile"
}

launch_alacritty() {
  local recfile="$1" cwd sid flags cfg shell
  shell="${SHELL:-/bin/sh}"
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    if ! alacritty msg create-window --working-directory "$cwd" -e "$shell" -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec $shell" 2>/dev/null; then
      alacritty --working-directory "$cwd" -e "$shell" -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec $shell" >/dev/null 2>&1 &
    fi
  done < "$recfile"
}

launch_gnome_terminal() {
  local recfile="$1" cwd sid flags cfg
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    gnome-terminal --tab --working-directory="$cwd" -- bash -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec bash"
  done < "$recfile"
}

launch_konsole() {
  local recfile="$1" cwd sid flags cfg
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    konsole --new-tab --workdir "$cwd" -e bash -lc "$(resume_cmd "$sid" "$flags" "$cfg"); exec bash" >/dev/null 2>&1 &
  done < "$recfile"
}

dispatch_launcher() {
  local launcher="$1" recfile="$2"
  case "$launcher" in
    tmux)           launch_tmux "$recfile" ;;
    iterm2)         info "Waking sessions as a 2-column pane grid in a new iTerm2 window..."
                    launch_iterm2 "$recfile" ;;
    terminal)       info "Waking sessions as Terminal.app windows (one per session)..."
                    launch_terminal "$recfile" ;;
    kitty)          info "Waking sessions as kitty windows..."
                    launch_kitty "$recfile" ;;
    wezterm)        info "Waking sessions in WezTerm..."
                    launch_wezterm "$recfile" ;;
    alacritty)      info "Waking sessions as Alacritty windows..."
                    launch_alacritty "$recfile" ;;
    gnome-terminal) info "Waking sessions as GNOME Terminal tabs..."
                    launch_gnome_terminal "$recfile" ;;
    konsole)        info "Waking sessions as Konsole tabs..."
                    launch_konsole "$recfile" ;;
    print)          launch_print "$recfile" ;;
  esac
}

# --- Terminal layouts (iTerm2) -------------------------------------------------
# hibernate --all records every iTerm2 window: frame, full-screen state, tabs,
# and each tab's exact split tree with per-pane size, profile and font. Each
# pane is tied to the Claude session running in it (by tty); panes running
# something else keep their cwd and foreground command. wake rebuilds the same
# windows, resumes each session in its own pane, cd's the other panes back and
# TYPES (never runs) their previous command.
#
# Reading the split tree needs iTerm2's Python API: AppleScript only exposes a
# flat pane list, which cannot tell a 2x2 grid split by columns from one split
# by rows. `claude-hibernate iterm setup` installs the `iterm2` module into a
# private venv. Without it, capture is skipped (wake falls back to a grid);
# restore of an existing layout falls back to AppleScript (same tree, sizes
# not adjusted).

iterm_python() {
  local py="${CLAUDE_HIBERNATE_ITERM_PYTHON:-$ITERM_VENV/bin/python}"
  [ -x "$py" ] || return 1
  "$py" -c 'import iterm2' >/dev/null 2>&1 || return 1
  printf '%s\n' "$py"
}

iterm_running() {
  # Never start iTerm2 just to look at it: a capture only talks to a running
  # instance (asking for an API cookie via AppleScript would launch it).
  # (ps, not pgrep: macOS pgrep can miss GUI app processes.)
  # shellcheck disable=SC2009
  [ "$OS_NAME" = "Darwin" ] && ps -axo comm= 2>/dev/null | grep -q '/iTerm[^/]*\.app/Contents/MacOS/iTerm2$'
}

# The helper runs under the iterm2-enabled python: `capture` prints the raw
# window/tab/split tree as JSON; `restore <plan.json>` rebuilds a plan.
iterm_helper_py() {
  cat <<'PY'
import asyncio, json, os, sys
import iterm2

TIMEOUT = float(os.environ.get("CLAUDE_HIBERNATE_ITERM_TIMEOUT", "90"))

def dump(n):
    if isinstance(n, iterm2.Splitter):
        return {"split": "vertical" if n.vertical else "horizontal",
                "children": [dump(c) for c in n.children]}
    return {"guid": n.session_id, "cols": n.grid_size.width, "rows": n.grid_size.height}

def leaves_of(n, out):
    if "children" in n:
        for c in n["children"]:
            leaves_of(c, out)
    else:
        out.append(n)
    return out

async def capture(conn):
    app = await iterm2.async_get_app(conn)
    wins = []
    for w in app.terminal_windows:
        fr = await w.async_get_frame()
        try:
            fullscreen = bool(await w.async_get_fullscreen())
        except Exception:
            fullscreen = False
        tabs = []
        for t in w.tabs:
            root = dump(t.root)
            for leaf in leaves_of(root, []):
                s = app.get_session_by_id(leaf["guid"])
                if s is None:
                    continue
                try:
                    leaf["tty"] = await s.async_get_variable("tty") or ""
                except Exception:
                    leaf["tty"] = ""
                try:
                    p = await s.async_get_profile()
                    leaf["profile"] = p.name or ""
                    leaf["font"] = p.normal_font or ""
                except Exception:
                    pass
            tabs.append({"root": root})
        cur = 0
        for i, t in enumerate(w.tabs):
            if w.current_tab is not None and t.tab_id == w.current_tab.tab_id:
                cur = i
        wins.append({"frame": [fr.origin.x, fr.origin.y, fr.size.width, fr.size.height],
                     "fullscreen": fullscreen, "current_tab": cur, "tabs": tabs})
    return {"windows": wins}

async def make_window(conn, profile):
    try:
        win = await iterm2.Window.async_create(conn, profile=profile or None)
    except Exception:
        win = await iterm2.Window.async_create(conn)
    app = await iterm2.async_get_app(conn)
    await app.async_refresh()
    return app.get_window_by_id(win.window_id) or win

async def split(session, vertical, profile):
    try:
        return await session.async_split_pane(vertical=vertical, profile=profile or None)
    except Exception:
        return await session.async_split_pane(vertical=vertical)

async def build(node, session, out):
    if "children" not in node:
        out.append((node, session))
        return
    kids = node["children"]
    sessions, cur = [session], session
    first = leaves_of(node, [])[0]
    for _ in kids[1:]:
        cur = await split(cur, node["split"] == "vertical", first.get("profile"))
        sessions.append(cur)
    for k, s in zip(kids, sessions):
        await build(k, s, out)

async def size_tab(tab, placed):
    for node, s in placed:
        if node.get("cols") and node.get("rows"):
            s.preferred_size = iterm2.Size(int(node["cols"]), int(node["rows"]))
    await tab.async_update_layout()

async def restore(conn, plan):
    panes = 0
    for w in plan.get("windows", []):
        first_leaf = leaves_of(w["tabs"][0]["root"], [])[0]
        win = await make_window(conn, first_leaf.get("profile"))
        all_tabs = []
        for ti, t in enumerate(w["tabs"]):
            if ti == 0:
                tab = win.tabs[0]
            else:
                try:
                    tab = await win.async_create_tab(profile=leaves_of(t["root"], [])[0].get("profile") or None)
                except Exception:
                    tab = await win.async_create_tab()
            placed = []
            await build(t["root"], tab.current_session or tab.sessions[0], placed)
            for node, s in placed:
                if node.get("font"):
                    try:
                        lp = iterm2.LocalWriteOnlyProfile()
                        lp.set_normal_font(node["font"])
                        await s.async_set_profile_properties(lp)
                    except Exception:
                        pass
            all_tabs.append((tab, placed))
        fr = w.get("frame")
        if fr and len(fr) == 4:
            try:
                await win.async_set_frame(iterm2.Frame(iterm2.Point(fr[0], fr[1]), iterm2.Size(fr[2], fr[3])))
            except Exception:
                pass
        if w.get("fullscreen"):
            try:
                await win.async_set_fullscreen(True)
                await asyncio.sleep(2.0)       # let the full-screen animation settle
            except Exception:
                pass
        for tab, placed in all_tabs:
            await size_tab(tab, placed)
        for tab, placed in all_tabs:
            for node, s in placed:
                for text, newline in node.get("send", []):
                    await s.async_send_text(text + ("\n" if newline else ""))
                panes += 1
        cur = w.get("current_tab", 0)
        if 0 < cur < len(all_tabs):
            try:
                await all_tabs[cur][0].async_activate()
            except Exception:
                pass
    return {"windows": len(plan.get("windows", [])), "panes": panes}

def main():
    mode = sys.argv[1]
    async def run(conn):
        if mode == "capture":
            res = await asyncio.wait_for(capture(conn), TIMEOUT)
        else:
            with open(sys.argv[2]) as fh:
                plan = json.load(fh)
            res = await asyncio.wait_for(restore(conn, plan), TIMEOUT)
        print(json.dumps(res))
    iterm2.run_until_complete(run, retry=False)

main()
PY
}

# capture_layouts <records-file>: print the layouts JSON for the snapshot
# ({"iterm2": {...}}), or nothing. Only for --all snapshots: a layout is a
# whole-screen thing, and a --repo snapshot does not own every pane in it.
LAYOUT_CAPTURE_FAILED=0
capture_layouts() {
  # (Call without a subshell — e.g. `capture_layouts f > out` — so that
  # LAYOUT_CAPTURE_FAILED reaches write_snapshot.)
  [ "$FILTER_MODE" = "all" ] || return 0
  [ "$NO_LAYOUT" = "1" ] && return 0
  [ "${CLAUDE_HIBERNATE_NO_LAYOUT:-0}" = "1" ] && return 0
  local recs="$1" rawf py
  rawf=$(mktemp "${TMPDIR:-/tmp}/ch_layout.XXXXXX")
  if [ -n "${CLAUDE_HIBERNATE_ITERM_CAPTURE_FIXTURE:-}" ]; then
    cat "$CLAUDE_HIBERNATE_ITERM_CAPTURE_FIXTURE" > "$rawf"     # test seam
    [ -s "$rawf" ] || LAYOUT_CAPTURE_FAILED=1                  # empty = failed capture
  elif iterm_running; then
    if py=$(iterm_python); then
      if ! iterm_helper_py | "$py" - capture > "$rawf" 2>>"$STATE_DIR/layout.log"; then
        : > "$rawf"
        LAYOUT_CAPTURE_FAILED=1
        printf '%s capture failed (iTerm2 Python API); keeping the previous layout\n' "$(date '+%F %T')" >> "$STATE_DIR/layout.log"
      fi
    else
      LAYOUT_CAPTURE_FAILED=1
      printf '%s iTerm2 is running but the layout runtime is missing; run: claude-hibernate iterm setup\n' "$(date '+%F %T')" >> "$STATE_DIR/layout.log"
    fi
  fi
  if [ -s "$rawf" ]; then
    python3 - "$rawf" "$recs" <<'PY'
import datetime, json, os, subprocess, sys

try:
    with open(sys.argv[1]) as fh:
        raw = json.load(fh)
except Exception:
    sys.exit(0)

# tty -> interactive session (from the records just collected)
by_tty = {}
with open(sys.argv[2]) as fh:
    for line in fh:
        p = line.rstrip("\n").split("|", 9)
        if len(p) == 10 and p[8] and p[6] != "bg":
            by_tty[p[8]] = {"session_id": p[2], "cwd": p[1]}

procs = {}
try:
    out = subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,tty=,stat=,args="],
                         capture_output=True, text=True, timeout=30).stdout
except Exception:
    out = ""
for line in out.splitlines():
    f = line.split(None, 4)
    if len(f) < 4 or not f[0].isdigit():
        continue
    procs[int(f[0])] = {"pid": int(f[0]), "ppid": int(f[1]) if f[1].isdigit() else 0,
                        "tty": f[2], "stat": f[3], "args": f[4] if len(f) > 4 else ""}

def cwd_of(pid):
    try:
        out = subprocess.run(["lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"],
                             capture_output=True, text=True, timeout=15).stdout
    except Exception:
        return ""
    for l in out.splitlines():
        if l.startswith("n"):
            return l[1:]
    return ""

def is_shell(args):
    tok = (args.split() or [""])[0]
    base = os.path.basename(tok.lstrip("-"))
    return tok.startswith("-") or base in ("zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "nu", "xonsh")

def pane_state(tty):
    on = [p for p in procs.values() if p["tty"] == tty]
    if not on:
        return {}
    pids = set(p["pid"] for p in on)
    shells = [p for p in on if is_shell(p["args"]) and p["args"].startswith("-")] or \
             [p for p in on if is_shell(p["args"]) and p["ppid"] not in pids] or \
             [p for p in on if p["ppid"] not in pids]
    shell = min(shells, key=lambda p: p["pid"]) if shells else None
    fg = [p for p in on if "+" in p["stat"]]
    fgset = set(p["pid"] for p in fg)
    top = [p for p in fg if p["ppid"] not in fgset and (shell is None or p["pid"] != shell["pid"])]
    st = {}
    if top:
        job = top[0]
        st["command"] = " ".join(job["args"].split())
        st["cwd"] = cwd_of(job["pid"]) or (cwd_of(shell["pid"]) if shell else "")
    elif shell:
        st["cwd"] = cwd_of(shell["pid"])
    return st

def annotate(n):
    if "children" in n:
        for c in n["children"]:
            annotate(c)
        return
    tty = os.path.basename(n.pop("tty", "") or "")
    n.pop("guid", None)
    if tty:
        n["tty"] = tty
    if tty in by_tty:
        n.update(by_tty[tty])
    elif tty:
        n.update({k: v for k, v in pane_state(tty).items() if v})

wins = raw.get("windows") or []
for w in wins:
    for t in w.get("tabs", []):
        annotate(t["root"])
if wins:
    print(json.dumps({"iterm2": {
        "captured_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "windows": wins}}))
PY
  fi
  rm -f "$rawf"
}

# layout_summary <snapshot>: one line per window, e.g.
#   iTerm2 window 1 (full screen) tab 1: 4 columns [3|3|3|5] — 14 panes (11 claude)
layout_summary() {
  python3 - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
except Exception:
    sys.exit(0)
lay = (doc.get("layouts") or {}).get("iterm2") or {}
def leaves(n):
    return sum((leaves(c) for c in n["children"]), []) if "children" in n else [n]
def shape(n):
    if "children" not in n:
        return "1"
    kids = n["children"]
    if n["split"] == "vertical" and all("children" not in c or c["split"] == "horizontal" for c in kids):
        return "%d columns [%s]" % (len(kids), "|".join(str(len(leaves(c))) for c in kids))
    if n["split"] == "horizontal" and all("children" not in c or c["split"] == "vertical" for c in kids):
        return "%d rows [%s]" % (len(kids), "|".join(str(len(leaves(c))) for c in kids))
    return "nested splits"
for wi, w in enumerate(lay.get("windows", []), 1):
    for ti, t in enumerate(w.get("tabs", []), 1):
        ls = leaves(t["root"])
        nc = sum(1 for l in ls if l.get("session_id"))
        print("iTerm2 window %d%s tab %d: %s, %d pane(s) (%d claude, %d other)" % (
            wi, " (full screen)" if w.get("fullscreen") else "", ti, shape(t["root"]),
            len(ls), nc, len(ls) - nc))
PY
}

has_iterm_layout() {
  python3 - "$1" <<'PY' 2>/dev/null
import json, sys
with open(sys.argv[1]) as fh:
    doc = json.load(fh)
sys.exit(0 if ((doc.get("layouts") or {}).get("iterm2") or {}).get("windows") else 1)
PY
}

# launch_iterm2_layout <snapshot> <recfile>: rebuild the captured iTerm2
# windows; sessions that had no pane in them get the usual grid window.
launch_iterm2_layout() {
  local snap="$1" recfile="$2" cmdmap plan extras extrafile py res cwd sid flags cfg
  cmdmap=$(mktemp "${TMPDIR:-/tmp}/ch_cmdmap.XXXXXX")
  plan=$(mktemp "${TMPDIR:-/tmp}/ch_plan.XXXXXX")
  extrafile=$(mktemp "${TMPDIR:-/tmp}/ch_extra.XXXXXX")
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    printf '%s\037%s\n' "$sid" "$(shell_cmd "$cwd" "$sid" "$flags" "$cfg")"
  done < "$recfile" > "$cmdmap"

  if ! extras=$(python3 - "$snap" "$cmdmap" "$plan" <<'PY'
import json, os, shlex, sys
with open(sys.argv[1]) as fh:
    doc = json.load(fh)
cmds = {}
with open(sys.argv[2]) as fh:
    for line in fh:
        sid, _, cmd = line.rstrip("\n").partition("\x1f")
        if sid:
            cmds[sid] = cmd
placed = set()
def plan_leaf(n):
    out = {k: n[k] for k in ("cols", "rows", "profile", "font") if n.get(k)}
    sid, cwd = n.get("session_id"), n.get("cwd") or ""
    send = []
    if sid and sid in cmds and sid not in placed:
        placed.add(sid)
        send.append([cmds[sid], True])
    else:
        if cwd and os.path.isdir(cwd):
            send.append(["cd " + shlex.quote(cwd), True])
        if not sid and n.get("command"):
            send.append([n["command"], False])     # typed, never run
    out["send"] = send
    return out
def plan_node(n):
    if "children" in n:
        return {"split": n["split"], "children": [plan_node(c) for c in n["children"]]}
    return plan_leaf(n)
wins = []
for w in ((doc.get("layouts") or {}).get("iterm2") or {}).get("windows", []):
    tabs = [{"root": plan_node(t["root"])} for t in w.get("tabs", [])]
    if tabs:
        wins.append({"frame": w.get("frame"), "fullscreen": w.get("fullscreen", False),
                     "current_tab": w.get("current_tab", 0), "tabs": tabs})
with open(sys.argv[3], "w") as fh:
    json.dump({"windows": wins}, fh)
for sid in cmds:
    if sid not in placed:
        print(sid)
PY
); then
    err "Could not build a plan from the captured layout; using a plain grid."
    rm -f "$cmdmap" "$plan" "$extrafile"
    launch_iterm2 "$recfile"
    return
  fi
  info "Restoring the captured iTerm2 layout..."
  if [ "$OSA_CMD" = "/usr/bin/osascript" ] && ! iterm_running; then
    # After a reboot iTerm2 may not be up yet; the Python API needs it running.
    open -a iTerm >/dev/null 2>&1 || open -a iTerm2 >/dev/null 2>&1 || true
    local waited=0
    while ! iterm_running && [ "$waited" -lt 30 ]; do sleep 1; waited=$((waited + 1)); done
    sleep 3
  fi
  if py=$(iterm_python) && res=$(iterm_helper_py | "$py" - restore "$plan" 2>>"$STATE_DIR/layout.log"); then
    info "Rebuilt $(printf '%s' "$res" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("%d window(s), %d pane(s)" % (d["windows"], d["panes"]))' 2>/dev/null) via the iTerm2 Python API."
  else
    [ -n "$(iterm_python)" ] && err "iTerm2 Python API restore failed (see $STATE_DIR/layout.log); using AppleScript."
    python3 - "$plan" <<'PY' | "$OSA_CMD"
import json, sys
with open(sys.argv[1]) as fh:
    plan = json.load(fh)
def esc(s):
    return s.replace("\\", "\\\\").replace('"', '\\"')
lines = ['tell application "iTerm2"', "  activate"]
counter = [0]
def var():
    counter[0] += 1
    return "s%d" % counter[0]
def build(n, v):
    if "children" not in n:
        for text, newline in n.get("send", []):
            lines.append('  tell %s to write text "%s"%s' % (v, esc(text), "" if newline else " newline no"))
        return
    vs, cur = [v], v
    for _ in n["children"][1:]:
        nv = var()
        lines.append("  tell %s to set %s to (split %s with default profile)" % (
            cur, nv, "vertically" if n["split"] == "vertical" else "horizontally"))
        vs.append(nv)
        cur = nv
    for c, cv in zip(n["children"], vs):
        build(c, cv)
for wi, w in enumerate(plan["windows"]):
    lines.append("  set w%d to (create window with default profile)" % wi)
    for ti, t in enumerate(w["tabs"]):
        if ti:
            lines.append("  tell w%d to create tab with default profile" % wi)
        v = var()
        lines.append("  set %s to (current session of w%d)" % (v, wi))
        build(t["root"], v)
lines.append("end tell")
print("\n".join(lines))
PY
  fi

  if [ -n "$extras" ]; then
    while IFS="$US" read -r -d '' cwd sid flags cfg; do
      case "
$extras
" in *"
$sid
"*) printf '%s\037%s\037%s\037%s\0' "$cwd" "$sid" "$flags" "$cfg" ;; esac
    done < "$recfile" > "$extrafile"
    info "$(printf '%s\n' "$extras" | grep -c .) session(s) had no pane in the captured layout; opening them in a grid window..."
    launch_iterm2 "$extrafile"
  fi
  rm -f "$cmdmap" "$plan" "$extrafile"
}

# launch_bg <recfile>: restart background sessions with `claude --bg
# --resume <id>` (same id, back in the background; Claude Code's own
# `claude agents` / `claude attach` then manage them).
launch_bg() {
  local recfile="$1" cmds cwd sid flags cfg
  cmds=$(mktemp "${TMPDIR:-/tmp}/ch_bg.XXXXXX")
  while IFS="$US" read -r -d '' cwd sid flags cfg; do
    printf '%s\0' "$(shell_cmd "$cwd" "$sid" "$flags" "$cfg" bg)"
  done < "$recfile" > "$cmds"
  QUIET="$QUIET" LOG="$STATE_DIR/wake-bg.log" python3 - "$cmds" <<'PY'
import os, subprocess, sys
with open(sys.argv[1], "rb") as fh:
    cmds = [c for c in fh.read().decode("utf-8", "replace").split("\0") if c]
ok = 0
os.makedirs(os.path.dirname(os.environ["LOG"]), exist_ok=True)
with open(os.environ["LOG"], "a") as log:
    for c in cmds:
        log.write("$ %s\n" % c)
        log.flush()
        try:
            r = subprocess.run(["/bin/bash", "-c", c], stdin=subprocess.DEVNULL,
                               stdout=log, stderr=log, timeout=120)
            if r.returncode == 0:
                ok += 1
            else:
                sys.stderr.write("Background resume failed (exit %d): %s\n" % (r.returncode, c))
        except subprocess.TimeoutExpired:
            sys.stderr.write("Background resume timed out: %s\n" % c)
if os.environ.get("QUIET") != "1" and cmds:
    print("Restarted %d of %d background session(s) (claude agents lists them; log: %s)." % (
        ok, len(cmds), os.environ["LOG"]))
PY
  rm -f "$cmds"
}

# --- Commands ------------------------------------------------------------------

profile_label() {
  # Display name for a config dir: "-" (unknown/default), "default", or the
  # profile suffix of ~/.claude-<name>.
  case "$1" in
    "") printf '%s' "-" ;;
    "$HOME/.claude") printf 'default' ;;
    *) local b; b=$(basename "$1"); b=${b#.claude-}; printf '%s' "$b" ;;
  esac
}

# shellcheck disable=SC2059  # $fmt is our own constant format string
print_session_table() {
  # stdin: collect_running records. $1 = "live" to include the PID column.
  local mode="${1:-snapshot}" pid cwd sid branch source flags kind cfg tty summary short_cwd prof fmt
  fmt='%-30s  %-36s  %-20s  %-9s  %-4s  %-9s  %-30s  %s\n'
  if [ "$mode" = "live" ]; then
    printf "%-7s  $fmt" "PID" "CWD" "SESSION ID" "BRANCH" "SRC" "KIND" "PROFILE" "FLAGS" "SUMMARY"
    printf "%-7s  $fmt" "-------" "------------------------------" "------------------------------------" \
      "--------------------" "---------" "----" "---------" "------------------------------" "-------"
  else
    printf "$fmt" "CWD" "SESSION ID" "BRANCH" "SRC" "KIND" "PROFILE" "FLAGS" "SUMMARY"
    printf "$fmt" "------------------------------" "------------------------------------" \
      "--------------------" "---------" "----" "---------" "------------------------------" "-------"
  fi
  while IFS='|' read -r pid cwd sid branch source flags kind cfg tty summary; do
    [ -z "$pid" ] && continue
    short_cwd=$(printf '%s' "$cwd" | sed "s#^$HOME#~#")
    prof=$(profile_label "$cfg")
    [ "$kind" = "interactive" ] && kind="int"
    [ ${#branch} -gt 20 ] && branch="${branch:0:19}…"
    if [ "$mode" = "live" ]; then
      printf "%-7s  $fmt" "$pid" "$short_cwd" "$sid" "$branch" "$source" "$kind" "$prof" "$flags" "$summary"
    else
      printf "$fmt" "$short_cwd" "$sid" "$branch" "$source" "$kind" "$prof" "$flags" "$summary"
    fi
  done
}

cmd_hibernate() {
  if [ "$DRY_RUN" = "1" ]; then
    collect_running | print_session_table live
    exit 0
  fi
  local rows out n recs layoutf nbg kind lost total
  rows=$(collect_running)
  if [ -z "$rows" ]; then
    info "No running sessions matched (scope=$FILTER_MODE). Snapshot not written."
    exit 0
  fi
  ensure_state_dirs
  recs=$(mktemp "${TMPDIR:-/tmp}/ch_recs.XXXXXX")
  layoutf=$(mktemp "${TMPDIR:-/tmp}/ch_layouts.XXXXXX")
  printf '%s\n' "$rows" > "$recs"
  capture_layouts "$recs" > "$layoutf" 2>>"$STATE_DIR/layout.log"
  out=$(write_snapshot "$layoutf" < "$recs") || { rm -f "$recs" "$layoutf"; die "Failed to write snapshot."; }
  n=$(printf '%s\n' "$out" | head -n 1)
  nbg=$(awk -F'|' '$7=="bg"' "$recs" | grep -c . || true)
  rm -f "$recs" "$layoutf"
  while read -r kind lost total; do
    case "$kind" in
      prev-boot) info "Saved the snapshot from the previous boot as $PREV_BOOT_FILE." ;;
      pre-drop)  info "$lost of the previous snapshot's $total sessions are gone; saved it as $PRE_DROP_FILE." ;;
    esac
  done < <(printf '%s\n' "$out" | sed 1d)
  info "Hibernated $n session(s) ($nbg background) (scope=$FILTER_MODE) to $SNAPSHOT_FILE"
  if [ "$QUIET" != "1" ]; then layout_summary "$SNAPSHOT_FILE" | sed 's/^/  layout: /'; fi
  info "History kept in $HISTORY_DIR (last $HISTORY_KEEP)."
}

cmd_list() {
  if [ "$LIVE" = "1" ]; then
    collect_running | print_session_table live
    exit 0
  fi
  local snap
  prepare_selection
  snap=$(select_snapshot)
  [ -n "$snap" ] || die "No snapshot file at $SNAPSHOT_FILE. Run 'hibernate' first."
  cat "$SELECT_REPORT"
  python3 - "$snap" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
except Exception as e:
    sys.stderr.write("Could not parse snapshot: %s\n" % e)
    sys.exit(1)
print("snapshot_at: %s   scope: %s   trigger: %s   count: %s" % (
    doc.get("snapshot_at", "?"), doc.get("scope", "?"),
    doc.get("trigger", "manual"), doc.get("count", len(doc.get("sessions", [])))))
PY
  layout_summary "$snap" | sed 's/^/layout: /'
  # Render sessions via the shared table (pid column omitted).
  python3 - "$snap" <<'PY' | print_session_table snapshot
import json, sys
with open(sys.argv[1]) as fh:
    doc = json.load(fh)
for s in doc.get("sessions", []):
    sys.stdout.write("%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n" % (
        s.get("pid", "-"), s.get("cwd", ""), s.get("session_id", ""),
        s.get("branch", ""), s.get("source", ""),
        " ".join(s.get("flags", []) or []), s.get("kind", "interactive"),
        s.get("config_dir", ""), s.get("tty", ""),
        (s.get("summary", "") or "").replace("|", "/")))
PY
}

cmd_wake() {
  if [ -n "$WAKE_PROFILE" ] && ! command -v claude-as >/dev/null 2>&1; then
    die "--profile needs claude-as on PATH (github.com/SteveVitali/claude-as)."
  fi
  local recfile bgfile
  recfile=$(mktemp "${TMPDIR:-/tmp}/ch_wake.XXXXXX")
  bgfile=$(mktemp "${TMPDIR:-/tmp}/ch_wakebg.XXXXXX")
  TMP_FILES="$TMP_FILES $recfile $bgfile"

  local snap="" pid cwd sid branch source flags kind cfg tty summary
  if [ "$LIVE" = "1" ]; then
    if [ "$DRY_RUN" = "0" ] && [ "$FORK" = "0" ]; then
      err "wake --live needs --dry-run (print resume commands) or --fork (open"
      err "forked duplicates): plain wake would attach a second process to a"
      err "session id that is still live."
      exit 2
    fi
    while IFS='|' read -r pid cwd sid branch source flags kind cfg tty summary; do
      [ -z "$pid" ] && continue
      if [ "$kind" = "bg" ]; then
        [ "$NO_BG" = "1" ] && continue
        printf '%s\037%s\037%s\037%s\0' "$cwd" "$sid" "$flags" "$cfg" >> "$bgfile"
      else
        printf '%s\037%s\037%s\037%s\0' "$cwd" "$sid" "$flags" "$cfg" >> "$recfile"
      fi
    done < <(collect_running)
    { [ -s "$recfile" ] || [ -s "$bgfile" ]; } || { info "No running sessions matched (scope=$FILTER_MODE)."; exit 0; }
  else
    prepare_selection
    snap=$(select_snapshot)
    [ -n "$snap" ] || die "No snapshot file at $SNAPSHOT_FILE. Run 'hibernate' first."
    # Say which snapshot and why: the full table for --dry-run (as comments,
    # so the output stays paste-able), the one-line reason otherwise.
    if [ "$QUIET" != "1" ]; then
      if [ "$DRY_RUN" = "1" ]; then sed 's/^/# /' "$SELECT_REPORT"; else head -n 1 "$SELECT_REPORT"; fi
    fi

    # Duplicate-session guard: skip sessions that are still running (waking
    # them would attach two processes to one session id) unless --fork.
    local live_sids=""
    if [ "$DRY_RUN" = "0" ] && [ "$FORK" = "0" ]; then
      local saved_mode="$FILTER_MODE"
      FILTER_MODE="all"
      live_sids=$(collect_running | awk -F'|' '{print $3}')
      FILTER_MODE="$saved_mode"
    fi

    local nbg_skipped=0
    while IFS="$US" read -r cwd sid flags kind cfg; do
      [ -z "$cwd" ] && continue
      if [ -n "$live_sids" ]; then
        case "
$live_sids
" in
          *"
$sid
"*)
            err "Already running — skipped: $sid ($cwd). Use --fork to duplicate."
            continue ;;
        esac
      fi
      if [ "$kind" = "bg" ]; then
        if [ "$NO_BG" = "1" ]; then nbg_skipped=$((nbg_skipped + 1)); continue; fi
        printf '%s\037%s\037%s\037%s\0' "$cwd" "$sid" "$flags" "$cfg" >> "$bgfile"
      else
        printf '%s\037%s\037%s\037%s\0' "$cwd" "$sid" "$flags" "$cfg" >> "$recfile"
      fi
    done < <(read_snapshot_records "$snap")
    [ "$nbg_skipped" -gt 0 ] && info "Skipping $nbg_skipped background session(s) (--no-bg)."
    { [ -s "$recfile" ] || [ -s "$bgfile" ]; } || { info "No wakeable sessions in snapshot (all gone or already running?)."; exit 0; }
  fi

  local use_layout=0
  if [ -n "$snap" ] && [ "$NO_LAYOUT" = "0" ] && has_iterm_layout "$snap"; then use_layout=1; fi

  if [ "$DRY_RUN" = "1" ]; then
    launch_print "$recfile"
    if [ -s "$bgfile" ]; then
      while IFS="$US" read -r -d '' cwd sid flags cfg; do
        printf '%s\n' "$(shell_cmd "$cwd" "$sid" "$flags" "$cfg" bg)"
      done < "$bgfile"
    fi
    if [ "$use_layout" = "1" ]; then layout_summary "$snap" | sed 's/^/# layout: /'; fi
    exit 0
  fi

  if [ -s "$recfile" ]; then
    local launcher
    launcher=$(resolve_launcher) || exit 1
    if [ "$launcher" = "print" ]; then
      err "No supported terminal launcher found. Showing commands instead:"
    fi
    if [ "$use_layout" = "1" ] && [ "$launcher" = "iterm2" ]; then
      launch_iterm2_layout "$snap" "$recfile"
    else
      dispatch_launcher "$launcher" "$recfile"
    fi
  fi
  [ -s "$bgfile" ] && launch_bg "$bgfile"
  [ -n "$snap" ] && mark_woken "$snap"
  return 0
}

# --- Hooks subsystem -----------------------------------------------------------
hooks_settings_file() { printf '%s/settings.json\n' "$CLAUDE_DIR"; }

cmd_hooks() {
  local settings script
  settings=$(hooks_settings_file)
  script=$(script_abs_path)
  case "$SUBCMD" in
    install|uninstall)
      mkdir -p "$CLAUDE_DIR"
      python3 - "$settings" "$script" "$SUBCMD" <<'PY' || exit 1
import json, os, shutil, sys

path, script, action = sys.argv[1], sys.argv[2], sys.argv[3]
MARK = "claude-hibernate"

doc = {}
existed = os.path.exists(path)
if existed:
    try:
        with open(path) as fh:
            doc = json.load(fh)
    except Exception as e:
        sys.stderr.write("Refusing to modify %s: could not parse it (%s).\n" % (path, e))
        sys.exit(1)

hooks = doc.setdefault("hooks", {})

def scrub(event):
    out = []
    for matcher in hooks.get(event, []) or []:
        if not isinstance(matcher, dict):
            out.append(matcher)
            continue
        kept = [h for h in (matcher.get("hooks") or [])
                if MARK not in str(h.get("command", ""))]
        if kept:
            m2 = dict(matcher)
            m2["hooks"] = kept
            out.append(m2)
    hooks[event] = out

for ev in ("SessionStart", "SessionEnd"):
    scrub(ev)

if action == "install":
    hooks["SessionStart"].append(
        {"hooks": [{"type": "command", "command": script + " _hook-session-start"}]})
    hooks["SessionEnd"].append(
        {"hooks": [{"type": "command", "command": script + " _hook-session-end"}]})
else:
    for ev in ("SessionStart", "SessionEnd"):
        if not hooks.get(ev):
            hooks.pop(ev, None)
    if not hooks:
        doc.pop("hooks", None)

backup = path + ".claude-hibernate-backup"
if existed and not os.path.exists(backup):
    shutil.copy2(path, backup)
    sys.stderr.write("Backed up existing settings to %s\n" % backup)

tmp = path + ".tmp.%d" % os.getpid()
with open(tmp, "w") as fh:
    fh.write(json.dumps(doc, indent=2) + "\n")
os.replace(tmp, path)
PY
      if [ "$SUBCMD" = "install" ]; then
        ensure_state_dirs
        info "Installed SessionStart/SessionEnd hooks in $settings"
        info "New Claude Code sessions will now be tracked exactly (state: $LIVE_DIR)."
        info "Already-running sessions are still detected heuristically until restarted/resumed."
      else
        rm -f "$LIVE_DIR"/*.json 2>/dev/null
        info "Removed claude-hibernate hooks from $settings and cleared $LIVE_DIR."
      fi
      ;;
    status)
      local installed="no"
      if [ -f "$settings" ] && grep -q 'claude-hibernate' "$settings" 2>/dev/null; then installed="yes"; fi
      prune_live_records
      info "settings file : $settings"
      info "hooks installed: $installed"
      info "live records  : $(live_record_count) (in $LIVE_DIR)"
      if [ "$installed" = "yes" ]; then
        local running
        FILTER_MODE="all"
        running=$(collect_running | grep -c '.' || true)
        if [ "$running" -gt "$(live_record_count)" ] 2>/dev/null; then
          info "note          : $running running session(s) but fewer live records —"
          info "                sessions started before the hook install are tracked heuristically."
        fi
      fi
      ;;
    *) usage_err "hooks requires a subcommand: install | uninstall | status" ;;
  esac
}

hook_session_start() {
  # Invoked by Claude Code's SessionStart hook. MUST never fail the parent and
  # never write to stdout. Keyed by the owning claude pid (hooks may run under
  # an intermediate `sh -c`, so $PPID alone is not trusted).
  {
    ensure_state_dirs
    local owner payload
    owner=$(claude_pid_of_ancestors) || owner="$PPID"
    # Hook JSON arrives on OUR stdin; stash it in a file — the embedded python
    # program occupies python3's stdin.
    payload=$(mktemp "${TMPDIR:-/tmp}/ch_hook.XXXXXX")
    cat > "$payload" 2>/dev/null || true
    OWNER_PID="$owner" LIVE_DIR="$LIVE_DIR" python3 - "$payload" <<'PY'
import datetime, json, os, sys

try:
    with open(sys.argv[1]) as fh:
        data = json.load(fh)
except Exception:
    data = {}
pid = os.environ.get("OWNER_PID", "")
d = os.environ.get("LIVE_DIR", "")
sid = data.get("session_id") or ""
if not (pid.isdigit() and d and sid):
    sys.exit(0)
os.makedirs(d, exist_ok=True)
rec = {
    "pid": int(pid),
    "session_id": sid,
    "cwd": data.get("cwd", ""),
    "transcript_path": data.get("transcript_path", ""),
    "updated_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
}
tmp = os.path.join(d, ".tmp.%s" % pid)
with open(tmp, "w") as fh:
    fh.write(json.dumps(rec) + "\n")
os.replace(tmp, os.path.join(d, "%s.json" % pid))
PY
    rm -f "$payload"
  } >/dev/null 2>&1
  exit 0
}

hook_session_end() {
  {
    local owner
    owner=$(claude_pid_of_ancestors) || owner="$PPID"
    rm -f "$LIVE_DIR/$owner.json"
  } >/dev/null 2>&1
  exit 0
}

# --- Auto-snapshot subsystem ----------------------------------------------------
LAUNCHD_LABEL="com.claude-hibernate.autosnapshot"
launchd_plist_path() { printf '%s/%s.plist\n' "$LAUNCHD_DIR" "$LAUNCHD_LABEL"; }
CRON_MARK="# claude-hibernate-auto"

auto_mechanism() {
  if [ "$OS_NAME" = "Darwin" ]; then
    printf 'launchd\n'
  elif command -v systemctl >/dev/null 2>&1 && systemctl --user list-units >/dev/null 2>&1; then
    printf 'systemd\n'
  else
    printf 'cron\n'
  fi
}

auto_path() {
  # PATH for the scheduled job: the directories of the tools it needs (as
  # found now), then the system defaults. launchd/systemd/cron start jobs
  # with a minimal PATH that may lack python3 or claude.
  local t d out=""
  for t in python3 claude git lsof pgrep; do
    d=$(command -v "$t" 2>/dev/null) || continue
    d=$(dirname "$d")
    case ":$out:" in *":$d:"*) ;; *) out="$out:$d" ;; esac
  done
  printf '%s:/usr/bin:/bin:/usr/sbin:/sbin' "${out#:}"
}

cmd_auto() {
  local mech script plist
  mech=$(auto_mechanism)
  script=$(script_abs_path)
  plist=$(launchd_plist_path)
  case "$SUBCMD" in
    enable)
      case "$AUTO_SCOPE" in
        all) ;;
        repo|here) usage_err "auto enable: only --scope all is supported (a daemon has no meaningful \$PWD)." ;;
        *) usage_err "auto enable: invalid --scope '$AUTO_SCOPE' (only 'all')." ;;
      esac
      case "$AUTO_INTERVAL" in
        ''|*[!0-9]*) usage_err "auto enable: --interval must be a positive integer (minutes)." ;;
      esac
      [ "$AUTO_INTERVAL" -ge 1 ] || usage_err "auto enable: --interval must be >= 1."
      ensure_state_dirs
      case "$mech" in
        launchd)
          mkdir -p "$LAUNCHD_DIR"
          cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LAUNCHD_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$script</string>
    <string>hibernate</string>
    <string>--all</string>
    <string>--quiet</string>
  </array>
  <key>StartInterval</key><integer>$((AUTO_INTERVAL * 60))</integer>
  <key>RunAtLoad</key><false/>
  <key>EnvironmentVariables</key>
  <dict>
    <key>CLAUDE_HIBERNATE_TRIGGER</key><string>auto</string>
    <key>CLAUDE_HIBERNATE_STATE_DIR</key><string>$STATE_DIR</string>
    <key>CLAUDE_CONFIG_DIR</key><string>$CLAUDE_DIR</string>
    <key>PATH</key><string>$(auto_path)</string>
  </dict>
  <key>StandardOutPath</key><string>$STATE_DIR/auto.log</string>
  <key>StandardErrorPath</key><string>$STATE_DIR/auto.log</string>
</dict>
</plist>
PLIST
          launchctl unload "$plist" >/dev/null 2>&1 || true
          launchctl load "$plist" || die "launchctl load failed for $plist"
          info "Auto-snapshot enabled: every $AUTO_INTERVAL min via launchd ($plist)."
          ;;
        systemd)
          mkdir -p "$SYSTEMD_DIR"
          cat > "$SYSTEMD_DIR/claude-hibernate-auto.service" <<UNIT
[Unit]
Description=claude-hibernate periodic snapshot

[Service]
Type=oneshot
Environment=CLAUDE_HIBERNATE_TRIGGER=auto
Environment=CLAUDE_HIBERNATE_STATE_DIR=$STATE_DIR
Environment=CLAUDE_CONFIG_DIR=$CLAUDE_DIR
Environment=PATH=$(auto_path)
ExecStart=/bin/bash $script hibernate --all --quiet
UNIT
          cat > "$SYSTEMD_DIR/claude-hibernate-auto.timer" <<UNIT
[Unit]
Description=claude-hibernate periodic snapshot timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=${AUTO_INTERVAL}min

[Install]
WantedBy=timers.target
UNIT
          systemctl --user daemon-reload
          systemctl --user enable --now claude-hibernate-auto.timer || die "systemctl enable failed."
          info "Auto-snapshot enabled: every $AUTO_INTERVAL min via systemd user timer."
          ;;
        cron)
          { crontab -l 2>/dev/null | grep -v "claude-hibernate-auto"; \
            echo "*/$AUTO_INTERVAL * * * * CLAUDE_HIBERNATE_TRIGGER=auto CLAUDE_HIBERNATE_STATE_DIR=$STATE_DIR CLAUDE_CONFIG_DIR=$CLAUDE_DIR /bin/bash $script hibernate --all --quiet $CRON_MARK"; } | crontab - \
            || die "Failed to install crontab entry."
          info "Auto-snapshot enabled: every $AUTO_INTERVAL min via cron."
          ;;
      esac
      info "Snapshots are written with trigger=auto to $SNAPSHOT_FILE."
      ;;
    disable)
      local found=0
      if [ -f "$plist" ]; then
        launchctl unload "$plist" >/dev/null 2>&1 || true
        rm -f "$plist"
        info "Removed launchd agent ($plist)."
        found=1
      fi
      if [ -f "$SYSTEMD_DIR/claude-hibernate-auto.timer" ]; then
        systemctl --user disable --now claude-hibernate-auto.timer >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_DIR/claude-hibernate-auto.timer" "$SYSTEMD_DIR/claude-hibernate-auto.service"
        systemctl --user daemon-reload >/dev/null 2>&1 || true
        info "Removed systemd user timer."
        found=1
      fi
      if crontab -l 2>/dev/null | grep -q "claude-hibernate-auto"; then
        crontab -l 2>/dev/null | grep -v "claude-hibernate-auto" | crontab -
        info "Removed crontab entry."
        found=1
      fi
      [ "$found" = "1" ] || info "Auto-snapshot was not enabled; nothing to do."
      ;;
    status)
      info "mechanism: $mech"
      local enabled="no"
      case "$mech" in
        launchd) [ -f "$plist" ] && enabled="yes ($plist)" ;;
        systemd) [ -f "$SYSTEMD_DIR/claude-hibernate-auto.timer" ] && enabled="yes (systemd user timer)" ;;
        cron)    crontab -l 2>/dev/null | grep -q "claude-hibernate-auto" && enabled="yes (crontab)" ;;
      esac
      info "enabled  : $enabled"
      if [ -f "$SNAPSHOT_FILE" ]; then
        python3 - "$SNAPSHOT_FILE" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
    print("last snapshot: %s (trigger=%s, %s sessions)" % (
        doc.get("snapshot_at", "?"), doc.get("trigger", "manual"),
        doc.get("count", "?")))
except Exception:
    pass
PY
      else
        info "last snapshot: none"
      fi
      ;;
    *) usage_err "auto requires a subcommand: enable | disable | status" ;;
  esac
}

# --- iTerm2 Python API runtime ----------------------------------------------------
cmd_iterm() {
  case "$SUBCMD" in
    setup)
      [ "$OS_NAME" = "Darwin" ] || die "iterm setup: iTerm2 is macOS-only."
      mkdir -p "$DATA_DIR"
      if [ ! -x "$ITERM_VENV/bin/python" ]; then
        info "Creating venv at $ITERM_VENV ..."
        python3 -m venv "$ITERM_VENV" >/dev/null 2>&1 \
          || { command -v uv >/dev/null 2>&1 && uv venv -q "$ITERM_VENV"; } \
          || die "Could not create a venv at $ITERM_VENV."
      fi
      info "Installing the iterm2 Python package ..."
      "$ITERM_VENV/bin/python" -m pip install -q --upgrade iterm2 >/dev/null 2>&1 \
        || { command -v uv >/dev/null 2>&1 && uv pip install -q --python "$ITERM_VENV/bin/python" --upgrade iterm2; } \
        || die "Could not install the iterm2 package into $ITERM_VENV."
      iterm_python >/dev/null || die "iterm2 module still not importable from $ITERM_VENV."
      info "iTerm2 Python API runtime ready: $ITERM_VENV"
      if [ "$(defaults read com.googlecode.iterm2 EnableAPIServer 2>/dev/null)" != "1" ]; then
        info "NOTE: enable iTerm2 > Settings > General > Magic > 'Enable Python API'."
      fi
      ;;
    status)
      local py api
      if py=$(iterm_python); then info "python     : $py (iterm2 module ok)"; else info "python     : not set up (run: claude-hibernate iterm setup)"; fi
      api=$(defaults read com.googlecode.iterm2 EnableAPIServer 2>/dev/null || echo 0)
      info "API server : $([ "$api" = "1" ] && echo enabled || echo 'disabled (iTerm2 > Settings > General > Magic)')"
      if iterm_running; then info "iTerm2     : running"; else info "iTerm2     : not running"; fi
      if [ -n "$py" ] && iterm_running; then
        local out
        if out=$(iterm_helper_py | "$py" - capture 2>&1); then
          info "capture    : ok — $(printf '%s' "$out" | python3 -c 'import json,sys
d=json.load(sys.stdin)
def n(x): return sum(n(c) for c in x["children"]) if "children" in x else 1
print("%d window(s), %d pane(s)" % (len(d["windows"]), sum(n(t["root"]) for w in d["windows"] for t in w["tabs"])))')"
        else
          info "capture    : FAILED — $(printf '%s' "$out" | tail -1)"
        fi
      fi
      ;;
    *) usage_err "iterm requires a subcommand: setup | status" ;;
  esac
}

# --- Doctor ----------------------------------------------------------------------
DOCTOR_FAILS=0
doc_ok()   { printf 'ok    %s\n' "$*"; }
doc_warn() { printf 'warn  %s\n' "$*"; }
doc_fail() { printf 'FAIL  %s\n' "$*"; DOCTOR_FAILS=$((DOCTOR_FAILS + 1)); }

cmd_doctor() {
  # 1. bash + python3
  doc_ok "bash $BASH_VERSION"
  if command -v python3 >/dev/null 2>&1 && python3 -c 'pass' 2>/dev/null; then
    doc_ok "python3 $(python3 -c 'import sys; print(".".join(map(str, sys.version_info[:3])))')"
  else
    doc_fail "python3 not found or not runnable (required)"
  fi

  # 2. claude binary
  if command -v claude >/dev/null 2>&1; then
    local cv
    cv=$(claude --version 2>/dev/null | head -1)
    if [ -n "$cv" ]; then doc_ok "claude on PATH ($cv)"; else doc_warn "claude on PATH but --version failed"; fi
  else
    doc_fail "claude not on PATH (wake cannot resume sessions)"
  fi

  # 3. config + projects dirs
  if [ -d "$CLAUDE_DIR" ]; then doc_ok "config dir $CLAUDE_DIR"; else doc_fail "config dir missing: $CLAUDE_DIR"; fi
  if [ -d "$PROJECTS_DIR" ]; then doc_ok "projects dir $PROJECTS_DIR"; else doc_fail "projects dir missing: $PROJECTS_DIR (has Claude Code ever run?)"; fi

  # 3b. session registry + profile dirs
  local cfgs nreg
  cfgs=$(config_dirs | tr '\n' ' ')
  doc_ok "config dirs scanned: $cfgs"
  nreg=$(registry_scan 2>/dev/null | awk -F'|' '$3!=""' | grep -c . || true)
  if [ "$nreg" -gt 0 ]; then
    doc_ok "session registry: $nreg live session(s) tracked exactly by Claude Code"
  else
    doc_warn "no live sessions in any <config>/sessions/ registry — ids fall back to heuristics"
  fi

  # 4. mangling round-trip for $PWD
  local mangled
  mangled=$(mangle_cwd "$PWD")
  if [ -d "$PROJECTS_DIR/$mangled" ]; then
    doc_ok "project dir for \$PWD exists ($mangled)"
  else
    doc_warn "no project dir for \$PWD ($mangled) — fine if Claude never ran here"
  fi

  # 5. transcript layout probe
  if [ -d "$PROJECTS_DIR" ]; then
    local newest
    # shellcheck disable=SC2012
    newest=$(ls -td "$PROJECTS_DIR"/*/ 2>/dev/null | head -1)
    if [ -n "$newest" ]; then
      if ls "$newest"*.jsonl >/dev/null 2>&1 || ls "$newest"sessions/*.jsonl >/dev/null 2>&1; then
        doc_ok "transcript layout recognized in $(basename "$newest")"
      else
        doc_warn "no .jsonl transcripts in newest project dir — layout may have changed (Claude Code update?)"
      fi
    fi
  fi

  # 6. detection sanity
  local detected raw_claudeish
  FILTER_MODE="all"
  detected=$(collect_running | grep -c '.' || true)
  raw_claudeish=$(list_candidates | wc -l | tr -d '[:space:]')
  doc_ok "detection: $detected running session(s) from $raw_claudeish candidate process(es)"
  if [ "$raw_claudeish" -gt 0 ] && [ "$detected" -eq 0 ]; then
    doc_warn "candidate processes exist but none resolved to sessions — check transcript layout above"
  fi

  # 7. state dir writable
  if mkdir -p "$STATE_DIR" 2>/dev/null && touch "$STATE_DIR/.probe" 2>/dev/null; then
    rm -f "$STATE_DIR/.probe"
    doc_ok "state dir writable ($STATE_DIR)"
  else
    doc_fail "state dir not writable: $STATE_DIR"
  fi

  # 8. launcher
  local launcher
  launcher=$(resolve_launcher 2>/dev/null) || launcher="?"
  doc_ok "wake launcher would be: $launcher"
  if [ "$OS_NAME" = "Darwin" ] && ! command -v "$OSA_CMD" >/dev/null 2>&1; then
    doc_warn "osascript not found — iTerm2/Terminal launchers unavailable"
  fi

  # 8b. iTerm2 layout capture
  if [ "$OS_NAME" = "Darwin" ] && launcher_available iterm2; then
    if iterm_python >/dev/null; then
      if [ "$(defaults read com.googlecode.iterm2 EnableAPIServer 2>/dev/null)" = "1" ]; then
        doc_ok "iTerm2 layout capture ready ($(iterm_python))"
      else
        doc_warn "iTerm2 Python API is disabled — enable iTerm2 > Settings > General > Magic > 'Enable Python API'"
      fi
    else
      doc_warn "iTerm2 pane layouts are not captured — run: claude-hibernate iterm setup"
    fi
  fi

  # 9. hooks
  local settings
  settings=$(hooks_settings_file)
  if [ -f "$settings" ] && grep -q 'claude-hibernate' "$settings" 2>/dev/null; then
    prune_live_records
    doc_ok "hooks installed ($(live_record_count) live record(s))"
  elif [ "${nreg:-0}" -gt 0 ]; then
    doc_ok "hooks not needed (Claude Code's session registry gives exact ids)"
  else
    doc_warn "hooks not installed — session ids are heuristic (run: claude-hibernate hooks install)"
  fi

  # 10. snapshot
  local snap
  prepare_selection
  snap=$(select_snapshot 2>/dev/null)
  if [ -n "$snap" ]; then
    local age_days
    age_days=$(python3 - "$snap" <<'PY' 2>/dev/null
import datetime, json, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
    ts = datetime.datetime.fromisoformat(doc["snapshot_at"])
    print((datetime.datetime.now(ts.tzinfo) - ts).days)
except Exception:
    print("?")
PY
)
    if [ "$age_days" = "?" ]; then
      doc_warn "snapshot exists but could not be parsed ($snap)"
    elif [ "$age_days" -gt 7 ] 2>/dev/null; then
      doc_warn "snapshot is $age_days days old ($snap)"
    else
      doc_ok "snapshot present ($snap, ${age_days}d old)"
    fi
  else
    doc_warn "no snapshot yet — run 'claude-hibernate hibernate'"
  fi

  if [ "$DOCTOR_FAILS" -gt 0 ]; then
    err ""
    err "$DOCTOR_FAILS check(s) FAILED."
    exit 1
  fi
}

# --- Dispatch ----------------------------------------------------------------------
case "$CMD" in
  hibernate)           cmd_hibernate ;;
  wake)                cmd_wake ;;
  list)                cmd_list ;;
  doctor)              cmd_doctor ;;
  hooks)               cmd_hooks ;;
  auto)                cmd_auto ;;
  iterm)               cmd_iterm ;;
  version)             printf 'claude-hibernate %s\n' "$CLAUDE_HIBERNATE_VERSION" ;;
  _hook-session-start) hook_session_start ;;
  _hook-session-end)   hook_session_end ;;
esac
