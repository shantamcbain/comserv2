package Comserv::Util::NextcloudAdmin;

use strict;
use warnings;

use JSON::MaybeXS qw(decode_json encode_json);
use LWP::UserAgent;
use HTTP::Request::Common qw(GET POST PUT);
use URI::Escape qw(uri_escape);
use Comserv::Util::Logging;
use Comserv::Util::Encryption;

# cscadmin's Nextcloud app password lives in ency.app_secrets, encrypted.
# Ciphertext uses the existing proxmox encryption key: a new namespace has no
# key file on this host, and Encryption refuses to invent one. The admin user
# name is not a secret. The host is fixed so this client cannot be pointed at
# another server. No occ, no SSH, no shell.

my $logging = Comserv::Util::Logging->instance;
my $ENCY_DBH;
my $ENC_NS = 'proxmox';
my $BASE   = 'https://cloud.computersystemconsulting.ca';
my $PASS_KEY = 'nextcloud_app_password';
my $USER_KEY = 'nextcloud_admin_user';
my $DEFAULT_USER = 'cscadmin';
my $LIST_CAP = 200;

sub base_url { $BASE }

sub normalize_userid {
    my ($id) = @_;
    return '' unless defined $id;
    $id =~ s/^\s+|\s+$//g;
    return $id =~ /\A[A-Za-z0-9._@-]{1,64}\z/ ? $id : '';
}


# Groups this dashboard may assign when creating a user. The Nextcloud
# "admin" group is never assignable here, even if it exists on the server.
sub _is_reserved_group {
    my ($name) = @_;
    return 0 unless defined $name && !ref $name;
    return lc($name) eq 'admin' ? 1 : 0;
}

# Parse a comma-separated group field. Returns ([@names], undef) or (undef, $error).
sub parse_group_list {
    my ($raw) = @_;
    $raw = '' unless defined $raw && !ref $raw;
    my @wanted;
    my %seen;
    for my $part (split /,/, $raw) {
        $part =~ s/^\s+|\s+$//g;
        next unless length $part;
        return (undef, 'A group name is not valid.')
            unless $part =~ /\A[A-Za-z0-9 _.-]{1,64}\z/;
        return (undef, 'The Nextcloud admin group cannot be assigned from this dashboard. The user was not created.')
            if _is_reserved_group($part);
        next if $seen{$part}++;
        push @wanted, $part;
    }
    return (\@wanted, undef);
}

# Allow-list: existing server groups minus reserved names (admin).
sub assignable_group_names {
    my ($existing) = @_;
    $existing = [] unless ref $existing eq 'ARRAY';
    my @out;
    my %seen;
    for my $name (@$existing) {
        next unless defined $name && !ref $name;
        next if _is_reserved_group($name);
        next unless $name =~ /\A[A-Za-z0-9 _.-]{1,64}\z/;
        next if $seen{$name}++;
        push @out, $name;
    }
    return \@out;
}

# Requested groups must be on the allow-list. Returns undef or an error string.
sub reject_unassignable_groups {
    my ($wanted, $existing) = @_;
    $wanted = [] unless ref $wanted eq 'ARRAY';
    my %allowed = map { $_ => 1 } @{ assignable_group_names($existing) };
    for my $name (@$wanted) {
        return 'The Nextcloud admin group cannot be assigned from this dashboard. The user was not created.'
            if _is_reserved_group($name);
        return 'That group cannot be assigned from this dashboard. The user was not created.'
            unless $allowed{$name};
    }
    return undef;
}

sub _ency_dbh {
    if ($ENCY_DBH && eval { $ENCY_DBH->ping }) {
        return $ENCY_DBH;
    }
    $ENCY_DBH = undef;
    require Comserv::Model::RemoteDB;
    my $remote = Comserv::Model::RemoteDB->new();
    my $info = $remote->get_connection_info('ency');
    die "No ency database connection available\n" unless $info && $info->{config};
    my $conn = $info->{config};
    my $driver = 'MariaDB';
    eval { require DBD::MariaDB; 1 } or do {
        require DBD::mysql;
        $driver = 'mysql';
    };
    my $host = $conn->{host} || '127.0.0.1';
    $host = '127.0.0.1' if $host eq 'localhost';
    my $dsn = "dbi:$driver:database=$conn->{database};host=$host;port=" . ($conn->{port} || 3306);
    require DBI;
    $ENCY_DBH = DBI->connect($dsn, $conn->{username}, $conn->{password}, {
        RaiseError => 1,
        PrintError => 0,
        AutoCommit => 1,
    }) or die "Cannot connect to ency for app_secrets\n";
    return $ENCY_DBH;
}

