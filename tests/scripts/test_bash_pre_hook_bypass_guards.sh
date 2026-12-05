#!/usr/bin/env bash
# =============================================================================
# Regression tests for scripts/bash-pre-hook.sh bypass-flag guards.
#
# Drives the hook via its real stdin contract (a JSON envelope with a
# .tool_input.command field) and asserts the exit code. Exit 2 means the
# command was blocked; exit 0 means it was allowed.
#
# Run from the repo root:
#   bash tests/scripts/test_bash_pre_hook_bypass_guards.sh
#
# Returns 0 on full pass, 1 if any case fails.
# =============================================================================

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${REPO_ROOT}/scripts/bash-pre-hook.sh"

if [[ ! -x "$HOOK" ]]; then
    echo "FAIL: hook not executable at $HOOK" >&2
    exit 1
fi

PASS=0
FAIL=0
FAILED_CASES=()

# Run the hook with a synthesized JSON envelope. Returns the hook's exit code.
run_hook() {
    local cmd="$1"
    local payload
    payload=$(jq -nc --arg c "$cmd" '{tool_input: {command: $c}}')
    printf '%s' "$payload" | bash "$HOOK" >/dev/null 2>&1
    echo "$?"
}

# Assert blocked: hook should exit 2.
assert_blocked() {
    local label="$1" cmd="$2" rc
    rc=$(run_hook "$cmd")
    if [[ "$rc" == "2" ]]; then
        printf '  PASS  [BLOCK ] %s\n' "$label"
        PASS=$((PASS + 1))
    else
        printf '  FAIL  [BLOCK ] %s (got exit %s, want 2)\n' "$label" "$rc"
        FAIL=$((FAIL + 1))
        FAILED_CASES+=("$label")
    fi
}

# Assert allowed: hook should exit 0.
assert_allowed() {
    local label="$1" cmd="$2" rc
    rc=$(run_hook "$cmd")
    if [[ "$rc" == "0" ]]; then
        printf '  PASS  [ALLOW ] %s\n' "$label"
        PASS=$((PASS + 1))
    else
        printf '  FAIL  [ALLOW ] %s (got exit %s, want 0)\n' "$label" "$rc"
        FAIL=$((FAIL + 1))
        FAILED_CASES+=("$label")
    fi
}

echo "=== Critical: quoted-flag bypass (Sonnet Finding A / Copilot inline) ==="
assert_blocked "git commit \"--no-verify\" -m \"msg\"" \
    'git commit "--no-verify" -m "msg"'
assert_blocked "git commit '--no-verify' -m 'msg'" \
    "git commit '--no-verify' -m 'msg'"
assert_blocked 'gh pr merge "--admin" 999' \
    'gh pr merge "--admin" 999'
assert_blocked 'git commit "--no-gpg-sign"' \
    'git commit "--no-gpg-sign"'
assert_blocked 'git -c "commit.gpgsign=false" commit -m bump' \
    'git -c "commit.gpgsign=false" commit -m bump'

echo ""
echo "=== Critical: case-insensitive gpgsign (Finding D) ==="
assert_blocked 'git -c commit.gpgSign=false commit' \
    'git -c commit.gpgSign=false commit'
assert_blocked 'git -c commit.GPGSIGN=false commit' \
    'git -c commit.GPGSIGN=false commit'
assert_blocked 'git -c tag.GpGsIgN=false tag v1.0' \
    'git -c tag.GpGsIgN=false tag v1.0'

echo ""
echo "=== Critical: boolean synonyms for falsy (Finding E) ==="
assert_blocked 'git -c commit.gpgsign=0 commit' \
    'git -c commit.gpgsign=0 commit'
assert_blocked 'git -c commit.gpgsign=no commit' \
    'git -c commit.gpgsign=no commit'
assert_blocked 'git -c commit.gpgsign=off commit' \
    'git -c commit.gpgsign=off commit'
assert_blocked 'git -c tag.gpgsign=NO tag v1' \
    'git -c tag.gpgsign=NO tag v1'

