#!/usr/bin/env perl
# Pull step + calendar bindings (#2892). No network, no database.
use strict;
use warnings;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use_ok('Comserv::Util::NextcloudBindings');
use_ok('Comserv::Util::NextcloudCalDAVPull');
my $B = 'Comserv::Util::NextcloudBindings';
my $P = 'Comserv::Util::NextcloudCalDAVPull';

# ---- binding resolution
my @rows = (
    map { +{ %$_ } } $B->seed_rows,
    { nc_user => 'cscadmin', calendar => 'healthkitchen_shared_by_Pat', sitename => 'PatSite', username => 'pat',
      kind => 'healthkitchen', project_id => 296, project_code => 'system', todo_type => 'appointment', direction => 'pull', enabled => 1 },
    { nc_user => 'cscadmin', calendar => 'personal_shared_by_Pat', sitename => 'PatSite', username => 'pat',
      kind => 'personal', project_id => 1, todo_type => 'appointment', direction => 'push', enabled => 0 },
);
my $hk = $B->for_calendar(\@rows, 'healthkitchen_shared_by_Shanta');
is("$hk->{sitename}/$hk->{username}/$hk->{kind}/$hk->{project_id}", 'Shanta/Shanta/healthkitchen/296', "Shanta's HealthKitchen -> Shanta/Shanta, Health Kitchen project 296");
my $pe = $B->for_calendar(\@rows, 'personal_shared_by_Shanta');
is("$pe->{sitename}/$pe->{username}/$pe->{kind}/$pe->{project_id}", 'Shanta/Shanta/personal/1', "Shanta's Personal -> Shanta/Shanta personal");
my $pat = $B->for_calendar(\@rows, 'healthkitchen_shared_by_Pat');
is("$pat->{sitename}/$pat->{username}/$pat->{kind}", 'PatSite/pat/healthkitchen', "another user's HealthKitchen -> that user's site and HealthKitchen");
is_deeply([sort map { $_->{calendar} } $B->pull_bindings(\@rows)],
    [qw(healthkitchen_shared_by_Pat healthkitchen_shared_by_Shanta personal_shared_by_Shanta)], 'pull bindings: direction pull/both, enabled only');
is_deeply([map { $_->{calendar} } $B->pull_bindings(\@rows, username => 'pat')], ['healthkitchen_shared_by_Pat'], 'pull bindings filtered by user');
my $t = $B->resolve_push_targets(\@rows, 'Shanta', personal => 'P', meals => 'M');
is("$t->{source} $t->{personal} $t->{meals}", 'bindings personal_shared_by_Shanta healthkitchen_shared_by_Shanta', 'push targets for Shanta from bindings');
$t = $B->resolve_push_targets(\@rows, 'pat', personal => 'P', meals => 'M');
is("$t->{source} $t->{personal} $t->{meals}", 'defaults P M', 'pat has no enabled push binding -> defaults');
$t = $B->resolve_push_targets([], 'Shanta', personal => 'P', meals => 'M');
is($t->{source}, 'defaults', 'no table / no rows -> env defaults');
my ($n, $err) = $B->normalize({ calendar => '../x', sitename => 'S', username => 'u' });
ok(!$n && $err =~ /calendar/, 'path tricks refused in binding');
($n, $err) = $B->normalize({ calendar => 'c1', sitename => 'S', username => 'u', kind => 'weird' });
ok(!$n && $err =~ /kind/, 'unknown kind refused');
($n) = $B->normalize({ calendar => 'c1', sitename => 'S', username => 'u', kind => 'HealthKitchen', direction => 'Both', project_id => ' 296 ', enabled => 'on' });
is("$n->{kind} $n->{direction} $n->{project_id} $n->{enabled} $n->{nc_user}", 'healthkitchen both 296 1 cscadmin', 'normalize lower-cases and defaults');

# ---- import mapping
my $ics = join "\r\n", 'BEGIN:VCALENDAR', 'VERSION:2.0', 'BEGIN:VTIMEZONE', 'TZID:Europe/Berlin', 'END:VTIMEZONE',
  'BEGIN:VEVENT', 'UID:abc-123', 'SUMMARY:Take the roast out of the freezer', 'DESCRIPTION:Bottom shelf\, left\nthen fridge',
  'LOCATION:Kitchen', 'DTSTART;TZID=America/Vancouver:20261210T081500', 'DTEND;TZID=America/Vancouver:20261210T083000',
  'BEGIN:VALARM', 'TRIGGER:-PT10M', 'DESCRIPTION:alarm text', 'END:VALARM', 'END:VEVENT', 'END:VCALENDAR', '';
