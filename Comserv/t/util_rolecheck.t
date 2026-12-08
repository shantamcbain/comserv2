#!/usr/bin/env perl
# AF-12 (todo #2982): Util::RoleCheck. roles_for_site merging and failure, the
# role -> capability map, unknown capability, and the phase-1 log-only shadow().
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use Comserv::Util::RoleCheck;
use Comserv::Util::AccessCheck;
use Comserv::Util::AI::EditorAccess;
use Comserv::Util::Logging;

my @LOG;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { my ($s, $c, $level, $f, $l, $sub, $msg) = @_; push @LOG, { level => $level, sub => $sub, msg => $msg }; 1 };
}
sub shadow_lines { return grep { $_->{msg} =~ /ROLECHECK-SHADOW/ } @LOG }

{
    package Fake::C;
    sub new { my ($c, %a) = @_; bless { session => $a{session}, stash => { SiteName => ($a{site} // 'CSC') } }, $c }
    sub session { $_[0]{session} } sub stash { $_[0]{stash} }
    sub model { 'fake-schema' }
}
sub ctx {
    my (%a) = @_;
    return Fake::C->new(site => $a{site} // 'CSC', session => $a{guest} ? {} : {
        username => 'ed', user_id => $a{user_id} // 77, roles => $a{session_roles} // ['user'], SiteName => $a{site} // 'CSC' });
}

my $RC = 'Comserv::Util::RoleCheck';
my $cap_pkg = \&Comserv::Util::RoleCheck::can;

# ---- the map: every role x every capability (TODAY's behaviour)
my %EXPECT = (
    ai_editor                 => { admin => 1, developer => 1, editor => 0, member => 0, user => 0, normal => 0 },
    ai_page_newsletter_helper => { admin => 1, developer => 0, editor => 1, member => 0, user => 0, normal => 0 },
    edit_pages                => { admin => 1, developer => 1, editor => 1, member => 0, user => 0, normal => 0 },
    edit_newsletters          => { admin => 1, developer => 0, editor => 1, member => 0, user => 0, normal => 0 },
    view_admin_pages          => { admin => 1, developer => 1, editor => 0, member => 0, user => 0, normal => 0 },
);
is_deeply([ sort keys %EXPECT ], [ Comserv::Util::RoleCheck::capabilities() ], 'the map has exactly the capabilities this test covers');
{
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP;
    for my $cap (sort keys %EXPECT) {
        for my $role (sort keys %{ $EXPECT{$cap} }) {
            local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { [ $role ] };
            is(Comserv::Util::RoleCheck::can(ctx(), $cap), $EXPECT{$cap}{$role}, "$cap: role '$role' => $EXPECT{$cap}{$role}");
        }
        local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { [] };
        is(Comserv::Util::RoleCheck::can(ctx(), $cap), 0, "$cap: no roles => 0");
        $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { [ 'member', 'editor', 'developer', 'admin' ] };
        is(Comserv::Util::RoleCheck::can(ctx(), $cap), 1, "$cap: admin among several roles => 1");
        $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { [ 'ADMIN' ] };
        is(Comserv::Util::RoleCheck::can(ctx(), $cap), 1, "$cap: 'ADMIN' is lower-cased");
        is(Comserv::Util::RoleCheck::can(ctx(guest => 1), $cap), 0, "$cap: guest => 0 even if the lookup says admin");
    }
    for my $cap (sort keys %EXPECT) {
        my %roles = map { $_ => 1 } Comserv::Util::RoleCheck::roles_for_capability($cap);
        ok($roles{admin}, "$cap: admin is listed");
        is_deeply({ map { $_ => 1 } grep { $EXPECT{$cap}{$_} } keys %{ $EXPECT{$cap} } }, \%roles, "$cap: roles_for_capability matches the table");
    }
    # editor + developer together: each capability follows the union of roles
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { [ 'editor', 'developer' ] };
    is(Comserv::Util::RoleCheck::can(ctx(), 'ai_editor'), 1, 'editor+developer: AI editor');
    is(Comserv::Util::RoleCheck::can(ctx(), 'edit_newsletters'), 1, 'editor+developer: newsletters (editor part)');
}
ok(!Comserv::Util::RoleCheck::roles_for_capability('nope'), 'roles_for_capability of an unknown capability is empty');

# ---- unknown capability: false + a warning
@LOG = ();
{
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { ['admin'] };
    my $c = ctx();
    is(Comserv::Util::RoleCheck::can($c, 'no_such_cap'), 0, 'unknown capability is refused, even for admin');
    is(Comserv::Util::RoleCheck::can($c, undef), 0, 'undef capability is refused');
    is(Comserv::Util::RoleCheck::can($c, 'no_such_cap'), 0, 'refused again');
    my @w = grep { $_->{level} eq 'warn' && $_->{msg} =~ /unknown capability 'no_such_cap'/ } @LOG;
    is(scalar @w, 1, 'one warning per request for the same unknown capability');
}

# ---- roles_for_site: stored + user_site_roles merged, lowercased, de-duplicated
{
    no warnings 'redefine';
    my (@seen_site);
    local *Comserv::Util::AccessCheck::stored_roles = sub { return [ 'Editor', 'member', 'editor' ] };
    local *Comserv::Util::AccessCheck::site_roles   = sub { my ($cl, $schema, $uid, $site) = @_; push @seen_site, [ $uid, $site ]; return $site eq 'BMaster' ? [ 'admin', 'Member' ] : [] };
    my $c = ctx(site => 'CSC');
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site($c, 'CSC'), [ 'editor', 'member' ], 'stored roles are lower-cased and de-duplicated');
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site($c, 'BMaster'), [ 'editor', 'member', 'admin' ], 'site roles for another site are merged in');
    is_deeply([ Comserv::Util::RoleCheck::roles_for_site($c, 'CSC') ], [ 'editor', 'member' ], 'list context returns the list');
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site($c), [ 'editor', 'member' ], 'no site given: the current site is used');
    is_deeply($seen_site[0], [ 77, 'CSC' ], 'site_roles is asked about this user and site');
    is(Comserv::Util::RoleCheck::can($c, 'edit_newsletters'), 1, 'can(): editor from stored roles');
    is(Comserv::Util::RoleCheck::can($c, 'ai_editor'), 0, 'can(): no developer/admin on CSC');
    is(Comserv::Util::RoleCheck::can($c, 'ai_editor', 'BMaster'), 1, 'can(): admin granted on BMaster, asked for BMaster');
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site(ctx(guest => 1), 'CSC'), [], 'guest has no roles');
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site($c, ''), [ 'editor', 'member' ], 'blank site falls back to the current site');

    # cached once per request
    my $calls = 0;
    local *Comserv::Util::AccessCheck::stored_roles = sub { $calls++; return ['editor'] };
    my $c2 = ctx();
    Comserv::Util::RoleCheck::can($c2, 'edit_pages') for 1 .. 4;
    is($calls, 1, 'the database is read once per request and site');

    # failure: stored roles unreachable
    local *Comserv::Util::AccessCheck::stored_roles = sub { return undef };
    my $c3 = ctx();
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site($c3, 'CSC'), [], 'users table unreachable: no roles');
    is(Comserv::Util::RoleCheck::can($c3, 'edit_pages'), 0, 'users table unreachable: no access');
    # failure: exception
    local *Comserv::Util::AccessCheck::stored_roles = sub { die "db down\n" };
    my $c4 = ctx();
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site($c4, 'CSC'), [], 'exception: no roles');
    is(Comserv::Util::RoleCheck::can($c4, 'edit_pages'), 0, 'exception: no access');
    # failure is not cached: next request tries again
    local *Comserv::Util::AccessCheck::stored_roles = sub { return ['editor'] };
    is(Comserv::Util::RoleCheck::can($c4, 'edit_pages'), 1, 'a failed lookup is not cached');
    # non-numeric user id
    my $c5 = ctx(user_id => 'x1');
    local $SIG{__WARN__} = sub { };    # PageAccess::logged_in compares the id to 199 numerically
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site($c5, 'CSC'), [], 'bad user id: no roles');
}
{
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { die "boom\n" };
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site(ctx(), 'CSC'), [], 'a dying role lookup returns no roles');
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { 'not an array' };
    is_deeply(scalar Comserv::Util::RoleCheck::roles_for_site(ctx(), 'CSC'), [], 'a bad lookup result returns no roles');
}

