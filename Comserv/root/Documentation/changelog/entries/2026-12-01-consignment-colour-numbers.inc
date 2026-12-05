<div id="2026-12-01-consignment-colour-numbers" class="cl-entry">
<h3>2026-12-01 — Consignment count page takes a number per colour</h3>
<p class="doc-body"><strong>What.</strong> The consignment verify page lists the colours that container is supposed to have and takes a typed number for each. A blank is not treated as zero, so a bad photo read cannot bill the whole maintained quantity.</p>
<p class="doc-body"><strong>Why.</strong> The phone item reader on the spice-funnel photo returned one sticker line and no colours. The container already has the colour list; the page must not depend on what the reader saw.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/ConsignmentCountRun.pm</code>, <code>lib/Comserv/Controller/Inventory.pm</code>, <code>root/Inventory/consignment/count_review.tt</code></p>
</div>
