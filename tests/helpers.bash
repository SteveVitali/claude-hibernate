# Shared test helpers. Every test runs against fully isolated state:
# CLAUDE_CONFIG_DIR / CLAUDE_HIBERNATE_STATE_DIR / XDG_STATE_HOME point into a
# per-test tmpdir, and PATH is prepended with tests/shims (fake ps/lsof/tmux/
# claude/launchctl/systemctl/crontab/terminal CLIs). No test ever touches the
# real ~/.claude, real state, or real processes.

setup_isolated_env() {
  TESTTMP=$(mktemp -d "${TMPDIR:-/tmp}/ch-test.XXXXXX")
  export TESTTMP
  CH_SCRIPT="$BATS_TEST_DIRNAME/../scripts/claude-hibernate.sh"
  export CH_SCRIPT

  export PATH="$BATS_TEST_DIRNAME/shims:$PATH"
  export CLAUDE_CONFIG_DIR="$TESTTMP/claude"
  export CLAUDE_HIBERNATE_STATE_DIR="$TESTTMP/state"
  export XDG_STATE_HOME="$TESTTMP/xdg"
  export CLAUDE_HIBERNATE_LAUNCHD_DIR="$TESTTMP/launchd"
  export CLAUDE_HIBERNATE_SYSTEMD_DIR="$TESTTMP/systemd"
  export SHIM_LOG="$TESTTMP/shim.log"
  export FAKE_PS_TABLE="$TESTTMP/ps.tsv"
  export FAKE_CWD_TABLE="$TESTTMP/cwd.tsv"
  export FAKE_PPID_TABLE="$TESTTMP/ppid.tsv"
  export FAKE_CRONTAB="$TESTTMP/crontab.txt"
  export FAKE_PSTTY_TABLE="$TESTTMP/pstty.txt"
  export FAKE_TTY_TABLE="$TESTTMP/tty.tsv"
  # Never touch the real iTerm2 / layout runtime from tests; layout tests opt
  # back in with a capture fixture.
  export CLAUDE_HIBERNATE_NO_LAYOUT=1
  export CLAUDE_HIBERNATE_DATA_DIR="$TESTTMP/data"
  export CLAUDE_HIBERNATE_BOOT_ID="boot-test-1"
  unset CLAUDE_HIBERNATE_FILE CLAUDE_HIBERNATE_LAUNCHER CLAUDE_HIBERNATE_TRIGGER
  unset CLAUDE_HIBERNATE_OSA_CMD FAKE_PPID_DEFAULT FAKE_SYSTEMCTL_ABSENT TMUX
  unset CLAUDE_HIBERNATE_ITERM_PYTHON CLAUDE_HIBERNATE_ITERM_CAPTURE_FIXTURE CLAUDE_HIBERNATE_CONFIG_DIRS
  unset FAKE_SYSCTL_BOOTSESSIONUUID FAKE_SYSCTL_BOOTTIME

  mkdir -p "$CLAUDE_CONFIG_DIR/projects" "$TESTTMP/launchd" "$TESTTMP/systemd" "$TESTTMP/xdg"
  : > "$FAKE_PS_TABLE"
  : > "$FAKE_CWD_TABLE"
  : > "$FAKE_PPID_TABLE"
  : > "$SHIM_LOG"
}

teardown_isolated_env() {
  if [ -n "${FAKE_PROC_PIDS:-}" ]; then
    # shellcheck disable=SC2086
    kill $FAKE_PROC_PIDS 2>/dev/null || true
    FAKE_PROC_PIDS=""
  fi
  [ -n "${TESTTMP:-}" ] && rm -rf "$TESTTMP"
}

mangle() {
  python3 -c 'import sys; print("".join(c if (c.isascii() and c.isalnum()) else "-" * (2 if ord(c) > 0xFFFF else 1) for c in sys.argv[1]))' "$1"
}

# add_registry <config-dir> <pid> <sid> <cwd> [kind] [entrypoint] [name]
# — write a Claude Code session-registry record (<config>/sessions/<pid>.json).
add_registry() {
  mkdir -p "$1/sessions"
  python3 -c 'import json, sys
cfg, pid, sid, cwd, kind, ep, name = sys.argv[1:8]
json.dump({"pid": int(pid), "sessionId": sid, "cwd": cwd, "kind": kind,
           "entrypoint": ep, "name": name}, open("%s/sessions/%s.json" % (cfg, pid), "w"))' \
    "$1" "$2" "$3" "$4" "${5:-interactive}" "${6:-cli}" "${7:-}"
}

