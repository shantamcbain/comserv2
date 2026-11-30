<div id="2026-11-29-set-maintained-colours" class="cl-entry">
<h3>2026-11-29 — Set the maintained number of each colour in a container</h3>
<p class="doc-body"><strong>What.</strong> The container count page now has a form for how many of each colour this item should hold in this container. Saving writes the placement's colour list and target counts. A zero is kept. The next count is compared with those numbers. The Count link was also sending the text ARRAY(...) instead of the placement id, so the page said the placement was missing.</p>
<p class="doc-body"><strong>Why.</strong> The comparison needs a maintained target per colour. The column existed, but nothing on the page could set it, so a photo count had no "should be" number to show.</p>
<p class="doc-body"><strong>Files.</strong> <code>Model/Schema/Ency/Result/Accounting/InventoryConsignmentPlacement.pm</code>, <code>Controller/Inventory.pm</code>, <code>root/Inventory/consignment/count.tt</code>, <code>root/Inventory/consignment/list.tt</code>, <code>root/Inventory/consignment/count_review.tt</code>, <code>root/Inventory/consignment/view.tt</code></p>
</div>
