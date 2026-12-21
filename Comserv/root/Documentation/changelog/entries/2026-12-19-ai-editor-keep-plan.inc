<div id="2026-12-19-ai-editor-keep-plan" class="cl-entry">
<h3>2026-12-19 — Later sends keep the plan</h3>
<p class="doc-body"><strong>What.</strong> Every editor send includes the plan from the start of the chat, then only a short tail of the latest turns.</p>
<p class="doc-body"><strong>Why.</strong> History kept the last six turns and cut each one at 4000 characters. The plan is the second message and is about 7000 characters, so a later "please continue" never saw it.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/ai2editor/chat.js</code>, <code>t/ai2_editor_chat_wiring.test.js</code></p>
</div>
