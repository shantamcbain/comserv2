#!/usr/bin/env python3
"""weekly_code_audit.py - the deterministic half of the Comserv weekly code audit.

Runs the cheap, reproducible checks that need no LLM, writes a JSON report and
maintains an audit-state file so coverage is spread across the week instead of
piling onto the audit day.

    python3 script/git/weekly_code_audit.py                 # full deterministic pass
    python3 script/git/weekly_code_audit.py --changed       # only files changed since the state was written
    python3 script/git/weekly_code_audit.py --slice 40      # 40 never-audited files (the off-hours job)
    python3 script/git/weekly_code_audit.py --no-tests      # skip the test gate
    python3 script/git/weekly_code_audit.py --json-only     # machine output, no summary

Exit codes: 0 = no P1, 1 = P1 finding present, 2 = harness problem.

State file: ~/.comserv/codeguard/audit_state.json
    {"files": {"lib/...": {"sha1": "...", "audited_at": "...", "findings": [...]}},
     "runs": [{"at": "...", "mode": "...", "counts": {...}}]}
Nothing here writes to the database or the repo, and it never starts or stops a
server. Read-only by construction.
"""
import argparse
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time

HOME = os.path.expanduser('~')
APP = os.path.join(HOME, '.comserv/worktrees/codeguard/Comserv/Comserv')
STATE_DIR = os.path.join(HOME, '.comserv/codeguard')
STATE = os.path.join(STATE_DIR, 'audit_state.json')
REPORT_DIR = os.path.join(STATE_DIR, 'reports')
SECRETS_GLOB = os.path.join(HOME, '.comserv/secrets/**/*.json')

# Files that are worth auditing first: the request surface and the dangerous sinks.
PRIORITY = ('lib/Comserv/Controller/', 'lib/Comserv/Util/', 'lib/Comserv/Model/',
            'script/git/', 'script/deploy', 'root/static/js/')
SKIP_DIRS = {'local', 'node_modules', '.git', 'blib', 'tmp', 'attachments', 'uploads'}
AUDIT_EXT = ('.pm', '.pl', '.tt', '.js', '.sh')


def run(cmd, cwd=APP, timeout=600):
    try:
        p = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, shell=isinstance(cmd, str))
        return p.returncode, (p.stdout or '') + (p.stderr or '')
    except subprocess.TimeoutExpired:
        return 124, f'TIMEOUT after {timeout}s: {cmd}'


def sha1(path):
    h = hashlib.sha1()
    with open(path, 'rb') as fh:
        for chunk in iter(lambda: fh.read(65536), b''):
            h.update(chunk)
    return h.hexdigest()


def load_state():
    try:
        return json.load(open(STATE))
    except Exception:
        return {'files': {}, 'runs': []}


def save_state(state):
    os.makedirs(STATE_DIR, exist_ok=True)
    tmp = STATE + '.tmp'
    json.dump(state, open(tmp, 'w'), indent=1)
    os.replace(tmp, STATE)


def tracked_files():
    rc, out = run(['git', 'ls-files'], cwd=os.path.dirname(APP))
    return set(out.splitlines())


# --------------------------------------------------------------------------- checks
def check_auth_guard():
    rc, out = run(['perl', 'script/git/auth_guard_check.pl', '--all', '--min=high', '--json'], timeout=300)
    try:
        data = json.loads(out[out.index('[') if '[' in out else out.index('{'):])
    except Exception:
        return {'ok': rc == 0, 'raw': out[-1500:], 'findings': []}
    findings = data if isinstance(data, list) else data.get('findings', [])
    out_f = [{'id': 'auth-guard-%s' % i, 'severity': 'P2' if (f.get('severity') or '') == 'critical' else 'P3',
              'cwe': 'CWE-862', 'file': f.get('file'), 'line': f.get('line'),
              'symptom': 'action %s has no auth guard of the kind its siblings use' % f.get('action'),
              'source': 'auth_guard_check.pl'} for i, f in enumerate(findings)]
    return {'ok': rc == 0, 'count': len(out_f), 'findings': out_f}


def check_perl_c(paths):
    bad = []
    for rel in paths:
        f = os.path.join(APP, rel)
        if not os.path.exists(f):
            continue
        rc, out = run(['perl', '-c', '-I', 'lib', '-I', 'local/lib/perl5', f], timeout=90)
        if 'syntax OK' not in out:
            bad.append({'id': 'perl-c-%s' % rel, 'severity': 'P1', 'cwe': 'CWE-000',
                        'file': rel, 'line': 0, 'symptom': 'does not compile: ' + out.strip()[-300:],
                        'source': 'perl -c'})
    return {'ok': not bad, 'count': len(bad), 'findings': bad}


