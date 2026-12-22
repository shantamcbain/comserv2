<div id="2026-12-14-dynamic-favicon-tab-attention" class="cl-entry">
<h3>2026-12-14 — Dynamic tab favicon: amber badge + flashing title when the page needs the user</h3>
<p class="doc-body"><strong>What.</strong> The tab icon now carries app state, the same way the Hermes webapp's
tab does. While the user is in another tab, an event that needs them puts an amber (<code>#f59e0b</code>) dot on
top of whatever icon the server already chose for that tab — the site letter, the port/branch label, or a
page favicon — and alternates the tab title with a short alert label every second. Coming back to the tab
(click, focus, or tab visible again) restores the original title and icon. Nothing ever grabs focus or navigates.
Triggers: system health reaching warning/critical, an admin's support-chat request count rising, an AI chat reply
arriving, and a mutating request (<code>POST/PUT/PATCH/DELETE</code>) that returns 5xx or fails in transport.
Read-only <code>GET</code>s are excluded so the health/auth pollers cannot badge the tab.</p>
<p class="doc-body"><strong>Why.</strong> The per-site / per-domain / per-port icons already existed
(<code>/favicon/site/…</code>, <code>/favicon/port/…</code>, <code>/favicon/branch/…</code>,
<code>page_favicons</code> / <code>domain_favicons</code> in <code>theme_definitions.json</code>), but the icon
was static for the life of the page. Attention was signalled only by two copies of a local
<code>_adminTitleFlash()</code> (support chat), which flashed the title for 16 s and never touched the icon —
and kept flashing while the user was looking at the tab.</p>
<p class="doc-body"><strong>Files.</strong> New <code>static/js/common/tab-attention.js</code>
(<code>window.ComservTabAttention.flag/clear/isAway</code>), registered globally in <code>root/js_load.tt</code>.
Wired in <code>static/js/HealthMonitor.js</code>, <code>static/js/admin-dashboard.js</code>,
<code>static/js/ai-chat/support.js</code> (its private title flash was removed) and
<code>static/js/local-chat.js</code>. No controller, template markup, schema or DB change.</p>
<p class="doc-body"><strong>How the badge is drawn.</strong> The icon is fetched and, when it is SVG, an amber
circle with a white ring is spliced into the SVG source at 76%/24% of its own viewBox and installed as a
<code>data:image/svg+xml</code> URL — crisp at any size and safe in Firefox, which will not draw a viewBox-only
SVG into a canvas. Raster icons (<code>.ico</code>/<code>.png</code>) fall back to the canvas overlay used by
Hermes. A 2-minute safety stop ends an unattended flash.</p>
<p class="doc-body"><strong>Verified.</strong> Node harness running the real module against the real
<code>:3001</code> port icon and a static site SVG: 18 checks pass (badge spliced at cx=24.32/cy=7.68, original
art preserved, single <code>&lt;/svg&gt;</code>, intrinsic size added, retarget does not stack timers, clear
restores title and every icon href, no flash while the tab is focused). In a real browser on
<code>127.0.0.1:3001</code>: the badge renders over the port icon (screenshot), the title alternates,
<code>clear()</code> restores, a refused POST flags <code>Request failed (no response)</code>, and a 4xx POST
does not flag.</p>
</div>
