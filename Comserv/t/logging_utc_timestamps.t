#!/usr/bin/env perl
# application.log timestamps are stored in UTC (ISO 8601 with Z) whatever the
# process TZ is (cron jobs such as workday_standard.pl run in local time), and
# the log viewer shows them in the user's zone.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use POSIX ();
use Comserv::Util::Logging;

my $L = 'Comserv::Util::Logging';

for my $tz ('America/Vancouver', 'UTC', 'Asia/Tokyo') {
    local $ENV{TZ} = $tz; POSIX::tzset();
    my $before = time;
    my $ts = Comserv::Util::Logging::_get_timestamp();
    like $ts, qr/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/, "ISO 8601 Z under TZ=$tz";
    my @g = gmtime($before);
    my $hour = sprintf('%02d', $g[2]);
    like substr($ts, 11, 2), qr/^(?:$hour|\d{2})$/, 'hour field present';
    my $want = POSIX::strftime('%Y-%m-%dT%H:%M', gmtime($before));
    is substr($ts, 0, 16), $want, "stamp is UTC under TZ=$tz";
    my $db = Comserv::Util::Logging::_get_db_timestamp();
    like $db, qr/^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$/, "DB stamp is plain DATETIME under TZ=$tz";
    is substr($db, 0, 16), POSIX::strftime('%Y-%m-%d %H:%M', gmtime($before)), "DB stamp is UTC under TZ=$tz";
}
POSIX::tzset();

# viewer conversion
my $text = join "\n",
    'info: [2026-11-25T18:27:33Z] [workstation (Standalone)] [x.pm:1] index - Completed Admin index action',
    'info: [2026-11-25 11:30:02] [workstation (Standalone)] [y.pm:2] old line kept as written',
    '[2026-11-25T18:27:33Z] [ws] repeated stamp';
my $utc = $L->localize_log_text($text, 'UTC');
like $utc, qr/\[2026-11-25 18:27:33 UTC\] \[workstation/, 'UTC viewer sees UTC with label';
my $van = $L->localize_log_text($text, 'America/Vancouver');
like $van, qr/^info: \[2026-11-25 1[01]:27:33 [A-Z]{3}\] \[workstation/, 'Vancouver viewer sees local time with zone label';
unlike $van, qr/T18:27:33Z/, 'no raw UTC stamp left';
like $van, qr/\[2026-11-25 11:30:02\] \[workstation \(Standalone\)\] \[y\.pm:2\]/, 'legacy line untouched';
is $L->localize_log_text('', 'UTC'), '', 'empty text ok';
is $L->localize_log_text(undef, 'UTC'), undef, 'undef text ok';
like $L->localize_log_text('[2026-11-25T18:27:33Z] x', 'Not/AZone'), qr/^\[2026-11-25 \d{2}:27:33/, 'bad zone falls back, never dies';

done_testing;
