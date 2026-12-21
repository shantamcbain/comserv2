<div id="2026-12-19-ai-editor-new-session" class="cl-entry">
<h3>2026-12-19 — New chat drops the failed Git-page turns</h3>
<p class="doc-body"><strong>What.</strong> New chat clears the transcript and the pending edits, and keeps the plan. The next send says the open page stays loaded and names the plan's file instead. Turns that said "edit only index.tt" are not sent again.</p>
<p class="doc-body"><strong>Why.</strong> Chat 591's later turns told the model to edit the Git page it was opened on. Reloading that chat kept offering those edits.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/ai2editor/chat.js</code>, <code>t/ai2_editor_chat_wiring.test.js</code></p>
</div>
