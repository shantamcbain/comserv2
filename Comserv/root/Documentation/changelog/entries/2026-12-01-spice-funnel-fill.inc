<div id="2026-12-01-spice-funnel-fill" class="cl-entry">
<h3>2026-12-01 — Spice funnel fill is a traveler, not a hidden error</h3>
<p class="doc-body"><strong>What.</strong> A blank consignment count no longer looks like a successful Apply. The review page shows the flash error. A FILL- consignment (initial stock, not a sale) opens a traveler for the printed item itself, and the short colours are queued.</p>
<p class="doc-body"><strong>Why.</strong> Count 16 stayed a blank draft, so Apply never ran and the page hid the reason. SF-001's BOM is electricity and machine hours, which would have hidden the funnel on a traveler. Yellow has never been printed; one each of white, blue, red and green is already done.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/Manufacturing/Traveler.pm</code>, <code>root/Inventory/consignment/count_review.tt</code></p>
</div>
