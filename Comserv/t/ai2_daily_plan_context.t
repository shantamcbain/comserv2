#!/usr/bin/env perl
# Unit tests for Comserv::Model::AI2::DailyPlanContext (todo #2840 phase 1).
# No live database, no :4006. The builder ignores any client-supplied todo list.
use strict;
use warnings;
use Test::More;
use Data::Dumper;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Comserv::Model::AI2::DailyPlanContext;

my $M = 'Comserv::Model::AI2::DailyPlanContext';

my $user = { user_id => 178, username => 'Shanta', roles => ['admin'] };

sub mine {
    return { user_id => 178, developer => 'Shanta', username_of_poster => 'Shanta', owner => 'Shanta', %{ $_[0] } };
}

# ---- date parse ----
is $M->parse_date('2026-11-27', '2026-01-01'), '2026-11-27', 'parse_date accepts YYYY-MM-DD';
is $M->parse_date('  2026-11-27  ', '2026-01-01'), '2026-11-27', 'parse_date trims whitespace';
is $M->parse_date(undef, '2026-11-27'), '2026-11-27', 'parse_date undef falls back to today';
is $M->parse_date('', '2026-11-27'), '2026-11-27', 'parse_date empty falls back to today';
is $M->parse_date('tomorrow', '2026-11-27'), '2026-11-27', 'parse_date rejects non-dates';
is $M->parse_date('2026-13-01', '2026-11-27'), '2026-11-27', 'parse_date rejects month 13';
is $M->parse_date('2026-02-31', '2026-11-27'), '2026-11-27', 'parse_date rejects 31 Feb';
is $M->parse_date('2026/11/27', '2026-11-27'), '2026-11-27', 'parse_date rejects slashes';

# ---- sites deduped ----
is_deeply $M->dedupe_sites(['CSC', 'CSC', 'csc', ' Shanta ', 'none', 'none', '', undef, 'Forager']),
    ['CSC', 'Shanta', 'Forager'],
    'dedupe_sites drops duplicates, none, blanks; first spelling wins';

# Fallback collector: two role rows for the same site plus 'none'
{
    my $schema = _fake_schema(
        roles => [
            { site_id => 1 }, { site_id => 1 }, { site_id => 7 }, { site_id => 8 },
        ],
        sites => { 1 => 'CSC', 7 => 'none', 8 => 'Shanta' },
    );
    my $raw = $M->role_sitenames($schema, 178);
    is_deeply $raw, ['CSC', 'CSC', 'none', 'Shanta'], 'role_sitenames keeps raw duplicates';
    is_deeply $M->dedupe_sites($raw), ['CSC', 'Shanta'], 'fallback sites deduplicated, none dropped';
}

# feed_sites path also goes through dedupe (mocked to return duplicates)
{
    require Comserv::Util::CalendarFeed;
    no warnings qw(redefine once);
    local *Comserv::Util::CalendarFeed::feed_sites = sub { ['CSC', 'csc', 'none', ' Shanta ', 'CSC'] };
    ok $M->can_use_feed_sites, 'CalendarFeed::feed_sites is present in aisystem';
    my $sites = $M->sites_for_user('unused-schema', { user_id => 178, username => 'Shanta', roles => ['admin'] });
    is_deeply $sites, ['CSC', 'Shanta'], 'sites_for_user via feed_sites is deduplicated';
}

# ---- classify ----
is $M->classify_item(mine({ start_date => '2026-11-27', subject => 'a', status => 1 }), '2026-11-27'), 'today',
    'classify: start_date today';
is $M->classify_item(mine({ due_date => '2026-11-27', subject => 'b', status => 1 }), '2026-11-27'), 'today',
    'classify: due today when no start';
is $M->classify_item(mine({ start_date => '2026-11-20', due_date => '2026-11-27', subject => 'c', status => 1 }), '2026-11-27'), 'overdue',
    'classify: start before date is overdue even if due is today';
is $M->classify_item(mine({ due_date => '2026-11-20', subject => 'd', status => 1 }), '2026-11-27'), 'overdue',
    'classify: due before date, no start, is overdue';
is $M->classify_item(mine({ start_date => '2026-11-28', subject => 'e', status => 1 }), '2026-11-27'), undef,
    'classify: future start is omitted';
is $M->classify_item(mine({ subject => 'f', status => 1 }), '2026-11-27'), undef,
    'classify: undated open todo is omitted';
