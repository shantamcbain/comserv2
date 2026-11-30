<div id="2026-11-27-item-picture-field" class="cl-entry">
<h3>2026-11-27 — Inventory browse and item page show the picture, or say the file is missing</h3>
<p class="doc-body"><strong>What.</strong> Item 41 had <code>image_path</code> set to a jpg the app said it saved. Browse had no picture column, and the item form only had a text path, so nothing on the page proved the photo was attached. The jpg is also not on disk, so the path alone cannot display.</p>
<p class="doc-body"><strong>Why.</strong> Browse and the item page now show the picture when the file is on this server, and say the path is saved but the file is missing when it is not. A later upload also copies the jpg to <code>/data/nfs/inventory-images</code> and logs the absolute path.</p>
<p class="doc-body"><strong>Files.</strong> <code>Controller/Inventory.pm</code>, <code>Util/ItemImage.pm</code>, <code>root/Inventory/items/list.tt</code>, <code>edit.tt</code>, <code>view.tt</code></p>
</div>
