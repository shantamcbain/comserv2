<div id="2026-12-01-consignment-traveler" class="cl-entry">
<h3>2026-12-01 — A sold count opens a traveler, not only a todo</h3>
<p class="doc-body"><strong>What.</strong> Applying a count that sold units still opens the replacement consignment and queues the short colours. It now also stamps <code>traveller_id</code>, links the print jobs to the item (<code>source_item_id</code>), and the manufacturing list shows that batch. <code>/Accounting/manufacturing/traveler_view/consignment-N</code> opens the sheet for that batch instead of the default HDRY traveler. Apply lands on that sheet.</p>
<p class="doc-body"><strong>Why.</strong> The todo already pointed at <code>consignment-N</code>, but the traveler page did not understand that id, so no traveler existed for the item. Print jobs omitted <code>source_item_id</code>, so the sheet could not see them as queued.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/Manufacturing/Traveler.pm</code>, <code>lib/Comserv/Util/ConsignmentCountApply.pm</code>, <code>lib/Comserv/Util/RestockWork.pm</code>, <code>lib/Comserv/Controller/Inventory.pm</code></p>
</div>
