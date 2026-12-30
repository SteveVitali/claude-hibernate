#!/usr/bin/env bats
# Test suite for claude-hibernate. See docs/SPEC.md §9 for the test matrix.

load helpers

setup()    { setup_isolated_env; }
teardown() { teardown_isolated_env; }

UUID1="11111111-1111-1111-1111-111111111111"
UUID2="22222222-2222-2222-2222-222222222222"
UUID3="33333333-3333-3333-3333-333333333333"
UUID4="44444444-4444-4444-4444-444444444444"
UUID5="55555555-5555-5555-5555-555555555555"
# Fake macOS kern.bootsessionuuid values (see tests/shims/sysctl).
BOOTA="AAAAAAAA-0000-4000-8000-000000000001"
BOOTB="BBBBBBBB-0000-4000-8000-000000000002"

# --- CLI basics (T29) ---------------------------------------------------------

@test "T29: unknown argument exits 2" {
  run "$CH_SCRIPT" bogus
  [ "$status" -eq 2 ]
}

@test "T29: bare invocation exits 2" {
  run "$CH_SCRIPT"
  [ "$status" -eq 2 ]
}

@test "T29: --version prints semver" {
  run "$CH_SCRIPT" --version
  [ "$status" -eq 0 ]
  [[ "$output" =~ claude-hibernate\ [0-9]+\.[0-9]+\.[0-9]+ ]]
}

@test "T29: help prints usage" {
  run "$CH_SCRIPT" help
  [ "$status" -eq 0 ]
  [[ "$output" == *"USAGE"* ]]
  [[ "$output" == *"hibernate"* ]]
}

# --- Detection classification (T1-T5, T13) -------------------------------------

@test "T1: rule A — comm basenames to claude (homebrew path)" {
  local cwd="$TESTTMP/projA"; mkdir -p "$cwd"
  add_proc 3999901 "/opt/homebrew/Caskroom/claude-code/2.1.202/claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10 "Title A"
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID1"* ]]
  [[ "$output" == *"Title A"* ]]
}

@test "T2: rule B — versioned native binary path" {
  local cwd="$TESTTMP/projB"; mkdir -p "$cwd"
  add_proc 3999902 "/home/u/.local/share/claude/versions/2.1.202" "2.1.202" "$cwd"
  make_transcript "$cwd" "$UUID2" 10
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID2"* ]]
}

@test "T3: rule C — bare version comm + cwd correlates to a project dir (also verifies per-char mangling)" {
  local cwd="$TESTTMP/my.repo x"; mkdir -p "$cwd"
  add_proc 3999903 "2.1.202" "2.1.202" "$cwd"
  make_transcript "$cwd" "$UUID3" 10
  # Explicit per-character mangling check (T13): dot and space become '-'
  local expected_proj
  expected_proj=$(mangle "$cwd")
  [ -d "$CLAUDE_CONFIG_DIR/projects/$expected_proj" ]
  [[ "$expected_proj" != *" "* ]]
  [[ "$expected_proj" != *"."* ]]
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID3"* ]]
}

@test "T4: negative — version-shaped process with no claude evidence is NOT detected" {
  local cwd="$TESTTMP/notclaude"; mkdir -p "$cwd"
  add_proc 3999904 "2.3.4" "2.3.4" "$cwd"
  # no project dir for this cwd
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *"3999904"* ]]
}

@test "T5: self/ancestor exclusion — ancestor claude pid is not captured" {
  local cwd="$TESTTMP/projE"; mkdir -p "$cwd"
  add_proc 3999905 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  # Make every unknown pid's parent be 3999905 → it is in $$'s ancestor chain.
  export FAKE_PPID_DEFAULT=3999905
  printf '3999905\t1\n' >> "$FAKE_PPID_TABLE"
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *"3999905"* ]]
}

# --- Infrastructure exclusion (T5b): daemon / bg-pty-host / bg-spare / their
# subagent children are Claude Code background helpers, not sessions. Each
# would otherwise pass classification (comm basenames to "claude") and get a
# session id from the newest-transcript heuristic — the exact false-positive
# users hit with 2.1.x's daemon architecture.

@test "T5b: 'claude daemon run' is excluded despite a correlating transcript" {
  local cwd="$TESTTMP/projD"; mkdir -p "$cwd"
  add_proc 3999910 "claude" "claude daemon run --origin transient" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *"3999910"* ]]
  [[ "$output" != *"$UUID1"* ]]
}

@test "T5b: --bg-pty-host and --bg-spare helpers are excluded" {
  local cwd="$TESTTMP/projP"; mkdir -p "$cwd"
  add_proc 3999911 "claude" "claude --bg-pty-host /tmp/x.sock 166 25 -- claude --bg-spare y" "$cwd"
  add_proc 3999912 "claude" "claude bg-spare --bg-spare /tmp/z.sock" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  make_transcript "$cwd" "$UUID2" 20
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *"3999911"* ]]
  [[ "$output" != *"3999912"* ]]
}

@test "T5b: a session child of a --bg-pty-host helper is excluded via ancestry" {
  local cwd="$TESTTMP/projC"; mkdir -p "$cwd"
  # Parent is a pty-host helper; the child carries a normal session cmdline and
  # NO marker of its own — it must still be excluded because it descends from
  # infrastructure (mirrors the real pty-host → forked session process tree).
  add_proc 3999913 "claude" "claude --bg-pty-host /tmp/a.sock 166 25 -- claude --session-id $UUID2" "$cwd"
  add_proc 3999914 "claude" "claude --session-id $UUID2 --resume $UUID1 --permission-mode bypassPermissions" "$cwd"
  printf '3999914\t3999913\n' >> "$FAKE_PPID_TABLE"
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" != *"3999914"* ]]
}

@test "T5b: a real interactive session is NOT excluded (guards against overreach)" {
  local cwd="$TESTTMP/projReal"; mkdir -p "$cwd"
  # Ordinary shell-parented session whose prompt merely mentions "daemon" — the
  # word is not the subcommand token, so it must survive detection.
  add_proc 3999915 "claude" "claude --dangerously-skip-permissions restart the daemon" "$cwd"
  printf '3999915\t4242\n' >> "$FAKE_PPID_TABLE"   # parented to a shell, not the daemon
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"3999915"* ]]
  [[ "$output" == *"$UUID1"* ]]
}

# --- Session-id resolution (T6-T9) ---------------------------------------------

@test "T6: two pids in one cwd map to the two newest transcripts" {
  local cwd="$TESTTMP/shared"; mkdir -p "$cwd"
  add_proc 3999906 "claude" "claude" "$cwd"
  add_proc 3999907 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10   # newest
  make_transcript "$cwd" "$UUID2" 100
  make_transcript "$cwd" "$UUID3" 1000 # oldest — must NOT be used
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID1"* ]]
  [[ "$output" == *"$UUID2"* ]]
  [[ "$output" != *"$UUID3"* ]]
}

@test "T7: sessions/ subdir transcript layout is found" {
  local cwd="$TESTTMP/projS"; mkdir -p "$cwd"
  add_proc 3999908 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID4" 10 "SubdirTitle" "sessions"
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID4"* ]]
}

