<div id="2026-11-26-docs-master-eod-audit" class="cl-entry">
<h3>2026-11-26 — Documentation master and end-of-day audit</h3>
<p class="doc-body"><strong>What.</strong> #47 Doc is the documentation master (self-parent cleared, #92 reparented under it). End-of-day files out-of-sync docs before stopping servers. Parse errors and a database hash that does not match the .tt are findings. Those findings file to the Documentation project, not to the feature project named on the page.</p>
<p class="doc-body"><strong>Why.</strong> Two documentation roots and a 22:00 job that only stopped servers left stale pages unflagged. The .tt stays the page until a stored hash matches it.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/FreshnessAudit.pm</code>, <code>lib/Comserv/Util/FreshnessSource.pm</code>, <code>script/workday_standard.pl</code>, <code>root/Documentation/DocumentationMasterPlan.tt</code>, <code>root/Documentation/SessionWorkdayStandard.tt</code>, <code>t/freshness_audit.t</code></p>
</div>
