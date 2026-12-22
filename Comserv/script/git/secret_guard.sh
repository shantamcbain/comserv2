#!/bin/bash
# secret_guard.sh — block secrets/key files from entering git history.
# Never prints file contents or secret values (file names / rule ids only).
#
# Modes:
#   secret_guard.sh [repo]                    staged index vs HEAD (pre-commit,
#                                             pre-merge-commit: index = merge result)
#   secret_guard.sh --range BASE TIP [repo]   files added/changed in BASE..TIP (pre-push)
#   secret_guard.sh --merge REF [repo]        what merging REF into HEAD would bring in
#                                             (merge-base(HEAD,REF)..REF) — in-app merges
# Exit 0 = clean, 1 = blocked. Deletions (git rm --cached) always pass.
# Checks: 1. key/secret file-name patterns  2. new small (<4KB) binary or high-entropy
#         single-token files (raw keys)      3. gitleaks (if installed)
#         4. junk guard (staged only): backup copies / runtime data per .commit-junk-patterns
#         5. Python security (py_security_scan.py): blocks only new critical shell/code injection
# Allow-list: <repo>/.secret-guard-allow — one glob per line, # comments. Allow-listed
# hits are reported as ALLOWED but do not block.
# Copies: ~/.git-hooks/secret-guard.sh (global hooks) — keep in sync with this file.
set -uo pipefail
export PATH="$HOME/.local/bin:$PATH"

MODE=staged; BASE=""; TIP=""
case "${1:-}" in
    --range) MODE=range; BASE="${2:-}"; TIP="${3:-}"; shift 3 || true ;;
    --merge) MODE=merge; TIP="${2:-}"; shift 2 || true ;;
esac
REPO="${1:-}"
if [ -n "$REPO" ]; then cd "$REPO" || { echo "secret-guard: cannot cd to $REPO"; exit 1; }; fi
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "secret-guard: not a git repo"; exit 1; }
cd "$ROOT" || exit 1
EMPTY_TREE=$(git hash-object -t tree /dev/null)

if [ "$MODE" = merge ]; then
    git rev-parse -q --verify "$TIP^{commit}" >/dev/null || { echo "secret-guard: unknown ref $TIP"; exit 1; }
    BASE=$(git merge-base HEAD "$TIP" 2>/dev/null || echo "$EMPTY_TREE")
    MODE=range
fi
if [ "$MODE" = range ]; then
    [ -n "$TIP" ] || { echo "secret-guard: --range needs BASE TIP"; exit 1; }
    [ -n "$BASE" ] || BASE="$EMPTY_TREE"
fi

ALLOW=()
if [ -f "$ROOT/.secret-guard-allow" ]; then
    while IFS= read -r l; do
        l="${l%%#*}"; l="$(echo "$l" | xargs)"; [ -n "$l" ] && ALLOW+=("$l")
    done < "$ROOT/.secret-guard-allow"
fi
allowed() {
    local p="$1" g
    for g in "${ALLOW[@]+"${ALLOW[@]}"}"; do
        # shellcheck disable=SC2053
        [[ "$p" == $g ]] && return 0
    done
    return 1
}

FAIL=0
# A merge may carry a blob that is already on HEAD or MERGE_HEAD. That is not a
# new secret. Blocking it froze every worktree merge of main. A commit that
# adds or changes the blob still fails this test and is blocked.
already_on_parent() {
    local path="$1" rev blob parent
    blob=$(git rev-parse -q --verify ":$path" 2>/dev/null) || return 1
    for rev in HEAD MERGE_HEAD; do
        git rev-parse -q --verify "$rev" >/dev/null 2>&1 || continue
        parent=$(git rev-parse -q --verify "$rev:$path" 2>/dev/null) || continue
        [ "$blob" = "$parent" ] && return 0
    done
    return 1
}
hit() { # path reason [line]
    local loc="$1"
    if [ -n "${3:-}" ] && [ "$3" != 0 ]; then loc="$1:$3"; fi
    if allowed "$1"; then echo "  ALLOWED (allow-listed, see .secret-guard-allow): $loc — $2"
    elif [ "$MODE" = staged ] && already_on_parent "$1"; then
        echo "  ALLOWED (unchanged blob already on a parent): $loc — $2"
    else echo "  BLOCKED: $loc — $2"; FAIL=1; fi
}

