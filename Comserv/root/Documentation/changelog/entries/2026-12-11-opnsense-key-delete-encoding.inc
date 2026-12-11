<div id="2026-12-11-opnsense-key-delete-encoding" class="cl-entry">
<h3>2026-12-11 — OPNsense key delete no longer double-encodes the id</h3>
<p class="doc-body"><strong>What.</strong> Deleting an OPNsense API key now builds the request URL so the base64 id is encoded once.</p>
<p class="doc-body"><strong>Why.</strong> Escaping the id and then passing that string to HTTP::Request encoded the percent signs again. The firewall answered "not found" and left the old key working.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/Opnsense.pm</code></p>
</div>
