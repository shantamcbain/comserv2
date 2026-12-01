package Comserv::Util::ProjectBlockingStale;

use strict;
use warnings;
use DateTime;
use Comserv::Util::ProjectDependencies;

# Filter helper for /project/project?filter=blocking_stale.
# Derives matching project ids from existing Todo, Log and Project fields.
# No schema changes.

sub default_stale_days { 30 }

sub normalize_stale_days {
    my ($class, $raw) = @_;
    return default_stale_days() unless defined $raw && $raw =~ /^\d+$/;
    my $n = int($raw);
    return default_stale_days() if $n < 1;
    return 3650 if $n > 3650;
    return $n;
}

sub ymd_only {
    my ($class, $v) = @_;
    $v = $class if @_ == 1;
    return unless defined $v && $v ne '';
    return $1 if $v =~ /(\d{4}-\d{2}-\d{2})/;
    return;
}

sub max_ymd {
    my $class = shift;
    my @vals = @_;
    if (!ref $class && defined $class && $class !~ /^Comserv::/) {
        unshift @vals, $class;
        $class = __PACKAGE__;
    }
    my @dates = grep { defined } map { $class->ymd_only($_) } @vals;
    return unless @dates;
    my $max = $dates[0];
    for my $d (@dates) {
        $max = $d if $d gt $max;
    }
    return $max;
}

sub today_ymd {
    my ($class, $today) = @_;
    my $got = $class->ymd_only($today);
    return $got if $got;
    my $dt = eval { DateTime->now(time_zone => 'America/Vancouver') };
    $dt ||= DateTime->now;
    return $dt->ymd;
}

sub cutoff_ymd {
    my ($class, $today_ymd, $days) = @_;
    $today_ymd = $class->today_ymd($today_ymd);
    $days = $class->normalize_stale_days($days);
    my ($y, $m, $d) = $today_ymd =~ /^(\d{4})-(\d{2})-(\d{2})$/ or return;
    my $dt = DateTime->new(year => $y, month => $m, day => $d, time_zone => 'floating');
    $dt->subtract(days => $days);
    return $dt->ymd;
}

# Stale when there is no activity date, or the latest activity is on or
# before today minus stale_days.
sub is_stale {
    my ($class, $latest_ymd, $cutoff) = @_;
    return 0 unless $cutoff;
    my $latest = $class->ymd_only($latest_ymd);
    return 1 unless $latest;
    return $latest le $cutoff ? 1 : 0;
}

sub project_status_is_done {
    my ($class, $st) = @_;
    $st = $class if @_ == 1;
    return 0 unless defined $st && $st ne '';
    return 1 if $st =~ /^(?:3|4)$/;
    return 1 if $st =~ /^(?:done|completed?|closed|cancelled|canceled|archived)\b/i;
    return 0;
}

sub open_status_not_in {
    return [ Comserv::Util::ProjectDependencies::done_statuses() ];
}

# Walk a project tree (array of hashrefs with id + sub_projects) and
# return a hash of ids to show: every match plus its ancestors.
sub expand_show_ids {
    my ($class, $projects, $match) = @_;
    $match ||= {};
    my %show;
    my $walk;
    $walk = sub {
        my ($nodes) = @_;
        my $any = 0;
        for my $p (@{ $nodes || [] }) {
            next unless ref $p eq 'HASH' && defined $p->{id};
            my $hit = $match->{ $p->{id} } ? 1 : 0;
            $hit = 1 if $p->{sub_projects} && $walk->($p->{sub_projects});
            if ($hit) {
                $show{ $p->{id} } = 1;
                $any = 1;
            }
        }
        return $any;
    };
    $walk->($projects);
    return \%show;
}