# ---- method-call style and UNIVERSAL::can still work
{
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { ['editor'] };
    is($RC->can(ctx(), 'edit_pages'), 1, 'RoleCheck->can($c, $cap) works');
    ok($RC->can('shadow'), "RoleCheck->can('shadow') still answers like UNIVERSAL::can");
    ok(!$RC->can('no_such_function'), "RoleCheck->can('no_such_function') is false");
}

# ---- shadow(): always returns the old result; logs only on mismatch
{
    @LOG = ();
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { ['editor'] };
    for my $old (1, 0) {
        my $c = ctx();
        my $r = Comserv::Util::RoleCheck::shadow($c, 'edit_newsletters', $old, 'Test::agree');
    }
    my $c = ctx();
    is(Comserv::Util::RoleCheck::shadow($c, 'edit_newsletters', 1, 'Test::agree'), 1, 'agree (allow/allow): returns old');
    is(scalar(shadow_lines()), 1, 'only the one mismatch (old=deny, new=allow) in the loop above was logged, none when equal');
    like((shadow_lines())[0]{msg}, qr/cap=edit_newsletters old=deny new=allow user_id=77 site=CSC where=Test::agree/, 'log line has capability, old/new, user, site and where');
    is((shadow_lines())[0]{level}, 'warn', 'mismatch is logged at warn (so it reaches the system log)');
    unlike((shadow_lines())[0]{msg}, qr/password|token|secret|key/i, 'no secrets in the line');

    @LOG = ();
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { [] };
    my $c2 = ctx();
    is(Comserv::Util::RoleCheck::shadow($c2, 'edit_pages', 1, 'Test::mm'), 1, 'old=allow, new=deny: still returns old (1)');
    is(Comserv::Util::RoleCheck::shadow($c2, 'edit_pages', 1, 'Test::mm'), 1, 'repeat in the same request');
    is(scalar(shadow_lines()), 1, 'the same mismatch is logged once per request');
    my $c3 = ctx();
    Comserv::Util::RoleCheck::shadow($c3, 'edit_pages', 1, 'Test::mm');
    is(scalar(shadow_lines()), 2, 'a new request logs it again');

    @LOG = ();
    is(Comserv::Util::RoleCheck::shadow(ctx(), 'edit_pages', 0, 'Test::x'), 0, 'old=deny/new=deny returns 0');
    is(scalar(shadow_lines()), 0, 'no log line when both deny');

    # returns the OLD value untouched, whatever its type
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { ['admin'] };
    is(Comserv::Util::RoleCheck::shadow(ctx(), 'edit_pages', 'admin', 'Test::str'), 'admin', 'returns the old value as given (string)');
    is(Comserv::Util::RoleCheck::shadow(ctx(), 'edit_pages', 5, 'Test::count'), 5, 'returns the old value as given (count)');
    is(Comserv::Util::RoleCheck::shadow(ctx(), 'edit_pages', undef, 'Test::undef'), undef, 'returns undef when the old check gave undef');
    is(scalar(shadow_lines()), 1, 'old=undef counts as deny: one mismatch');

    # never dies, even when the logger or the context is broken
    {
        no warnings 'redefine';
        local *Comserv::Util::Logging::log_with_details = sub { die "logger broke\n" };
        local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { [] };
        is(eval { Comserv::Util::RoleCheck::shadow(ctx(), 'edit_pages', 1, 'Test::die') }, 1, 'logger failure does not die and returns old');
    }
    is(eval { Comserv::Util::RoleCheck::shadow(undef, 'edit_pages', 1, 'Test::noc') }, 1, 'undef context does not die and returns old');
    is(eval { Comserv::Util::RoleCheck::shadow(bless({}, 'Nothing'), 'edit_pages', 0, 'Test::bad') }, 0, 'broken context does not die and returns old');

    # lookup failure shows up in the line
    @LOG = ();
    local $Comserv::Util::RoleCheck::ROLE_LOOKUP = sub { die "down\n" };
    Comserv::Util::RoleCheck::shadow(ctx(), 'edit_pages', 1, 'Test::fail');
    like((shadow_lines())[0]{msg}, qr/reason=role_lookup_failed/, 'a failed lookup is named in the mismatch line');

    # unknown capability in shadow: warning, returns old
    @LOG = ();
    is(Comserv::Util::RoleCheck::shadow(ctx(), 'bogus', 1, 'Test::unk'), 1, 'unknown capability: returns old');
    ok((grep { $_->{level} eq 'warn' && $_->{msg} =~ /unknown capability 'bogus'/ } @LOG), 'unknown capability: warning logged');
}

# ---- EditorAccess delegates and keeps its interface
{
    my $EA = 'Comserv::Util::AI::EditorAccess';
    local $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP = sub { [ 'Editor' ] };
    my $c = ctx();
    is_deeply($EA->roles_for_site($c), [ 'editor' ], 'EditorAccess->roles_for_site delegates (lower-cased)');
    ok($EA->can_use($c, 'agent') && $EA->can_use($c, 'page') && $EA->can_use($c, 'newsletter'), 'editor can use every kind');
    ok(!$EA->can_use($c, 'nonsense'), 'unknown kind refused');
    $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP = sub { ['developer'] };
    ok(!$EA->can_use($c, 'agent'), 'developer alone is refused');
    $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP = sub { ['admin'] };
    ok($EA->can_use($c, 'page'), 'admin allowed');
    $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP = undef;
    ok(!$EA->can_use(ctx(guest => 1), 'agent'), 'guest refused');
    is_deeply([ $EA->kinds ], [ qw(agent newsletter page) ], 'kinds unchanged');
}
ok($cap_pkg, 'can is defined as a function');

done_testing;
