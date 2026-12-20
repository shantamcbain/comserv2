<div id="2026-12-19-ai-editor-apply-dialect" class="cl-entry">
<h3>2026-12-19 — Editor applies the hunk shape the model actually writes</h3>
<p class="doc-body"><strong>What.</strong> A reply that uses <code>&lt;&lt;&lt;&lt;&lt;&lt;&lt; REPLACE</code> instead of <code>=======</code> / <code>&gt;&gt;&gt;&gt;&gt;&gt;&gt; REPLACE</code>, outside a code fence, is parsed as hunks labelled by the preceding <code>[FILE:]</code> line. An implement turn attaches only the first named file. Naming <code>Router.pm</code> no longer also attaches the editor sources.</p>
<p class="doc-body"><strong>Why.</strong> The 13:36 reply had six SEARCH markers and changed nothing: the closers were the wrong token, they were not inside a fence, and the prompt was 93k characters because the path <code>AI2/Router.pm</code> was treated as an ask about the editor. grok-4.7 then timed out.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/ai2editor/code-blocks.js</code>, <code>root/static/js/ai2editor/chat.js</code>, <code>t/ai2_editor_code_blocks.test.js</code></p>
</div>