@test "T8: --resume <uuid> in args beats the transcript heuristic" {
  local cwd="$TESTTMP/projR"; mkdir -p "$cwd"
  add_proc 3999909 "claude" "claude --resume $UUID2 --dangerously-skip-permissions" "$cwd"
  make_transcript "$cwd" "$UUID1" 10   # newest transcript is a DIFFERENT sid
  make_transcript "$cwd" "$UUID2" 500
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID2"* ]]
  [[ "$output" != *"$UUID1"* ]]
}

@test "T9: hook live record beats everything; stale records are pruned" {
  local cwd="$TESTTMP/projH"; mkdir -p "$cwd"
  local pid
  start_real_proc "$cwd"; pid=$REAL_PROC_PID
  add_proc "$pid" "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  make_transcript "$cwd" "$UUID2" 500
  mkdir -p "$CLAUDE_HIBERNATE_STATE_DIR/live"
  printf '{"pid":%s,"session_id":"%s","cwd":"%s"}\n' "$pid" "$UUID2" "$cwd" \
    > "$CLAUDE_HIBERNATE_STATE_DIR/live/$pid.json"
  # stale record for a dead pid must get pruned
  printf '{"pid":3999999,"session_id":"%s","cwd":"/x"}\n' "$UUID3" \
    > "$CLAUDE_HIBERNATE_STATE_DIR/live/3999999.json"
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID2"* ]]
  [[ "$output" == *"hook"* ]]
  [ ! -f "$CLAUDE_HIBERNATE_STATE_DIR/live/3999999.json" ]
}

# --- Summary + flags (T10, T11) --------------------------------------------------

@test "T10: summary prefers ai-title; falls back to first user text; tolerates junk" {
  local cwd="$TESTTMP/projT"; mkdir -p "$cwd"
  add_proc 3999910 "claude" "claude" "$cwd"
  local proj="$CLAUDE_CONFIG_DIR/projects/$(mangle "$cwd")"
  mkdir -p "$proj"
  {
    printf 'this line is not json at all\n'
    printf '{"type":"mode","mode":"normal"}\n'
    printf '{"type":"user","message":{"content":[{"type":"text","text":"user text fallback"}]}}\n'
    printf '{"type":"ai-title","aiTitle":"The AI Title"}\n'
  } > "$proj/$UUID1.jsonl"
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"The AI Title"* ]]

  # user-text fallback when no ai-title/summary present
  {
    printf '{"type":"mode","mode":"normal"}\n'
    printf '{"type":"user","message":{"content":"plain user message"}}\n'
  } > "$proj/$UUID1.jsonl"
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"plain user message"* ]]
}

@test "T11: whitelisted flags are captured; junk flags are not" {
  local cwd="$TESTTMP/projF"; mkdir -p "$cwd"
  add_proc 3999911 "claude" "claude --model opus --output-format json --dangerously-skip-permissions --verbose" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"--model opus"* ]]
  [[ "$output" == *"--dangerously-skip-permissions"* ]]
  [[ "$output" != *"--output-format"* ]]
}

# --- Scope filtering (T12) --------------------------------------------------------

@test "T12: --here scope filters by \$PWD, handles prefixes with spaces" {
  local base="$TESTTMP/wt space"
  local inside="$base/proj" outside="$TESTTMP/other"
  mkdir -p "$inside" "$outside"
  add_proc 3999912 "claude" "claude" "$inside"
  add_proc 3999913 "claude" "claude" "$outside"
  make_transcript "$inside" "$UUID1" 10
  make_transcript "$outside" "$UUID2" 10
  cd "$base"
  run "$CH_SCRIPT" hibernate --here --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID1"* ]]
  [[ "$output" != *"$UUID2"* ]]
}

# --- Snapshot lifecycle (T14, T15, T17, T27) ----------------------------------------

@test "T14: hibernate writes schema-3 snapshot + history, prunes to HISTORY_KEEP" {
  local cwd="$TESTTMP/projW"; mkdir -p "$cwd"
  add_proc 3999914 "claude" "claude --dangerously-skip-permissions" "$cwd"
  make_transcript "$cwd" "$UUID1" 10 "WriteMe"
  export CLAUDE_HIBERNATE_HISTORY_KEEP=2
  run "$CH_SCRIPT" hibernate --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"Hibernated 1 session(s)"* ]]
  run python3 -c "
import json
d = json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json'))
assert d['schema'] == 3, d
assert d['boot_id'] == 'boot-test-1', d
assert d['count'] == 1, d
s = d['sessions'][0]
assert s['session_id'] == '$UUID1', s
assert s['flags'] == ['--dangerously-skip-permissions'], s
assert s['source'] == 'heuristic', s
print('SNAPSHOT-OK')
"
  [[ "$output" == *"SNAPSHOT-OK"* ]]
  sleep 1.1; "$CH_SCRIPT" hibernate --all >/dev/null
  sleep 1.1; "$CH_SCRIPT" hibernate --all >/dev/null
  local n
  n=$(ls "$CLAUDE_HIBERNATE_STATE_DIR/history/" | wc -l | tr -d ' ')
  [ "$n" -eq 2 ]
}

@test "T15: hibernate --dry-run writes nothing" {
  local cwd="$TESTTMP/projD"; mkdir -p "$cwd"
  add_proc 3999915 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" hibernate --all --dry-run
  [ "$status" -eq 0 ]
  [ ! -f "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" ]
}

@test "T17: wake reads a legacy v0 (schema-1) snapshot" {
  local cwd="$TESTTMP/legacy"; mkdir -p "$cwd"
  printf '{"snapshot_at":"x","scope":"repo","count":1,"sessions":[{"session_id":"%s","cwd":"%s","branch":"b","summary":""}]}\n' \
    "$UUID1" "$cwd" > "$XDG_STATE_HOME/claude-hibernate.json"
  run "$CH_SCRIPT" wake --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"legacy snapshot"* ]]
  [[ "$output" == *"claude --resume $UUID1"* ]]
}

@test "T27: list renders snapshot header + rows; missing snapshot exits 1" {
  run "$CH_SCRIPT" list
  [ "$status" -eq 1 ]
  local cwd="$TESTTMP/projL"; mkdir -p "$cwd"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1" "--model opus")"
  run "$CH_SCRIPT" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"scope: all"* ]]
  [[ "$output" == *"$UUID1"* ]]
  [[ "$output" == *"--model opus"* ]]
}

@test "T27b: list --live shows running sessions with PID column" {
  local cwd="$TESTTMP/projLL"; mkdir -p "$cwd"
  add_proc 3999919 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID2" 10
  run "$CH_SCRIPT" list --live --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"PID"* ]]
  [[ "$output" == *"3999919"* ]]
  [[ "$output" == *"$UUID2"* ]]
}

# --- Wake (T16, T18, T19, T20) --------------------------------------------------------

@test "T16: wake --dry-run emits cd-quoted resume commands with flags" {
  local cwd="$TESTTMP/with space"; mkdir -p "$cwd"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1" "--dangerously-skip-permissions")"
  run "$CH_SCRIPT" wake --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"'$TESTTMP/with space'"* ]]
  [[ "$output" == *"claude --resume $UUID1 --dangerously-skip-permissions"* ]]
}