sub _select {
    my ($key) = @_;
    my $dbh = _ency_dbh();
    my $sth = $dbh->prepare('SELECT secret_value FROM app_secrets WHERE secret_key = ?');
    $sth->execute($key);
    my ($value) = $sth->fetchrow_array;
    return defined $value ? $value : '';
}

sub _upsert {
    my ($key, $value, $description, $by) = @_;
    my $dbh = _ency_dbh();
    my $who = $by && $by =~ /\A[A-Za-z0-9_.-]{1,80}\z/ ? $by : 'nextcloud';
    my $sth = $dbh->prepare(
        'INSERT INTO app_secrets (secret_key, secret_value, description, updated_by)
         VALUES (?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE secret_value = VALUES(secret_value),
                                 description = VALUES(description),
                                 updated_by = VALUES(updated_by)'
    );
    $sth->execute($key, $value, $description, $who);
    return 1;
}

sub admin_user {
    my $stored = eval { _select($USER_KEY) };
    if ($@) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'admin_user',
            'Cannot read Nextcloud admin user name from app_secrets');
        return $DEFAULT_USER;
    }
    my $name = normalize_userid($stored);
    return $name || $DEFAULT_USER;
}

sub credential_state {
    my $stored = eval { _select($PASS_KEY) };
    if ($@) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'credential_state',
            'Cannot read Nextcloud app password row from app_secrets');
        return 'unreadable';
    }
    return 'missing' unless defined $stored && $stored =~ /\AENC:/;
    my $plain = eval { Comserv::Util::Encryption->decrypt($stored, $ENC_NS) };
    if ($@ || !defined $plain || $plain !~ /\S/) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'credential_state',
            'Nextcloud app password is stored but did not decrypt');
        return 'unreadable';
    }
    return 'ready';
}

sub _load_password {
    return '' unless credential_state() eq 'ready';
    my $stored = eval { _select($PASS_KEY) };
    return '' if $@ || !defined $stored;
    my $plain = eval { Comserv::Util::Encryption->decrypt($stored, $ENC_NS) };
    return '' if $@ || !defined $plain;
    return $plain;
}

sub save_credentials {
    my ($password, $user, $by) = @_;
    return { ok => 0, error => 'App password was empty. Nothing was saved.' }
        unless defined $password && $password =~ /\S/;
    return { ok => 0, error => 'App password must be 8 to 200 characters with no line breaks.' }
        if $password =~ /[\r\n]/ || length($password) < 8 || length($password) > 200;
    my $name = normalize_userid($user) || $DEFAULT_USER;
    my $enc = eval { Comserv::Util::Encryption->encrypt($password, $ENC_NS) };
    if ($@ || !$enc || $enc !~ /\AENC:/) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'save_credentials',
            'Nextcloud app password was not saved: encryption failed');
        return { ok => 0, error => 'App password was not saved. Encryption failed.' };
    }
    my $ok = eval { _upsert($PASS_KEY, $enc, 'Nextcloud admin app password', $by); 1 };
    if (!$ok || $@) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'save_credentials',
            'Nextcloud app password was not saved: database write failed');
        return { ok => 0, error => 'App password was not saved. Database write failed.' };
    }
    my $name_ok = eval { _upsert($USER_KEY, $name, 'Nextcloud admin user name', $by); 1 };
    if (!$name_ok || $@) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'save_credentials',
            'Nextcloud app password was stored but the admin user name was not');
        return { ok => 0, error => 'App password was stored, but the admin user name was not.' };
    }
    $logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'save_credentials',
        'Stored encrypted Nextcloud app password in app_secrets');
    return { ok => 1 };
}

sub _ua {
    my $ua = LWP::UserAgent->new(
        timeout      => 20,
        max_redirect => 2,
        ssl_opts     => { verify_hostname => 1 },
    );
    $ua->agent('Comserv-NextcloudAdmin/1.0');
    $ua->max_size(1_000_000);
    return $ua;
}