# Credential literals in docs. gitleaks is the thorough scan, but it is skipped
# entirely when the binary is absent, and its default rules miss the forms a
# copied DB password actually takes. This runs on the blob either way and never
# prints the value — only the file, line, and which pattern matched.
content_scan() { # path
    local path="$1" ref scan
    ref=$(blob "$path")
    scan="$ROOT/Comserv/script/git/scan_credential_literals.pl"
    [ -f "$scan" ] || return 0
    git cat-file blob "$ref" 2>/dev/null | perl "$scan" | while IFS=$'\t' read -r rule line; do
        [ -n "$rule" ] && hit "$path" "credential literal ($rule)" "$line"
    done
}

if [ "$MODE" = staged ]; then
    LIST=(git diff --cached --name-status -z --diff-filter=ACMR)
    blob() { echo ":$1"; }
else
    LIST=(git diff --name-status -z --diff-filter=ACMR "$BASE" "$TIP")
    blob() { echo "$TIP:$1"; }
fi

while IFS= read -r -d '' status && IFS= read -r -d '' path; do
    case "$status" in R*|C*) IFS= read -r -d '' path ;; esac
    base="$(basename "$path")"
    case "$base" in
        opnsense.json.example) ;;  # placeholder-only template (todo #2856)
        *_encryption_key|.*_encryption_key|*.key|*.pem|*.p12|*.pfx|*.jks|*.kdbx|\
        id_rsa|id_rsa.*|id_rsa_*|id_ed25519|id_ed25519.*|id_ed25519_*|id_ecdsa*|id_dsa*|\
        .env|.env.*|.env~|db_config.json|db_config.json.*|db_config.json~|\
        credentials.json|credentials.json.*|credentials.json~|\
        auth.json|auth.json.*|auth.json~|\
        opnsense.json|opnsense.json.*|opnsense.json~)
            hit "$path" "file name matches a secret/key pattern"; continue ;;
    esac
    # Binary/entropy heuristic is for extensionless blobs and unknown types.
    # Images, archives, and source/JSON are not keystores; treating every
    # <4KB png/json as a key blocked merging main (site icons, rank-job JSON).
    case "$base" in
        *.png|*.jpg|*.jpeg|*.gif|*.ico|*.webp|*.svg|*.zip|*.xpi|*.xpi.*|*.json|\
        *.html|*.css|*.js|*.pm|*.tt|*.md|*.yml|*.yaml|*.xml|*.csv|*.txt|*.woff|*.woff2)
            # Known source types are not keystores, so the binary/entropy test
            # below does not apply. But .md/.tt/.txt are exactly where a copied
            # DB password landed (mysql -p'…', DBI->connect positional args),
            # and the entropy test never sees them. Scan those for credential
            # literals before skipping.
            case "$base" in
                *.md|*.tt|*.txt) content_scan "$path" ;;
            esac
            continue ;;
    esac
    [ "${status:0:1}" = "A" ] || continue
    ref=$(blob "$path")
    size=$(git cat-file -s "$ref" 2>/dev/null || echo 0)
    [ "$size" -gt 0 ] && [ "$size" -lt 4096 ] || continue
    verdict=$(git cat-file blob "$ref" 2>/dev/null | perl -0777 -ne '
        if (/\x00/) { print "binary"; exit }
        my $s = $_; $s =~ s/\s+\z//; $s =~ s/\A\s+//;
        if (length($s) >= 16 && $s !~ /\s/) {
            my %f; $f{$_}++ for split //, $s; my $n = length $s; my $h = 0;
            for (values %f) { my $p = $_/$n; $h -= $p*log($p)/log(2) }
            print "entropy" if ($h >= 3.5 && $s =~ /[0-9]/) || $h >= 4.5;
        }')
    case "$verdict" in
        binary)  hit "$path" "new small binary file (<4KB) — looks like a key/keystore" ;;
        entropy) hit "$path" "new small high-entropy single-token file — looks like a raw key" ;;
    esac
