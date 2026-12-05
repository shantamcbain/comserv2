<div id="2026-12-01-kobra-camera-relay" class="cl-entry">
<h3>2026-12-01 — Printer camera picture is relayed by the app</h3>
<p class="doc-body"><strong>What.</strong> Show in page failed with NetworkError Exception. The page was telling the browser to open the printer LAN address. That address is not reachable from the browser. The app now starts the camera and shows a picture it fetches itself.</p>
<p class="doc-body"><strong>Why.</strong> The stream is up on the printer. The browser never gets there. A live FLV proxy inside the dev server would freeze every other page, so the page polls a JPEG written by a separate ffmpeg process.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/PrinterLan.pm</code>, <code>root/static/js/printer-lan-camera.js</code>, <code>root/3d/printer_control.tt</code></p>
</div>
