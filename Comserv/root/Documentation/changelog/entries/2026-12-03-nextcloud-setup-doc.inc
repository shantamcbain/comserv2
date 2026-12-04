<div id="2026-12-03-nextcloud-setup-doc" class="cl-entry">
<h3>2026-12-03 - Self-hosted Nextcloud setup runbook</h3>
<p class="doc-body"><strong>What.</strong> New page <code>Documentation/NextcloudSetup.tt</code> records the live Nextcloud architecture: VM 100 at 192.168.1.16, the Docker Compose services, the Cloudflare Tunnel <code>cloud</code> with route <code>http://app:80</code>, <code>trusted_domains</code> and overwrite settings, the Sunfire NFS data directory and the <code>root_squash</code> gotcha, occ app install, the backup plan (not yet implemented), and the "back up before 35.x" update policy. No secrets.</p>
<p class="doc-body"><strong>Why.</strong> Shanta confirmed <code>https://cloud.computersystemconsulting.ca/status.php</code> returns 200 from her workstation at 7:09 AM PT on 3 Dec 2026. The setup lived only in chat and todos; the application docs needed a single runbook under P315.</p>
<p class="doc-body"><strong>Files.</strong> <code>Comserv/root/Documentation/NextcloudSetup.tt</code>, <code>Comserv/root/Documentation/changelog/entries/2026-12-03-nextcloud-setup-doc.inc</code>.</p>
</div>
