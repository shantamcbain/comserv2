#!/usr/bin/env perl
# HealthKitchen JSON API auth (todo #2843): session or Bearer token (scope module
# healthkitchen, action read|update), token acts as its user and never leaves a
# login behind. In-memory SQLite + fake $c; every token here is a FAKE value.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(decode_json);
use Digest::SHA qw(sha256_hex);

BEGIN {
    for my $m (qw(DBD::SQLite SQL::Translator)) {
        eval "require $m; 1" or plan skip_all => "$m not installed";
    }
}

use Comserv::Util::Logging;
my @LOG;
{
    no warnings qw(redefine once);
    *Comserv::Util::Logging::log_with_details = sub { my ($s, $c, $l, $f, $n, $sub, $msg) = @_; push @LOG, "[$l] $sub: " . ($msg // ''); 1 };
}

{
    package T::Schema;           use base 'DBIx::Class::Schema';
    package T::Result::User;     use base 'DBIx::Class::Core';
    __PACKAGE__->table('users');
    __PACKAGE__->add_columns(id => { data_type => 'integer', is_auto_increment => 1 }, map { $_ => { data_type => 'text', is_nullable => 1 } } qw(username roles status));
    __PACKAGE__->set_primary_key('id');
    package T::Result::ApiToken; use base 'DBIx::Class::Core';
    __PACKAGE__->table('api_tokens');
    __PACKAGE__->add_columns(id => { data_type => 'integer', is_auto_increment => 1 }, user_id => { data_type => 'integer', is_nullable => 1 },
        map { $_ => { data_type => 'text', is_nullable => 1 } } qw(token_hash token_name is_active created_at expires_at last_used_at revoked_at scope_sites scope_modules scope_actions own_only));
    __PACKAGE__->set_primary_key('id');
    __PACKAGE__->belongs_to(user => 'T::Result::User', 'user_id');
}
T::Schema->register_class(User => 'T::Result::User');
T::Schema->register_class(ApiToken => 'T::Result::ApiToken');
my $schema = T::Schema->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, sqlite_unicode => 1 });
$schema->deploy;

$schema->resultset('User')->populate([
    [qw(id username roles status)],
    [1, 'shanta', 'admin',  'active'],
    [2, 'asleep', 'normal', 'inactive'],
]);
my %T = map { $_ => "fake-token-$_-0001" } qw(plain scoped wrongmod wrongact wrongsite readonly revoked inactive star);
my $now = '2026-11-28 09:00:00';
my @rows = (
    # name,       user, sites, modules,            actions,      revoked
    [ plain    => 1, undef,  undef,              undef,        undef ],
    [ scoped   => 1, 'CSC',  'healthkitchen',    'read,update', undef ],
    [ wrongmod => 1, undef,  'todo',             'read,update', undef ],
    [ wrongact => 1, undef,  'healthkitchen',    'read',       undef ],
    [ wrongsite=> 1, 'Other',undef,              undef,        undef ],
    [ readonly => 1, undef,  'healthkitchen',    'read',       undef ],
    [ revoked  => 1, undef,  undef,              undef,        $now  ],
    [ inactive => 2, undef,  undef,              undef,        undef ],
    [ star     => 1, undef,  '*',                '*',          undef ],
);
my $id = 0;
$schema->resultset('ApiToken')->create({ id => ++$id, user_id => $_->[1], token_hash => sha256_hex($T{$_->[0]}), token_name => $_->[0],
    is_active => 1, created_at => $now, revoked_at => $_->[5], scope_sites => $_->[2], scope_modules => $_->[3], scope_actions => $_->[4] }) for @rows;

