#!/usr/bin/env perl
# /ai2/load_file, /ai2/save_file, /ai2/file_checksum and other editor
# actions: admin or developer only; content-editor and anonymous are 403.
# auto() guards an explicit editor-action list. Member actions are not denied.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(decode_json encode_json);

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

eval { require Comserv::Controller::AI2; 1 }
    or plan skip_all => "Comserv::Controller::AI2 failed to load: $@";

{
    package FakeAction;
    sub new { my ($c, $name) = @_; bless { name => $name }, $c }
    sub name { $_[0]{name} }
    package FakeReq;
    sub new { my ($c, %a) = @_; bless { method => $a{method} || 'GET', params => $a{params} || {}, body => $a{body} }, $c }
    sub method { $_[0]{method} }
    sub param { $_[0]{params}{$_[1]} }
    sub body { $_[0]{body} }
    sub header { }
    sub uri { 'http://test/ai2/editing_widget_popup' }
    package FakeRes;
    sub new { bless { status => 200, headers => {}, body => '' }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { $_[0]{headers}{$_[1]} = $_[2] if @_ > 2; $_[0]{headers}{$_[1]} }
    sub redirect {
        my ($self, $url) = @_;
        $self->{status} = 302;
        $self->{headers}{Location} = $url;
        return $url;
    }
    package FakeC;
    sub new {
        my ($c, %a) = @_;
        bless {
            session => $a{session} || {},
            req     => FakeReq->new(%{ $a{req} || {} }),
            res     => FakeRes->new,
            action  => FakeAction->new($a{action} || 'load_file'),
        }, $c;
    }
    sub req { $_[0]{req} }
    sub res { $_[0]{res} }
    sub session { $_[0]{session} }
    sub action { $_[0]{action} }
    sub response { $_[0]{res} }
    sub uri_for { my ($self, $path) = @_; return "http://test$path" }
}

my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI2';

sub call {
    my ($method, %a) = @_;
    my $c = FakeC->new(session => $a{session} || {}, req => $a{req} || {}, action => $a{action} || $method);
    my $ok = eval { $ctrl->$method($c); 1 };
    die $@ if !$ok && $@;
    my $body = $c->res->body;
    my $j = defined $body && length $body ? eval { decode_json($body) } || {} : {};
    return ($c->res->status, $j, $c);
}

my $user     = { username => 'bob',      roles => ['user'] };
my $editor   = { username => 'ed',       roles => ['editor'] };
my $helpdesk = { username => 'hd',       roles => ['helpdesk'] };
my $admin    = { username => 'shanta',   roles => ['admin'] };
my $dev      = { username => 'dev',      roles => 'developer' };

# --- role helper ---
{
    my ($st, $j) = call('_ai2_require_editor_role', session => {});
    is($st, 403, 'helper: no session is 403');
    ok(!$j->{success}, 'helper: success false with no session');
    like($j->{error} || '', qr/Editor access required/, 'helper: error text');
}

{
    my ($st, $j) = call('_ai2_require_editor_role', session => $user);
    is($st, 403, 'helper: plain user is 403');
    ok(!$j->{success}, 'helper: success false for user');
}

{
    my ($st, $j) = call('_ai2_require_editor_role', session => $editor);
    is($st, 403, 'helper: content-editor role is 403');
}

{
    my ($st, $j, $c) = call('_ai2_require_editor_role', session => $admin);
    ok($ctrl->_ai2_require_editor_role($c) || $st == 200, 'helper: admin allowed');
    is($st, 200, 'helper: admin does not set 403');
}

{
    my ($st) = call('_ai2_require_editor_role', session => $dev);
    is($st, 200, 'helper: developer allowed');
}

# --- file endpoints refuse before any read/write ---
for my $meth (qw(load_file file_checksum save_file create_file apply_edits right_dock_panel)) {
    my ($st, $j) = call($meth, session => {}, req => { params => { path => 'lib/Comserv.pm' }, body => '{}' });
    is($st, 403, "$meth: anonymous is 403");
    ok(!$j->{success}, "$meth: success false for anonymous");

    ($st, $j) = call($meth, session => $user, req => { params => { path => 'lib/Comserv.pm' }, body => '{}' });
    is($st, 403, "$meth: plain user is 403");

    ($st, $j) = call($meth, session => $editor, req => { params => { path => 'lib/Comserv.pm' }, body => '{}' });
    is($st, 403, "$meth: content-editor is 403");
}

# --- auto default-deny vs allow-list ---
{
    my ($st, $j) = call('auto', session => {}, action => 'load_file');
    is($st, 403, 'auto: load_file anonymous is 403');
    ok(!$ctrl->auto(FakeC->new(session => {}, action => 'load_file')), 'auto: returns false for load_file anon');
}

{
    my $c = FakeC->new(session => {}, action => 'chat');
    ok($ctrl->auto($c), 'auto: chat is on the non-editor allow-list');
    is($c->res->status, 200, 'auto: chat does not set 403');
}

{
    my $c = FakeC->new(session => {}, action => 'providers');
    ok($ctrl->auto($c), 'auto: providers allowed through');
}

{
    my $c = FakeC->new(session => {}, action => 'token_login');
    ok($ctrl->auto($c), 'auto: token_login allowed through');
}

{
    my $c = FakeC->new(session => $dev, action => 'save_file');
    ok($ctrl->auto($c), 'auto: developer may reach save_file');
}

{
    my $c = FakeC->new(session => {}, action => 'some_future_member_action');
    ok($ctrl->auto($c), 'auto: a member action not on the editor list is not denied');
    is($c->res->status, 200, 'auto: unknown member action is not 403');
}

{
    my $c = FakeC->new(session => {}, action => 'editing_widget_popup');
    ok($ctrl->auto($c), 'auto: editing_widget_popup reaches its login redirect');
    is($c->res->status, 200, 'auto: popup does not 403 before the action');
}

# --- editing_widget_popup uses the same admin/developer role gate ---
# Stop after the role (or mocked dev-mode) check so we do not pull in Router
# / Git / templates. A developer must not see the old "CSC administrator only"
# refusal.
# Anonymous visitors go to login. A logged-in non-editor stays 403.
{
    my ($st, $j, $c) = call('editing_widget_popup', session => {});
    is($st, 302, 'popup: anonymous is redirected to login');
    like($c->res->header('Location') || '', qr{/user/login}, 'popup: login location');
}
for my $who (
    [ $user,       'plain user' ],
    [ $editor,     'content-editor' ],
    [ $helpdesk,   'helpdesk' ],
) {
    my ($session, $label) = @$who;
    my ($st, $j) = call('editing_widget_popup', session => $session);
    is($st, 403, "popup: $label is 403");
    ok(!$j->{success}, "popup: success false for $label");
    like($j->{error} || '', qr/Editor access required/, "popup: $label gets role-guard error");
    unlike($j->{error} || '', qr/CSC administrator only/, "popup: $label is not the old admin-only error");
}

{
    no warnings 'redefine';
    my $orig = \&Comserv::Controller::AI2::_is_dev_mode;
    *Comserv::Controller::AI2::_is_dev_mode = sub { 0 };
    for my $who ([ $dev, 'developer' ], [ $admin, 'admin' ]) {
        my ($session, $label) = @$who;
        my ($st, $j) = call('editing_widget_popup', session => $session);
        is($st, 403, "popup: $label passes role gate (blocked only by dev-mode)");
        like($j->{error} || '', qr/only available on development workstations/,
            "popup: $label is not refused as CSC administrator only");
        unlike($j->{error} || '', qr/CSC administrator only/,
            "popup: $label does not get the old admin-only error");
    }
    *Comserv::Controller::AI2::_is_dev_mode = $orig;
}

{
    my $c = FakeC->new(session => $dev, action => 'editing_widget_popup');
    ok($ctrl->auto($c), 'auto: developer may reach editing_widget_popup');
}

{
    my ($st, $j) = call('_ai2_require_editor_role', session => $helpdesk);
    is($st, 403, 'helper: helpdesk role is 403');
}

done_testing;
