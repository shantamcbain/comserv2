<div id="2026-12-05-hermes-setsid-exits-service" class="cl-entry">
<h3>2026-12-05 — Newsletter Hermes exited as soon as it started</h3>
<p class="doc-body"><strong>What.</strong> A Git-screen Hermes start wrote the launch line and never reached <code>HERMES_DASHBOARD_READY</code>. The unit showed Started, then vanished.</p>
<p class="doc-body"><strong>Why.</strong> The user-service command was <code>exec setsid hermes</code>. <code>setsid</code> forks and the parent exits, so systemd treated the service as finished and killed the dashboard. The service now execs <code>hermes</code> directly. <code>setsid</code> remains only on the no-bus fallback.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/lib/Comserv/Util/BranchServerControl.pm</code>, <code>Comserv/t/branch_server_control.t</code></p>
</div>
