#!/usr/bin/env python3
"""py_security_scan.py - fast security check for Python files (Code Guard).

Built for commit time: standard library only (ast), no network, well under a
second for a normal commit. It reads blobs from git, so it checks exactly what
is being committed, not the working copy.

    py_security_scan.py --staged [repo]            staged .py files (pre-commit / Git page commit)
    py_security_scan.py --range BASE TIP [repo]    .py files changed in BASE..TIP (merge / pre-push)
    py_security_scan.py FILE [FILE ...]            whole files on disk (weekly audit, tests)
    add --json for machine output, --quiet to print only blocking lines

Severity and what it does at commit time:
    critical  BLOCKS when the flagged line is new in this commit/merge.
              Shell or code injection: a shell decided at run time or fed a
              non-constant command (shell=isinstance(...), shell=True with a
              variable, os.system/os.popen/getoutput with a variable),
              eval()/exec() of a non-constant value.
    high      warns. SQL built with f-strings, %, + or .format() and passed to
              execute(); pickle/marshal loads; yaml.load without a safe Loader.
    medium    warns. shell=True / os.system with a constant string, paths built
              from user input (sys.argv, input(), request.*),
              tar/zip extractall without a filter, verify=False, mktemp,
              chmod 0o777, files that do not parse.
(os.environ is treated as operator config, not user input.)
Findings on lines this commit did not touch are listed as "existing" and never
block, so old code does not stop unrelated work.

Exit: 0 = nothing blocking, 1 = blocking finding, 2 = could not run.
"""
import ast
import json
import os
import re
import subprocess
import sys

SUBPROC = {'run', 'call', 'check_call', 'check_output', 'Popen'}
SHELL_ALWAYS = {('subprocess', 'getoutput'), ('subprocess', 'getstatusoutput'),
                ('os', 'system'), ('os', 'popen'), ('commands', 'getoutput'),
                ('asyncio', 'create_subprocess_shell')}
SQL_SINKS = {'execute', 'executemany', 'executescript', 'raw', 'read_sql', 'read_sql_query', 'mogrify'}
SQL_WORD = re.compile(r'\b(select|insert|update|delete|replace|create|drop|alter|where|from)\b', re.I)
SAFE_PATH_FUNCS = {'basename', 'secure_filename', 'normpath', 'realpath', 'abspath', 'resolve'}


def dotted(node):
    """'a.b.c' for Name/Attribute chains, else ''."""
    parts = []
    while isinstance(node, ast.Attribute):
        parts.append(node.attr)
        node = node.value
    if isinstance(node, ast.Name):
        parts.append(node.id)
        return '.'.join(reversed(parts))
    return ''


def is_const(node):
    """True for literals and expressions built only from literals."""
    if isinstance(node, ast.Constant):
        return True
    if isinstance(node, (ast.List, ast.Tuple)):
        return all(is_const(e) for e in node.elts)
    if isinstance(node, ast.BinOp):
        return is_const(node.left) and is_const(node.right)
    if isinstance(node, ast.JoinedStr):
        return all(isinstance(v, ast.Constant) for v in node.values)
    return False


def is_str_const(node):
    return isinstance(node, ast.Constant) and isinstance(node.value, (str, bytes))


def built_string(node):
    """A string assembled at run time: f-string with fields, '..' % x, '..' + x, '..'.format(x)."""
    if isinstance(node, ast.JoinedStr):
        return any(isinstance(v, ast.FormattedValue) for v in node.values)
    if isinstance(node, ast.BinOp) and isinstance(node.op, (ast.Mod, ast.Add)):
        if is_const(node):
            return False
        return is_str_const(node.left) or is_str_const(node.right) or built_string(node.left) or built_string(node.right)
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == 'format':
        return is_str_const(node.func.value) and bool(node.args or node.keywords)
    return False


def str_text(node):
    if is_str_const(node):
        return node.value if isinstance(node.value, str) else ''
    if isinstance(node, ast.JoinedStr):
        return ''.join(v.value for v in node.values if isinstance(v, ast.Constant) and isinstance(v.value, str))
    if isinstance(node, ast.BinOp):
        return str_text(node.left) + ' ' + str_text(node.right)
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
        return str_text(node.func.value)
    return ''


def user_input(node):
    """Does this expression read something a caller controls?"""
    for n in ast.walk(node):
        d = dotted(n.func) if isinstance(n, ast.Call) else dotted(n)
        # os.environ is operator config, not caller input, so it is not listed.
        if d in ('input', 'sys.argv') or d.startswith('sys.argv'):
            return True
        if d.startswith('request.') or d == 'request':
            return True
    return False


