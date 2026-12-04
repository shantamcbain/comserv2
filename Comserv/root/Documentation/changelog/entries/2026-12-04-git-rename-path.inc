<div id="2026-12-04-git-rename-path" class="cl-entry">
<h3>2026-12-04 - Git page accepts a renamed file</h3>
<p class="doc-body"><strong>What.</strong> Ticking a rename on the Git page sent the display string <code>old -&gt; new</code>. The path check only knew the destination, so Commit refused it as an unknown path. The check now rewrites that string to the destination, and the file list stores the destination as the checkbox value. The label still shows the rename. The dashboard script also rewrites the label to the destination before submit, so a page refresh works even when the server has not reloaded the Perl.</p>
<p class="doc-body"><strong>Why.</strong> A staged move of <code>agents.json</code> could not be committed from the page.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Admin/Git.pm</code>, <code>lib/Comserv/Util/Git.pm</code>, <code>root/admin/git/index.tt</code>, <code>root/static/js/git-dashboard.js</code>, <code>root/js_load.tt</code>, <code>t/git_validate_paths_alias.t</code>.</p>
</div>
