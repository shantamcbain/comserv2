#!/usr/bin/env perl
# Tests for script/git/auth_guard_check.pl (missing auth/role guard detector).
# Uses tiny fixture controllers written to a temp dir; no Catalyst, no DB.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use JSON::PP qw(decode_json);

my $SCRIPT = abs_path(dirname(__FILE__) . '/../script/git/auth_guard_check.pl');
ok(-f $SCRIPT, 'auth_guard_check.pl exists') or BAIL_OUT('script missing');

my $tmp  = tempdir(CLEANUP => 1);
my $ctl  = "$tmp/lib/Comserv/Controller";
make_path("$ctl/Admin");

sub put {
    my ($rel, $body) = @_;
    my $path = "$ctl/$rel";
    make_path(dirname($path));
    open my $fh, '>', $path or die "$path: $!";
    print $fh $body;
    close $fh;
}

sub run_check {
    my (@args) = @_;
    my $cmd = join ' ', map { quotemeta } $^X, $SCRIPT, @args;
    my $out = `$cmd 2>&1`;
    return ($out, $? >> 8);
}
sub findings {
    my (@args) = @_;
    my ($out, $rc) = run_check(@args, '--json');
    my $j = eval { decode_json($out) };
    fail("json parse: $@\n$out") unless $j;
    return ($j, $rc);
}
my $NOALLOW = "$tmp/none.txt";    # missing file = empty allowlist

# ---------------------------------------------------------------- 1. guarded sibling vs file reader
put('Sibling.pm', <<'EOF');
package Comserv::Controller::Sibling;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }

sub _require_admin {
    my ($self, $c) = @_;
    return 1 if $c->session->{roles};
    $c->res->status(403);
    return 0;
}

sub git_status :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_require_admin($c);
    $c->res->body('ok');
}
sub file_tree :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_require_admin($c);
    $c->res->body('tree');
}
sub git_worktrees :Local :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_require_admin($c);
    $c->res->body('wt');
}
# one-liner, unguarded, like AI2 right_dock_*
sub widget :Local :Args(0) { my ($self,$c)=@_; $c->stash(template=>'x.tt'); }

# unguarded file reader with a path param: must be CRITICAL.
sub load_file :Local :Args(0) {
    my ($self, $c) = @_;
    my $rel = $c->req->param('path') || '';
    my $full = $c->path_to('')->file($rel)->absolute;
    # a 403 for path traversal is NOT an auth guard
    unless ($full =~ /^\Q$c->path_to('')\E/) {
        $c->res->status(403);
        return;
    }
    open my $fh, '<', $full or return;
    local $/;
    $c->res->body(<$fh>);
}
1;
EOF

my ($j, $rc) = findings('--all', '--root', $tmp, '--allow', $NOALLOW);
my %by = map { $_->{action} => $_ } grep { $_->{controller} =~ /Sibling$/ } @{ $j->{findings} };
ok($by{load_file}, 'unguarded file reader is flagged');
is($by{load_file}{severity}, 'CRITICAL', 'file reader with path param is CRITICAL');
is($by{load_file}{expected_guard}, '_require_admin', 'expected guard is the sibling guard');
is($by{load_file}{basis}, 'dominant', 'basis is dominant');
ok(!$by{git_status} && !$by{file_tree} && !$by{git_worktrees}, 'guarded siblings are not flagged');
ok($by{widget}, 'one-line sub is parsed and flagged (not swallowed by the previous sub)');
is($by{widget}{severity}, 'LOW', 'harmless stash-only action is LOW');

# fail-on
(undef, $rc) = run_check('--all', '--root', $tmp, '--allow', $NOALLOW, '--fail-on=critical');
is($rc, 1, '--fail-on=critical exits 1 when a CRITICAL exists');
(undef, $rc) = run_check('--all', '--root', $tmp, '--allow', $NOALLOW);
is($rc, 0, 'default mode is warn-only (exit 0)');
my ($txt) = run_check('--all', '--root', $tmp, '--allow', $NOALLOW);
like($txt, qr/\[CRITICAL\]\s+Comserv::Controller::Sibling::load_file/, 'text output names the finding');

# ---------------------------------------------------------------- 2. auto-guarded controller
put('AutoGuarded.pm', <<'EOF');
package Comserv::Controller::AutoGuarded;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }

