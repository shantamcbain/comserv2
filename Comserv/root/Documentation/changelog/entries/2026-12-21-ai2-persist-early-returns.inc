<div class="changelog-entry" data-date="2026-12-21" data-category="AI">
  <h3>2026-12-21 — Save every /ai2/chat exchange including early returns (todo #2744)</h3>
  <ul>
    <li><strong>Root cause:</strong> <code>Comserv::Model::AI2::Chat::persist_exchange</code> only ran at the end of <code>Chat::process</code>. Early intercepts in <code>Controller::AI2::chat</code> (GitFix, CodeRead, HelpDesk ticket create, Todo create, Page create, Invoice create, Scheduler, PhotoIntent, FocusTune) and early returns in <code>Chat::process</code> (EditorTools confirm, HelpDesk/Todo/Invoice/Consignment/CodeRead intercepts, grounding misses, provider refusal/error) returned before persisting, so both the user prompt and reply vanished from <code>ai_messages</code>.</li>
    <li><strong>Fix:</strong> Added <code>Controller::AI2::_persist_early_chat</code> and <code>Model::AI2::Chat::_persist_early_return</code> and wired all 10 controller early returns and 9 model early returns through <code>persist_exchange</code>, returning the saved <code>conversation_id</code>, <code>title</code>, and <code>created_at</code> to the client.</li>
    <li><strong>Tests:</strong> Added <code>t/ai2_chat_early_return_persist.t</code> covering direct helper calls, end-to-end controller early returns (GitFix, CodeRead, HelpDesk, Todo), model early returns, and static wiring guards.</li>
  </ul>
</div>
