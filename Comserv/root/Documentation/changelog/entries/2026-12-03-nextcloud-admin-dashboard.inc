<div id="2026-12-03-nextcloud-admin-dashboard" class="cl-entry">
<h3>2026-12-03 — Nextcloud admin dashboard</h3>
<p class="doc-body"><strong>What.</strong> Added <code>/admin/infrastructure/nextcloud</code> for server status, users, groups, quotas and enabled apps, with a card on the infrastructure dashboard and an admin menu link. User create, enable, disable and quota changes require a confirmation checkbox.</p>
<p class="doc-body"><strong>Why.</strong> cscadmin work was stuck in the Nextcloud UI or an occ terminal (todo #2891). The app password stays encrypted in <code>app_secrets</code> and is never written into the page or the log.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Admin/Nextcloud.pm</code>, <code>lib/Comserv/Util/NextcloudAdmin.pm</code>, <code>root/admin/infrastructure/nextcloud.tt</code>, <code>root/admin/infrastructure/index.tt</code>, <code>root/Navigation/admintopmenu.tt</code></p>
</div>