is $M->classify_item(mine({ start_date => '2026-11-20', subject => 'g', status => 3 }), '2026-11-27'), undef,
    'classify: done todo is omitted';
is $M->classify_item(mine({ subject => 'h', status => 1, matches_date => 1 }), '2026-11-27'), 'today',
    'classify: recurring match is today';

# ---- client todos ignored ----
my $client = [mine({ record_id => 9999, subject => 'Hacked client todo', start_date => '2026-11-27', status => 1, sitename => 'EVIL' })];
my $real   = [mine({ record_id => 2840, subject => 'Real server todo', start_date => '2026-11-27', status => 2, sitename => 'CSC', time_of_day => '09:00:00' })];
my $built = $M->build(undef,
    user  => $user,
    date  => '2026-11-27',
    today => '2026-11-27',
    sites => ['CSC', 'Shanta'],
    items => $real,
    todos => $client,    # must be ignored
);
ok $built->{ok}, 'build ok for logged-in user';
like $built->{context}, qr/#2840/, 'context includes server todo';
unlike $built->{context}, qr/Hacked client todo|#9999|EVIL/, 'client-supplied todos are ignored';
like $built->{context}, qr/read-only/i, 'context tells the model it is read-only';
like $built->{context}, qr/09:00/, 'context includes the todo time';

# format_context also has no todos argument that would leak through
my $fmt = $M->format_context(date => '2026-11-27', sites => ['CSC'], items => $real, todos => $client);
unlike $fmt->{text}, qr/Hacked client todo/, 'format_context ignores todos arg';

# ---- guest refused ----
my $guest1 = $M->build(undef, user => {}, date => '2026-11-27', items => $real, sites => ['CSC']);
ok !$guest1->{ok} && $guest1->{reason} eq 'guest', 'guest (no user_id) is refused';
is $guest1->{context}, '', 'guest gets no daily_plan context text';
unlike $guest1->{context}, qr/Real server todo/, 'guest context does not include todos';

my $guest2 = $M->build(undef, user => { user_id => 1, username => 'Guest' }, date => '2026-11-27', items => $real, sites => ['CSC']);
ok !$guest2->{ok} && $guest2->{reason} eq 'guest', 'username Guest is refused';

my $guest3 = $M->build(undef, user => { username => 'Shanta' }, date => '2026-11-27', items => $real);
ok !$guest3->{ok} && $guest3->{reason} eq 'guest', 'missing user_id is refused even with a name';

# ---- size cap ----
my @many = map {
    mine({ record_id => $_, subject => ("Todo $_ " . ('x' x 80)), start_date => '2026-11-27', status => 1, sitename => 'CSC', description => 'y' x 200 })
} 1 .. 80;
my $capped = $M->format_context(date => '2026-11-27', sites => ['CSC'], items => \@many, max_todos => 10, max_chars => 2000);
ok $capped->{truncated}, 'size cap sets truncated';
is $capped->{today_count}, 80, 'today_count is the full classified total';
cmp_ok length($capped->{text}), '<=', 2000, 'context text respects max_chars';
like $capped->{text}, qr/omitted by the size cap|truncated/i, 'cap is mentioned in the text';

my $capped2 = $M->format_context(date => '2026-11-27', sites => ['CSC'], items => \@many);
ok $capped2->{truncated}, 'default MAX_TODOS truncates 80 today items';
cmp_ok length($capped2->{text}), '<=', $M->MAX_CHARS, 'default MAX_CHARS is respected';

my $mix = $M->format_context(
    date  => '2026-11-27',
    sites => ['CSC', 'Shanta'],
    items => [
        mine({ record_id => 1, subject => 'Today item', start_date => '2026-11-27', status => 1, sitename => 'CSC' }),
        mine({ record_id => 2, subject => 'Old item', start_date => '2026-11-01', status => 1, sitename => 'Shanta' }),
    ],
);
like $mix->{text}, qr/Scheduled today \(1\):/, 'today section count';
like $mix->{text}, qr/Overdue \(1\):/, 'overdue section count';
like $mix->{text}, qr/#1 \[CSC\] Today item/, 'today line has id and site';
like $mix->{text}, qr/#2 \[Shanta\] Old item/, 'overdue line is present';
is $mix->{today_count}, 1, 'mix today_count';
is $mix->{overdue_count}, 1, 'mix overdue_count';

