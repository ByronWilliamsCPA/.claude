#!/usr/bin/env bash
# =============================================================================
# Sensitive File Guard -- PreToolUse Hook (Edit, Write, MultiEdit)
# =============================================================================
# Blocks Claude Code from editing or writing files whose paths match
# high-value credential or secret-bearing patterns. Replaces the inline guard
# previously embedded in hooks.json (audit findings H-05 and I-02).
#
# Patterns blocked:
#   .env files, settings.local.json (existing coverage)
#   SSH private keys: id_rsa, id_dsa, id_ecdsa, id_ed25519 (with id_*.pub allowed)
#   AWS credentials: .aws/credentials and .aws/config (any depth)
#   Package and registry tokens: .netrc, .npmrc, .pypirc, .docker/config.json
#   TLS / GPG private material: *.pem, *.key, *.p12, *.pfx, *.kdbx, gpg keyring files
#   Secrets baselines: *secrets.baseline (overwrite would suppress detection),
#     except .secrets.baseline itself
#   gcloud credentials: application_default_credentials.json, credentials.db
#
# Patterns are intentionally case-sensitive (Linux convention). The previous
# version used `shopt -s nocasematch` which made id_rsa.PUB match the .pub
# carve-out even if the file was actually a privately-named private key.
#
# All credential dotfile patterns now match both bare relative names
# (.netrc) and absolute or nested paths (/home/user/.netrc) by using *suffix
# style without a leading slash requirement.
#
# Allowed despite matching: see "Exceptions" above the is_exempt function.
#
# Input: the PreToolUse JSON on stdin; the path is .tool_input.file_path.
#
# Each block writes a BLOCKED message to stderr AND an audit log entry so an
# operator can later confirm the guard fired (audit pr-fix follow-up).
#
# Exit codes:
#   2 -- blocked: the path matches, or it could not be read (see FAIL MODE)
#   0 -- allowed
# =============================================================================

set -uo pipefail

AUDIT_LOG="${HOME}/.claude/logs/sensitive-file-guard.log"
mkdir -p "$(dirname "$AUDIT_LOG")" 2>/dev/null || true
[[ -f "$AUDIT_LOG" ]] || { : > "$AUDIT_LOG"; chmod 600 "$AUDIT_LOG" 2>/dev/null || true; }

# The reason goes to stderr: on exit 2 that is the stream Claude is shown.
block() {
    local reason="$1"
    echo "BLOCKED: ${reason}: ${FILE}" >&2
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] BLOCKED ${reason}: ${FILE}" >> "$AUDIT_LOG" 2>/dev/null || true
    exit 2
}

# FAIL MODE: closed. If the target path cannot be read, the call is blocked.
# bash-pre-hook.sh fails open because GitHub rulesets enforce its policy a
# second time; nothing backs up this guard, and failing open is how it sat
# inert while reading an environment variable Claude Code never set. A missing
# jq therefore blocks every Edit and Write until jq is installed (Bash still
# works for that).
FILE="<unknown path>"
command -v jq &>/dev/null || block "jq is not installed, so the target path cannot be checked"
INPUT=$(cat)
if ! FILE=$(jq -er '.tool_input.file_path | strings' 2>/dev/null <<< "$INPUT") || [[ -z "$FILE" ]]; then
    FILE="<unknown path>"
    block "no tool_input.file_path could be read from the hook input"
fi

# Exceptions (owner-approved 2026-12-29). They are judged on the final path
# component only, anchored at its end, so a directory name can never earn one.
#   1. .secrets.baseline, that exact name.
#   2. Names ending .example, .template or .sample, unless the name is also an
#      SSH private key name (id_rsa.example stays blocked).
#   3. Source code caught by accident (app.environment.ts, valid_rsa.py), by
#      final extension. Shell extensions (sh, bash, zsh, ps1) are left out on
#      purpose: env files are commonly written as shell.
#   4. *.envoy.yaml and *.envoy.yml, caught only because ".envoy" starts ".env".
# Exceptions 3 and 4 never apply when the name has ".env" as a whole word
# (.env.ts, prod.env.py, prod.env.envoy.yaml): that names an env file.
KEY_NAME_RE='id_(rsa|dsa|ecdsa|ed25519)($|\.)'
ENV_WORD_RE='\.env($|[^[:alnum:]])'
SOURCE_RE='\.(py|pyi|js|jsx|mjs|cjs|ts|tsx|go|rs|java|kt|rb|c|h|cc|cpp|hpp|cs|swift)$'

is_exempt() {
    local name="$1"
    [[ "$name" == ".secrets.baseline" ]] && return 0
    if [[ "$name" =~ \.(example|template|sample)$ ]]; then
        [[ ! "$name" =~ $KEY_NAME_RE ]]
        return
    fi
    [[ "$name" =~ $ENV_WORD_RE ]] && return 1
    [[ "$name" =~ $SOURCE_RE || "$name" =~ \.envoy\.ya?ml$ ]]
}

# GPG key stores get no exceptions, whatever the file is called.
case "$FILE" in
    *.gnupg/*|*private-keys-v1.d/*) ;;
    *) is_exempt "${FILE##*/}" && exit 0 ;;
esac

case "$FILE" in
    # Existing coverage. *.env* covers .env, .env.local, .env.production, etc.
    *.env*|*settings.local.json)
        block "secrets file (.env or settings.local.json)"
        ;;
    # SSH private keys. Carve out id_*.pub specifically, not any *.pub, so a
    # file deceptively named id_rsa.pub_old that is actually private material
    # is still blocked.
    *id_rsa.pub|*id_dsa.pub|*id_ecdsa.pub|*id_ed25519.pub)
        ;;  # known SSH public-key suffix, allow
    *id_rsa|*id_rsa.*|*id_dsa|*id_dsa.*|*id_ecdsa|*id_ecdsa.*|*id_ed25519|*id_ed25519.*)
        block "SSH private key path"
        ;;
    # AWS, gcloud, container, package credential paths. Suffix patterns match
    # both bare relative paths (.netrc) and any nested form (/home/user/.netrc).
    *.aws/credentials|*.aws/config|*.netrc|*.npmrc|*.pypirc|*.docker/config.json)
        block "cloud or package registry credential path"
        ;;
    *application_default_credentials.json|*gcloud/credentials.db)
        block "gcloud credential file"
        ;;
    # TLS / private key file extensions
    *.pem|*.key|*.p12|*.pfx|*.kdbx)
        block "private-key or password-database file"
        ;;
    # GPG keyring locations
    *.gnupg/*|*secring.gpg|*private-keys-v1.d/*)
        block "GPG keyring path"
        ;;
    # detect-secrets baseline: overwriting it suppresses all future findings
    *secrets.baseline)
        block "secrets baseline edit (requires explicit user action)"
        ;;
esac

exit 0
