#!/usr/bin/env perl
# Todo #2892: pure (no network, no DB) checks for the one-way CalDAV push.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use_ok('Comserv::Util::NextcloudCalDAV');
my $C = 'Comserv::Util::NextcloudCalDAV';

is($C->resource_name('todo-2989@comserv'), 'todo-2989.ics', 'todo resource name');
is($C->resource_name('event-12@comserv'), 'event-12.ics', 'event resource name');
ok(!defined $C->resource_name('../evil@comserv'), 'path tricks are refused');
ok(!defined $C->resource_name('todo-1@other'), 'foreign uid refused');

ok($C->is_sync_item({ todo_type => 'appointment' }), 'appointment synced');
ok($C->is_sync_item({ todo_type => 'meeting' }), 'meeting synced');
ok($C->is_sync_item({ todo_type => 'task', is_fixed => 1 }), 'fixed item synced');
ok($C->is_sync_item({ todo_type => 'task', summary => 'Lumby Yard Visit' }), 'yard visit synced');
ok(!$C->is_sync_item({ todo_type => 'task', summary => 'Fix bug' }), 'plain task not synced');

my $ics = $C->ics_for({ uid => 'todo-2989@comserv', summary => 'Whitevalley appt', todo_type => 'appointment',
    start_dt => '2027-01-06 09:00:00', end_dt => '2027-01-06 10:00:00', offsets => [] }, '2026-12-08 14:00:00');
like($ics, qr/DTSTART;TZID=America\/Vancouver:20270106T090000\r\n/, 'local time keeps 09:00 with TZID');
like($ics, qr/DTEND;TZID=America\/Vancouver:20270106T100000\r\n/, 'end 10:00 with TZID');
like($ics, qr/BEGIN:VTIMEZONE\r\nTZID:America\/Vancouver/, 'VTIMEZONE present');
like($ics, qr/UID:todo-2989\@comserv\r\n/, 'stable uid');
unlike($ics, qr/METHOD:/, 'no METHOD in a CalDAV object');
unlike($ics, qr/REFRESH-INTERVAL|X-PUBLISHED-TTL/, 'no subscription hints');
unlike($ics, qr/DT(?:START|END):\d{8}T\d{6}Z/, 'no local time labelled Z');
like($ics, qr/DTSTAMP:20261208T140000Z/, 'DTSTAMP is UTC');
is($ics, $C->ics_for({ uid => 'todo-2989@comserv', summary => 'Whitevalley appt', todo_type => 'appointment',
    start_dt => '2027-01-06 09:00:00', end_dt => '2027-01-06 10:00:00', offsets => [] }, '2026-12-08 14:00:00'),
    'same input gives the same bytes (stable content hash)');

my $ad = $C->ics_for({ uid => 'event-5@comserv', summary => 'Field day', location => 'Lumby, BC',
    start_date => '2027-05-01', end_date => '2027-05-02', offsets => [] }, '2026-12-08 14:00:00');
like($ad, qr/DTSTART;VALUE=DATE:20270501\r\nDTEND;VALUE=DATE:20270502\r\n/, 'all-day event');
like($ad, qr/LOCATION:Lumby\\, BC\r\n/, 'location escaped');
unlike($ad, qr/VTIMEZONE/, 'no VTIMEZONE when nothing is timed');

# Recurrence: one VEVENT per todo carrying the RRULE that matches Comserv's
# recurrence_rule (comserv words such as "daily", or an RFC value "FREQ=DAILY").
{
    package FakeTodo;
    sub new { bless { %{ $_[1] } }, $_[0] }
    sub get_column { $_[0]{ $_[1] } }
}
my $CF = 'Comserv::Util::CalendarFeed';
for my $c ([ 'daily', 'FREQ=DAILY' ], [ 'FREQ=DAILY', 'FREQ=DAILY' ], [ 'weekdays', 'FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR' ],
           [ 'weekly', 'FREQ=WEEKLY' ], [ 'biweekly', 'FREQ=WEEKLY;INTERVAL=2' ], [ 'monthly', 'FREQ=MONTHLY' ],
           [ 'yearly', 'FREQ=YEARLY' ], [ 'FREQ=WEEKLY;BYDAY=WE', 'FREQ=WEEKLY;BYDAY=WE' ]) {
    my $t = FakeTodo->new({ is_recurring => 1, recurrence_rule => $c->[0] });
    is($CF->_event_rrule($t), $c->[1], "recurrence_rule '$c->[0]' maps to $c->[1]");
}
ok(!defined $CF->_event_rrule(FakeTodo->new({ is_recurring => 0, recurrence_rule => 'daily' })),
    'non-recurring todo gets no RRULE');
ok(!defined $CF->_event_rrule(FakeTodo->new({ is_recurring => 1, recurrence_rule => undef })),
    'recurring flag without a rule gets no RRULE');
