<div id="2026-12-05-blocking-findings-remediated" class="cl-entry">
<h3>2026-12-05 — Eight blocking code-audit findings fixed, duplicates collapsed</h3>
<p class="doc-body"><strong>What.</strong> The weekly code audit reported <em>DEPLOY BLOCKED</em> with eight
findings. All eight are now fixed in the tree: the P1 admin bypass and unparameterised DDL in
Schema Comparison, predictable credential/token generation, interpolated GRANT SQL, and three
stored/reflected XSS sinks. Alongside them the audit's copy-paste list was acted on where it
mattered for security: five copies of <code>_is_admin</code> and two of <code>_require_login</code>
across six controllers now delegate to one module.</p>
<p class="doc-body"><strong>Why.</strong> A committed deploy would have shipped a reachable
<code>DROP COLUMN</code> for any logged-in account, reset tokens with guessable entropy, and
persistent script injection in the staff helpdesk console and two todo/workshop views. Fixing the
authorisation copies in one controller while the others kept their own body would have left the
same hole three more times.</p>
<p class="doc-body"><strong>How.</strong></p>
<ul class="doc-body">
<li><code>Comserv::Util::SqlIdent</code> (new) is the single place a request identifier may pass
through: <code>check()</code> accepts <code>name</code> or <code>db.name</code> only,
<code>quote_value()</code> quotes literals. Every DDL and <code>DESCRIBE</code> sink in
<code>SchemaComparison.pm</code> and <code>Admin.pm</code> uses it, and
<code>remove_field_from_table</code> now requires <code>AdminAuth->check_admin_access</code> on top
of the controller's existing <code>begin()</code>.</li>
<li><code>Comserv::Util::AuthGuard</code> (new) is the one implementation of the admin test and the
login redirect. <code>is_admin($c, owner =&gt; 1)</code> keeps the Shop/CustomerOrder behaviour
(<code>admin</code> role or the site owner), <code>is_admin($c, site_admin =&gt; 1)</code> keeps the
Currency/Membership behaviour (<code>admin</code> or <code>site_admin</code>, username required).
The two variants are deliberately not merged into one policy — that is a separate decision — but
there is now one body each and the local subs are one-line delegations, so the 23 call sites are
untouched.</li>
<li>CSPRNG: <code>UserVerification</code> draws the 6-digit setup code and the 32-hex reset token
from <code>Crypt::URandom</code> (shapes unchanged), and
<code>Api::_generate_random_token</code> uses rejection sampling over its existing 64-character
alphabet.</li>
<li>Escaping: <code>Workshops.tt</code> (date_from/date_to), <code>Planning.tt</code>
(subject/status/due_date) and <code>ticket_view.tt</code> (sender name/email/type, including two
class attributes) now use <code>| html</code>.</li>
<li><code>script/test_gate.sh</code> now runs <code>weekly_code_audit.py --deploy-check</code>, so a
deploy is refused while the register reports a blocking finding. A fix is only counted as fixed
once it is committed — until then the register says "fix written but uncommitted" and stays
blocked.</li>
</ul>
<p class="doc-body"><strong>Verification.</strong> <code>perl -Ilib -c</code> clean on the twelve
touched modules; independent behavioural test of AuthGuard 13/13; SqlIdent rejects 9 hostile
identifiers and accepts 3 valid ones; 5000 API tokens all distinct, 32 chars, same alphabet; 1000
reset tokens all unique, 32 hex; hostile <code>&lt;script&gt;</code>/<code>&lt;img onerror&gt;</code>
renders come out escaped in both templates that parse. <code>t/controller_Currency.t</code>,
<code>t/controller_Membership.t</code>, <code>t/controller_Membership_Admin.t</code>,
<code>t/controller_Payment.t</code>, <code>t/login_return.t</code>,
<code>t/password_upgrade.t</code>, <code>t/schema_compare_numeric_default.t</code>,
<code>t/schema_comparison_bug_fix_verification.t</code>,
<code>t/schema_comparison_field_equivalence.t</code> and <code>t/api_todo_auth.t</code>
pass (364 tests). Two test files still fail for pre-existing reasons:
<code>t/controller_Admin_SchemaComparison.t</code> asserts a method that does not exist at HEAD, and
<code>t/controller_WorkShop.t</code> cannot load <code>Crypt::OpenSSL::AES</code> on this perl.</p>
<p class="doc-body"><strong>Still open.</strong> The setup-code attempt counter (needs a place to
count), the LAN trust in <code>_api_local_ok</code>, <code>Coding.pm</code> <code>qx()</code>, the
<code>eval</code> around <code>result_name</code>, and 90 oversized files holding 22 findings.</p>
<p class="doc-body"><strong>Files.</strong>
<code>lib/Comserv/Util/SqlIdent.pm</code> (new),
<code>lib/Comserv/Util/AuthGuard.pm</code> (new),
<code>lib/Comserv/Util/UserVerification.pm</code>,
<code>lib/Comserv/Controller/Api.pm</code>,
<code>lib/Comserv/Controller/Admin.pm</code>,
<code>lib/Comserv/Controller/Admin/SchemaComparison.pm</code>,
<code>lib/Comserv/Controller/Shop.pm</code>,
<code>lib/Comserv/Controller/CustomerOrder.pm</code>,
<code>lib/Comserv/Controller/Currency.pm</code>,
<code>lib/Comserv/Controller/Membership.pm</code>,
<code>lib/Comserv/Controller/Membership/Admin.pm</code>,
<code>lib/Comserv/Controller/Payment.pm</code>,
<code>root/WorkShops/Workshops.tt</code>,
<code>root/admin/documentation/Planning.tt</code>,
<code>root/CSC/HelpDesk/ticket_view.tt</code>,
<code>script/test_gate.sh</code>,
<code>script/git/render_register.pl</code> (new).</p>
</div>
