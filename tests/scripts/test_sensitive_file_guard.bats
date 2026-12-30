#!/usr/bin/env bats
# =============================================================================
# Encodes the blocking contract for scripts/sensitive-file-guard.sh.
#
# Claude Code passes the hook input as JSON on stdin, with the target path in
# .tool_input.file_path. It does not set CLAUDE_FILE_PATH; an earlier version
# of the guard (and of this suite) assumed it did, so the guard never blocked
# anything while every test passed. Every case here feeds stdin with
# CLAUDE_FILE_PATH unset. All paths are made up, and HOME is a temporary
# directory so the real audit log is never touched.
# =============================================================================

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../scripts/sensitive-file-guard.sh"
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  AUDIT_LOG="$HOME/.claude/logs/sensitive-file-guard.log"
  unset CLAUDE_FILE_PATH
}

# payload TOOL PATH [TEXT] -> PreToolUse JSON as Claude Code sends it.
payload() {
  jq -cn --arg tool "$1" --arg path "$2" --arg text "${3:-placeholder}" '
    {session_id: "s", transcript_path: "/tmp/t.jsonl", cwd: "/repo",
     hook_event_name: "PreToolUse", tool_name: $tool,
     tool_input: (
       if $tool == "Write" then {file_path: $path, content: $text}
       elif $tool == "Edit" then
         {file_path: $path, old_string: "a", new_string: $text}
       else {file_path: $path, edits: [{old_string: "a", new_string: $text}]}
       end)}'
}

# guard STDIN -> runs the hook with STDIN, keeping stdout and stderr apart.
guard() {
  printf '%s' "$1" > "$BATS_TEST_TMPDIR/stdin.json"
  run --separate-stderr bash -c 'bash "$1" < "$2"' _ \
    "$SCRIPT" "$BATS_TEST_TMPDIR/stdin.json"
}

assert_blocked() {
  local path
  for path in "$@"; do
    guard "$(payload Write "$path")"
    if [[ "$status" -ne 2 || "$stderr" != *"BLOCKED:"*"$path"* ]]; then
      echo "expected block: $path (status=$status stderr=$stderr)"
      return 1
    fi
  done
}

assert_allowed() {
  local path
  for path in "$@"; do
    guard "$(payload Write "$path")"
    if [[ "$status" -ne 0 || -n "$output" || -n "$stderr" ]]; then
      echo "expected allow: $path (status=$status stderr=$stderr)"
      return 1
    fi
  done
}

# --- blocked families --------------------------------------------------------

@test "blocks env files, including stack.env" {
  assert_blocked /repo/.env /repo/.env.local /repo/app/.env.production \
    /repo/.env.prod /repo/services/x/stack.env /repo/test.env \
    /repo/.envrc /repo/.env.gpg
}

@test "blocks settings.local.json" {
  assert_blocked /repo/.claude/settings.local.json
}

@test "blocks SSH private key names" {
  assert_blocked /home/u/.ssh/id_rsa /home/u/.ssh/id_rsa.bak \
    /home/u/.ssh/id_dsa /home/u/.ssh/id_dsa.old \
    /home/u/.ssh/id_ecdsa /home/u/.ssh/id_ecdsa.old \
    /home/u/.ssh/id_ed25519 /home/u/.ssh/id_ed25519.pub_old
}

@test "blocks private key names with template or shell suffixes" {
  assert_blocked /repo/id_rsa.example /repo/id_dsa.template \
    /repo/id_ed25519.sample /repo/id_rsa.sh
}

@test "blocks cloud and package registry credential paths" {
  assert_blocked /home/u/.aws/credentials /home/u/.aws/config \
    /home/u/.netrc /repo/.npmrc /home/u/.pypirc /home/u/.docker/config.json
}

@test "blocks gcloud credential files" {
  assert_blocked \
    /home/u/.config/gcloud/application_default_credentials.json \
    /home/u/.config/gcloud/credentials.db
}

@test "blocks private-key and password-database extensions" {
  assert_blocked /repo/tls/server.pem /repo/tls/server.key \
    /repo/cert.p12 /repo/cert.pfx /home/u/vault.kdbx
}

@test "blocks GPG keyring paths" {
  assert_blocked /home/u/.gnupg/gpg.conf /home/u/keys/secring.gpg \
    /home/u/keys/private-keys-v1.d/abc
}

@test "gives no exception inside GPG key stores" {
  assert_blocked /home/u/.gnupg/gpg.conf.example \
    /home/u/keys/private-keys-v1.d/a.py /home/u/.gnupg/.secrets.baseline
}

@test "blocks secrets baselines other than .secrets.baseline" {
  assert_blocked /repo/secrets.baseline /repo/other.secrets.baseline
}

# --- allowed families --------------------------------------------------------

@test "allows SSH public keys" {
  assert_allowed /home/u/.ssh/id_rsa.pub /home/u/.ssh/id_dsa.pub \
    /home/u/.ssh/id_ecdsa.pub /home/u/.ssh/id_ed25519.pub
}

@test "allows example, template and sample files" {
  assert_allowed /repo/.env.example /repo/.env.template /repo/.env.sample \
    /repo/.env.local.example /repo/services/x/stack.env.example \
    /repo/cross-scan.env.example /repo/.env.e2e-staging.example
}

