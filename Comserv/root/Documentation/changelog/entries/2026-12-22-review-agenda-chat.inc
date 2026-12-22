<div class="changelog-entry" data-date="2026-12-22" data-category="Planning">
  <h3>2026-12-22 - Review fixes for agenda links and chat early saves</h3>
  <ul>
    <li><strong>What.</strong> My Day keeps the relative todo link. Agenda email links still use the site-domain map. The food/HealthKitchen host is no longer a hardcoded personal domain. Chat early returns save once, through one method.</li>
    <li><strong>Why.</strong> An absolute public host on the My Day page dropped the session cookie. A mixed commit also left a test file with conflict markers and two copies of the early-save field list.</li>
    <li><strong>Files.</strong> <code>Util/DailyAgenda.pm</code>, <code>Controller/Planning.pm</code>, <code>Controller/AI2.pm</code>, <code>Model/AI2/Chat.pm</code>, <code>Controller/Todo.pm</code>, <code>t/daily_agenda.t</code></li>
  </ul>
</div>