echo ""
echo "=== Critical: eval / bash -c indirection (Finding F) ==="
assert_blocked 'eval "git push --no-verify origin main"' \
    'eval "git push --no-verify origin main"'
assert_blocked "bash -c 'git commit --no-verify -m x'" \
    "bash -c 'git commit --no-verify -m x'"
assert_blocked 'sh -c "gh pr merge --admin 999"' \
    'sh -c "gh pr merge --admin 999"'
assert_blocked 'zsh -c "git -c commit.gpgsign=0 commit"' \
    'zsh -c "git -c commit.gpgsign=0 commit"'

echo ""
echo "=== Critical: gh api admin-merge endpoint (Finding I) ==="
assert_blocked 'gh api -X PUT /repos/foo/bar/pulls/105/merge -f merge_method=squash' \
    'gh api -X PUT /repos/foo/bar/pulls/105/merge -f merge_method=squash'
assert_blocked 'gh api /repos/foo/bar/pulls/12/merge' \
    'gh api /repos/foo/bar/pulls/12/merge'

echo ""
echo "=== Important: regex anchor (Finding O) ==="
# The substring `tag.gpgsign=false` inside `notag.gpgsign=false` must NOT match.
assert_allowed 'git config notag.gpgsign=false' \
    'git config notag.gpgsign=false'

echo ""
echo "=== Cross-command false positives must be ALLOWED (Finding B) ==="
assert_allowed 'git status && npm install --no-verify' \
    'git status && npm install --no-verify'
assert_allowed 'git log && some-tool --admin foo' \
    'git log && some-tool --admin foo'
assert_allowed 'gh pr merge --squash 999 && other-tool --admin' \
    'gh pr merge --squash 999 && other-tool --admin'
assert_allowed 'git status | grep --color=auto something' \
    'git status | grep --color=auto something'

echo ""
echo "=== Commit-message documentation false positives must be ALLOWED ==="
assert_allowed 'git commit -m "fix: use git commit, not --no-verify"' \
    'git commit -m "fix: use git commit, not --no-verify"'
assert_allowed "git commit -m 'docs: explain --admin behavior'" \
    "git commit -m 'docs: explain --admin behavior'"
assert_allowed 'git commit -m "warn about commit.gpgsign=false"' \
    'git commit -m "warn about commit.gpgsign=false"'

echo ""
echo "=== Direct bypass forms must still BLOCK (regression for existing behavior) ==="
assert_blocked 'gh pr merge --admin 999 --squash' \
    'gh pr merge --admin 999 --squash'
assert_blocked 'gh pr merge --squash --admin 999' \
    'gh pr merge --squash --admin 999'
assert_blocked 'git commit --no-verify -m bump' \
    'git commit --no-verify -m bump'
assert_blocked 'git push --no-verify origin feature' \
    'git push --no-verify origin feature'
assert_blocked 'git commit --no-gpg-sign -m bump' \
    'git commit --no-gpg-sign -m bump'
assert_blocked 'git -c commit.gpgsign=false commit -m bump' \
    'git -c commit.gpgsign=false commit -m bump'

echo ""
echo "=== Force-push guard (pre-existing; must still BLOCK) ==="
assert_blocked 'git push --force origin main' \
    'git push --force origin main'
assert_blocked 'git push -f origin master' \
    'git push -f origin master'

echo ""
echo "=== Force-push guard: develop (git-guardrails extension; must BLOCK) ==="
assert_blocked 'git push --force origin develop' \
    'git push --force origin develop'
assert_blocked 'git push -f origin develop' \
    'git push -f origin develop'
assert_blocked 'git push --force-with-lease origin develop' \
    'git push --force-with-lease origin develop'

echo ""
echo "=== Hard-reset guard (git-guardrails; protected branch must BLOCK) ==="
# The guard keys off the CURRENT branch of the repo the reset targets, not the
# command text, so testing the BLOCK path must not depend on the test runner's
# own branch (CI checks out a detached HEAD). Drive the guard through its
# `git -C <dir>` path against a throwaway repo pinned to a protected branch so
# the resolved HEAD is deterministic. The hook only inspects the command; it
# never executes the reset, so no real repo state is mutated.
HR_TMP="$(mktemp -d)"
git -C "$HR_TMP" init -q
git -C "$HR_TMP" -c user.email=t@example.com -c user.name=test \
    commit -q --allow-empty -m init
