#!/bin/bash
# Sandboxed environment for docs/demo.tape. Everything lives under /tmp —
# no real Claude state, processes, or repos are read or written. The fake
# "running sessions" come from the test shims (tests/shims/ps, lsof), driven
# by the same table files the test suite uses. Source from the repo root.

DEMO_REPO=$(pwd)
DEMO=/tmp/claude-hibernate-demo
rm -rf "$DEMO" /tmp/demo
mkdir -p "$DEMO/bin" "$DEMO/state" "$DEMO/claude/projects"

cp "$DEMO_REPO/scripts/claude-hibernate.sh" "$DEMO/bin/claude-hibernate"
chmod +x "$DEMO/bin/claude-hibernate"

export PATH="$DEMO/bin:$DEMO_REPO/tests/shims:$PATH"
export CLAUDE_CONFIG_DIR="$DEMO/claude"
export CLAUDE_HIBERNATE_STATE_DIR="$DEMO/state"
export FAKE_PS_TABLE="$DEMO/ps.tsv"
export FAKE_CWD_TABLE="$DEMO/cwd.tsv"
export FAKE_PPID_TABLE="$DEMO/ppid.tsv"
export SHIM_LOG="$DEMO/shim.log"
: > "$FAKE_PS_TABLE"
: > "$FAKE_CWD_TABLE"
: > "$FAKE_PPID_TABLE"

demo_mangle() {
  python3 -c 'import sys; print("".join(c if c.isalnum() else "-" for c in sys.argv[1]))' "$1"
}

# demo_session <pid> <cwd> <branch> <sid> <title> <args> <age-seconds>
demo_session() {
  local pid=$1 cwd=$2 branch=$3 sid=$4 title=$5 args=$6 age=$7 proj
  mkdir -p "$cwd"
  git -C "$cwd" init -q 2>/dev/null
  git -C "$cwd" checkout -qb "$branch" 2>/dev/null
  git -C "$cwd" commit -q --allow-empty -m init 2>/dev/null
  printf '%s\t%s\t%s\n' "$pid" claude "$args" >> "$FAKE_PS_TABLE"
  printf '%s\t%s\n' "$pid" "$cwd" >> "$FAKE_CWD_TABLE"
  proj="$CLAUDE_CONFIG_DIR/projects/$(demo_mangle "$cwd")"
  mkdir -p "$proj"
  printf '{"type":"mode","mode":"normal"}\n{"type":"ai-title","aiTitle":"%s"}\n' \
    "$title" > "$proj/$sid.jsonl"
  python3 -c 'import os, sys, time
t = time.time() - float(sys.argv[2])
os.utime(sys.argv[1], (t, t))' "$proj/$sid.jsonl" "$age"
}

demo_session 40001 /tmp/demo/code/webapp feat/oauth-login \
  "6f2a9c1e-4b3d-4f88-9a10-3c5d7e2f8a01" "Add OAuth login flow" \
  "claude --dangerously-skip-permissions" 60
demo_session 40002 /tmp/demo/code/api-server main \
  "b81d4e77-2c96-4a05-8d3f-19e6a0c4b7d2" "Fix flaky payments test" \
  "claude" 120
demo_session 40003 /tmp/demo/code/infra fix/tf-drift \
  "e3c57a90-8f14-4d62-b7a8-52d0c9e1f634" "Debug Terraform drift in staging" \
  "claude --model opus" 240
