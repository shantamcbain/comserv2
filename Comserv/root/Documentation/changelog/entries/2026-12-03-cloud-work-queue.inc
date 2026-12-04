<div id="2026-12-03-cloud-work-queue" class="cl-entry">
<h3>2026-12-03 — Cloud approval opens a work queue and creates the app login</h3>
<p class="doc-body"><strong>What.</strong> Approving a cloud app sent the admin back to the same approval screen. The site member was not created. Approval now opens the cloud work queue and creates that member as an app login from the hosting contact email. It does not create a Nextcloud user.</p>
<p class="doc-body"><strong>Why.</strong> The admin had no place to go, and no list of what approval did versus what is still manual.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Admin/SiteModules.pm</code>, <code>root/admin/site_modules/cloud_queue.tt</code>, <code>root/admin/site_modules/approval_queue.tt</code>, <code>root/Navigation/admintopmenu.tt</code></p>
</div>