git -C "$HR_TMP" branch -M develop
assert_blocked 'git -C <develop-repo> reset --hard' \
    "git -C $HR_TMP reset --hard"
git -C "$HR_TMP" branch -M main
assert_blocked 'git -C <main-repo> reset --hard origin/main' \
    "git -C $HR_TMP reset --hard origin/main"
# Feature-branch hard resets are an intentional, allowed resync workflow.
git -C "$HR_TMP" branch -M feature/resync
assert_allowed 'git -C <feature-repo> reset --hard origin/feature' \
    "git -C $HR_TMP reset --hard origin/feature/resync"
rm -rf "$HR_TMP"

echo ""
echo "=== Hard-reset guard: false positives must be ALLOWED ==="
# --soft/--mixed are not destructive to the working tree; only --hard is guarded.
assert_allowed 'git reset --soft HEAD~1' \
    'git reset --soft HEAD~1'
# A commit message that merely mentions the phrase must not trip the guard
# (message-arg values are blanked in PRE_SCAN before the reset check runs).
assert_allowed 'git commit -m "docs: warn against git reset --hard on main"' \
    'git commit -m "docs: warn against git reset --hard on main"'

echo ""
echo "=== Sensitive-redirect guard (review 5.6; must BLOCK) ==="
assert_blocked 'echo x > .env.production' \
    'echo x > .env.production'
assert_blocked 'echo x >> .env.production' \
    'echo x >> .env.production'
assert_blocked 'echo token | tee -a .npmrc' \
    'echo token | tee -a .npmrc'

echo ""
echo "=== Sensitive-redirect guard: boundary false positives must be ALLOWED ==="
# Right-hand boundary regression (task 25 security review): unrelated names
# that merely contain a sensitive basename as a substring must not block.
assert_allowed 'echo x > config.environment.yaml' \
    'echo x > config.environment.yaml'
assert_allowed 'echo x > .npmrcignore' \
    'echo x > .npmrcignore'

echo ""
echo "=== checkout -B guard (git-workflow.md; protected target must BLOCK) ==="
assert_blocked 'git checkout -B main abc123' \
    'git checkout -B main abc123'
assert_allowed 'git checkout -B fix/y main' \
    'git checkout -B fix/y main'

echo ""
echo "=== Blanket-staging guard (review R-13; must BLOCK) ==="
assert_blocked 'git add -A' \
    'git add -A'
assert_blocked 'git add .' \
    'git add .'
# Dot-slash spelling of the bare-dot blanket stage (task 25 security review).
assert_blocked 'git add ./' \
    'git add ./'
assert_allowed 'git add src/app.py' \
    'git add src/app.py'
assert_allowed 'git add ./src/app.py' \
    'git add ./src/app.py'

echo ""
echo "=== Regression: git reset --hard on a feature branch still ALLOWED ==="
assert_allowed 'git reset --hard origin/feature' \
    'git reset --hard origin/feature'

echo ""
echo "=== Innocuous commands must be ALLOWED ==="
assert_allowed 'ls -la' \
    'ls -la'
assert_allowed 'git status' \
    'git status'
assert_allowed 'git commit -m bump' \
    'git commit -m bump'
assert_allowed 'gh pr view 105' \
    'gh pr view 105'
assert_allowed 'gh pr merge --squash 999' \
    'gh pr merge --squash 999'
assert_allowed 'git push origin feature/foo' \
    'git push origin feature/foo'
assert_allowed 'git push --force-with-lease origin feature/foo' \
    'git push --force-with-lease origin feature/foo'

echo ""
echo "=== Long commands: guards must still fire, and the hook must stay fast ==="
# The hook has a 10 s timeout and fails open, so a scan that slows down with
# command length silently disables the guard. These cases pin both halves:
# the verdict on long input is unchanged, and the run time stays bounded.

