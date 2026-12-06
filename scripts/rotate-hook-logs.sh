#!/usr/bin/env bash
# =============================================================================
# rotate-hook-logs.sh: size-based rotation for hook logs in ~/.claude/logs
# =============================================================================
# Hook scripts append one line per invocation to ~/.claude/logs/*.log with
# `echo ... >> "$LOG_FILE"` and most have no rotation of their own
# (bash-pre-hook.log grew to about 144 MB). This standalone script rotates any
# `*.log` file in the log directory that exceeds a size threshold, so no hook
# script needs to change.
#
# Usage:
#   rotate-hook-logs.sh [--dir DIR] [--max-bytes N] [--keep N] [--dry-run]
#                       [--detach] [-h|--help]
#
#   --dir DIR        log directory (default: $HOOK_LOG_DIR, else ~/.claude/logs)
#   --max-bytes N    rotate files larger than N bytes
#                    (default: $HOOK_LOG_MAX_BYTES, else 10485760 = 10 MiB)
#   --keep N         compressed generations to keep per log
#                    (default: $HOOK_LOG_KEEP, else 5)
#   --dry-run        report what would be rotated; change nothing
#   --detach         re-run this script in the background and return at once;
#                    used by the SessionStart hook so session start never waits
#
# Behavior:
#   - Only regular, non-symlink `*.log` files directly inside DIR are touched.
#     Archives are named `<name>.log.1.gz` (newest) through `<name>.log.N.gz`
#     (oldest); the oldest is deleted when a new one is made. Other files in
#     DIR (for example hand-made `<name>.log.<date>.gz` archives, the handoffs
#     directory) are never touched or pruned.
#   - A file at or below the threshold is left alone, so the script is a no-op
#     (and idempotent) until a log grows past it again.
#   - Copy-truncate rotation: the live file keeps its inode and mode, so a
#     hook that appends with `>>` never loses its file. The first SIZE bytes
#     are compressed to a temporary archive, verified (`gzip -t` plus an exact
#     byte-count comparison), and only then moved into place. Bytes appended
#     during compression are saved and written back after the truncate, so
#     the only loss window is the few microseconds between that final read and
#     the truncate (the same trade-off as logrotate's copytruncate).
#   - A non-blocking flock serializes concurrent rotators; a second run while
#     one is active exits 0 immediately.
#   - Archives are created 0600 (logs can hold command text).
#
# Exit codes:
#   0  nothing to do, or every rotation succeeded (also: lock already held)
#   1  at least one file failed to rotate (the failure is reported on stderr
#      and the other files are still processed)
#   2  usage error
#
# #CRITICAL: data-integrity. Rotation must never discard log history it has
# not first archived and verified. The live file is truncated only after the
# archive passed `gzip -t` and matched the snapshot byte count.
# #VERIFY: tests/scripts/test_rotate_hook_logs.bats covers the archive content,
# generation shifting, pruning, idempotence, and the append-during-rotate case.
# =============================================================================

set -uo pipefail
umask 077

LOG_DIR="${HOOK_LOG_DIR:-${HOME}/.claude/logs}"
MAX_BYTES="${HOOK_LOG_MAX_BYTES:-10485760}"
KEEP="${HOOK_LOG_KEEP:-5}"
DRY_RUN=0
DETACH=0