@test "T16b: wake --fork appends --fork-session" {
  local cwd="$TESTTMP/projFk"; mkdir -p "$cwd"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1")"
  run "$CH_SCRIPT" wake --dry-run --fork
  [ "$status" -eq 0 ]
  [[ "$output" == *"--fork-session"* ]]
}

@test "T18: wake skips sessions whose cwd is gone" {
  local cwd="$TESTTMP/gone-dir"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1")"
  run "$CH_SCRIPT" wake --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"cwd gone"* ]]
  [[ "$output" != *"claude --resume"* ]]
}

@test "T19: duplicate-session guard skips live session ids; --fork overrides" {
  local cwd="$TESTTMP/projDup"; mkdir -p "$cwd"
  add_proc 3999916 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1")"
  export CLAUDE_HIBERNATE_LAUNCHER=print
  run "$CH_SCRIPT" wake
  [ "$status" -eq 0 ]
  [[ "$output" == *"Already running"* ]]
  [[ "$output" != *"cd "* ]]
  run "$CH_SCRIPT" wake --fork
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude --resume $UUID1"*"--fork-session"* ]]
}

@test "T20: wake --live refuses without --dry-run/--fork; works with --dry-run" {
  run "$CH_SCRIPT" wake --live
  [ "$status" -eq 2 ]
  local cwd="$TESTTMP/projLv"; mkdir -p "$cwd"
  add_proc 3999917 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID2" 10
  run "$CH_SCRIPT" wake --live --all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude --resume $UUID2"* ]]
}

# --- Launchers (T21, T22, T23 + backend smoke) -------------------------------------

@test "T21: tmux backend outside tmux creates a detached session + windows" {
  local cwd1="$TESTTMP/t1" cwd2="$TESTTMP/t2"; mkdir -p "$cwd1" "$cwd2"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd1" "$UUID1")" "$(session_json "$cwd2" "$UUID2")"
  run "$CH_SCRIPT" wake --fork --launcher tmux
  [ "$status" -eq 0 ]
  grep -q "tmux new-session -d -s claude-wake -c $cwd1" "$SHIM_LOG"
  grep -q "tmux new-window -t claude-wake -c $cwd2" "$SHIM_LOG"
  [[ "$output" == *"tmux attach -t claude-wake"* ]]
}

@test "T21b: tmux backend inside tmux opens windows in the current session" {
  local cwd="$TESTTMP/t3"; mkdir -p "$cwd"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1")"
  TMUX="/tmp/fake,1,0" run "$CH_SCRIPT" wake --fork --launcher tmux
  [ "$status" -eq 0 ]
  grep -q "tmux new-window -c $cwd" "$SHIM_LOG"
  ! grep -q "new-session" "$SHIM_LOG"
}

@test "T22: iTerm2 backend generates a correct 2-column grid AppleScript" {
  if [ "$(uname -s)" != "Darwin" ] || [ ! -d "/Applications/iTerm.app" ]; then
    skip "iTerm2 not installed"
  fi
  local c1="$TESTTMP/i1" c2="$TESTTMP/i2" c3="$TESTTMP/i3 \"q\""; mkdir -p "$c1" "$c2" "$c3"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$c1" "$UUID1")" "$(session_json "$c2" "$UUID2")" "$(session_json "$c3" "$UUID3")"
  export CLAUDE_HIBERNATE_OSA_CMD=cat
  run "$CH_SCRIPT" wake --fork --launcher iterm2
  [ "$status" -eq 0 ]
  [[ "$output" == *'tell application "iTerm2"'* ]]
  # 3 sessions → 2 rows (1 horizontal split), 1 vertical split, 3 write text
  [ "$(printf '%s\n' "$output" | grep -c 'split horizontally')" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c 'split vertically')" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c 'write text')" -eq 3 ]
  # cwd double quotes: single-quoted for the shell, then AppleScript-escaped
  [[ "$output" == *"i3 \\\"q\\\"'"* ]]
}

@test "T23: launcher resolution — env var honored; explicit unavailable launcher fails" {
  local cwd="$TESTTMP/projX"; mkdir -p "$cwd"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1")"
  CLAUDE_HIBERNATE_LAUNCHER=print run "$CH_SCRIPT" wake --fork
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude --resume $UUID1"* ]]
  run "$CH_SCRIPT" wake --fork --launcher no-such-launcher
  [ "$status" -eq 1 ]
}

@test "backend smoke: kitty/wezterm/alacritty/gnome-terminal/konsole invoke their CLIs" {
  local cwd="$TESTTMP/projK"; mkdir -p "$cwd"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1")"
  local l i
  for l in kitty wezterm alacritty gnome-terminal konsole; do
    : > "$SHIM_LOG"
    run "$CH_SCRIPT" wake --fork --launcher "$l"
    [ "$status" -eq 0 ]
    # konsole (and fallback paths) background their spawns — wait for the log
    for i in 1 2 3 4 5 6 7 8 9 10; do
      grep -q "^$l " "$SHIM_LOG" && break
      sleep 0.2
    done
    grep -q "^$l " "$SHIM_LOG" || { echo "no $l invocation logged"; false; }
    grep -q -- "$UUID1" "$SHIM_LOG" || { echo "$l did not receive the resume cmd"; false; }
  done
}

# --- Hooks (T24, T25) ------------------------------------------------------------

@test "T24: hooks install/uninstall are idempotent and preserve user settings" {
  printf '{"model":"opus","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"user-hook"}]}]}}' \
    > "$CLAUDE_CONFIG_DIR/settings.json"
  run "$CH_SCRIPT" hooks install
  [ "$status" -eq 0 ]
  run "$CH_SCRIPT" hooks install
  [ "$status" -eq 0 ]
  run python3 -c "
import json
d = json.load(open('$CLAUDE_CONFIG_DIR/settings.json'))
assert d['model'] == 'opus', d
cmds = [h['command'] for m in d['hooks']['SessionStart'] for h in m['hooks']]
assert len([c for c in cmds if 'claude-hibernate' in c]) == 1, cmds
assert 'user-hook' in cmds, cmds
ends = [h['command'] for m in d['hooks']['SessionEnd'] for h in m['hooks']]
assert len(ends) == 1 and 'claude-hibernate' in ends[0], ends
print('INSTALL-OK')
"
  [[ "$output" == *"INSTALL-OK"* ]]
  [ -f "$CLAUDE_CONFIG_DIR/settings.json.claude-hibernate-backup" ]
  run "$CH_SCRIPT" hooks uninstall
  [ "$status" -eq 0 ]
  run python3 -c "
import json
d = json.load(open('$CLAUDE_CONFIG_DIR/settings.json'))
assert d['model'] == 'opus', d
cmds = [h['command'] for m in d['hooks']['SessionStart'] for h in m['hooks']]
assert cmds == ['user-hook'], cmds
assert 'SessionEnd' not in d['hooks'], d
print('UNINSTALL-OK')
"
  [[ "$output" == *"UNINSTALL-OK"* ]]
}

@test "T24b: hooks status reports installed state" {
  run "$CH_SCRIPT" hooks status
  [ "$status" -eq 0 ]
  [[ "$output" == *"hooks installed: no"* ]]
  "$CH_SCRIPT" hooks install >/dev/null
  run "$CH_SCRIPT" hooks status
  [ "$status" -eq 0 ]
  [[ "$output" == *"hooks installed: yes"* ]]
}

