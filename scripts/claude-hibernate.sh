#!/bin/bash
# claude-hibernate — hibernate & wake Claude Code sessions across reboots.
#
# CLAUDE CODE SPECIFIC: reads $CLAUDE_CONFIG_DIR/projects and invokes
# `claude --resume`; otherwise machine/repo agnostic.
#
# Full documentation: `claude-hibernate help`, README.md, and docs/SPEC.md.
# Compatible with macOS system bash 3.2. Requires python3.
set -u

CLAUDE_HIBERNATE_VERSION="1.0.0"

# --- Paths & environment -----------------------------------------------------
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
PROJECTS_DIR="$CLAUDE_DIR/projects"
STATE_DIR="${CLAUDE_HIBERNATE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/claude-hibernate}"
SNAPSHOT_FILE="${CLAUDE_HIBERNATE_FILE:-$STATE_DIR/snapshot.json}"
LEGACY_SNAPSHOT_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/claude-hibernate.json"
HISTORY_DIR="$STATE_DIR/history"
LIVE_DIR="$STATE_DIR/live"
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
AUTO_INTERVAL=10
AUTO_SCOPE="all"
WANT_HELP=0

while [ $# -gt 0 ]; do
  case "$1" in
    hibernate|wake|list|doctor|hooks|auto|help|version|_hook-session-start|_hook-session-end)
      if [ -z "$CMD" ]; then CMD="$1"; else usage_err "Unexpected argument: $1"; fi ;;
    install|uninstall|enable|disable|status)
      case "$CMD" in
        hooks|auto) SUBCMD="$1" ;;
        *) usage_err "Unexpected argument: $1" ;;
      esac ;;
    --all)     FILTER_MODE="all" ;;
    --repo)    FILTER_MODE="repo" ;;
    --here)    FILTER_MODE="here" ;;
    --dry-run) DRY_RUN=1 ;;
    --fork)    FORK=1 ;;
    --live)    LIVE=1 ;;
    --quiet)   QUIET=1 ;;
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

is_version_shaped() {
  # e.g. "2.1.202" — digits and dots only, starting with a digit.
  case "$1" in
    [0-9]*) case "$1" in *[!0-9.]*) return 1 ;; *) return 0 ;; esac ;;
    *) return 1 ;;
  esac
}