sub auto :Private {
    my ($self, $c) = @_;
    unless ($c->user_exists && $c->check_user_roles('admin')) {
        $c->res->redirect($c->uri_for('/user/login'));
        return 0;
    }
    return 1;
}
sub read_it :Local :Args(0) {
    my ($self, $c) = @_;
    open my $fh, '<', $c->req->param('path') or return;
    $c->res->body(scalar <$fh>);
}
sub save_it :Local :Args(0) {
    my ($self, $c) = @_;
    $c->model('DB')->resultset('X')->create({ a => 1 });
}
1;
EOF
($j) = findings('--all', '--root', $tmp, '--allow', $NOALLOW);
is(scalar(grep { $_->{controller} =~ /AutoGuarded$/ } @{ $j->{findings} }), 0, 'controller with a guarding auto has no findings');

# ---------------------------------------------------------------- 3. parent namespace auto covers child controller
put('Admin.pm', <<'EOF');
package Comserv::Controller::Admin;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }
sub auto :Private {
    my ($self, $c) = @_;
    return $self->_require_admin($c);
}
sub _require_admin { 1 }
sub index :Path :Args(0) { my ($self,$c)=@_; }
1;
EOF
put('Admin/Tool.pm', <<'EOF');
package Comserv::Controller::Admin::Tool;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }
sub run :Local :Args(0) {
    my ($self, $c) = @_;
    system('ls');
}
1;
EOF
($j) = findings('--all', '--root', $tmp, '--allow', $NOALLOW);
is(scalar(grep { $_->{controller} =~ /Admin(::Tool)?$/ } @{ $j->{findings} }), 0, "parent controller's auto guards child namespace");

# ---------------------------------------------------------------- 4. no guard anywhere: only CRITICAL shown
put('Plain.pm', <<'EOF');
package Comserv::Controller::Plain;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }
sub hello :Local :Args(0) { my ($self,$c)=@_; $c->res->body('hi'); }
sub about :Local :Args(0) { my ($self,$c)=@_; $c->stash(template=>'about.tt'); }
sub runner :Local :Args(0) {
    my ($self, $c) = @_;
    my $out = `uptime`;
    $c->res->body($out);
}
1;
EOF
($j) = findings('--all', '--root', $tmp, '--allow', $NOALLOW);
my @plain = grep { $_->{controller} =~ /Plain$/ } @{ $j->{findings} };
is(scalar(@plain), 1, 'file with no guard at all: only the CRITICAL action is reported');
is($plain[0]{action}, 'runner', 'backtick shell action flagged');
is($plain[0]{basis}, 'none', 'basis none');

# ---------------------------------------------------------------- 5. allowlist
put('Pub.pm', <<'EOF');
package Comserv::Controller::Pub;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }
sub _require_login { my ($s,$c)=@_; return $c->user_exists }
sub a1 :Local :Args(0) { my ($self,$c)=@_; return unless $self->_require_login($c); $c->res->body('a'); }
sub a2 :Local :Args(0) { my ($self,$c)=@_; return unless $self->_require_login($c); $c->res->body('b'); }
sub login :Local :Args(0) {
    my ($self, $c) = @_;
    $c->session->{x} = 1;
    $c->model('User')->update({ seen => 1 });
}
1;
EOF
($j) = findings('--all', '--root', $tmp, '--allow', $NOALLOW);
ok((grep { $_->{controller} =~ /Pub$/ && $_->{action} eq 'login' } @{ $j->{findings} }), 'unlisted public action is flagged');
my $allow = "$tmp/allow.txt";
open my $afh, '>', $allow or die;
print $afh "# test allowlist\nPub::login   # public login form\n";
close $afh;
($j) = findings('--all', '--root', $tmp, '--allow', $allow);
ok(!(grep { $_->{controller} =~ /Pub$/ } @{ $j->{findings} }), 'allowlisted action is not flagged');
cmp_ok($j->{allowlisted}, '>=', 1, 'allowlisted count reported');

# glob entry
open $afh, '>', $allow or die;
print $afh "Pub::*   # whole controller public\n";
close $afh;
($j) = findings('--all', '--root', $tmp, '--allow', $allow);
ok(!(grep { $_->{controller} =~ /Pub$/ } @{ $j->{findings} }), 'glob allowlist entry works');

