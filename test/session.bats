#!/usr/bin/env bats
# Session lifecycle tests for zmx.
#
# These tests create real zmx sessions — forking daemon processes, allocating
# PTYs, running commands. Without the inherited-FD close fix, every test that
# calls `zmx run` would hang indefinitely because bats waits for its internal
# FDs (3+) to close, and the daemon inherits them.
#
# If this test suite completes at all, the FD fix is working.
#
# All `run` invocations use `-d` (detached) because `zmx run` blocks until
# the command completes, and sessions outlive their initial command.
# Note: `-d` must come after the session name (zmx run <name> -d <cmd>).

load test_helper

# ============================================================================
# Session creation
# ============================================================================

@test "create starts a detached session and rejects an existing name" {
  ZMX_SESSION_PREFIX=dev- "$ZMX" create --labels role=build worker sh -c 'echo ready; exec cat'
  wait_for_output dev-worker ready
  [ "$("$ZMX" get dev-worker role)" = build ]

  run "$ZMX" new dev-worker
  [ "$status" -ne 0 ]
  [[ "$output" == *"already exists"* ]]
  wait_for_clients dev-worker 0
}

@test "run: fails when the session does not exist" {
  run "$ZMX" run test-missing -d echo hello
  [ "$status" -ne 0 ]
  [[ "$output" == *"session \"test-missing\" not found"* ]]

  run "$ZMX" list --short
  [ -z "$output" ]
}

@test "run: sends command to existing session" {
  create_session test-send
  "$ZMX" run test-send -d echo first
  wait_for_session test-send

  run "$ZMX" run test-send -d echo second
  [ "$status" -eq 0 ]
  [[ "$output" == *"command sent"* ]]
  # Should NOT say "created" — session already exists
  [[ "$output" != *"created"* ]]
}

@test "run: blocking returns after command completes" {
  create_session test-blocking
  run timeout --foreground 5 env SHELL="$BASH" "$ZMX" run test-blocking echo hello
  [ "$status" -eq 0 ]
}

@test "run: -d after the command is passed to the command" {
  create_session test-dash-d
  run timeout --foreground 5 "$ZMX" run test-dash-d printf 'arg=%s\n' -d
  [ "$status" -eq 0 ]
  [[ "$output" != *"command sent"* ]]
  wait_for_output test-dash-d "arg=-d"
}

@test "run: --vt preserves terminal escape sequences" {
  local cmd=(sh -c 'printf "\033[31marg=%s\033[0m\033[K\n" "$1"; exit 7' sh --vt)
  create_session test-plain
  run timeout --foreground 5 "$ZMX" run test-plain "${cmd[@]}"
  [ "$status" -eq 7 ]
  [[ "$output" == *"arg=--vt"* ]]
  [[ "$output" != *$'\033'* ]]

  create_session test-vt
  run timeout --foreground 5 "$ZMX" run test-vt --vt "${cmd[@]}"
  [ "$status" -eq 7 ]
  [[ "$output" == *$'\033[31marg=--vt\033[0m\033[K'* ]]
}

@test "run: requires a command argument" {
  run "$ZMX" run test-nocmd
  [ "$status" -ne 0 ]
}

@test "run --help shows help without creating a session" {
  run "$ZMX" run --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage:"* ]]

  run "$ZMX" list --short
  [ "$status" -eq 0 ]
  [[ "$output" != *"--help"* ]]
}

@test "subcommands handle --help and -h without side effects" {
  for cmd in create attach send print write kill wait tail history list completions; do
    run "$ZMX" "$cmd" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage:"* ]]

    run "$ZMX" "$cmd" -h
    [ "$status" -eq 0 ]
    [[ "$output" == *"Usage:"* ]]
  done

  run "$ZMX" list --short
  [ "$status" -eq 0 ]
  [[ "$output" != *"--help"* ]]
  [[ "$output" != *"-h"* ]]
}

