#!/usr/bin/env perl
# #2197: open CRITICAL/HIGH health_alert rows must reach the admin dashboard
# as danger notifications, and the card HTML must carry data-notify-level so the
# OS-notification JS can find them.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use_ok('Comserv::Util::AdminDashboard');

{
    package FakeAlert;
    sub new { my ($c, %a) = @_; bless {%a}, $c }
    sub level { $_[0]{level} } sub category { $_[0]{category} }
    sub description { $_[0]{description} } sub occurrence_count { $_[0]{n} }
    sub last_seen { $_[0]{last_seen} }
}
{
    package FakeRS;
    our $last_cond;
    sub new { my ($c, @rows) = @_; bless { rows => \@rows }, $c }
    sub search { my ($s, $cond) = @_; $last_cond = $cond; $s }
    sub all { @{ $_[0]{rows} } }
}
{
    package FakeModel;
    sub new { my ($c, $rs, $die) = @_; bless { rs => $rs, die => $die }, $c }
    sub resultset { my ($s, $name) = @_; die "no table\n" if $s->{die}; $s->{rs} }
}
{
    package FakeC;
    sub new { my ($c, $m) = @_; bless { m => $m }, $c }
    sub model { $_[0]{m} }
    sub uri_for { '/admin/logging/audit' }
}

my $dash = Comserv::Util::AdminDashboard->new;

my $rs = FakeRS->new(
    FakeAlert->new(level => 'CRITICAL', category => 'DISK_SPACE', n => 3,
        description => "Disk at   97%\n on /", last_seen => '2026-12-02 07:00:00'),
    FakeAlert->new(level => 'HIGH', category => 'DB_ERROR', n => 1,
        description => 'x' x 400, last_seen => '2026-12-02 06:00:00'),
);
my $got = $dash->_health_alert_notifications(FakeC->new(FakeModel->new($rs)));
is(scalar @$got, 2, 'one notification per open alert');
is($got->[0]{type}, 'danger', 'CRITICAL alert is danger level');
is($got->[1]{type}, 'danger', 'HIGH alert is danger level');
like($got->[0]{message}, qr/^CRITICAL health alert \(DISK_SPACE\): Disk at 97% on \/ \[seen 3x, last 2026-12-02 07:00:00\]$/,
    'message is single-line and names level, category, count and time');
like($got->[1]{message}, qr/\.\.\. \[seen 1x/, 'long description is truncated');
is($got->[0]{link}, '/admin/logging/audit', 'links to the audit page where Ack/Resolve lives');
is_deeply($FakeRS::last_cond, { status => 'OPEN', level => { -in => [qw(CRITICAL HIGH)] } },
    'only OPEN CRITICAL/HIGH alerts are requested (acknowledged/resolved/medium excluded)');

is_deeply($dash->_health_alert_notifications(FakeC->new(FakeModel->new(FakeRS->new))), [],
    'no open alerts gives no banners');
is_deeply($dash->_health_alert_notifications(FakeC->new(FakeModel->new(undef, 1))), [],
    'missing table or DB error gives no banners and does not die');

# The card renderer must emit data-notify-level="danger" for these.
my $src = do { local $/; open my $fh, '<', "$FindBin::Bin/../lib/Comserv/Controller/Admin.pm" or die $!; <$fh> };
like($src, qr/class="banner-hosting" data-notify-level="' \. _html_esc\(\$t\)/,
    'notifications card renders data-notify-level from the notification type');

done_testing;
