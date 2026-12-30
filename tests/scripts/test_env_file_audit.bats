#!/usr/bin/env bats
# =============================================================================
# Contract for scripts/env-file-audit.sh, an advisory FileChanged hook.
#
# Claude Code passes the changed file in the top-level .file_path field of the
# JSON on stdin; it does not set CLAUDE_FILE_PATH. FileChanged cannot block,
# and stderr from a hook that exits 0 is not shown, so the warning travels in
# the systemMessage field of JSON on stdout. All files are made up, and HOME is
# a temporary directory.
# =============================================================================

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../scripts/env-file-audit.sh"
  mkdir -p "$BATS_TEST_TMPDIR/home/my project" "$BATS_TEST_TMPDIR/outside"
  HOME="$(realpath "$BATS_TEST_TMPDIR/home")"
  export HOME
  ENV_FILE="$HOME/my project/.env"
  printf 'COLOR=blue\n' > "$ENV_FILE"
  unset CLAUDE_FILE_PATH
}

payload() {
  jq -cn --arg path "$1" '
    {session_id: "s", transcript_path: "/tmp/t.jsonl", cwd: "/repo",
     hook_event_name: "FileChanged", file_path: $path, event: "change"}'
}

audit() {
  printf '%s' "$1" > "$BATS_TEST_TMPDIR/stdin.json"
  run --separate-stderr bash -c 'bash "$1" < "$2"' _ \
    "$SCRIPT" "$BATS_TEST_TMPDIR/stdin.json"
}

message() { jq -r '.systemMessage' <<< "$output"; }

@test "warns about a changed env file named on stdin" {
  audit "$(payload "$ENV_FILE")"
  [ "$status" -eq 0 ]
  [[ "$(message)" == *".env file modified: $ENV_FILE"* ]]
  [[ "$(message)" != *"secret-pattern"* ]]
  [[ "$stderr" == *"$ENV_FILE"* ]]
}

@test "flags secret-pattern strings without echoing their values" {
  printf 'API_%s=%s\n' KEY made-up-value > "$ENV_FILE"
  audit "$(payload "$ENV_FILE")"
  [ "$status" -eq 0 ]
  [[ "$(message)" == *"secret-pattern strings detected"* ]]
  [[ "$output$stderr" != *"made-up-value"* ]]
}

@test "skips a path outside HOME" {
  local outside="$BATS_TEST_TMPDIR/outside/notes.txt"
  printf 'COLOR=blue\n' > "$outside"
  audit "$(payload "$outside")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"refused path outside"* ]]
}

@test "skips a file that no longer exists" {
  audit "$(payload "$HOME/gone/.env")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"could not resolve"* ]]
}

@test "stays advisory on empty, malformed or pathless stdin" {
  local input
  for input in '' 'not json' '{}' '{"file_path":null}'; do
    audit "$input"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [[ "$stderr" == *"no file_path"* ]]
  done
}

@test "stays advisory and says so when jq is missing" {
  local bin="$BATS_TEST_TMPDIR/nojq" tool
  mkdir -p "$bin"
  for tool in bash cat realpath grep; do
    ln -s "$(command -v "$tool")" "$bin/$tool"
  done
  payload "$ENV_FILE" > "$BATS_TEST_TMPDIR/stdin.json"
  run --separate-stderr env PATH="$bin" "$bin/bash" -c \
    '"$1" "$2" < "$3"' _ "$bin/bash" "$SCRIPT" "$BATS_TEST_TMPDIR/stdin.json"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"jq"* ]]
}