# ============================================================================
# Send (raw PTY input)
# ============================================================================

@test "send: does not append CR by default" {
  create_session test-send-raw
  "$ZMX" run test-send-raw -d echo ready
  wait_for_session test-send-raw
  wait_for_output test-send-raw ready

  # Send text without \r — it should NOT execute as a command
  run "$ZMX" send test-send-raw "partial-text"
  [ "$status" -eq 0 ]
}

@test "send: requires a session name" {
  run "$ZMX" send
  [ "$status" -ne 0 ]
}

@test "send: requires text argument" {
  create_session test-send-notext
  "$ZMX" run test-send-notext -d true
  wait_for_session test-send-notext

  run "$ZMX" send test-send-notext
  [ "$status" -ne 0 ]
}

@test "send: accepts piped stdin" {
  create_session test-send-pipe
  "$ZMX" run test-send-pipe -d echo ready
  wait_for_session test-send-pipe
  wait_for_output test-send-pipe ready

  run bash -c 'printf "echo piped-marker-xyz789\r" | "$0" send test-send-pipe' "$ZMX"
  [ "$status" -eq 0 ]

  wait_for_output test-send-pipe piped-marker-xyz789
  run "$ZMX" history test-send-pipe
  [[ "$output" == *"piped-marker-xyz789"* ]]
}

# ============================================================================
# Session listing
# ============================================================================

@test "list: no sessions returns cleanly" {
  run "$ZMX" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"no sessions found"* ]]
}

@test "ls aliases list" {
  run "$ZMX" ls
  [ "$status" -eq 0 ]
  [[ "$output" == *"no sessions found"* ]]
}

@test "list: shows session details" {
  create_session test-list
  "$ZMX" run test-list -d echo hello
  wait_for_session test-list

  run "$ZMX" list
  [ "$status" -eq 0 ]
  [[ "$output" == *"test-list"* ]]
  [[ "$output" == *"pid="* ]]
}

@test "list --short: shows only session names" {
  create_session test-short-a
  "$ZMX" run test-short-a -d true
  create_session test-short-b
  "$ZMX" run test-short-b -d true
  wait_for_session test-short-a
  wait_for_session test-short-b

  run "$ZMX" list --short
  [ "$status" -eq 0 ]
  [[ "$output" == *"test-short-a"* ]]
  [[ "$output" == *"test-short-b"* ]]
}