usage() {
    sed -n '/^# Usage:/,/^# Behavior:/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

die_usage() {
    echo "rotate-hook-logs: $*" >&2
    exit 2
}

ORIG_ARGS=("$@")
while (( $# )); do
    case "$1" in
        --dir) [[ $# -ge 2 ]] || die_usage "--dir needs a value"; LOG_DIR="$2"; shift 2 ;;
        --max-bytes) [[ $# -ge 2 ]] || die_usage "--max-bytes needs a value"; MAX_BYTES="$2"; shift 2 ;;
        --keep) [[ $# -ge 2 ]] || die_usage "--keep needs a value"; KEEP="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --detach) DETACH=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die_usage "unknown argument: $1" ;;
    esac
done

[[ "$MAX_BYTES" =~ ^[0-9]+$ ]] || die_usage "--max-bytes must be a non-negative integer"
[[ "$KEEP" =~ ^[0-9]+$ && "$KEEP" -ge 1 ]] || die_usage "--keep must be an integer >= 1"

if (( DETACH )); then
    # Re-run without --detach in the background with all output discarded, so
    # the calling hook returns immediately and never blocks session start.
    args=()
    for a in "${ORIG_ARGS[@]}"; do
        [[ "$a" == "--detach" ]] || args+=("$a")
    done
    nohup bash "$0" "${args[@]}" >/dev/null 2>&1 &
    exit 0
fi

# Fail-open: a missing log directory or missing tool is not an error worth
# surfacing to a hook; there is simply nothing to rotate.
[[ -d "$LOG_DIR" ]] || exit 0
for tool in gzip stat flock head tail; do
    command -v "$tool" >/dev/null 2>&1 || { echo "rotate-hook-logs: $tool not found; skipping" >&2; exit 0; }
done

LOCK_FILE="${LOG_DIR}/.rotate-hook-logs.lock"
exec 9>"$LOCK_FILE" 2>/dev/null || exit 0
flock -n 9 || exit 0

FAILED=0

fail() {
    echo "rotate-hook-logs: $*" >&2
    FAILED=1
}

# shift_generations FILE: move FILE.(i).gz to FILE.(i+1).gz from the oldest
# down, dropping the one that would become generation KEEP+1.
shift_generations() {
    local file="$1" i
    rm -f -- "${file}.${KEEP}.gz"
    for (( i = KEEP - 1; i >= 1; i-- )); do
        if [[ -e "${file}.${i}.gz" ]]; then
            mv -f -- "${file}.${i}.gz" "${file}.$((i + 1)).gz" || return 1
        fi
    done
    return 0
}

# rotate_one_inner FILE TMP_GZ TMP_TAIL: the rotation itself. The caller owns
# removal of the two temporary files on every path.
rotate_one_inner() {
    local file="$1" tmp_gz="$2" tmp_tail="$3" size cur got
    size=$(stat -c %s -- "$file" 2>/dev/null) || return 0
    (( size > MAX_BYTES )) || return 0

    if (( DRY_RUN )); then
        echo "would rotate ${file} (${size} bytes > ${MAX_BYTES})"
        return 0
    fi

    # Snapshot exactly the first SIZE bytes; appenders keep going meanwhile.
    if ! head -c "$size" -- "$file" | gzip -c > "$tmp_gz"; then
        fail "compress failed for ${file}; left untouched"
        return 1
    fi
    if ! gzip -t -- "$tmp_gz" 2>/dev/null; then
        fail "archive verification (gzip -t) failed for ${file}; left untouched"
        return 1
    fi
    got=$(gzip -dc -- "$tmp_gz" | wc -c)
    if [[ "$got" != "$size" ]]; then
        fail "archive size mismatch for ${file} (${got} != ${size}); left untouched"
        return 1
    fi

    if ! shift_generations "$file"; then
        fail "could not shift generations for ${file}; left untouched"
        return 1
    fi
    mv -f -- "$tmp_gz" "${file}.1.gz" || { fail "could not install archive for ${file}"; return 1; }

    # Keep anything appended while we were compressing, then truncate in place
    # (same inode and mode) and put it back.
    cur=$(stat -c %s -- "$file" 2>/dev/null || echo "$size")
    : > "$tmp_tail"
    if (( cur > size )); then
        tail -c +"$((size + 1))" -- "$file" > "$tmp_tail"
    fi
    : > "$file"
    if [[ -s "$tmp_tail" ]]; then
        cat -- "$tmp_tail" >> "$file"
    fi
    echo "rotated ${file}: ${size} bytes -> ${file}.1.gz"
    return 0
}

rotate_one() {
    local file="$1" tmp_gz tmp_tail rc
    tmp_gz="${file}.rotating.$$.gz"
    tmp_tail="${file}.rotating.$$.tail"
    rotate_one_inner "$file" "$tmp_gz" "$tmp_tail"
    rc=$?
    rm -f -- "$tmp_gz" "$tmp_tail"
    return "$rc"
}

shopt -s nullglob
for f in "$LOG_DIR"/*.log; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    rotate_one "$f"
done

exit "$FAILED"