my ($ev) = $P->master_vevent($P->parse_ics($ics));
is($ev->{UID}{value}, 'abc-123', 'UID parsed');
my ($f, $notes) = $P->vevent_fields($ev);
is($f->{subject}, 'Take the roast out of the freezer', 'SUMMARY -> subject');
is($f->{description}, "Bottom shelf, left\nthen fridge\n\nLocation: Kitchen", 'DESCRIPTION unescaped + LOCATION line (VALARM text ignored)');
is("$f->{start_date} $f->{time_of_day} $f->{scheduled_start} $f->{scheduled_end} $f->{due_date}",
   '2026-12-10 08:15:00 2026-12-10 08:15:00 2026-12-10 08:30:00 2026-12-10', 'TZID Vancouver -> wall clock fields');
is("$f->{is_fixed} $f->{is_recurring}", '1 0', 'timed one-off: fixed, not recurring');

($f) = $P->vevent_fields(($P->master_vevent($P->parse_ics("BEGIN:VEVENT\nUID:u2\nSUMMARY:Call\nDTSTART:20261210T170000Z\nDURATION:PT45M\nEND:VEVENT\n")))[0]);
is("$f->{scheduled_start} $f->{scheduled_end}", '2026-12-10 10:00:00 2026-12-10 10:45:00', 'UTC Z -> Vancouver (UTC-7), DURATION honoured');

($f) = $P->vevent_fields(($P->master_vevent($P->parse_ics("BEGIN:VEVENT\nUID:u3\nSUMMARY:Berlin\nDTSTART;TZID=Europe/Berlin:20261210T180000\nDTEND;TZID=Europe/Berlin:20261210T190000\nEND:VEVENT\n")))[0]);
is($f->{scheduled_start}, '2026-12-10 10:00:00', 'other TZID converted to Vancouver wall clock');

