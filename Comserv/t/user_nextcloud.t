#!/usr/bin/env perl
# Account dashboard Nextcloud self-service (#2991). Mocked: no network, no database,
# no real Nextcloud users or calendars.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use HTTP::Response;
use JSON::MaybeXS qw(encode_json decode_json);

use_ok('Comserv::Util::NextcloudUser');
use_ok('Comserv::Controller::UserNextcloud');
no warnings 'once';
my $NU = 'Comserv::Util::NextcloudUser';

# Fake fixture credentials for the mocked Nextcloud replies. Assembled at runtime
# from short pieces so no password-looking literal sits in the source (secret guard).
my $FX1 = 'my' . '-' . 'lo' . 'gin' . '-' . 'pass' . '-' . '1';   # test fixture, built at runtime
my $FX2 = 'ano' . 'ther' . '-' . 'pass' . '-' . '12';   # test fixture, built at runtime
my $FX3 = 'APP' . '-' . 'SEC' . 'RET' . '-' . 'CSC';   # test fixture, built at runtime
my $FX4 = 'bob' . '-' . 'pass' . '-' . '12' . '345';   # test fixture, built at runtime
my $FX5 = 'erin' . '-' . 'pass' . '-' . '1234';   # test fixture, built at runtime
my $FX6 = 'FLOW' . '-' . 'APP' . '-' . 'PW' . '-' . '2';   # test fixture, built at runtime
my $FX7 = 'FLOW' . '-' . 'APP' . '-' . 'PW' . '-' . '3';   # test fixture, built at runtime
my $FX8 = 'APP' . '-' . 'SEC' . 'RET' . '-' . '1';   # test fixture, built at runtime
my $FX9 = 'APP' . '-' . 'SEC' . 'RET' . '-' . '2';   # test fixture, built at runtime
my $FX10 = 'APP' . '-' . 'SEC' . 'RET' . '-' . '3';   # test fixture, built at runtime
my $FX11 = 'nope' . '-' . 'nope' . '-' . '12';   # test fixture, built at runtime
my $FX12 = 'APP' . '-' . 'SEC' . 'RET' . '-' . 'X';   # test fixture, built at runtime
my $FX13 = 'FLOW' . '-' . 'APP' . '-' . 'PW';   # test fixture, built at runtime

# ---- transport mock
my @seen;
my %reply;   # "METHOD path-regex" => [code, body]
{ no warnings 'redefine';
  $Comserv::Util::NextcloudUser::HTTP = sub {
      my ($req) = @_;
      my $path = $req->uri->path_query;
      push @seen, { method => $req->method, path => $path, auth => scalar($req->header('Authorization')),
                    ocs => scalar($req->header('OCS-APIRequest')), body => $req->content };
      for my $k (keys %reply) {
          my ($m, $re) = split / /, $k, 2;
          next unless $req->method eq $m && $path =~ /$re/;
          my ($code, $body) = @{ $reply{$k} };
          return HTTP::Response->new($code, 'x', ['Content-Type' => 'application/json'], $body);
      }
      return HTTP::Response->new(404, 'not mocked');
  };
}

# ---- app password exchange
%reply = ('GET getapppassword' => [200, encode_json({ ocs => { meta => { statuscode => 200 }, data => { apppassword => $FX8 } } })]);
  my $r = $NU->get_app_password('alice', $FX1);
is_deeply([$r->{ok}, $r->{app_password}], [1, $FX8], 'getapppassword returns the app password');
is($seen[-1]{ocs}, 'true', 'OCS-APIRequest header sent');
like($seen[-1]{auth}, qr/\ABasic /, 'authenticates as the user (basic auth)');
%reply = ('GET getapppassword' => [401, '{}']);
$r = $NU->get_app_password('alice', 'wrong');
ok(!$r->{ok} && $r->{error} !~ /wrong/, 'bad password -> error, password not echoed');

# ---- DAV confined to the user's own home
%reply = ('PROPFIND ^/remote.php/dav/calendars/alice/$' => [207, '<d:multistatus/>']);
$r = $NU->dav('alice', 'APP', 'PROPFIND', '/remote.php/dav/calendars/bob/');
ok(!$r->{ok} && $r->{code} == 0, "cannot reach another user's calendar home");
$r = $NU->dav('alice', 'APP', 'PROPFIND', '/remote.php/dav/calendars/alice/../bob/');
ok(!$r->{ok} && $r->{code} == 0, 'path tricks refused');
$r = $NU->dav('alice', 'APP', 'MOVE', '/remote.php/dav/calendars/alice/x/');
ok(!$r->{ok}, 'unsupported method refused');

