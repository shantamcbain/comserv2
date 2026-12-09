<div id="2026-12-08-filament-sheet-page" class="cl-entry">
<h3>2026-12-08 — Spool PDF scan opens the filament sheet, not Add Item</h3>
<p class="doc-body"><strong>What.</strong> A spool QR that is a PDF link now opens <code>/3d/filament_sheet</code>. That page reads the sheet, stores a new filament row when the link is not already stored, and lists STL gram estimates from the sheet density. A dead Polymaker <code>Download_File</code> link falls back to the current tech-docs PIS. The PIS ring-above degree mark and en dash are read as nozzle, bed, speed, and density.</p>
<p class="doc-body"><strong>Why.</strong> The scan was an inventory miss, so the phone opened Add Item. That form does not store the sheet settings the STL gram estimate needs.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/FilamentSheet.pm</code>, <code>root/3d/filament_sheet.tt</code>, <code>lib/Comserv/Util/ProductLookup.pm</code>, <code>root/Navigation/TopDropList3d.tt</code></p>
</div>
