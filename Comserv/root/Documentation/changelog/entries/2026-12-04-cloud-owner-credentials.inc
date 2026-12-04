<div id="2026-12-04-cloud-owner-credentials" class="cl-entry">
<h3>2026-12-04 — Cloud approval uses the sitename owner</h3>
<p class="doc-body"><strong>What.</strong> Cloud approval no longer invents a pending login. The sitename owner is the Comserv2 user with the admin role on that site. For Beemaster that is Shanta. Username, email, and password are that users row, not the billing contact email.</p>
<p class="doc-body"><strong>Why.</strong> The billing address is not a second login. The owner login is already the Comserv2 site-admin user. A second cloud password is not invented.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Admin/SiteModules.pm</code>, <code>root/admin/site_modules/cloud_queue.tt</code>, <code>root/admin/site_modules/approval_queue.tt</code></p>
</div>
