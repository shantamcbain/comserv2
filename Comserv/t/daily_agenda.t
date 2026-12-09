#!/usr/bin/env perl
# Daily agenda builder: personal/HealthKitchen first, then up to 4
# worktree/project work groups, then data entry. Also covers send-time
# parsing and the 90-minute window (no SMTP in this file).
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DateTime;

use_ok('Comserv::Util::DailyAgenda');
my $A = 'Comserv::Util::DailyAgenda';

# --- classification ---------------------------------------------------------
ok($A->is_personal_or_hk({ is_personal => 1, subject => 'Dentist' }), 'personal flag');
ok($A->is_personal_or_hk({ hk_slot => 'lunch', subject => 'Lunch' }), 'HealthKitchen slot counts as personal/HK');
ok($A->is_personal_or_hk({ is_personal => 1, hk_slot => 'first_drink', priority => 6 }),
    'HK + data-entry priority still classified as personal/HK');
ok(!$A->is_personal_or_hk({ subject => 'Fix API', priority => 2 }), 'plain work is not personal');

ok($A->is_data_entry_item({ priority => 6, subject => 'Enter invoices' }), 'P6 is data entry');
ok($A->is_data_entry_item({ priority => 7 }), 'P7 is data entry');
ok(!$A->is_data_entry_item({ priority => 5 }), 'P5 is not data entry');
ok(!$A->is_data_entry_item({ priority => 1, is_blocking => 1 }), 'blocker is not data entry');

ok($A->is_work_item({ priority => 1, is_blocking => 1 }), 'P1 blocking is work');
ok($A->is_work_item({ priority => 3 }), 'P3 is work');
ok($A->is_work_item({ priority => 5 }), 'P5 is work');
ok($A->is_work_item({ priority => 0 }), 'priority 0 is treated as work');
ok($A->is_work_item({ is_blocking => 1, priority => 8 }), 'is_blocking is work even at P8');
ok(!$A->is_work_item({ priority => 8 }), 'P8 someday is not work');
ok(!$A->is_work_item({ priority => 10 }), 'P10 recurring is not work');