# ---- no leak of another user's todo (all paths) ----
my $foreign = {
    record_id => 777, subject => 'Someone else todo', start_date => '2026-11-27',
    status => 1, sitename => 'CSC', user_id => 999, developer => 'OtherUser',
    username_of_poster => 'OtherUser', owner => 'OtherUser',
};
{
    my $b = $M->build(undef,
        user  => $user,
        date  => '2026-11-27',
        today => '2026-11-27',
        sites => ['CSC'],
        items => [ $real->[0], $foreign ],
    );
    like $b->{context}, qr/#2840/, 'own todo kept on items path';
    unlike $b->{context}, qr/Someone else todo|#777/, 'foreign todo does not leak on items path';
}

{
    require Comserv::Util::CalendarFeed;
    no warnings qw(redefine once);
    local *Comserv::Util::CalendarFeed::my_day_items = sub {
        return {
            date  => '2026-11-27',
            sites => ['CSC'],
            items => [
                mine({ record_id => 100, subject => 'From my_day helper', sitename => 'CSC', time_of_day => '10:00', status => 1 }),
                $foreign,
            ],
        };
    };
    my $b = $M->build(undef,
        user   => $user,
        date   => '2026-11-27',
        today  => '2026-11-27',
        schema => 'dummy-schema',
    );
    like $b->{context}, qr/From my_day helper/, 'my_day path keeps owned todo';
    unlike $b->{context}, qr/Someone else todo|#777/, 'foreign todo does not leak on my_day path';
}

{
    my $schema = _fake_todo_schema([
        mine({ record_id => 10, subject => 'Mine today', start_date => '2026-11-27', status => 1, sitename => 'CSC', priority => 5 }),
        $foreign,
        mine({ record_id => 11, subject => 'Mine overdue', start_date => '2026-11-01', status => 1, sitename => 'CSC', priority => 5 }),
        mine({ record_id => 12, subject => 'Mine future', start_date => '2026-12-01', status => 1, sitename => 'CSC', priority => 1 }),
    ]);
    my $loaded = $M->load_items($schema, ['CSC'], '2026-11-27', $user);
    my $subj = join '|', map { $_->{subject} } @$loaded;
    like $subj, qr/Mine today/, 'load_items keeps own today todo';
    like $subj, qr/Mine overdue/, 'load_items keeps own overdue todo';
    unlike $subj, qr/Someone else todo/, 'load_items drops another user (owns + own_where)';
    # Fake RS returns all rows; date_scope is still in the query so a real DB
    # would not fetch "Mine future". Post-filter of future is in format_context.
    my $cond = $schema->{todo}{last_cond};
    my $dump = _dump($cond);
    like $dump, qr/2026-11-27/, 'load_items query includes the target date';
    like $dump, qr/developer|username_of_poster|user_id/, 'load_items query includes own_where';
    my $order = $schema->{todo}{last_attrs}{order_by} || [];
    is $order->[0], 'start_date', 'query is ordered date-first, not priority-first';
    cmp_ok(($schema->{todo}{last_attrs}{rows} || 0), '>=', 60, 'row cap is only applied after the date filter');
}

# ---- overdue fails closed unless owns() is explicitly true ----
{
    my $overdue = mine({ record_id => 2, subject => 'Old item', start_date => '2026-11-01', status => 1, sitename => 'CSC' });
    ok $M->item_is_owned($overdue, $user), 'owns is true for an owned overdue item';

    no warnings qw(redefine once);
    local *Comserv::Util::AccessCheck::owns = sub { return };    # undef
    ok !$M->item_is_owned($overdue, $user), 'undef owns() is a deny (fail closed)';
}
{
    my $overdue = mine({ record_id => 2, subject => 'Old item', start_date => '2026-11-01', status => 1, sitename => 'CSC' });
    no warnings qw(redefine once);
    local *Comserv::Util::AccessCheck::owns = sub { 0 };
    ok !$M->item_is_owned($overdue, $user), 'owns() 0 is a deny';
    my $schema = _fake_todo_schema([$overdue]);
    my $ov = $M->load_overdue_items($schema, ['CSC'], '2026-11-27', $user);
    is scalar(@$ov), 0, 'load_overdue_items drops the row when owns is not true';
}
{
    my $overdue = mine({ record_id => 2, subject => 'Old item', start_date => '2026-11-01', status => 1, sitename => 'CSC' });
    no warnings qw(redefine once);
    local *Comserv::Util::AccessCheck::owns = sub { die "owns failed" };
    ok !$M->item_is_owned($overdue, $user), 'owns() exception is a deny';
}

