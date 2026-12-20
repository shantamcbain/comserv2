<div id="2026-12-20-review-harm-false-positive" class="cl-entry">
<h3>2026-12-20 - Commit review no longer refuses a long diff</h3>
<p class="doc-body"><strong>What.</strong> The commit reviewer reported every model as unparseable. None of them were called. The local harm filter refused the diff, and the gate stored the canned refusal as the raw reply.</p>
<p class="doc-body"><strong>Why.</strong> Chat still matches an instruction, a harm verb, and a person anywhere in the message. A commit review puts the diff in the user message, inside a data block the model is told not to follow. Only that block uses a short span, so a long diff is not refused and a commit message outside the block still is.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/AI/HarmRefusal.pm</code>, <code>lib/Comserv/Util/AI/CodeReviewer.pm</code>, <code>lib/Comserv/Util/AI/ReviewRun.pm</code>, <code>lib/Comserv/Model/AI2/Provider/OpenRouter.pm</code>, <code>t/ai_harm_refusal.t</code></p>
</div>
