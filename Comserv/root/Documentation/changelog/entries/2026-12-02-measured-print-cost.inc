<div id="2026-12-02-measured-print-cost" class="cl-entry">
<h3>2026-12-02 — Print cost uses the printer's measured time and filament</h3>
<p class="doc-body"><strong>What.</strong> A finished Kobra run of PepperMillFunnel is stored as 16.64 g and 0.65 hours. Complete writes the printer's grams and hours back onto the model, and uses that measured time when the printer does not report one.</p>
<p class="doc-body"><strong>Why.</strong> Cost per print was using a 24-hour popup default, so machine time and filament were not the printer's numbers.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/Printing3d.pm</code>, <code>lib/Comserv/Controller/3d.pm</code></p>
</div>
