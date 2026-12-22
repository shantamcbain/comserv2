#!/usr/bin/env python3
"""candidates.py - deterministic candidate-site extractor for the weekly code audit.

Emits JSONL: {area, rule, file, line, code} for every site a human reviewer would
want to look at.  The two audit models judge THESE sites (same input = comparable
output) instead of re-reading 300k lines and inventing different scopes.
"""
import json, os, re, sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else '/home/shanta/.comserv/worktrees/codeguard/Comserv/Comserv'
OUT = sys.argv[2] if len(sys.argv) > 2 else '/tmp/candidates.jsonl'

RULES = [
    # ---- injection -------------------------------------------------------
    ('injection', 'sql-interp-search', r'->search(?:_rs)?\s*\(\s*(?:["\']|q[qw]?\s*[\(\{/]).*\$(?!self|\s*\{)'),
    ('injection', 'sql-interp-literals', r'->search(?:_rs)?\s*\(\s*\{[^}]*=>\s*"(?:[^"]*\$[a-zA-Z_])'),
    ('injection', 'sql-dbh-do', r'(?:dbh->do|dbh->prepare|->storage->dbh->do)\s*\(\s*(?:"|\')[^"\']*\$'),
    ('injection', 'sql-selectall-array', r'selectall_(?:array|hashref)\s*\(\s*"(?:[^"]*\$[a-zA-Z_])'),
    ('injection', 'shell-system-var', r'\bsystem\s*\(\s*(?:"|\')[^"\']*\$'),
    ('injection', 'shell-backtick', r'`[^`]*\$[a-zA-Z_][^`]*`'),
    ('injection', 'shell-qx', r'\bqx\s*[\(\{/][^)\}/]*\$'),
    ('injection', 'open-pipe', r'\bopen\s*\(\s*(?:my\s+)?\$?[a-zA-Z_]*\s*,\s*["\']\|?[^"\']*\$'),
    ('injection', 'eval-string', r'\beval\s+(?:"|\'|\$)', ),
    # ---- path traversal / file access ------------------------------------
    ('traversal', 'params-to-path', r'(?:params->\{|param\(\s*[\'"])[a-zA-Z_]*(?:path|file|dir|filename)[a-zA-Z_]*(?:\}|\')[^\n]*?(?:open|-e\s|\-r\s|serve_static|read_file|slurp)'),
    ('traversal', 'path-join-param', r'(?:catfile|catdir|File::Spec|"\.\/)[^\n]*params->\{'),
    ('traversal', 'open-var', r'\bopen\s*\(\s*my\s+\$\w+\s*,\s*["\']<["\']?\s*,\s*\$\w+'),
    # ---- uploads / filesystem -------------------------------------------
    ('upload', 'upload-no-size-check', r'->upload\b'),
    ('upload', 'chmod-world', r'chmod\s*\(?\s*0?7[0-7]{2}'),
    ('upload', 'unlink-param', r'\bunlink\s*[\(\s][^\n]*params->'),
    # ---- error handling --------------------------------------------------
    ('errors', 'eval-no-error-log', r'\beval\s*\{'),
    ('errors', 'silent-catch', r'catch\s*\{[^}]{0,80}\}'),
    ('errors', 'die-raw-param', r'\bdie\s+"?\$c->req->params'),
    # ---- output encoding / xss ------------------------------------------
    ('xss', 'tt-no-filter', r'\[%\s*\$\w+(?:\.\w+)*\s*%\](?!\s*<)'),
    ('xss', 'js-innerhtml', r'\.innerHTML\s*=\s*[^;]{0,80}(?:\+|params|val\(|value)'),
    ('xss', 'js-document-write', r'document\.write\s*\('),
    ('xss', 'tt-none-filter', r'\|\s*none\b'),
    ('injection', 'sql-interp-search2', r'->search(?:_rs)?\s*\(\s*"[^"]*\$'),
    ('injection', 'sql-bind-missing', r'(?:prepare|do)\s*\(\s*"[^"]*(?:LIKE|=)\s*\'?\$'),
    ('traversal', 'params-path-loose', r'params?->\{\s*[\'"][a-zA-Z_]*(?:path|file|dir|name)[a-zA-Z_]*[\'"]\s*\}'),
    ('xss', 'tt-err-var', r'\[%\s*(?:error|message|msg|flash|params\.|c\.req)[^\]]*%\](?!\s*<)'),
    # ---- auth ------------------------------------------------------------
    ('auth', 'session-user-no-check', r'\$c->session->\{user_id\}'),
    ('auth', 'todo-id-param', r'(?:record_id|todo_id)\s*=>\s*\$c->req->params'),
    # ---- crypto / secrets ------------------------------------------------
    ('crypto', 'md5-sha1', r'\b(?:md5_hex|sha1_hex|Digest::MD5|Digest::SHA1)\b'),
    ('crypto', 'rand-not-secure', r'\brand\s*\(|srand\b'),
    ('crypto', 'hardcoded-key', r'(?:secret|password|api_key|token)\s*=>\s*[\'"][A-Za-z0-9_\-\.]{12,}[\'"]'),
]

COMPILED = [(area, rule, re.compile(rx)) for area, rule, rx in RULES]

exts = {'.pm': 'perl', '.tt': 'tt', '.js': 'js', '.pl': 'perl', '.sh': 'sh'}
skip_dirs = {'local', 'node_modules', '.git', 'blib', 'tmp', 'attachments', 'uploads'}

n = 0
with open(OUT, 'w') as fh:
    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in skip_dirs]
        for fn in filenames:
            ext = os.path.splitext(fn)[1]
            if ext not in exts:
                continue
            path = os.path.join(dirpath, fn)
            rel = os.path.relpath(path, ROOT)
            try:
                lines = open(path, encoding='utf-8', errors='replace').read().splitlines()
            except Exception:
                continue
            for i, line in enumerate(lines, 1):
                if len(line) > 400:
                    continue
                for area, rule, rx in COMPILED:
                    for m in rx.finditer(line):
                        fh.write(json.dumps({
                            'area': area, 'rule': rule, 'file': rel, 'line': i,
                            'code': line.strip()[:300],
                        }) + '\n')
                        n += 1
print(f'wrote {n} candidates -> {OUT}')