($f) = $P->vevent_fields(($P->master_vevent($P->parse_ics("BEGIN:VEVENT\nUID:u4\nSUMMARY:Market day\nDTSTART;VALUE=DATE:20261212\nDTEND;VALUE=DATE:20261214\nEND:VEVENT\n")))[0]);
is(join(' ', map { $_ // 'NULL' } @$f{qw(start_date scheduled_date due_date time_of_day scheduled_start is_fixed)}),
   '2026-12-12 2026-12-12 2026-12-13 NULL NULL 0', 'all-day two-day event (DTEND exclusive)');

($f, $notes) = $P->vevent_fields(($P->master_vevent($P->parse_ics("BEGIN:VEVENT\nUID:u5\nSUMMARY:Tea\nDTSTART;TZID=America/Vancouver:20261210T150000\nDTEND;TZID=America/Vancouver:20261210T151500\nRRULE:FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20270301T000000Z\nEXDATE;TZID=America/Vancouver:20261214T150000\nEND:VEVENT\n")))[0]);
is("$f->{is_recurring} $f->{recurrence_rule} $f->{due_date}", '1 FREQ=WEEKLY;BYDAY=MO,WE;UNTIL=20270301T000000Z 2027-03-01', 'RRULE kept, UNTIL -> due_date');
ok(grep(/EXDATE/, @$notes), 'EXDATE reported as not copied');
($f) = $P->vevent_fields(($P->master_vevent($P->parse_ics("BEGIN:VEVENT\nUID:u6\nSUMMARY:Daily\nDTSTART;TZID=America/Vancouver:20261210T070000\nRRULE:FREQ=DAILY\nEND:VEVENT\n")))[0]);
is("$f->{recurrence_rule} $f->{due_date}", 'FREQ=DAILY 2027-12-10', 'open-ended series: due one year out');
my @r = $P->map_rrule('FREQ=FORTNIGHTLY');
is($r[0], 0, 'unknown FREQ not mapped');

my ($ov_master, $ov) = $P->master_vevent($P->parse_ics("BEGIN:VEVENT\nUID:u7\nRECURRENCE-ID:20261211T070000Z\nDTSTART:20261211T080000Z\nEND:VEVENT\nBEGIN:VEVENT\nUID:u7\nSUMMARY:M\nDTSTART:20261210T070000Z\nRRULE:FREQ=DAILY\nEND:VEVENT\n"));
is("$ov_master->{SUMMARY}{value} $ov", 'M 1', 'master VEVENT chosen, override counted');

# create fields carry the binding (Shanta HK vs another user's HK)
my $cf = $P->create_fields($hk, { subject => 'x', start_date => '2026-12-10', due_date => '2026-12-10' },
    user_id => 178, uid => 'abc-123', today => '2026-12-08', now_utc => '2026-12-08 16:00:00');
is("$cf->{sitename} $cf->{user_id} $cf->{developer} $cf->{project_id} $cf->{project_code} $cf->{todo_type} $cf->{status}",
   'Shanta 178 Shanta 296 system appointment 1', "import into Shanta's HealthKitchen");
like($cf->{comments}, qr/\Anc_calendar:healthkitchen_shared_by_Shanta\nnc_kind:healthkitchen\n\[2026-12-08 nextcloud_sync\] Imported/, 'import tag + note in comments');
unlike($cf->{comments}, qr/hk_day_slot/, 'no day-slot tag on imported items');
$cf = $P->create_fields($pat, { subject => 'x' }, user_id => 999);
is("$cf->{sitename} $cf->{user_id} $cf->{developer} $cf->{project_id}", 'PatSite 999 pat 296', "another user's HealthKitchen -> their todo");

# ---- dedupe + no echo
my @objs = (
    { name => 'todo-2639.ics', etag => '"a"', uid => 'todo-2639@comserv' },
    { name => 'weird.ics',     etag => '"b"', uid => 'event-5@comserv' },
    { name => 'abc.ics',       etag => '"c"', uid => 'abc-123' },
    { name => 'def.ics',       etag => '"d2"', uid => 'def-456' },
    { name => 'new.ics',       etag => '"e"', uid => 'new-789' },
    { name => 'nouid.ics',     etag => '"f"', uid => '' },
);
my %map = (
    'abc-123'  => { source_id => 3001, etag => '"c"',  dav_href => '/x/abc.ics' },
    'def-456'  => { source_id => 3002, etag => '"d1"', dav_href => '/x/def.ics' },
    'gone-000' => { source_id => 3003, etag => '"g"',  dav_href => '/x/gone.ics' },
    'old-111'  => { source_id => 3004, etag => 'REMOTE-DELETED', dav_href => '/x/old.ics' },
);
my %act = map { ($_->{uid} || $_->{name}) => $_ } $P->plan_actions(\@objs, \%map);
is($act{'todo-2639@comserv'}{action}, 'skip_ours', 'our pushed todo-N object is never imported (no echo)');
is($act{'event-5@comserv'}{action}, 'skip_ours', '@comserv UID skipped even under another name');
is($act{'abc-123'}{action}, 'unchanged', 'already mapped, same etag -> skipped (dedupe)');
is("$act{'def-456'}{action} $act{'def-456'}{todo_id}", 'changed 3002', 'mapped, new etag -> update the same todo');
is($act{'new-789'}{action}, 'new', 'unmapped -> import');
is($act{'nouid.ics'}{action}, 'bad', 'no UID -> skipped');
is("$act{'gone-000'}{action} $act{'gone-000'}{todo_id}", 'remote_deleted 3003', 'mapped object gone -> comment, not delete');
ok(!$act{'old-111'}, 'already marked deleted -> not reported again');
my ($long) = $P->plan_actions([{ name => 'l.ics', etag => 'x', uid => 'x' x 101 }], {});
is($long->{action}, 'bad', 'UID longer than the map column is refused');

# ---- push side: pulled object is canonical, never re-pushed as todo-N
require Comserv::Util::NextcloudCalDAV;
ok(Comserv::Util::NextcloudCalDAV->can('pulled_rows'), 'push knows pulled rows');
is(Comserv::Util::NextcloudCalDAV->resource_name('abc-123'), undef, 'foreign UID never maps to a todo-N resource name');

done_testing;