def _live_cred_hashes():
    live = {}

    def walk(o, f):
        if isinstance(o, dict):
            for k, v in o.items():
                if isinstance(v, str) and re.search(r'pass|secret|key|token', str(k), re.I) and len(v) >= 6:
                    live[hashlib.sha256(v.encode()).hexdigest()[:16]] = f'{os.path.basename(f)}:{k}'
                else:
                    walk(v, f)
        elif isinstance(o, list):
            for x in o:
                walk(x, f)

    for f in glob.glob(SECRETS_GLOB, recursive=True):
        try:
            walk(json.load(open(f)), f)
        except Exception:
            pass
    return live


def check_secrets():
    """gitleaks over the working tree, then keep only tracked files whose value
    matches a LIVE credential. A doc example is noise; a live key is P1."""
    rep = os.path.join(REPORT_DIR, 'gitleaks.json')
    os.makedirs(REPORT_DIR, exist_ok=True)
    run(['gitleaks', 'detect', '--source', os.path.dirname(APP), '--no-git', '--redact',
         '--report-format', 'json', '--report-path', rep, '-v'], timeout=900)
    try:
        hits = json.load(open(rep))
    except Exception:
        return {'ok': False, 'count': 0, 'findings': [], 'error': 'gitleaks produced no report'}
    tracked = tracked_files()
    live = _live_cred_hashes()
    out = []
    for h in hits:
        if h.get('File') not in tracked:
            continue
        val = (h.get('Secret') or '').strip()
        digest = hashlib.sha256(val.encode()).hexdigest()[:16]
        if digest in live:
            out.append({'id': 'secret-%s-%s' % (h['File'], h.get('StartLine')), 'severity': 'P1',
                        'cwe': 'CWE-798', 'file': h['File'], 'line': h.get('StartLine'),
                        'symptom': 'a value committed in git matches the live credential %s' % live[digest],
                        'source': 'gitleaks+livehash'})
    return {'ok': not out, 'count': len(out), 'findings': out,
            'noise': len([h for h in hits if h.get('File') in tracked]) - len(out)}


def check_cpan():
    rep = os.path.join(REPORT_DIR, 'cpan_audit_installed.json')
    os.makedirs(REPORT_DIR, exist_ok=True)
    run('cpan-audit installed --json > ' + rep, timeout=900)
    try:
        b = json.load(open(rep))
    except Exception:
        return {'ok': False, 'count': 0, 'findings': [], 'error': 'cpan-audit produced no report'}
    out = []
    for name, info in (b.get('dists') or {}).items():
        for a in (info.get('advisories') or []):
            sev = (a.get('severity') or '').lower()
            out.append({'id': 'cpan-%s' % a.get('id'), 'severity': 'P2' if sev in ('critical', 'high') else 'P3',
                        'cwe': 'CWE-1104', 'file': 'cpanfile', 'line': 0,
                        'symptom': '%s %s: %s' % (name, info.get('version'), (a.get('title') or a.get('id'))[:120]),
                        'source': 'cpan-audit'})
    return {'ok': True, 'count': len(out), 'findings': out}


def check_tests():
    rc, out = run(['bash', 'script/test_gate.sh'], timeout=1200)
    tail = out.strip().splitlines()[-3:]
    return {'ok': rc == 0, 'exit': rc, 'tail': tail}


def db_query(sql, db='ency'):
    cred = os.path.join(HOME, '.comserv/secrets/dbi/db_production_mysql.json')
    try:
        c = json.load(open(cred))['db_production_mysql']
    except Exception:
        return None
    env = dict(os.environ, MYSQL_PWD=c['password'])
    p = subprocess.run(['mysql', '-h', c['host'], '-P', str(c['port']), '-u', c['username'], db,
                        '-N', '-B', '-e', sql], capture_output=True, text=True, env=env, timeout=180)
    return p.stdout if p.returncode == 0 else None


