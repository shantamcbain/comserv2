<div id="2026-12-03-cloud-todo-user-fk" class="cl-entry">
<h3>2026-12-03 — Cloud approval todo was not created</h3>
<p class="doc-body"><strong>What.</strong> Approving a cloud app for BMaster enabled the module, then the manual-steps todo insert failed. <code>user_id</code> was 0, and <code>todo.user_id</code> is a foreign key to <code>users.id</code>.</p>
<p class="doc-body"><strong>Why.</strong> The queue the admin was sent to look for did not exist. The insert now uses the admin who clicked Approve, and it is filed on project NEXTCLOUD (315), not a fake system user.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Admin/SiteModules.pm</code></p>
</div>
