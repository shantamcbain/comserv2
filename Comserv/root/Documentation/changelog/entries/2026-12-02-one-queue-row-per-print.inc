<div id="2026-12-02-one-queue-row-per-print" class="cl-entry">
<h3>2026-12-02 — Start Print updates the queue row instead of inserting a twin</h3>
<p class="doc-body"><strong>What.</strong> The queue Start button now posts the job id. Start Print updates that open row (status, file note, printer) and does not insert a second job when the slicer filename does not match the item name. A file-manager start with no job id attaches only when that printer has exactly one open row.</p>
<p class="doc-body"><strong>Why.</strong> A queued "Spice Funnel" never matched a gcode filename, so every Start inserted a second row. Complete then ran on one row while the printer still held the other file's readings.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/PrinterLan.pm</code>, <code>root/3d/queue.tt</code></p>
</div>
