# Proposed global hook change (Code Guard, Dec 16 2026) - NOT INSTALLED.
#
# Why: commits made from a terminal (Hermes, other bots, CLI) run the GLOBAL hooks
# in ~/.git-hooks, which call ~/.git-hooks/secret-guard.sh (a separate copy), not
# Comserv/script/git/secret_guard.sh. The Git page commit and merge already run the
# new Python check through the repo secret_guard.sh. These blocks give terminal
# commits and pushes the same check. They block only NEW critical shell/code
# injection in .py files (~0.1 s); everything else is a warning. If the scanner
# cannot run, they warn and let the commit through.
#
# Needs Shanta's OK because it can block other bots' commits.
# Install: paste block A into ~/.git-hooks/pre-commit right after the
# "End Code Guard auth-guard check" line (it reuses REPO_TOP and APP_DIR set there),
# and block B into ~/.git-hooks/pre-push before the final "exit $rc" (inside its loop
# is not needed; it re-reads the refs). Back up both files first
# (cp pre-commit pre-commit.bak-20261216). Undo: restore the .bak files.

# ---------------- A. ~/.git-hooks/pre-commit ----------------
# --- Code Guard Python security check (blocks only NEW critical shell/code injection) ---
if [ -n "$APP_DIR" ]; then
    PYS="$APP_DIR/script/git/py_security_scan.py"
    [ -f "$PYS" ] || PYS="/home/shanta/.comserv/worktrees/codeguard/Comserv/Comserv/script/git/py_security_scan.py"
    if [ -f "$PYS" ] && command -v python3 >/dev/null 2>&1; then
        PYTHONDONTWRITEBYTECODE=1 timeout 20 python3 -B "$PYS" --staged "$REPO_TOP"
        rc=$?
        if [ "$rc" -eq 1 ]; then
            echo "Code Guard: commit blocked - new critical shell/code injection in Python (CODE-BLOCKED lines above)."
            echo "Run commands as an argv list with shell=False; never eval/exec a variable. Do not use --no-verify."
            exit 1
        elif [ "$rc" -ne 0 ]; then
            echo "Code Guard: Python security check could not run (exit $rc); not blocking."
        fi
    fi
fi
# --- End Code Guard Python security check ---

# ---------------- B. ~/.git-hooks/pre-push ----------------
# pre-push reads the ref list on stdin once, so this block needs the lines saved:
# change the existing   while read -r lref lsha rref rsha; do
# to read from a saved copy: put   REFS=$(cat)   before the loop, feed the loop with
#   done <<EOF
#   $REFS
#   EOF
# and then add:
# --- Code Guard Python security check on pushed commits ---
# $ZERO is the all-zero sha pre-push uses for a new or deleted ref. A pipe into
# `while read` runs the loop in a subshell, so `exit 1` there does not fail the
# hook unless pipefail is set. Read the saved refs with a here-doc instead.
ZERO=0000000000000000000000000000000000000000
REPO_TOP="$(git rev-parse --show-toplevel 2>/dev/null)"
PYS="$REPO_TOP/Comserv/script/git/py_security_scan.py"
py_fail=0
if [ -f "$PYS" ] && command -v python3 >/dev/null 2>&1; then
    while read -r lref lsha rref rsha; do
        [ -z "$lsha" ] && continue
        [ "$lsha" = "$ZERO" ] && continue
        if [ "$rsha" != "$ZERO" ] && git cat-file -e "$rsha^{commit}" 2>/dev/null; then b=$rsha
        else b=$(git merge-base "$lsha" origin/main 2>/dev/null) || continue; fi
        PYTHONDONTWRITEBYTECODE=1 timeout 30 python3 -B "$PYS" --range "$b" "$lsha" "$REPO_TOP" || py_fail=1
    done <<EOF
$REFS
EOF
    if [ "$py_fail" -ne 0 ]; then
        echo "pre-push: push refused - new critical shell/code injection in Python."
        exit 1
    fi
fi
# --- End Code Guard Python security check ---