@test "T25: hook handlers write and remove live records; malformed stdin is harmless" {
  echo "{\"session_id\":\"$UUID1\",\"cwd\":\"/tmp\",\"transcript_path\":\"/tmp/t.jsonl\"}" \
    | "$CH_SCRIPT" _hook-session-start
  [ "$(ls "$CLAUDE_HIBERNATE_STATE_DIR/live/" | wc -l | tr -d ' ')" -eq 1 ]
  local rec
  rec=$(cat "$CLAUDE_HIBERNATE_STATE_DIR/live/"*.json)
  [[ "$rec" == *"$UUID1"* ]]
  "$CH_SCRIPT" _hook-session-end </dev/null
  [ "$(ls "$CLAUDE_HIBERNATE_STATE_DIR/live/" 2>/dev/null | wc -l | tr -d ' ')" -eq 0 ]
  # malformed stdin: still exit 0, no record
  echo "this is not json" | "$CH_SCRIPT" _hook-session-start
  [ "$(ls "$CLAUDE_HIBERNATE_STATE_DIR/live/" 2>/dev/null | wc -l | tr -d ' ')" -eq 0 ]
}

# --- Auto (T26) --------------------------------------------------------------------

@test "T26: auto enable/status/disable via the platform mechanism" {
  run "$CH_SCRIPT" auto enable --interval 5
  [ "$status" -eq 0 ]
  if [ "$(uname -s)" = "Darwin" ]; then
    local plist="$CLAUDE_HIBERNATE_LAUNCHD_DIR/com.claude-hibernate.autosnapshot.plist"
    [ -f "$plist" ]
    grep -q "<integer>300</integer>" "$plist"
    grep -q "CLAUDE_HIBERNATE_TRIGGER" "$plist"
    grep -q "launchctl load" "$SHIM_LOG"
  else
    [ -f "$CLAUDE_HIBERNATE_SYSTEMD_DIR/claude-hibernate-auto.timer" ] || grep -q "claude-hibernate-auto" "$FAKE_CRONTAB"
  fi
  run "$CH_SCRIPT" auto status
  [ "$status" -eq 0 ]
  [[ "$output" == *"enabled  : yes"* ]]
  run "$CH_SCRIPT" auto disable
  [ "$status" -eq 0 ]
  run "$CH_SCRIPT" auto status
  [[ "$output" == *"enabled  : no"* ]]
}

@test "T26b: auto enable rejects repo/here scopes and bad intervals" {
  run "$CH_SCRIPT" auto enable --scope repo
  [ "$status" -eq 2 ]
  run "$CH_SCRIPT" auto enable --interval nope
  [ "$status" -eq 2 ]
}

@test "T26c: auto enable via cron when systemd is unavailable (Linux)" {
  [ "$(uname -s)" = "Linux" ] || skip "cron fallback path is Linux-only"
  export FAKE_SYSTEMCTL_ABSENT=1
  run "$CH_SCRIPT" auto enable --interval 7
  [ "$status" -eq 0 ]
  grep -q "\*/7 \* \* \* \*" "$FAKE_CRONTAB"
  grep -q "CLAUDE_HIBERNATE_TRIGGER=auto" "$FAKE_CRONTAB"
  run "$CH_SCRIPT" auto disable
  [ "$status" -eq 0 ]
  ! grep -q "claude-hibernate-auto" "$FAKE_CRONTAB"
}

# --- Doctor (T28) --------------------------------------------------------------------

@test "T28: doctor passes on a healthy fixture" {
  local cwd="$TESTTMP/projDoc"; mkdir -p "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok    claude on PATH"* ]]
}

@test "T28b: doctor fails (exit 1) when claude is missing" {
  PATH="/usr/bin:/bin" run "$CH_SCRIPT" doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL"* ]]
}

# --- Quiet mode ------------------------------------------------------------------------

@test "quiet: hibernate --quiet emits nothing on success" {
  local cwd="$TESTTMP/projQ"; mkdir -p "$cwd"
  add_proc 3999918 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" hibernate --all --quiet
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -f "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" ]
}

# --- v1.1: session registry, profiles, background sessions ---------------------

@test "R1: registry record gives the exact id (beats args + transcript heuristics)" {
  local cwd="$TESTTMP/projReg"; mkdir -p "$cwd"
  start_real_proc "$cwd"; local pid=$REAL_PROC_PID
  add_proc "$pid" "claude" "claude --resume $UUID1 --fork-session --chrome" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  make_transcript "$cwd" "$UUID2" 20
  add_registry "$CLAUDE_CONFIG_DIR" "$pid" "$UUID3" "$cwd" interactive cli "Reg Name"
  run "$CH_SCRIPT" list --live --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID3"*"registry"*"--chrome"*"Reg Name"* ]]
  [[ "$output" != *"$UUID1"* ]]
}

@test "R2: sibling profile dir + background session → CLAUDE_CONFIG_DIR + --bg on wake; --no-bg skips" {
  local cwd="$TESTTMP/projBg" cfg2="$CLAUDE_CONFIG_DIR-work"; mkdir -p "$cwd" "$cfg2/projects"
  start_real_proc "$cwd"; local pid=$REAL_PROC_PID
  add_registry "$cfg2" "$pid" "$UUID2" "$cwd" bg cli "bg job"
  run "$CH_SCRIPT" hibernate --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"Hibernated 1 session(s) (1 background)"* ]]
  run python3 -c "
import json
s = json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json'))['sessions'][0]
assert s['kind'] == 'bg' and s['config_dir'] == '$cfg2', s
print('BG-OK')"
  [[ "$output" == *"BG-OK"* ]]
  run "$CH_SCRIPT" wake --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"CLAUDE_CONFIG_DIR=$cfg2 claude --bg --resume $UUID2"* ]]
  run "$CH_SCRIPT" wake --dry-run --no-bg
  [[ "$output" != *"--bg --resume"* ]]
  [[ "$output" == *"Skipping 1 background session(s)"* ]]
}

@test "R3: dead/recycled registry records are ignored; SDK (-p) children are excluded everywhere" {
  local cwd="$TESTTMP/projSdk"; mkdir -p "$cwd"
  start_real_proc "$cwd"; local pid=$REAL_PROC_PID
  add_proc "$pid" "claude" "claude -p do-the-thing" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  add_registry "$CLAUDE_CONFIG_DIR" "$pid" "$UUID1" "$cwd" interactive sdk-cli
  add_registry "$CLAUDE_CONFIG_DIR" 3999990 "$UUID2" "$cwd" interactive cli   # dead pid
  run "$CH_SCRIPT" list --live --all
  [ "$status" -eq 0 ]
  [[ "$output" != *"$UUID1"* ]]
  [[ "$output" != *"$UUID2"* ]]
}

@test "R4: heuristic ids — --fork-session ignores the parent --resume id; --session-id wins" {
  local cwd="$TESTTMP/projFork" cwd2="$TESTTMP/projSid"; mkdir -p "$cwd" "$cwd2"
  add_proc 3999930 "claude" "claude --resume $UUID2 --fork-session" "$cwd"
  make_transcript "$cwd" "$UUID1" 10     # the fork's own (newest) transcript
  make_transcript "$cwd" "$UUID2" 500
  add_proc 3999931 "claude" "claude --session-id $UUID3" "$cwd2"
  make_transcript "$cwd2" "$UUID3" 500
  make_transcript "$cwd2" "$UUID4" 10
  run "$CH_SCRIPT" list --live --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"3999930"*"$UUID1"* ]]
  [[ "$output" == *"3999931"*"$UUID3"* ]]
}

