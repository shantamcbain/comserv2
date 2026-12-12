<div id="2026-12-11-nextcloud-update-check-and-rebuild" class="cl-entry">
<h3>2026-12-11 — Nextcloud dashboard: update availability, and a guarded rebuild button</h3>
<p class="doc-body"><strong>What.</strong> The Nextcloud dashboard said nothing about releases, so the stack sat on
34.0.6.2 while <code>35.0.4</code> had been stable for weeks. It now shows installed vs. newest stable release and,
when one exists, a <em>Rebuild container</em> button.</p>
<p class="doc-body"><strong>Where the version comes from.</strong> Not the in-app updater (the official image disables
it: the entrypoint runs <code>occ upgrade</code> when the image major is newer). The newest numbered
<code>M.m.p-apache</code> tag in Docker Hub's tag list is the newest stable release, cached for 15 minutes in
<code>/tmp/comserv_nc_release.json</code> so page loads do not hammer the registry. The floating
<code>stable-apache</code> tag is what this deployment actually pulls, so the page says that too.</p>
<p class="doc-body"><strong>What the button does.</strong> <code>POST /admin/docker/nextcloud/upgrade</code>
(admin, session CSRF, explicit <code>confirm=upgrade</code>, browser confirm dialog) over SSH to VM 100:
refuse unless the data volume is mounted and 10&nbsp;GB are free; <code>mysqldump</code> the database to
<code>/mnt/ncdata/upgrade-backups/nextcloud-db-&lt;utc&gt;.sql.gz</code> and fail if the dump is under 1&nbsp;MB;
<code>docker compose pull app</code>; <code>docker compose up -d --force-recreate app cron</code>; then poll
<code>status.php</code> for up to 8 minutes until <code>needsDbUpgrade</code> is false, and return before/after
versions.</p>
<p class="doc-body"><strong>Guards, learned the hard way while running it for real.</strong> <code>mysqldump</code> does not
exist in <code>mariadb:11.4</code> (it ships <code>mariadb-dump</code>); the script probes for either. The dump is written
to the VM's disk and then piped into the data volume as <code>www-data</code>, because <code>ubuntu</code> cannot write
to a <code>33:33 0770</code> mount. The VM's root LV was only 10&nbsp;GB with 1.7&nbsp;GB free while the release image
needs ~2.1&nbsp;GB, so the script now refuses to pull with under 3&nbsp;GB free on <code>/var/lib/docker</code> and
aborts before recreating anything if the pull fails. The VM had 8.2&nbsp;GB sitting unallocated inside its volume
group, so <code>lvextend -l +100%FREE</code> + online <code>resize2fs</code> took the root filesystem to 18&nbsp;GB
(9.5&nbsp;GB free) — no probing, no reboot.</p>
<p class="doc-body"><strong>Upgrade performed 2026-12-11 17:49 UTC.</strong> 34.0.6.2 &rarr; 35.0.4.3 via this exact path:
backup <code>nextcloud-db-20261211-174956.sql.gz</code>, pull, recreate, <code>occ upgrade</code> in the entrypoint.
Verified after: <code>status.php</code> internal and public both report 35.0.4.3, <code>occ status</code> installed
with <code>needsDbUpgrade: false</code>, users <code>cscadmin</code> and <code>Shanta</code> present, data volume still
177&nbsp;MB with <code>.ncdata</code> intact, all five containers up. The 34 image is kept as
<code>nextcloud:34.0.6.2-rollback</code>.</p>
<p class="doc-body"><strong>Bug found on the way.</strong> <code>_public_status</code> had never worked from this
app: the dev perl has no <code>Net::SSLeay</code> (LWP answers 501 "Protocol scheme 'https' is not supported"),
and from the prod container Cloudflare answers the app's own request for the public hostname with <strong>403</strong>.
Either way a healthy instance looked dead. The probe now tries <code>http://192.168.1.16:8080/status.php</code>
(the origin, no CDN) first and falls back to the public URL.</p>
<p class="doc-body"><strong>Files.</strong>
<code>Comserv/lib/Comserv/Util/NextcloudAdmin.pm</code> (<code>latest_release</code>, <code>_parse_hub_tags</code>,
<code>update_check</code>, probe list),
<code>Comserv/lib/Comserv/Controller/Admin/Nextcloud.pm</code> (stashes <code>update</code>),
<code>Comserv/lib/Comserv/Controller/Admin/Docker.pm</code> (<code>nextcloud_upgrade</code>),
<code>Comserv/root/admin/infrastructure/nextcloud.tt</code>.</p>
</div>