# ---- missing AccessCheck fails closed ----
{
    no warnings qw(redefine once);
    local *Comserv::Model::AI2::DailyPlanContext::_access_check = sub { '' };
    is_deeply $M->dedupe_sites(['CSC', 'Shanta']), [],
        'dedupe_sites fails closed when AccessCheck is missing';
    is_deeply $M->load_items(_fake_todo_schema($real), ['CSC'], '2026-11-27', $user), [],
        'load_items fails closed when AccessCheck is missing';
    ok !$M->item_is_owned($real->[0], $user),
        'item_is_owned fails closed when AccessCheck is missing';
    is_deeply $M->owned_items($real, $user), [],
        'owned_items fails closed when AccessCheck is missing';
}

# ---- date-first selection (query shape) ----
{
    my $cond = $M->date_scope_cond('2026-11-27');
    my $dump = _dump($cond);
    like $dump, qr/start_date/, 'date scope includes start_date';
    like $dump, qr/due_date/, 'date scope includes due_date';
    like $dump, qr/scheduled_date/, 'date scope includes scheduled_date';
    like $dump, qr/scheduled_start/, 'date scope includes scheduled_start';
    like $dump, qr/is_recurring/, 'date scope includes recurring rows for later classify';
    like $dump, qr/</, 'date scope includes a before-date (overdue) comparison';
}

# ---- my_day_items helper (todo #2841) when present ----
ok $M->can('can_use_my_day_items'), 'can_use_my_day_items method exists';
{
    require Comserv::Util::CalendarFeed;
    no warnings qw(redefine once);
    my $calls = 0;
    local *Comserv::Util::CalendarFeed::my_day_items = sub {
        $calls++;
        return {
            date  => '2026-11-27',
            sites => ['CSC', 'CSC', 'Shanta'],
            items => [mine({
                record_id => 100, subject => 'From my_day helper', sitename => 'CSC',
                time_of_day => '10:00', status => 1,
            })],
        };
    };
    my $b = $M->build(undef,
        user   => $user,
        date   => '2026-11-27',
        today  => '2026-11-27',
        schema => 'dummy-schema',
        todos  => [{ record_id => 9999, subject => 'Hacked client todo', start_date => '2026-11-27', status => 1, developer => 'Shanta', user_id => 178 }],
    );
    ok $b->{ok}, 'build via my_day_items ok';
    is $calls, 1, 'my_day_items was called once';
    like $b->{context}, qr/From my_day helper/, 'context uses my_day_items rows';
    unlike $b->{context}, qr/Hacked client todo|#9999/, 'client todos still ignored on my_day path';
    is_deeply $b->{sites}, ['CSC', 'Shanta'], 'my_day sites are deduplicated';
}

