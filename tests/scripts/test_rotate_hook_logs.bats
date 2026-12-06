#!/usr/bin/env bats
# =============================================================================
# Tests for scripts/rotate-hook-logs.sh (size-based rotation of the hook logs
# that scripts append to under ~/.claude/logs).
#
# Every test works inside a throwaway log directory via --dir, so the real
# ~/.claude/logs is never touched.
# =============================================================================

setup() {
    SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/rotate-hook-logs.sh"
    LOGS="${BATS_TEST_TMPDIR}/logs"
    mkdir -p "$LOGS"
}

# make_log NAME LINES: a log of LINES numbered lines; prints its path.
make_log() {
    local name="$1" lines="$2" i
    : > "${LOGS}/${name}"
    for (( i = 1; i <= lines; i++ )); do
        printf 'line %05d padding padding padding padding\n' "$i" >> "${LOGS}/${name}"
    done
    printf '%s' "${LOGS}/${name}"
}

file_size() { stat -c %s -- "$1"; }

@test "no-op when every log is at or below the threshold" {
    local f
    f=$(make_log small.log 20)
    local before
    before=$(file_size "$f")
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes "$before"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(file_size "$f")" -eq "$before" ]
    [ ! -e "${f}.1.gz" ]
}

@test "rotates an oversized log: archive holds the full content, live file is emptied" {
    local f
    f=$(make_log big.log 500)
    cp "$f" "${BATS_TEST_TMPDIR}/original"
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 0 ]
    [[ "$output" == *"rotated ${f}"* ]]
    gzip -t "${f}.1.gz"
    run bash -c 'gzip -dc "$1" | cmp - "$2"' _ "${f}.1.gz" "${BATS_TEST_TMPDIR}/original"
    [ "$status" -eq 0 ]
    [ "$(file_size "$f")" -eq 0 ]
}

@test "line counts match between archive and the original" {
    local f
    f=$(make_log big.log 777)
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 0 ]
    [ "$(gzip -dc "${f}.1.gz" | wc -l)" -eq 777 ]
}

@test "preserves the live file inode and mode, and creates 0600 archives" {
    local f ino mode
    f=$(make_log big.log 300)
    chmod 640 "$f"
    ino=$(stat -c %i "$f")
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 0 ]
    [ "$(stat -c %i "$f")" = "$ino" ]
    mode=$(stat -c %a "$f")
    [ "$mode" = "640" ]
    [ "$(stat -c %a "${f}.1.gz")" = "600" ]
}

@test "is idempotent: a second run right after rotation does nothing" {
    local f
    f=$(make_log big.log 300)
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 0 ]
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -e "${f}.1.gz" ]
    [ ! -e "${f}.2.gz" ]
}

@test "shifts generations newest-first and prunes beyond --keep" {
    local f gen
    f="${LOGS}/hook.log"
    for gen in 1 2 3 4 5; do
        : > "$f"
        for (( i = 0; i < 200; i++ )); do printf 'gen%s row %04d xxxxxxxxxxxxxxxxxxxx\n' "$gen" "$i" >> "$f"; done
        run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000 --keep 3
        [ "$status" -eq 0 ]
    done
    [ -e "${f}.1.gz" ] && [ -e "${f}.2.gz" ] && [ -e "${f}.3.gz" ]
    [ ! -e "${f}.4.gz" ]
    # Newest rotation (gen5) is .1, then gen4, then gen3; gen1 and gen2 are pruned.
    [[ "$(gzip -dc "${f}.1.gz" | head -1)" == gen5* ]]
    [[ "$(gzip -dc "${f}.2.gz" | head -1)" == gen4* ]]
    [[ "$(gzip -dc "${f}.3.gz" | head -1)" == gen3* ]]
}

@test "default keep is 5 generations" {
    local f gen
    f="${LOGS}/hook.log"
    for gen in 1 2 3 4 5 6 7; do
        : > "$f"
        for (( i = 0; i < 100; i++ )); do printf 'g%s %04d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n' "$gen" "$i" >> "$f"; done
        run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
        [ "$status" -eq 0 ]
    done
    [ -e "${f}.5.gz" ]
    [ ! -e "${f}.6.gz" ]
}

