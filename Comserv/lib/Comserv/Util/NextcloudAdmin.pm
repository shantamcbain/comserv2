package Comserv::Util::NextcloudAdmin;

use strict;
use warnings;

use JSON::MaybeXS qw(decode_json);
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

sub _public_status {
    my $res = _ua()->request(GET("$BASE/status.php", Accept => 'application/json'));
    unless ($res->is_success) {
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_public_status',
            'Nextcloud status.php HTTP ' . ($res->code || 0));
        return { ok => 0, error => 'status.php returned HTTP ' . ($res->code || 0) . '.' };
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
