<div id="2026-11-26-schema-compare-alias-js" class="cl-entry">
<h3>2026-11-26 — Schema Compare database cards did not open</h3>
<p class="doc-body"><strong>What.</strong> Clicking a database on <code>/admin/compare_schema</code> did nothing. The cards are not links; <code>schema-compare.js</code> opens them, and that script was only included when the URL contained <code>/admin/schema_compare</code>.</p>
<p class="doc-body"><strong>Why.</strong> The admin menu and the alias action both use <code>/admin/compare_schema</code>. The page rendered, but the click handler never loaded, so no drill-down request was sent.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/root/js_load.tt</code></p>
</div>