@test "allows .secrets.baseline" {
  assert_allowed /repo/.secrets.baseline .secrets.baseline
}

@test "allows source code the patterns catch by accident" {
  assert_allowed /repo/src/app.environment.ts /repo/tests/valid_rsa.py \
    /repo/src/paid_rsa.go /repo/src/my.envelope.js \
    /repo/app.environment/main.py
}

@test "allows envoy YAML configuration" {
  assert_allowed /repo/proxy/my.envoy.yaml /repo/proxy/a.envoy.yml
}

@test "allows ordinary files" {
  assert_allowed /repo/src/app.py /repo/README.md /repo/config.json \
    /repo/environment.py /repo/docs/monkey.txt /repo/data/credentials.db \
    /home/u/.aws/credentials.md /repo/id_rsa_notes.md
}

# --- bypass attempts ---------------------------------------------------------

@test "judges an exception by the final path component only" {
  assert_blocked /repo/.env.example/../.env /repo/.secrets.baseline/../.env \
    /repo/app.environment.ts/.env /repo/x.py/.env \
    /repo/prod.pem.py/id_rsa /repo/valid_rsa.py/../id_rsa \
    /repo/.env.example/..
}

@test "anchors exceptions at the end of the name" {
  assert_blocked /repo/real.env.example.env /repo/.env.example.bak \
    /repo/.env.EXAMPLE /repo/.env.samples /repo/.env.secrets.baseline
  # Trailing space. Status only: bats trims it from $stderr.
  guard "$(payload Write "/repo/.env.example ")"
  [ "$status" -eq 2 ]
}

@test "gives env files no source or envoy exception" {
  assert_blocked /repo/.env.ts /repo/prod.env.py /repo/.env.sh \
    /repo/.envrc.sh /repo/prod.env.envoy.yaml /repo/.env.envoy.yml \
    /repo/secrets_env.environment.sh /repo/my.envoy.yaml.bak
}

# --- input handling ----------------------------------------------------------

@test "handles paths with spaces" {
  assert_blocked "/home/u/My Projects/app one/.env" \
    "/home/u/My Keys/server cert.pem"
  assert_allowed "/home/u/My Projects/app one/main file.py" \
    "/home/u/My Projects/app one/.env.example"
}

@test "blocks Edit, Write and MultiEdit payloads" {
  local tool
  for tool in Edit Write MultiEdit; do
    guard "$(payload "$tool" /repo/.env)"
    [ "$status" -eq 2 ]
  done
}

@test "allows Edit, Write and MultiEdit on ordinary files" {
  local tool
  for tool in Edit Write MultiEdit; do
    guard "$(payload "$tool" /repo/src/app.py)"
    [ "$status" -eq 0 ]
  done
}

@test "judges the path only, not the file contents" {
  guard "$(payload Write /repo/notes.md 'copy .env and id_rsa')"
  [ "$status" -eq 0 ]
}

@test "ignores CLAUDE_FILE_PATH in favor of stdin" {
  export CLAUDE_FILE_PATH=/repo/.env
  guard "$(payload Write /repo/src/app.py)"
  [ "$status" -eq 0 ]
}

@test "block reason goes to stderr, not stdout" {
  guard "$(payload Write /repo/.env)"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *"BLOCKED:"*"/repo/.env"* ]]
}

@test "records the block in a mode 600 audit log" {
  guard "$(payload Write /repo/.env)"
  grep -q 'BLOCKED .*: /repo/.env' "$AUDIT_LOG"
  [ "$(stat -c %a "$AUDIT_LOG")" = "600" ]
}

@test "fails closed on empty stdin" {
  guard ""
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"BLOCKED:"* ]]
}

@test "fails closed on malformed JSON" {
  local input
  for input in 'not json' '{"tool_input":{"file_path":"/repo/a.py"' \
    '{"tool_input":"/repo/a.py"}'; do
    guard "$input"
    [ "$status" -eq 2 ]
    [[ "$stderr" == *"BLOCKED:"* ]]
  done
}

@test "fails closed when the payload has no usable file_path" {
  local input
  for input in '{}' '{"tool_input":{}}' '{"tool_input":{"file_path":""}}' \
    '{"tool_input":{"file_path":null}}' '{"tool_input":{"file_path":7}}'; do
    guard "$input"
    [ "$status" -eq 2 ]
    [[ "$stderr" == *"BLOCKED:"* ]]
  done
}

@test "fails closed when jq is missing" {
  local bin="$BATS_TEST_TMPDIR/nojq" tool
  mkdir -p "$bin"
  for tool in bash cat date mkdir dirname chmod; do
    ln -s "$(command -v "$tool")" "$bin/$tool"
  done
  payload Write /repo/src/app.py > "$BATS_TEST_TMPDIR/stdin.json"
  run --separate-stderr env PATH="$bin" "$bin/bash" -c \
    '"$1" "$2" < "$3"' _ "$bin/bash" "$SCRIPT" "$BATS_TEST_TMPDIR/stdin.json"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"jq"* ]]
}