def sanitized(node):
    for n in ast.walk(node):
        if isinstance(n, ast.Call):
            d = dotted(n.func)
            if d.split('.')[-1] in SAFE_PATH_FUNCS:
                return True
    return False


class Scan(ast.NodeVisitor):
    def __init__(self):
        self.found = []
        self.aliases = {}   # local name -> module or 'module.func'

    def add(self, node, sev, rule, msg):
        self.found.append({'line': getattr(node, 'lineno', 0),
                           'end': getattr(node, 'end_lineno', None) or getattr(node, 'lineno', 0),
                           'severity': sev, 'rule': rule, 'message': msg})

    def visit_Import(self, node):
        # `import subprocess as sp` / `import os as o`. visit_ImportFrom does not see these.
        for a in node.names:
            self.aliases[a.asname or a.name] = a.name
        self.generic_visit(node)

    def visit_ImportFrom(self, node):
        for a in node.names:
            self.aliases[a.asname or a.name] = '%s.%s' % (node.module or '', a.name)
        self.generic_visit(node)

    def name_of(self, func):
        d = dotted(func)
        head = d.split('.')[0]
        if head in self.aliases:
            d = self.aliases[head] + d[len(head):]
        return d

    def visit_Call(self, node):
        d = self.name_of(node.func)
        parts = tuple(d.split('.'))
        kw = {k.arg: k.value for k in node.keywords if k.arg}
        first = node.args[0] if node.args else kw.get('args') or kw.get('cmd') or kw.get('command')
        last2 = parts[-2:] if len(parts) >= 2 else ('',) + parts

        # --- shell / command injection
        if last2 in SHELL_ALWAYS:
            if first is not None and not is_const(first):
                self.add(node, 'critical', 'shell-injection',
                         '%s() runs a non-constant command through the shell; use subprocess.run([argv...]) without a shell' % d)
            else:
                self.add(node, 'medium', 'shell-call',
                         '%s() uses a shell; prefer subprocess.run([argv...])' % d)
        elif parts[0] == 'subprocess' and parts[-1] in SUBPROC and 'shell' in kw:
            sh = kw['shell']
            if isinstance(sh, ast.Constant) and sh.value in (False, None, 0):
                pass
            elif isinstance(sh, ast.Constant) and sh.value:
                if first is not None and is_const(first):
                    self.add(node, 'medium', 'shell-true-const',
                             'shell=True with a constant command; pass an argv list instead')
                else:
                    self.add(node, 'critical', 'shell-injection',
                             'shell=True with a non-constant command (CWE-78); pass an argv list and drop shell=True')
            else:
                self.add(node, 'critical', 'shell-injection',
                         'shell= is decided at run time (e.g. shell=isinstance(...)); any string command then runs in a shell (CWE-78). Use shell=False and argv lists')

        # --- code injection
        if d in ('eval', 'exec', 'builtins.eval', 'builtins.exec') and node.args and not is_const(node.args[0]):
            self.add(node, 'critical', 'code-injection',
                     '%s() of a non-constant value runs arbitrary code; use ast.literal_eval or json' % d)

        # --- unsafe deserialisation
        if last2 in (('pickle', 'loads'), ('pickle', 'load'), ('marshal', 'loads'), ('dill', 'loads'), ('yaml', 'unsafe_load')):
            self.add(node, 'high', 'unsafe-deserialize', '%s() can run code from the data; only use on data you wrote' % d)
        if last2 == ('yaml', 'load'):
            loader = kw.get('Loader') or (node.args[1] if len(node.args) > 1 else None)
            if loader is None or 'Safe' not in dotted(loader):
                self.add(node, 'high', 'unsafe-deserialize', 'yaml.load without SafeLoader; use yaml.safe_load')

        # --- SQL built by string formatting
        if isinstance(node.func, ast.Attribute) and node.func.attr in SQL_SINKS and first is not None:
            if built_string(first) and SQL_WORD.search(str_text(first) or 'select'):
                self.add(node, 'high', 'sql-format',
                         'SQL built with string formatting passed to %s(); use placeholders and a params tuple (CWE-89)' % node.func.attr)

        # --- unsafe paths from user input
        if d in ('os.path.join', 'open', 'io.open', 'pathlib.Path', 'Path', 'shutil.rmtree', 'os.remove', 'os.unlink',
                 'send_file', 'flask.send_file', 'FileResponse'):
            args = list(node.args) + [k.value for k in node.keywords]
            if any(user_input(a) and not sanitized(a) for a in args):
                self.add(node, 'medium', 'path-from-input',
                         '%s() uses a path from user input without basename/realpath checks (CWE-22)' % d)
        meth = node.func.attr if isinstance(node.func, ast.Attribute) else ''
        if meth == 'extractall' and 'filter' not in kw and 'members' not in kw:
            self.add(node, 'medium', 'archive-extract', 'extractall() without filter=/members= can write outside the target dir (CWE-22)')

        # --- misc
        if kw.get('verify') is not None and isinstance(kw['verify'], ast.Constant) and kw['verify'].value is False:
            self.add(node, 'medium', 'tls-verify-off', 'verify=False turns off TLS certificate checks')
        if last2 == ('tempfile', 'mktemp'):
            self.add(node, 'medium', 'insecure-temp', 'tempfile.mktemp is racy; use mkstemp/NamedTemporaryFile')
        if last2 == ('os', 'chmod') and len(node.args) > 1 and isinstance(node.args[1], ast.Constant) \
                and isinstance(node.args[1].value, int) and node.args[1].value & 0o002:
            self.add(node, 'medium', 'world-writable', 'chmod makes the file world-writable')
        self.generic_visit(node)


