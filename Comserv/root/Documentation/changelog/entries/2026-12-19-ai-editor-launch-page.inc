<div id="2026-12-19-ai-editor-launch-page" class="cl-entry">
<h3>2026-12-19 — Launch page stays out of other-code prompts</h3>
<p class="doc-body"><strong>What.</strong> The editor still opens the page it was launched from. When the chat already names other source files, that page is not attached, not sent as the page content, and not named as the only file to edit.</p>
<p class="doc-body"><strong>Why.</strong> After a refresh on the Git page, "Please continue" and "reject all 4" were rewritten as "edit only root/admin/git/index.tt", and the model edited that page.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/ai2editor/chat.js</code>, <code>t/ai2_editor_chat_wiring.test.js</code></p>
</div>