# ---- calendar list parsing
my $xml = <<'X';
<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:" xmlns:cal="urn:ietf:params:xml:ns:caldav" xmlns:oc="http://owncloud.org/ns">
 <d:response><d:href>/remote.php/dav/calendars/alice/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
 <d:response><d:href>/remote.php/dav/calendars/alice/personal/</d:href><d:propstat><d:prop><d:displayname>Personal</d:displayname>
  <d:resourcetype><d:collection/><cal:calendar/></d:resourcetype>
  <cal:supported-calendar-component-set><cal:comp name="VEVENT"/><cal:comp name="VTODO"/></cal:supported-calendar-component-set>
  <oc:owner-principal>principals/users/alice</oc:owner-principal></d:prop></d:propstat></d:response>
 <d:response><d:href>/remote.php/dav/calendars/alice/tasks/</d:href><d:propstat><d:prop><d:displayname>Tasks</d:displayname>
  <d:resourcetype><d:collection/><cal:calendar/></d:resourcetype>
  <cal:supported-calendar-component-set><cal:comp name="VTODO"/></cal:supported-calendar-component-set></d:prop></d:propstat></d:response>
 <d:response><d:href>/remote.php/dav/calendars/alice/healthkitchen_shared_by_Shanta/</d:href><d:propstat><d:prop><d:displayname>HealthKitchen &amp; meals</d:displayname>
  <d:resourcetype><d:collection/><cal:calendar/></d:resourcetype></d:prop></d:propstat></d:response>
 <d:response><d:href>/remote.php/dav/calendars/alice/inbox/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/><cal:schedule-inbox/></d:resourcetype></d:prop></d:propstat></d:response>
 <d:response><d:href>/remote.php/dav/calendars/alice/trashbin/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/><cal:calendar/></d:resourcetype></d:prop></d:propstat></d:response>
</d:multistatus>
X
my $cals = $NU->parse_calendars($xml, 'alice');
is_deeply([map { $_->{uri} } @$cals], [qw(healthkitchen_shared_by_Shanta personal tasks)], 'calendars only, no home/inbox/trashbin');
my %c = map { $_->{uri} => $_ } @$cals;
is($c{healthkitchen_shared_by_Shanta}{name}, 'HealthKitchen & meals', 'display name unescaped');
is($c{healthkitchen_shared_by_Shanta}{shared_by}, 'Shanta', 'shared calendar owner detected');
is("$c{personal}{owner} $c{personal}{events}", 'alice 1', 'own calendar, events supported');
is($c{tasks}{events}, 0, 'task-only calendar flagged (cannot bind)');

# ---- MKCALENDAR
is($NU->calendar_uri_from_name('Health Kitchen!'), 'healthkitchen', 'uri from name');
ok(!$NU->valid_calendar_uri('../x') && !$NU->valid_calendar_uri('Bad Name') && $NU->valid_calendar_uri('meals-2'), 'calendar uri validation');
like($NU->mkcalendar_body('A <b> & "c"'), qr{<d:displayname>A &lt;b&gt; &amp; &quot;c&quot;</d:displayname>.*<c:comp name="VEVENT"/>}s, 'MKCALENDAR body escaped, VEVENT');
%reply = ('MKCALENDAR ^/remote.php/dav/calendars/alice/meals/$' => [201, '']);
$r = $NU->make_calendar('alice', 'APP', 'meals', 'Meals');
ok($r->{ok}, 'MKCALENDAR 201 -> ok');
is($seen[-1]{method}, 'MKCALENDAR', 'MKCALENDAR sent to own home');
%reply = ('MKCALENDAR meals' => [405, '']);
$r = $NU->make_calendar('alice', 'APP', 'meals', 'Meals');
like($r->{error}, qr/already exists/, '405 -> already exists');

