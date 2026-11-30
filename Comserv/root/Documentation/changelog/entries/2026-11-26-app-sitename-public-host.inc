<div id="2026-11-26-app-sitename-public-host" class="cl-entry">
<h3>2026-11-26 — Public host site beats a login named after another site</h3>
<p class="doc-body"><strong>What.</strong> On 3d.usbm.ca the web pages used site 3d, but <code>/api/app/context</code> returned site Shanta and HealthKitchen. The phone switch page stored that answer, so SiteName stayed Shanta.</p>
<p class="doc-body"><strong>Why.</strong> <code>_app_sitename</code> treated a login named Shanta as site Shanta ahead of the host. A mapped public host now keeps its own site. The login-name match remains only on a shared or unmapped host.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Inventory.pm</code></p>
</div>