sub _safe_msg {
    my ($msg, $secret) = @_;
    $msg = 'Nextcloud returned an error.' unless defined $msg && $msg =~ /\S/;
    $msg =~ s/\s+/ /g;
    if (defined $secret && length $secret >= 4) {
        my $q = quotemeta($secret);
        $msg =~ s/$q/[redacted]/g;
    }
    return substr($msg, 0, 200);
}

# ── Deployment facts for VM 100 (cloud, 192.168.1.16) ──
# Verified 2026-12-11 against /home/ubuntu/nextcloud/docker-compose.yml and /etc/fstab.
# This page still runs no occ, no SSH and no docker: these are static facts about the
# deployment, used to explain a failure and to say which command fixes it.
my %DEPLOY = (
    host        => '192.168.1.16',
    compose_dir => '/home/ubuntu/nextcloud',
    datadir     => '/mnt/ncdata',
    nfs_source  => '192.168.1.175:/mnt/data/nextcloud',
    image_tag   => 'nextcloud:stable-apache',
    app_ctr     => 'nextcloud-app-1',
    cron_ctr    => 'nextcloud-cron-1',
);

sub deploy_facts {
    my $tag = $DEPLOY{image_tag};
    # A tag without a version digit (stable-apache, latest, apache) moves under us:
    # that is how 34.0.6 arrived with nothing recording it.
    my $floating = ($tag =~ m{:[^/]*\d}) ? 0 : 1;
    return { %DEPLOY, image_floating => $floating };
}

# ── Is there a newer release? ──
# The update question for a Docker deployment is "what would docker compose pull install?",
# so the source of truth is Docker Hub's tag list, not Nextcloud's in-app updater (which is
# disabled on the official image anyway: the entrypoint runs occ upgrade when the image
# major is newer than the installed one). The newest M.m.p-apache tag is the newest stable
# release; the floating stable-apache tag is what this deployment actually pulls.
my $HUB_REPO      = 'https://hub.docker.com/v2/repositories/library/nextcloud/tags';
my $RELEASE_CACHE = '/tmp/comserv_nc_release.json';
my $RELEASE_TTL   = 900;   # 15 min, so a page reload does not hammer Docker Hub

