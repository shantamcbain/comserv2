<div id="2026-11-27-item-photo-reject-log" class="cl-entry">
<h3>2026-11-27 — Item photo rejection is logged with the real reason</h3>
<p class="doc-body"><strong>What.</strong> A phone photo with no item id was rejected as "Item not found" and not written to the log. Every rejection from ItemImage now goes through log_with_details with the code and the detail. A missing id returns item_id_required. The upload response includes path as well as image_path.</p>
<p class="doc-body"><strong>Why.</strong> The Android item picture was refused on repeated attempts and the app had no server log that said why. The stock photo stays on the phone until this item picture is attached.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/lib/Comserv/Util/ItemImage.pm</code>, <code>Comserv/lib/Comserv/Controller/Api.pm</code></p>
</div>
