<div id="2026-12-11-3d-reviewer-gaps" class="cl-entry">
<h3>2026-12-11 — Camera relay cap and consignment apply retry</h3>
<p class="doc-body"><strong>What.</strong> The printer camera relay now stops after 10 minutes, not 30, and still stops about 15 seconds after the page stops polling. Applying a consignment count that dies with "Unknown column" rolls back and tries once more without <code>source_type</code>, <code>source_item_id</code>, and <code>traveller_id</code>. The failure is logged. No schema change.</p>
<p class="doc-body"><strong>Why.</strong> The Dec 4 reviewer plan for todo 2945 required a 10-minute cap and one retry when the Result class lists a column the live table does not have. A retry inside the failed transaction is impossible; the second attempt is a new transaction.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/lib/Comserv/Controller/PrinterLan.pm</code>, <code>Comserv/lib/Comserv/Util/ConsignmentCountApply.pm</code></p>
</div>
