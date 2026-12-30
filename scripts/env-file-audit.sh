#!/usr/bin/env bash
# env-file-audit.sh -- FileChanged hook: advisory on .env* file writes
#
# Input: the FileChanged JSON on stdin; the changed file is .file_path.
# FileChanged cannot block, and stderr from a hook that exits 0 is not shown,
# so the warning is returned to the user as JSON "systemMessage" on stdout.
# FAIL MODE: open. This is advisory; if the path cannot be read it says so on
# stderr (visible in the debug log) and exits 0.
set -euo pipefail

if ! command -v jq &>/dev/null; then
    echo "env-file-audit: jq is not installed; skipping" >&2
    exit 0
fi
FILE=$(jq -r '.file_path // empty' 2>/dev/null) || FILE=""
if [[ -z "$FILE" ]]; then
    echo "env-file-audit: no file_path in the hook input; skipping" >&2
    exit 0
fi

# Security (audit M-08): canonicalize the path with realpath, then verify it
# is a regular file genuinely under $HOME. The previous version compared
# string prefixes, which let /home/byron-evil/... slip through when
# HOME=/home/byron, and used a dead null-byte check (bash strings cannot
# contain NUL). All rejection branches log to stderr so an operator can
# trace why a particular invocation was a no-op.
REAL_FILE=$(realpath -e -- "$FILE" 2>/dev/null) || {
    echo "SECURITY: env-file-audit could not resolve $FILE; skipping" >&2
    exit 0
}
if [[ ! -f "$REAL_FILE" ]]; then
    echo "SECURITY: env-file-audit: $REAL_FILE is not a regular file; skipping" >&2
    exit 0
fi
case "$REAL_FILE" in
    "$HOME"/*) ;;  # genuinely inside $HOME, fall through
    *)
        echo "SECURITY: env-file-audit refused path outside \$HOME: $REAL_FILE" >&2
        exit 0
        ;;
esac
FILE="$REAL_FILE"

MESSAGE="SECURITY: .env file modified: $FILE
Verify no secrets are being written. If intentional, acknowledge."

if grep -qE '(SECRET|PASSWORD|API_KEY|TOKEN|PRIVATE_KEY)=' "$FILE" 2>/dev/null; then
    MESSAGE+="
WARNING: secret-pattern strings detected in $FILE"
fi

echo "$MESSAGE" >&2
jq -cn --arg message "$MESSAGE" '{systemMessage: $message}'
exit 0