# --- grouping order and cap of 4 -------------------------------------------
{
    my @items = (
        { record_id => 1, subject => 'Morning beverage', is_personal => 1, hk_slot => 'first_drink',
          time_lbl => '05:00-07:00', sitename => 'CSC', url => '/todo/details?record_id=1' },
        { record_id => 2, subject => 'Dentist', is_personal => 1, todo_type => 'appointment',
          time_lbl => '11:00-12:00', sitename => 'CSC' },
        # Work across 5 worktrees/projects; first-seen order, cap 4.
        { record_id => 10, subject => 'Blocker on aisystem', is_blocking => 1, priority => 1,
          worktree => 'aisystem', project_name => 'AI System', project_id => 280, sitename => 'CSC' },
        { record_id => 11, subject => 'Follow-up aisystem', priority => 2,
          worktree => 'aisystem', project_name => 'AI System', project_id => 280, sitename => 'CSC' },
        { record_id => 12, subject => 'Helpdesk ticket flow', priority => 2,
          worktree => 'helpdesk', project_name => 'HelpDesk', project_id => 9, sitename => 'CSC' },
        { record_id => 13, subject => 'Schema compare fix', priority => 3,
          worktree => 'schema', project_name => 'Schema', project_id => 5, sitename => 'CSC' },
        { record_id => 14, subject => 'Planning filter', priority => 3,
          worktree => 'planning', project_name => 'Planning System', project_id => 138, sitename => 'CSC' },
        { record_id => 15, subject => 'Encyclopedia page', priority => 2,
          worktree => 'ency', project_name => 'Encyclopedia', project_id => 47, sitename => 'CSC' },
        # Data entry last in the source list (as my_day would sort by time);
        # must still appear in the data-entry section, not a work group.
        { record_id => 20, subject => 'Enter yesterday receipts', priority => 6,
          project_name => 'Accounting', sitename => 'CSC' },
        { record_id => 21, subject => 'Verify pantry counts', priority => 7,
          project_name => 'HealthKitchen', sitename => 'Shanta' },
        # Someday / recurring: omitted from all three sections.
        { record_id => 30, subject => 'Someday rewrite', priority => 8, sitename => 'CSC' },
        { record_id => 31, subject => 'Daily standup residual', priority => 10, sitename => 'CSC' },
    );

    my $ag = $A->build(\@items, no_enrich => 1, worktree_map => {});
    is(scalar @{ $ag->{personal} }, 2, 'two personal/HK items');
    is($ag->{personal}[0]{subject}, 'Morning beverage', 'HK item first among personal (input order)');
    is($ag->{personal}[1]{subject}, 'Dentist', 'appointment follows HK in personal section');

    is(scalar @{ $ag->{work_groups} }, 4, 'work groups capped at 4');
    is($ag->{work_overflow_groups}, 1, 'fifth work group counted as overflow');
    is_deeply([ map { $_->{label} } @{ $ag->{work_groups} } ],
        [qw(aisystem helpdesk schema planning)],
        'work groups keep first-seen order: aisystem, helpdesk, schema, planning');
    is(scalar @{ $ag->{work_groups}[0]{items} }, 2, 'aisystem group keeps both of its items');
    is($ag->{work_groups}[0]{items}[0]{subject}, 'Blocker on aisystem', 'first aisystem item is the blocker');
    ok(!grep({ $_->{label} eq 'ency' } @{ $ag->{work_groups} }), 'ency (5th group) is not in the capped list');

    is(scalar @{ $ag->{data_entry} }, 2, 'two data-entry items');
    is($ag->{data_entry}[0]{subject}, 'Enter yesterday receipts', 'P6 first in data entry');
    is($ag->{data_entry}[1]{subject}, 'Verify pantry counts', 'P7 follows in data entry');

    my $text = $A->render_text($ag, date_label => 'Tuesday, December 01, 2026');
    like($text, qr/Personal and HealthKitchen/, 'text has personal section heading');
    like($text, qr/Morning beverage/, 'text includes HK item');
    like($text, qr/Priority and blocking work/, 'text has work section heading');
    like($text, qr/aisystem:/, 'text names first work group');
    like($text, qr/1 more work group not shown/, 'text mentions overflow cap');
    unlike($text, qr/Encyclopedia page/, 'overflow work item is not in the text body');
    like($text, qr/Data entry/, 'text has data-entry heading');
    like($text, qr/Enter yesterday receipts/, 'text includes data-entry item');
    unlike($text, qr/Someday rewrite/, 'P8 omitted from text');
    unlike($text, qr/Daily standup residual/, 'P10 omitted from text');
    like($text, qr{http://workstation\.local:3001/planning/daily}, 'daily planning workstation link');
    like($text, qr{http://172\.30\.131\.126:3001/planning/daily}, 'daily planning IP link');
    like($text, qr{http://workstation\.local:4006/planning/my_day}, 'my day workstation link');
    like($text, qr{http://172\.30\.131\.126:4006/planning/my_day}, 'my day IP link');

    my $html = $A->render_html($ag, date_label => 'Tuesday, December 01, 2026');
    like($html, qr/<h2[^>]*>Personal and HealthKitchen<\/h2>/, 'html personal heading');
    like($html, qr/Morning beverage/, 'html includes HK item');
    like($html, qr/<h2[^>]*>Priority and blocking work<\/h2>/, 'html work heading');
    like($html, qr/<h3[^>]*>aisystem<\/h3>/, 'html work group heading');
    like($html, qr/1 more work group not shown/, 'html mentions overflow');
    like($html, qr/<h2[^>]*>Data entry<\/h2>/, 'html data-entry heading');
    unlike($html, qr/Someday rewrite/, 'P8 omitted from html');
    # Section order: personal, then work, then data entry.
    my $p = index($html, 'Personal and HealthKitchen');
    my $w = index($html, 'Priority and blocking work');
    my $d = index($html, 'Data entry');
    ok($p >= 0 && $w > $p && $d > $w, 'html section order is personal, work, data entry');
}

# Full form (todo 2992): My day and the email share one agenda with nothing
# dropped: no 4-group cap and P8+ kept in `other`.
{
    my @items = (
        (map { +{ record_id => 100 + $_, subject => "Work $_", priority => 2,
                  worktree => "wt$_", sitename => 'CSC' } } 1 .. 6),
        { record_id => 200, subject => 'Someday rewrite', priority => 8, sitename => 'CSC' },
        { record_id => 201, subject => 'Daily standup residual', priority => 10, sitename => 'CSC' },
        { record_id => 202, subject => 'Enter receipts', priority => 6, sitename => 'CSC' },
    );
    my $short = $A->build([ map { +{%$_} } @items ], no_enrich => 1, worktree_map => {});
    is(scalar @{ $short->{work_groups} }, 4, 'short form still caps at 4 groups');
    is(scalar @{ $short->{other} }, 0, 'short form leaves other empty');
    ok(!$short->{full}, 'short form is not flagged full');

    my $full = $A->build([ map { +{%$_} } @items ], no_enrich => 1, worktree_map => {}, full => 1);
    is(scalar @{ $full->{work_groups} }, 6, 'full form keeps all 6 work groups');
    is($full->{work_overflow_groups}, 0, 'full form has no overflow');
    is(scalar @{ $full->{other} }, 2, 'full form keeps the P8 and P10 items in other');
    is(scalar @{ $full->{data_entry} }, 1, 'full form keeps data entry');
    ok($full->{full}, 'full form is flagged');

    my $n = 0;
    $n += @{ $full->{personal} } + @{ $full->{data_entry} } + @{ $full->{other} };
    $n += @{ $_->{items} } for @{ $full->{work_groups} };
    is($n, scalar @items, 'full form accounts for every input item (nothing dropped)');

    my $text = $A->render_text($full, date_label => 'Wednesday, December 09, 2026');
    like($text, qr/Other \(P8 and lower\)/, 'full text has the other section');
    like($text, qr/Someday rewrite/, 'full text lists the P8 item');
    like($text, qr/Work 6/, 'full text lists the sixth group item');
    unlike($text, qr/more work group/, 'full text has no overflow note');
    my $html = $A->render_html($full, date_label => 'Wednesday, December 09, 2026');
    like($html, qr/<h2[^>]*>Other \(P8 and lower\)<\/h2>/, 'full html has the other heading');
    like($html, qr/Daily standup residual/, 'full html lists the P10 item');

    # The short render is unchanged: no other section.
    unlike($A->render_text($short), qr/Other \(P8/, 'short text has no other section');
}

# Group by project name when no worktree is set.
{
    my $ag = $A->build([
        { subject => 'A', priority => 2, project_name => 'Planning System', project_id => 138 },
        { subject => 'B', priority => 2, project_name => 'Planning System', project_id => 138 },
        { subject => 'C', priority => 1, is_blocking => 1, project_name => 'HelpDesk', project_id => 9 },
    ], no_enrich => 1, worktree_map => {});
    is(scalar @{ $ag->{work_groups} }, 2, 'two project groups when worktree missing');
    is($ag->{work_groups}[0]{label}, 'Planning System', 'first group is first-seen project');
    is($ag->{work_groups}[1]{label}, 'HelpDesk', 'second group is HelpDesk');
    is($ag->{work_overflow_groups}, 0, 'no overflow under the cap');
}

# Enrichment fills worktree from a project_id map (no schema).
{
    my $ag = $A->build([
        { subject => 'X', priority => 2, project_id => 280 },
        { subject => 'Y', priority => 2, project_id => 138 },
    ], worktree_map => { 280 => 'aisystem', 138 => 'planning' });
    is($ag->{work_groups}[0]{label}, 'aisystem', 'enrichment maps project 280 to aisystem');
    is($ag->{work_groups}[1]{label}, 'planning', 'enrichment maps project 138 to planning');
    is($ag->{work_groups}[0]{items}[0]{worktree}, 'aisystem', 'item itself is stamped with worktree');
}

# --- send time, window, subject --------------------------------------------
is($A->parse_hm('5:15'),  '05:15', 'parse 5:15');
is($A->parse_hm('05:15'), '05:15', 'parse 05:15');
is($A->parse_hm('off'),   undef,   'parse off');
is($A->parse_hm('25:00'), undef,   'reject invalid hour');
is($A->hm_to_minutes('05:15'), 5 * 60 + 15, '05:15 in minutes');

is($A->send_hm_for_user({ username => 'shanta' }), '05:15', 'Shanta defaults to 05:15');
is($A->send_hm_for_user({ username => 'shanta' }, pref => '06:00'), '06:00', 'pref overrides Shanta default');
ok(!defined $A->send_hm_for_user({ username => 'shanta' }, pref => 'off'), 'off disables even Shanta');
ok(!defined $A->send_hm_for_user({ username => 'alice' }), 'other users have no default send time');
is($A->send_hm_for_user({ username => 'alice' }, pref => '07:30'), '07:30', 'other users opt in via pref');

my $at_515 = DateTime->new(year => 2026, month => 12, day => 1, hour => 5, minute => 15,
    time_zone => 'America/Vancouver');
ok($A->in_send_window('05:15', $at_515), 'window open at send time');
ok($A->in_send_window('05:15', $at_515->clone->add(minutes => 89)), 'window still open at +89 min (06:44)');
ok(!$A->in_send_window('05:15', $at_515->clone->add(minutes => 90)), 'window closed at +90 min (06:45)');
ok(!$A->in_send_window('05:15', $at_515->clone->subtract(minutes => 1)), 'window closed one minute before');
ok(!$A->in_send_window('05:15', DateTime->new(year => 2026, month => 12, day => 1, hour => 8, minute => 53,
    time_zone => 'America/Vancouver')), '08:53 is outside the morning window');

like($A->subject_for('2026-12-01'), qr/Your Comserv agenda — Tuesday, December 01, 2026/,
    'subject has the weekday date');
like($A->subject_for('2026-12-01', test => 1), qr/^\[TEST\] Your Comserv agenda/,
    'test subject is prefixed');


# --- sent-today marker, claim and retry (no real DB, no SMTP) ----------------
{
    package MockRow;
    sub new { my ($c, $s, %a) = @_; bless { %a, store => $s }, $c }
    sub decoded_value { $_[0]{store}{value} }
    sub set_encoded_value { $_[0]{store}{value} = $_[1] }
    sub update { 1 }
    sub delete { delete $_[0]{store}{value}; delete $_[0]{store}{row}; 1 }
    package MockRS;
    sub new { bless { store => {} }, shift }
    sub search { my $s = shift; MockRS::One->new($s->{store}) }
    sub create {
        my ($s, $cols) = @_;
        die "duplicate user_preferences\n" if $s->{store}{row};
        $s->{store}{row} = 1;
        if (defined $cols->{pref_value}) {
            require JSON::PP;
            $s->{store}{value} = JSON::PP::decode_json($cols->{pref_value});
        }
        return MockRow->new($s->{store});
    }
    sub find_or_create { my $s = shift; $s->{store}{row} ||= 1; MockRow->new($s->{store}) }
    package MockRS::One;
    sub new { bless { store => $_[1] }, $_[0] }
    sub first { my $s = shift; exists $s->{store}{value} ? MockRow->new($s->{store}) : undef }
    package MockSchema;
    sub new { bless { rs => MockRS->new }, shift }
    sub resultset { $_[0]{rs} }
}

require File::Temp;
my $tmp = File::Temp::tempdir(CLEANUP => 1);
local $ENV{COMSERV_STATE_DIR} = $tmp;   # file store goes to a temp dir, never ~/.comserv
{
    my $schema = MockSchema->new;
    ok(!$A->already_sent(7, '2026-12-02', schema => $schema), 'nothing sent yet');
    ok($A->claim_send(7, '2026-12-02', schema => $schema) >= 2, 'claim written to DB and file stores');
    ok(!$A->claim_send(7, '2026-12-02', schema => $schema), 'a second claim loses; it does not overwrite');
    ok($A->already_sent(7, '2026-12-02', schema => $schema), 'a fresh claim blocks a second tick');
    $A->release_claim(7, '2026-12-02', schema => $schema);
    ok(!$A->already_sent(7, '2026-12-02', schema => $schema), 'released claim lets the next tick retry');
    $A->mark_sent(7, '2026-12-02', schema => $schema);
    ok($A->already_sent(7, '2026-12-02', schema => $schema), 'sent marker blocks the rest of the day');
    ok($A->already_sent(7, '2026-12-02'), 'file marker alone also blocks (no schema)');
    ok(!$A->already_sent(7, '2026-12-03', schema => $schema), 'next day is a new day');
    $schema->resultset->{store}{value} = { date => '2026-12-02', state => 'claimed', ts => time - 3600 };
    ok(!$A->already_sent(9, '2026-12-02', schema => $schema), 'a stale claim (crashed send) is ignored');
}

# --- maybe_run end to end with a fake send ----------------------------------
{
    package MockC;
    sub new { bless { schema => $_[1] }, $_[0] }
    sub model { $_[0]{schema} }
    package main;
    my $schema = MockSchema->new;
    my $c = MockC->new($schema);
    my $user  = { user_id => 21, username => 'shanta', email => 'shanta@example.invalid' };
    my $in    = DateTime->new(year => 2026, month => 12, day => 2, hour => 5, minute => 20, time_zone => 'America/Vancouver');
    my $late  = DateTime->new(year => 2026, month => 12, day => 2, hour => 8, minute => 0,  time_zone => 'America/Vancouver');
    my @calls;
    my $ok = 1;
    no warnings qw(redefine once);
    local *Comserv::Util::DailyAgenda::send_agenda = sub {
        my ($class, $cc, %o) = @_;
        push @calls, \%o;
        return $ok ? { ok => 1, to => 'x@example.invalid', subject => 's' }
                   : { ok => 0, error => 'smtp down', to => 'x@example.invalid' };
    };
    local *Comserv::Util::DailyAgenda::_log = sub { 1 };
    my %run = (force_primary => 1, users => [$user], now => $in);

    $ok = 0;
    my $r = $A->maybe_run($c, %run);
    is(scalar @calls, 1, 'in window: tried to send');
    ok(!@{ $r->{sent} }, 'SMTP failure: nothing sent');
    $r = $A->maybe_run($c, %run);
    is(scalar @calls, 2, 'failure released the claim, so the next tick retries');

    $ok = 1;
    $r = $A->maybe_run($c, %run);
    is(scalar @calls, 3, 'retry sends');
    is(scalar @{ $r->{sent} }, 1, 'sent once');
    ok($calls[2]{no_mark}, 'maybe_run owns the marker, not send_agenda');
    $r = $A->maybe_run($c, %run);
    is(scalar @calls, 3, 'already sent today: no second email');
    like($r->{not_sent}[0]{reason}, qr/already sent/, 'reason reported');

    my $s2 = MockSchema->new;
    my $c2 = MockC->new($s2);
    my $n = @calls;
    $A->maybe_run($c2, %run, now => $late, users => [{ %$user, user_id => 22 }]);
    is(scalar @calls, $n, 'outside the 05:15-06:45 window: not sent');
}

done_testing;
