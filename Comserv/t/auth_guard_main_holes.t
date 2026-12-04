#!/usr/bin/env perl
# Missing-login holes found by Code Guard's auth_guard_check
# (todos 2897, 2898, 2900, 2901, 2905):
#   Planning::deploy, Mail::create_mail_account, File::list_files,
#   File::search_and_insert, ResourceTracking api/*, ThemeEditor::edit,
#   Mail::send_welcome_email (now :Private).
# Anonymous and under-privileged callers are refused BEFORE any action (no fork, no
# Virtualmin call, no directory read, no file-table write, no theme-file read);
# authorised callers still work. Nothing here deploys, creates a mailbox, inserts
# file rows or sends a welcome email.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(decode_json);
use File::Temp qw(tempdir);
use File::Path qw(make_path);

BEGIN {
    our $NFS = tempdir(CLEANUP => 1);
    make_path("$NFS/shared/sub");
    $ENV{NFS_DATA_PATH} = $NFS;
}
our $NFS;

use Comserv::Util::Logging;
{ no warnings 'redefine'; *Comserv::Util::Logging::log_with_details = sub { 1 }; }

use Comserv::Util::AdminAuth;
my %ctl;
for my $m (qw(Planning Mail File ResourceTracking ThemeEditor)) {
    $ctl{$m} = eval { require "Comserv/Controller/$m.pm"; "Comserv::Controller::$m" };
}
plan skip_all => 'controllers failed to load: ' . join(' | ', map { "$_: " . ($ctl{$_} ? 'ok' : $@) } sort keys %ctl)
    unless 5 == grep { $_ } values %ctl;