sub _v_cmp {
    my ($a, $b) = @_;
    for my $i (0 .. 2) {
        my $d = ($a->[$i] // 0) - ($b->[$i] // 0);
        return $d <=> 0 if $d;
    }
    return 0;
}

sub latest_release {
    my $cached;
    if (-f $RELEASE_CACHE && time() - (stat _)[9] < $RELEASE_TTL) {
        if (open(my $fh, '<', $RELEASE_CACHE)) {
            local $/; my $raw = <$fh>; close $fh;
            my $d = eval { decode_json($raw) } if defined $raw && length $raw;
            return $d if $d && $d->{ok};
        }
    }

    my $res = eval { _ua()->request(GET("$HUB_REPO?page_size=25&ordering=last_updated", Accept => 'application/json')) };
    unless ($res && $res->is_success) {
        # Worth naming the transport failure: "HTTP 501 Protocol scheme 'https' is not
        # supported" means this perl has no Net::SSLeay, not that Docker Hub is down.
        my $why = !$res            ? ($@ || 'no response')
                : $res->code == 403 ? 'HTTP 403 (registry or proxy refused this host)'
                :                     'HTTP ' . $res->code . ' ' . $res->message;
        return { ok => 0, error => "Docker Hub tag list request failed: $why" };
    }

    my $out = _parse_hub_tags($res->decoded_content);
    if ($out->{ok}) {
        if (open(my $fh, '>', $RELEASE_CACHE)) { print $fh encode_json($out); close $fh }
    }
    return $out;
}

# Split out so the parser can be exercised against a saved Docker Hub payload without
# a network round trip (the dev perl here has no Net::SSLeay, so https is unavailable).
sub _parse_hub_tags {
    my ($raw) = @_;
    my $data = eval { decode_json($raw // '') };
    return { ok => 0, error => 'Docker Hub returned a body this could not parse' } unless $data;

    my ($best, $stable);
    for my $t (@{ $data->{results} || [] }) {
        my $name = $t->{name} // '';
        if ($name =~ m{^(\d+)\.(\d+)\.(\d+)-apache$}) {
            my @v = ($1, $2, $3);
            $best = { v => \@v, version => "$1.$2.$3", tag => $name,
                      updated => substr($t->{last_updated} // '', 0, 10) }
                if !$best || _v_cmp(\@v, $best->{v}) > 0;
        }
        elsif ($name eq 'stable-apache') {
            $stable = { tag => $name, updated => substr($t->{last_updated} // '', 0, 10) };
        }
    }

    return $best
        ? { ok => 1, %$best, stable => $stable }
        : { ok => 0, error => 'No numbered -apache tag among the newest 25 Docker Hub tags' };
}

# Compared against the version status.php reported. state is one of
# major / minor / patch / current / unknown.
sub update_check {
    my ($installed) = @_;
    my $rel = latest_release();
    my %out = (installed => ($installed // ''), state => 'unknown', latest => '',
               latest_tag => '', updated => '', tag => $DEPLOY{image_tag}, error => '');
    unless ($rel->{ok}) { $out{error} = $rel->{error}; return \%out }
    @out{qw(latest latest_tag updated)} = @{$rel}{qw(version tag updated)};
    $out{stable_updated} = $rel->{stable}{updated} // '';
    if (($installed // '') =~ m{^(\d+)\.(\d+)\.(\d+)}) {
        my @cur = ($1, $2, $3);
        my $cmp = _v_cmp($rel->{v}, \@cur);
        $out{state} = $cmp <= 0 ? 'current'
            : ($rel->{v}[0] > $cur[0] ? 'major'
            : ($rel->{v}[1] > $cur[1] ? 'minor' : 'patch'));
        $out{installed_major} = $cur[0];
        $out{latest_major}    = $rel->{v}[0];
    }
    return \%out;
}

# Fault classes for a non-2xx status.php. Nextcloud puts the real reason in the HTML
# body; the old code threw it away and reported only "HTTP 503", which is a dead end.
my %FAULT = (
    data_dir_invalid => {
        title => 'Data directory invalid',
        cause => 'The configured data directory has no .ncdata marker, so Nextcloud refuses to serve it. '
               . 'On VM 100 that directory is an NFS mount: when the mount is missing, Docker bind-mounts an '
               . 'empty local folder in its place and this is exactly what you see.',
        fix => [
            "ssh ubuntu\@$DEPLOY{host} 'findmnt /mnt/ncdata'   # empty output = NFS not mounted",
            "ssh ubuntu\@$DEPLOY{host} 'sudo systemctl restart mnt-ncdata.mount'",
            "ssh ubuntu\@$DEPLOY{host} 'docker restart $DEPLOY{app_ctr} $DEPLOY{cron_ctr}'",
            'Then reload this page. Do NOT create .ncdata in an empty directory: that hides the fault and points Nextcloud at nothing.',
        ],
    },
    data_dir_not_writable => {
        title => 'Data directory not writable',
        cause => 'The web user (www-data, uid 33) cannot write to the data directory. Either the mount is missing '
               . '(so the path is a root-owned local directory) or its ownership changed.',
        fix => [
            "ssh ubuntu\@$DEPLOY{host} 'findmnt /mnt/ncdata'",
            "ssh ubuntu\@$DEPLOY{host} 'sudo systemctl restart mnt-ncdata.mount'",
            "ssh ubuntu\@$DEPLOY{host} 'docker restart $DEPLOY{app_ctr} $DEPLOY{cron_ctr}'",
            'Expected ownership on the export: 33:33, mode 770.',
        ],
    },
    maintenance => {
        title => 'Maintenance mode',
        cause => 'Nextcloud is in maintenance mode: an upgrade was started and not finished, or it was enabled by hand.',
        fix => [
            "ssh ubuntu\@$DEPLOY{host} 'docker exec -u www-data $DEPLOY{app_ctr} php occ maintenance:mode --off'",
            'If an upgrade was interrupted, run occ upgrade instead of switching maintenance off.',
        ],
    },
    db_unreachable => {
        title => 'Database unreachable',
        cause => 'Nextcloud cannot reach MariaDB (nextcloud-db-1) on the cloud VM.',
        fix => [
            "ssh ubuntu\@$DEPLOY{host} 'docker ps --filter name=nextcloud-db-1'",
            "ssh ubuntu\@$DEPLOY{host} 'docker logs --tail 50 nextcloud-db-1'",
        ],
    },
    trusted_domain => {
        title => 'Untrusted domain',
        cause => 'The requested hostname is not in trusted_domains in config.php.',
        fix => [ "Add the hostname to trusted_domains in $DEPLOY{compose_dir} config and restart $DEPLOY{app_ctr}." ],
    },
    unknown => {
        title => 'Instance not answering',
        cause => 'status.php returned an error whose body did not match a known fault, or no body at all '
               . '(container down, Cloudflare tunnel down, or a proxy error page).',
        fix => [
            "ssh ubuntu\@$DEPLOY{host} 'docker ps --filter name=nextcloud-'",
            "ssh ubuntu\@$DEPLOY{host} 'docker logs --tail 50 $DEPLOY{app_ctr}'",
        ],
    },
);

sub fault_detail {
    my ($code) = @_;
    my $d = $FAULT{$code} || $FAULT{unknown};
    return { fault => ($FAULT{$code} ? $code : 'unknown'), %$d };
}

sub classify_status_body {
    my ($body, $code) = @_;
    my $text = defined $body ? $body : '';
    my $version = ($text =~ m{/server/(\d+)/go\.php}) ? $1 : '';
    my @found;
    push @found, 'data_dir_invalid'      if $text =~ /data directory is invalid/i;
    push @found, 'data_dir_not_writable' if $text =~ /not writable|write access to the root directory/i;
    push @found, 'maintenance'           if $text =~ /maintenance mode/i;
    push @found, 'db_unreachable'        if $text =~ /connect to the database|Error while trying to connect/i;
    push @found, 'trusted_domain'        if $text =~ /not a trusted domain/i;
    my $fault = $found[0] || 'unknown';
    return { fault => $fault, also => [ @found[1 .. $#found] ], version => $version, http => $code || 0 };
}

# Probe the origin on the LAN first, then the public hostname. Cloudflare answers the
# app's own requests for the public URL with 403 (proved from the prod container), and a
# perl built without Net::SSLeay cannot speak https at all: either way the health check
# would report "not answering" while the instance was perfectly healthy.
my @STATUS_URLS = ('http://192.168.1.16:8080/status.php', "$BASE/status.php");

sub _public_status {
    my ($res, $url_used);
    for my $url (@STATUS_URLS) {
        my $r = eval { _ua()->request(GET($url, Accept => 'application/json')) };
        next unless $r;
        ($res, $url_used) = ($r, $url);
        last if $r->is_success;
    }
    unless ($res) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_public_status',
            'Nextcloud status.php unreachable on every probe URL');
        return { ok => 0, error => 'status.php unreachable', fault => 'unknown',
                 title => fault_detail('unknown')->{title}, cause => fault_detail('unknown')->{cause},
                 fix => fault_detail('unknown')->{fix}, http => 0, also => [],
                 docs => 'https://docs.nextcloud.com/server/latest/admin_manual/' };
    }
    unless ($res->is_success) {
        my $code = $res->code || 0;
        my $body = $res->decoded_content || '';
        my $cls  = classify_status_body($body, $code);
        my $d    = fault_detail($cls->{fault});
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_public_status',
            "Nextcloud status.php HTTP $code fault=$d->{fault} probe=$url_used running=" . ($cls->{version} || '?'));
        return {
            ok      => 0,
            error   => 'HTTP ' . $code . ' - ' . $d->{title},
            fault   => $d->{fault},
            title   => $d->{title},
            cause   => $d->{cause},
            fix     => $d->{fix},
            docs    => 'https://docs.nextcloud.com/server/' . ($cls->{version} || 'latest') . '/admin_manual/',
            version => $cls->{version} || '',
            also    => $cls->{also},
            http    => $code,
        };
    }
    my $data = eval { decode_json($res->decoded_content) };
    if ($@ || ref $data ne 'HASH') {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_public_status',
            'Nextcloud status.php was not JSON');
        return { ok => 0, error => 'status.php did not return JSON.' };
    }
    return {
        ok            => 1,
        error         => '',
        installed     => $data->{installed} ? 1 : 0,
        maintenance   => $data->{maintenance} ? 1 : 0,
        needs_upgrade => $data->{needsDbUpgrade} ? 1 : 0,
        version       => $data->{versionstring} || $data->{version} || '',
        product       => $data->{productname} || 'Nextcloud',
    };
}

sub _list_of {
    my ($value) = @_;
    return [] unless defined $value;
    my @raw = ref $value eq 'ARRAY' ? @$value : ($value);
    my @clean;
    for my $item (@raw) {
        next if ref $item;
        next unless defined $item && $item =~ /\S/;
        $item =~ s/^\s+|\s+$//g;
        push @clean, $item if length $item <= 128;
    }
    return \@clean;
}

sub _ocs {
    my ($method, $path, $form) = @_;
    my $password = _load_password();
    return { ok => 0, error => 'No Nextcloud app password is stored.', http => 0 }
        unless length $password;
    my $url = $BASE . $path;
    $url .= ($url =~ /\?/ ? '&' : '?') . 'format=json';
    my $req;
    if ($method eq 'GET') {
        $req = GET($url, Accept => 'application/json');
    } elsif ($method eq 'POST') {
        $req = POST($url, Accept => 'application/json', Content => $form || []);
    } elsif ($method eq 'PUT') {
        $req = PUT($url, Accept => 'application/json', Content => $form || []);
    } else {
        return { ok => 0, error => 'Unsupported request.', http => 0 };
    }
    $req->header('OCS-APIRequest' => 'true');
    $req->authorization_basic(admin_user(), $password);
    my $res = _ua()->request($req);
    my $code = $res->code || 0;
    if ($code == 401 || $code == 403) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_ocs',
            "Nextcloud OCS rejected credentials HTTP $code");
        return { ok => 0, error => 'Nextcloud rejected the app password.', http => $code };
    }
    my $body = $res->decoded_content // '';
    if ($body =~ /\A\s*</) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_ocs',
            "Nextcloud OCS returned XML HTTP $code");
        return { ok => 0, error => 'Nextcloud did not return JSON.', http => $code };
    }
    my $json = eval { decode_json($body) } if length $body;
    if ($@ || ref $json ne 'HASH' || ref $json->{ocs} ne 'HASH') {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_ocs',
            "Nextcloud OCS response was not usable HTTP $code");
        return { ok => 0, error => "Nextcloud request failed (HTTP $code).", http => $code };
    }
    my $meta = $json->{ocs}{meta} || {};
    my $statuscode = $meta->{statuscode} || 0;
    my $msg = _safe_msg($meta->{message}, $password);
    unless ($statuscode == 100 || $statuscode == 200) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_ocs',
            "Nextcloud OCS status $statuscode HTTP $code");
        return { ok => 0, error => $msg, http => $code, data => $json->{ocs}{data} };
    }
    return { ok => 1, error => '', http => $code, data => $json->{ocs}{data} };
}

sub _names {
    my ($result, $key) = @_;
    return ([], 0, $result->{error} || 'Could not load the list.') unless $result->{ok};
    my $data = ref $result->{data} eq 'HASH' ? $result->{data} : {};
    my $all = _list_of($data->{$key});
    my $count = scalar @$all;
    my @shown = @$all > $LIST_CAP ? @$all[0 .. $LIST_CAP - 1] : @$all;
    return (\@shown, $count, '');
}

sub snapshot {
    my (%opt) = @_;
    my $status = eval { _public_status() };
    if ($@ || ref $status ne 'HASH') {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'snapshot',
            'Nextcloud status check failed');
        $status = { ok => 0, error => 'Status check failed.' };
    }
    my $state = eval { credential_state() } || 'unreadable';
    my $out = {
        base_url            => $BASE,
        admin_user          => eval { admin_user() } || $DEFAULT_USER,
        credentials         => $state,
        deploy              => deploy_facts(),
        status              => $status,
        users               => [],
        user_count          => 0,
        users_truncated     => 0,
        groups              => [],
        group_count         => 0,
        assignable_groups   => [],
        apps                => [],
        app_count           => 0,
        ocs_error           => '',
        user                => undef,
    };
    if ($state ne 'ready') {
        $out->{ocs_error} = $state eq 'missing'
            ? 'No app password is stored, so user and app lists are not loaded.'
            : 'The stored app password could not be read, so user and app lists are not loaded.';
        return $out;
    }
    my ($users, $user_count, $user_err) = _names(_ocs('GET', '/ocs/v2.php/cloud/users'), 'users');
    my ($groups, $group_count, $group_err) = _names(_ocs('GET', '/ocs/v2.php/cloud/groups'), 'groups');
    my ($apps, $app_count, $app_err) = _names(
        _ocs('GET', '/ocs/v2.php/cloud/apps?filter=enabled'), 'apps');
    $out->{users} = $users;
    $out->{user_count} = $user_count;
    $out->{users_truncated} = $user_count > $LIST_CAP ? 1 : 0;
    $out->{groups} = $groups;
    $out->{group_count} = $group_count;
    $out->{assignable_groups} = assignable_group_names($groups);
    $out->{apps} = $apps;
    $out->{app_count} = $app_count;
    my @errs = grep { length } ($user_err, $group_err, $app_err);
    $out->{ocs_error} = $errs[0] || '';
    my $picked = normalize_userid($opt{user});
    $out->{user} = user_detail($picked) if $picked;
    return $out;
}

