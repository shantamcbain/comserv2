<div id="2026-12-12-hermes-screen-and-planning-merge" class="cl-entry">
<h3>2026-12-12 — Agent Screen secure context, loopback Hermes button, planning-page merge buttons</h3>
<p class="doc-body"><strong>What.</strong> Three related fixes around the Hermes Webapp and branch merges.
(1) The planning page's <em>Branches needing attention</em> panel now renders <strong>Update from main</strong>
and <strong>Merge to main</strong> buttons that POST <code>source</code>/<code>target</code> to the existing
<code>/admin/git/merge</code> action — the same guarded merge the Git dashboard uses, not a second
implementation. (2) The Git dashboard's Hermes button keeps <code>127.0.0.1:9120</code> only when the page it
was clicked from is itself loopback, and otherwise uses the page's own scheme and host on the Hermes port —
<code>http://127.0.0.1:9120/#/&lt;chat-id&gt;</code> is right on this host and a dead tab on any other.
(3) The Agent Screen (bot screen) pane's "needs a secure connection" refusal was traced to the browser, not a
Hermes setting: the pane hashes the viewer id with <code>crypto.subtle</code>, which exists only on HTTPS or on
loopback. <code>http://workstation.local:9120</code> is neither, so the pane bailed before
<code>display.observe</code>.</p>
<p class="doc-body"><strong>Why.</strong> Merge buttons on the planning page remove a page-hop for every branch
that has drifted, and routing them through <code>/admin/git/merge</code> keeps the dirty-tree preflight,
<code>MERGE_HEAD</code> refusal and branch&rarr;main test gate in one place. For the screen: plain HTTP on a LAN
name cannot be made a secure context by configuration, so the fix had to be either a loopback origin or a
browser-level allowlist entry. Both were applied — the launch URL is now loopback, and the Firefox profile's
<code>dom.securecontext.allowlist</code> also carries <code>http://workstation.local:9120</code> and
<code>http://192.168.1.199:9120</code> so the existing URL works after a browser restart.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/root/admin/planning/_attention_panel.tt</code>,
<code>Comserv/root/static/js/planning/branch-sync.js</code>,
<code>Comserv/root/static/css/planning/daily-plan.css</code>,
<code>Comserv/root/admin/planning/DailyPlan.tt</code>,
<code>Comserv/root/js_load.tt</code>, <code>Comserv/root/static/js/git-dashboard.js</code>,
<code>Comserv/root/Documentation/system/git_worktree_merge_plan.tt</code>,
<code>Comserv/root/Documentation/HermesWebappMigrationPlan.tt</code></p>
<p class="doc-body"><strong>Review follow-ups.</strong> The commit gate flagged four things on this change set and all
four are fixed. <code>POST /admin/git/merge</code> now requires a per-session <code>csrf</code> token
(<code>Admin::Git::_merge_csrf_token</code>, session key <code>git_merge_csrf</code>) in addition to the admin
gate: the button carries it as <code>data-csrf</code> / <code>data-merge-csrf</code> and both JS callers post it,
so a cross-site form POST can no longer reach a one-click merge. <strong>Merge to main</strong> is gated on
<code>b.exists</code> as well, matching <strong>Update from main</strong>, so a branch with no checkout is not
offered a merge. The <code>data-merge-url</code> attribute is <code>| html</code>-filtered like its neighbours.
<code>branch-sync.js</code> is loaded with the normal <code>?v=[% cv %]</code> cache-buster instead of a frozen
date. The migration plan now spells out that a <code>dom.securecontext.allowlist</code> entry unlocks the whole
secure-context API surface for a plain-HTTP origin, not just the microphone.</p>
<p class="doc-body"><strong>Limit of the proof.</strong> The JS was syntax-checked and the served files fetched
(HTTP 200); no live merge was executed and the screen pane was not attached under the new allowlist yet —
<a href="/Documentation/system/git_worktree_merge_plan" class="doc-link">git worktree merge plan</a> §3.8 and
<a href="/Documentation/HermesWebappMigrationPlan" class="doc-link">Hermes Webapp migration plan</a>
("The Agent Screen pane needs a secure context") carry the details.</p>
</div>
