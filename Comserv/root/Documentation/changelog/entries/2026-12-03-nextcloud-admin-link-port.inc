<div id="2026-12-03-nextcloud-admin-link-port" class="cl-entry">
<h3>2026-12-03 — Nextcloud admin links include the branch port</h3>
<p class="doc-body"><strong>What.</strong> Admin dashboard, infrastructure card, and admin menu links to the Nextcloud dashboard were path-only, so they stayed on whichever server you were already on (often port 80) and never reached the nextcloud branch.</p>
<p class="doc-body"><strong>Why.</strong> The dashboard exists only on the nextcloud worktree server. The port is 4017 in worktrees.json. A path-only link drops that port, so branch pages do not open.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/admin/index.tt</code>, <code>root/admin/infrastructure/index.tt</code>, <code>root/Navigation/admintopmenu.tt</code>, <code>root/Documentation/NextcloudSetup.tt</code></p>
</div>
