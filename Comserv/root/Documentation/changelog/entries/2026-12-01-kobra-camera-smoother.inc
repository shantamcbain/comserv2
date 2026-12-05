<div id="2026-12-01-kobra-camera-smoother" class="cl-entry">
<h3>2026-12-01 — Printer camera preview matches the camera frame rate</h3>
<p class="doc-body"><strong>What.</strong> The relayed picture jumped because the page replaced a still photo twice a second, and a half-written file blanked the image.</p>
<p class="doc-body"><strong>Why.</strong> The printer sends about 10 frames a second. The page now keeps the last good frame and picks up a new one ten times a second.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/PrinterLan.pm</code>, <code>root/static/js/printer-lan-camera.js</code></p>
</div>