# Read-only: collect matching project ids and per-reason counts.
# Returns { ids => {}, counts => { total, blocking, referenced, stale },
#           stale_days => N, today => YMD, cutoff => YMD, reasons => {} }
sub collect {
    my ($class, $schema, %opts) = @_;
    my $stale_days = $class->normalize_stale_days($opts{stale_days});
    my $today      = $class->today_ymd($opts{today});
    my $cutoff     = $class->cutoff_ymd($today, $stale_days);

    my %ids;
    my %reasons;
    my %counts = (total => 0, blocking => 0, referenced => 0, stale => 0);

    my $result = sub {
        return {
            ids        => \%ids,
            counts     => \%counts,
            reasons    => \%reasons,
            stale_days => $stale_days,
            today      => $today,
            cutoff     => $cutoff,
        };
    };

    return $result->() unless $schema;

    my $todo_rs = eval { $schema->resultset('Todo') };
    return $result->() unless $todo_rs;

    my $add = sub {
        my ($pid, $reason) = @_;
        return unless defined $pid && $pid =~ /^\d+$/;
        $pid = int($pid);
        my $was = $ids{$pid};
        $ids{$pid} = 1;
        if ($reason && !$reasons{$pid}{$reason}) {
            $reasons{$pid}{$reason} = 1;
            $counts{$reason}++ if exists $counts{$reason};
        }
        $counts{total}++ unless $was;
    };

    my $done = open_status_not_in();

    # 1. Projects with open todos that have is_blocking set.
    eval {
        my $rs = $todo_rs->search(
            {
                is_blocking => { '>' => 0 },
                status      => { -not_in => $done },
                project_id  => { '!=' => undef },
            },
            { columns => ['project_id'], distinct => 1 }
        );
        while (my $row = $rs->next) {
            $add->($row->project_id, 'blocking');
        }
        1;
    };

    # 2. Projects of todos named in blocked_by_todo_id (from still-open todos).
    eval {
        my $waiting = $todo_rs->search(
            {
                blocked_by_todo_id => { '!=' => undef },
                status             => { -not_in => $done },
            },
            { columns => ['blocked_by_todo_id'], distinct => 1 }
        );
        my @blocker_ids;
        while (my $row = $waiting->next) {
            my $bid = $row->blocked_by_todo_id;
            push @blocker_ids, $bid if defined $bid && $bid =~ /^\d+$/;
        }
        if (@blocker_ids) {
            my $blockers = $todo_rs->search(
                { record_id => { -in => \@blocker_ids } },
                { columns => ['project_id'] }
            );
            while (my $row = $blockers->next) {
                $add->($row->project_id, 'referenced');
            }
        }
        1;
    };

    # 3. Projects with no todo / log / project activity on or after the cutoff.
    # Completed/archived projects are left out of the stale set (they can
    # still appear if they matched blocking or referenced).
    eval {
        my %latest;

        my $proj_rs = $schema->resultset('Project')->search(
            {},
            { columns => [qw(id date_time_posted status)] }
        );
        my %status;
        while (my $p = $proj_rs->next) {
            my $pid = $p->id;
            next unless defined $pid;
            $status{$pid} = $p->status;
            $latest{$pid} = $class->max_ymd($latest{$pid}, $p->date_time_posted);
        }

        my $todo_max = $todo_rs->search(
            { project_id => { '!=' => undef } },
            {
                select   => [ 'project_id', { max => 'last_mod_date' }, { max => 'date_time_posted' } ],
                as       => [ 'project_id', 'last_mod', 'last_posted' ],
                group_by => ['project_id'],
            }
        );
        while (my $row = $todo_max->next) {
            my $pid = $row->get_column('project_id');
            $latest{$pid} = $class->max_ymd(
                $latest{$pid},
                $row->get_column('last_mod'),
                $row->get_column('last_posted'),
            );
        }

        my $log_rs = eval { $schema->resultset('Log') };
        if ($log_rs) {
            my $log_max = $log_rs->search(
                { 'todo.project_id' => { '!=' => undef } },
                {
                    join     => 'todo',
                    select   => [ 'todo.project_id', { max => 'me.last_mod_date' }, { max => 'me.start_date' } ],
                    as       => [ 'project_id', 'last_mod', 'last_start' ],
                    group_by => ['todo.project_id'],
                }
            );
            while (my $row = $log_max->next) {
                my $pid = $row->get_column('project_id');
                $latest{$pid} = $class->max_ymd(
                    $latest{$pid},
                    $row->get_column('last_mod'),
                    $row->get_column('last_start'),
                );
            }
        }

        for my $pid (keys %latest) {
            next if $class->project_status_is_done($status{$pid});
            if ($class->is_stale($latest{$pid}, $cutoff)) {
                $add->($pid, 'stale');
            }
        }
        # Projects with no rows in %latest cannot happen if we seeded from Project.
        1;
    };

    return $result->();
}

1;
