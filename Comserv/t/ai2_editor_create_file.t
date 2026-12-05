#!/usr/bin/env perl
# todo #2924 (E2): POST /ai2/create_file makes a NEW file under the editor root.
# Developer/admin only; relative, realpath-confined; no '..', absolute paths,
# symlink escapes, .git/ or secrets-like names; never overwrites; logged.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use JSON::MaybeXS qw(decode_json encode_json);

use Comserv::Util::Logging;
my @LOG;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { shift; push @LOG, [@_]; 1 };
}
use Comserv::Util::EditorFile;

eval { require Comserv::Controller::AI2; 1 }
    or plan skip_all => "Comserv::Controller::AI2 failed to load: $@";

my $parent  = tempdir(CLEANUP => 1);
my $root    = File::Spec->catdir($parent, 'Comserv');
my $outside = File::Spec->catdir($parent, 'outside');
make_path(File::Spec->catdir($root, 'lib'), File::Spec->catdir($root, 'root'), $outside);
{ open my $fh, '>', "$root/lib/Existing.pm" or die; print $fh "package Existing;\n1;\n"; close $fh; }
symlink($outside, "$root/linkdir") or diag "symlink: $!";
symlink("$outside/target.txt", "$root/dangling.txt");

{
    package FakeAction; sub new { bless { name => $_[1] }, $_[0] } sub name { $_[0]{name} }
    package FakeReq;
    sub new { my ($c, %a) = @_; bless { %a }, $c }
    sub method { 'POST' } sub param { } sub header { } sub uri { 'http://t/ai2/create_file' }
    sub body { my $s = $_[0]{body}; return undef unless defined $s; open my $fh, '<', \$s; return $fh }
    package FakeRes;
    sub new { bless { status => 200, body => '' }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 } sub header { }
    package FakeC;
    sub new { my ($c, %a) = @_; bless { session => $a{session} || {}, req => FakeReq->new(body => $a{body}),
        res => FakeRes->new, action => FakeAction->new('create_file') }, $c }
    sub req { $_[0]{req} } sub res { $_[0]{res} } sub response { $_[0]{res} }
    sub session { $_[0]{session} } sub action { $_[0]{action} }
    sub path_to { my ($s, @p) = @_; return $root unless @p && length $p[0]; return File::Spec->catdir($root, @p) }
}

my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI2';
sub create {
    my ($session, $payload) = @_;
    my $c = FakeC->new(session => $session, body => (ref $payload ? encode_json($payload) : $payload));
    $ctrl->create_file($c);
    my $b = $c->res->body;
    my $j = (defined $b && length $b) ? (eval { decode_json($b) } || {}) : {};
    return ($c->res->status, $j);
}

my $dev   = { username => 'dev',   roles => 'developer' };
my $admin = { username => 'shan',  roles => ['admin'] };

# --- auth: only developer/admin ---
for my $who ([ {}, 'anonymous' ], [ { username => 'bob', roles => ['user'] }, 'plain user' ],
             [ { username => 'ed', roles => ['editor'] }, 'content-editor' ],
             [ { username => 'hd', roles => ['helpdesk'] }, 'helpdesk' ]) {
    my ($st, $j) = create($who->[0], { path => 'lib/Auth.pm', content => "1;\n" });
    is($st, 403, "$who->[1]: 403");
    ok(!-e "$root/lib/Auth.pm", "$who->[1]: nothing was created");
}
{
    my $c = FakeC->new(session => {});
    $c->{action} = FakeAction->new('create_file');
    ok(!$ctrl->auto($c), 'auto(): create_file is on the editor-action list (anonymous refused)');
    is($c->res->status, 403, 'auto(): anonymous gets 403');
}
{
    my $c = FakeC->new(session => $dev);
    ok($ctrl->auto($c), 'auto(): developer reaches create_file');
}

# --- success, nested dirs, admin and developer ---
{
    my ($st, $j) = create($dev, { path => 'root/nextcloud/admin/new_page.tt', content => "<p>hi</p>\n" });
    is($st, 200, 'developer creates a new file in new nested dirs');
    ok($j->{success} && $j->{created}, 'success + created flags');
    is($j->{path}, 'root/nextcloud/admin/new_page.tt', 'relative path returned');
    ok(-f "$root/root/nextcloud/admin/new_page.tt", 'file exists on disk');
    open my $fh, '<', "$root/root/nextcloud/admin/new_page.tt"; local $/; is(<$fh>, "<p>hi</p>\n", 'content written exactly');
    my ($st2) = create($admin, { path => 'lib/FromAdmin.pm', content => "package FromAdmin;\n1;\n" });
    is($st2, 200, 'admin creates a .pm that passes perl -c');
}
{   # repo-subdir prefix is accepted the same way save_file accepts it
    my ($st, $j) = create($dev, { path => 'Comserv/root/prefixed.tt', content => "x\n" });
    is($st, 200, 'leading Comserv/ prefix is normalised');
    ok(-f "$root/root/prefixed.tt", 'created under the app root, not Comserv/Comserv');
}