for my $rule ('daily', 'FREQ=DAILY') {
    my $rr = $CF->_event_rrule(FakeTodo->new({ is_recurring => 1, recurrence_rule => $rule }));
    my $ics = $C->ics_for({ uid => 'todo-2522@comserv', summary => 'Morning Break', rrule => $rr,
        start_dt => '2026-09-29 10:00:00', end_dt => '2026-09-29 10:15:00', offsets => [] }, '2026-12-08 14:00:00');
    is(() = $ics =~ /BEGIN:VEVENT/g, 1, "one VEVENT for a recurring todo ($rule)");
    is(() = $ics =~ /^RRULE:FREQ=DAILY\r$/mg, 1, "one RRULE:FREQ=DAILY line ($rule)");
    like($ics, qr/DTSTART;TZID=America\/Vancouver:20260929T100000\r\n/, 'series starts at its stored time with TZID');
}

# Routine meals / breaks / HealthKitchen -> HealthKitchen calendar; everything
# else (including a one-off food task) stays on Personal. Field values mirror
# the DB rows of Dec 8 2026.
{
    my @routine = (
        [ '2522 Morning Break',   { summary => "\x{2615} Morning Break", is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 1, comments => '' } ],
        [ '2523 Lunch',           { summary => "\x{1F957} Lunch", is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 1, comments => '' } ],
        [ '2524 Afternoon Break', { summary => "\x{2615} Afternoon Break", is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 1, comments => '' } ],
        [ '2638 Morning beverage',{ summary => 'Morning beverage', is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 296, comments => 'hk_day_slot:first_drink' } ],
        [ '2639 Breakfast',       { summary => 'Breakfast', is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 296, comments => 'hk_day_slot:breakfast' } ],
        [ '2640 10:00 plate',     { summary => '10:00 plate', is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 296, comments => 'hk_day_slot:plate_1000' } ],
        [ '2641 17:00 plate',     { summary => '17:00 plate', is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 296, comments => 'hk_day_slot:plate_1700' } ],
        [ '2642 Happy hour',      { summary => 'Happy hour', is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 296, comments => 'hk_day_slot:happy_hour' } ],
        [ '2660 HK meal plan',    { summary => 'HealthKitchen: Create a meal plan for a specific meal (reusable)', is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 300, comments => '' } ],
    );
    for my $c (@routine) { ok($C->is_routine_meal($c->[1]), "routine meal: $c->[0]"); }
    my @personal = (
        [ '2989 Whitevalley appointment', { summary => 'Whitevalley appt: Jennifer Pinsonneault', is_recurring => 0, project_id => 1 } ],
        [ 'one-off roast from freezer',   { summary => 'Take the roast out of the freezer', is_recurring => 0, project_id => 296 } ],
        [ '2649 weekly carving class',    { summary => 'Monashee Arts Council: Woodcarving', is_recurring => 1, rrule => 'FREQ=WEEKLY;BYDAY=WE', project_id => 1 } ],
        [ 'daily standup is not a meal',  { summary => 'Daily standup', is_recurring => 1, rrule => 'FREQ=DAILY', project_id => 1 } ],
    );
    for my $c (@personal) { ok(!$C->is_routine_meal($c->[1]), "stays on Personal: $c->[0]"); }
    local $ENV{COMSERV_NEXTCLOUD_MEALS_CALENDAR};
    delete $ENV{COMSERV_NEXTCLOUD_MEALS_CALENDAR};
    is($C->meals_calendar, 'healthkitchen_shared_by_Shanta', 'meals calendar defaults to the HealthKitchen share');
    $ENV{COMSERV_NEXTCLOUD_MEALS_CALENDAR} = 'none';
    ok(!defined $C->meals_calendar, 'COMSERV_NEXTCLOUD_MEALS_CALENDAR=none turns it off');
    $ENV{COMSERV_NEXTCLOUD_MEALS_CALENDAR} = '../x';
    ok(!defined $C->meals_calendar, 'path tricks refused');
}

