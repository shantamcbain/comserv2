#!/usr/bin/env perl
# Cookie session or Bearer identity for /api/app/context, /api/app/server-info
# and /navigation/user_nav_links. In-memory SQLite + fake $c; tokens are FAKE.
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
    *Comserv::Util::Logging::log_with_details = sub {
        my ( $s, $c, $l, $f, $n, $sub, $msg ) = @_;
        push @LOG, "[$l] $sub: " . ( $msg // '' );
        1;
    };
}

{
    package T::Schema;
    use base 'DBIx::Class::Schema';
    package T::Result::User;
    use base 'DBIx::Class::Core';
    __PACKAGE__->table('users');
    __PACKAGE__->add_columns(
        id => { data_type => 'integer', is_auto_increment => 1 },
        map { $_ => { data_type => 'text', is_nullable => 1 } } qw(username roles status)
    );
    __PACKAGE__->set_primary_key('id');
    package T::Result::ApiToken;
    use base 'DBIx::Class::Core';
    __PACKAGE__->table('api_tokens');
    __PACKAGE__->add_columns(
        id      => { data_type => 'integer', is_auto_increment => 1 },
        user_id => { data_type => 'integer', is_nullable => 1 },
        map { $_ => { data_type => 'text', is_nullable => 1 } }
          qw(token_hash token_name is_active created_at expires_at last_used_at revoked_at
             scope_sites scope_modules scope_actions own_only)
    );
    __PACKAGE__->set_primary_key('id');
    __PACKAGE__->belongs_to( user => 'T::Result::User', 'user_id' );
}
T::Schema->register_class( User     => 'T::Result::User' );
T::Schema->register_class( ApiToken => 'T::Result::ApiToken' );
my $schema = T::Schema->connect( 'dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, sqlite_unicode => 1 } );
$schema->deploy;

$schema->resultset('User')->populate( [
    [qw(id username roles status)],
    [ 1, 'shanta',       'admin,developer', 'active' ],
    [ 2, 'asleep',       'normal',          'inactive' ],
    [ 3, 'cscdeveloper', 'normal,developer','active' ],
] );
my %T = map { $_ => "fake-app-token-$_-0001" } qw(plain revoked inactive);
my $now = '2026-11-30 16:00:00';
$schema->resultset('ApiToken')->create( {
    id => 1, user_id => 1, token_hash => sha256_hex( $T{plain} ),
    token_name => 'plain', is_active => 1, created_at => $now,
} );
$schema->resultset('ApiToken')->create( {
    id => 2, user_id => 1, token_hash => sha256_hex( $T{revoked} ),
    token_name => 'revoked', is_active => 1, created_at => $now, revoked_at => $now,
} );
$schema->resultset('ApiToken')->create( {
    id => 3, user_id => 2, token_hash => sha256_hex( $T{inactive} ),
    token_name => 'inactive', is_active => 1, created_at => $now,
} );

{
    package FakeReq;
    sub new { my ( $c, %a ) = @_; bless { method => 'GET', headers => {}, params => {}, %a }, $c }
    sub method { $_[0]{method} }
    sub address { '203.0.113.9' }
    sub params { $_[0]{params} }
    sub header { $_[0]{headers}{ lc $_[1] } }
    sub content_type { '' }
    sub body { undef }
    package FakeRes;
    sub new { bless { status => 200, headers => {} }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { $_[0]{headers}{ $_[1] } = $_[2] if @_ > 2; $_[0]{headers}{ $_[1] } }
    package FakeUser;
    sub new { my ( $c, %a ) = @_; bless {%a}, $c }
    sub username { $_[0]{username} }
    sub id { $_[0]{id} }
    sub roles { $_[0]{roles} }
    sub get { $_[0]{ $_[1] } }
    package FakeC;
    sub new {
        my ( $c, %a ) = @_;
        my $s = bless { %a, res => FakeRes->new }, $c;
        $s->{req}     = FakeReq->new( %{ $a{req} || {} } );
        $s->{session} ||= {};
        $s->{stash}   ||= {};
        $s;
    }
    sub req { $_[0]{req} }
    sub res { $_[0]{res} }
    sub session { $_[0]{session} }
    sub stash { $_[0]{stash} }
    sub model { $_[0]{model} }
    sub detach { die { detach => 1 } }
    sub sessionid { $_[0]{sessionid} }
    sub user { $_[0]{user} }
    sub can {
        my ( $self, $m ) = @_;
        return 0 if $m eq 'sessionid' && !exists $self->{sessionid};
        return 0 if $m eq 'user'      && !exists $self->{user};
        return $self->SUPER::can($m);
    }
    package FakeModel;
    sub new { bless {}, shift }
    sub resultset { $schema->resultset( $_[1] ) }
}

sub mk {
    my (%a) = @_;
    my $c = FakeC->new(
        model   => FakeModel->new,
        session => $a{session} || {},
        stash   => { SiteName => $a{site} || '3d' },
        req     => {
            method  => $a{method} || 'GET',
            headers => ( $a{token} ? { authorization => "Bearer $T{$a{token}}" } : {} ),
        },
    );
    $c->{sessionid} = $a{sessionid} if exists $a{sessionid};
    $c->{user}      = $a{user}      if exists $a{user};
    return $c;
}

use Comserv::Util::AppSessionAuth;
my $A = 'Comserv::Util::AppSessionAuth';

my $r = $A->identify( mk( session => { user_id => 3, username => 'cscdeveloper', roles => [ 'normal', 'developer' ], SiteName => 'CSC' } ) );
ok( $r->{ok} && $r->{via} eq 'session' && $r->{username} eq 'cscdeveloper', 'cookie session identity' );
is_deeply( $r->{roles}, [ 'normal', 'developer' ], 'roles come from the session as a list' );
is( $r->{sitename}, '3d', 'sitename prefers stash SiteName' );

$r = $A->identify( mk( session => { username => 'clerk', roles => 'Admin, Editor' } ) );
ok( $r->{ok} && $r->{username} eq 'clerk', 'session with username and no user_id is still accepted' );
is_deeply( $r->{roles}, [ 'admin', 'editor' ], 'string roles are split and lowercased' );

$r = $A->identify( mk() );
is_deeply( [ @$r{qw(ok status code)} ], [ 0, 401, 'not_authenticated' ], 'no credentials: 401 not_authenticated' );
unlike( $r->{error} // '', qr/Authorization header/i, 'signed-out error is not a Bearer-header message' );

$r = $A->identify( mk( token => 'plain' ) );
ok( $r->{ok} && $r->{via} eq 'token' && $r->{username} eq 'shanta' && $r->{user_id} == 1, 'Bearer token acts as its user' );
is_deeply( $r->{roles}, [ 'admin', 'developer' ], 'Bearer roles come from the stored user' );

my $both = mk( session => { user_id => 3, username => 'cscdeveloper', roles => ['developer'] }, token => 'plain' );
is( $A->identify($both)->{via}, 'session', 'session wins when both cookie and Bearer are present' );

my $bad = mk();
$bad->req->{headers}{authorization} = 'Bearer not-a-real-token';
$r = $A->identify($bad);
is_deeply( [ @$r{qw(ok status code)} ], [ 0, 401, 'unauthorized' ], 'unknown token: 401 unauthorized' );

$r = $A->identify( mk( token => 'revoked' ) );
is( $r->{status}, 403, 'revoked token: 403' );
$r = $A->identify( mk( token => 'inactive' ) );
is( $r->{status}, 403, 'inactive token user: 403' );

my $from_user = mk( user => FakeUser->new( username => 'pat', id => 9, roles => 'admin' ) );
$r = $A->identify($from_user);
ok( $r->{ok} && $r->{via} eq 'user' && $r->{username} eq 'pat', '$c->user fills in when session keys are missing' );
is_deeply( $r->{roles}, ['admin'], 'roles come from $c->user' );

my $partial = mk(
    session => { user_id => 9 },
    user    => FakeUser->new( username => 'pat', id => 9, roles => ['developer'] ),
);
$r = $A->identify($partial);
ok( $r->{ok} && $r->{via} eq 'session' && $r->{username} eq 'pat', 'incomplete session is completed from $c->user' );

# sessionid present but empty session (wrong/unknown cookie) is not authenticated
$r = $A->identify( mk( sessionid => 'abc123def4567890abcd', session => {} ) );
is( $r->{code}, 'not_authenticated', 'session id with empty session is signed out' );

# no sessionid means do not create/look up a throw-away session
$r = $A->identify( mk( sessionid => undef, session => { username => 'should-not-see' } ) );
is( $r->{code}, 'not_authenticated', 'absent sessionid does not invent a login' );

my $rc = mk();
eval { $A->reject( $rc, $A->identify($rc) ) };
is( $rc->res->status, 401, 'reject status 401' );
is( $rc->res->header('WWW-Authenticate'), 'Bearer', '401 carries WWW-Authenticate' );
my $body = decode_json( $rc->res->{body} );
is_deeply( $body, { success => 0, error => 'Not authenticated. Please log in first.', code => 'not_authenticated' },
    'reject JSON is {success:0, error, code}' );

ok( !grep( { /fake-app-token/ } @LOG ), 'tokens never logged' );

done_testing;
