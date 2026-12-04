<div id="2026-12-02-complete-printer-grams" class="cl-entry">
<h3>2026-12-02 — Complete uses the printer's filament length</h3>
<p class="doc-body"><strong>What.</strong> Marking a print done now deducts the Kobra's reported filament length, converted from millimetres to grams, times the copies. If the job has a colour but no spool, Complete matches that colour to a stock spool, issues the grams, and rolls filament plus machine time into the printed item's cost.</p>
<p class="doc-body"><strong>Why.</strong> Job 205 (two yellow Spice Funnels) stored 100 g and charged printer time, but had no spool linked, so nothing was issued and the item got no filament cost.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/Printing3d/Adapter/Anycubic.pm</code>, <code>lib/Comserv/Util/Printing3d.pm</code>, <code>lib/Comserv/Controller/3d.pm</code>, <code>root/3d/queue.tt</code></p>
</div>