# ---- feature flag: default ON, off means no context ----
{
    my $on = bless {
        config  => {},
        session => { user_id => 178, username => 'Shanta', roles => ['admin'] },
    }, 'DailyPlanContextTest::Ctx';
    ok $M->feature_enabled($on), 'flag defaults ON when the config key is unset';
    my $got = $M->context_for_chat($on,
        user  => $user,
        date  => '2026-11-27',
        today => '2026-11-27',
        sites => ['CSC'],
        items => $real,
    );
    ok $got->{ok}, 'context_for_chat builds context when flag is on';
    like $got->{context}, qr/#2840/, 'flag on includes the todo';

    my $off = bless {
        config  => { AI2 => { daily_plan_context => { enabled => 0 } } },
        session => { user_id => 178, username => 'Shanta', roles => ['admin'] },
    }, 'DailyPlanContextTest::Ctx';
    ok !$M->feature_enabled($off), 'flag off when AI2.daily_plan_context.enabled is 0';
    my $none = $M->context_for_chat($off,
        user  => $user,
        date  => '2026-11-27',
        today => '2026-11-27',
        sites => ['CSC'],
        items => $real,
    );
    ok !$none->{ok} && ($none->{reason} // '') eq 'disabled', 'flag off does not build context';
    is $none->{context}, '', 'flag off means no context text';
    unlike $none->{context}, qr/Real server todo|#2840/, 'flag off does not leak todos';
}

# ---- request_wants_daily_plan / date_from_page_path (JS and /ai/widget fallback) ----
ok $M->request_wants_daily_plan(context => 'daily_plan'), 'wants daily plan from context=';
ok $M->request_wants_daily_plan(page_path => '/planning/my_day/2026-11-27'), 'wants daily plan from /planning/my_day';
ok $M->request_wants_daily_plan(page_path => '/planning/daily/2026-11-27'), 'wants daily plan from /planning/daily';
ok $M->request_wants_daily_plan(page_path => '/planning/my_day'), 'wants daily plan from /planning/my_day with no date';
ok !$M->request_wants_daily_plan(page_path => '/ai/widget'), 'bare /ai/widget does not request daily plan';
ok !$M->request_wants_daily_plan(page_path => '/workshop'), 'other pages do not request daily plan';
is $M->date_from_page_path('/planning/my_day/2026-11-27'), '2026-11-27', 'date from my_day path';
is $M->date_from_page_path('/planning/daily/2026-11-27?tab=1'), '2026-11-27', 'date from daily path with query';
is $M->date_from_page_path('/planning/my_day'), '', 'no date on bare my_day path';
is $M->date_from_page_path('/ai/widget'), '', 'no date on widget path';

done_testing;

# ---- helpers ----
sub _dump {
    my ($v) = @_;
    require Data::Dumper;
    local $Data::Dumper::Terse = 1;
    local $Data::Dumper::Indent = 0;
    local $Data::Dumper::Sortkeys = 1;
    return Data::Dumper::Dumper($v);
}

sub _fake_schema {
    my (%a) = @_;
    return bless { roles => $a{roles} || [], sites => $a{sites} || {} }, 'DailyPlanContextTest::Schema';
}

sub _fake_todo_schema {
    my ($rows) = @_;
    my $todo = bless { rows => [ map { bless { %$_ }, 'DailyPlanContextTest::Todo' } @{ $rows || [] } ] },
        'DailyPlanContextTest::TodoRS';
    return bless { todo => $todo, roles => [], sites => {} }, 'DailyPlanContextTest::Schema';
}

package DailyPlanContextTest::Ctx;
sub config  { $_[0]{config} }
sub session { $_[0]{session} }

package DailyPlanContextTest::Schema;
sub resultset {
    my ($self, $name) = @_;
    if ($name eq 'UserSiteRole') {
        return bless { rows => [ map { bless $_, 'DailyPlanContextTest::Role' } @{ $self->{roles} } ] }, 'DailyPlanContextTest::RS';
    }
    if ($name eq 'Site') {
        return bless { sites => $self->{sites} }, 'DailyPlanContextTest::SiteRS';
    }
    if ($name eq 'Todo') {
        return $self->{todo} || bless { rows => [] }, 'DailyPlanContextTest::TodoRS';
    }
    return bless { rows => [] }, 'DailyPlanContextTest::RS';
}

package DailyPlanContextTest::RS;
sub search { $_[0] }
sub all { @{ $_[0]{rows} || [] } }

package DailyPlanContextTest::Role;
sub site_id { $_[0]{site_id} }

package DailyPlanContextTest::SiteRS;
sub find {
    my ($self, $id) = @_;
    my $n = $self->{sites}{$id} or return;
    return bless { name => $n }, 'DailyPlanContextTest::Site';
}

package DailyPlanContextTest::Site;
sub name { $_[0]{name} }

package DailyPlanContextTest::TodoRS;
sub search {
    my ($self, $cond, $attrs) = @_;
    $self->{last_cond}  = $cond;
    $self->{last_attrs} = $attrs || {};
    return $self;
}
sub all { @{ $_[0]{rows} || [] } }
sub find {
    my ($self, $id) = @_;
    for my $r (@{ $self->{rows} || [] }) {
        return $r if (($r->{record_id} // 0) == $id);
    }
    return;
}

package DailyPlanContextTest::Todo;
sub get_column { $_[0]{ $_[1] } }
sub record_id  { $_[0]{record_id} }
sub can {
    my ($self, $m) = @_;
    return 1 if $m eq 'get_column' || $m eq 'record_id' || $m eq 'is_recurring';
    return $self->SUPER::can($m) if $self->SUPER::can('can');
    return;
}
sub is_recurring { $_[0]{is_recurring} }