# 60 chained `echo ...; git log ... | cut` steps (about 3 KB, 180 segments).
LONG_CHAIN=""
for ((i = 0; i < 60; i++)); do
    LONG_CHAIN+="echo step ${i}; git log --oneline -n $((i % 5 + 1)) | cut -c1-60; "
done

# 400 `grep ... | head -5` links joined by && (about 24 KB, 800 segments).
LONG_GREP="grep -n -E pattern_0 src/module_0/handlers/file_0.py | head -5"
for ((i = 1; i < 400; i++)); do
    LONG_GREP+=" && grep -n -E pattern_${i} src/module_${i}/handlers/file_${i}.py | head -5"
done

# `git commit -m "$(cat <<'EOF' ... EOF)"` with a 400-line body.
HEREDOC_BODY=""
for ((i = 0; i < 400; i++)); do
    HEREDOC_BODY+="- body line ${i}: describes one part of the change"$'\n'
done
LONG_HEREDOC="git commit -S -m \"\$(cat <<'EOF'
fix(hooks): long message

${HEREDOC_BODY}EOF
)\""

assert_blocked 'long chain then git push --no-verify' \
    "${LONG_CHAIN}git push --no-verify origin feature/foo"
assert_blocked 'long chain then git add -A' \
    "${LONG_CHAIN}git add -A"
assert_blocked 'long grep chain then gh pr merge --admin' \
    "${LONG_GREP} && gh pr merge 5 --admin"
assert_blocked 'long grep chain then redirect into .env' \
    "${LONG_GREP} && echo x > .env"
# The flag must sit on the git line: the `)"` closing the heredoc starts a new
# segment with no `git` in it, so a flag placed after it is not the git
# invocation's flag (same verdict as before the speed-up).
assert_blocked 'long heredoc commit with --no-gpg-sign' \
    "${LONG_HEREDOC/git commit -S/git commit -S --no-gpg-sign}"
assert_blocked 'long chain then eval-wrapped git add -A' \
    "${LONG_CHAIN}eval 'git add -A'"
assert_allowed 'long benign git chain' \
    "${LONG_CHAIN}echo done"
assert_allowed 'long benign grep chain' \
    "$LONG_GREP"
assert_allowed 'long heredoc commit (body mentions pre-commit hooks and gpg signing)' \
    "${LONG_HEREDOC/long message/long message about pre-commit hooks and gpg signing}"
assert_allowed 'long heredoc commit (400-line body)' \
    "$LONG_HEREDOC"

# Timing: generous bounds (an idle host runs these in well under a second, the
# pre-fix hook needed about 15 s and 3 s respectively) so load does not flake.
assert_fast() {
    local label="$1" cmd="$2" max_ms="$3" t0 t1 ms rc
    t0=${EPOCHREALTIME/./}
    rc=$(run_hook "$cmd")
    t1=${EPOCHREALTIME/./}
    ms=$(((t1 - t0) / 1000))
    if [[ "$rc" == "0" && "$ms" -lt "$max_ms" ]]; then
        printf '  PASS  [FAST  ] %s (%s ms < %s ms)\n' "$label" "$ms" "$max_ms"
        PASS=$((PASS + 1))
    else
        printf '  FAIL  [FAST  ] %s (exit %s, %s ms, limit %s ms)\n' "$label" "$rc" "$ms" "$max_ms"
        FAIL=$((FAIL + 1))
        FAILED_CASES+=("$label")
    fi
}

assert_fast '24 KB grep chain finishes under 5 s' "$LONG_GREP" 5000
assert_fast '400-line heredoc commit finishes under 3 s' "$LONG_HEREDOC" 3000
assert_fast '3 KB git chain finishes under 3 s' "${LONG_CHAIN}echo done" 3000

echo ""
echo "=== Summary ==="
echo "  Passed: $PASS"
echo "  Failed: $FAIL"
if [[ $FAIL -gt 0 ]]; then
    echo ""
    echo "Failed cases:"
    for c in "${FAILED_CASES[@]}"; do
        echo "  - $c"
    done
    exit 1
fi
exit 0
