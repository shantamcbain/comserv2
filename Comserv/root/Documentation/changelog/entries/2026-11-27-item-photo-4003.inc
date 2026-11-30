<div id="2026-11-27-item-photo-4003" class="cl-entry">
<h3>2026-11-27 — Item add saves a picture where the item page looks</h3>
<p class="doc-body"><strong>What.</strong> Add Item on the 4003 server now has a picture file field. The file is stored in this server's <code>root/static/inventory_images</code>, the same directory the item, edit, and browse pages read.</p>
<p class="doc-body"><strong>Why.</strong> A phone upload had been landing on production, so the 4003 pages had a path and no file. Add also had a text path instead of a file field.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Inventory.pm</code>, <code>root/Inventory/items/add.tt</code></p>
</div>
