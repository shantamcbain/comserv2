package Comserv::Controller::UserNextcloud;

use Moose;
use namespace::autoclean;
use Digest::SHA qw(sha256_hex);
use Crypt::URandom ();
use JSON::MaybeXS qw(encode_json);
use Comserv::Util::Logging;
use Comserv::Util::NextcloudUser;
use Comserv::Util::NextcloudBindings;

BEGIN { extends 'Catalyst::Controller'; }

# Account dashboard: the signed-in user's own Nextcloud links, one per site (todo #2991).
# The site is posted as site_id and must be one of the user's own sites (user_site_roles,
# user_sites, or the site they are logged in on). Linking an existing account prefers
# Nextcloud Login Flow v2 (the user signs in on Nextcloud; no password reaches Comserv).
# Every write is POST + session login + session CSRF token (account_csrf).
# Only the session user's own rows are read or changed. Passwords and app
# passwords are never logged, stashed or shown.

has 'logging' => (is => 'ro', default => sub { Comserv::Util::Logging->instance });

my $NU = 'Comserv::Util::NextcloudUser';
my $NB = 'Comserv::Util::NextcloudBindings';
our %KIND_PROJECT = (personal => 1, healthkitchen => 296, none => 1);

sub csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{account_csrf};
    unless ($t) {
        $t = sha256_hex(Crypt::URandom::urandom(32));
        $c->session->{account_csrf} = $t;
    }
    return $t;
}

