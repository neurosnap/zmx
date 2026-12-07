#!/usr/bin/env bats

load test_helper

@test "attach preserves final output before daemon close and session switch" {
  python3 "$BATS_TEST_DIRNAME/client_output.py" --zmx "$ZMX"
}
