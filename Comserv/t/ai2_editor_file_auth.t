#!/usr/bin/env perl
# /ai2/load_file, /ai2/save_file, /ai2/file_checksum and the right-dock
# panels require a logged-in editor, admin, or developer. There is no
# controller-wide auto() deny. editing_widget_popup redirects anonymous
# users to /user/login.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(decode_json);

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
    sub new {
        my ($c, %a) = @_;
        bless {
            method => $a{method} || 'GET',
            params => $a{params} || {},
            uri    => $a{uri} || '/ai2/editing_widget_popup',
            body   => $a{body},
        }, $c;
    }
    sub method { $_[0]{method} }
    sub param  { $_[0]{params}{$_[1]} }
    sub body   { $_[0]{body} }
    sub header { }
    sub uri    { $_[0]{uri} }
    package FakeRes;
    sub new { bless { status => 200, headers => {}, body => '' }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { $_[0]{headers}{$_[1]} = $_[2] if @_ > 2; $_[0]{headers}{$_[1]} }
    sub redirect {
        my ($self, $url) = @_;
        $self->{status} = 302;
        $self->{headers}{Location} = "$url";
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
    sub req      { $_[0]{req} }
    sub res      { $_[0]{res} }
    sub response { $_[0]{res} }
    sub session  { $_[0]{session} }
    sub action   { $_[0]{action} }
    sub uri_for {
        my ($self, $path, $args) = @_;
        my $dest = ($args && ref $args eq 'HASH') ? ($args->{destination} // '') : '';
        return (defined $dest && length $dest) ? "$path?destination=$dest" : "$path";
    }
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

my $user     = { username => 'bob',    roles => ['user'] };
my $editor   = { username => 'ed',     roles => ['editor'] };
my $helpdesk = { username => 'hd',     roles => ['helpdesk'] };
my $admin    = { username => 'shanta', roles => ['admin'] };
my $dev      = { username => 'dev',    roles => 'developer' };

# --- role helper: editor stays allowed (git_status and friends) ---
{
    my ($st, $j) = call('_ai2_require_editor_role', session => {});
    is($st, 403, 'helper: no session is 403');
    ok(!$j->{success}, 'helper: success false with no session');
    like($j->{error} || '', qr/Editor access required/, 'helper: error text');
}
{
    my ($st) = call('_ai2_require_editor_role', session => $user);
    is($st, 403, 'helper: plain user is 403');
}
{
    my ($st) = call('_ai2_require_editor_role', session => $editor);
    is($st, 200, 'helper: content-editor role is allowed');
}
{
    my ($st) = call('_ai2_require_editor_role', session => $admin);
    is($st, 200, 'helper: admin allowed');
}
{
    my ($st) = call('_ai2_require_editor_role', session => $dev);
    is($st, 200, 'helper: developer allowed');
}
{
    my ($st) = call('_ai2_require_editor_role', session => $helpdesk);
    is($st, 403, 'helper: helpdesk role is 403');
}

# --- file endpoints refuse before any read/write ---
for my $meth (qw(load_file file_checksum save_file right_dock_panel)) {
    my ($st, $j) = call($meth, session => {}, req => { params => { path => 'lib/Comserv.pm' }, body => '{}' });
    is($st, 403, "$meth: anonymous is 403");
    ok(!$j->{success}, "$meth: success false for anonymous");

    ($st, $j) = call($meth, session => $user, req => { params => { path => 'lib/Comserv.pm' }, body => '{}' });
    is($st, 403, "$meth: plain user is 403");

    ($st, $j) = call($meth, session => $helpdesk, req => { params => { path => 'lib/Comserv.pm' }, body => '{}' });
    is($st, 403, "$meth: helpdesk is 403");
}

ok(!Comserv::Controller::AI2->can('auto'), 'no default-deny auto()');

# --- popup: anonymous redirects; logged-in non-editors get JSON 403 ---
{
    my ($st, $j, $c) = call('editing_widget_popup', session => {});
    is($st, 302, 'popup: anonymous is redirected to login');
    like($c->res->header('Location') || '', qr{/user/login}, 'popup: login location');
    is($j->{error} || '', '', 'popup: anonymous is not a JSON 403');
}

for my $who (
    [ $user,     'plain user' ],
    [ $helpdesk, 'helpdesk' ],
) {
    my ($session, $label) = @$who;
    my ($st, $j) = call('editing_widget_popup', session => $session);
    is($st, 403, "popup: $label is 403");
    like($j->{error} || '', qr/Editor access required/, "popup: $label gets role-guard error");
}

{
    no warnings 'redefine';
    my $orig = \&Comserv::Controller::AI2::_is_dev_mode;
    *Comserv::Controller::AI2::_is_dev_mode = sub { 0 };
    for my $who ([ $dev, 'developer' ], [ $admin, 'admin' ], [ $editor, 'content-editor' ]) {
        my ($session, $label) = @$who;
        my ($st, $j) = call('editing_widget_popup', session => $session);
        is($st, 403, "popup: $label passes role gate (blocked only by dev-mode)");
        like($j->{error} || '', qr/only available on development workstations/,
            "popup: $label is not refused for lacking a role");
    }
    *Comserv::Controller::AI2::_is_dev_mode = $orig;
}

done_testing;
