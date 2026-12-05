<div id="2026-12-03-nextcloud-features-link" class="cl-entry">
<h3>2026-12-03 — Nextcloud dashboard links to site features</h3>
<p class="doc-body"><strong>What.</strong> The Nextcloud admin dashboard action bar now has a Features link to <code>/membership/addons</code>.</p>
<p class="doc-body"><strong>Why.</strong> Creating a Nextcloud user on the dashboard is not how a site gets cloud access. A site applies for feature add-ons, a CSC admin enables the named site, and that site then grants a user. Bmaster needs that path for a grouped cloud request (files, calendar, library, talk). The link is so that path can be opened from the dashboard and checked before the cloud group exists in the add-on list.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/admin/infrastructure/nextcloud.tt</code></p>
</div>