def scan_source(text, path='<src>'):
    try:
        tree = ast.parse(text, filename=path)
    except SyntaxError as e:
        return [{'line': e.lineno or 0, 'end': e.lineno or 0, 'severity': 'medium', 'rule': 'parse-error',
                 'message': 'file does not parse: %s' % (e.msg,)}]
    s = Scan()
    s.visit(tree)
    return sorted(s.found, key=lambda f: (f['line'], f['rule']))


def git(args, cwd):
    # core.quotepath (default on) quotes paths that contain spaces or non-ASCII.
    # A quoted name is not a blob path, so cat-file fails, main() returns 2, and
    # the commit hook treats exit 2 as "could not run" and does not block.
    p = subprocess.run(['git', '-c', 'core.quotepath=off'] + args, cwd=cwd, capture_output=True, timeout=60, shell=False)
    if p.returncode != 0:
        raise RuntimeError('git %s failed: %s' % (args[0], p.stderr.decode('utf-8', 'replace').strip()[:200]))
    return p.stdout


HUNK = re.compile(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@')


def added_lines(diff_args, cwd):
    """{path: set(new line numbers)} for .py files, from a -U0 diff."""
    out = git(['diff', '-U0', '--no-color', '--no-ext-diff', '--diff-filter=ACMR'] + diff_args + ['--', '*.py'], cwd)
    res, cur = {}, None
    for raw in out.decode('utf-8', 'replace').splitlines():
        if raw.startswith('+++ '):
            p = raw[4:]
            cur = p[2:] if p.startswith('b/') else None
            if cur:
                res.setdefault(cur, set())
        elif cur and raw.startswith('@@'):
            m = HUNK.match(raw)
            if m:
                start, n = int(m.group(1)), int(m.group(2) if m.group(2) is not None else 1)
                res[cur].update(range(start, start + n))
    return res


def main(argv):
    as_json = '--json' in argv
    quiet = '--quiet' in argv
    argv = [a for a in argv if a not in ('--json', '--quiet')]
    results = []   # (path, finding, new)
    try:
        if argv and argv[0] in ('--staged', '--range'):
            if argv[0] == '--staged':
                repo = argv[1] if len(argv) > 1 else '.'
                diff_args, blob = ['--cached'], ':%s'
            else:
                if len(argv) < 3:
                    print('py-security: --range needs BASE TIP'); return 2
                base, tip = argv[1], argv[2]
                repo = argv[3] if len(argv) > 3 else '.'
                diff_args, blob = [base, tip], tip + ':%s'
            root = git(['rev-parse', '--show-toplevel'], repo).decode().strip()
            for path, lines in sorted(added_lines(diff_args, root).items()):
                text = git(['cat-file', 'blob', blob % path], root).decode('utf-8', 'replace')
                for f in scan_source(text, path):
                    new = any(l in lines for l in range(f['line'], f['end'] + 1))
                    results.append((path, f, new))
        else:
            for path in argv:
                with open(path, encoding='utf-8', errors='replace') as fh:
                    for f in scan_source(fh.read(), path):
                        results.append((path, f, True))
    except Exception as e:   # harness problem: report, let the caller decide
        print('py-security: could not run: %s' % e)
        return 2

    block = [(p, f) for p, f, new in results if new and f['severity'] == 'critical']
    if as_json:
        print(json.dumps([dict(f, file=p, new=new, blocking=(new and f['severity'] == 'critical'))
                          for p, f, new in results], indent=1))
    else:
        for p, f, new in results:
            if f['severity'] == 'critical' and new:
                print('  CODE-BLOCKED: %s:%d - [critical %s] %s' % (p, f['line'], f['rule'], f['message']))
            elif not quiet:
                print('  %s: %s:%d - [%s %s] %s' % ('WARN' if new else 'existing', p, f['line'],
                                                    f['severity'], f['rule'], f['message']))
    return 1 if block else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
