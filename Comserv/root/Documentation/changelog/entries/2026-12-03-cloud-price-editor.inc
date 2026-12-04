<div id="2026-12-03-cloud-price-editor" class="cl-entry">
<h3>2026-12-03 — Cloud prices are set on Edit Addon</h3>
<p class="doc-body"><strong>What.</strong> Cloud files, calendar, contacts, talk, and library can be priced on Edit Addon. That saves <code>system_modules.monthly_cost</code>. The apply form, the approval queue, and the manual-steps todo read that saved price. The old numbers are only the first-open default. Talk is installed and heavy. Library is not installed.</p>
<p class="doc-body"><strong>Why.</strong> The apply form had the prices written into the template, so changing them required a code edit. CSC needs to set Talk higher because it uses the CPU and RAM.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Admin/SiteModules.pm</code>, <code>lib/Comserv/Controller/Membership.pm</code>, <code>root/membership/hosting_signup.tt</code>, <code>root/membership/Addons.tt</code>, <code>root/admin/site_modules/approval_queue.tt</code></p>
</div>