is_uuid() { printf '%s' "$1" | grep -Eq '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; }

mangle_cwd() {
  # Claude Code project-dir mangling: EACH non-alphanumeric character of the
  # absolute path becomes '-' (per-character, not per-run).
  printf '%s' "$1" | sed 's/[^a-zA-Z0-9]/-/g'
}

# --- Snapshot path resolution (with legacy v0 fallback for reads) ------------
snapshot_for_read() {
  if [ -f "$SNAPSHOT_FILE" ]; then
    printf '%s\n' "$SNAPSHOT_FILE"
  elif [ -f "$LEGACY_SNAPSHOT_FILE" ]; then
    err "Note: reading legacy snapshot at $LEGACY_SNAPSHOT_FILE (new snapshots go to $SNAPSHOT_FILE)."
    printf '%s\n' "$LEGACY_SNAPSHOT_FILE"
  fi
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
    *" --bg-pty-host "*|*" --bg-spare "*) return 0 ;;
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
      --dangerously-skip-permissions)
        out="$out $tok" ;;
      --model|--permission-mode|--settings|--add-dir)
        if [ $# -ge 2 ]; then out="$out $tok $2"; shift; fi ;;
    esac
    shift
  done
  out=${out# }
  printf '%s' "$out" | tr -d '|\n'
}

args_resume_sid() {
  # Extract <uuid> from "... --resume <uuid> ..." if present.
  local prev="" tok
  for tok in "$@"; do
    if [ "$prev" = "--resume" ] && is_uuid "$tok"; then printf '%s\n' "$tok"; return 0; fi
    prev="$tok"
  done
  return 1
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
#   pid|cwd|session_id|branch|source|flags|summary
# (summary is last and sanitized; a cwd containing '|' is unsupported — as v0.)
collect_running() {
  build_prefixes
  prune_live_records
  local ancestors raw cand pid needs_corr cwd args flags sid source mangled
  ancestors=$(ancestor_pids)
  raw=$(mktemp "${TMPDIR:-/tmp}/ch_raw.XXXXXX")
  cand=$(mktemp "${TMPDIR:-/tmp}/ch_cand.XXXXXX")
  list_candidates > "$cand"

  while IFS="$(printf '\t')" read -r pid needs_corr; do
    [ -z "$pid" ] && continue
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
    printf '%s|%s|%s|%s|%s\n' "$pid" "$source" "$flags" "$sid" "$cwd" >> "$raw"
  done < "$cand"

  # Assign transcripts to unresolved pids + extract summaries (python: needs
  # grouping, mtime sorting across two transcript layouts, and JSON parsing).
  local resolved
  resolved=$(mktemp "${TMPDIR:-/tmp}/ch_res.XXXXXX")
  python3 - "$PROJECTS_DIR" "$raw" <<'PY' > "$resolved"
import json, os, sys

projects_dir = sys.argv[1]

def mangle(p):
    return "".join(c if c.isalnum() else "-" for c in p)

def transcripts_for(cwd):
    d = os.path.join(projects_dir, mangle(cwd))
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

def transcript_path_for_sid(cwd, sid):
    d = os.path.join(projects_dir, mangle(cwd))
    for cand in (os.path.join(d, sid + ".jsonl"),
                 os.path.join(d, "sessions", sid + ".jsonl")):
        if os.path.isfile(cand):
            return cand
    return None

def summary_for(path):
    # Priority: first ai-title > last summary (in window) > first user text.
    # v0 read only line 1, which is a {"type":"mode"} record on current
    # Claude Code — summaries were almost always empty.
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
    s = ai or summ or user or ""
    s = " ".join(s.split()).replace("|", "/")
    return s[:120]

records = []
with open(sys.argv[2]) as raw_fh:
    raw_lines = raw_fh.readlines()
for line in raw_lines:
    line = line.rstrip("\n")
    if not line:
        continue
    parts = line.split("|", 4)
    if len(parts) < 5:
        continue
    pid, source, flags, sid, cwd = parts
    records.append({"pid": pid, "source": source, "flags": flags,
                    "sid": sid, "cwd": cwd})

groups = {}
for r in records:
    groups.setdefault(r["cwd"], []).append(r)

dropped = 0
for cwd, recs in groups.items():
    taken = set(r["sid"] for r in recs if r["sid"])
    avail = [f for f in transcripts_for(cwd)
             if os.path.splitext(os.path.basename(f))[0] not in taken]
    it = iter(avail)
    for r in recs:
        if r["sid"]:
            r["tpath"] = transcript_path_for_sid(cwd, r["sid"])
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
    sys.stdout.write("%s|%s|%s|%s|%s|%s\n" % (
        r["pid"], r["cwd"], r["sid"], r["source"], r["flags"],
        summary_for(r.get("tpath"))))

if dropped:
    sys.stderr.write("Note: %d process(es) had no matching transcript; skipped.\n" % dropped)
PY

  # Final assembly: append the git branch per record.
  local branch summary
  while IFS='|' read -r pid cwd sid source flags summary; do
    [ -z "$pid" ] && continue
    branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null)
    printf '%s|%s|%s|%s|%s|%s|%s\n' "$pid" "$cwd" "$sid" "$branch" "$source" "$flags" "$summary"
  done < "$resolved"

  rm -f "$raw" "$cand" "$resolved"
}

# --- Snapshot I/O ------------------------------------------------------------
write_snapshot() {
  # stdin: collect_running records. Atomic write + history copy + prune.
  # (Records go through a temp file: the python program itself occupies stdin.)
  local recs
  recs=$(mktemp "${TMPDIR:-/tmp}/ch_snap.XXXXXX")
  cat > "$recs"
  SNAP_FILE="$SNAPSHOT_FILE" HIST_DIR="$HISTORY_DIR" HIST_KEEP="$HISTORY_KEEP" \
  SCOPE="$FILTER_MODE" TRIGGER="${CLAUDE_HIBERNATE_TRIGGER:-manual}" \
  TOOL_VERSION="$CLAUDE_HIBERNATE_VERSION" python3 - "$recs" <<'PY'
import datetime, glob, json, os, shutil, sys

snap_file = os.environ["SNAP_FILE"]
hist_dir = os.environ.get("HIST_DIR", "")
keep = int(os.environ.get("HIST_KEEP", "10"))

sessions = []
with open(sys.argv[1]) as fh:
    rec_lines = fh.readlines()
for line in rec_lines:
    line = line.rstrip("\n")
    if not line:
        continue
    parts = line.split("|", 6)
    if len(parts) < 7:
        continue
    pid, cwd, sid, branch, source, flags, summary = parts
    entry = {
        "session_id": sid,
        "cwd": cwd,
        "branch": branch,
        "summary": summary,
        "flags": flags.split(),
        "source": source,
    }
    if pid.isdigit():
        entry["pid"] = int(pid)
    sessions.append(entry)

doc = {
    "schema": 2,
    "tool_version": os.environ.get("TOOL_VERSION", ""),
    "snapshot_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "scope": os.environ.get("SCOPE", "repo"),
    "trigger": os.environ.get("TRIGGER", "manual"),
    "count": len(sessions),
    "sessions": sessions,
}

d = os.path.dirname(snap_file) or "."
os.makedirs(d, exist_ok=True)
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
PY
  local rc=$?
  rm -f "$recs"
  return $rc
}

read_snapshot_records() {
  # $1 = snapshot path. Emits "cwd<TAB>sid<TAB>flags" per session; skips (with
  # a stderr notice) sessions whose cwd no longer exists. Accepts schema 1
  # (the v0 format) and schema 2.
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
    sys.stdout.write("%s\t%s\t%s\n" % (cwd, sid, " ".join(flags)))
PY
}

# --- Resume-command construction ----------------------------------------------
resume_cmd() {
  # $1=sid $2=flags — the claude invocation (no cd; for cwd-aware backends).
  local out="claude --resume $1" f
  set -f
  for f in $2; do out="$out $(printf '%q' "$f")"; done
  set +f
  [ "$FORK" = "1" ] && out="$out --fork-session"
  printf '%s' "$out"
}

shell_cmd() {
  # $1=cwd $2=sid $3=flags — full `cd … && claude …` string.
  printf 'cd %s && %s' "$(printf '%q' "$1")" "$(resume_cmd "$2" "$3")"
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

# Each launcher reads NUL-delimited "cwd<TAB>sid<TAB>flags" records from $1.
TAB=$(printf '\t')

launch_print() {
  local cwd sid flags
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    printf '%s\n' "$(shell_cmd "$cwd" "$sid" "$flags")"
  done < "$1"
}

launch_tmux() {
  local recfile="$1" cwd sid flags name wname cmd n i
  if [ -n "${TMUX:-}" ]; then
    n=0
    while IFS="$TAB" read -r -d '' cwd sid flags; do
      wname=$(basename "$cwd")
      cmd="$(resume_cmd "$sid" "$flags"); exec \${SHELL:-/bin/sh}"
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
    while IFS="$TAB" read -r -d '' cwd sid flags; do
      wname=$(basename "$cwd")
      cmd="$(resume_cmd "$sid" "$flags"); exec \${SHELL:-/bin/sh}"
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
  local recfile="$1" cmdfile cwd sid flags
  cmdfile=$(mktemp "${TMPDIR:-/tmp}/ch_osacmds.XXXXXX")
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    printf '%s\0' "$(shell_cmd "$cwd" "$sid" "$flags")"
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
  local recfile="$1" cwd sid flags cmd esc
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    cmd=$(shell_cmd "$cwd" "$sid" "$flags")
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
  local recfile="$1" cwd sid flags shell
  shell="${SHELL:-/bin/sh}"
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    if command -v kitty >/dev/null 2>&1; then
      kitty --detach --directory "$cwd" "$shell" -lc "$(resume_cmd "$sid" "$flags"); exec $shell" 2>/dev/null \
        || open -na kitty.app --args --directory "$cwd" "$shell" -lc "$(resume_cmd "$sid" "$flags"); exec $shell"
    else
      open -na kitty.app --args --directory "$cwd" "$shell" -lc "$(resume_cmd "$sid" "$flags"); exec $shell"
    fi
  done < "$recfile"
}

launch_wezterm() {
  local recfile="$1" cwd sid flags shell
  shell="${SHELL:-/bin/sh}"
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    if wezterm cli list >/dev/null 2>&1; then
      wezterm cli spawn --cwd "$cwd" -- "$shell" -lc "$(resume_cmd "$sid" "$flags"); exec $shell" >/dev/null
    else
      wezterm start --cwd "$cwd" -- "$shell" -lc "$(resume_cmd "$sid" "$flags"); exec $shell" >/dev/null 2>&1 &
    fi
  done < "$recfile"
}

launch_alacritty() {
  local recfile="$1" cwd sid flags shell
  shell="${SHELL:-/bin/sh}"
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    if ! alacritty msg create-window --working-directory "$cwd" -e "$shell" -lc "$(resume_cmd "$sid" "$flags"); exec $shell" 2>/dev/null; then
      alacritty --working-directory "$cwd" -e "$shell" -lc "$(resume_cmd "$sid" "$flags"); exec $shell" >/dev/null 2>&1 &
    fi
  done < "$recfile"
}

launch_gnome_terminal() {
  local recfile="$1" cwd sid flags
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    gnome-terminal --tab --working-directory="$cwd" -- bash -lc "$(resume_cmd "$sid" "$flags"); exec bash"
  done < "$recfile"
}

launch_konsole() {
  local recfile="$1" cwd sid flags
  while IFS="$TAB" read -r -d '' cwd sid flags; do
    konsole --new-tab --workdir "$cwd" -e bash -lc "$(resume_cmd "$sid" "$flags"); exec bash" >/dev/null 2>&1 &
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

# --- Commands ------------------------------------------------------------------

print_session_table() {
  # stdin: collect_running records. $1 = "live" to include the PID column.
  local mode="${1:-snapshot}" pid cwd sid branch source flags summary short_cwd
  if [ "$mode" = "live" ]; then
    printf '%-7s  %-30s  %-36s  %-20s  %-9s  %-30s  %s\n' "PID" "CWD" "SESSION ID" "BRANCH" "SRC" "FLAGS" "SUMMARY"
    printf '%-7s  %-30s  %-36s  %-20s  %-9s  %-30s  %s\n' "-------" "------------------------------" \
      "------------------------------------" "--------------------" "---------" "------------------------------" "-------"
  else
    printf '%-30s  %-36s  %-20s  %-9s  %-30s  %s\n' "CWD" "SESSION ID" "BRANCH" "SRC" "FLAGS" "SUMMARY"
    printf '%-30s  %-36s  %-20s  %-9s  %-30s  %s\n' "------------------------------" \
      "------------------------------------" "--------------------" "---------" "------------------------------" "-------"
  fi
  while IFS='|' read -r pid cwd sid branch source flags summary; do
    [ -z "$pid" ] && continue
    short_cwd=$(printf '%s' "$cwd" | sed "s#^$HOME#~#")
    if [ "$mode" = "live" ]; then
      printf '%-7s  %-30s  %-36s  %-20s  %-9s  %-30s  %s\n' "$pid" "$short_cwd" "$sid" "$branch" "$source" "$flags" "$summary"
    else
      printf '%-30s  %-36s  %-20s  %-9s  %-30s  %s\n' "$short_cwd" "$sid" "$branch" "$source" "$flags" "$summary"
    fi
  done
}

cmd_hibernate() {
  if [ "$DRY_RUN" = "1" ]; then
    collect_running | print_session_table live
    exit 0
  fi
  local rows n
  rows=$(collect_running)
  if [ -z "$rows" ]; then
    info "No running sessions matched (scope=$FILTER_MODE). Snapshot not written."
    exit 0
  fi
  ensure_state_dirs
  n=$(printf '%s\n' "$rows" | write_snapshot) || die "Failed to write snapshot."
  info "Hibernated $n session(s) (scope=$FILTER_MODE) to $SNAPSHOT_FILE"
  info "History kept in $HISTORY_DIR (last $HISTORY_KEEP)."
}

cmd_list() {
  if [ "$LIVE" = "1" ]; then
    collect_running | print_session_table live
    exit 0
  fi
  local snap
  snap=$(snapshot_for_read)
  [ -n "$snap" ] || die "No snapshot file at $SNAPSHOT_FILE. Run 'hibernate' first."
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
  # Render sessions via the shared table (pid column omitted).
  python3 - "$snap" <<'PY' | print_session_table snapshot
import json, sys
with open(sys.argv[1]) as fh:
    doc = json.load(fh)
for s in doc.get("sessions", []):
    sys.stdout.write("%s|%s|%s|%s|%s|%s|%s\n" % (
        s.get("pid", "-"), s.get("cwd", ""), s.get("session_id", ""),
        s.get("branch", ""), s.get("source", ""),
        " ".join(s.get("flags", []) or []),
        (s.get("summary", "") or "").replace("|", "/")))
PY
}

WAKE_RECFILE=""
cmd_wake() {
  local recfile
  recfile=$(mktemp "${TMPDIR:-/tmp}/ch_wake.XXXXXX")
  WAKE_RECFILE="$recfile"
  # shellcheck disable=SC2064
  trap 'rm -f "$WAKE_RECFILE"' EXIT

  if [ "$LIVE" = "1" ]; then
    if [ "$DRY_RUN" = "0" ] && [ "$FORK" = "0" ]; then
      err "wake --live needs --dry-run (print resume commands) or --fork (open"
      err "forked duplicates): plain wake would attach a second process to a"
      err "session id that is still live."
      exit 2
    fi
    collect_running | while IFS='|' read -r pid cwd sid branch source flags summary; do
      [ -z "$pid" ] && continue
      printf '%s\t%s\t%s\0' "$cwd" "$sid" "$flags"
    done > "$recfile"
    [ -s "$recfile" ] || { info "No running sessions matched (scope=$FILTER_MODE)."; exit 0; }
  else
    local snap
    snap=$(snapshot_for_read)
    [ -n "$snap" ] || die "No snapshot file at $SNAPSHOT_FILE. Run 'hibernate' first."

    # Duplicate-session guard: skip sessions that are still running (waking
    # them would attach two processes to one session id) unless --fork.
    local live_sids=""
    if [ "$DRY_RUN" = "0" ] && [ "$FORK" = "0" ]; then
      local saved_mode="$FILTER_MODE"
      FILTER_MODE="all"
      live_sids=$(collect_running | awk -F'|' '{print $3}')
      FILTER_MODE="$saved_mode"
    fi

    local cwd sid flags
    while IFS="$TAB" read -r cwd sid flags; do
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
      printf '%s\t%s\t%s\0' "$cwd" "$sid" "$flags"
    done < <(read_snapshot_records "$snap") > "$recfile"
    [ -s "$recfile" ] || { info "No wakeable sessions in snapshot (all gone or already running?)."; exit 0; }
  fi

  if [ "$DRY_RUN" = "1" ]; then
    launch_print "$recfile"
    exit 0
  fi

  local launcher
  launcher=$(resolve_launcher) || exit 1
  if [ "$launcher" = "print" ]; then
    err "No supported terminal launcher found. Showing commands instead:"
  fi
  dispatch_launcher "$launcher" "$recfile"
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

  # 9. hooks
  local settings
  settings=$(hooks_settings_file)
  if [ -f "$settings" ] && grep -q 'claude-hibernate' "$settings" 2>/dev/null; then
    prune_live_records
    doc_ok "hooks installed ($(live_record_count) live record(s))"
  else
    doc_warn "hooks not installed — session ids are heuristic (run: claude-hibernate hooks install)"
  fi

  # 10. snapshot
  local snap
  snap=$(snapshot_for_read 2>/dev/null)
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
  version)             printf 'claude-hibernate %s\n' "$CLAUDE_HIBERNATE_VERSION" ;;
  _hook-session-start) hook_session_start ;;
  _hook-session-end)   hook_session_end ;;
esac