# Agenda time: time_of_day wins, on the item's own date; duration from scheduled_start/end.
{
    my %e = (uid => 'todo-2639@comserv', time_of_day => '10:00:00',
             start_dt => '2026-10-29 07:00:00', end_dt => '2026-10-29 08:00:00');
    ok($C->apply_agenda_time(\%e), 'time_of_day applied');
    is($e{start_dt}, '2026-10-29 10:00:00', 'Breakfast uses time_of_day 10:00 on series date');
    is($e{end_dt},   '2026-10-29 11:00:00', 'Breakfast keeps 1h duration');
}
{
    my %e = (uid => 'todo-2642@comserv', time_of_day => '17:00:00',
             start_dt => '2026-10-29 19:00:00', end_dt => '2026-10-29 20:00:00');
    $C->apply_agenda_time(\%e);
    is($e{start_dt}, '2026-10-29 17:00:00', 'Happy hour uses time_of_day 17:00');
    is($e{end_dt},   '2026-10-29 18:00:00', 'Happy hour keeps 1h duration');
}
{
    my %e = (uid => 'todo-1@comserv', time_of_day => '',
             start_dt => '2026-12-08 09:00:00', end_dt => '2026-12-08 09:30:00');
    ok(!$C->apply_agenda_time(\%e), 'empty time_of_day -> no change');
    is($e{start_dt}, '2026-12-08 09:00:00', 'falls back to scheduled_start');
    is($e{end_dt},   '2026-12-08 09:30:00', 'fallback keeps scheduled_end');
}
{
    my %e = (uid => 'todo-2@comserv', time_of_day => '14:15',
             start_dt => '2026-12-08 13:00:00', end_dt => '2026-12-08 14:30:00');
    $C->apply_agenda_time(\%e);
    is("$e{start_dt}|$e{end_dt}", '2026-12-08 14:15:00|2026-12-08 15:45:00', 'HH:MM time_of_day, 90 min duration kept');
}
{
    my %e = (uid => 'todo-3@comserv', time_of_day => '08:00:00', start_date => '2026-12-08', end_date => '2026-12-09');
    $C->apply_agenda_time(\%e);
    is("$e{start_dt}|$e{end_dt}", '2026-12-08 08:00:00|2026-12-08 09:00:00', 'all-day with time_of_day becomes timed 1h');
    ok(!exists $e{start_date}, 'all-day date fields dropped');
}
{
    my %e = (uid => 'todo-4@comserv', time_of_day => '23:30:00',
             start_dt => '2026-12-08 10:00:00', end_dt => '2026-12-08 11:00:00');
    $C->apply_agenda_time(\%e);
    is("$e{start_dt}|$e{end_dt}", '2026-12-08 23:30:00|2026-12-09 00:30:00', 'duration crossing midnight kept');
}

# ---- link back to the todo (Dec 9 2026): URL property + first DESCRIPTION line
{
    my $NC = 'Comserv::Util::NextcloudCalDAV';
    local $ENV{COMSERV_PUBLIC_BASE_URL};
    delete $ENV{COMSERV_PUBLIC_BASE_URL};
    is($NC->public_base_url, 'https://computersystemconsulting.ca', 'default public base URL');
    is($NC->todo_link(2989), 'https://computersystemconsulting.ca/todo/details?record_id=2989', 'todo link');
    $ENV{COMSERV_PUBLIC_BASE_URL} = 'http://workstation.local:3001/';
    is($NC->todo_link(5), 'http://workstation.local:3001/todo/details?record_id=5', 'env overrides base URL, trailing slash dropped');
    $ENV{COMSERV_PUBLIC_BASE_URL} = 'javascript:alert(1)';
    is($NC->public_base_url, 'https://computersystemconsulting.ca', 'invalid env ignored');
    delete $ENV{COMSERV_PUBLIC_BASE_URL};
    ok(!defined $NC->todo_link('abc'), 'non-numeric id -> no link');

    my $e = { uid => 'todo-2989@comserv', summary => 'Dentist', start_date => '2026-12-10', description => "Bring card\nSecond line" };
    $NC->add_todo_link($e, 2989);
    is($e->{url}, 'https://computersystemconsulting.ca/todo/details?record_id=2989', 'URL field set');
    is($e->{description}, "Open in Comserv: https://computersystemconsulting.ca/todo/details?record_id=2989\n\nBring card\nSecond line",
        'description: link line, blank line, existing text');
    my $again = $e->{description};
    $NC->add_todo_link($e, 2989);
    is($e->{description}, $again, 'not duplicated on a second pass');
    my $empty = { uid => 'todo-1@comserv', summary => 'x', start_date => '2026-12-10' };
    $NC->add_todo_link($empty, 1);
    is($empty->{description}, 'Open in Comserv: https://computersystemconsulting.ca/todo/details?record_id=1', 'empty description -> just the link line');

    my $ics = $NC->ics_for($e, '2026-12-09 00:00:00');
    (my $flat = $ics) =~ s/\r\n //g;
    like($flat, qr/^URL:https:\/\/computersystemconsulting\.ca\/todo\/details\?record_id=2989\r$/m, 'ICS has URL property');
    like($flat, qr/^DESCRIPTION:Open in Comserv: https:\/\/computersystemconsulting\.ca\/todo\/details\?record_id=2989\\n\\nBring card\\nSecond line\r$/m,
        'ICS DESCRIPTION starts with the link line');
    is(scalar(() = $flat =~ /Open in Comserv:/g), 1, 'link line appears once in the ICS');
}

done_testing;