sub _enabled_flag {
    my ($value) = @_;
    return 0 unless defined $value;
    return $value ? 1 : 0 if ref $value;
    return $value =~ /\A(?:1|true|yes)\z/i ? 1 : 0;
}

sub _used_label {
    my ($value) = @_;
    return '' unless defined $value && !ref $value && $value =~ /\S/;
    return $value unless $value =~ /\A\d+\z/;
    return "$value B" if $value < 1024;
    my @units = qw(KB MB GB TB);
    my $n = $value / 1024;
    my $i = 0;
    while ($n >= 1024 && $i < $#units) {
        $n /= 1024;
        $i++;
    }
    return sprintf('%.1f %s', $n, $units[$i]);
}

sub user_detail {
    my ($id) = @_;
    $id = normalize_userid($id);
    return { ok => 0, error => 'User id is not valid.' } unless $id;
    my $res = _ocs('GET', '/ocs/v2.php/cloud/users/' . uri_escape($id));
    return { ok => 0, error => $res->{error} || 'Could not load that user.', id => $id }
        unless $res->{ok} && ref $res->{data} eq 'HASH';
    my $data = $res->{data};
    my $quota = ref $data->{quota} eq 'HASH' ? $data->{quota} : {};
    return {
        ok          => 1,
        error       => '',
        id          => $id,
        enabled     => _enabled_flag($data->{enabled}),
        email       => ref $data->{email} ? '' : ($data->{email} || ''),
        displayname => ref $data->{displayname} ? '' : ($data->{displayname} || ''),
        quota       => ref $quota->{quota} ? '' : ($quota->{quota} || ''),
        used        => _used_label($quota->{used}),
        groups      => _list_of($data->{groups}),
    };
}

