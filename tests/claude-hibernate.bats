#!/usr/bin/env bats
# Test suite for claude-hibernate. See docs/SPEC.md §9 for the test matrix.

load helpers

setup()    { setup_isolated_env; }
teardown() { teardown_isolated_env; }

UUID1="11111111-1111-1111-1111-111111111111"
UUID2="22222222-2222-2222-2222-222222222222"
UUID3="33333333-3333-3333-3333-333333333333"
UUID4="44444444-4444-4444-4444-444444444444"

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
  add_proc 3999911 "claude" "claude --model opus --output-format json --dangerously-skip-permissions -p hello" "$cwd"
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

@test "T14: hibernate writes schema-2 snapshot + history, prunes to HISTORY_KEEP" {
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
assert d['schema'] == 2, d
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
  [[ "$output" == *"with\\ space"* ]]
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
  # cwd double quotes: %q shell-escapes to \" then osa_escape doubles to \\\"
  [[ "$output" == *'\\\"q\\\"'* ]]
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
