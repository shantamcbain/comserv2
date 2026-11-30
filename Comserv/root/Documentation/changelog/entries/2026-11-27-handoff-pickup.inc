<div id="2026-11-27-handoff-pickup" class="cl-entry">
<h3>2026-11-27 — Handoff pickup for the AI Editor and Hermes</h3>
<p class="doc-body"><strong>What.</strong> The AI Editor can list and open read-only handoff files from <code>~/.comserv/handoffs/</code>, and can copy one into the chat box without sending it. <code>GET /api/todo/N</code> now also returns the todo's comments and its log rows. A new Hermes session offers the latest matching handoff and waits for a yes before continuing.</p>
<p class="doc-body"><strong>Why.</strong> Standing rules already asked an agent to leave a handoff when it ran out of resources, but the next session had no way to find it.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Util/Handoffs.pm</code>, <code>lib/Comserv/Controller/AI2.pm</code>, <code>lib/Comserv/Controller/Api.pm</code>, <code>root/static/js/ai2editor/core.js</code>, <code>root/static/js/ai2editor/project-tree.js</code>, <code>root/ai2/editor/editing_widget_popup.tt</code>, plus tests.</p>
</div>