def check_error_reconciliation(days=90):
    """The 'was it actually fixed?' leg: every distinct error signature in
    system_log, cross-checked against the last commit date of the file that
    raised it and against the [Error] todo that tracks it."""
    sql = ("SELECT file, line, subroutine, LEFT(REPLACE(REPLACE(message,CHAR(10),' '),CHAR(9),' '),160),"
           "MIN(timestamp), MAX(timestamp), SUM(occurrence_count) FROM system_log "
           "WHERE level IN ('error','critical','fatal') AND timestamp > NOW() - INTERVAL %d DAY "
           "GROUP BY file, line, subroutine, LEFT(message,120) ORDER BY SUM(occurrence_count) DESC") % days
    out = db_query(sql)
    if out is None:
        return {'ok': False, 'error': 'no DB access', 'findings': []}
    ENV = re.compile(r'429|rate.?limit|no longer available|HTTP failure: 404|No AI model is available|'
                     r'circuit_open|all_exhausted|auth_failed|login expired|caps MISSING|uncommitted_on_main|'
                     r'Your local changes|would be overwritten|upstream_provider|timed out', re.I)
    res = []
    for row in out.splitlines():
        p = row.split('\t')
        if len(p) < 7:
            continue
        rel = re.sub(r'^.*?/(?:script/\.\./)?(lib/Comserv/.*)$', r'\1', p[0])
        rc, lc = run(['git', 'log', '-1', '--format=%ad', '--date=short', '--', 'Comserv/' + rel],
                     cwd=os.path.dirname(APP), timeout=60)
        last_commit = lc.strip()
        last_err = p[5][:10]
        if ENV.search(p[3]):
            state = 'ENV/RECURRING'
        elif last_commit and last_err <= last_commit:
            state = 'FIXED-SINCE-COMMIT'
        else:
            state = 'LIVE-CODE'
        res.append({'file': rel, 'line': int(p[1]), 'sub': p[2], 'msg': p[3][:160],
                    'first': p[4], 'last': p[5], 'occ': int(p[6]),
                    'last_commit': last_commit, 'state': state})
    live = [r for r in res if r['state'] == 'LIVE-CODE']
    findings = [{'id': 'err-%s-%s' % (r['file'], r['line']), 'severity': 'P2', 'cwe': 'CWE-391',
                 'file': r['file'], 'line': r['line'],
                 'symptom': 'error still firing after the file last changed (%dx, last %s): %s'
                            % (r['occ'], r['last'], r['msg'][:120]),
                 'source': 'system_log'} for r in live]
    return {'ok': True, 'signatures': len(res), 'live': len(live), 'findings': findings, 'detail': res}


# --------------------------------------------------------------------------- coverage
def audit_candidates(state, mode, limit, for_model=False):
    """Which files still need a look? Never-audited and changed-since-audited first,
    high-risk directories ahead of the rest, so the weekly run is a top-up and not
    a full sweep.

    Two separate bookkeeping fields, deliberately:
      scanned_sha1  - the deterministic scanners have seen this content
      audited_sha1  - a model pass has actually reviewed this content
    The nightly slice only sets the first, so it can never drain the queue the
    weekly model pass reads."""
    from_field = 'audited_sha1' if for_model else 'scanned_sha1'
    files = []
    for dirpath, dirnames, filenames in os.walk(APP):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in filenames:
            if not fn.endswith(AUDIT_EXT):
                continue
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, APP)
            files.append(rel)
    seen = state.setdefault('files', {})
    todo = []
    for rel in files:
        h = sha1(os.path.join(APP, rel))
        prev = seen.get(rel)
        if prev and prev.get(from_field) == h:
            continue
        pri = 0 if rel.startswith(PRIORITY) else 1
        todo.append((pri, rel, h))
    todo.sort()
    if mode == 'changed':
        rc, out = run(['git', 'diff', '--name-only', 'HEAD~1', 'HEAD'], cwd=os.path.dirname(APP))
        changed = set(out.splitlines())
        todo = [t for t in todo if ('Comserv/' + t[1]) in changed]
    if limit:
        todo = todo[:limit]
    return todo


SUBPAT = re.compile(r'^sub\s+(\w+)')
PKGPAT = re.compile(r'^\s*package\s+([\w:]+)\s*;')


def _iter_subs(path):
    """(package, name, start_line, body) for every sub in a .pm, in file order.

    The package is captured when the sub STARTS, not when it is flushed - one file can hold
    several packages, and attributing a sub to the package that follows it invents duplicates.
    """
    pkg = None
    out, cur, buf, start, cur_pkg = [], None, [], 0, None
    with open(path, errors='replace') as fh:
        for i, l in enumerate(fh, 1):
            m = PKGPAT.match(l)
            if m:
                pkg = m.group(1)
            m = SUBPAT.match(l)
            if m:
                if cur:
                    out.append((cur_pkg, cur, start, '\n'.join(buf)))
                cur, buf, start, cur_pkg = m.group(1), [l], i, pkg
            elif cur:
                buf.append(l)
    if cur:
        out.append((cur_pkg, cur, start, '\n'.join(buf)))
    return out


