<div id="2026-12-06-project-priority-rank" class="cl-entry">
<h3>2026-12-06 — Overall todo order uses project priority</h3>
<p class="doc-body"><strong>What.</strong> The shared todo score now adds the parent project's priority (weight 10) before the todo's own priority band. Missing project priority stays 5. Stop-everything text is scored as project priority 1. Stored todo priority is not rewritten.</p>
<p class="doc-body"><strong>Why.</strong> Main's overall list ignored <code>projects.priority</code>, so a low-priority project could outrank a higher-priority one. The Resort button only reorders cards; it does not change this score.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/TodoRanking.pm</code>, <code>lib/Comserv/Controller/Todo.pm</code>, <code>lib/Comserv/Controller/Planning.pm</code>, <code>lib/Comserv/Model/AI2/FocusTune.pm</code>, <code>lib/Comserv/Model/AI2/TodoRank.pm</code>, <code>script/compute_decision_rank.pl</code></p>
</div>
