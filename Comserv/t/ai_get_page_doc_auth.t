#!/usr/bin/env perl
# GET /ai/get_page_doc (todo #2896, AF-10): path confined to Documentation roots;
# guests may read only docs whose Documentation metadata lists a role they hold;
# a doc the requester may not read looks exactly like a doc that does not exist.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(abs_path);
use JSON qw(decode_json encode_json);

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
my $guest_doc = File::Spec->catfile($doc_dir, 'GuestVisibleDoc.tt');
{
    open my $fh, '>:encoding(UTF-8)', $guest_doc or die $!;
    print $fh "<p>Guest visible documentation.</p>\n";
    close $fh;
}
my $admin_doc = File::Spec->catfile($doc_dir, 'AdminOnlyDoc.tt');
{
    open my $fh, '>:encoding(UTF-8)', $admin_doc or die $!;
    print $fh "<p>Admin only documentation about the git page.</p>\n";
    close $fh;
}
make_path(File::Spec->catdir($doc_dir, 'config'));
{
    open my $fh, '>:encoding(UTF-8)', File::Spec->catfile($doc_dir, 'config', 'DocumentationConfig.json') or die $!;
    print $fh encode_json({ pages => {
        AIAuthTestPage   => { path => 'Documentation/AIAuthTestPage.tt',   roles => ['normal', 'admin'],          site => 'all' },
        GuestVisibleDoc  => { path => 'Documentation/GuestVisibleDoc.tt',  roles => ['guest', 'normal', 'admin'], site => 'all' },
        AdminOnlyDoc     => { path => 'Documentation/AdminOnlyDoc.tt',     roles => ['admin'],                    site => 'all' },
    } });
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

# --- guests (AF-10): only guest-visible docs; the rest looks like "not there" ---
my ($st, $j) = call(session => {}, params => { page => 'GuestVisibleDoc' });
is($st, 200, 'anonymous: guest-visible doc answers 200') or diag explain $j;
like($j->{content} || '', qr/Guest visible documentation/, 'anonymous: guest-visible doc text returned');

($st, $j) = call(session => { username => 'Guest-abcd', user_id => 199, roles => [] },
    params => { page => 'GuestVisibleDoc' });
like($j->{content} || '', qr/Guest visible documentation/, 'guest session: guest-visible doc text returned');

($st, $j) = call(session => {}, params => { page => 'AIAuthTestPage' });
unlike($j->{content} || '', qr/Safe documentation/, 'anonymous: member-only doc is not served');
is($j->{file}, '', 'anonymous: member-only doc reports no file');

my ($st_r, $j_r) = call(session => {}, params => { page => 'AdminOnlyDoc' });
my ($st_n, $j_n) = call(session => {}, params => { page => 'NoSuchDocAnywhere' });
is($st_r, $st_n, 'anonymous: restricted and missing docs have the same status');
(my $r_body = encode_json($j_r)) =~ s/AdminOnlyDoc/NAME/g;
(my $n_body = encode_json($j_n)) =~ s/NoSuchDocAnywhere/NAME/g;
is_deeply(decode_json($r_body), decode_json($n_body), 'anonymous: restricted and missing docs have the same body');
unlike(encode_json($j_r), qr/git page/, 'anonymous: admin doc text not leaked');

($st, $j) = call(session => {}, params => { page => 'Documentation/../../../etc/passwd' });
is($st, 400, 'anonymous: ../ traversal is rejected') or diag explain $j;
unlike(($j->{content} // '') . ($j->{file} // ''), qr{etc/passwd}, 'anonymous: no escaped path');

($st, $j) = call(session => $member, params => { page => 'Documentation/../../../etc/passwd' });
is($st, 400, '../ traversal in page is rejected') or diag explain $j;
ok(!$j->{success}, '../: success false');
unlike(($j->{content} // '') . ($j->{file} // ''), qr{etc/passwd}, '../: no escaped path');

($st, $j) = call(session => {}, params => { page => '/etc/passwd' });
is($st, 400, 'anonymous: absolute filesystem path is rejected');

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

($st, $j) = call(session => {}, params => { page => 'Documentation/EscapeLink' });
unlike(encode_json($j), qr/super-secret-contents/, 'anonymous: symlink escape: secret not in body');

($st, $j) = call(session => $member, params => { page => 'Documentation/EscapeLink' });
# Symlink resolves outside the Documentation root and must not be served.
ok(!$j->{success} || ($j->{content} || '') !~ /super-secret-contents/,
    'symlink escape is not served') or diag explain $j;
unlike($j->{content} || '', qr/super-secret-contents/, 'symlink escape: secret not in body');

($st, $j) = call(session => $member, params => { page => 'AdminOnlyDoc' });
unlike(encode_json($j), qr/git page/, 'member: admin-only doc is not served');
is($j->{file}, '', 'member: admin-only doc looks missing');
($st, $j) = call(session => { username => 'shanta', user_id => 1, roles => ['admin'] }, params => { page => 'AdminOnlyDoc' });
like($j->{content} || '', qr/Admin only documentation/, 'admin: admin-only doc is served');

ok(Comserv::Controller::AI::_page_doc_rel_ok('Documentation/My Page.tt'),
    'doc path with a space is allowed');
ok(!Comserv::Controller::AI::_page_doc_rel_ok("Documentation/AI.tt\n"),
    'trailing newline does not pass the doc whitelist');

done_testing;
