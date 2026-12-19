<div id="2026-12-18-hsts-review-fixes" class="cl-entry">
<h3>2026-12-18 - HSTS middleware and usage site lookup</h3>
<p class="doc-body"><strong>What.</strong> Strict-Transport-Security is a PSGI middleware that also works when Plack calls wrap on the class. The first max-age is one day. AI usage site lookup matches sites.name, does not cache a miss, keeps a caller-supplied sitename, and drops a host that is not a hostname or IPv4.</p>
<p class="doc-body"><strong>Why.</strong> The commit review blocked on a class-method wrap that would die under strict refs, a DBIC search array that is an OR rather than a bind, and a process-lifetime cache of failed lookups.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv.pm</code>, <code>lib/Comserv/Util/SecurityHeaders.pm</code>, <code>lib/Comserv/Model/AI/Usage.pm</code>, <code>t/security_headers.t</code>, <code>t/ai_usage_provenance.t</code></p>
</div>
