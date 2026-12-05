<div id="2026-11-26-dailyplan-meta-parse" class="cl-entry">
<h3>2026-11-26 — DailyPlanSystem.tt META closer parse error</h3>
<p class="doc-body"><strong>What.</strong> <code>/Documentation/DailyPlanSystem</code> 500ed with <code>unexpected token (|)</code> on lines 1–9. The META block closed with <code>|%]</code>; Template Toolkit only accepts <code>%]</code>.</p>
<p class="doc-body"><strong>Why.</strong> The stray pipe is not valid TT syntax, so the page never rendered. Local <code>Template->process</code> now returns the page (27041 bytes).</p>
<p class="doc-body"><strong>Files.</strong> <code>root/Documentation/DailyPlanSystem.tt</code></p>
</div>
