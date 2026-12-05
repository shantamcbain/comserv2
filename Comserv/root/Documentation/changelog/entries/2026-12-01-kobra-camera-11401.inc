<div id="2026-12-01-kobra-camera-11401" class="cl-entry">
<h3>2026-12-01 — Printer camera start no longer reports success when the camera is disconnected</h3>
<p class="doc-body"><strong>What.</strong> Start camera on the Kobra said it worked because MQTT accepted the publish. The printer’s video report was discarded, so error 11401 (camera not connected) never reached the page.</p>
<p class="doc-body"><strong>Why.</strong> The stream port accepts a connection and sends no picture when the camera is not connected. The page has to show the printer’s refusal instead of a success line.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/Printing3d/Adapter/Anycubic.pm</code>, <code>lib/Comserv/Controller/PrinterLan.pm</code></p>
</div>
