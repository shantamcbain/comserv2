<div id="2026-11-28-git-commit-message-validate" class="cl-entry">
<h3>2026-11-28 — Git commit drafts are validated before they reach the box</h3>
<p class="doc-body"><strong>What.</strong> The Git page no longer pastes an unvalidated AI draft into the commit box. A draft that is a diff dump, a preamble, or code is rejected, retried once, then replaced with a template. The commit action and the AI Editor review path refuse a message that fails the same checks, and keep the text in the box.</p>
<p class="doc-body"><strong>Why.</strong> The suggester used to send the first 12000 characters of the whole diff and only strip fences, so garbage commits such as a pasted module and a model summary landed in history.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/CommitMessage.pm</code>, <code>lib/Comserv/Controller/Admin/Git.pm</code>, <code>root/static/js/git-dashboard.js</code>, <code>t/git_commit_message.t</code></p>
</div>