def _norm(body):
    return re.sub(r'\s+', ' ', body).strip()


def check_duplicate_subs(root=None):
    """Duplicate sub declarations, the class of bug nothing else here would catch.

    Perl silently keeps the LAST definition in a file and, when one package is spread over
    two files, whichever file loads last. So a duplicated sub is not a style problem: the
    code that runs is not necessarily the code a reader is looking at.
    """
    findings, cross = [], []
    base = root or os.path.join(APP, 'lib')
    files = []
    for dp, dn, fn in os.walk(base):
        dn[:] = [d for d in dn if d not in ('.git',)]
        files += [os.path.join(dp, n) for n in fn if n.endswith('.pm')]

    per_pkg, bodies, pkg_files = {}, {}, {}
    same_file = cross_file = 0
    for p in sorted(files):
        rel = os.path.relpath(p, APP if not root else base)
        seen = {}
        for pkg, name, line, body in _iter_subs(p):
            key = (pkg or '?', name)
            seen.setdefault(key, []).append((line, body))
            per_pkg.setdefault(key, []).append((rel, line, body))
            bodies.setdefault(_norm(body), []).append((pkg or '?', name, rel, line))
            pkg_files.setdefault(pkg or '?', set()).add(rel)
        for (pkg, name), occ in seen.items():
            if len(occ) < 2:
                continue
            identical = len({_norm(b) for _, b in occ}) == 1
            same_file += 1
            findings.append(dict(
                severity='P4' if identical else 'P3',
                file=rel, line=occ[-1][0],
                symptom='sub %s is declared %d times in this file' % (name, len(occ)),
                evidence='; '.join('line %d' % l for l, _ in occ)
                         + (' (identical bodies)' if identical else ' - different bodies, the last one wins'),
                fix='Delete the dead definition(s). If both implementations are wanted, split the '
                    'class or give the second one a name of its own.'))

    for (pkg, name), occ in sorted(per_pkg.items()):
        fs = sorted({r for r, _, _ in occ})
        if len(fs) > 1:
            cross_file += 1
            findings.append(dict(
                severity='P2', file=fs[0], line=occ[0][1],
                symptom='sub %s::%s is defined in %d files of the same package' % (pkg, name, len(fs)),
                evidence=', '.join('%s:%s' % (r, l) for r, l, _ in occ),
                fix='A package belongs in one file - whichever file loads last wins. Move the sub to '
                    'one place or rename it.'))

    for norm, occ in bodies.items():
        if len(norm) < 120 or len(occ) < 2:
            continue
        if len({o[0] for o in occ}) < 2:
            continue  # same package, already reported above
        cross.append(dict(name=occ[0][1], chars=len(norm),
                          where=['%s:%s' % (o[2], o[3]) for o in occ]))
    cross.sort(key=lambda c: -c['chars'])

    split = [dict(pkg=k, files=sorted(v)) for k, v in sorted(pkg_files.items()) if len(v) > 1]

    return dict(
        packages_split=split,
        ok=not any(f['severity'] in ('P1', 'P2', 'P3') for f in findings),
        count=sum(1 for f in findings if f['severity'] in ('P1', 'P2', 'P3')),
        files=len(files), same_file=same_file, cross_file_pkg=cross_file,
        copy_paste=len(cross), copy_paste_top=cross[:10], findings=findings)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--changed', action='store_true')
    ap.add_argument('--slice', type=int, default=0, help='max files to mark for review this run')
    ap.add_argument('--no-tests', action='store_true')
    ap.add_argument('--json-only', action='store_true')
    ap.add_argument('--model-queue', action='store_true',
                    help='print (one per line) the files the model passes have NOT reviewed yet, high risk first')
    ap.add_argument('--mark-audited', metavar='FILE',
                    help='mark the files listed in FILE (one per line) as model-reviewed at their current hash')
    ap.add_argument('--deploy-check', action='store_true',
                    help='read the off-repo register and exit 1 if a deploy is blocked (0 ok, 2 no register)')
    ap.add_argument('--out', default=os.path.join(REPORT_DIR, 'weekly_code_audit.json'))
    args = ap.parse_args()

    os.makedirs(REPORT_DIR, exist_ok=True)
    state = load_state()

    if args.deploy_check:
        path = os.environ.get('COMSERV_CODE_AUDIT_REGISTER') or os.path.expanduser(
            '~/.comserv/codeguard/register/latest.json')
        if not os.path.exists(path):
            print('DEPLOY: UNKNOWN - no audit register at %s' % path)
            return 2
        doc = json.load(open(path))
        h = doc.get('headline', {})
        print('DEPLOY: %s - %s blocking, %s new, %s open, median age %sd (%s)'
              % (h.get('deploy'), h.get('blocking'), h.get('new'), h.get('open'),
                 h.get('median_age_days'), doc.get('generated')))
        for b in doc.get('deploy', {}).get('blocking', []):
            print('  BLOCK %-8s %-4s %s:%s  %s'
                  % (b.get('id'), b.get('severity'), b.get('file'), b.get('line'),
                     (b.get('because') or '')[:100]))
        return 0 if h.get('deploy') == 'OK' else 1

    if args.model_queue:
        todo = audit_candidates(state, 'full', args.slice, for_model=True)
        for pri, rel, h in todo:
            print(rel)
        print('# %d file(s) not yet model-reviewed' % len(todo), file=sys.stderr)
        return 0

    if args.mark_audited:
        n = 0
        for rel in (l.strip() for l in open(args.mark_audited) if l.strip()):
            f = os.path.join(APP, rel)
            if not os.path.exists(f):
                continue
            rec = state.setdefault('files', {}).setdefault(rel, {})
            rec['audited_sha1'] = sha1(f)
            rec['audited_at'] = time.strftime('%Y-%m-%d')
            n += 1
        save_state(state)
        print('marked %d file(s) model-reviewed' % n)
        return 0

    started = time.strftime('%Y-%m-%dT%H:%M:%S')
    mode = 'changed' if args.changed else ('slice' if args.slice else 'full')

    todo = audit_candidates(state, mode, args.slice)
    rels = [t[1] for t in todo]
    perl_targets = [r for r in rels if r.endswith(('.pm', '.pl'))]

    report = {'started': started, 'mode': mode, 'app': APP, 'checks': {}}
    report['checks']['auth_guard'] = check_auth_guard()
    report['checks']['perl_c'] = check_perl_c(perl_targets) if perl_targets else {'ok': True, 'count': 0, 'findings': []}
    report['checks']['secrets'] = check_secrets()
    report['checks']['cpan'] = check_cpan()
    report['checks']['dupe_subs'] = check_duplicate_subs()
    report['checks']['errors'] = check_error_reconciliation()
    if not args.no_tests and mode == 'full':
        report['checks']['tests'] = check_tests()

    findings = []
    for name, c in report['checks'].items():
        for f in c.get('findings', []):
            f['check'] = name
            findings.append(f)
    report['findings'] = findings
    report['counts'] = {
        'P1': sum(1 for f in findings if f['severity'] == 'P1'),
        'P2': sum(1 for f in findings if f['severity'] == 'P2'),
        'P3': sum(1 for f in findings if f['severity'] == 'P3'),
    }
    report['files_needing_review'] = rels
    report['files_pending_total'] = len(audit_candidates(state, mode, 0))

    # mark the deterministic pass as seen at the current content hash
    now = time.strftime('%Y-%m-%d')
    for pri, rel, h in todo:
        rec = state['files'].setdefault(rel, {})
        rec['scanned_sha1'] = h
        rec['scanned_at'] = now
        rec['queued_at'] = now
    state.setdefault('runs', []).append({'at': started, 'mode': mode, 'counts': report['counts'],
                                         'files': len(rels)})
    state['runs'] = state['runs'][-200:]
    save_state(state)
    json.dump(report, open(args.out, 'w'), indent=1)

    if not args.json_only:
        print('== weekly code audit (%s) %s ==' % (mode, started))
        for name, c in report['checks'].items():
            if 'count' in c:
                print('  %-12s findings=%s %s' % (name, c['count'], '' if c.get('ok', True) else '<-- REVIEW'))
            elif name == 'errors':
                print('  %-12s signatures=%s live=%s' % (name, c.get('signatures'), c.get('live')))
            elif name == 'dupe_subs':
                print('  %-12s findings=%s same_file=%s cross_file=%s copy_paste=%s'
                      % (name, c.get('count'), c.get('same_file'), c.get('cross_file_pkg'),
                         c.get('copy_paste')))
            else:
                print('  %-12s %s' % (name, c.get('exit', c.get('ok'))))
        print('  coverage: %d file(s) queued this run, %d still pending overall'
              % (len(rels), report['files_pending_total']))
        print('  report: %s' % args.out)
        if report['counts']['P1']:
            print('  !! P1 findings present - do not deploy until triaged')
    return 1 if report['counts']['P1'] else 0


if __name__ == '__main__':
    sys.exit(main())
