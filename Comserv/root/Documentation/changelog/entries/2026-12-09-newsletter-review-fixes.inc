<div id="2026-12-09-newsletter-review-fixes" class="cl-entry">
<h3>2026-12-09 — Newsletter site move: exact issue matching, transaction, scoped public lookup</h3>
<p class="doc-body"><strong>What.</strong> Moving a newsletter to another SiteName now matches its issues by decoding the
<code>keywords</code> JSON and comparing <code>nl_pub_id</code> as a number, instead of a
<code>LIKE '%"nl_pub_id":5%'</code> test that also matched publications 50, 51, 500. The whole
publication save (mailing list, issue pages, publication row) runs inside one
<code>txn_do</code>, so a failure part-way can no longer leave the list and issues on the new site
while the publication stays on the old one. The public-issue fallback in <code>Pages.pm</code> now
searches the current site only (the CSC host may also look across sites), for active or published
public issues only, newest first, and a database error now falls through to the 404 page.
<code>page_code</code> is unique only within a site, so <code>rows =&gt; 1</code> is no longer arbitrary.
On a site move the stored subscription list id is now used when the form carries none, a list id
posted from the old site is ignored, and a failed save shows a short message instead of the raw error. <code>MySubscriptions.tt</code>
dropped <code>c.session.roles.match('editor')</code> (session roles are an arrayref, so the vmethod
never matched) and relies on <code>c.check_user_roles</code>.</p>
<p class="doc-body"><strong>Why.</strong> A reviewer gate on the newsletter commit flagged the LIKE
prefix collision as high severity: opening publication 5's edit page and saving it could reassign
issue pages belonging to publication 50 to the new site. The other three findings were ordering and
scoping holes around the same move.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/lib/Comserv/Controller/Newsletter.pm</code>,
<code>Comserv/lib/Comserv/Controller/Pages.pm</code>, <code>Comserv/root/mail/MySubscriptions.tt</code></p>
</div>
