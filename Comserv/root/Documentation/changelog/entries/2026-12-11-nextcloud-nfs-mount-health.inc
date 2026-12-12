<div id="2026-12-11-nextcloud-nfs-mount-health" class="cl-entry">
<h3>2026-12-11 — Nextcloud 503 was a lost NFS mount, and neither page could see it</h3>
<p class="doc-body"><strong>What.</strong> cloud.computersystemconsulting.ca answered 503 with
<em>"Your data directory is invalid / not writable"</em>. The containers were Up the whole time.</p>
<p class="doc-body"><strong>Why.</strong> The data directory is an NFS mount on VM 100
(<code>192.168.1.175:/mnt/data/nextcloud &rarr; /mnt/ncdata</code>, fstab <code>_netdev,nofail</code>).
The VM and the NFS server rebooted together; <code>mnt-ncdata.mount</code> hit systemd's 90-second
limit, failed, and <code>nofail</code> let the boot finish. Docker then bind-mounted the empty local
directory left at the mountpoint, so Nextcloud found no <code>.ncdata</code> and had no write
permission. No data was lost and nothing was upgraded.</p>
<p class="doc-body"><strong>Fix in the app.</strong> Two blind spots closed. The Nextcloud dashboard
classified a non-2xx <code>status.php</code> as one line of text; it now reads the response body and
names the fault (<code>data_dir_invalid</code>, <code>data_dir_not_writable</code>,
<code>maintenance</code>, <code>db_unreachable</code>, <code>trusted_domain</code>) with the cause and
the commands that clear it, and logs the fault code so error audit sees the outage. The Docker page
gained the <code>nextcloud</code> target (VM 100, 192.168.1.16) with a data-volume panel: mount state,
NFS source, <code>.ncdata</code> marker, ownership, free space and <code>status.php</code>, plus a
guarded <em>Repair data volume</em> action (admin + session CSRF + confirm) that remounts
<code>/mnt/ncdata</code> and restarts <code>nextcloud-app-1</code> / <code>nextcloud-cron-1</code>.</p>
<p class="doc-body"><strong>Also shown.</strong> The stack runs the floating tag
<code>nextcloud:stable-apache</code>, which is how 34.0.6 arrived unannounced; the dashboard now flags
a floating image tag.</p>
<p class="doc-body"><strong>Files.</strong>
<code>Comserv/lib/Comserv/Util/NextcloudAdmin.pm</code>,
<code>Comserv/lib/Comserv/Controller/Admin/Nextcloud.pm</code>,
<code>Comserv/lib/Comserv/Controller/Admin/Docker.pm</code>,
<code>Comserv/lib/Comserv/Controller/Admin.pm</code>,
<code>Comserv/root/admin/infrastructure/nextcloud.tt</code>,
<code>Comserv/root/admin/docker/docker_containers.tt</code>.
Host side: <code>/usr/local/sbin/ncdata-mount</code> + <code>/etc/sudoers.d/comserv-ncdata</code>
on VM 100 (NOPASSWD for that one helper only).</p>
</div>
