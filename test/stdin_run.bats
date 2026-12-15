#!/usr/bin/env bats
# Tests for stdin piped to `zmx run` sessions.
#
# Sessions are created with bash (see create_session), so piping commands via
# stdin works without quoting issues regardless of the user's default shell.

load test_helper

# ============================================================================
# Stdin piped to run
# ============================================================================

@test "run: stdin pipe executes command" {
  create_session test-stdin-basic
  run bash -c 'printf "echo stdin-marker-abc123\n" | timeout --foreground 10 "$0" run test-stdin-basic' "$ZMX"
  [ "$status" -eq 0 ]

  wait_for_output test-stdin-basic stdin-marker-abc123
  run "$ZMX" history test-stdin-basic
  [[ "$output" == *"stdin-marker-abc123"* ]]
}

@test "run: stdin with special characters passes through unmangled" {
  create_session test-stdin-special
  run bash -c 'printf "echo '\''hello \$USER \$(whoami) \\\"double\\\" ; # comment'\''\n" | timeout --foreground 10 "$0" run test-stdin-special' "$ZMX"
  [ "$status" -eq 0 ]

  wait_for_output test-stdin-special '$USER'
  run "$ZMX" history test-stdin-special
  [[ "$output" == *'$USER'* ]]
  [[ "$output" == *'$(whoami)'* ]]
}

@test "run: multiline stdin script executes all lines" {
  local script
  script=$(printf 'echo line-one-aaa\necho line-two-bbb\necho line-three-ccc\n')
  create_session test-stdin-multi
  run bash -c 'printf "%s" "$1" | timeout --foreground 10 "$0" run test-stdin-multi' "$ZMX" "$script"
  [ "$status" -eq 0 ]

  wait_for_output test-stdin-multi line-three-ccc
  run "$ZMX" history test-stdin-multi
  [[ "$output" == *"line-one-aaa"* ]]
  [[ "$output" == *"line-two-bbb"* ]]
  [[ "$output" == *"line-three-ccc"* ]]
}

@test "run: stdin with heredoc in script" {
  # Heredoc delimiter as the last line of stdin should work now that
  # the task marker is sent on its own line.
  local script
  script=$(printf "cat <<'EOF'\nThis has \"double\" and 'single' quotes\nand \$variables that should not expand\nEOF\n")
  create_session test-stdin-heredoc
  run bash -c 'printf "%s" "$1" | timeout --foreground 10 "$0" run test-stdin-heredoc' "$ZMX" "$script"
  [ "$status" -eq 0 ]

  wait_for_output test-stdin-heredoc '$variables that should not expand'
  run "$ZMX" history test-stdin-heredoc
  [[ "$output" == *'$variables that should not expand'* ]]
}

@test "run: args-only still works" {
  create_session test-args-only
  run timeout --foreground 10 env SHELL="$BASH" "$ZMX" run test-args-only echo args-only-marker-999
  [ "$status" -eq 0 ]

  wait_for_output test-args-only args-only-marker-999
  run "$ZMX" history test-args-only
  [[ "$output" == *"args-only-marker-999"* ]]
}