done < <("${LIST[@]}")

# --- Junk guard: backup copies and app runtime data (staged mode only) ---
# Patterns: <repo>/.commit-junk-patterns (glob per line, "!" exempts, # comments).
# Deletions always pass, so "git rm --cached" is the fix. A merge that carries an
# unchanged blob from a parent warns but does not block.
JUNK_FAIL=0
if [ "$MODE" = staged ] && [ "${COMMIT_JUNK_GUARD:-1}" != 0 ]; then
    JPAT=(); JNOT=()
    if [ -f "$ROOT/.commit-junk-patterns" ]; then
        while IFS= read -r l; do
            l="${l%%#*}"; l="$(echo "$l" | xargs)"; [ -n "$l" ] || continue
            if [ "${l:0:1}" = "!" ]; then JNOT+=("${l:1}"); else JPAT+=("$l"); fi
        done < "$ROOT/.commit-junk-patterns"
    else
        JPAT=('*.bak' '*.bak-*' '*~' '*.orig')
    fi
    JUNK=()
    while IFS= read -r -d '' path; do
        hitj=0
        for g in "${JPAT[@]+"${JPAT[@]}"}"; do
            # shellcheck disable=SC2053
            if [[ "$path" == $g ]]; then hitj=1; break; fi
        done
        [ "$hitj" = 1 ] || continue
        for g in "${JNOT[@]+"${JNOT[@]}"}"; do
            # shellcheck disable=SC2053
            if [[ "$path" == $g ]]; then hitj=0; break; fi
        done
        [ "$hitj" = 1 ] || continue
        if already_on_parent "$path"; then
            echo "  WARN (junk, unchanged blob already on a parent): $path"
        else
            JUNK+=("$path")
        fi
    done < <(git diff --cached --name-only -z --diff-filter=ACMR)
    if [ "${#JUNK[@]}" -gt 0 ]; then
        JUNK_FAIL=1
        echo "junk-guard: refused - backup copies / app runtime data are staged:"
        for f in "${JUNK[@]}"; do echo "  JUNK: $f"; done
        echo "  These are rewritten by the app or are backup copies and cause merge conflicts."
        echo "  Fix (keeps the files on disk):"
        for f in "${JUNK[@]}"; do
            echo "    git rm --cached -- '$f' && echo '$f' >> .gitignore"
        done
        echo "    git add .gitignore"
        echo "  Patterns: .commit-junk-patterns (add a '!path' line to allow a file on purpose)."
    fi
fi
# --- End junk guard ---

# gitleaks — findings on allow-listed paths do not block
if ! command -v gitleaks >/dev/null 2>&1 && [ "${SECRET_GUARD_REQUIRE_GITLEAKS:-0}" = 1 ]; then
    echo "secret-guard: gitleaks not installed but SECRET_GUARD_REQUIRE_GITLEAKS=1"; exit 1