{
    package FakeReq;
    sub new { my ($c, %a) = @_; bless { params => $a{params} || {}, body => $a{body} || {}, method => $a{method} || 'GET' }, $c }
    sub param { $_[0]{params}{$_[1]} }
    sub params { $_[0]{params} }
    sub body_params { $_[0]{body} }
    sub body_data { $_[0]{body} }
    sub method { $_[0]{method} }
    package FakeRes;
    sub new { bless { status => 200, body => '', redirect => undef }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { 1 }
    sub redirect { if (@_ > 1) { $_[0]{redirect} = "$_[1]"; $_[0]{status} = 302 } $_[0]{redirect} }
    package FakeC;
    sub new { my ($c, %a) = @_; bless { session => $a{session} || {}, req => FakeReq->new(%{ $a{req} || {} }), res => FakeRes->new, flash => {}, stash => {}, forwarded => 0 }, $c }
    sub req { $_[0]{req} }  sub request { $_[0]{req} }
    sub res { $_[0]{res} }  sub response { $_[0]{res} }
    sub session { $_[0]{session} }
    sub flash { $_[0]{flash} }
    sub stash { $_[0]{stash} }
    sub uri_for { my ($s, $p, $q) = @_; "http://x$p" . ($q ? '?' . join('&', map { "$_=$q->{$_}" } sort keys %$q) : '') }
    sub view { 'View::TT' }
    sub forward { $_[0]{forwarded}++ }
    sub model { die "model() must not be reached\n" if $_[0]{no_model}; return FakeModel->new }
    sub path_to { join '/', '/nonexistent', @_[1..$#_] }
    package FakeModel;
    sub new { bless {}, shift }
    sub resultset { FakeRS->new }
    # ThemeEditor asks ThemeConfig for a path; a missing file is enough
    # (admin is allowed through, and no real theme file is read).
    sub get_theme_definitions_path { '/nonexistent/theme_definitions.json' }
    package FakeRS;
    sub new { bless {}, shift }
    sub find { undef }
}

sub ctrl { my $m = shift; bless { logging => Comserv::Util::Logging->instance }, "Comserv::Controller::$m" }
sub run {
    my ($m, $meth, %a) = @_;
    my $c = FakeC->new(%a);
    $c->{no_model} = $a{no_model};
    my @args = @{ $a{args} || [] };
    eval { ctrl($m)->$meth($c, @args); 1 } or diag("$m->$meth died: $@");
    return $c;
}

my %who = (
    anon   => {},
    user   => { username => 'bob',  roles => ['user'] },
    editor => { username => 'ed',   roles => ['editor'] },
    admin  => { username => 'amy',  roles => ['admin'] },
    dev    => { username => 'dave', roles => 'developer' },
    # a roles list without a username is not a login
    ghost  => { roles => ['admin'] },
);

# ---- helper
my $aa = Comserv::Util::AdminAuth->new;
ok(!$aa->session_has_any_role(FakeC->new(session => $who{anon}),  'admin'), 'helper: anon no');
ok(!$aa->session_has_any_role(FakeC->new(session => $who{ghost}), 'admin'), 'helper: roles without username no');
ok(!$aa->session_has_any_role(FakeC->new(session => $who{editor}), qw(admin developer)), 'helper: editor no');
ok( $aa->session_has_any_role(FakeC->new(session => $who{admin}), 'admin'), 'helper: admin yes');
ok( $aa->session_has_any_role(FakeC->new(session => $who{dev}),   qw(admin developer)), 'helper: developer (string roles) yes');
ok(!$aa->session_has_any_role(FakeC->new(session => $who{dev}),   'admin'), 'helper: developer is not admin-only');

# ---- 2897 Planning::deploy: refused before fork / target read
for my $t (qw(local-4000 staging-4000 production1)) {
    for my $w (qw(anon ghost user editor)) {
        my $c = run('Planning', 'deploy', session => $who{$w}, req => { body => { target => $t } }, no_model => 1);
        my $want = $w eq 'anon' || $w eq 'ghost' ? 401 : 403;
        $want = 401 if $w eq 'ghost';
        is($c->res->status, $want, "deploy $t: $w refused ($want)");
        my $j = eval { decode_json($c->res->body) } || {};
        ok(!$j->{success}, "deploy $t: $w success false");
        unlike($c->res->body, qr/started in background|accepted/, "deploy $t: $w no deploy message");
    }
}
for my $w (qw(admin dev)) {   # non-forking placeholder target only: never local-4000
    my $c = run('Planning', 'deploy', session => $who{$w}, req => { body => { target => 'production1' } });
    is($c->res->status, 200, "deploy production1 placeholder: $w allowed");
    my $j = eval { decode_json($c->res->body) } || {};
    ok($j->{success}, "deploy: $w gets success JSON");
}

# ---- 2898 Mail::create_mail_account
for my $w (qw(anon ghost user editor dev)) {
    my $c = run('Mail', 'create_mail_account', session => $who{$w}, no_model => 1,
        req => { params => { email => 'x@example.com', domain => 'example.com', password => 'p', password_confirm => 'p' } });
    like($c->res->redirect // '', ($w =~ /^(anon|ghost)$/ ? qr{/user/login} : qr{/mail$}), "mail create: $w redirected away");
    ok(!$c->{forwarded}, "mail create: $w did nothing");
}
{   # admin passes the gate; missing params stop it before the Virtualmin model
    my $c = run('Mail', 'create_mail_account', session => $who{admin}, no_model => 1, req => { params => {} });
    like($c->flash->{error_msg} // '', qr/required/, 'mail create: admin reaches the form validation');
}

# ---- 2900 File::list_files / search_and_insert
for my $act (['list_files', ['shared']], ['search_and_insert', []]) {
    my ($meth, $args) = @$act;
    for my $w (qw(anon ghost)) {
        my $c = run('File', $meth, session => $who{$w}, args => $args, no_model => 1, req => { params => { file_type => 'txt' } });
        like($c->res->redirect // '', qr{/user/login}, "$meth: $w sent to login");
    }
    for my $w (qw(user editor dev)) {
        my $c = run('File', $meth, session => $who{$w}, args => $args, no_model => 1, req => { params => { file_type => 'txt' } });
        is($c->res->status, 403, "$meth: $w is 403");
    }
}
for my $bad ('../etc', '/etc', 'shared/../../etc', "shared\0", '/', '..') {
    (my $show = $bad) =~ s/\0/\\0/;
    my $c = run('File', 'list_files', session => $who{admin}, args => [$bad]);
    is($c->res->status, 400, "list_files: admin path '$show' refused");
    ok(!$c->{forwarded}, "list_files: '$show' read nothing");
}
symlink('/etc', "$NFS/escape");
{
    my $c = run('File', 'list_files', session => $who{admin}, args => ['escape']);
    is($c->res->status, 400, 'list_files: symlink out of the root refused');
}
for my $ok ('shared', 'shared/sub', "$NFS/shared") {
    my $c = run('File', 'list_files', session => $who{admin}, args => [$ok]);
    is($c->res->status, 200, "list_files: admin path '" . ($ok =~ s/^\Q$NFS\E/<root>/r) . "' allowed");
    ok($c->{forwarded}, 'list_files: renders for an allowed dir');
}
for my $bad ('.*', 'txt|x', '', 'a/b', 'x' x 11) {
    my $c = run('File', 'search_and_insert', session => $who{admin}, req => { params => { file_type => $bad } });
    is($c->res->status, 400, "search_and_insert: bad file_type '$bad' refused before any walk");
}

# ---- 2901 ResourceTracking api/*
for my $meth (qw(api_status api_sessions api_handoff api_commands)) {
    for my $w (qw(anon ghost)) {
        my $c = run('ResourceTracking', $meth, session => $who{$w});
        is($c->res->status, 401, "$meth: $w is 401");
        unlike($c->res->body, qr/commands|sessions":|current_prompt/, "$meth: $w no data");
    }
    for my $w (qw(user editor)) {
        my $c = run('ResourceTracking', $meth, session => $who{$w});
        is($c->res->status, 403, "$meth: $w is 403");
    }
    for my $w (qw(admin dev)) {
        my $c = run('ResourceTracking', $meth, session => $who{$w});
        is($c->res->status, 200, "$meth: $w allowed");
        my $ok = eval { decode_json($c->res->body); 1 };
        ok($ok, "$meth: $w gets JSON");
    }
}

# ---- 2905 ThemeEditor::edit (admin only; no theme-file read for others)
for my $w (qw(anon ghost)) {
    my $c = run('ThemeEditor', 'edit', session => $who{$w}, no_model => 1);
    like($c->res->redirect // '', qr{/user/login}, "themeeditor/edit: $w sent to login");
    ok(!$c->stash->{theme_data}, "themeeditor/edit: $w did not load theme data");
}
for my $w (qw(user editor dev)) {
    my $c = run('ThemeEditor', 'edit', session => $who{$w}, no_model => 1);
    is($c->res->status, 403, "themeeditor/edit: $w is 403");
    ok(!$c->stash->{theme_data}, "themeeditor/edit: $w did not load theme data");
}
{
    my $c = run('ThemeEditor', 'edit', session => $who{admin});
    is($c->res->status, 200, 'themeeditor/edit: admin allowed');
    is($c->stash->{template}, 'theme_editor/edit.tt2', 'themeeditor/edit: admin gets the editor template');
    ok(exists $c->stash->{theme_data}, 'themeeditor/edit: admin stash has theme_data');
}

# ---- 2905 Mail::send_welcome_email is :Private (HostingSignup still $c->forward()s to it)
{
    my $src = do {
        local $/;
        # Prefer the file that was actually loaded (temp copy under prove -I).
        my $path = $INC{'Comserv/Controller/Mail.pm'}
            || "$FindBin::Bin/../lib/Comserv/Controller/Mail.pm";
        open my $fh, '<', $path or die "cannot read Mail.pm at $path: $!";
        <$fh>;
    };
    like($src, qr/sub send_welcome_email\s+:Private\s*\{/,
        'send_welcome_email is :Private (not a URL)');
    unlike($src, qr/sub send_welcome_email\s+:Local\s*\{/,
        'send_welcome_email is no longer :Local');
}

done_testing;
