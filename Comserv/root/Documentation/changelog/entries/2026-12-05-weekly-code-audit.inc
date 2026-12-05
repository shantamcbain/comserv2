<div id="2026-12-05-weekly-code-audit" class="cl-entry">
<h3>2026-12-05 — Weekly code audit: old-code risk, deploy blocking, gate gaps, size debt</h3>
<p class="doc-body"><strong>What.</strong> Added the recurring code audit the safe-deploy gate depends on: a
deterministic scanner (auth guard, <code>perl -c</code>, gitleaks triaged against live credential hashes,
<code>cpan-audit</code>, <strong>duplicate-sub detection</strong>, <code>system_log</code> reconciliation,
file-size analysis), a per-file coverage
state so review spreads across weeks, a two-model review pass over a shared candidate set, and a register
that answers four questions per finding: <em>is it new or old, does it block a deploy, why did the commit
cycle miss it, and does the file need splitting</em>. The admin view is <code>/admin/code_audit</code>; the
detail itself is deliberately stored <strong>outside every worktree</strong> at
<code>~/.comserv/codeguard/register/</code> (0700 directory, 0600 files) and is never committed.</p>
<p class="doc-body"><strong>Why.</strong> Closed todos were being mistaken for fixed code, and the risk turned
out to be entirely old: all 25 verified findings blame to commits between 99 and 631 days ago, median 268
days, with zero regressions from the last fortnight. Meanwhile the commit gate the docs describe does not run
at all in a worktree (no hooks installed), and <code>script/test_gate.sh</code> checks tests plus the mere
<em>existence</em> of an auth guard — nothing about injection sinks, CSRF, template escaping, token
generation, file size or dependency CVEs. The register therefore reports the gap as a first-class section:
per finding class, the rule that would have caught it and how many findings that rule set would cover.
Exploit detail in git is itself a liability, hence the off-repo store and the register being reachable only
through an admin action.</p>
<p class="doc-body"><strong>First-run outcome.</strong> Deploy status <strong>BLOCKED</strong> with 8 blocking
findings. One P1: <code>SchemaComparison</code> <code>remove_field_from_table</code> is reachable by any
logged-in account (its controller <code>begin()</code> only tests <code>$username ne 'Guest'</code>) and runs
<code>ALTER TABLE ... DROP COLUMN</code> on request-supplied identifiers — 246 days old. Seven further
blocking P2 (LAN-only <code>/api/db/apply_grants</code> with interpolated passwords, reset and API tokens from
<code>rand()</code>, an unthrottled 6-digit setup code, and three XSS sites including one any ticket sender can
store in the staff console). 90 files exceed the size thresholds and hold 22 of the findings; the P1 lives in
one of them. The duplicate-sub sweep over all 717 modules found no real duplicate and no sub defined twice
across files, but 19 subroutines exist as byte-identical copies in different packages - including
<code>_is_admin</code> in five controllers and <code>_require_login</code> in two - so an authorization fix
applied to one copy leaves the others unchanged.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/script/git/weekly_code_audit.py</code>,
<code>Comserv/script/git/audit_candidates.py</code>, <code>Comserv/script/git/audit_brief.py</code>,
<code>Comserv/lib/Comserv/Controller/Admin/CodeAudit.pm</code>,
<code>Comserv/root/admin/code_audit/index.tt</code>,
<code>Comserv/root/Navigation/admintopmenu.tt</code>, <code>Comserv/root/admin/index.tt</code> (nav entries).
Register data lives outside the tree: <code>~/.comserv/codeguard/register/latest.json</code>.
Todos: parent #2947 (recurring), run #2948, storage/lineage work #2960, findings #2951–#2956, #2958.
Scheduled: <code>codeguard-daily-audit-slice</code> (daily 02:30 PT, deterministic only) and
<code>codeguard-weekly-two-model-audit</code> (Sundays 02:00 PT).</p>
</div>