sub _csrf_ok {
    my ($self, $c) = @_;
    my $want = $c->session->{account_csrf};
    my $got  = $c->req->body_parameters->{csrf};
    return 0 unless defined $want && length $want && defined $got && !ref $got && length($got) == length($want);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

sub _back {
    my ($self, $c, $level, $msg, %o) = @_;
    $c->flash->{ $level eq 'ok' ? 'success_msg' : 'error_msg' } = $msg;
    $c->flash->{$_} = $o{flash}{$_} for keys %{ $o{flash} || {} };
    my $q = $o{site_id} ? { nc_site => $o{site_id} } : {};
    $c->response->redirect($c->uri_for('/user/settings', $q) . ($o{site_id} ? '#nextcloud-cals' : '#nextcloud'));
    $c->detach;
}

sub _json {
    my ($self, $c, $data, $status) = @_;
    $c->response->status($status || 200);
    $c->response->content_type('application/json; charset=utf-8');
    $c->response->headers->header('Cache-Control' => 'no-store');
    $c->response->body(encode_json($data));
    $c->detach;
}

# Resolve the posted site_id against this user's own sites. Returns (site_id, sitename) or ().
sub _own_site {
    my ($self, $c, $schema, $user) = @_;
    my $want = $c->req->body_parameters->{site_id};
    return () unless defined $want && !ref $want && $want =~ /\A\d{1,9}\z/;
    my ($hit) = grep { $_->{site_id} == $want } @{ $NU->user_sites($schema, $user, $c->session->{SiteName}) };
    return $hit ? ($hit->{site_id}, $hit->{sitename}) : ();
}

# Common gate: POST, logged in, CSRF, user + chosen site resolved. Returns (schema, user, site_id, sitename).
sub _gate {
    my ($self, $c, $what, %o) = @_;
    my $json = $o{json};
    my $fail = sub {
        my ($msg, $status) = @_;
        $json ? $self->_json($c, { ok => 0, status => 'error', error => $msg }, $status || 400) : $self->_back($c, 'error', $msg);
    };
    unless (uc($c->req->method // '') eq 'POST') {
        $c->response->status(405); $c->response->body('POST required'); $c->detach;
    }
    unless ($c->session->{username}) {
        $json and $self->_json($c, { ok => 0, status => 'error', error => 'You must be logged in.' }, 401);
        $c->flash->{error_msg} = 'You must be logged in.';
        $c->response->redirect($c->uri_for('/user/login')); $c->detach;
    }
    unless ($self->_csrf_ok($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, $what, 'Account Nextcloud action refused: CSRF');
        $fail->('Form expired. Reload the page and try again.', 403);
    }
    my $schema = $c->model('DBEncy');
    my $user = $schema->resultset('User')->search({ username => $c->session->{username} })->single
        or $fail->('User not found.');
    unless ($o{no_site}) {
        my ($site_id, $sitename) = $self->_own_site($c, $schema, $user);
        $site_id or $fail->('Choose one of your own sites.');
        return ($schema, $user, $site_id, $sitename);
    }
    return ($schema, $user);
}

# Data for the settings dashboard card (no secrets). One live DAV call, for the selected account only.
sub dashboard_data {
    my ($self, $c, $user) = @_;
    my $schema = $c->model('DBEncy');
    my $sites = $NU->user_sites($schema, $user, $c->session->{SiteName});
    my $accts = $NU->accounts($schema, $user, $sites);
    my %linked = map { $_->{site_id} => 1 } @$accts;
    my @avail = grep { !$linked{ $_->{site_id} } } @$sites;
    my %d = (base_url => $NU->base_url, min_pw => $NU->min_password, sites => $sites, accounts => $accts,
             available_sites => \@avail, kinds => [@Comserv::Util::NextcloudBindings::KINDS],
             directions => [@Comserv::Util::NextcloudBindings::DIRECTIONS], bindings_ready => $NB->table_ready($schema),
             default_mode => 'same');
    # Is there already a Nextcloud account for this person? (cscadmin lookup, own username only)
    if (@avail) {
        my $det = $NU->detect_existing($user->username);
        my @on = map { $_->{label} } grep { lc($_->{nc_user}) eq lc($det->{nc_user} // '') } @$accts;
        $d{detected} = { %$det, linked_sites => \@on };
        $d{default_mode} = ($det->{exists} || !defined $det->{exists}) ? 'link' : 'same';
    }
    # preselect: current site if it still needs an account
    my $cur = $NU->site_id_for($schema, $c->session->{SiteName} // '');
    ($d{add_site_id}) = map { $_->{site_id} } grep { $cur && $_->{site_id} == $cur } @avail;
    $d{add_site_id} //= $avail[0] && $avail[0]{site_id};
    return \%d unless @$accts;

    my $want = $c->req->params->{nc_site};
    $want = undef if ref $want;
    my ($sel) = grep { defined $want && $_->{site_id} eq $want } @$accts;
    $sel ||= $accts->[0];
    $sel->{selected} = 1;
    $d{selected} = $sel;
    my $cl = $NU->dav_client_for_user($schema, user_id => $user->id, site_id => $sel->{site_id});
    if ($cl) {
        my $r = $cl->{request}->('PROPFIND', $cl->{home}, depth => 1, content_type => 'application/xml; charset=utf-8',
            body => '<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:oc="http://owncloud.org/ns"><d:prop><d:displayname/><d:resourcetype/><c:supported-calendar-component-set/><oc:owner-principal/></d:prop></d:propfind>');
        if ($r->{code} == 207) { $sel->{calendars} = $NU->parse_calendars($r->{body}, $cl->{nc_user}) }
        else { $sel->{calendar_error} = $r->{error} || "Could not list calendars (HTTP $r->{code})."; $sel->{rejected} = 1 if $r->{code} == 401 || $r->{code} == 403 }
    } else { $sel->{calendar_error} = 'The stored app password could not be read. Disconnect and link again.' }
    if ($d{bindings_ready}) {
        $sel->{bindings} = [ grep { ($_->{username} // '') eq $user->username && lc($_->{nc_user} // '') eq lc($sel->{nc_user}) } $NB->all($schema) ];
    }
    return \%d;
}

# Create a new Nextcloud account, or link an existing one by password (fallback).
sub connect :Path('/user/nextcloud/connect') :Args(0) {
    my ($self, $c) = @_;
    my ($schema, $user, $site_id, $sitename) = $self->_gate($c, 'connect');
    my $p = $c->req->body_parameters;
    $self->_back($c, 'error', 'To link an existing account, use the "Sign in on Nextcloud" button.', flash => { nc_mode => 'link', nc_site_id => $site_id })
        if ($p->{mode} // '') eq 'link';
    my $mode = { other => 'other', link_pw => 'link_pw' }->{ $p->{mode} // '' } || 'same';
    my $min = $NU->min_password; my $max = $NU->max_password;
    my ($ncid, $pw);
    if ($mode eq 'same') {
        $pw = $p->{comserv_password} // '';
        $self->_back($c, 'error', 'Enter your Comserv password.') unless length $pw && !ref $pw;
        # Small brake on password guessing from a hijacked session: 5 misses per hour.
        my $f = $c->session->{nc_pw_fail} ||= { n => 0, t => time };
        %$f = (n => 0, t => time) if time - $f->{t} > 3600;
        $self->_back($c, 'error', 'Too many wrong passwords. Try again in an hour.') if $f->{n} >= 5;
        unless ($user->check_password($pw)) {
            $f->{n}++;
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'connect', 'Nextcloud connect: Comserv password check failed for ' . $user->username);
            $self->_back($c, 'error', 'That is not your Comserv password. Nothing was created.');
        }
        # Comserv accepts short passwords, Nextcloud does not: explain and move them to "different password".
        my $len = length $pw;
        if ($len < $min || $len > $max) {
            undef $pw;
            $self->_back($c, 'error', 'Nothing was created yet.', flash => {
                nc_warning => "Your Comserv password is " . ($len < $min ? "too short ($len characters)" : "too long ($len characters)")
                    . " for Nextcloud, which needs $min to $max characters. Choose a different Nextcloud password below; "
                    . "your Comserv password is not changed.",
                nc_mode => 'other', nc_site_id => $site_id, nc_username => $user->username });
        }
        $ncid = $user->username;
    } elsif ($mode eq 'other') {
        $ncid = $p->{nc_username} // '';
        $pw = $p->{nc_password} // '';
        $self->_back($c, 'error', 'The two passwords do not match.', flash => { nc_mode => 'other', nc_site_id => $site_id, nc_username => $ncid })
            unless !ref $pw && $pw eq ($p->{nc_password_confirm} // '');
        $self->_back($c, 'error', "Password must be $min to $max characters.", flash => { nc_mode => 'other', nc_site_id => $site_id, nc_username => $ncid })
            if length($pw) < $min || length($pw) > $max;
    } else {
        $ncid = $p->{link_username} // '';
        $pw = $p->{link_password} // '';
        $self->_back($c, 'error', 'Enter the Nextcloud username and password.', flash => { nc_mode => 'link_pw', nc_site_id => $site_id })
            unless length $ncid && length $pw && !ref $pw;
    }
    my %args = (schema => $schema, user => $user, site_id => $site_id, sitename => $sitename, ncid => $ncid, password => $pw);
    my $res = eval {
        $mode eq 'link_pw' ? $NU->link_with_password(%args)
            : $NU->connect_account(%args, displayname => join(' ', grep { defined && length } $user->first_name, $user->last_name), email => $user->email)
    } || { ok => 0, error => 'Unexpected error; nothing was stored.' };
    undef $pw; delete $args{password};
    $self->logging->log_with_details($c, $res->{ok} ? 'info' : 'warn', __FILE__, __LINE__, 'connect',
        'Nextcloud ' . $mode . ' for ' . $user->username . " site $sitename: " . ($res->{ok} ? 'ok' : 'failed'));
    $self->_back($c, $res->{ok} ? 'ok' : 'error', $res->{ok}
        ? "Nextcloud account " . ($res->{linked_existing} ? 'linked' : 'created') . " as $res->{nc_user} for $sitename. Only an app password is stored."
        : $res->{error}, flash => ($res->{ok} ? {} : { nc_mode => $mode, nc_site_id => $site_id }));
}

# Login Flow v2, step 1: ask Nextcloud for a sign-in link. JSON.
sub link_start :Path('/user/nextcloud/link/start') :Args(0) {
    my ($self, $c) = @_;
    my ($schema, $user, $site_id, $sitename) = $self->_gate($c, 'link_start', json => 1);
    $self->_json($c, { ok => 0, status => 'error', error => 'Already linked for this site. Disconnect first.' }, 409)
        if $NU->link_row($schema, $user->id, $site_id);
    my $sr = $NU->storage_ready;
    $self->_json($c, { ok => 0, status => 'error', error => $sr->{error} }, 503) unless $sr->{ok};
    my $f = $NU->login_flow_start($sitename);
    $self->logging->log_with_details($c, $f->{ok} ? 'info' : 'warn', __FILE__, __LINE__, 'link_start',
        'Nextcloud login flow start for ' . $user->username . " site $sitename: " . ($f->{ok} ? 'ok' : 'failed'));
    $self->_json($c, { ok => 0, status => 'error', error => $f->{error} }, 502) unless $f->{ok};
    # The poll token stays on the server, in the session.
    $c->session->{nc_flow} = { site_id => $site_id, endpoint => $f->{endpoint}, token => $f->{token}, started => time };
    $self->_json($c, { ok => 1, status => 'pending', login_url => $f->{login_url}, expires_in => 1200 });
}

# Login Flow v2, step 2: poll. On success the app password is stored and the flow forgotten. JSON.
sub link_poll :Path('/user/nextcloud/link/poll') :Args(0) {
    my ($self, $c) = @_;
    my ($schema, $user) = $self->_gate($c, 'link_poll', json => 1, no_site => 1);
    my $fl = $c->session->{nc_flow};
    $self->_json($c, { ok => 0, status => 'error', error => 'No sign-in is in progress. Start again.' }, 400) unless ref $fl eq 'HASH';
    if (time - ($fl->{started} || 0) > 1200) {
        delete $c->session->{nc_flow};
        $self->_json($c, { ok => 0, status => 'expired', error => 'The sign-in link expired. Start again.' });
    }
    my ($hit) = grep { $_->{site_id} == $fl->{site_id} } @{ $NU->user_sites($schema, $user, $c->session->{SiteName}) };
    unless ($hit) { delete $c->session->{nc_flow}; $self->_json($c, { ok => 0, status => 'error', error => 'Site is not one of yours.' }, 403) }
    my $r = $NU->login_flow_poll($fl->{endpoint}, $fl->{token});
    unless ($r->{ok}) { delete $c->session->{nc_flow}; $self->_json($c, { ok => 0, status => 'error', error => $r->{error} }) }
    $self->_json($c, { ok => 1, status => 'pending' }) if $r->{pending};
    delete $c->session->{nc_flow};
    my $res = eval { $NU->link_from_login_flow(schema => $schema, user => $user, site_id => $hit->{site_id}, sitename => $hit->{sitename},
        nc_user => $r->{nc_user}, app_password => $r->{app_password}) } || { ok => 0, error => 'Unexpected error; nothing was stored.' };
    delete $r->{app_password};
    $self->logging->log_with_details($c, $res->{ok} ? 'info' : 'warn', __FILE__, __LINE__, 'link_poll',
        'Nextcloud login flow link for ' . $user->username . " site $hit->{sitename}: " . ($res->{ok} ? 'ok' : 'failed'));
    unless ($res->{ok}) {
        $self->_json($c, { ok => 0, status => 'error', error => $res->{error} });
    }
    $c->flash->{success_msg} = "Nextcloud account $res->{nc_user} linked for $hit->{sitename}. Only an app password is stored.";
    $self->_json($c, { ok => 1, status => 'linked', nc_user => $res->{nc_user} });
}

sub disconnect :Path('/user/nextcloud/disconnect') :Args(0) {
    my ($self, $c) = @_;
    my ($schema, $user, $site_id, $sitename) = $self->_gate($c, 'disconnect');
    $self->_back($c, 'error', 'Tick the box to confirm.') unless ($c->req->body_parameters->{confirm} // '') eq 'yes';
    my $res = eval { $NU->disconnect($schema, user => $user, site_id => $site_id, sitename => $sitename) } || { ok => 0, error => 'Unexpected error.' };
    $self->_back($c, $res->{ok} ? 'ok' : 'error', $res->{ok}
        ? "Disconnected $sitename. " . ($res->{revoked} ? 'The app password was revoked on Nextcloud.' : 'Nextcloud did not confirm the revoke; remove "Comserv" under Nextcloud Settings > Security.')
          . ' Your Nextcloud account itself was not deleted.'
        : $res->{error});
}

sub calendar_create :Path('/user/nextcloud/calendar/create') :Args(0) {
    my ($self, $c) = @_;
    my ($schema, $user, $site_id) = $self->_gate($c, 'calendar_create');
    my $cl = $NU->dav_client_for_user($schema, user_id => $user->id, site_id => $site_id)
        or $self->_back($c, 'error', 'Link a Nextcloud account for that site first.');
    my $name = $c->req->body_parameters->{name} // '';
    my $uri = $c->req->body_parameters->{uri} // '';
    $uri = $NU->calendar_uri_from_name($name) unless length $uri;
    $self->_back($c, 'error', 'Calendar id must be lower-case letters, numbers, - or _ (max 64).', site_id => $site_id) unless $NU->valid_calendar_uri($uri);
    $name =~ s/[[:cntrl:]]//g; $name = $uri unless $name =~ /\S/;
    $self->_back($c, 'error', 'Calendar name is too long.', site_id => $site_id) if length $name > 100;
    my $r = $cl->{request}->('MKCALENDAR', $cl->{home} . "$uri/", content_type => 'application/xml; charset=utf-8',
        body => $NU->mkcalendar_body($name));
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'calendar_create', "MKCALENDAR $uri for " . $user->username . " HTTP $r->{code}");
    $self->_back($c, 'ok', "Calendar \"$name\" created.", site_id => $site_id) if $r->{code} == 201;
    $self->_back($c, 'error', $r->{code} == 405 ? 'A calendar with that id already exists.' : ($r->{error} || "Nextcloud did not create the calendar (HTTP $r->{code})."), site_id => $site_id);
}

sub calendar_bind :Path('/user/nextcloud/calendar/bind') :Args(0) {
    my ($self, $c) = @_;
    my ($schema, $user, $site_id, $sitename) = $self->_gate($c, 'calendar_bind');
    $self->_back($c, 'error', 'Calendar settings are not available yet (Schema Compare pending).', site_id => $site_id) unless $NB->table_ready($schema);
    my $cl = $NU->dav_client_for_user($schema, user_id => $user->id, site_id => $site_id)
        or $self->_back($c, 'error', 'Link a Nextcloud account for that site first.');
    my $p = $c->req->body_parameters;
    my $cal = $p->{calendar} // '';
    # Only a calendar in the selected account's own home (own or shared to it).
    my $r = $cl->{request}->('PROPFIND', $cl->{home}, depth => 1, content_type => 'application/xml; charset=utf-8',
        body => '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:resourcetype/></d:prop></d:propfind>');
    my ($found) = grep { $_->{uri} eq $cal } @{ $r->{code} == 207 ? $NU->parse_calendars($r->{body}, $cl->{nc_user}) : [] };
    $self->_back($c, 'error', 'That calendar is not in this Nextcloud account.', site_id => $site_id) unless $found;
    my $kind = $p->{kind} // 'none';
    my ($row, $err) = $NB->normalize({ nc_user => $cl->{nc_user}, calendar => $cal, owner_nc_user => $found->{owner},
        label => $found->{name}, sitename => $sitename, username => $user->username, kind => $kind,
        project_id => $KIND_PROJECT{lc $kind} // 1, project_code => 'system', todo_type => 'appointment',
        direction => $p->{direction}, enabled => ($p->{enabled} ? 1 : 0) });
    $self->_back($c, 'error', "Not saved: $err.", site_id => $site_id) unless $row;
    my $now = do { my @t = gmtime; sprintf('%04d-%02d-%02d %02d:%02d:%02d', $t[5] + 1900, $t[4] + 1, @t[3, 2, 1, 0]) };
    my $have = $schema->resultset('CalendarBinding')->search({ nc_user => $row->{nc_user}, calendar => $row->{calendar} })->single;
    $self->_back($c, 'error', 'That calendar is bound by another user.', site_id => $site_id) if $have && $have->username ne $user->username;
    eval {
        $have ? $have->update({ %$row, updated_by => $user->username, updated_at => $now })
              : $schema->resultset('CalendarBinding')->create({ %$row, updated_by => $user->username, created_at => $now, updated_at => $now });
        1;
    } or $self->_back($c, 'error', 'Not saved (database error).', site_id => $site_id);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'calendar_bind',
        "Binding $row->{nc_user}/$row->{calendar} -> $sitename/" . $user->username . " $row->{kind} $row->{direction} enabled=$row->{enabled}");
    $self->_back($c, 'ok', "\"$found->{name}\" is now a $row->{kind} calendar for $sitename ($row->{direction}).", site_id => $site_id);
}

__PACKAGE__->meta->make_immutable;
1;
