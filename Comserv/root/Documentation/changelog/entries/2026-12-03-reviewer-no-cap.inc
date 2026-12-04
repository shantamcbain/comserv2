<div id="2026-12-03-reviewer-no-cap" class="cl-entry">
<h3>2026-12-03 — Code reviewer has no spend cap</h3>
<p class="doc-body"><strong>What.</strong> The commit reviewer no longer skips Sonnet or the alternate when today's recorded cost is near $0.50. Spend is still recorded. It does not choose the model.</p>
<p class="doc-body"><strong>Why.</strong> The $0.50 figure was a limit in the reviewer code. It sent the commit to the free model, which then blocked on findings that were wrong.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/AI/ReviewRun.pm</code>, <code>lib/Comserv/Util/AI/CodeReviewer.pm</code>, <code>lib/Comserv/Controller/AI/Tasks.pm</code>, <code>data/ai_reviewer.json</code>, <code>root/ai/tasks.tt</code>, <code>root/ai2/editor/right_dock_commit.tt</code>, <code>t/ai_review_gate.t</code>, <code>t/ai_paid_block_and_gates.t</code></p>
</div>
