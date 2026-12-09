<div id="2026-12-07-spool-pdf-filament" class="cl-entry">
<h3>2026-12-07 — Spool barcode PDF fills filament settings for STL jobs</h3>
<p class="doc-body"><strong>What.</strong> A spool QR whose value is a link to a filament datasheet PDF is read for type and print settings (nozzle, bed, speed, drying, shore, density). Those fields are stored on a new filament row. A URL is not sent to the food or product catalogs. Saved rows are not rewritten.</p>
<p class="doc-body"><strong>Why.</strong> The barcode on the spool is the properties PDF the STL path needs, not a catalog product code. <code>filament_type</code> is what spool matching and STL weight already use. Print temperatures have no job column, so they are kept in the item notes with the PDF link.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/ProductLookup.pm</code>, <code>lib/Comserv/Controller/Inventory.pm</code>, <code>t/product_lookup.t</code></p>
</div>