@test "R5: non-ASCII cwd (e.g. Rh-e-macron-ma) maps to Claude's mangled project dir" {
  local cwd="$TESTTMP/Rhēma"; mkdir -p "$cwd"
  add_proc 3999932 "claude" "claude" "$cwd"
  make_transcript "$cwd" "$UUID1" 10 "Unicode OK"
  [ -d "$CLAUDE_CONFIG_DIR/projects/$(mangle "$cwd")" ]
  [[ "$(mangle "$cwd")" == *"-Rh-ma" ]]
  run "$CH_SCRIPT" list --live --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"$UUID1"*"Unicode OK"* ]]
}

@test "R6: Claude-in-Chrome native host is infrastructure, not a session" {
  local cwd="$TESTTMP/projCh"; mkdir -p "$cwd"
  add_proc 3999933 "/opt/homebrew/Caskroom/claude-code/2.1.330/claude" "/opt/homebrew/Caskroom/claude-code/2.1.330/claude --chrome-native-host" "$cwd"
  make_transcript "$cwd" "$UUID1" 10
  run "$CH_SCRIPT" list --live --all
  [ "$status" -eq 0 ]
  [[ "$output" != *"$UUID1"* ]]
}

@test "Q1: resume commands quote non-ASCII and spaced paths as valid UTF-8" {
  local cwd="$TESTTMP/Rhēma dir"; mkdir -p "$cwd"
  write_snapshot_fixture "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" \
    "$(session_json "$cwd" "$UUID1" "--model claude-opus-5-5[1m]")"
  run "$CH_SCRIPT" wake --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"cd '$cwd' && claude --resume $UUID1 --model 'claude-opus-5-5[1m]'"* ]]
  printf '%s' "$output" | python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")'
}

# --- v1.1: layouts ---------------------------------------------------------------

# A captured iTerm2 tree: two columns; left = a Claude session (tty ttys101),
# right = a shell running `python3 watch.py` (tty ttys102).
layout_fixture() {
  cat > "$TESTTMP/rawlayout.json" <<'JSON'
{"windows": [{"frame": [0, 0, 1920, 1080], "fullscreen": true, "current_tab": 0, "tabs": [{"root":
  {"split": "vertical", "children": [
    {"guid": "G1", "cols": 100, "rows": 50, "tty": "/dev/ttys101", "profile": "Default", "font": "Monaco 7"},
    {"guid": "G2", "cols": 90, "rows": 50, "tty": "/dev/ttys102", "profile": "Default", "font": "Monaco 7"}]}}]}]}
JSON
  export CLAUDE_HIBERNATE_ITERM_CAPTURE_FIXTURE="$TESTTMP/rawlayout.json"
  export CLAUDE_HIBERNATE_NO_LAYOUT=0
}

@test "L1: hibernate --all records the split tree; panes map to sessions by tty, others keep cwd + command" {
  local cwd="$TESTTMP/projLay" other="$TESTTMP/other dir"; mkdir -p "$cwd" "$other"
  start_real_proc "$cwd"; local pid=$REAL_PROC_PID
  add_registry "$CLAUDE_CONFIG_DIR" "$pid" "$UUID1" "$cwd"
  printf '%s\tttys101\n' "$pid" > "$FAKE_TTY_TABLE"
  printf '700 1 ttys102 Ss -zsh\n701 700 ttys102 S+ python3 watch.py --fast\n' > "$FAKE_PSTTY_TABLE"
  printf '701\t%s\n700\t%s\n' "$other" "$other" >> "$FAKE_CWD_TABLE"
  layout_fixture
  run "$CH_SCRIPT" hibernate --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"layout: iTerm2 window 1 (full screen) tab 1: 2 columns [1|1], 2 pane(s) (1 claude, 1 other)"* ]]
  run python3 -c "
import json
lay = json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json'))['layouts']['iterm2']
root = lay['windows'][0]['tabs'][0]['root']
a, b = root['children']
assert root['split'] == 'vertical', root
assert a['session_id'] == '$UUID1' and a['tty'] == 'ttys101' and a['font'] == 'Monaco 7', a
assert 'session_id' not in b and b['command'] == 'python3 watch.py --fast' and b['cwd'] == '$other', b
assert 'guid' not in a, a
print('LAYOUT-OK')"
  [[ "$output" == *"LAYOUT-OK"* ]]
  run "$CH_SCRIPT" list
  [[ "$output" == *"layout: iTerm2 window 1"* ]]
}

@test "L2: layouts are only captured for --all, and never with --no-layout" {
  local cwd="$TESTTMP/projLay2"; mkdir -p "$cwd"
  start_real_proc "$cwd"; local pid=$REAL_PROC_PID
  add_registry "$CLAUDE_CONFIG_DIR" "$pid" "$UUID1" "$cwd"
  layout_fixture
  cd "$cwd"
  run "$CH_SCRIPT" hibernate --here
  [ "$status" -eq 0 ]
  run python3 -c "import json; assert 'layouts' not in json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json')); print('NOLAYOUT-OK')"
  [[ "$output" == *"NOLAYOUT-OK"* ]]
  run "$CH_SCRIPT" hibernate --all --no-layout
  run python3 -c "import json; assert 'layouts' not in json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json')); print('NOLAYOUT-OK')"
  [[ "$output" == *"NOLAYOUT-OK"* ]]
}

# snapshot_with_layout <file> <sid1> <cwd1> <sid2> <cwd2> <sid3> <cwd3> <shellcwd>
#   layout: V[ s1 , H[ shell(make watch) , s2 ] ]; s3 has no pane.
snapshot_with_layout() {
  mkdir -p "$(dirname "$1")"
  python3 - "$@" <<'PY'
import json, sys
f, s1, c1, s2, c2, s3, c3, sh = sys.argv[1:9]
sess = [{"session_id": s, "cwd": c, "flags": [], "kind": "interactive", "source": "registry"}
        for s, c in ((s1, c1), (s2, c2), (s3, c3))]
root = {"split": "vertical", "children": [
    {"cols": 100, "rows": 50, "session_id": s1, "cwd": c1, "tty": "ttys1"},
    {"split": "horizontal", "children": [
        {"cols": 90, "rows": 25, "cwd": sh, "command": "make watch", "tty": "ttys2"},
        {"cols": 90, "rows": 24, "session_id": s2, "cwd": c2, "tty": "ttys3"}]}]}
doc = {"schema": 3, "snapshot_at": "2026-12-04T00:00:00-05:00", "boot_id": "boot-test-1",
       "scope": "all", "trigger": "auto", "count": 3, "sessions": sess,
       "layouts": {"iterm2": {"windows": [{"frame": [0, 0, 1000, 800], "fullscreen": False,
                                           "tabs": [{"root": root}]}]}}}
json.dump(doc, open(f, "w"))
PY
}

