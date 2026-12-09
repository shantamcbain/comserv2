<div id="2026-12-05-csc-newsletter-sitename" class="cl-entry">
<h3>2026-12-05 — CSC can change a newsletter SiteName</h3>
<p class="doc-body"><strong>What.</strong> Edit Newsletter shows a SiteName choice when the session site is CSC, and saving moves the newsletter, its issues, and its subscription list. The create-form site list puts the session site first.</p>
<p class="doc-body"><strong>Why.</strong> SiteName was a disabled field for everyone, so a newsletter saved as 3d could not be moved back to CSC from workstation.local. An unselected site list submits its first option, and 3d sorts before CSC.</p>
<p class="doc-body"><strong>Files.</strong> <code>lib/Comserv/Controller/Newsletter.pm</code>, <code>root/newsletter/publication_edit.tt</code></p>
</div>
