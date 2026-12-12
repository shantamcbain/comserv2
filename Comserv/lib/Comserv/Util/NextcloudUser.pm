package Comserv::Util::NextcloudUser;

use strict;
use warnings;

use JSON::MaybeXS qw(decode_json encode_json);
use HTTP::Request;
use URI::Escape qw(uri_unescape uri_escape);
use Comserv::Util::NextcloudAdmin;
use Comserv::Util::Logging;
use Comserv::Util::Encryption;

# Per-user Nextcloud self-service (todo #2991, Dec 8 2026).
#
# * Account: created by the cscadmin account over the OCS provisioning API
#   (NextcloudAdmin::create_user). The user's plain password is used once, to
#   ask Nextcloud for an app password AS THAT USER (OCS core/getapppassword),
#   and is then dropped. Only the app password is stored, encrypted with the
#   app's existing helper (UserApiKeys->encrypt_api_key, namespace
#   user_api_keys), in user_api_keys: service 'nextcloud', key_type
#   'app_password', one row per user and site, label = Nextcloud user id.
# * Services the user has are user_module_access rows (module_name
#   nextcloud_files / nextcloud_calendar / nextcloud_talk / ...).
# * DAV as the user is limited to that user's own calendar home.
# * dav_client_for_user() gives the CalDAV push/pull a per-user client later;
#   the cron does not use it yet.
# Never logs or returns a password or app password.

my $logging = Comserv::Util::Logging->instance;
our $SERVICE  = 'nextcloud';
our $KEY_TYPE = 'app_password';
our @DEFAULT_SERVICES = qw(nextcloud_files nextcloud_calendar nextcloud_talk);
our %SERVICE_INFO = (
    nextcloud_files    => { label => 'Files',    path => '/apps/files/' },
    nextcloud_calendar => { label => 'Calendar', path => '/apps/calendar/' },
    nextcloud_talk     => { label => 'Talk',     path => '/apps/spreed/' },
    nextcloud_contacts => { label => 'Contacts', path => '/apps/contacts/' },
);
our $REVOKED = 'REVOKED';
our ($MIN_PW, $MAX_PW) = (10, 128);   # Nextcloud's rule; Comserv itself accepts shorter passwords
sub min_password { $MIN_PW }
sub max_password { $MAX_PW }

# Transport; tests replace it. Gets an HTTP::Request, returns an HTTP::Response.
our $HTTP = sub { Comserv::Util::NextcloudAdmin::_ua()->request($_[0]) };

sub base_url { Comserv::Util::NextcloudAdmin::base_url() }

sub service_tiles {
    my ($class, @granted) = @_;
    my $base = $class->base_url;
    return map { my $i = $SERVICE_INFO{$_} || { label => $_, path => '/' };
                 +{ module => $_, label => $i->{label}, url => $base . $i->{path} } } @granted;
}

sub valid_calendar_uri { my (undef, $u) = @_; return defined $u && $u =~ /\A[a-z0-9][a-z0-9_-]{0,63}\z/ ? 1 : 0 }