sub _quota {
    my ($value) = @_;
    return '' unless defined $value;
    $value =~ s/^\s+|\s+$//g;
    return '' unless length $value;
    return 'none' if lc $value eq 'none';
    return 'default' if lc $value eq 'default';
    return '' unless $value =~ /\A(\d+(?:\.\d+)?)\s*(B|KB|MB|GB|TB)\z/i;
    return "$1 " . uc($2);
}

sub create_user {
    my ($fields) = @_;
    $fields = {} unless ref $fields eq 'HASH';
    my $id = normalize_userid($fields->{userid});
    return { ok => 0, error => 'User id must be 1-64 letters, numbers, dot, underscore, @ or dash.' }
        unless $id;
    my $password = $fields->{password} // '';
    return { ok => 0, error => 'New user password must be 10 to 128 characters.' }
        if !defined $password || $password =~ /[\r\n]/ || length($password) < 10 || length($password) > 128;
    my @form = (userid => $id, password => $password);
    my $display = $fields->{displayname} // '';
    $display =~ s/[[:cntrl:]]//g;
    $display =~ s/^\s+|\s+$//g;
    return { ok => 0, error => 'Display name is too long.' } if length($display) > 128;
    push @form, displayName => $display if length $display;
    my $email = $fields->{email} // '';
    $email =~ s/^\s+|\s+$//g;
    if (length $email) {
        return { ok => 0, error => 'Email address is not valid.' }
            unless $email =~ /\A[^\s@]+@[^\s@]+\.[^\s@]+\z/ && length $email <= 200;
        push @form, email => $email;
    }
    my $quota = _quota($fields->{quota});
    if (defined $fields->{quota} && $fields->{quota} =~ /\S/ && !$quota) {
        return { ok => 0, error => 'Quota must be none, default, or a size such as 5 GB.' };
    }
    push @form, quota => $quota if $quota;
    my ($wanted, $group_err) = parse_group_list($fields->{groups});
    return { ok => 0, error => $group_err } if $group_err;
    if (@$wanted) {
        my ($groups, undef, $err) = _names(_ocs('GET', '/ocs/v2.php/cloud/groups'), 'groups');
        return { ok => 0, error => 'Could not check group names. Leave groups empty, or retry.' }
            if $err;
        my $denied = reject_unassignable_groups($wanted, $groups);
        return { ok => 0, error => $denied } if $denied;
        push @form, 'groups[]' => $_ for @$wanted;
    }
    my $res = _ocs('POST', '/ocs/v1.php/cloud/users', \@form);
    return { ok => 0, error => _safe_msg($res->{error}, $password) } unless $res->{ok};
    $logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'create_user',
        "Created Nextcloud user $id");
    return { ok => 1, id => $id };
}

