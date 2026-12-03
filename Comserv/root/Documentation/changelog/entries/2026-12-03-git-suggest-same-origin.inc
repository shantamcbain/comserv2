<div id="2026-12-03-git-suggest-same-origin" class="cl-entry">
<h3>2026-12-03 - Git Suggest stays on the page origin</h3>
<p class="doc-body"><strong>What.</strong> Suggest message with AI on <code>http://csc.workstation/admin/git</code> failed in Firefox with <code>TypeError: NetworkError when attempting to fetch resource.</code> The click never reached the model.</p>
<p class="doc-body"><strong>Why.</strong> The page is HTTP. <code>c.uri_for</code> still emitted <code>https://csc.workstation/admin/git/suggest_message</code> (PortlessHost rewrites that host to https inside the app). Firefox treats the HTTP page and the HTTPS POST as different sites, does not send the session cookie, and the SSL vhost answers 302 to login. The fetch dies before any JSON comes back. The Suggest URL and the working-tree commit form are now root-relative, so they stay on whatever scheme and host loaded the page. Branch Open links stay absolute. A relative path there would reopen the same server instead of the branch port.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/root/admin/git/index.tt</code></p>
</div>
