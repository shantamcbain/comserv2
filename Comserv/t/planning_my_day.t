#!/usr/bin/env perl
# My day, all sites (Nov 2026): CalendarFeed::my_day_items uses feed_sites,
# dedupes, sorts personal appointments first, includes scheduled_date-only
# items, and hides other users / other sites / done todos.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DateTime;
use HTTP::Request;
use HTTP::Request::Common qw(GET POST);

use_ok('Comserv::Util::CalendarFeed');
my $CF = 'Comserv::Util::CalendarFeed';

{
    ok($CF->is_personal_item({ is_fixed => 1, todo_type => 'task', subject => 'X' }), 'is_fixed is personal');
    ok($CF->is_personal_item({ is_fixed => 0, todo_type => 'appointment', subject => 'Dentist' }), 'appointment is personal');
    ok($CF->is_personal_item({ is_fixed => 0, todo_type => 'task', subject => 'Lunch break' }), 'lunch subject is personal');
    ok(!$CF->is_personal_item({ is_fixed => 0, todo_type => 'task', subject => 'Fix the API' }), 'plain task is not personal');
    is($CF->ymd('2026-11-27 09:00:00'), '2026-11-27', 'ymd from datetime');
    is($CF->ymd('0000-00-00'), '', 'ymd rejects zero date');
    is($CF->_time_sort_key({ scheduled_start => '2026-11-27 09:30:00' }), 9 * 60 + 30, 'time from scheduled_start');
    is($CF->_time_sort_key({ time_of_day => '14:05:00' }), 14 * 60 + 5, 'time from time_of_day');
    is($CF->_time_sort_key({}), 24 * 60, 'untimed sorts after timed');
}