sub set_enabled {
    my ($id, $enabled) = @_;
    $id = normalize_userid($id);
    return { ok => 0, error => 'User id is not valid.' } unless $id;
    if (!$enabled && $id eq admin_user()) {
        return { ok => 0, error => 'Refusing to disable the Nextcloud admin user.' };
    }
    my $verb = $enabled ? 'enable' : 'disable';
    my $res = _ocs('PUT', '/ocs/v1.php/cloud/users/' . uri_escape($id) . "/$verb");
    return { ok => 0, error => $res->{error} || 'The user was not changed.' } unless $res->{ok};
    $logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'set_enabled',
        "Nextcloud user $id $verb");
    return { ok => 1, id => $id };
}

sub set_quota {
    my ($id, $quota) = @_;
    $id = normalize_userid($id);
    return { ok => 0, error => 'User id is not valid.' } unless $id;
    my $value = _quota($quota);
    return { ok => 0, error => 'Quota must be none, default, or a size such as 5 GB.' } unless $value;
    my $res = _ocs('PUT', '/ocs/v1.php/cloud/users/' . uri_escape($id),
        [ key => 'quota', value => $value ]);
    return { ok => 0, error => $res->{error} || 'Quota was not changed.' } unless $res->{ok};
    $logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'set_quota',
        "Set Nextcloud quota for $id");
    return { ok => 1, id => $id };
}