@test "only rotates the oversized logs and leaves the others and unrelated files alone" {
    local big small
    big=$(make_log big.log 400)
    small=$(make_log small.log 3)
    mkdir "${LOGS}/handoffs"
    echo keep > "${LOGS}/handoffs/note.md"
    echo history > "${LOGS}/big.log.20260101.gz"
    echo notalog > "${LOGS}/readme.txt"
    ln -s "$big" "${LOGS}/link.log"
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 0 ]
    [ -e "${big}.1.gz" ]
    [ ! -e "${small}.1.gz" ]
    [ "$(file_size "$small")" -gt 0 ]
    [ ! -e "${LOGS}/link.log.1.gz" ]
    [ "$(cat "${LOGS}/big.log.20260101.gz")" = "history" ]
    [ "$(cat "${LOGS}/handoffs/note.md")" = "keep" ]
    [ "$(cat "${LOGS}/readme.txt")" = "notalog" ]
}

@test "bytes appended during compression survive in the live file and not in the archive" {
    local f real_gzip shim
    f=$(make_log busy.log 400)
    real_gzip=$(command -v gzip)
    # A gzip shim that appends one line to the log mid-rotation (while the
    # snapshot is being compressed), then runs the real gzip.
    shim="${BATS_TEST_TMPDIR}/shim"
    mkdir -p "$shim"
    cat > "${shim}/gzip" <<SHIM
#!/usr/bin/env bash
if [[ "\${1:-}" == "-c" ]]; then
    echo "LATE-APPEND-DURING-ROTATION" >> "${f}"
fi
exec "${real_gzip}" "\$@"
SHIM
    chmod +x "${shim}/gzip"
    PATH="${shim}:${PATH}" run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 0 ]
    run grep -c "LATE-APPEND-DURING-ROTATION" "$f"
    [ "$output" = "1" ]
    run bash -c 'gzip -dc "$1" | grep -c LATE-APPEND-DURING-ROTATION' _ "${f}.1.gz"
    [ "$output" = "0" ]
    [ "$(gzip -dc "${f}.1.gz" | wc -l)" -eq 400 ]
}

@test "a failed compression leaves the log untouched and exits 1" {
    local f shim before
    f=$(make_log fragile.log 400)
    before=$(file_size "$f")
    shim="${BATS_TEST_TMPDIR}/shim"
    mkdir -p "$shim"
    printf '#!/usr/bin/env bash\nexit 1\n' > "${shim}/gzip"
    chmod +x "${shim}/gzip"
    PATH="${shim}:${PATH}" run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    [ "$status" -eq 1 ]
    [ "$(file_size "$f")" -eq "$before" ]
    [ ! -e "${f}.1.gz" ]
    # No stray temporary files are left behind.
    [ -z "$(find "$LOGS" -name '*.rotating.*')" ]
}

@test "--dry-run reports but changes nothing" {
    local f before
    f=$(make_log big.log 400)
    before=$(file_size "$f")
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would rotate ${f}"* ]]
    [ "$(file_size "$f")" -eq "$before" ]
    [ ! -e "${f}.1.gz" ]
}

@test "a concurrent rotator holding the lock makes this run a no-op" {
    local f before
    f=$(make_log big.log 400)
    before=$(file_size "$f")
    flock -n "${LOGS}/.rotate-hook-logs.lock" sleep 5 &
    local holder=$!
    sleep 0.5
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    [ "$status" -eq 0 ]
    [ "$(file_size "$f")" -eq "$before" ]
    [ ! -e "${f}.1.gz" ]
}

@test "--detach returns at once and the rotation completes in the background" {
    local f t0 t1
    f=$(make_log big.log 400)
    t0=${EPOCHREALTIME/./}
    run bash "$SCRIPT" --dir "$LOGS" --max-bytes 1000 --detach
    t1=${EPOCHREALTIME/./}
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ $(( (t1 - t0) / 1000 )) -lt 2000 ]
    local i
    for (( i = 0; i < 50; i++ )); do
        [ -e "${f}.1.gz" ] && break
        sleep 0.1
    done
    [ -e "${f}.1.gz" ]
}

@test "environment variables set the defaults and flags override them" {
    local f
    f=$(make_log big.log 400)
    HOOK_LOG_DIR="$LOGS" HOOK_LOG_MAX_BYTES=999999999 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "${f}.1.gz" ]
    HOOK_LOG_DIR="$LOGS" HOOK_LOG_MAX_BYTES=999999999 run bash "$SCRIPT" --max-bytes 1000
    [ "$status" -eq 0 ]
    [ -e "${f}.1.gz" ]
}

@test "a missing log directory is not an error" {
    run bash "$SCRIPT" --dir "${BATS_TEST_TMPDIR}/does-not-exist"
    [ "$status" -eq 0 ]
}

@test "usage errors exit 2" {
    run bash "$SCRIPT" --bogus
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" --max-bytes abc
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" --keep 0
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" --dir
    [ "$status" -eq 2 ]
}

@test "--help prints usage and exits 0" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--max-bytes"* ]]
}
