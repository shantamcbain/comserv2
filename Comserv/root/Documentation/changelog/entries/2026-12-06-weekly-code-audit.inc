<div id="2026-12-06-weekly-code-audit" class="cl-entry">
<h3>2026-12-06 - Weekly code audit</h3>
<p class="doc-body"><strong>Counts.</strong> Deterministic pass: 5 compile failures (engine P1), 18 engine P2, 64 engine P3. Auth guard clean (0 findings). Live-secret triage 0. Duplicate subs 0, copy-paste candidates 18. Live error signatures 15 of 141. Model slice 120 files; 2556 still not model-reviewed. Register after reconcile, before this fix: 1 blocking, 7 open, 32 previously fixed and now committed, 0 pending commit, 0 new regressions in the last 14 days. Register median age 188 days.</p>
<p class="doc-body"><strong>What.</strong> The blocking item was ThemeAdmin <code>edit_theme_css</code>: a failed admin check logged and still wrote the theme CSS file. <code>wysiwyg_editor</code> had the same log-and-continue path. Both now return (flash and redirect) before any read or write. A failed CSS save is logged.</p>
<p class="doc-body"><strong>Why.</strong> Root auto does not gate <code>/themeadmin</code>, so the action itself has to reject. The weekly audit left the write as the deploy block (todo 2974, parent 2947, run 2968).</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/ThemeAdmin.pm</code></p>
</div>