SKIP: {
    eval { require DBD::SQLite; require Comserv::Model::Schema::Ency; 1 } or skip 'no SQLite/schema', 1;
    my $schema = Comserv::Model::Schema::Ency->connect('dbi:SQLite::memory:', '', '', { quote_names => 1 });
    my @src = qw(User ApiToken Todo TodoReminder UserSiteRole Site);
    my $dep = eval { $schema->deploy({ sources => \@src }); 1 };
    skip "deploy failed: $@", 1 unless $dep;
    my $ins = sub {
        my ($srcname, %v) = @_;
        my $src = $schema->source($srcname);
        for my $col ($src->columns) {
            my $i = $src->column_info($col);
            next if exists $v{$col} || $i->{is_nullable} || defined $i->{default_value} || $i->{is_auto_increment};
            $v{$col} = ($i->{data_type} // '') =~ /int|dec|num|bool/i ? 0
                     : ($i->{data_type} // '') =~ /date|time/i ? '2026-01-01 00:00:00' : '';
        }
        my @c = sort keys %v;
        $schema->storage->dbh->do('INSERT INTO ' . $src->name . ' (' . join(',', map { qq("$_") } @c) . ') VALUES (' . join(',', ('?') x @c) . ')', undef, @v{@c});
    };
    my $usr = sub { my ($id, $name, $roles) = @_; $ins->('User', id => $id, username => $name, roles => $roles, email => "$name\@x") };
    my $ok_u = eval { $usr->(1, 'alice', 'admin'); $usr->(2, 'bob', 'admin'); 1 };
    skip "users insert needs more columns: $@", 1 unless $ok_u;
    eval { $ins->('Site', id => 10, name => 'CSC'); $ins->('Site', id => 11, name => 'BMaster'); $ins->('Site', id => 12, name => 'Other'); 1 }
        or skip "sites insert: $@", 1;
    my $usr_site = sub { $ins->('UserSiteRole', user_id => $_[0], site_id => $_[1], role => $_[2], is_active => 1) };
    eval { $usr_site->(1, 10, 'admin'); $usr_site->(1, 11, 'admin'); $usr_site->(2, 12, 'admin'); 1 } or skip "usr: $@", 1;

    my $plain = $CF->new_token;
    $schema->resultset('ApiToken')->create({
        user_id => 1, token_hash => $CF->hash_token($plain), token_name => 'calendar-feed',
        is_active => 1, created_at => '2026-11-01 00:00:00',
        scope_modules => 'calendar,todo', scope_actions => 'read', own_only => 1,
    });
    my $v = $CF->validate_token($schema, $plain, DateTime->new(year => 2026, month => 11, day => 27, hour => 12, time_zone => 'UTC'));
    ok($v->{ok}, 'calendar-feed token validates') or diag explain $v;
    my $alice = { user_id => 1, username => 'alice', roles => 'admin' };

    my $todo = sub {
        my (%o) = @_;
        $schema->resultset('Todo')->create({
            sitename => 'CSC', start_date => '2026-11-27', parent_todo => '', due_date => '2026-11-27',
            subject => 'S', description => 'D', estimated_man_hours => 1, project_code => 'P',
            status => 'NEW', priority => 5, share => 0, last_mod_by => 'x', last_mod_date => '2026-11-27',
            group_of_poster => 'admin', user_id => 1, project_id => 1, owner => 'alice',
            developer => 'alice', username_of_poster => 'alice', %o,
        });
    };

    $todo->(subject => 'Late personal', sitename => 'CSC', todo_type => 'appointment', is_fixed => 1,
            scheduled_start => '2026-11-27 11:00:00', scheduled_end => '2026-11-27 12:00:00');
    $todo->(subject => 'Early work', sitename => 'BMaster', todo_type => 'task',
            scheduled_start => '2026-11-27 08:00:00', scheduled_end => '2026-11-27 09:00:00');
    $todo->(subject => 'Untimed CSC work', sitename => 'CSC', todo_type => 'task', sort_order => 20);
    $todo->(subject => 'Sched date only', sitename => 'CSC', start_date => '2026-01-15', due_date => '2026-01-15',
            scheduled_date => '2026-11-27', todo_type => 'task', sort_order => 5);
    $todo->(subject => 'Other site', sitename => 'Other');
    $todo->(subject => 'Bob todo', user_id => 2, owner => 'bob', developer => 'bob', username_of_poster => 'bob');
    $todo->(subject => 'Done', status => 'DONE', scheduled_start => '2026-11-27 07:00:00');

    my $out = $CF->my_day_items($schema, user => $alice, scope => $v->{scope}, date => '2026-11-27');
    is_deeply($out->{sites}, ['BMaster', 'CSC'], 'sites from user_site_roles via feed_sites');
    my @subs = map { $_->{subject} } @{ $out->{items} };
    is_deeply(\@subs, ['Late personal', 'Early work', 'Sched date only', 'Untimed CSC work'],
        'personal first, then by time, untimed last; other site / bob / done excluded');
    is($out->{items}[0]{is_personal}, 1, 'first item is personal');
    is($out->{items}[0]{sitename}, 'CSC', 'personal item tagged with site');
    is($out->{items}[0]{url}, '/todo/details?record_id=' . $out->{items}[0]{record_id}, 'relative todo link');
    is($out->{items}[0]{time_lbl}, '11:00-12:00', 'time label from scheduled start/end');
    is($out->{items}[1]{sitename}, 'BMaster', 'work item from the other owned site');
    ok(!grep({ $_ eq 'Other site' || $_ eq 'Bob todo' || $_ eq 'Done' } @subs), 'excluded rows stay out');

    my $ids = [ map { $_->{record_id} } @{ $out->{items} } ];
    my %seen;
    ok(!grep({ $seen{$_}++ } @$ids), 'no duplicate record_ids');

    my $csc_plain = $CF->new_token;
    $schema->resultset('ApiToken')->create({
        user_id => 1, token_hash => $CF->hash_token($csc_plain), token_name => 'calendar-feed',
        is_active => 1, created_at => '2026-11-01 00:00:00',
        scope_modules => 'calendar,todo', scope_actions => 'read', own_only => 1, scope_sites => 'CSC',
    });
    my $sv = $CF->validate_token($schema, $csc_plain, DateTime->new(year => 2026, month => 11, day => 27, hour => 12, time_zone => 'UTC'));
    my $scoped = $CF->my_day_items($schema, user => $alice, scope => $sv->{scope}, date => '2026-11-27');
    is_deeply($scoped->{sites}, ['CSC'], 'scope_sites limits my_day sites');
    ok(!grep({ $_->{sitename} eq 'BMaster' } @{ $scoped->{items} }), 'scope_sites drops BMaster items');

    my $bob_out = $CF->my_day_items($schema, user => { user_id => 2, username => 'bob', roles => 'admin' },
        scope => $v->{scope}, date => '2026-11-27');
    ok(!grep({ $_->{subject} =~ /personal|work|Sched/ } @{ $bob_out->{items} }), 'other user never sees alice items');
}

# Route smoke: login required, API has no LAN bypass.
SKIP: {
    eval { require Catalyst::Test; Catalyst::Test->import('Comserv'); 1 }
        or skip "app does not load: $@", 1;
    my $r = request(GET '/planning/my_day');
    ok($r->is_redirect || $r->code == 401 || $r->code == 403, 'HTML my_day requires login')
        or diag $r->code;
    if ($r->is_redirect) {
        like($r->header('Location') || '', qr{/user/login}, 'HTML my_day redirects to login');
    }

    $r = request(GET '/api/planning/my_day?date=2026-11-27');
    is($r->code, 401, 'JSON my_day without token: 401');
    like($r->header('Cache-Control') || '', qr/no-store/, 'JSON my_day is no-store');

    $r = request(HTTP::Request->new(POST => '/api/planning/my_day'));
    ok($r->code == 401 || $r->code == 405, 'JSON my_day POST refused (auth or method)');
}

done_testing;
