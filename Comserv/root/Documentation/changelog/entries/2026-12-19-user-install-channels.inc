<div id="2026-12-19-user-install-channels" class="cl-entry">
<h3>2026-12-19 — User install channels plan</h3>
<p class="doc-body"><strong>What.</strong> A plan for how a new site gets Comserv2 onto a machine.
Project <a href="/project/details?project_id=322">#322 INSTALL</a> with five sub-projects:
the contract (#323), a Docker image for a new site (#324), a GitHub checkout
plus one install script (#325), a Raspberry Pi image (#326), and blockchain
as a possible delivery method (#327). Apt, a Proxmox template, and an offline
bundle are named as candidates and have no sub-project.</p>
<p class="doc-body"><strong>Why.</strong> There was no project for a first install. Software Update System
#134 and Application upgrading #24 cover machines that already run it.
Release Engineering #311 cuts the image. Docker System #271 is the host we
already run. Apertum #321 is the move onto that chain. None of those is the
list of install channels.</p>
<p class="doc-body"><strong>Files.</strong> New
<code>root/Documentation/system/UserInstallChannels.tt</code>. No installer,
image, or script was added. <code>install_comserv.pl</code> and
<code>Installation.tt</code> were not changed.</p>
<p class="doc-body"><strong>Verified.</strong> The template renders through the documentation
verifier (anchors, flat doc links, no inline script). The project and todo
rows were read back from <code>GET /api/projects</code> and <code>GET /api/todos</code>.
The Documentation branch server on port 4008 was not running, so this page
was not fetched from a live Documentation URL.</p>
</div>
