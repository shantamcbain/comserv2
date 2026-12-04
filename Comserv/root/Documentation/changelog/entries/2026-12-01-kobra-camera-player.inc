<div id="2026-12-01-kobra-camera-player" class="cl-entry">
<h3>2026-12-01 — In-page printer camera player no longer expects an audio track</h3>
<p class="doc-body"><strong>What.</strong> Show in page reported “No picture” on a live Kobra stream. The stream is video-only FLV. The player was opened as if it had audio, so it errored and told the user to close other viewers.</p>
<p class="doc-body"><strong>Why.</strong> The printer was already sending a picture. The failure was the page player, not a missing stream.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/printer-lan-camera.js</code></p>
</div>