@test "L3: wake rebuilds the captured tree (AppleScript fallback): sessions in their panes, commands typed not run, extras in a grid" {
  if [ "$(uname -s)" != "Darwin" ] || [ ! -d "/Applications/iTerm.app" ]; then
    skip "iTerm2 not installed"
  fi
  local c1="$TESTTMP/w1" c2="$TESTTMP/w2" c3="$TESTTMP/w3" sh="$TESTTMP/sh"; mkdir -p "$c1" "$c2" "$c3" "$sh"
  snapshot_with_layout "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" "$UUID1" "$c1" "$UUID2" "$c2" "$UUID3" "$c3" "$sh"
  export CLAUDE_HIBERNATE_OSA_CMD=cat
  run "$CH_SCRIPT" wake --fork --launcher iterm2
  [ "$status" -eq 0 ]
  [[ "$output" == *"Restoring the captured iTerm2 layout"* ]]
  [[ "$output" == *"tell s1 to set s2 to (split vertically with default profile)"* ]]
  [[ "$output" == *"tell s2 to set s3 to (split horizontally with default profile)"* ]]
  [[ "$output" == *"tell s1 to write text \"cd $c1 && claude --resume $UUID1 --fork-session\""* ]]
  [[ "$output" == *"tell s2 to write text \"cd $sh\""* ]]
  [[ "$output" == *"tell s2 to write text \"make watch\" newline no"* ]]
  [[ "$output" == *"tell s3 to write text \"cd $c2 && claude --resume $UUID2 --fork-session\""* ]]
  [[ "$output" == *"1 session(s) had no pane in the captured layout"* ]]
  [[ "$output" == *"claude --resume $UUID3"* ]]
  [ -f "$CLAUDE_HIBERNATE_STATE_DIR/woken.json" ]
}

@test "L4: wake --dry-run reports the layout; --no-layout falls back to the grid" {
  if [ "$(uname -s)" != "Darwin" ] || [ ! -d "/Applications/iTerm.app" ]; then
    skip "iTerm2 not installed"
  fi
  local c1="$TESTTMP/d1" c2="$TESTTMP/d2" c3="$TESTTMP/d3" sh="$TESTTMP/dsh"; mkdir -p "$c1" "$c2" "$c3" "$sh"
  snapshot_with_layout "$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json" "$UUID1" "$c1" "$UUID2" "$c2" "$UUID3" "$c3" "$sh"
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"# layout: iTerm2 window 1 tab 1: nested splits, 3 pane(s) (2 claude, 1 other)"* ]]
  export CLAUDE_HIBERNATE_OSA_CMD=cat
  run "$CH_SCRIPT" wake --fork --launcher iterm2 --no-layout
  [[ "$output" == *"2-column pane grid"* ]]
  [[ "$output" != *"make watch"* ]]
}

# --- v1.1: reboot safety -------------------------------------------------------------

@test "B1: a snapshot from an earlier boot is preserved as prev-boot.json and preferred by wake until woken" {
  local old="$TESTTMP/oldproj" new="$TESTTMP/newproj"; mkdir -p "$old" "$new"
  mkdir -p "$CLAUDE_HIBERNATE_STATE_DIR"
  python3 -c "
import json
json.dump({'schema': 3, 'snapshot_at': '2026-12-01T00:00:00-05:00', 'boot_id': 'boot-OLD', 'scope': 'all',
           'trigger': 'auto', 'count': 1, 'sessions': [{'session_id': '$UUID1', 'cwd': '$old', 'flags': []}]},
          open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json', 'w'))"
  # After the "reboot" (boot-test-1), an auto-snapshot sees only a new session.
  start_real_proc "$new"; local pid=$REAL_PROC_PID
  add_registry "$CLAUDE_CONFIG_DIR" "$pid" "$UUID2" "$new"
  CLAUDE_HIBERNATE_TRIGGER=auto run "$CH_SCRIPT" hibernate --all --quiet
  [ "$status" -eq 0 ]
  [ -f "$CLAUDE_HIBERNATE_STATE_DIR/prev-boot.json" ]
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"snapshot from before the last reboot"* ]]
  [[ "$output" == *"claude --resume $UUID1"* ]]
  [[ "$output" != *"$UUID2"* ]]
  # It is much older than the newest snapshot, so wake says so loudly.
  [[ "$output" == *"WARNING: waking an OLDER snapshot"* ]]
  [[ "$output" == *"using : prev-boot.json"*"1 session, 1 to wake"* ]]
  [[ "$output" == *"newest: snapshot.json"*"1 session, 0 to wake"* ]]
  [[ "$output" == *"claude-hibernate wake --from current"* ]]
  run "$CH_SCRIPT" wake --dry-run --from current
  [[ "$output" == *"claude --resume $UUID2"* ]]
  # Waking the prev-boot snapshot marks it; afterwards wake uses the current one.
  CLAUDE_HIBERNATE_LAUNCHER=print run "$CH_SCRIPT" wake
  [[ "$output" == *"claude --resume $UUID1"* ]]
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" != *"before the last reboot"* ]]
  [[ "$output" == *"claude --resume $UUID2"* ]]
  # A second write in the same boot does not touch prev-boot.json.
  "$CH_SCRIPT" hibernate --all --quiet
  run python3 -c "import json; print(json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/prev-boot.json'))['boot_id'])"
  [ "$output" = "boot-OLD" ]
}

@test "I1: same boot, kern.boottime 1 s apart (v1.1 ids): wake uses the newest snapshot, not prev-boot.json" {
  # v1.1 used kern.boottime seconds as the boot id. macOS shifts that value
  # when it corrects the clock, so one boot's snapshots carried two ids, and
  # an old same-boot snapshot was saved as prev-boot.json. After a crash with
  # no reboot, wake then resumed it instead of the newest snapshot.
  unset CLAUDE_HIBERNATE_BOOT_ID
  export FAKE_SYSCTL_BOOTSESSIONUUID="$BOOTA" FAKE_SYSCTL_BOOTTIME=1800000001
  local st="$CLAUDE_HIBERNATE_STATE_DIR" old="$TESTTMP/old" a="$TESTTMP/a" b="$TESTTMP/b"
  mkdir -p "$old" "$a" "$b"
  write_snap3 "$st/prev-boot.json" "$(iso_ago 432000)" 1800000000 "" "$UUID1=$old=111"
  write_snap3 "$st/history/snapshot_20000101T000000Z.json" "$(iso_ago 900)" 1800000001 "" "$UUID2=$a=222"
  write_snap3 "$st/snapshot.json" "$(iso_ago 180)" 1800000001 "" "$UUID2=$a=222" "$UUID3=$b=333"
  printf '{"snapshot_at": "%s", "boot_id": "1800000001"}\n' "$(iso_ago 864000)" > "$st/woken.json"
  # Every session died; nothing was snapshotted since.
  run "$CH_SCRIPT" wake --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude --resume $UUID2"* ]]
  [[ "$output" == *"claude --resume $UUID3"* ]]
  [[ "$output" != *"$UUID1"* ]]
  [[ "$output" != *"WARNING"* ]]
  [[ "$output" == *"# Using snapshot.json"*"the newest snapshot; 2 of its 2 sessions are not running"* ]]
  run "$CH_SCRIPT" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"Using snapshot.json"* ]]
  [[ "$output" == *"prev-boot"*"(same boot)"* ]]
  [[ "$output" == *"history"*"snapshot_20000101T000000Z.json"* ]]
  # The next snapshot (boottime jittered again) is the same boot too:
  # prev-boot.json is left alone, and the stable id is now recorded.
  export FAKE_SYSCTL_BOOTTIME=1800000002
  start_real_proc "$a"
  add_registry "$CLAUDE_CONFIG_DIR" "$REAL_PROC_PID" "$UUID2" "$a"
  "$CH_SCRIPT" hibernate --all --quiet
  [ "$(snap_field "$st/prev-boot.json" 'd["boot_id"]')" = "1800000000" ]
  [ "$(snap_field "$st/snapshot.json" 'd["boot_id"], d["boot_time"]')" = "('$BOOTA', 1800000002)" ]
  [ ! -f "$st/pre-drop.json" ]
}