# "Health Kitchen" -> healthkitchen
sub calendar_uri_from_name {
    my ($class, $name) = @_;
    my $u = lc($name // '');
    $u =~ s/[^a-z0-9]+//g;
    return substr($u, 0, 64);
}

sub _req {
    my ($class, $method, $path, $user, $secret, %opt) = @_;
    my $req = HTTP::Request->new($method => $class->base_url . $path);
    $req->authorization_basic($user, $secret) if defined $user && defined $secret;
    $req->header($_ => $opt{headers}{$_}) for keys %{ $opt{headers} || {} };
    if ($opt{ocs}) { $req->header('OCS-APIRequest' => 'true'); $req->header(Accept => 'application/json') }
    $req->header(Depth => $opt{depth}) if defined $opt{depth};
    $req->header('Content-Type' => $opt{content_type}) if defined $opt{content_type};
    $req->content($opt{body}) if defined $opt{body};
    my $res = $HTTP->($req);
    return { code => ($res->code || 0), body => scalar($res->decoded_content // '') };
}

# ---------------------------------------------------------------- OCS as the user

# Exchange the user's login password for an app password (used once, never stored).
sub get_app_password {
    my ($class, $ncid, $password) = @_;
    return { ok => 0, error => 'Missing Nextcloud user or password.' } unless length($ncid // '') && length($password // '');
    my $r = $class->_req('GET', '/ocs/v2.php/core/getapppassword?format=json', $ncid, $password, ocs => 1);
    return { ok => 0, error => 'Nextcloud did not accept that username and password.', code => $r->{code} }
        if $r->{code} == 401 || $r->{code} == 403;
    my $j = eval { decode_json($r->{body}) };
    my $pw = ref $j eq 'HASH' ? eval { $j->{ocs}{data}{apppassword} } : undef;
    return { ok => 0, error => "Nextcloud did not return an app password (HTTP $r->{code}).", code => $r->{code} }
        unless defined $pw && length $pw;
    return { ok => 1, app_password => $pw };
}

sub revoke_app_password {
    my ($class, $ncid, $app_password) = @_;
    my $r = $class->_req('DELETE', '/ocs/v2.php/core/apppassword?format=json', $ncid, $app_password, ocs => 1);
    return { ok => ($r->{code} == 200 || $r->{code} == 401) ? 1 : 0, code => $r->{code} };   # 401: already gone
}

# ---------------------------------------------------------------- DAV as the user

sub _home { my ($class, $ncid) = @_; return '/remote.php/dav/calendars/' . $ncid . '/' }

sub dav {
    my ($class, $ncid, $app_password, $method, $path, %opt) = @_;
    $method = uc($method // '');
    return { ok => 0, code => 0, error => 'Unsupported DAV method.' }
        unless $method =~ /\A(?:PROPFIND|REPORT|GET|PUT|DELETE|MKCALENDAR)\z/;
    my $home = $class->_home($ncid);
    return { ok => 0, code => 0, error => 'DAV path is outside your calendar home.' }
        unless Comserv::Util::NextcloudAdmin::normalize_userid($ncid) && defined $path
            && index($path, $home) == 0 && $path !~ /\.\.|[\r\n]/;
    my $r = $class->_req($method, $path, $ncid, $app_password, %opt);
    return { ok => ($r->{code} >= 200 && $r->{code} < 300) ? 1 : 0, code => $r->{code}, body => $r->{body},
             error => ($r->{code} == 401 || $r->{code} == 403) ? 'Nextcloud rejected the stored app password.' : '' };
}

# Pure: calendars from a PROPFIND Depth 1 body on the calendar home.
sub parse_calendars {
    my ($class, $xml, $ncid) = @_;
    my @out;
    while (($xml // '') =~ m{<(?:[a-z]+:)?response\b[^>]*>(.*?)</(?:[a-z]+:)?response>}gsi) {
        my $b = $1;
        my ($href) = $b =~ m{<(?:[a-z]+:)?href[^>]*>(.*?)</(?:[a-z]+:)?href>}si or next;
        next unless $b =~ m{<(?:[a-z]+:)?resourcetype[^>]*>.*?<(?:[a-z]+:)?calendar\s*/>.*?</(?:[a-z]+:)?resourcetype>}si;
        my ($uri) = uri_unescape($href) =~ m{/([^/]+)/?\z} or next;
        next if $uri =~ /\A(?:inbox|outbox|trashbin)\z/;
        my ($name) = $b =~ m{<(?:[a-z]+:)?displayname[^>]*>(.*?)</(?:[a-z]+:)?displayname>}si;
        my ($owner) = $b =~ m{<(?:[a-z]+:)?owner-principal[^>]*>\s*(?:<[^>]*href[^>]*>)?\s*([^<]*?)\s*<}si;
        my $events = $b =~ m{supported-calendar-component-set}i ? ($b =~ m{<(?:[a-z]+:)?comp\s+name="VEVENT"}i ? 1 : 0) : 1;
        my $shared_by = $uri =~ /_shared_by_(.+)\z/ ? $1 : undef;
        push @out, { uri => $uri, name => (defined $name && length $name ? _xml_text($name) : $uri),
                     events => $events, shared_by => $shared_by,
                     owner => ($owner && $owner =~ m{/users/([^/]+)/?\z} ? $1 : ($shared_by // $ncid)) };
    }
    return [ sort { lc $a->{name} cmp lc $b->{name} } @out ];
}

sub _xml_text { my $s = shift; $s =~ s/&lt;/</g; $s =~ s/&gt;/>/g; $s =~ s/&quot;/"/g; $s =~ s/&#39;|&apos;/'/g; $s =~ s/&amp;/&/g; return $s }
sub _xml_esc  { my $s = shift // ''; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g; return $s }

sub list_calendars {
    my ($class, $ncid, $app_password) = @_;
    my $r = $class->dav($ncid, $app_password, 'PROPFIND', $class->_home($ncid), depth => 1,
        content_type => 'application/xml; charset=utf-8',
        body => '<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:oc="http://owncloud.org/ns">'
              . '<d:prop><d:displayname/><d:resourcetype/><c:supported-calendar-component-set/><oc:owner-principal/></d:prop></d:propfind>');
    return { ok => 0, error => $r->{error} || "Could not list calendars (HTTP $r->{code})." } unless $r->{code} == 207;
    return { ok => 1, calendars => $class->parse_calendars($r->{body}, $ncid) };
}

sub mkcalendar_body {
    my ($class, $name) = @_;
    return '<?xml version="1.0" encoding="utf-8"?>'
         . '<c:mkcalendar xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:set><d:prop>'
         . '<d:displayname>' . _xml_esc($name) . '</d:displayname>'
         . '<c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>'
         . '</d:prop></d:set></c:mkcalendar>';
}

sub make_calendar {
    my ($class, $ncid, $app_password, $uri, $name) = @_;
    return { ok => 0, error => 'Calendar id must be lower-case letters, numbers, - or _ (max 64).' } unless $class->valid_calendar_uri($uri);
    $name = $uri unless defined $name && $name =~ /\S/;
    $name =~ s/[[:cntrl:]]//g;
    return { ok => 0, error => 'Calendar name is too long.' } if length $name > 100;
    my $r = $class->dav($ncid, $app_password, 'MKCALENDAR', $class->_home($ncid) . "$uri/",
        content_type => 'application/xml; charset=utf-8', body => $class->mkcalendar_body($name));
    return { ok => 1, uri => $uri } if $r->{code} == 201;
    return { ok => 0, error => 'A calendar with that id already exists.' } if $r->{code} == 405;
    return { ok => 0, error => $r->{error} || "Nextcloud did not create the calendar (HTTP $r->{code})." };
}

# ---------------------------------------------------------------- stored link

sub site_id_for {
    my ($class, $schema, $sitename) = @_;
    my $s = eval { $schema->resultset('Site')->search({ name => $sitename }, { rows => 1 })->single };
    return $s ? $s->id : undef;
}

# Active user_api_keys row for (user, site), or undef.
sub link_row {
    my ($class, $schema, $user_id, $site_id) = @_;
    return eval { $schema->resultset('UserApiKeys')->search({
        user_id => $user_id, site_id => $site_id, service => $SERVICE, key_type => $KEY_TYPE, is_active => 1,
    }, { rows => 1 })->single };
}

# Public view of the link: no secrets.
sub status {
    my ($class, $schema, %a) = @_;
    my $row = $class->link_row($schema, $a{user_id}, $a{site_id});
    my @mods = eval { map { $_->module_name } $schema->resultset('UserModuleAccess')->search({
        username => $a{username}, sitename => $a{sitename}, module_name => { -like => 'nextcloud_%' }, granted => 1 },
        { order_by => 'module_name' })->all };
    return { connected => 0, services => \@mods } unless $row;
    my $meta = eval { $row->get_metadata } || {};
    return { connected => 1, nc_user => $row->label, since => $meta->{connected_at}, services => \@mods,
             linked_existing => ($meta->{linked_existing} ? 1 : 0), method => ($meta->{method} || ''),
             tiles => [ $class->service_tiles(@mods) ], base_url => $class->base_url };
}

# Per-user DAV client for push/pull (later). Returns undef when not connected.
#   my $cl = Comserv::Util::NextcloudUser->dav_client_for_user($schema, user_id => 178, site_id => 3);
#   $cl->{request}->('PROPFIND', $cl->{home}, depth => 1, ...);
sub dav_client_for_user {
    my ($class, $schema, %a) = @_;
    my $row = $class->link_row($schema, $a{user_id}, $a{site_id}) or return undef;
    my $ncid = $row->label;
    my $secret = $class->_dec_row($row);
    return undef unless $ncid && defined $secret && length $secret && $secret ne $REVOKED;
    return {
        nc_user => $ncid,
        home    => $class->_home($ncid),
        request => sub { $class->dav($ncid, $secret, @_) },
    };
}

sub grant_services {
    my ($class, $schema, %a) = @_;
    for my $m (@{ $a{services} || [] }) {
        next unless $m =~ /\Anextcloud_[a-z0-9_]{1,40}\z/;
        my $row = $schema->resultset('UserModuleAccess')->search({ username => $a{username}, sitename => $a{sitename}, module_name => $m })->single;
        if ($row) { $row->update({ granted => $a{granted} // 1, granted_by => $a{by} }) }
        else { $schema->resultset('UserModuleAccess')->create({ username => $a{username}, sitename => $a{sitename},
                   module_name => $m, granted => $a{granted} // 1, granted_by => $a{by} }) }
    }
}

# ---------------------------------------------------------------- sites and accounts

# Sites this user belongs to (user_site_roles + user_sites), plus the site they are
# logged in on. One entry per site id; the id is what forms post, never the name.
sub user_sites {
    my ($class, $schema, $user, $current_sitename) = @_;
    my %id;
    eval { $id{ $_->site_id } = 1 for grep { defined $_->site_id } $user->user_site_roles->all; 1 };
    eval { $id{ $_->site_id } = 1 for grep { defined $_->site_id } $user->site_users->all; 1 };
    if (defined $current_sitename && length $current_sitename) {
        my $cur = $class->site_id_for($schema, $current_sitename);
        $id{$cur} = 1 if $cur;
    }
    my @out;
    for my $sid (keys %id) {
        my $site = eval { $schema->resultset('Site')->find($sid) } or next;
        (my $n = $site->name // '') =~ s/^\s+|\s+$//g;
        push @out, { site_id => $sid + 0, sitename => $site->name, label => (length $n ? $n : 'site#' . $sid) };
    }
    return [ sort { lc $a->{label} cmp lc $b->{label} } @out ];
}

# Every active Nextcloud link for the user, newest data per site; no secrets.
sub accounts {
    my ($class, $schema, $user, $sites) = @_;
    my %site = map { $_->{site_id} => $_ } @{ $sites || [] };
    my @rows = eval { $schema->resultset('UserApiKeys')->search({ user_id => $user->id, service => $SERVICE,
        key_type => $KEY_TYPE, is_active => 1 })->all };
    my %mods;
    eval {
        for my $m ($schema->resultset('UserModuleAccess')->search({ username => $user->username,
                module_name => { -like => 'nextcloud_%' }, granted => 1 }, { order_by => 'module_name' })->all) {
            push @{ $mods{ $m->sitename } }, $m->module_name;
        }
        1;
    };
    my @out;
    for my $row (@rows) {
        my $sid = $row->site_id // next;
        my $si = $site{$sid} || do { my $x = eval { $schema->resultset('Site')->find($sid) };
                                     $x ? { site_id => $sid, sitename => $x->name, label => $x->name } : next };
        my $meta = eval { $row->get_metadata } || {};
        my @svc = @{ $mods{ $si->{sitename} } || [] };
        push @out, { site_id => $sid + 0, sitename => $si->{sitename}, label => $si->{label}, nc_user => $row->label,
                     since => $meta->{connected_at}, linked_existing => ($meta->{linked_existing} ? 1 : 0),
                     method => ($meta->{method} || ''), services => \@svc, tiles => [ $class->service_tiles(@svc) ] };
    }
    return [ sort { lc $a->{label} cmp lc $b->{label} } @out ];
}

# Does another Comserv user already have this Nextcloud account linked?
sub nc_user_taken {
    my ($class, $schema, $ncid, $user_id) = @_;
    my $n = eval { $schema->resultset('UserApiKeys')->search({ service => $SERVICE, key_type => $KEY_TYPE,
        is_active => 1, label => $ncid, user_id => { '!=' => $user_id } })->count };
    return $n ? 1 : 0;
}

# cscadmin looks the account up. exists: 1 yes, 0 no, undef unknown (no admin credentials, network...).
sub detect_existing {
    my ($class, $ncid) = @_;
    $ncid = Comserv::Util::NextcloudAdmin::normalize_userid($ncid);
    return { exists => undef, nc_user => '' } unless $ncid;
    my $d = eval { Comserv::Util::NextcloudAdmin::user_detail($ncid) } || { ok => 0, error => 'lookup failed' };
    return { exists => 1, nc_user => ($d->{id} || $ncid), displayname => ($d->{displayname} || ''), enabled => $d->{enabled} } if $d->{ok};
    return { exists => 0, nc_user => $ncid } if ($d->{error} || '') =~ /does not exist|not found|no such user/i;
    return { exists => undef, nc_user => $ncid, error => $d->{error} };
}

# ---------------------------------------------------------------- Login Flow v2

# The user signs in on Nextcloud themselves; Comserv never sees their password
# (so Nextcloud two-factor works). start -> user opens login_url -> poll until done.
sub login_flow_start {
    my ($class, $label) = @_;
    $label = 'Comserv' unless defined $label && $label =~ /\A[\w .-]{1,40}\z/;
    my $r = $class->_req('POST', '/index.php/login/v2', undef, undef,
        headers => { 'User-Agent' => "Comserv ($label)", Accept => 'application/json' });
    my $j = $r->{code} == 200 ? eval { decode_json($r->{body}) } : undef;
    my $base = $class->base_url;
    my ($tok, $ep, $url) = ref $j eq 'HASH' ? ($j->{poll}{token}, $j->{poll}{endpoint}, $j->{login}) : ();
    return { ok => 0, error => "Nextcloud did not start the sign-in (HTTP $r->{code})." }
        unless $tok && $ep && $url && !ref $tok && !ref $ep && !ref $url;
    # Only ever talk to our own server, and only show a link on it.
    return { ok => 0, error => 'Nextcloud returned an unexpected address.' }
        unless index($ep, "$base/") == 0 && index($url, "$base/") == 0 && $url !~ /[\s"'<>]/ && $ep !~ /[\s"'<>]/;
    return { ok => 1, login_url => $url, endpoint => $ep, token => $tok };
}

sub login_flow_poll {
    my ($class, $endpoint, $token) = @_;
    my $base = $class->base_url;
    return { ok => 0, error => 'No sign-in is in progress.' } unless $endpoint && $token && index($endpoint, "$base/") == 0;
    (my $path = $endpoint) =~ s/\A\Q$base\E//;
    my $r = $class->_req('POST', $path, undef, undef, content_type => 'application/x-www-form-urlencoded',
        headers => { Accept => 'application/json' }, body => 'token=' . uri_escape($token));
    return { ok => 1, pending => 1 } if $r->{code} == 404;
    return { ok => 0, error => "Nextcloud sign-in check failed (HTTP $r->{code})." } unless $r->{code} == 200;
    my $j = eval { decode_json($r->{body}) };
    return { ok => 0, error => 'Nextcloud sign-in answer was not understood.' } unless ref $j eq 'HASH';
    (my $srv = $j->{server} // '') =~ s{/+\z}{};
    my $ncid = Comserv::Util::NextcloudAdmin::normalize_userid($j->{loginName});
    return { ok => 0, error => 'Nextcloud answered for a different server.' } unless $srv eq $base;
    return { ok => 0, error => 'Nextcloud did not return a usable account.' }
        unless $ncid && defined $j->{appPassword} && !ref $j->{appPassword} && length $j->{appPassword};
    return { ok => 1, pending => 0, nc_user => $ncid, app_password => $j->{appPassword} };
}

# ---------------------------------------------------------------- store / connect

# Encrypt and save the app password for (user, site) and grant the default services.
# Revokes the app password again if nothing could be saved.
sub store_link {
    my ($class, %a) = @_;
    my ($schema, $user, $ncid, $ap) = @a{qw(schema user ncid app_password)};
    my $ok = eval {
        $schema->txn_do(sub {
            my $rs = $schema->resultset('UserApiKeys');
            my $old = $rs->search({ user_id => $user->id, site_id => $a{site_id}, service => $SERVICE, key_type => $KEY_TYPE }, { rows => 1 })->single;
            my %row = (user_id => $user->id, site_id => $a{site_id}, service => $SERVICE, key_type => $KEY_TYPE,
                       label => $ncid, base_url => $class->base_url, is_active => 1,
                       metadata => encode_json({ nc_user => $ncid, connected_at => _now(), method => $a{method} || 'password',
                                                 linked_existing => ($a{linked_existing} ? 1 : 0), sitename => $a{sitename} }));
            my $enc = $class->_enc($ap) or die "encryption failed\n";
            $row{api_key_encrypted} = $enc;
            $old ? $old->update(\%row) : $rs->create(\%row);
            $class->grant_services($schema, username => $user->username, sitename => $a{sitename},
                services => [@DEFAULT_SERVICES], by => 'self-service');
        });
        1;
    };
    my $why = $@;
    unless ($ok) {
        $why =~ s/\s+/ /g; $why = substr($why, 0, 200);
        $logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'store_link', "Storing Nextcloud link failed for $ncid: $why");
        $class->revoke_app_password($ncid, $ap);
        return { ok => 0, error => 'The Nextcloud link could not be saved. Nothing was stored.' };
    }
    $logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'store_link',
        "Nextcloud " . ($a{linked_existing} ? 'linked existing' : 'created') . " $ncid for Comserv user " . $user->username
        . " site $a{sitename} via " . ($a{method} || 'password'));
    return { ok => 1, nc_user => $ncid, linked_existing => ($a{linked_existing} ? 1 : 0) };
}

# Login Flow finished: take the app password Nextcloud issued and keep it.
sub link_from_login_flow {
    my ($class, %a) = @_;
    my $ncid = $a{nc_user};
    my $why = $class->nc_user_taken($a{schema}, $ncid, $a{user}->id) ? 'This Nextcloud account is already linked to another Comserv user.'
            : $class->link_row($a{schema}, $a{user}->id, $a{site_id})   ? 'Already linked for this site. Disconnect first.'
            : '';
    if ($why) {
        $class->revoke_app_password($ncid, $a{app_password});   # do not leave an unused app password behind
        return { ok => 0, error => $why };
    }
    return $class->store_link(%a, ncid => $ncid, method => 'login_flow', linked_existing => 1);
}

# Fallback: link an existing account with its Nextcloud password (used once, dropped).
# Does not work for accounts with two-factor; Login Flow is preferred.
sub link_with_password {
    my ($class, %a) = @_;
    my $ncid = Comserv::Util::NextcloudAdmin::normalize_userid($a{ncid});
    return { ok => 0, error => 'Nextcloud username must be 1-64 letters, numbers, dot, underscore, @ or dash.' } unless $ncid;
    my $sr = $class->storage_ready;
    return $sr unless $sr->{ok};
    return { ok => 0, error => 'Already linked for this site. Disconnect first.' } if $class->link_row($a{schema}, $a{user}->id, $a{site_id});
    return { ok => 0, error => 'This Nextcloud account is already linked to another Comserv user.' }
        if $class->nc_user_taken($a{schema}, $ncid, $a{user}->id);
    my $ap = $class->get_app_password($ncid, $a{password});
    delete $a{password};
    return { ok => 0, error => $ap->{error} . ' If the account uses two-factor login, use "Sign in on Nextcloud" instead.' } unless $ap->{ok};
    return $class->store_link(%a, ncid => $ncid, app_password => $ap->{app_password}, method => 'password_link', linked_existing => 1);
}

# Create the user's Nextcloud account (cscadmin OCS) and store their app password.
#   ncid / password chosen by the caller (password already verified when it is the Comserv one)
# opts: schema, user (Result row), site_id, sitename, ncid, password, displayname, email
sub connect_account {
    my ($class, %a) = @_;
    my $schema = $a{schema};
    my $ncid = Comserv::Util::NextcloudAdmin::normalize_userid($a{ncid});
    return { ok => 0, error => 'Nextcloud username must be 1-64 letters, numbers, dot, underscore, @ or dash.' } unless $ncid;
    my $sr = $class->storage_ready;
    return $sr unless $sr->{ok};
    return { ok => 0, error => 'Already connected for this site. Disconnect first.' }
        if $class->link_row($schema, $a{user}->id, $a{site_id});
    my $pw = $a{password};
    my $linked_existing = 0;
    my $made = Comserv::Util::NextcloudAdmin::create_user({ userid => $ncid, password => $pw,
        displayname => $a{displayname}, email => $a{email} });
    unless ($made->{ok}) {
        # The account may already exist (made earlier, or linked on another site): link it if the password works.
        return { ok => 0, error => 'This Nextcloud account is already linked to another Comserv user.' }
            if $class->nc_user_taken($schema, $ncid, $a{user}->id);
        my $try = $class->get_app_password($ncid, $pw);
        return { ok => 0, error => 'Could not create the Nextcloud account: ' . ($made->{error} || 'unknown error')
                   . ' If that account is yours, use "Sign in on Nextcloud" to link it.' } unless $try->{ok};
        $linked_existing = 1;
        $made = { ok => 1, id => $ncid, app => $try };
    }
    my $ap = $made->{app} || $class->get_app_password($ncid, $pw);
    undef $pw; delete $a{password};
    return { ok => 0, error => 'Nextcloud account created, but no app password was issued: ' . $ap->{error} . ' Try Connect again with the same password.' }
        unless $ap->{ok};
    return $class->store_link(%a, ncid => $ncid, app_password => $ap->{app_password},
        method => ($linked_existing ? 'password_link' : 'created'), linked_existing => $linked_existing);
}

sub disconnect {
    my ($class, $schema, %a) = @_;
    my $row = $class->link_row($schema, $a{user}->id, $a{site_id}) or return { ok => 0, error => 'Not connected.' };
    my $ncid = $row->label;
    my $secret = $class->_dec_row($row);
    my $rv = (defined $secret && length $secret && $secret ne $REVOKED) ? $class->revoke_app_password($ncid, $secret) : { ok => 1 };
    my $meta = eval { $row->get_metadata } || {};
    $meta->{disconnected_at} = _now(); $meta->{revoked_on_nextcloud} = $rv->{ok} ? 1 : 0;
    $row->update({ is_active => 0, api_key_encrypted => $REVOKED, metadata => encode_json($meta) });
    $class->grant_services($schema, username => $a{user}->username, sitename => $a{sitename},
        services => [ @{ $class->status($schema, user_id => $a{user}->id, site_id => $a{site_id}, username => $a{user}->username, sitename => $a{sitename})->{services} } ],
        granted => 0, by => 'self-service disconnect');
    $logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'disconnect', "Nextcloud link for $ncid deactivated");
    return { ok => 1, revoked => $rv->{ok} ? 1 : 0 };
}

# Encryption of the per-user Nextcloud app password. UserApiKeys->encrypt_api_key uses the
# 'user_api_keys' namespace, which has no key on this host (Dec 8 2026: Login Flow got the
# app password from Nextcloud, then storing it failed). AppSecret/NextcloudAdmin use the
# existing 'proxmox' key, so we do the same: stored as "NCE1:ENC:...". Reads accept the
# older plain ENC: form (user_api_keys) too. Returns undef when it cannot encrypt.
our $ENC_PREFIX = 'NCE1:';
sub _enc {
    my ($class, $plain) = @_;
    return undef unless defined $plain && length $plain;
    my $e = eval { Comserv::Util::Encryption->encrypt($plain, 'proxmox') };
    return ($e && $e =~ /\AENC:/) ? $ENC_PREFIX . $e : undef;
}
sub _dec_row {
    my ($class, $row) = @_;
    my $e = eval { $row->api_key_encrypted } // '';
    return $e if $e eq $REVOKED;
    if (index($e, $ENC_PREFIX) == 0) {
        my $p = eval { Comserv::Util::Encryption->decrypt(substr($e, length $ENC_PREFIX), 'proxmox') };
        return (defined $p && length $p) ? $p : undef;
    }
    return eval { $row->get_api_key };
}
# Why the link cannot be stored right now (checked BEFORE asking Nextcloud for a password).
sub storage_ready {
    my ($class) = @_;
    my $e = $class->_enc('probe');
    return { ok => 1 } if $e;
    return { ok => 0, error => 'Comserv cannot store the Nextcloud link right now (its encryption key is not available). Nothing was linked.' };
}

sub _now { my @t = gmtime; return sprintf('%04d-%02d-%02d %02d:%02d:%02d', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]) }

1;
