#!/usr/bin/env perl
# /ai2/handoffs and /ai2/handoffs/open: editor/developer/admin only; path escapes refused.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Spec;
use JSON::MaybeXS qw(decode_json);

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

eval { require Comserv::Controller::AI2; 1 }
    or plan skip_all => "Comserv::Controller::AI2 failed to load: $@";

my $dir = tempdir(CLEANUP => 1);
$ENV{COMSERV_HANDOFFS_DIR} = $dir;
my $good = '2026-11-27-todo-2840-ok.md';
{
    open my $fh, '>', File::Spec->catfile($dir, $good) or die $!;
    print $fh "# Ok\n\n## Worktree and branch\n- Branch: aisystem\n";
    close $fh;
}

{
    package FakeReq;
    sub new { my ($c, %a) = @_; bless { method => $a{method} || 'GET', params => $a{params} || {}, headers => {} }, $c }
    sub method { $_[0]{method} }
    sub param { $_[0]{params}{$_[1]} }
    sub header { }
    package FakeRes;
    sub new { bless { status => 200, headers => {}, body => '' }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { $_[0]{headers}{$_[1]} = $_[2] if @_ > 2; $_[0]{headers}{$_[1]} }
    package FakeC;
    sub new {
        my ($c, %a) = @_;
        bless {
            session => $a{session} || {},
            req => FakeReq->new(%{ $a{req} || {} }),
            res => FakeRes->new,
        }, $c;
    }
    sub req { $_[0]{req} } sub res { $_[0]{res} } sub session { $_[0]{session} }
}

my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI2';

sub call {
    my ($method, %a) = @_;
    my $c = FakeC->new(session => $a{session} || {}, req => $a{req} || {});
    eval { $ctrl->$method($c); 1 } or do { die $@ if $@ };
    my $body = $c->res->body;
    my $j = defined $body && length $body ? eval { decode_json($body) } || {} : {};
    return ($c->res->status, $j);
}

my $user = { username => 'bob', roles => ['user'] };
my $admin = { username => 'shanta', roles => ['admin'] };
my $dev = { username => 'dev', roles => 'developer' };

my ($st, $j) = call('handoffs', session => $user);
is($st, 403, 'list: plain user is refused');
ok(!$j->{success}, 'list: success false for user');

($st, $j) = call('handoffs', session => {});
is($st, 403, 'list: no session is refused');

($st, $j) = call('handoffs', session => $admin);
is($st, 200, 'list: admin allowed') or diag explain $j;
ok($j->{success}, 'list: success for admin');
is(scalar @{ $j->{handoffs} || [] }, 1, 'list: one handoff');
is($j->{handoffs}[0]{name}, $good, 'list: name matches');

($st, $j) = call('handoffs', session => $dev);
is($st, 200, 'list: developer allowed');

($st, $j) = call('handoffs_open', session => $user, req => { params => { name => $good } });
is($st, 403, 'open: plain user is refused');

($st, $j) = call('handoffs_open', session => $admin, req => { params => { name => $good } });
is($st, 200, 'open: admin can read') or diag explain $j;
ok($j->{readonly}, 'open: readonly flag');
like($j->{content}, qr/Worktree and branch/, 'open: content returned');

($st, $j) = call('handoffs_open', session => $admin, req => { params => { name => '../etc/passwd' } });
is($st, 400, 'open: .. path is invalid (400)') or diag explain $j;
ok(!$j->{success}, 'open: escape not successful');

($st, $j) = call('handoffs_open', session => $admin, req => { params => { name => '2026-11-27-todo-1-missing.md' } });
is($st, 404, 'open: missing file is 404');

($st, $j) = call('handoffs', session => $admin, req => { method => 'POST' });
is($st, 405, 'list: POST is refused');

done_testing;
