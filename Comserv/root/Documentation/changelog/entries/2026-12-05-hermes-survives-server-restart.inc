<div id="2026-12-05-hermes-survives-server-restart" class="cl-entry">
<h3>2026-12-05 — Git-screen Hermes survives a branch server restart</h3>
<p class="doc-body"><strong>What.</strong> A Hermes dashboard started from the Git screen died when that branch server was stopped or restarted, and <code>-r</code> did not bring it back. A failed restart then had to be diagnosed from another branch.</p>
<p class="doc-body"><strong>Why.</strong> <code>setsid</code> only leaves the terminal session. The dashboard stayed in the server unit's cgroup, so <code>systemctl stop</code> killed it too. Restart also called stop then start in the request process, so a click on the server's own page died before start ran.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/lib/Comserv/Util/BranchServerControl.pm</code>, <code>Comserv/t/branch_server_control.t</code>, <code>Comserv/root/static/js/git-dashboard.js</code></p>
</div>