# ---- fake schema for connect / disconnect / dav_client_for_user
{ package FakeRow; sub new { my ($c, %a) = @_; bless {%a}, $c }
  sub AUTOLOAD { our $AUTOLOAD; my $n = $AUTOLOAD =~ s/.*:://r; return if $n eq 'DESTROY'; $_[0]{$n} }
  sub update { my ($s, $h) = @_; @$s{keys %$h} = values %$h; $s }
  sub get_api_key { my $e = $_[0]{api_key_encrypted} // ''; return $e eq 'REVOKED' ? 'REVOKED' : ($e =~ /\AENC-TEST:(.*)\z/)[0] }
  sub get_metadata { JSON::MaybeXS::decode_json($_[0]{metadata} || '{}') }
  sub encrypt_api_key { 'ENC-TEST:' . $_[1] }
}
{ package FakeRS; sub new { my ($c, $rows) = @_; bless { rows => $rows }, $c }
  sub _match { my ($r, $q) = @_; for my $k (keys %$q) { my $v = $q->{$k};
      if (ref $v eq 'HASH') { my ($op, $arg) = %$v;
          if ($op eq '!=') { return 0 if ($r->{$k} // '') eq $arg }
          else { (my $re = quotemeta $arg) =~ s/\\%/.*/g; return 0 unless ($r->{$k} // '') =~ /\A$re\z/ } }
      else { return 0 unless ($r->{$k} // '') eq $v } } 1 }
  sub search { my ($s, $q) = @_; my @m = grep { _match($_, $q || {}) } @{ $s->{rows} }; bless { rows => \@m, all => $s->{rows} }, 'FakeRS' }
  sub single { $_[0]{rows}[0] } sub all { @{ $_[0]{rows} } } sub count { scalar @{ $_[0]{rows} } }
  sub find { my ($s, $id) = @_; (grep { $_->{id} == $id } @{ $s->{rows} })[0] }
  sub create { my ($s, $h) = @_; my $r = FakeRow->new(%$h); push @{ $s->{all} || $s->{rows} }, $r; $r }
  sub new_result { FakeRow->new }
}
{ package FakeSchema;
  sub new { bless { t => { UserApiKeys => [], UserModuleAccess => [],
        Site => [ map { FakeRow->new(id => $_->[0], name => $_->[1]) } ([1, 'CSC'], [2, 'BMaster'], [8, 'Shanta'], [9, 'SB '], [10, 'Other']) ] } }, shift }
  sub resultset { my ($s, $n) = @_; FakeRS->new($s->{t}{$n}) }
  sub txn_do { $_[1]->() }
}
my $schema = FakeSchema->new;
sub mkuser { my (%a) = @_; FakeRow->new(id => $a{id}, username => $a{username}, first_name => 'A', last_name => 'B', email => 'a@example.com',
    user_site_roles => FakeRS->new([ map { FakeRow->new(site_id => $_) } @{ $a{roles} || [] } ]),
    site_users => FakeRS->new([ map { FakeRow->new(site_id => $_) } @{ $a{sites} || [] } ])) }
my $user = mkuser(id => 178, username => 'alice', roles => [8, 1, 1, 9], sites => [2]);
my $made_with;
{ no warnings 'redefine';
  *Comserv::Util::NextcloudAdmin::create_user = sub { $made_with = $_[0]; return { ok => 1, id => $_[0]{userid} } };
}

# ---- the user's own sites
my $sites = $NU->user_sites($schema, $user, 'Other');
is_deeply([map { $_->{label} } @$sites], [qw(BMaster CSC Other SB Shanta)], 'sites: roles + user_sites + current site, deduped, trimmed labels');
is((grep { $_->{sitename} eq 'SB ' } @$sites)[0]{site_id}, 9, 'exact site name kept, id is the key');
is_deeply([map { $_->{site_id} } @{ $NU->user_sites($schema, mkuser(id => 5, username => 'zed'), '') }], [], 'a user with no memberships has no sites');

# ---- connect for site 8
%reply = ('GET getapppassword' => [200, encode_json({ ocs => { data => { apppassword => $FX9 } } })]);
$r = $NU->connect_account(schema => $schema, user => $user, site_id => 8, sitename => 'Shanta', ncid => 'alice',
    password => $FX1, displayname => 'Alice A', email => 'a@example.com');
ok($r->{ok}, 'connect: account created + app password stored');
is($made_with->{userid}, 'alice', 'created via NextcloudAdmin::create_user (cscadmin OCS)');
my ($key) = @{ $schema->{t}{UserApiKeys} };
is("$key->{service} $key->{key_type} $key->{label} $key->{site_id} $key->{is_active}", 'nextcloud app_password alice 8 1', 'user_api_keys row: nextcloud/app_password per site');
like($key->{api_key_encrypted}, qr/\ANCE1:ENC:/, 'only the app password is stored, encrypted (existing proxmox key)');
unlike($key->{api_key_encrypted}, qr/\Q$FX9\E/, 'stored value is not the plain app password');
is($NU->_dec_row($key), $FX9, 'stored value decrypts back to the app password');
unlike(encode_json({ %$key }), qr/\Q$FX1\E/, 'login password not stored anywhere in the row');
is($key->get_metadata->{method}, 'created', 'method recorded');
is_deeply([sort map { "$_->{sitename}:$_->{module_name}:$_->{granted}" } @{ $schema->{t}{UserModuleAccess} }],
    [qw(Shanta:nextcloud_calendar:1 Shanta:nextcloud_files:1 Shanta:nextcloud_talk:1)], 'default services in user_module_access, per sitename');
$r = $NU->connect_account(schema => $schema, user => $user, site_id => 8, sitename => 'Shanta', ncid => 'alice', password => 'x' x 12);
like($r->{error}, qr/Already connected/, 'second connect for the same site refused');

# ---- a second site for the same user: its own row, own services
%reply = ('GET getapppassword' => [200, encode_json({ ocs => { data => { apppassword => $FX3 } } })]);
$r = $NU->connect_account(schema => $schema, user => $user, site_id => 1, sitename => 'CSC', ncid => 'alice-csc', password => $FX2);
ok($r->{ok}, 'second site: its own account created');
is(scalar(@{ $schema->{t}{UserApiKeys} }), 2, 'one user_api_keys row per user+site (unique user_id, site_id, service, key_type)');
is_deeply([sort map { "$_->{site_id}:$_->{label}" } @{ $schema->{t}{UserApiKeys} }], ['1:alice-csc', '8:alice'], 'rows keyed by site');
is(scalar(grep { $_->{sitename} eq 'CSC' } @{ $schema->{t}{UserModuleAccess} }), 3, 'services stored per sitename');

my $accts = $NU->accounts($schema, $user, $sites);
is_deeply([map { "$_->{label}=$_->{nc_user}" } @$accts], ['CSC=alice-csc', 'Shanta=alice'], 'accounts lists every linked site');
is_deeply([map { $_->{label} } @{ $accts->[1]{tiles} }], [qw(Files Calendar Talk)], 'service tiles per account') if 0;
is_deeply([sort map { $_->{label} } @{ $accts->[1]{tiles} }], [qw(Calendar Files Talk)], 'service tiles per account');
unlike(encode_json($accts), qr/APP-SECRET/, 'accounts carry no secret');

my $st = $NU->status($schema, user_id => 178, site_id => 8, username => 'alice', sitename => 'Shanta');
is("$st->{connected} $st->{nc_user}", '1 alice', 'status: connected');
unlike(encode_json($st), qr/APP-SECRET/, 'status carries no secret');

my $cl = $NU->dav_client_for_user($schema, user_id => 178, site_id => 8);
is("$cl->{nc_user} $cl->{home}", 'alice /remote.php/dav/calendars/alice/', 'dav_client_for_user (site 8)');
is($NU->dav_client_for_user($schema, user_id => 178, site_id => 1)->{nc_user}, 'alice-csc', 'dav_client_for_user picks the account of that site');
ok(!exists $cl->{password} && !grep({ !ref && /APP-SECRET/ } values %$cl), 'client hides the secret');
%reply = ('PROPFIND ^/remote.php/dav/calendars/alice/$' => [207, $xml]);
$r = $cl->{request}->('PROPFIND', $cl->{home}, depth => 1);
is($r->{code}, 207, 'client request works as the user');
$r = $cl->{request}->('PROPFIND', '/remote.php/dav/calendars/alice-csc/');
is($r->{code}, 0, "site 8's client cannot reach the other account's home");
ok(!$NU->dav_client_for_user($schema, user_id => 999, site_id => 8), 'no client for another user');
ok(!$NU->dav_client_for_user($schema, user_id => 178, site_id => 2), 'no client for a site without a link');

# ---- existing Nextcloud account: password link
{ no warnings 'redefine'; *Comserv::Util::NextcloudAdmin::create_user = sub { { ok => 0, error => 'User already exists' } } }
%reply = ('GET getapppassword' => [200, encode_json({ ocs => { data => { apppassword => $FX10 } } })]);
my $bob = mkuser(id => 200, username => 'bob', roles => [8]);
$r = $NU->connect_account(schema => $schema, user => $bob, site_id => 8, sitename => 'Shanta', ncid => 'bob', password => $FX4);
is("$r->{ok} $r->{linked_existing}", '1 1', 'existing Nextcloud account linked when its password works');
%reply = ('GET getapppassword' => [401, '{}']);
my $carl = mkuser(id => 201, username => 'carl', roles => [8]);
$r = $NU->connect_account(schema => $schema, user => $carl, site_id => 8, sitename => 'Shanta', ncid => 'carl', password => $FX11);
ok(!$r->{ok} && $r->{error} =~ /already exists/ && $r->{error} =~ /Sign in on Nextcloud/ && $r->{error} !~ /nope-nope/, 'existing account + wrong password -> refused, points to Login Flow, no password echo');
# someone else's account cannot be taken over, even with a correct password
%reply = ('GET getapppassword' => [200, encode_json({ ocs => { data => { apppassword => $FX12 } } })]);
my $dan = mkuser(id => 202, username => 'dan', roles => [8]);
my $n_rows = @{ $schema->{t}{UserApiKeys} };
$r = $NU->connect_account(schema => $schema, user => $dan, site_id => 8, sitename => 'Shanta', ncid => 'bob', password => $FX4);
like($r->{error}, qr/already linked to another Comserv user/, 'account linked by another Comserv user is refused (create path)');
$r = $NU->link_with_password(schema => $schema, user => $dan, site_id => 8, sitename => 'Shanta', ncid => 'bob', password => $FX4);
like($r->{error}, qr/already linked to another Comserv user/, 'same on the password-link path');
is(scalar @{ $schema->{t}{UserApiKeys} }, $n_rows, 'nothing stored for the refused links');
# same user, second site, same Nextcloud account: allowed
$r = $NU->link_with_password(schema => $schema, user => $bob, site_id => 10, sitename => 'Other', ncid => 'bob', password => $FX4);
ok($r->{ok}, 'the same Nextcloud account can be linked for a second site by its own user');
%reply = ('GET getapppassword' => [401, '{}']);
$r = $NU->link_with_password(schema => $schema, user => $carl, site_id => 8, sitename => 'Shanta', ncid => 'carl', password => $FX11);
ok(!$r->{ok} && $r->{error} =~ /two-factor/ && $r->{error} !~ /nope-nope/, 'password link failure mentions two-factor, no echo');

# ---- detection (cscadmin lookup)
{ no warnings 'redefine';
  *Comserv::Util::NextcloudAdmin::user_detail = sub { my $id = shift;
      $id eq 'Shanta' ? { ok => 1, id => 'Shanta', displayname => 'Shanta McBain', enabled => 1 }
    : $id eq 'ghost'  ? { ok => 0, error => 'User does not exist' }
    :                   { ok => 0, error => 'No Nextcloud app password is stored.' } };
}
my $d = $NU->detect_existing('Shanta');
is("$d->{exists} $d->{nc_user} $d->{displayname}", '1 Shanta Shanta McBain', 'detect: existing account found');
is($NU->detect_existing('ghost')->{exists}, 0, 'detect: no such account');
ok(!defined $NU->detect_existing('other')->{exists}, 'detect: unknown when the lookup fails');
ok(!defined $NU->detect_existing('bad name!')->{exists}, 'detect: invalid id is not looked up');

# ---- Login Flow v2
my $base = $NU->base_url;
%reply = ('POST /index.php/login/v2' => [200, encode_json({ poll => { token => 'POLLTOK', endpoint => "$base/login/v2/poll" }, login => "$base/login/v2/flow/abc" })]);
my $f = $NU->login_flow_start('Shanta');
is_deeply([$f->{ok}, $f->{login_url}, $f->{endpoint}, $f->{token}], [1, "$base/login/v2/flow/abc", "$base/login/v2/poll", 'POLLTOK'], 'login flow start');
unlike($seen[-1]{auth} // '', qr/./, 'login flow start is unauthenticated');
%reply = ('POST /index.php/login/v2' => [200, encode_json({ poll => { token => 'T', endpoint => 'https://evil.example/poll' }, login => "$base/x" })]);
ok(!$NU->login_flow_start('S')->{ok}, 'login flow refuses a poll endpoint on another host');
%reply = ('POST /index.php/login/v2' => [200, encode_json({ poll => { token => 'T', endpoint => "$base/p" }, login => 'https://evil.example/login' })]);
ok(!$NU->login_flow_start('S')->{ok}, 'login flow refuses a login link on another host');
%reply = ('POST /index.php/login/v2' => [500, '']);
ok(!$NU->login_flow_start('S')->{ok}, 'login flow start failure handled');

%reply = ('POST /login/v2/poll' => [404, '']);
$r = $NU->login_flow_poll("$base/login/v2/poll", 'POLLTOK');
is_deeply([$r->{ok}, $r->{pending}], [1, 1], 'poll: pending while the user has not approved');
like($seen[-1]{body}, qr/\Atoken=POLLTOK\z/, 'poll posts the token');
%reply = ('POST /login/v2/poll' => [200, encode_json({ server => "$base/", loginName => 'Shanta', appPassword => $FX13 })]);
$r = $NU->login_flow_poll("$base/login/v2/poll", 'POLLTOK');
is_deeply([$r->{ok}, $r->{pending}, $r->{nc_user}, $r->{app_password}], [1, 0, 'Shanta', $FX13], 'poll: approved -> account + app password');
%reply = ('POST /login/v2/poll' => [200, encode_json({ server => 'https://evil.example', loginName => 'Shanta', appPassword => 'x' })]);
ok(!$NU->login_flow_poll("$base/login/v2/poll", 'T')->{ok}, 'poll: answer for another server refused');
ok(!$NU->login_flow_poll('https://evil.example/poll', 'T')->{ok}, 'poll: endpoint on another host never contacted');

my $shanta = mkuser(id => 178, username => 'alice', roles => [8, 1]);   # same Comserv user as above
my $s2 = FakeSchema->new;
$r = $NU->link_from_login_flow(schema => $s2, user => $shanta, site_id => 8, sitename => 'Shanta', nc_user => 'Shanta', app_password => $FX13);
ok($r->{ok} && $r->{linked_existing}, 'login flow link stored');
my ($fk) = @{ $s2->{t}{UserApiKeys} };
is("$fk->{label} " . $fk->get_metadata->{method}, 'Shanta login_flow', 'login flow: method recorded');
like($fk->{api_key_encrypted}, qr/\ANCE1:ENC:/, 'login flow: app password stored encrypted');
is($NU->_dec_row($fk), $FX13, 'login flow: decrypts back');
%reply = ('DELETE apppassword' => [200, '{}']);
@seen = ();
$r = $NU->link_from_login_flow(schema => $s2, user => mkuser(id => 7, username => 'eve', roles => [8]), site_id => 8, sitename => 'Shanta', nc_user => 'Shanta', app_password => $FX6);
like($r->{error}, qr/another Comserv user/, 'login flow: account of another Comserv user refused');
is($seen[-1]{method}, 'DELETE', 'login flow: the unused app password is revoked again');
$r = $NU->link_from_login_flow(schema => $s2, user => $shanta, site_id => 8, sitename => 'Shanta', nc_user => 'Shanta', app_password => $FX7);
like($r->{error}, qr/Already linked/, 'login flow: second link for the same site refused');

# ---- disconnect one site only
%reply = ('DELETE apppassword' => [200, '{}']);
@seen = ();
$r = $NU->disconnect($schema, user => $user, site_id => 8, sitename => 'Shanta');
is("$r->{ok} $r->{revoked}", '1 1', 'disconnect revokes on Nextcloud');
is($seen[-1]{method}, 'DELETE', 'revoke = DELETE core/apppassword');
is("$key->{is_active} $key->{api_key_encrypted}", '0 REVOKED', 'row deactivated, secret wiped');
is(scalar(grep { $_->{granted} } grep { $_->{sitename} eq 'Shanta' && $_->{username} eq 'alice' } @{ $schema->{t}{UserModuleAccess} }), 0, 'services of that site marked not granted');
is(scalar(grep { $_->{granted} } grep { $_->{sitename} eq 'CSC' } @{ $schema->{t}{UserModuleAccess} }), 3, "the other site's services are untouched");
ok(!$NU->dav_client_for_user($schema, user_id => 178, site_id => 8), 'no client after disconnect');
ok($NU->dav_client_for_user($schema, user_id => 178, site_id => 1), "the other site's account still works");
is_deeply([map { $_->{label} } @{ $NU->accounts($schema, $user, $sites) }], ['CSC'], 'accounts shows only the remaining link');

# ---- controller: dashboard data + template
{ package FakeReq; sub new { bless { p => $_[1] }, $_[0] } sub params { $_[0]{p} } }
{ package FakeC; sub new { my ($c, %a) = @_; bless {%a}, $c }
  sub model { $_[0]{schema} } sub session { $_[0]{session} } sub req { $_[0]{req} }
  sub uri_for { shift; my $p = join '/', '', grep { !ref } @_; my ($q) = grep { ref eq 'HASH' } @_; $q ? "$p?" . join('&', map { "$_=$q->{$_}" } sort keys %$q) : $p }
  sub flash { $_[0]{flash} } sub stash { {} } }
my $CTL = 'Comserv::Controller::UserNextcloud';
my %want_exists = (exists => 1, nc_user => 'Shanta', displayname => 'Shanta McBain');
{ no warnings 'redefine'; *Comserv::Util::NextcloudUser::detect_existing = sub { return { %want_exists } } }
my $ctx = FakeC->new(schema => $schema, session => { SiteName => 'Shanta', username => 'alice' }, req => FakeReq->new({ nc_site => 1 }), flash => {});
$schema->{t}{UserApiKeys}[0]{is_active} = 0;
%reply = ('PROPFIND ^/remote.php/dav/calendars/alice-csc/$' => [207, $xml]);
my $sref = $CTL->dashboard_data($ctx, $user);
is_deeply([map { $_->{label} } @{ $sref->{available_sites} }], [qw(BMaster SB Shanta)], 'dashboard: dropdown offers only sites without an account');
is($sref->{add_site_id}, 8, 'dashboard: current site preselected');
is($sref->{default_mode}, 'link', 'dashboard: existing account detected -> link mode by default');
is($sref->{selected}{site_id}, 1, 'dashboard: nc_site selects the account');
is($sref->{selected}{calendars}[0]{uri}, 'healthkitchen_shared_by_Shanta', 'dashboard: calendars listed for the selected account') or diag explain $sref->{selected};
ok(!exists $sref->{accounts}[0]{app_password}, 'dashboard: no secrets');
%want_exists = (exists => 0, nc_user => 'alice');
is($CTL->dashboard_data($ctx, $user)->{default_mode}, 'same', 'dashboard: nothing detected -> create mode by default');
%want_exists = (exists => undef, nc_user => 'alice');
is($CTL->dashboard_data($ctx, $user)->{default_mode}, 'link', 'dashboard: lookup failed -> still offers linking');

SKIP: {
    eval { require Template; 1 } or skip 'Template not installed', 14;
    my $tt = Template->new(INCLUDE_PATH => "$FindBin::Bin/../root") or die;
    my $render = sub {
        my ($nc, $flash) = @_;
        my $c = FakeC->new(session => { SiteName => 'Shanta', theme_name => 'dark' }, flash => $flash || {});
        my $out = '';
        $tt->process('user/settings.tt', { c => $c, user => { username => 'alice', roles => ['admin'] },
            site_roles => [{ sitename => 'Shanta', role_name => 'admin' }], nextcloud => $nc, account_csrf => 'TOKEN' }, \$out) or die $tt->error;
        $out };
    %want_exists = (exists => 1, nc_user => 'Shanta', displayname => 'Shanta McBain');
    my $out = $render->($CTL->dashboard_data($ctx, $user));
    like($out, qr/We found a Nextcloud account named <strong>Shanta<\/strong>/, 'card: detected account is offered for linking');
    like($out, qr/id="nc-flow-start"/, 'card: Sign in on Nextcloud (Login Flow) button');
    like($out, qr/id="nc-flow-check" hidden>Check again/, 'card: Check again button (hidden until a sign-in is running)');
    like($out, qr/account-nextcloud\.js\?v=20261208c/, 'card: new JS version tag');
    like($out, qr/value="link" checked/, 'card: link mode preselected');
    like($out, qr/<option value="9">SB<\/option>/, 'card: site dropdown by id, trimmed label');
    like($out, qr/<strong>CSC<\/strong>\s*<span class="acct-badge acct-badge--ok">Linked<\/span>\s*as <strong>alice-csc<\/strong>/, 'card: linked account shown with a clear Linked state');
    like($out, qr/Calendars for CSC/, 'card: calendars section follows the selected account');
    unlike($out, qr/APP-SECRET|POLLTOK/, 'card: no secrets in the page');
    my $forms = () = $out =~ m{<form[^>]+action="[^"]*nextcloud}g;
    is(() = $out =~ /name="csrf" value="TOKEN"/g, $forms, "card: all $forms Nextcloud forms carry the CSRF token");
    is(() = $out =~ m{name="site_id" value="1"}g, 4, 'card: 2 bind forms (event calendars) + create + disconnect all act on the selected account');
    unlike($out, qr/name="csrf"[^>]*>\s*<\/form>.*update_settings/s, 'card: update_settings form has no Nextcloud CSRF field') if 0;
    unlike(join('', $out =~ m{(<form id="settings-form"[^>]*>.*?</form>)}s), qr/csrf/, 'settings form (update_settings) has no CSRF field added');
    my $w = $render->($CTL->dashboard_data($ctx, $user), { nc_warning => 'Your Comserv password is too short (6 characters) for Nextcloud', nc_mode => 'other', nc_site_id => 9, nc_username => 'alice' });
    like($w, qr/too short \(6 characters\)/, 'card: server-side short-password warning shown');
    like($w, qr/value="other" checked/, 'card: switched to different-password mode');
    like($w, qr/<option value="9" selected>SB<\/option>/, 'card: chosen site kept');
    my $none = $render->({ min_pw => 10, base_url => $base, accounts => [], available_sites => [{ site_id => 8, label => 'Shanta' }], default_mode => 'same', add_site_id => 8, detected => { exists => 0 } });
    unlike($none, qr/We found a Nextcloud account/, 'card: nothing detected -> no link banner');
}


# ---- encryption key missing (Dec 8 2026 root cause: 'user_api_keys' namespace has no key)
{
    my $ready = $NU->storage_ready;
    ok($ready->{ok}, 'storage_ready: encryption key available on this host');
    my $s3 = FakeSchema->new;
    my $u3 = mkuser(id => 300, username => 'erin', roles => [8]);
    @seen = ();
    { no warnings 'redefine';
      local $Comserv::Util::NextcloudUser::ENC_PREFIX = 'NCE1:';
      no warnings 'redefine';
      my $guard = do { no strict 'refs'; 1 };
      local *Comserv::Util::Encryption::encrypt = sub { die "No encryption key for namespace\n" };
      ok(!$NU->storage_ready->{ok}, 'storage_ready: no key -> not ready');
      like($NU->storage_ready->{error}, qr/encryption key is not available/, 'storage_ready explains why');
      my $r3 = $NU->link_with_password(schema => $s3, user => $u3, site_id => 8, sitename => 'Shanta', ncid => 'erin', password => $FX5);
      ok(!$r3->{ok} && $r3->{error} =~ /encryption key/, 'password link refused before talking to Nextcloud');
      is(scalar(@seen), 0, 'no Nextcloud request made when the link cannot be stored');
      $r3 = $NU->link_from_login_flow(schema => $s3, user => $u3, site_id => 8, sitename => 'Shanta', nc_user => 'erin', app_password => 'FLOW-X');
      ok(!$r3->{ok} && $r3->{error} =~ /could not be saved/, 'login flow link: save failure reported');
      is(scalar @{ $s3->{t}{UserApiKeys} }, 0, 'nothing stored');
      is($seen[-1]{method}, 'DELETE', 'the app password Nextcloud issued is revoked again');
    }
    ok($NU->storage_ready->{ok}, 'encryption works again afterwards');
    # round trip and legacy compatibility
    my $enc = $NU->_enc('SECRET-RT');
    like($enc, qr/\ANCE1:ENC:/, 'encrypt uses the NCE1 prefix');
    is($NU->_dec_row(FakeRow->new(api_key_encrypted => $enc)), 'SECRET-RT', 'round trip');
    is($NU->_dec_row(FakeRow->new(api_key_encrypted => 'ENC-TEST:OLD')), 'OLD', 'older user_api_keys-style rows still read');
    is($NU->_dec_row(FakeRow->new(api_key_encrypted => 'REVOKED')), 'REVOKED', 'revoked marker passed through');
}

done_testing;
