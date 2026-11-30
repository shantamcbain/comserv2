<div id="2026-11-29-photo-read-skip-gpu-wait" class="cl-entry">
<h3>2026-11-29 — Item photo read skips the 10-minute GPU hang</h3>
<p class="doc-body"><strong>What.</strong> A vision read that cannot fit on the 8&nbsp;GiB card no longer waits the full 600s GPU timeout before trying CPU. The GPU attempt is capped at 240s. If free VRAM is already under 6500&nbsp;MiB, the read starts on CPU and is not tried twice.</p>
<p class="doc-body"><strong>Why.</strong> The same 1024×1360 items photo timed out three times with empty text, so confirm never ran and stock was never written. The vision encoder needs about 4.9&nbsp;GiB and cudaMalloc failed. The same photo on CPU returned a line in 178s.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/VisionRead.pm</code></p>
</div>
