<div id="2026-11-29-photo-read-stop" class="cl-entry">
<h3>2026-11-29 — Stop a photo read that was sent by mistake</h3>
<p class="doc-body"><strong>What.</strong> A Stop button on the invoice photo screen, the container photo screen, the web photo card, and the consignment count review page. It cancels the server job, not just the spinner.</p>
<p class="doc-body"><strong>Why.</strong> A wrong picture left the vision worker running for minutes. Closing the screen did not stop it. A good read is about three minutes; past that it is stuck, and the user needs a way to kill it.</p>
<p class="doc-body"><strong>Files.</strong> <code>Util/Inventory/PhotoRead.pm</code>, <code>Controller/Api.pm</code>, <code>Controller/Inventory.pm</code>, <code>root/static/js/ai-chat/feature-photo.js</code>, <code>root/Inventory/consignment/count_review.tt</code></p>
</div>
