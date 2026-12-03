#!/usr/bin/env perl
# send_daily_agenda.pl — build and optionally send the daily My day agenda email.
#
#   perl script/send_daily_agenda.pl --dry-run
#   perl script/send_daily_agenda.pl --preview /path/to/preview.html
#   perl script/send_daily_agenda.pl --test            # one [TEST] email (approved)
#   perl script/send_daily_agenda.pl --username shanta --date 2026-12-01
#
#   perl script/send_daily_agenda.pl --if-due          # cron mode: send only if due
#
# Normal live path: the 5-minute health tick (/admin/hardware_monitor/run) on
# the health-primary server calls Comserv::Util::DailyAgenda->maybe_run. In
# production that is the comserv2-web-prod container on :5000, which the
# workstation cron (hardware_monitor.pl) already pings every 5 minutes.
#
# --if-due is the host-side fallback that does not need ANY dev server running
# (Catalyst::Test loads the app in-process and starts/restarts nothing). It
# applies the same rules as the tick: only inside the 90-minute window after the
# send time (default 05:15 America/Vancouver), only once per day. The sent-today
# marker is in the user_preferences table, so running this AND the container
# tick can never send twice. Example crontab line (America/Vancouver host):
#   */5 5-6 * * * cd /home/shanta/PycharmProjects/comserv2/Comserv && PERL5LIB=/home/shanta/perl5/lib/perl5 /home/shanta/perl5/perlbrew/perls/perl-5.40.0/bin/perl script/send_daily_agenda.pl --if-due >> /home/shanta/.comserv/logs/daily_agenda.log 2>&1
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

my ($dry_run, $test, $force, $preview, $to, $date, $username, $if_due);
GetOptions(
    'dry-run'    => \$dry_run,
    'test'       => \$test,
    'force'      => \$force,
    'if-due'     => \$if_due,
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

if ($if_due) {
    # Cron mode: identical rules to the health tick. Quiet when nothing is due.
    my $r = Comserv::Util::DailyAgenda->maybe_run($c, force_primary => 1, force => ($force ? 1 : 0));
    my @sent = @{ $r->{sent} || [] };
    my @fail = grep { ($_->{reason} || '') !~ /^(no send time|outside window|already sent today)/ }
               @{ $r->{not_sent} || [] };
    print '[' . scalar(localtime) . "] send_daily_agenda.pl --if-due: SENT to $_->{to}\n" for @sent;
    print '[' . scalar(localtime) . "] send_daily_agenda.pl --if-due: NOT SENT $_->{username}: $_->{reason}\n" for @fail;
    exit(@fail ? 1 : 0);
}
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