# add_proc <pid> <comm> <args> <cwd> — register a fake process.
add_proc() {
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$FAKE_PS_TABLE"
  printf '%s\t%s\n' "$1" "$4" >> "$FAKE_CWD_TABLE"
}

# make_transcript <cwd> <sid> <age-seconds> [title] [layout]
# layout: "flat" (default) or "sessions"
make_transcript() {
  local cwd="$1" sid="$2" age="${3:-0}" title="${4:-}" layout="${5:-flat}"
  local proj file
  proj="$CLAUDE_CONFIG_DIR/projects/$(mangle "$cwd")"
  if [ "$layout" = "sessions" ]; then
    mkdir -p "$proj/sessions"
    file="$proj/sessions/$sid.jsonl"
  else
    mkdir -p "$proj"
    file="$proj/$sid.jsonl"
  fi
  {
    printf '{"type":"mode","mode":"normal","sessionId":"%s"}\n' "$sid"
    [ -n "$title" ] && printf '{"type":"ai-title","aiTitle":"%s","sessionId":"%s"}\n' "$title" "$sid"
  } > "$file"
  python3 -c 'import os, sys, time
t = time.time() - float(sys.argv[2])
os.utime(sys.argv[1], (t, t))' "$file" "$age"
}

# start_real_proc <cwd> — spawn a real sleeping process with the given cwd
# (needed on Linux, where pid_cwd reads /proc/<pid>/cwd for real pids).
# Sets REAL_PROC_PID; registers the pid for teardown cleanup. Must NOT be
# called in a command substitution: the pid registration would be lost in the
# subshell. Stdio is detached (and bats' fd 3 closed) so nothing holds the
# test's output pipes open while the process sleeps.
start_real_proc() {
  local cwd="$1"
  ( cd "$cwd" && exec sleep 300 ) </dev/null >/dev/null 2>&1 3>&- &
  REAL_PROC_PID=$!
  FAKE_PROC_PIDS="${FAKE_PROC_PIDS:-} $REAL_PROC_PID"
}

# write_snapshot_fixture <file> <session-json>...
write_snapshot_fixture() {
  local file="$1"; shift
  mkdir -p "$(dirname "$file")"
  {
    printf '{"schema":2,"tool_version":"test","snapshot_at":"2026-07-16T00:00:00-04:00",'
    printf '"scope":"all","trigger":"manual","count":%d,"sessions":[' "$#"
    local first=1 s
    for s in "$@"; do
      [ "$first" = "1" ] || printf ','
      printf '%s' "$s"
      first=0
    done
    printf ']}\n'
  } > "$file"
}

session_json() {
  # session_json <cwd> <sid> [flags-space-joined]
  python3 -c 'import json, sys
print(json.dumps({"session_id": sys.argv[2], "cwd": sys.argv[1], "branch": "main",
                  "summary": "s", "flags": sys.argv[3].split() if len(sys.argv) > 3 else [],
                  "source": "heuristic"}), end="")' "$1" "$2" ${3:+"$3"}
}

# iso_ago <seconds> — local ISO-8601 timestamp that many seconds ago.
iso_ago() {
  python3 -c 'import datetime, sys
print((datetime.datetime.now().astimezone() - datetime.timedelta(seconds=int(sys.argv[1]))).isoformat(timespec="seconds"))' "$1"
}

# write_snap3 <file> <snapshot_at> <boot_id> <boot_time> <sid>=<cwd>[=<pid>]...
# — a schema-3 snapshot. Pass boot_time "" to omit it, as v1.1 did (v1.1
# stored macOS kern.boottime seconds as boot_id).
write_snap3() {
  python3 -c 'import json, os, sys
f, at, bid, bt = sys.argv[1:5]
ss = []
for spec in sys.argv[5:]:
    p = spec.split("=")
    s = {"session_id": p[0], "cwd": p[1], "branch": "", "summary": "", "flags": [],
         "source": "registry", "kind": "interactive"}
    if len(p) > 2:
        s["pid"] = int(p[2])
    ss.append(s)
doc = {"schema": 3, "tool_version": "test", "snapshot_at": at, "boot_id": bid}
if bt:
    doc["boot_time"] = int(bt)
doc.update({"scope": "all", "trigger": "auto", "count": len(ss), "sessions": ss})
os.makedirs(os.path.dirname(f) or ".", exist_ok=True)
json.dump(doc, open(f, "w"))' "$@"
}

# snap_field <file> <python-expr over d> — print a value from a snapshot.
snap_field() {
  python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"
}