{
    package FakeReq;
    sub new { my ($c, %a) = @_; bless { method => 'POST', headers => {}, params => {}, %a }, $c }
    sub method { $_[0]{method} } sub address { '203.0.113.9' } sub params { $_[0]{params} }
    sub header { $_[0]{headers}{lc $_[1]} } sub content_type { '' } sub body { undef }
    package FakeRes;
    sub new { bless { status => 200, headers => {} }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { $_[0]{headers}{$_[1]} = $_[2] if @_ > 2; $_[0]{headers}{$_[1]} }
    package FakeC;
    sub new { my ($c, %a) = @_; my $s = bless { %a, res => FakeRes->new }, $c; $s->{req} = FakeReq->new(%{ $a{req} || {} }); $s->{session} ||= {}; $s->{stash} ||= {}; $s }
    sub req { $_[0]{req} } sub res { $_[0]{res} } sub session { $_[0]{session} } sub stash { $_[0]{stash} }
    sub model { $_[0]{model} } sub detach { die { detach => 1 } }
    package FakeModel;
    sub new { bless {}, shift } sub resultset { $schema->resultset($_[1]) }
}
sub mk {
    my (%a) = @_;
    return FakeC->new( model => FakeModel->new, session => $a{session} || {}, stash => { SiteName => $a{site} || 'CSC' },
        req => { method => $a{method} || 'POST', headers => ( $a{token} ? { authorization => "Bearer $T{$a{token}}" } : {} ) } );
}

use Comserv::Util::HealthKitchen::ApiAuth;
my $A = 'Comserv::Util::HealthKitchen::ApiAuth';

# ---- identify -------------------------------------------------------------------
my $r = $A->identify( mk( session => { user_id => 7, username => 'sess' } ) );
is( $r->{via}, 'session', 'session identity kept' );
$r = $A->identify( mk() );
is_deeply( [ @$r{qw(ok status code)} ], [ 0, 401, 'not_authenticated' ], 'no credentials: 401' );
$r = $A->identify( mk( token => 'plain' ) );
ok( $r->{ok} && $r->{via} eq 'token' && $r->{username} eq 'shanta' && $r->{user_id} == 1, 'unscoped token acts as its user' );
is_deeply( $r->{roles}, ['admin'], 'roles come from the stored user' );
$r = $A->identify( mk( token => 'scoped' ) );
ok( $r->{ok}, 'healthkitchen scoped token (read,update) accepted for POST' );
$r = $A->identify( mk( token => 'star' ) );
ok( $r->{ok}, '* scope accepted' );
$r = $A->identify( mk( token => 'wrongmod' ) );
is_deeply( [ @$r{qw(ok status code)} ], [ 0, 403, 'token_scope' ], 'token scoped to another module: 403' );
$r = $A->identify( mk( token => 'wrongact' ) );
is( $r->{status}, 403, 'read-only token refused for POST' );
$r = $A->identify( mk( token => 'readonly', method => 'GET' ) );
ok( $r->{ok}, 'read-only token accepted for GET' );
$r = $A->identify( mk( token => 'wrongsite' ) );
is( $r->{status}, 403, 'token scoped to another site: 403' );
$r = $A->identify( mk( token => 'revoked' ) );
is( $r->{status}, 403, 'revoked token: 403' );
$r = $A->identify( mk( token => 'inactive' ) );
is( $r->{status}, 403, 'inactive token user: 403' );
my $bad = mk(); $bad->req->{headers}{authorization} = 'Bearer not-a-real-token';
$r = $A->identify($bad);
is_deeply( [ @$r{qw(ok status)} ], [ 0, 401 ], 'unknown token: 401' );
my $sess_and_bad = mk( session => { user_id => 7, username => 'sess' } );
is( $A->identify($sess_and_bad)->{via}, 'session', 'session wins when logged in' );
is( $A->action_for_method('GET'), 'read', 'GET = read' );
is( $A->action_for_method('POST'), 'update', 'POST = update' );

# ---- run_as: lends the user, then removes it -----------------------------------
my $c = mk( token => 'plain' );
my $tid = $A->identify($c);
my $seen = $A->run_as( $c, $tid, sub { join ',', map { ref $_ ? join('+', @$_) : $_ } @{ $c->session }{qw(user_id username roles)} } );
is( $seen, '1,shanta,admin', 'session keys visible inside run_as' );
ok( !exists $c->session->{user_id} && !exists $c->session->{username} && !exists $c->session->{roles}, 'keys removed afterwards: no login left behind' );
eval { $A->run_as( $c, $tid, sub { die "boom\n" } ) };
ok( !exists $c->session->{user_id}, 'keys removed even when the code dies' );
my $sc = mk( session => { user_id => 7, username => 'sess', roles => ['x'] } );
$A->run_as( $sc, $A->identify($sc), sub { $sc->session->{user_id} = 99 } );
is( $sc->session->{user_id}, 99, 'session identity is not rewritten by run_as' );

# ---- reject ---------------------------------------------------------------------
my $rc = mk();
eval { $A->reject( $rc, { status => 401, code => 'unauthorized', error => 'nope' } ) };
is( $rc->res->status, 401, 'reject status' );
is( $rc->res->header('WWW-Authenticate'), 'Bearer', '401 carries WWW-Authenticate' );
is_deeply( decode_json( $rc->res->{body} ), { ok => 0, success => 0, error => 'nope', code => 'unauthorized' }, 'reject JSON' );

# ---- controller: gate order, with the HealthKitchen writers stubbed -------------
require Comserv::Controller::Api::HealthKitchen;
my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::Api::HealthKitchen';
my $allowed = 1; my @applied;
{
    no warnings qw(redefine once);
    *Comserv::Util::HealthKitchen::AppDashboard::allowed = sub { $allowed && $_[1]->session->{user_id} ? 1 : 0 };
    *Comserv::Util::HealthKitchen::SlotApi::apply = sub { push @applied, [ $_[1]->session->{username}, { %{ $_[2] } } ]; { status => 200, body => { success => 1 } } };
    *Comserv::Util::HealthKitchen::SlotApi::params = sub { { slot => 'x', verb => 'start' } };
}
sub hit { my ($c) = @_; eval { $ctrl->slot($c); 1 } or do { die $@ unless ref $@ eq 'HASH' && $@->{detach} }; return $c->res }
my $res = hit( mk( token => 'scoped' ) );
is( $res->status, 200, 'POST with a scoped token reaches the writer' );
is( $applied[-1][0], 'shanta', 'writer sees the token user' );
$res = hit( mk() );
is( $res->status, 401, 'no token: 401, writer not called' );
is( scalar @applied, 1, 'writer not called without auth' );
$res = hit( mk( token => 'wrongmod' ) );
is( $res->status, 403, 'wrong scope: 403' );
$res = hit( mk( method => 'GET', token => 'plain' ) );
is( $res->status, 405, 'GET on /slot: 405' );
$allowed = 0;
$res = hit( mk( token => 'plain' ) );
is( $res->status, 403, 'no Health Kitchen add-on: 403' );
is( decode_json( $res->{body} )->{code}, 'no_access', 'code no_access' );
$allowed = 1;
ok( !grep( { /fake-token/ } @LOG ), 'tokens never logged' );

done_testing;
