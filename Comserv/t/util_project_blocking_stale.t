use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib";

BEGIN {
    use_ok('Comserv::Util::ProjectBlockingStale')
        or BAIL_OUT('Failed to load Comserv::Util::ProjectBlockingStale');
}

my $U = 'Comserv::Util::ProjectBlockingStale';

subtest 'normalize_stale_days' => sub {
    is $U->normalize_stale_days(undef), 30, 'undef defaults to 30';
    is $U->normalize_stale_days(''), 30, 'empty defaults to 30';
    is $U->normalize_stale_days('abc'), 30, 'non-numeric defaults to 30';
    is $U->normalize_stale_days(0), 30, 'zero defaults to 30';
    is $U->normalize_stale_days(7), 7, '7 days kept';
    is $U->normalize_stale_days(90), 90, '90 days kept';
    is $U->normalize_stale_days(99999), 3650, 'huge value capped';
};

subtest 'ymd_only and max_ymd' => sub {
    is $U->ymd_only('2026-12-01 15:22:00'), '2026-12-01', 'strips time from datetime';
    is $U->ymd_only('2026-11-02'), '2026-11-02', 'plain date';
    ok !defined $U->ymd_only(''), 'empty is undef';
    is $U->max_ymd('2026-01-01', '2026-06-15 08:00:00', undef, '2025-12-31'),
        '2026-06-15', 'max of mixed dates';
    ok !defined $U->max_ymd(undef, ''), 'all empty is undef';
};

subtest 'cutoff_ymd and is_stale' => sub {
    is $U->cutoff_ymd('2026-12-01', 30), '2026-11-01', '30 days before Dec 1 is Nov 1';
    is $U->cutoff_ymd('2026-03-01', 1), '2026-02-28', 'crosses month boundary (non-leap 2026)';
    ok $U->is_stale(undef, '2026-11-01'), 'no activity is stale';
    ok $U->is_stale('2026-11-01', '2026-11-01'), 'exactly the cutoff is stale';
    ok $U->is_stale('2026-10-31', '2026-11-01'), 'older than cutoff is stale';
    ok !$U->is_stale('2026-11-02', '2026-11-01'), 'after cutoff is not stale';
};

subtest 'project_status_is_done' => sub {
    ok $U->project_status_is_done(3), 'status 3';
    ok $U->project_status_is_done('Completed'), 'Completed';
    ok $U->project_status_is_done('COMPLETE (2026-02-14)'), 'COMPLETE with note';
    ok $U->project_status_is_done('archived'), 'archived';
    ok !$U->project_status_is_done(1), 'status 1 is open';
    ok !$U->project_status_is_done('Active'), 'Active is open';
    ok !$U->project_status_is_done(''), 'empty is not done';
};

subtest 'expand_show_ids includes ancestors of matches' => sub {
    my $tree = [
        { id => 1, name => 'top-a', sub_projects => [
            { id => 11, name => 'child', sub_projects => [
                { id => 111, name => 'grandchild', sub_projects => [] },
            ] },
        ] },
        { id => 2, name => 'top-b', sub_projects => [
            { id => 21, name => 'other', sub_projects => [] },
        ] },
    ];
    my $show = $U->expand_show_ids($tree, { 111 => 1 });
    ok $show->{111}, 'match itself is shown';
    ok $show->{11},  'parent of match is shown';
    ok $show->{1},   'grandparent of match is shown';
    ok !$show->{2},  'unrelated top-level is hidden';
    ok !$show->{21}, 'unrelated sibling branch is hidden';

    my $show2 = $U->expand_show_ids($tree, { 2 => 1 });
    ok $show2->{2},  'top-level match is shown';
    ok !$show2->{21}, 'child of a match is not auto-shown unless it matches';
    ok !$show2->{1},  'unrelated branch hidden';
};

done_testing;