# ---------------------------------------------------------------- 6. Root::auto path gate
put('Root.pm', <<'EOF');
package Comserv::Controller::Root;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }
sub auto :Private {
    my ($self, $c) = @_;
    if ($c->req->path =~ m{^(?:secretarea|vault)(?:/|$)}) {
        unless ($c->user_exists && $c->check_user_roles('admin')) {
            $c->response->redirect($c->uri_for('/user/login'));
            return 0;
        }
    }
    return 1;
}
1;
EOF
put('Secretarea.pm', <<'EOF');
package Comserv::Controller::Secretarea;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }
sub _require_admin { 1 }
sub one :Local :Args(0) { my ($self,$c)=@_; return unless $self->_require_admin($c); }
sub two :Local :Args(0) { my ($self,$c)=@_; return unless $self->_require_admin($c); }
sub dump :Local :Args(0) {
    my ($self, $c) = @_;
    open my $fh, '<', $c->req->param('file') or return;
}
1;
EOF
($j) = findings('--all', '--root', $tmp, '--allow', $NOALLOW);
ok(!(grep { $_->{controller} =~ /Secretarea$/ } @{ $j->{findings} }), 'path covered by Root::auto admin gate is not flagged');

# ---------------------------------------------------------------- 7. text mode OK message + --min
unlink "$ctl/Sibling.pm", "$ctl/Plain.pm", "$ctl/Pub.pm", "$ctl/Secretarea.pm";
($txt, $rc) = run_check('--all', '--root', $tmp, '--allow', $NOALLOW);
like($txt, qr/auth-guard-check: OK/, 'clean tree prints OK');
is($rc, 0, 'clean tree exits 0');

# ---------------------------------------------------------------- 8. --staged only reports changed actions
SKIP: {
    skip 'git not available', 5 unless `git --version 2>/dev/null` =~ /git version/;
    my $repo = tempdir(CLEANUP => 1);
    my $rctl = "$repo/lib/Comserv/Controller";
    make_path($rctl);
    my $base = <<'EOF';
package Comserv::Controller::Stg;
use Moose;
BEGIN { extends 'Catalyst::Controller'; }
sub _require_admin { 1 }
sub a :Local :Args(0) { my ($self,$c)=@_; return unless $self->_require_admin($c); $c->res->body('a'); }
sub b :Local :Args(0) { my ($self,$c)=@_; return unless $self->_require_admin($c); $c->res->body('b'); }
sub old_reader :Local :Args(0) {
    my ($self, $c) = @_;
    open my $fh, '<', $c->req->param('path') or return;
}
1;
EOF
    open my $fh, '>', "$rctl/Stg.pm" or die; print $fh $base; close $fh;
    my $g = sub { system('git', '-C', $repo, '-c', 'user.email=t@t', '-c', 'user.name=t', '-c', 'core.hooksPath=/dev/null', @_) == 0 or die "git @_ failed" };
    $g->('init', '-q');
    $g->('add', '-A');
    $g->('commit', '-q', '-m', 'base', '--no-verify');
    (my $new = $base) =~ s/^1;\n//m;
    $new .= <<'EOF';
sub new_reader :Local :Args(0) {
    my ($self, $c) = @_;
    open my $fh, '<', $c->req->param('path') or return;
}
1;
EOF
    open $fh, '>', "$rctl/Stg.pm" or die; print $fh $new; close $fh;
    $g->('add', '-A');
    my ($sj) = findings('--staged', '--root', $repo, '--allow', $NOALLOW);
    is(scalar(@{ $sj->{findings} }), 1, '--staged reports exactly the changed action');
    is($sj->{findings}[0]{action}, 'new_reader', '--staged flags the new unguarded action');
    my ($aj) = findings('--all', '--root', $repo, '--allow', $NOALLOW);
    is(scalar(@{ $aj->{findings} }), 2, '--all also reports the pre-existing unguarded reader');
    # nothing staged -> nothing scanned
    $g->('commit', '-q', '-m', 'second', '--no-verify');
    my ($ej) = findings('--staged', '--root', $repo, '--allow', $NOALLOW);
    is($ej->{files_scanned}, 0, '--staged with nothing staged scans nothing');
    # staged scan is fast
    my $t0 = time;
    run_check('--staged', '--root', $repo, '--allow', $NOALLOW);
    cmp_ok(time - $t0, '<=', 3, '--staged runs in well under the 5s budget');
}

done_testing();
