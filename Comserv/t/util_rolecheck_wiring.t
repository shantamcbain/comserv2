#!/usr/bin/env perl
# AF-12 phase 1 (todo #2982): the shadow() calls next to the existing checks. The
# old result must come back unchanged; a ROLECHECK-SHADOW line is logged only when
# Util::RoleCheck would have decided differently.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib";

use Comserv::Util::Logging;
my @LOG;
{ no warnings 'redefine';
  *Comserv::Util::Logging::log_with_details = sub { my ($s, $c, $level, $f, $l, $sub, $msg) = @_; push @LOG, $msg; 1 }; }
sub lines { return grep { /ROLECHECK-SHADOW/ } @LOG }

eval { require Comserv::Controller::Pages; require Comserv::Controller::Newsletter; require Comserv::Controller::AI2;
       require Comserv::Util::AI::PageAccess; require FakeEditorEnv; 1 } or plan skip_all => "failed to load: $@";

my $log = Comserv::Util::Logging->instance;
my $pages = bless { logging => $log }, 'Comserv::Controller::Pages';
my $news  = bless { logging => $log }, 'Comserv::Controller::Newsletter';
my $ai2   = bless { logging => $log }, 'Comserv::Controller::AI2';
FakeEditorEnv::install_lookup();

sub who { my ($db_roles, $session_roles, %o) = @_;
    my $c = FakeEditorEnv::ctx(site => 'CSC', session_roles => $session_roles, roles => { CSC => $db_roles });
    $c->{res} = undef;
    $c->session->{is_admin} = 1 if $o{is_admin};
    return $c;
}

# ---- Pages::_check_admin_access
for my $case ([ ['editor'], ['editor'], 1, 0 ], [ ['member'], ['member'], 0, 0 ], [ ['developer'], ['developer'], 1, 0 ],
               [ ['admin'], ['admin'], 1, 0 ],
               [ ['member'], ['editor'], 1, 1 ],      # session says editor, database does not
               [ ['editor'], ['member'], 0, 1 ]) {    # database says editor, session does not
    my ($db, $sess, $old, $mismatch) = @$case;
    @LOG = ();
    my $c = who($db, $sess);
    is($pages->_check_admin_access($c) ? 1 : 0, $old, "Pages check unchanged: db=@$db session=@$sess => $old");
    is(scalar(lines()), $mismatch, '... ' . ($mismatch ? 'mismatch logged' : 'no log line'));
    like((lines())[0], qr/cap=edit_pages .* where=Pages::_check_admin_access/, '... names the capability and the place') if $mismatch;
}
{   @LOG = ();   # the is_admin flag counts today; the database says member
    my $c = who(['member'], ['member'], is_admin => 1);
    is($pages->_check_admin_access($c), 1, 'Pages: is_admin flag still allows');
    is(scalar(lines()), 1, '... and is logged as a mismatch against the database roles');
}

# ---- Newsletter::_has_newsletter_admin_role (scalar count and list kept)
{
    @LOG = ();
    my $c = who(['editor'], [ 'editor', 'admin' ]);
    my $n = $news->_has_newsletter_admin_role($c);
    is($n, 2, 'Newsletter check: scalar context still returns the count');
    my @l = $news->_has_newsletter_admin_role($c);
    is_deeply(\@l, [ 'editor', 'admin' ], 'Newsletter check: list context still returns the matching roles');
    is(scalar(lines()), 0, 'db editor and session editor/admin agree: no log line');
    $c = who(['editor'], ['developer']);
    is($news->_has_newsletter_admin_role($c) ? 1 : 0, 0, 'Newsletter check: developer in the session is refused as before');
    is(scalar(lines()), 1, '... logged: the database says editor');
    like((lines())[0], qr/cap=edit_newsletters old=deny new=allow .* where=Newsletter::_has_newsletter_admin_role/, 'line is right');
    @LOG = ();
    $c = who(['developer'], ['developer']);
    ok(!$news->_has_newsletter_admin_role($c), 'developer: refused, agrees with RoleCheck');
    is(scalar(lines()), 0, '... no log line');
    $c->session->{roles} = 'editor, member';
    ok($news->_has_newsletter_admin_role($c), 'string session roles still parsed');
}

# ---- PageAccess->tier
{
    my $PA = 'Comserv::Util::AI::PageAccess';
    @LOG = ();
    is($PA->tier(who(['developer'], ['developer'])), 'admin', 'tier: developer => admin');
    is($PA->tier(who(['member'],    ['member'])),    'member', 'tier: member => member');
    is($PA->tier(who(['editor'],    ['editor'])),    'member', 'tier: editor => member (unchanged)');
    is($PA->tier(FakeEditorEnv::ctx(guest => 1)),    'guest',  'tier: guest => guest');
    is(scalar(lines()), 0, 'no mismatch lines when roles agree');
    is($PA->tier(who(['member'], ['admin'])), 'admin', 'tier: session admin still wins');
    is(scalar(lines()), 1, '... and is logged against the database roles');
    like((lines())[0], qr/cap=view_admin_pages old=allow new=deny .* where=PageAccess::tier/, 'line is right');
}

# ---- AI2::_ai2_require_editor_role (session based today)
{
    package ReqC2;
    sub new { my ($c, $roles, $user, $db) = @_; bless { session => { username => $user, user_id => 77, roles => $roles, SiteName => 'CSC' }, stash => { SiteName => 'CSC' }, db => $db, res => ReqC2::Res->new }, $c }
    sub session { $_[0]{session} } sub stash { $_[0]{stash} } sub res { $_[0]{res} }
    package ReqC2::Res;
    sub new { bless { status => 200 }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} } sub content_type {} sub body {}
}
{
    no warnings 'once';
    local $Comserv::Util::AI::EditorAccess::ROLE_LOOKUP = sub { $_[0]{db_roles} || [] };
    for my $case ([ ['developer'], ['developer'], 1, 0 ], [ ['admin'], ['admin'], 1, 0 ], [ ['editor'], ['editor'], 0, 0 ],
                  [ ['user'], ['admin'], 1, 1 ], [ ['developer'], ['user'], 0, 1 ]) {
        my ($db, $sess, $old, $mm) = @$case;
        @LOG = ();
        my $c = ReqC2->new($sess, 'someone'); $c->{db_roles} = $db;
        is($ai2->_ai2_require_editor_role($c) ? 1 : 0, $old, "AI Editor unchanged: db=@$db session=@$sess => $old");
        is($c->res->status, $old ? 200 : 403, '... status ' . ($old ? '200' : '403'));
        is(scalar(lines()), $mm, '... ' . ($mm ? 'mismatch logged' : 'no log line'));
    }
    @LOG = ();
    my $anon = ReqC2->new(['admin'], undef);
    ok(!$ai2->_ai2_require_editor_role($anon), 'no username: refused as before');
}

done_testing;
