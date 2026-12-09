<div id="2026-12-05-leftover-findings" class="cl-entry">
<h3>2026-12-05 — Leftover audit findings closed (file read, shell sinks, CSPRNG, uploads)</h3>
<p class="doc-body"><strong>What.</strong> After the first remediation wave (13 rows), the remaining
blocking and open audit rows were worked to the end. Nineteen more sinks were fixed across
fifteen files and six were adjudicated in writing.</p>
<ul class="doc-body">
  <li><code>Admin::Logging::view_log</code> opened a request-supplied path with no confinement and no
  admin check of its own (it is a <code>:Path</code> action, not chained under <code>Admin.pm</code>'s
  <code>base</code>), so any logged-in user could read any file the app user can read. It now calls
  <code>AdminAuth-&gt;check_admin_access</code> and confines the path to the log directories the page
  itself lists, via <code>abs_path</code> plus a trailing-slash prefix compare (a symlink or
  <code>../</code> is refused and logged).</li>
  <li><code>/coding/run_command</code> deleted. It ran <code>qx()</code> on a POST parameter behind a
  three-pattern blocklist and had no caller; the live paths are <code>/ai/run_command</code> and
  <code>/admin/shell_run_command</code>.</li>
  <li><code>SchemaComparison::create_table_from_result</code> loaded a class with
  <code>eval "require $class_name"</code> built from request JSON. It now validates
  <code>result_name</code> (single slash-separated <code>[A-Za-z0-9_]</code> components, no
  <code>..</code>, max 200) and requires by file path, which cannot execute data.</li>
  <li>Verification codes: <code>verify_email</code> gated on the existing
  <code>Comserv::Util::LoginThrottle</code> (5 wrong codes per IP+account locks entry for 15 minutes,
  a success clears it), so dropping the session cookie no longer resets the count.</li>
  <li>CSPRNG: verification codes, reset tokens, API tokens, newsletter unsubscribe tokens (both
  <code>newsletter_signup</code> and <code>my_subscriptions</code>) and the CSRF tokens in
  <code>register</code>/<code>do_create_account</code> now come from <code>Crypt::URandom</code>. The
  only <code>rand()</code> calls left are the arithmetic display puzzles.</li>
  <li>Favicon uploads: one helper, <code>_favicon_extension()</code>, decides the extension for both
  <code>set_favicon</code> and <code>set_domain_favicon</code> (ico png gif jpg jpeg svg webp), and
  the site name is slugified before it becomes a filename.</li>
  <li>Shell sinks in <code>Admin::Docker</code>: <code>trigger_source</code> and container names are
  validated then single-quote escaped once; <code>backup_tag</code>, <code>backup_name</code>,
  <code>service</code> and <code>lines</code> got the same treatment.</li>
  <li><code>Admin::HardwareMonitor</code>: the <code>'changeme'</code> default ingest token is gone and
  every ingest caller fails closed when no token is configured - including an empty supplied token,
  which used to match an empty expected value.</li>
  <li><code>Site::delete</code>: the request-supplied site name is validated, the shell
  <code>rm -rf</code> became <code>remove_tree</code>, and the directory resolves through
  <code>path_to('root', name)</code> with a containment check instead of a stale
  <code>PycharmProjects</code> literal.</li>
  <li>Template XSS: <code>3d/index.tt</code>, <code>ENCY/partials/AiFormFill.tt</code> (built by
  <code>innerHTML</code>, so it uses the file's own <code>esc()</code>), <code>Inventory/stock/receive.tt</code>,
  <code>admin/documentation/DailyPlan.tt</code> (<code>| js | html</code> - <code>js</code> alone does
  not neutralise <code>&lt;/script&gt;</code>) and <code>remotedb/query.tt</code>.</li>
</ul>
<p class="doc-body"><strong>Why.</strong> The weekly audit could not separate "exploitable" from
"reported": leads piled up because every row needed a human read. Six rows are now adjudicated with a
reason recorded in the register (<code>~/.comserv/codeguard/register/</code>), so the next run does not
re-raise them: the admin-gated <code>shell_run_command</code> is the feature not a leak, the
CustomerOrder upload name is slash-stripped then charset-reduced before its extension whitelist,
<code>rand(9999)</code> ticket numbers are display identifiers, <code>File.pm</code> collapses
traversal before joining, the remaining <code>eval "require"</code> in
<code>_register_result_class</code> is bounded to <code>[A-Za-z0-9:]+</code>, and the 0777 file-session
fallback directory is a local-only exposure that needs a decision about worker UIDs first.</p>
<p class="doc-body"><strong>Files.</strong>
<code>lib/Comserv/Controller/Admin/Logging.pm</code>,
<code>lib/Comserv/Controller/Admin/Theme.pm</code>,
<code>lib/Comserv/Controller/Admin/SchemaComparison.pm</code>,
<code>lib/Comserv/Controller/Coding.pm</code>,
<code>lib/Comserv/Controller/Mail.pm</code>,
<code>lib/Comserv/Controller/User.pm</code>,
<code>lib/Comserv/Util/UserVerification.pm</code>,
<code>root/3d/index.tt</code>, <code>root/ENCY/partials/AiFormFill.tt</code>,
<code>root/Inventory/stock/receive.tt</code>,
<code>root/admin/documentation/DailyPlan.tt</code>, <code>root/remotedb/query.tt</code>,
<code>lib/Comserv/Controller/Admin/Docker.pm</code>,
<code>lib/Comserv/Controller/Admin/HardwareMonitor.pm</code>,
<code>lib/Comserv/Controller/Site.pm</code>.</p>
<p class="doc-body"><strong>Behaviour changes worth knowing.</strong>
Deleting a site now really removes its template directory: the old absolute path pointed at a
different tree that had no such directory, so the delete silently did nothing, and now it acts on
the live <code>root/&lt;sitename&gt;</code>. Hardware ingest endpoints return 403 if no ingest token is
configured - the token file must exist on the target host. The CSRF tokens changed value format
(nothing reads their shape, only equality).</p>
<p class="doc-body"><strong>Note.</strong> Nothing here is committed yet; the deploy gate
(<code>script/git/weekly_code_audit.py --deploy-check</code>, wired into
<code>script/test_gate.sh</code>) reports BLOCKED until these files are committed and the register is
republished, because a fixed row whose file is still dirty cannot be verified.</p>
</div>
