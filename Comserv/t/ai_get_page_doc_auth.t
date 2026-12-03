#!/usr/bin/env perl
# GET /ai/get_page_doc (todo #2896): login required; path confined to Documentation roots.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(abs_path);
use JSON qw(decode_json);

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

eval { require Comserv::Controller::AI; 1 }
    or plan skip_all => "Comserv::Controller::AI failed to load: $@";

my $root = tempdir(CLEANUP => 1);
my $doc_dir = File::Spec->catdir($root, 'Documentation');
make_path($doc_dir);
make_path(File::Spec->catdir($root, 'admin', 'documentation'));
my $good = File::Spec->catfile($doc_dir, 'AIAuthTestPage.tt');
{
    open my $fh, '>:encoding(UTF-8)', $good or die $!;
    print $fh "[% META title='Auth Test' %]\n<p>Safe documentation for the auth test.</p>\n";
    close $fh;
}
# A file outside the documentation roots, plus a symlink escape inside them.
my $secret_dir = tempdir(CLEANUP => 1);
my $secret = File::Spec->catfile($secret_dir, 'passwd-secret');
{
    open my $fh, '>', $secret or die $!;
    print $fh "super-secret-contents\n";
    close $fh;
}
my $escape_link = File::Spec->catfile($doc_dir, 'EscapeLink.tt');
symlink $secret, $escape_link or die "symlink: $!";

{
    package FakeReq;
    sub new {
        my ($c, %a) = @_;
        bless { method => $a{method} || 'GET', params => $a{params} || {} }, $c;
    }
    sub method { $_[0]{method} }
    sub param  { $_[0]{params}{$_[1]} }
    sub params { $_[0]{params} }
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
            req     => FakeReq->new(%{ $a{req} || {} }),
            res     => FakeRes->new,
            root    => $root,
        }, $c;
    }
    sub req      { $_[0]{req} }
    sub request  { $_[0]{req} }
    sub res      { $_[0]{res} }
    sub response { $_[0]{res} }
    sub session  { $_[0]{session} }
    sub path_to  { $root }
    sub model    { undef }
    sub stash    { {} }
}

my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI';

sub call {
    my (%a) = @_;
    my $c = FakeC->new(session => $a{session} || {}, req => { params => $a{params} || {} });
    eval { $ctrl->get_page_doc($c); 1 } or die $@;
    my $body = $c->res->body;
    my $j = defined $body && length $body ? eval { decode_json($body) } || {} : {};
    return ($c->res->status, $j);
}

my $member = { username => 'bob', user_id => 50, roles => ['user'] };

my ($st, $j) = call(session => {}, params => { page => 'AIAuthTestPage' });
is($st, 401, 'anonymous request is denied') or diag explain $j;
ok(!$j->{success}, 'anonymous: success false');
unlike($j->{content} || '', qr/Safe documentation/, 'anonymous: no doc body');

($st, $j) = call(session => { username => 'Guest-abcd', user_id => 199, roles => [] },
    params => { page => 'AIAuthTestPage' });
is($st, 401, 'guest session is denied') or diag explain $j;

($st, $j) = call(session => $member, params => { page => 'Documentation/../../../etc/passwd' });
is($st, 400, '../ traversal in page is rejected') or diag explain $j;
ok(!$j->{success}, '../: success false');
unlike(($j->{content} // '') . ($j->{file} // ''), qr{etc/passwd}, '../: no escaped path');

($st, $j) = call(session => $member, params => { page => '/etc/passwd' });
is($st, 400, 'absolute filesystem path is rejected') or diag explain $j;
ok(!$j->{success}, 'absolute: success false');

($st, $j) = call(session => $member, params => { page => '/tmp/foo' });
is($st, 400, 'absolute /tmp path is rejected');

($st, $j) = call(session => $member, params => { page => 'AIAuthTestPage' });
is($st, 200, 'valid doc: logged-in member allowed') or diag explain $j;
ok($j->{success}, 'valid doc: success');
like($j->{content} || '', qr/Safe documentation for the auth test/, 'valid doc: content returned');
unlike($j->{content} || '', qr/META title/, 'valid doc: TT directives stripped');

($st, $j) = call(session => $member, params => { page => 'Documentation/EscapeLink' });
# Symlink resolves outside the Documentation root and must not be served.
ok(!$j->{success} || ($j->{content} || '') !~ /super-secret-contents/,
    'symlink escape is not served') or diag explain $j;
unlike($j->{content} || '', qr/super-secret-contents/, 'symlink escape: secret not in body');

ok(Comserv::Controller::AI::_page_doc_rel_ok('Documentation/My Page.tt'),
    'doc path with a space is allowed');
ok(!Comserv::Controller::AI::_page_doc_rel_ok("Documentation/AI.tt\n"),
    'trailing newline does not pass the doc whitelist');

done_testing;