# Authenticated CalDAV request for the admin user's own calendars only. The
# app password never leaves this package: callers pass a path and get back
# { code, headers, body }. Paths outside /remote.php/dav/calendars/<admin>/
# are refused so this cannot become a general Nextcloud proxy.
sub dav_request {
    my ($method, $path, %opt) = @_;
    $method = uc($method // '');
    return { ok => 0, code => 0, error => 'Unsupported DAV method.' }
        unless $method =~ /\A(?:PROPFIND|REPORT|GET|PUT|DELETE)\z/;
    my $user = admin_user();
    my $home = '/remote.php/dav/calendars/' . $user . '/';
    return { ok => 0, code => 0, error => 'DAV path is outside the admin calendar home.' }
        unless defined $path && index($path, $home) == 0 && $path !~ /\.\.|[\r\n]/;
    my $password = _load_password();
    return { ok => 0, code => 0, error => 'No Nextcloud app password is stored.' }
        unless length $password;
    require HTTP::Request;
    my $req = HTTP::Request->new($method => $BASE . $path);
    $req->header('Depth' => $opt{depth}) if defined $opt{depth};
    $req->header('Content-Type' => $opt{content_type}) if defined $opt{content_type};
    $req->header('If-Match' => $opt{if_match}) if defined $opt{if_match};
    $req->header('If-None-Match' => $opt{if_none_match}) if defined $opt{if_none_match};
    $req->content($opt{body}) if defined $opt{body};
    $req->authorization_basic($user, $password);
    my $res = _ua()->request($req);
    my $code = $res->code || 0;
    $logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'dav_request',
        "Nextcloud DAV $method HTTP $code");
    return {
        ok      => ($code >= 200 && $code < 300) ? 1 : 0,
        code    => $code,
        etag    => scalar($res->header('ETag')),
        body    => scalar($res->decoded_content // ''),
        error   => ($code == 401 || $code == 403) ? 'Nextcloud rejected the app password.' : '',
    };
}

1;
