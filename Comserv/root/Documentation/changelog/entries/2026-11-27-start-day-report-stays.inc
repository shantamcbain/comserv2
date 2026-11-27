<div id="2026-11-27-start-day-report-stays" class="cl-entry">
<h3>2026-11-27 — Start Day report stays until you choose</h3>
<p class="doc-body"><strong>What.</strong> Start Day no longer pops a browser alert and reloads the page. The findings stay in a panel with Reschedule and Keep schedule until you click one.</p>
<p class="doc-body"><strong>Why.</strong> The alert was followed by <code>location.reload()</code>. The page reload at 13:44:22, four seconds after the log was created, closed the report before it could be read or acted on.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/planning/daily-plan-utils.js</code>, <code>root/static/js/planning/daily-plan.js</code>, <code>root/static/js/local-chat.js</code>, <code>root/static/css/planning/daily-plan.css</code>, <code>root/js_load.tt</code></p>
</div>
