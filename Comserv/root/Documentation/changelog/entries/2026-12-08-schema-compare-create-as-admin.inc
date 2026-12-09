<div id="2026-12-08-schema-compare-create-as-admin" class="cl-entry">
<h3>2026-12-08 — Schema Compare Create Table uses the admin DB user</h3>
<p class="doc-body"><strong>What.</strong> <code>create_table_from_result</code> and <code>remove_field_from_table</code> now open their DDL handle with <code>_get_fresh_dbh($c, $database, 1)</code> instead of the app schema handle. When that flag is set, a failed admin login dies instead of falling back to <code>comserv_app</code>. The privilege error also matches <code>command denied</code> and names the user that was used.</p>
<p class="doc-body"><strong>Why.</strong> Create Table for <code>calendar_sync_map</code> failed with <code>CREATE command denied to user 'comserv_app'</code>. The Result was fine. The action was issuing <code>CREATE TABLE</code> on the runtime app connection, which has no DDL rights. <code>comserv_admin</code> already can create tables; the click never used it.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Admin/SchemaComparison.pm</code></p>
</div>