fi
if command -v gitleaks >/dev/null 2>&1; then
    CFG=(); [ -f "$ROOT/.gitleaks.toml" ] && CFG=(--config "$ROOT/.gitleaks.toml")
    REP=$(mktemp); trap 'rm -f "$REP"' EXIT
    if [ "$MODE" = staged ]; then
        gitleaks protect --staged --no-banner --redact "${CFG[@]+"${CFG[@]}"}" \
            --report-format json --report-path "$REP" >/dev/null 2>&1; GL_RC=$?
    elif [ "$BASE" = "$EMPTY_TREE" ]; then
        gitleaks detect --no-banner --redact "${CFG[@]+"${CFG[@]}"}" --log-opts="$TIP" \
            --report-format json --report-path "$REP" >/dev/null 2>&1; GL_RC=$?
    else
        gitleaks detect --no-banner --redact "${CFG[@]+"${CFG[@]}"}" --log-opts="$BASE..$TIP" \
            --report-format json --report-path "$REP" >/dev/null 2>&1; GL_RC=$?
    fi
    # 0 = clean, 1 = leaks found; anything else is a gitleaks error -> fail closed
    if [ "${GL_RC:-0}" -gt 1 ]; then
        echo "secret-guard: gitleaks failed (exit $GL_RC) - refusing rather than skipping"; exit 1
    fi
    if [ "${GL_RC:-0}" -eq 1 ] && [ ! -s "$REP" ]; then
        echo "secret-guard: gitleaks reported leaks but wrote no report - refusing"; exit 1
    fi
    if [ -s "$REP" ]; then
        perl -MJSON::PP -0777 -e 'decode_json(<STDIN> || "[]")' < "$REP" 2>/dev/null \
            || { echo "secret-guard: cannot parse gitleaks report - refusing"; exit 1; }
        while IFS=$'\t' read -r f rule line; do
            [ -n "$f" ] || continue
            hit "$f" "gitleaks rule $rule" "$line"
        done < <(perl -MJSON::PP -0777 -ne 'my %s; for (@{ decode_json($_ || "[]") }) {
                    my $line = $_->{StartLine} || 0;
                    my $k = "$_->{File}\t$_->{RuleID}\t$line";
                    print "$k\n" unless $s{$k}++ }' "$REP" 2>/dev/null)
    fi
fi

# --- Python security check (Code Guard, Dec 16 2026) ---
# script/git/py_security_scan.py reads the staged / BASE..TIP blobs of .py files
# (stdlib ast, ~0.1s). It BLOCKS only critical shell/code injection on lines this
# commit or merge adds (shell=<runtime value>, shell=True or os.system with a
# variable, eval/exec of a variable). SQL formatting, unsafe paths, pickle, etc.
# are printed as warnings. If the scanner itself fails it warns and does not block.
CODE_FAIL=0
PYSCAN="$ROOT/Comserv/script/git/py_security_scan.py"
if [ -f "$PYSCAN" ] && command -v python3 >/dev/null 2>&1; then
    if [ "$MODE" = staged ]; then PYARGS=(--staged "$ROOT"); else PYARGS=(--range "$BASE" "$TIP" "$ROOT"); fi
    PYOUT=$(PYTHONDONTWRITEBYTECODE=1 timeout 20 python3 -B "$PYSCAN" "${PYARGS[@]}" 2>&1); PY_RC=$?
    if [ -n "$PYOUT" ]; then echo "py-security: Python security check"; echo "$PYOUT"; fi
    if [ "$PY_RC" -eq 1 ]; then CODE_FAIL=1
    elif [ "$PY_RC" -ne 0 ]; then echo "py-security: check could not run (exit $PY_RC); not blocking."; fi
fi
# --- End Python security check ---

if [ "$FAIL" -ne 0 ]; then
    echo "secret-guard: refused."
    echo "  Location is each BLOCKED path above (file:line when the scanner knows a line)."
    echo "  Only one encryption key belongs in the env: the primary key for the initial DB password."
    echo "  Every other key belongs in the database, not in git."
    echo "  Do not print the secret. Do not use --no-verify."
    echo "  The git dashboard refusal includes an AI-editor link and a copyable fix prompt."
    exit 1
fi
if [ "$CODE_FAIL" -ne 0 ]; then
    echo "secret-guard: py-security refused - new critical security issue in Python code (not a secret)."
    echo "  Location is each CODE-BLOCKED line above. Fix: run commands as an argv list with shell=False,"
    echo "  never eval/exec a variable. Do not use --no-verify."
    exit 1
fi
[ "$JUNK_FAIL" -ne 0 ] && exit 1
exit 0