@test "B2: genuine reboot across the upgrade: a v1.1 (seconds-only) snapshot from an earlier boot is preserved and preferred" {
  unset CLAUDE_HIBERNATE_BOOT_ID
  export FAKE_SYSCTL_BOOTSESSIONUUID="$BOOTB" FAKE_SYSCTL_BOOTTIME=1800000001
  local st="$CLAUDE_HIBERNATE_STATE_DIR" old="$TESTTMP/old" new="$TESTTMP/new"
  mkdir -p "$old" "$new"
  write_snap3 "$st/snapshot.json" "$(iso_ago 7200)" 1799000000 "" "$UUID1=$old=4242"
  # After the reboot one new session runs, and the auto-snapshot catches it.
  start_real_proc "$new"
  add_registry "$CLAUDE_CONFIG_DIR" "$REAL_PROC_PID" "$UUID2" "$new"
  CLAUDE_HIBERNATE_TRIGGER=auto "$CH_SCRIPT" hibernate --all --quiet
  [ "$(snap_field "$st/prev-boot.json" 'd["boot_id"]')" = "1799000000" ]
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"claude --resume $UUID1"* ]]
  [[ "$output" != *"$UUID2"* ]]
  [[ "$output" == *"# Using prev-boot.json"*"snapshot from before the last reboot"* ]]
  [[ "$output" == *"WARNING: waking an OLDER snapshot, 2h 0m older than the newest one."* ]]
  run "$CH_SCRIPT" list
  [[ "$output" == *"* prev-boot"*"(earlier boot)"* ]]
}

@test "B3: when both snapshots have a stable boot id, the id decides, whatever kern.boottime says" {
  unset CLAUDE_HIBERNATE_BOOT_ID
  export FAKE_SYSCTL_BOOTSESSIONUUID="$BOOTB" FAKE_SYSCTL_BOOTTIME=1800000001
  local st="$CLAUDE_HIBERNATE_STATE_DIR" a="$TESTTMP/a" new="$TESTTMP/new"
  mkdir -p "$a" "$new"
  start_real_proc "$new"
  add_registry "$CLAUDE_CONFIG_DIR" "$REAL_PROC_PID" "$UUID2" "$new"
  # Same boottime seconds, different boot id: a reboot.
  write_snap3 "$st/snapshot.json" "$(iso_ago 600)" "$BOOTA" 1800000001 "$UUID1=$a"
  "$CH_SCRIPT" hibernate --all --quiet
  [ "$(snap_field "$st/prev-boot.json" 'd["boot_id"]')" = "$BOOTA" ]
  # Same boot id, boottime an hour off (a big clock step): the same boot.
  rm "$st/prev-boot.json"
  write_snap3 "$st/snapshot.json" "$(iso_ago 600)" "$BOOTB" 1799996401 "$UUID1=$a"
  "$CH_SCRIPT" hibernate --all --quiet
  [ ! -f "$st/prev-boot.json" ]
}

@test "B4: v1.1 seconds-only boot ids match the current boot within 120 s; further apart is a reboot" {
  unset CLAUDE_HIBERNATE_BOOT_ID
  export FAKE_SYSCTL_BOOTSESSIONUUID="$BOOTB" FAKE_SYSCTL_BOOTTIME=1800000001
  local st="$CLAUDE_HIBERNATE_STATE_DIR" a="$TESTTMP/a" secs
  mkdir -p "$a"
  start_real_proc "$a"
  add_registry "$CLAUDE_CONFIG_DIR" "$REAL_PROC_PID" "$UUID1" "$a"
  for secs in 1800000121 1799999881; do
    write_snap3 "$st/snapshot.json" "$(iso_ago 600)" "$secs" "" "$UUID1=$a"
    "$CH_SCRIPT" hibernate --all --quiet
    [ ! -f "$st/prev-boot.json" ]
  done
  write_snap3 "$st/snapshot.json" "$(iso_ago 600)" 1799999880 "" "$UUID1=$a"
  "$CH_SCRIPT" hibernate --all --quiet
  [ "$(snap_field "$st/prev-boot.json" 'd["boot_id"]')" = "1799999880" ]
}

@test "C2: after a crash without a reboot, wake never picks an older unwoken prev-boot.json; a note names it" {
  # A genuine earlier reboot was never woken (sessions were reopened by
  # hand). Days later everything crashes, with no reboot. v1.1 would still
  # prefer the stale prev-boot.json.
  local st="$CLAUDE_HIBERNATE_STATE_DIR" old="$TESTTMP/old" a="$TESTTMP/a"
  mkdir -p "$old" "$a"
  write_snap3 "$st/prev-boot.json" "$(iso_ago 259200)" boot-OLD "" "$UUID1=$old"
  write_snap3 "$st/snapshot.json" "$(iso_ago 120)" boot-test-1 "" "$UUID2=$a=4242"
  run "$CH_SCRIPT" wake --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude --resume $UUID2"* ]]
  [[ "$output" != *"claude --resume $UUID1"* ]]
  [[ "$output" == *"Note: prev-boot.json"*"has not been woken"*"--from prev-boot"* ]]
  run "$CH_SCRIPT" wake --dry-run --from prev-boot
  [[ "$output" == *"claude --resume $UUID1"* ]]
}

@test "D1: a same-boot snapshot that lost most sessions saves pre-drop.json; wake prefers it while the rest run" {
  local st="$CLAUDE_HIBERNATE_STATE_DIR" a="$TESTTMP/a" b="$TESTTMP/b" c="$TESTTMP/c" n="$TESTTMP/n"
  mkdir -p "$a" "$b" "$c" "$n"
  write_snap3 "$st/snapshot.json" "$(iso_ago 300)" boot-test-1 "" "$UUID1=$a=101" "$UUID2=$b=102" "$UUID3=$c=103"
  # A memory event kills all three; a new session starts; the auto-snapshot runs.
  start_real_proc "$n"
  add_registry "$CLAUDE_CONFIG_DIR" "$REAL_PROC_PID" "$UUID4" "$n"
  run env CLAUDE_HIBERNATE_TRIGGER=auto "$CH_SCRIPT" hibernate --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"3 of the previous snapshot's 3 sessions are gone; saved it as $st/pre-drop.json"* ]]
  [ "$(snap_field "$st/pre-drop.json" 'd["count"]')" = "3" ]
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"claude --resume $UUID1"* ]]
  [[ "$output" == *"claude --resume $UUID3"* ]]
  [[ "$output" != *"$UUID4"* ]]
  [[ "$output" == *"Note: waking pre-drop.json, 5m older than the newest snapshot, snapshot.json"*"--from current"* ]]
  run "$CH_SCRIPT" list
  [[ "$output" == *"Using pre-drop.json"*"the last snapshot before 3 of its 3 sessions disappeared"* ]]
  run "$CH_SCRIPT" wake --dry-run --from current
  [[ "$output" == *"claude --resume $UUID4"* ]]
  # Waking it uses it up: afterwards wake goes back to the newest snapshot.
  CLAUDE_HIBERNATE_LAUNCHER=print run "$CH_SCRIPT" wake
  [[ "$output" == *"claude --resume $UUID1"* ]]
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"# Using snapshot.json"* ]]
  [[ "$output" == *"claude --resume $UUID4"* ]]
  [[ "$output" != *"$UUID1"* ]]
}

