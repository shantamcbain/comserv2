<div id="2026-12-11-nextcloud-html-volume-backup" class="cl-entry">
<h3>2026-12-11 — Nextcloud upgrades now snapshot the app volume, not just the database</h3>
<p class="doc-body"><strong>What.</strong> The Rebuild container button backed up MariaDB and nothing else. The html tree at
<code>/var/www/html</code> is the named Docker volume <code>nextcloud_html</code>, and it is where <code>config.php</code> and
<code>custom_apps</code> live — the store apps (<code>calendar</code>, <code>contacts</code>, <code>spreed</code>, plus
<code>openrouter_connector</code> and <code>regibase</code>). The image never carries those: its upgrade sync runs
<code>rsync --delete --exclude-from=/upgrade.exclude</code>, and <code>/custom_apps/</code> is in that exclude list. So the volume
is the only copy of that code, while the database keeps listing the apps as enabled. A rebuild that lost the volume would come up
"healthy" with every app missing.</p>
<p class="doc-body"><strong>What the button does now.</strong> Before <code>docker compose pull</code> it tars the volume with the
running image's own <code>tar</code> (<code>docker run --rm --entrypoint tar</code>, because the image entrypoint would print setup
chatter into the archive), gzips on the host, and copies the archive into the data volume as <code>www-data</code> — the same
path and the same reason as the database dump (<code>ubuntu</code> cannot write the <code>33:33 0770</code> mount):
<code>/mnt/ncdata/upgrade-backups/nextcloud-html-&lt;utc&gt;.tar.gz</code>. Both dump kinds are pruned after 14 days.</p>
<p class="doc-body"><strong>Guards.</strong> No image reference, a tar that exits non-zero, an archive under 2&nbsp;MB, a gzip
failure, or a copy into the volume that lands under 1&nbsp;KB all abort with a named <code>FATAL=</code>/<code>HTML_BACKUP=</code>
code and <em>before</em> the pull, exactly as the database dump already did. The archive path is reported back in the JSON as
<code>html_backup</code> beside <code>backup</code>, so the response says which of the two snapshots it took.</p>
<p class="doc-body"><strong>Docs.</strong> <code>NextcloudSetup.tt</code> now names the volume instead of calling it "a Docker
volume", records that store apps live in <code>custom_apps</code> and survive image updates because of that exclude, lists the
apps actually installed, and stops describing the release as 34.0.6 with "do not move to 35.x" — the instance has been on
35.0.4.3 since 2026-12-11 17:49 UTC. The three-part backup still has one manual leg: the NFS data copy (#2832).</p>
<p class="doc-body"><strong>Files.</strong>
<code>Comserv/lib/Comserv/Controller/Admin/Docker.pm</code> (<code>$NC_HTML_VOL</code>, dump block in
<code>_nc_upgrade_script</code>, <code>html_backup</code> in the JSON),
<code>Comserv/root/Documentation/NextcloudSetup.tt</code>.</p>
</div>
