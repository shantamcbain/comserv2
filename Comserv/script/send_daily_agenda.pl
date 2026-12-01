#!/usr/bin/env perl
# send_daily_agenda.pl — build and optionally send the daily My day agenda email.
#
#   perl script/send_daily_agenda.pl --dry-run
#   perl script/send_daily_agenda.pl --preview /path/to/preview.html
#   perl script/send_daily_agenda.pl --test            # one [TEST] email (approved)
#   perl script/send_daily_agenda.pl --username shanta --date 2026-12-01
#
# The live daily send is triggered from the :3001 health-primary tick
# (HardwareMonitor /admin/hardware_monitor/run, every 5 minutes) via
# Comserv::Util::DailyAgenda->maybe_run. This script is the CLI / test path
# and does not start or restart a server (Catalyst::Test loads the app).
#
# Cron is not required. If you ever add one, keep it on main / :3001 only:
#   15 5 * * * cd /home/shanta/PycharmProjects/comserv2/Comserv && perl script/send_daily_agenda.pl >> /home/shanta/.comserv/logs/daily_agenda.log 2>&1
#
# Exit: 0 on success or dry-run, 1 on send/build failure.

use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../lib";
use Getopt::Long;
use Catalyst::Test 'Comserv';

use Comserv::Util::DailyAgenda;
use Comserv::Util::UserPreferences;

$| = 1;

my ($dry_run, $test, $force, $preview, $to, $date, $username);
GetOptions(
    'dry-run'    => \$dry_run,
    'test'       => \$test,
    'force'      => \$force,
    'preview=s'  => \$preview,
    'to=s'       => \$to,
    'date=s'     => \$date,
    'username=s' => \$username,
) or die "bad options; see the header of $0\n";

$username ||= 'shanta';
if (defined $date && $date !~ /^\d{4}-\d{2}-\d{2}$/) {
    die "--date must be YYYY-MM-DD\n";
}

my ($res, $c) = ctx_request('/');
die "No Catalyst context\n" unless $c;

eval {
    my $site = $c->model('DBEncy')->resultset('Site')->find({ name => 'CSC' });
    if ($site) {
        $c->stash->{site_id}    = $site->id;
        $c->session->{site_id}  = $site->id;
    }
};

my $schema = $c->model('DBEncy');
my $row = $schema->resultset('User')->search(
    \[ 'LOWER(username) = ?', lc $username ],
    { rows => 1 },
)->first;
die "User '$username' not found\n" unless $row;

my $user = {
    user_id  => $row->id,
    username => scalar(eval { $row->get_column('username') } || $username),
    email    => scalar(eval { $row->get_column('email') } || ''),
    roles    => scalar(eval { $row->get_column('roles') } || ''),
};
$date ||= Comserv::Util::DailyAgenda->today_ymd_pt;

my $visible = eval {
    Comserv::Util::UserPreferences->new->get($c, $user->{user_id}, 'calendar.visible_sites');
};

print '[' . scalar(localtime) . "] send_daily_agenda.pl user=$user->{username} date=$date"
    . ($dry_run ? ' (DRY RUN)' : '')
    . ($test    ? ' (TEST)'    : '')
    . "\n";

my $result = Comserv::Util::DailyAgenda->send_agenda(
    $c,
    user          => $user,
    date          => $date,
    schema        => $schema,
    to            => $to,
    visible       => $visible,
    test          => $test ? 1 : 0,
    dry_run       => ($dry_run || ($preview && !$test)) ? 1 : 0,
    preview_path  => $preview,
    no_mark       => ($test || $dry_run) ? 1 : 0,
);

if (!$result->{ok}) {
    print "FAILED: " . ($result->{error} || 'unknown') . "\n";
    exit 1;
}

if ($result->{dry_run}) {
    my $ag = $result->{day}{agenda} || {};
    printf "DRY RUN to=%s subject=%s personal=%d work_groups=%d overflow=%d data_entry=%d\n",
        $result->{to} || '',
        $result->{subject} || '',
        scalar @{ $ag->{personal} || [] },
        scalar @{ $ag->{work_groups} || [] },
        $ag->{work_overflow_groups} || 0,
        scalar @{ $ag->{data_entry} || [] };
    print "preview written: $preview\n" if $preview;
} else {
    print "SENT ok to=$result->{to} subject=$result->{subject}\n";
    print "preview written: $preview\n" if $preview;
}
exit 0;
