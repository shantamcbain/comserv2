<div id="2026-11-26-bin-tag-shrink" class="cl-entry">
<h3>2026-11-26 — Shrink item photos and read a bin tag by text</h3>
<p class="doc-body"><strong>What.</strong> A phone photo saved on an item, and a photo queued for reading, are stored as a JPEG whose long edge is at most 1024 px. An items-mode read of a bin tag uses the printed name and selling price to find the item and saves that shrunk photo on it.</p>
<p class="doc-body"><strong>Why.</strong> Phone photos were kept at full size, up to 8 MB. Reading the tag text is cheaper than comparing the photo to stored item pictures.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/ItemImage.pm</code>, <code>lib/Comserv/Util/Inventory/PhotoRead.pm</code></p>
</div>