# --- never overwrites ---
{
    my ($st, $j) = create($dev, { path => 'lib/Existing.pm', content => "package Evil;\n1;\n" });
    is($st, 409, 'existing file: 409');
    like($j->{error}, qr/already exists/i, 'existing file: clear error');
    open my $fh, '<', "$root/lib/Existing.pm"; local $/; is(<$fh>, "package Existing;\n1;\n", 'existing file untouched');
    my ($st2) = create($dev, { path => 'lib', content => "x" });
    is($st2, 409, 'existing directory: 409');
    my ($st3) = create($dev, { path => 'dangling.txt', content => "x" });
    is($st3, 409, 'dangling symlink leaf: refused (409), nothing written outside');
    ok(!-e "$outside/target.txt", 'dangling symlink target not created');
}

# --- confinement ---
my @evil = (
    '../outside/pwn.txt', 'lib/../../outside/pwn.txt', '/etc/cron.d/pwn', "$outside/abs.txt",
    'lib/../../../pwn.txt', 'linkdir/pwn.txt', 'linkdir/sub/pwn.txt', '..', 'lib\\..\\..\\pwn.txt',
    ".git/hooks/pre-commit", 'lib/.git/config', '.ssh/authorized_keys',
    '.env', 'lib/.env.production', 'config/server.key', 'root/cert.pem', 'lib/credentials.json',
    'lib/Secrets.pm', 'id_rsa', "lib/nul\0byte.pm", 'lib/new line.tt' . "\n",
    'secrets/anything.txt', 'lib/db_password.txt', 'lib/api_key.conf',
);
for my $p (@evil) {
    my ($st, $j) = create($dev, { path => $p, content => "x\n" });
    ok($st == 403 || $st == 400, "refused: " . join('', map { /[[:print:]]/ ? $_ : sprintf('\\x%02x', ord) } split //, $p) . " ($st)");
}
ok(!-e "$outside/pwn.txt" && !-e "$outside/sub", 'nothing written outside the root');
ok(!-e "$root/.git" && !-e "$root/.ssh" && !-e "$root/.env", 'no .git/.ssh/.env created');
{
    opendir(my $d, $outside); my @f = grep { !/^\./ } readdir($d);
    is(scalar(@f), 0, 'outside dir is empty');
}
# legit names that merely look similar are still allowed
for my $ok (qw(root/user/password_reset.tt lib/Util/TokenHelper.pm root/.gitignore_notes.txt lib/Monkey.pm)) {
    my ($st, $j) = create($dev, { path => $ok, content => ($ok =~ /\.pm$/ ? "1;\n" : "x\n") });
    is($st, 200, "allowed: $ok") or diag encode_json($j);
}

# --- validation ---
{
    my ($st, $j) = create($dev, { path => 'lib/NoContent.pm' });
    is($st, 400, 'missing content: 400'); like($j->{error}, qr/No content/i, 'No content provided');
    ok(!-e "$root/lib/NoContent.pm", 'nothing created without content');
    ($st) = create($dev, { content => 'x' });
    is($st, 400, 'missing path: 400');
    ($st) = create($dev, 'not json');
    is($st, 400, 'bad JSON: 400');
    ($st, $j) = create($dev, { path => 'lib/Broken.pm', content => "package Broken;\nsub {{{ \n" });
    is($st, 422, 'Perl syntax error: 422');
    ok(!-e "$root/lib/Broken.pm", 'a broken .pm is not created');
    ($st) = create($dev, { path => 'lib/Big.txt', content => 'x' x (2 * 1024 * 1024 + 1) });
    is($st, 413, 'oversize content: 413');
}

# --- unicode round trip ---
{
    my ($st) = create($dev, { path => 'root/uni.tt', content => "caf\x{e9} \x{2713}\n" });
    is($st, 200, 'unicode content created');
    open my $fh, '<:raw', "$root/root/uni.tt"; local $/; is(<$fh>, "caf\xc3\xa9 \xe2\x9c\x93\n", 'written as UTF-8');
}

# --- logged ---
{
    my @l = grep { ($_->[4] // '') eq 'ai2_create_file' } @LOG;
    ok(scalar(@l) >= 5, 'create attempts are logged');
    ok((grep { ($_->[5] // '') =~ /result=created/ } @l), 'success is logged');
    ok((grep { ($_->[5] // '') =~ /result=refused/ } @l), 'refusal is logged');
    ok(!(grep { ($_->[5] // '') =~ /<p>hi<\/p>/ } @l), 'file content is not logged');
}

done_testing;