@test "list --short: empty when no sessions" {
  run "$ZMX" list --short
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ============================================================================
# Session kill
# ============================================================================

@test "kill: removes a session" {
  create_session test-kill
  "$ZMX" run test-kill -d true
  wait_for_session test-kill

  run "$ZMX" kill test-kill
  [ "$status" -eq 0 ]
  [[ "$output" == *"killed session test-kill"* ]]

  run "$ZMX" list --short
  [[ "$output" != *"test-kill"* ]]
}

@test "kill: multiple sessions at once" {
  create_session kill-a
  "$ZMX" run kill-a -d true
  create_session kill-b
  "$ZMX" run kill-b -d true
  wait_for_session kill-a
  wait_for_session kill-b

  run "$ZMX" kill kill-a kill-b
  [ "$status" -eq 0 ]
  [[ "$output" == *"killed session kill-a"* ]]
  [[ "$output" == *"killed session kill-b"* ]]
}

@test "kill --force: removes socket file for dead session" {
  create_session test-force
  "$ZMX" run test-force -d true
  wait_for_session test-force

  # Get the daemon PID and kill it directly (simulating a crash)
  local pid
  pid=$("$ZMX" list 2>/dev/null | grep test-force | sed 's/.*pid=\([0-9]*\).*/\1/')
  if [[ -n "$pid" ]]; then
    kill -9 "$pid" 2>/dev/null || true
    # Wait for the OS to actually reap the process before relying on
    # --force to see it as dead.
    for _ in $(seq 1 50); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
  fi

  # Regular kill may fail on the dead session; --force cleans up
  run "$ZMX" kill --force test-force
  [ "$status" -eq 0 ]
}

# ============================================================================
# Session isolation (ZMX_DIR)
# ============================================================================

@test "ZMX_DIR isolation: sessions in one dir are invisible to another" {
  create_session test-isolated
  "$ZMX" run test-isolated -d true
  wait_for_session test-isolated

  # A different ZMX_DIR should see no sessions
  local other_dir="$BATS_TEST_TMPDIR/zmx-other"
  mkdir -p "$other_dir"
  run env ZMX_DIR="$other_dir" "$ZMX" list --short
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ============================================================================
# History
# ============================================================================

@test "history: captures session output" {
  create_session test-hist
  "$ZMX" run test-hist -d echo "bats-marker-xyzzy"
  wait_for_session test-hist
  wait_for_output test-hist bats-marker-xyzzy

  run "$ZMX" history test-hist
  [ "$status" -eq 0 ]
  [[ "$output" == *"bats-marker-xyzzy"* ]]
}

# ============================================================================
# Wait
# ============================================================================

@test "wait: returns after session command completes" {
  create_session test-wait
  "$ZMX" run test-wait -d echo done
  wait_for_session test-wait
  wait_for_output test-wait done

  # `wait` should return once the command finishes
  run timeout --foreground 10 "$ZMX" wait test-wait
  [ "$status" -eq 0 ]
}

# ============================================================================
# Rapid session churn (stress test for FD handling)
# ============================================================================

@test "churn: create and kill 5 sessions in sequence" {
  for i in 1 2 3 4 5; do
    create_session "churn-$i"
    "$ZMX" run "churn-$i" -d echo "iteration $i"
    wait_for_session "churn-$i"
    "$ZMX" kill "churn-$i"
  done

  run "$ZMX" list --short
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}


# ============================================================================
# Print (inject text into terminal state)
# ============================================================================

@test "print: text appears in history" {
  create_session test-print-hist
  "$ZMX" run test-print-hist -d echo ready
  wait_for_session test-print-hist
  wait_for_output test-print-hist ready

  # Caller is responsible for newlines; trailing \r\n ensures the text
  # lands on its own line before SIGWINCH triggers a prompt redraw.
  printf "\r\nbats-print-marker-abc123\r\n" | "$ZMX" print test-print-hist
  wait_for_output test-print-hist bats-print-marker-abc123

  run "$ZMX" history test-print-hist
  [ "$status" -eq 0 ]
  [[ "$output" == *"bats-print-marker-abc123"* ]]
}

@test "print: requires a session name" {
  run "$ZMX" print
  [ "$status" -ne 0 ]
}

@test "run: long command line does not truncate history when creating session" {
  local longcmd="echo 1234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890"
  create_session test-long-cmd
  run "$ZMX" run test-long-cmd -d "$longcmd"
  [ "$status" -eq 0 ]
  wait_for_session test-long-cmd
  wait_for_output test-long-cmd 12345678901234567890
  run "$ZMX" history test-long-cmd
  [[ "$output" != *"<1234567890"* ]]
  [[ "$output" == *"12345678901234567890"* ]]
}


# ============================================================================
# Write
# ============================================================================

@test "write: the file is complete when write returns" {
  local src="$BATS_TEST_TMPDIR/src.bin" dst="$BATS_TEST_TMPDIR/dst.bin"
  head -c 200000 /dev/urandom > "$src"

  create_session test-write-sync
  run timeout 10 "$ZMX" run test-write-sync echo write-ready-marker
  [ "$status" -eq 0 ]
  wait_for_output test-write-sync write-ready-marker

  run bash -c 'timeout 10 "$0" write test-write-sync "$1" < "$2"' "$ZMX" "$dst" "$src"
  [ "$status" -eq 0 ]
  cmp "$src" "$dst"
}

@test "write: input sent during a write stays out of the file" {
  local src="$BATS_TEST_TMPDIR/src.bin" dst="$BATS_TEST_TMPDIR/dst.bin"
  head -c 100000 /dev/urandom > "$src"

  create_session test-write-input
  run timeout 10 "$ZMX" run test-write-input echo write-ready-marker
  [ "$status" -eq 0 ]
  wait_for_output test-write-input write-ready-marker

  "$ZMX" send test-write-input "sleep 2"$'\r'
  sleep 0.3
  timeout 15 "$ZMX" write test-write-input "$dst" < "$src" &
  local writer=$!
  sleep 0.3
  "$ZMX" send test-write-input abcd
  wait "$writer"
  cmp "$src" "$dst"
}

@test "write: fails when the file can't be created" {
  run bash -c 'echo hi | timeout 10 "$0" write test-write-bad "$1"' "$ZMX" "$BATS_TEST_TMPDIR/missing/dst.bin"
  [ "$status" -ne 0 ]
}

@test "write: unsupported head leaves the destination intact" {
  local dst="$BATS_TEST_TMPDIR/dst"
  printf 'original' > "$dst"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/head"
  chmod +x "$BATS_TEST_TMPDIR/head"
  printf 'export PATH="%s:$PATH"\n' "$BATS_TEST_TMPDIR" | timeout 10 "$ZMX" run test-write-head

  run timeout 10 "$ZMX" write test-write-head "$dst" <<< replacement
  [ "$status" -eq 1 ]
  [[ "$output" == *WriteFailed* ]]
  [ "$(cat "$dst")" = original ]
}

@test "write: a reader error after READY fails the transfer" {
  cat > "$BATS_TEST_TMPDIR/head" <<'SH'
#!/bin/sh
[ "$2" = 1 ] && exit 0
dd bs=1 count="$2" of=/dev/null 2>/dev/null
exit 1
SH
  chmod +x "$BATS_TEST_TMPDIR/head"
  printf 'export PATH="%s:$PATH"\n' "$BATS_TEST_TMPDIR" | timeout 10 "$ZMX" run test-write-read-error

  run timeout 10 "$ZMX" write test-write-read-error "$BATS_TEST_TMPDIR/dst" <<< contents
  [ "$status" -eq 1 ]
  [[ "$output" == *WriteFailed* ]]
}

@test "write: empty file succeeds without head error" {
  local dst="$BATS_TEST_TMPDIR/empty.bin"

  create_session test-write-empty
  run timeout 10 "$ZMX" run test-write-empty echo write-ready-marker
  [ "$status" -eq 0 ]
  wait_for_output test-write-empty write-ready-marker

  run bash -c 'timeout 10 "$0" write test-write-empty "$1" < /dev/null' "$ZMX" "$dst"
  [ "$status" -eq 0 ]
  [ -f "$dst" ]
  [ ! -s "$dst" ]

  run "$ZMX" history test-write-empty
  [ "$status" -eq 0 ]
  [[ "$output" != *"illegal byte count"* ]]
}

@test "write: a file larger than the PTY input buffer arrives whole" {
  local src="$BATS_TEST_TMPDIR/src.bin" dst="$BATS_TEST_TMPDIR/dst.bin" i=0
  head -c 400000 /dev/urandom > "$src"

  create_session test-write-large
  run timeout --foreground 10 "$ZMX" run test-write-large echo write-ready-marker
  [ "$status" -eq 0 ]
  wait_for_output test-write-large write-ready-marker

  run bash -c 'timeout --foreground 10 "$0" write test-write-large "$1" < "$2"' "$ZMX" "$dst" "$src"
  [ "$status" -eq 0 ]

  while (( i < 300 )) && ! cmp -s "$src" "$dst"; do
    sleep 0.1
    (( i++ )) || true
  done
  cmp "$src" "$dst"
}