@test "D2: sessions dying in waves keep the pre-drop.json from before the first wave; a manual narrower hibernate is no drop" {
  local st="$CLAUDE_HIBERNATE_STATE_DIR" i p1 p2 p3 p4 base
  base=$(cd "$TESTTMP" && pwd)   # as $PWD spells it (a TMPDIR ending in / gives //)
  for i in 1 2 3 4; do mkdir -p "$base/w$i"; done
  mkdir -p "$base/n"
  start_real_proc "$base/w1"; p1=$REAL_PROC_PID; add_registry "$CLAUDE_CONFIG_DIR" "$p1" "$UUID1" "$base/w1"
  start_real_proc "$base/w2"; p2=$REAL_PROC_PID; add_registry "$CLAUDE_CONFIG_DIR" "$p2" "$UUID2" "$base/w2"
  start_real_proc "$base/w3"; p3=$REAL_PROC_PID; add_registry "$CLAUDE_CONFIG_DIR" "$p3" "$UUID3" "$base/w3"
  start_real_proc "$base/w4"; p4=$REAL_PROC_PID; add_registry "$CLAUDE_CONFIG_DIR" "$p4" "$UUID4" "$base/w4"
  "$CH_SCRIPT" hibernate --all --quiet
  # A narrower manual capture (different scope) is not a drop.
  (cd "$base/w1" && "$CH_SCRIPT" hibernate --here --quiet)
  [ "$(snap_field "$st/snapshot.json" 'd["scope"], d["count"]')" = "('here', 1)" ]
  [ ! -f "$st/pre-drop.json" ]
  "$CH_SCRIPT" hibernate --all --quiet
  # Wave 1: two sessions die (Claude Code drops their registry records).
  rm "$CLAUDE_CONFIG_DIR/sessions/$p3.json" "$CLAUDE_CONFIG_DIR/sessions/$p4.json"
  "$CH_SCRIPT" hibernate --all --quiet
  [ "$(snap_field "$st/pre-drop.json" 'd["count"]')" = "4" ]
  # Wave 2: the other two die and a new session starts.
  rm "$CLAUDE_CONFIG_DIR/sessions/$p1.json" "$CLAUDE_CONFIG_DIR/sessions/$p2.json"
  start_real_proc "$base/n"
  add_registry "$CLAUDE_CONFIG_DIR" "$REAL_PROC_PID" "$UUID5" "$base/n"
  "$CH_SCRIPT" hibernate --all --quiet
  [ "$(snap_field "$st/pre-drop.json" 'd["count"]')" = "4" ]
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"claude --resume $UUID1"* ]]
  [[ "$output" == *"claude --resume $UUID4"* ]]
  [[ "$output" != *"$UUID5"* ]]
}

@test "L5: a failed layout capture keeps the previous layout (same boot), marked stale" {
  local cwd="$TESTTMP/projCarry"; mkdir -p "$cwd"
  start_real_proc "$cwd"; local pid=$REAL_PROC_PID
  add_registry "$CLAUDE_CONFIG_DIR" "$pid" "$UUID1" "$cwd"
  printf '%s\tttys101\n' "$pid" > "$FAKE_TTY_TABLE"
  layout_fixture
  "$CH_SCRIPT" hibernate --all --quiet
  : > "$TESTTMP/rawlayout.json"            # next capture "fails"
  "$CH_SCRIPT" hibernate --all --quiet
  run python3 -c "
import json
lay = json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json'))['layouts']['iterm2']
assert lay['stale'] is True and lay['windows'][0]['tabs'][0]['root']['children'][0]['session_id'] == '$UUID1', lay
print('CARRY-OK')"
  [[ "$output" == *"CARRY-OK"* ]]
  # ...but never across a reboot.
  CLAUDE_HIBERNATE_BOOT_ID=boot-test-2 "$CH_SCRIPT" hibernate --all --quiet
  run python3 -c "import json; assert 'layouts' not in json.load(open('$CLAUDE_HIBERNATE_STATE_DIR/snapshot.json')); print('NOCARRY-OK')"
  [[ "$output" == *"NOCARRY-OK"* ]]
}

# --- v1.1: claude-as profiles ------------------------------------------------------

@test "C1: sessions from a claude-as profile wake through claude-as; non-claude-as dirs use CLAUDE_CONFIG_DIR" {
  export HOME="$TESTTMP/home"
  export CLAUDE_CONFIG_DIR="$HOME/.claude"
  mkdir -p "$CLAUDE_CONFIG_DIR/projects" "$HOME/.claude-work/sessions" "$HOME/.claude-plain/sessions"
  echo "profile=work" > "$HOME/.claude-work/.claude-as"
  local cwd="$TESTTMP/projAs"; mkdir -p "$cwd"
  start_real_proc "$cwd"; local p1=$REAL_PROC_PID
  start_real_proc "$cwd"; local p2=$REAL_PROC_PID
  start_real_proc "$cwd"; local p3=$REAL_PROC_PID
  add_registry "$HOME/.claude-work" "$p1" "$UUID1" "$cwd" bg
  add_registry "$HOME/.claude-work" "$p2" "$UUID2" "$cwd" interactive
  add_registry "$HOME/.claude-plain" "$p3" "$UUID3" "$cwd" interactive
  run "$CH_SCRIPT" hibernate --all
  [ "$status" -eq 0 ]
  [[ "$output" == *"Hibernated 3 session(s) (1 background)"* ]]
  run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"cd $cwd && claude-as work --bg --resume $UUID1"* ]]
  [[ "$output" == *"cd $cwd && claude-as work --resume $UUID2"* ]]
  [[ "$output" == *"cd $cwd && CLAUDE_CONFIG_DIR=$HOME/.claude-plain claude --resume $UUID3"* ]]
  CLAUDE_HIBERNATE_NO_CLAUDE_AS=1 run "$CH_SCRIPT" wake --dry-run
  [[ "$output" == *"CLAUDE_CONFIG_DIR=$HOME/.claude-work claude --bg --resume $UUID1"* ]]
  # --profile moves every session onto one account
  run "$CH_SCRIPT" wake --dry-run --profile other
  [[ "$output" == *"claude-as other --bg --resume $UUID1"* ]]
  [[ "$output" == *"claude-as other --resume $UUID2"* ]]
  [[ "$output" == *"claude-as other --resume $UUID3"* ]]
}
