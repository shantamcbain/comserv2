#!/usr/bin/env python3
"""mkbrief.py <packet> <model-tag> -> writes brief text file for one audit run."""
import sys, os

W = '/home/shanta/.comserv/work/codeguard/weekly-audit/2026-12-05'
APP = '/home/shanta/.comserv/worktrees/codeguard/Comserv/Comserv'

packet, tag = sys.argv[1], sys.argv[2]
cands = open(f'{W}/{packet}.txt').read()

HEAD = f"""You are an independent security code reviewer working on Comserv2, a Perl 5 / Catalyst /
DBIx::Class / Template Toolkit web application. Read-only task.

APP ROOT (all relative paths below are from here): {APP}

TASK
Below is a numbered list of candidate sites produced by static regex sweeps.
For each candidate, decide whether it is a REAL defect or security issue.
"Real" means you can name a concrete path: which HTTP request parameter, DB row,
or stored value reaches the dangerous sink, and what an attacker (or a normal
user) gets. Open the file with read_file and read ~20 lines of context around the
line before judging. Check whether input is validated, escaped, allow-listed, or
already bound as a SQL placeholder BEFORE you call it a finding.

DO NOT report: style, naming, missing comments, "could be refactored",
theoretical issues with no reachable input path, or things you did not open.
Prefer 5 proven findings over 30 guesses.

OUTPUT CONTRACT (mandatory)
Write a JSON array to: {W}/findings/{packet}.{tag}.json
Then print the same JSON as your final message.
Array items exactly:
{{"id":"{packet}-1","severity":"P1|P2|P3|P4","cwe":"CWE-###",
  "file":"lib/Comserv/...","line":123,
  "symptom":"one sentence, what goes wrong",
  "why_real":"the concrete input path that reaches it",
  "evidence":"the exact code line, quoted, max 200 chars",
  "fix":"one sentence"}}
Severity: P1 = exploitable remotely without login, or remote code/SQL execution,
or live secret exposure. P2 = needs a logged-in low-privilege user, or data
corruption. P3 = latent/defence-in-depth/needs unusual config. P4 = hygiene.
Maximum 20 items. If nothing is real, write [].

HARD RULES
- Do not edit, create or delete any file outside the findings JSON path above.
- Do not start/stop/restart servers, do not run git, do not write to any database.
- Do not paste real secret values into your output; redact them as REDACTED.

CANDIDATES ({packet})
{cands}
"""

os.makedirs(f'{W}/findings', exist_ok=True)
out = f'{W}/briefs'
os.makedirs(out, exist_ok=True)
path = f'{out}/{packet}.{tag}.txt'
open(path, 'w').write(HEAD)
print(path, len(HEAD), 'chars')
