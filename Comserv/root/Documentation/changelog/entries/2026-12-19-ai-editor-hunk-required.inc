<div id="2026-12-19-ai-editor-hunk-required" class="cl-entry">
<h3>2026-12-19 — Editor implement replies must be a SEARCH hunk</h3>
<p class="doc-body"><strong>What.</strong> An implement reply that only narrates, or cites existing lines as <code>[FILE: path]</code>, is rejected and the editor asks once more for a single <code>&lt;&lt;&lt;&lt;&lt;&lt;&lt; SEARCH</code> hunk on the first named file.</p>
<p class="doc-body"><strong>Why.</strong> A 51k reply described the rotation edits and quoted source as <code>[FILE:]</code> fences. The applier only accepts a SEARCH hunk or a fence whose info line names the path, so the panel looked idle and no file changed. A later 100-character "Loading those files" reply was also stored as if it were the edit.</p>
<p class="doc-body"><strong>Files.</strong> <code>root/static/js/ai2editor/chat.js</code>, <code>t/ai2_editor_chat_wiring.test.js</code></p>
</div>
