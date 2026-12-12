package Comserv::Util::TodoLog;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];
use Try::Tiny;
use Comserv::Util::AppTime;

=head1 NAME

Comserv::Util::TodoLog — ONE shared implementation of the todo work-log lifecycle.

Used by BOTH the UI (Controller::Todo open_log/close_log/done_with_log) and the
API (Controller::Api api_todo_*), so a Start/Stop/Done button click and its API
equivalent behave identically. This is the single source of truth for:

Status semantics:
  5 = ACTIVE (being worked — log open)  — Start pressed (or log opened)
  2 = IN PROGRESS (idle)                — Stop pressed (log closed, todo not done)
  3 = DONE                              — Done pressed

Summary placement rules:
  work_status  : read-only report. One todo (record_id) or all currently
                 being-worked rows (todo status 5 and/or open log).
  toggle_start : opens log + todo -> 5. If already being worked (status 5
                 or an open log), REPORT already_active and do NOT stop.
                 Stop is close_log only — a stale Start click must not
                 kill a running session.
  close_log    : closes the open log + todo -> 2, summary into BOTH the
                 log comments AND the todo comments. If no log is open this is
                 GRACEFUL (warn level, success:0/graceful flag) — never an
                 ERROR audit todo.
  done_with_log: closes the open log (or inserts a completed one if none was
                 open) with the summary in the log comments, todo -> 3.
                 If already status 3 and no open log: already_done, no insert.

Time (AppTime):
  start_time / end_time / last_mod_date on log rows are UTC.
  Calendar "today" for day buckets uses the viewer's zone via AppTime.

=cut

# A work log longer than a day is not a real session (Shanta, 2026-11-09).
our $MAX_LOG_MIN = 1440;

# ---------------------------------------------------------------------------
# Internal: compute duration hms between an open log's start_time and now.
sub _duration_hms {
    my ($raw_start, $now_hms, $start_date, $today) = @_;
    $raw_start = defined $raw_start ? "$raw_start" : '';
    my $start_hms = ($raw_start =~ /^\d{1,2}:\d{2}/) ? substr($raw_start, 0, 8) : '09:00:00';
    my ($sh, $sm) = ($start_hms =~ /^(\d+):(\d+)/);
    my ($eh, $em) = ($now_hms   =~ /^(\d{2}):(\d{2})/);

    # Day count from the stored start_date. A log left open past midnight has an
    # end clock time EARLIER than its start; treating that as "0 minutes" and
    # flooring to 1 under-billed whole sessions (todo 2006, 2026-11-03: opened
    # 15:39, closed 01:38, billed 1 minute). Days are always added now, so a same-day
    # span adds nothing, a midnight crossing adds one day, a three-day span adds
    # three - and the caller's stale guard then refuses to bill absurd spans.
    my $days = 0;
    if (defined $start_date && defined $today) {
        my ($sy, $smo, $sd) = $start_date =~ /^(\d{4})-(\d{2})-(\d{2})/;
        my ($ty, $tmo, $td) = $today      =~ /^(\d{4})-(\d{2})-(\d{2})/;
        if (defined $sy && defined $ty) {
            my $s_epoch = eval { require Time::Local; Time::Local::timegm(0, 0, 12, $sd, $smo - 1, $sy) };
            my $t_epoch = eval { require Time::Local; Time::Local::timegm(0, 0, 12, $td, $tmo - 1, $ty) };
            if (defined $s_epoch && defined $t_epoch) {
                my $d = int(($t_epoch - $s_epoch) / 86400);
                $days = $d if $d > 0;
            }
        }
    }

    my $dur_mins = (($eh // 9) * 60 + ($em // 0)) - (($sh // 9) * 60 + ($sm // 0))
                 + ($days * 24 * 60);
    $dur_mins = 1 if !defined $dur_mins || $dur_mins <= 0;
    return (sprintf('%02d:%02d:00', int($dur_mins / 60), $dur_mins % 60), $dur_mins);
}

# Internal: close work logs whose todo is already done/closed. A todo at status 3
# must never appear as having work in progress - the branch that finished the work
# forgot to stop the clock (Shanta, 2026-11-04). Returns how many were reaped.
sub reap_orphan_logs {
    my ($class, $c) = @_;
    return 0 unless $c;
    my $dbh = eval { $c->model('DBEncy')->storage->dbh } or return 0;
    my $rows = eval {
        $dbh->selectall_arrayref(
            "SELECT l.record_id FROM log l JOIN todo t ON t.record_id = l.todo_record_id
              WHERE l.end_time = '00:00:00' AND l.status <> 3 AND t.status IN ('3','4')"
        );
    } || [];
    my $n = 0;
    for my $r (@$rows) {
        my $ok = eval {
            $dbh->do("UPDATE log SET end_time = start_time, time = '00:00:00', status = 3,
                      comments = CONCAT(IFNULL(comments,''), '\nauto-closed: todo was already done') 
                      WHERE record_id = ?", undef, $r->[0]);
            1;
        };
        $n++ if $ok;
    }
    return $n;
}

# Internal: UTC clock for log writes + user-local ymd for last_mod day labels.
sub _clock {
    my ($c) = @_;
    # Storage times always UTC so duration is host-independent.
    my $now_hms = Comserv::Util::AppTime->now_hms_utc;
    # last_mod_date / start_date day bucket: viewer "today" when $c present.
    my $today = $c
        ? Comserv::Util::AppTime->today_ymd_for($c)
        : Comserv::Util::AppTime->today_utc_ymd;
    return ( $today, $now_hms );
}

# Internal: fetch the todo row + project code.
sub _todo_ctx {
    my ($c, $record_id) = @_;
    my $dbh    = $c->model('DBEncy')->storage->dbh;
    my $todo   = $c->model('DBEncy')->resultset('Todo')->find($record_id)
        or die "Todo not found\n";
    my $proj_code = '';
    if ($todo->project_id) {
        my $proj = eval { $c->model('DBEncy')->resultset('Project')->find($todo->project_id) };
        $proj_code = $proj ? ($proj->project_code || '') : '';
    }
    return ($dbh, $todo, $proj_code);
}

# Internal: open work-log row (end_time sentinel, not completed).
sub _open_log_row {
    my ($dbh, $record_id) = @_;
    return $dbh->selectrow_hashref(
        "SELECT record_id, start_time, start_date, username, abstract, status
         FROM log WHERE todo_record_id=? AND end_time='00:00:00' AND status!=3
         ORDER BY record_id DESC LIMIT 1",
        undef, $record_id
    );
}

# ===========================================================================
# PUBLIC: close_log_window — decide what a close bills and when it ended.
#   Pure, no DB. Inputs: start_time 'HH:MM:SS', now_hms, start_date, today,
#   requested_mins (optional explicit duration), cap_mins.
#   Returns { dur_hms, dur_mins, end_hms, source, crosses_midnight,
#             elapsed_mins, note }
#
# Order of evidence (Shanta, 2026-11-09): an explicit duration from the caller
# wins - that is where evidence from the branch's session applies. Otherwise the
# elapsed clock is billed, but never more than a day: a span over MAX_LOG_MIN is
# not a real work session, so it is capped and the row says so rather than
# silently billing a week.
# ===========================================================================
sub close_log_window {
    my ($class, %a) = @_;
    my $cap = $a{cap_mins} // $MAX_LOG_MIN;
    $cap = $MAX_LOG_MIN unless defined $cap && $cap =~ /^\d+$/ && $cap > 0;
    my (undef, $elapsed_min) = _duration_hms($a{start_time}, $a{now_hms}, $a{start_date}, $a{today});

    my ($billed, $source, $note) = ($elapsed_min, 'elapsed', '');
    if (defined $a{requested_mins} && "$a{requested_mins}" =~ /^\d+$/) {
        $billed = int($a{requested_mins});
        $source = 'requested';
        if ($billed > $cap) {
            $billed = $cap;
            $source = 'requested_capped';
        }
        $note = "clock corrected: billed ${billed} min, ${elapsed_min} min elapsed"
            if $billed != $elapsed_min;
    } elsif ($elapsed_min > $cap) {
        $billed = $cap;
        $source = 'capped';
        $note = "clock capped: ${elapsed_min} min elapsed is over the ${cap} min day limit";
    }

    # End clock = start + billed time, wrapped inside one day. MySQL TIME cannot
    # carry a day count, so the day stays in start_date/last_mod_date.
    my ($sh, $sm, $ss) = ($a{start_time} // '') =~ /^(\d{1,2}):(\d{2})(?::(\d{2}))?/;
    ($sh, $sm, $ss) = (9, 0, 0) unless defined $sh;
    my $start_sec = $sh * 3600 + $sm * 60 + ($ss // 0);
    my $end_sec   = $start_sec + $billed * 60;
    my $crosses   = $end_sec >= 86400 ? 1 : 0;
    $end_sec %= 86400;

    return {
        dur_hms          => sprintf('%02d:%02d:00', int($billed / 60), $billed % 60),
        dur_mins         => $billed,
        end_hms          => sprintf('%02d:%02d:%02d', int($end_sec / 3600),
                                    int(($end_sec % 3600) / 60), $end_sec % 60),
        source           => $source,
        crosses_midnight => $crosses,
        elapsed_mins     => $elapsed_min,
        note             => $note,
    };
}

# Internal: insert a completed (status=3) log row for a todo that had no open log.
sub _insert_completed_log {
    my ($c, %args) = @_;
    my ($dbh, $todo, $proj_code) = _todo_ctx($c, $args{record_id});
    my ( $today, $now_hms ) = _clock($c);
    my $est_mins = $args{duration_mins}
                   // eval { $todo->estimated_man_hours * 60 } // 15;
    $est_mins = 15 if $est_mins < 1;
    # MySQL TIME max is 838:59:59. estimated_man_hours of 840 (todo 2103)
    # produced '840:00:00' and DBI rejected the INSERT (audit todo 2312).
    # Use a sane default (30 min) for the no-open-log fallback path instead of
    # trusting potentially-absurd estimated_man_hours.
    if ($est_mins > 8*60) { $est_mins = 30; }
    my $mysql_time_max_mins = (838 * 60) + 59;
    $est_mins = $mysql_time_max_mins if $est_mins > $mysql_time_max_mins;
    my $dur_hms = sprintf('%02d:%02d:00', int($est_mins / 60), $est_mins % 60);

    $dbh->do(
        'INSERT INTO log (todo_record_id, username, sitename, project_code, abstract, details, start_date, due_date, start_time, end_time, time, status, priority, last_mod_by, last_mod_date, group_of_poster, comments) VALUES (?,?,?,?,?,?,?,?,?,?,?,3,?,?,?,?,?)',
        undef,
        $args{record_id}, $args{username}, (eval { $todo->sitename } || ''), $proj_code,
        'Completed: ' . ($todo->subject // ''),
        $args{summary},
        $today, (eval { my $dd = $todo->due_date; $dd ? (ref($dd) ? $dd->ymd : substr("$dd",0,10)) : $today } // $today),
        $now_hms, $now_hms, $dur_hms,
        (eval { $todo->priority } // 5), $args{username}, $today,
        ($c->session->{group} || ''), $args{summary}
    );
    return $dbh->last_insert_id(undef, undef, 'log', 'record_id');
}

# ===========================================================================
# PUBLIC: log_measured_work - record work whose duration another process measured.
#   The commit cycle (Comserv::Util::CommitGate, Controller::Admin::Git) owns a
#   real clock: it knows the AI draft, the reviewer call, the commit and the fix
#   round. close_log cannot be used for it because that closes whichever log the
#   agent has open -- and an agent is usually mid-session on the same todo. So
#   this inserts its OWN completed row and leaves the todo status and any open
#   window untouched.
#   minutes: the measured span (required, clamped to 1..MAX_LOG_MIN).
#   summary: what was done, into log.comments.
#   Returns { success, log_id, duration_mins }.
# ===========================================================================
sub log_measured_work {
    my ($class, $c, %args) = @_;
    my $record_id = $args{record_id} or die "Missing record_id\n";
    my $username  = $args{username} // 'api';
    my $summary   = $args{summary} // '';
    my $mins      = $args{minutes};
    die "Missing minutes\n" unless defined $mins && "$mins" =~ /^\d+$/;
    $mins = 1 if $mins < 1;
    $mins = $MAX_LOG_MIN if $mins > $MAX_LOG_MIN;

    my ($dbh, $todo, $proj_code) = _todo_ctx($c, $record_id);
    my ($today, $now_hms) = _clock($c);

    # Storage clocks are UTC (see the module header), so do the arithmetic in
    # UTC too: a span that starts before midnight belongs to the previous day.
    require DateTime;
    my $end_dt   = DateTime->now(time_zone => 'UTC');
    my $start_dt = $end_dt->clone->subtract(minutes => $mins);
    my $dur_hms  = sprintf('%02d:%02d:00', int($mins / 60), $mins % 60);

    my $abstract = $args{abstract} // ('Measured work: ' . ($todo->subject // ''));
    $abstract = substr($abstract, 0, 250);

    $dbh->do(
        'INSERT INTO log (todo_record_id, username, sitename, project_code, abstract, details, start_date, due_date, start_time, end_time, time, status, priority, last_mod_by, last_mod_date, group_of_poster, comments) VALUES (?,?,?,?,?,?,?,?,?,?,?,3,?,?,?,?,?)',
        undef,
        $record_id, $username, (eval { $todo->sitename } || ''), $proj_code,
        $abstract,
        $summary,
        $start_dt->ymd,
        (eval { my $dd = $todo->due_date; $dd ? (ref($dd) ? $dd->ymd : substr("$dd",0,10)) : $today } // $today),
        $start_dt->strftime('%H:%M:%S'), $now_hms, $dur_hms,
        (eval { $todo->priority } // 5), $username, $today,
        ($c->session->{group} || ''), $summary
    );
    return {
        success       => 1,
        log_id        => $dbh->last_insert_id(undef, undef, 'log', 'record_id'),
        duration_mins => $mins,
    };
}

sub append_open_log_note {
    my ($class, $c, %args) = @_;
    my $record_id = $args{record_id} or return { success => 0, graceful => 1, message => 'Missing record_id' };
    my $text = defined $args{text} ? "$args{text}" : '';
    $text =~ s/\s+$//;
    return { success => 0, graceful => 1, message => 'Empty note' } unless length $text;

    my $result = try {
        my ($dbh, $todo, undef) = _todo_ctx($c, $record_id);
        my $open = _open_log_row($dbh, $record_id);
        return { success => 0, graceful => 1, message => 'No open log on this todo' } unless $open;
        # Only annotate the log this caller opened: a note written into someone
        # else's running clock would be a lie about what they were doing.
        if (defined $args{log_id} && "$args{log_id}" ne "$open->{record_id}") {
            return { success => 0, graceful => 1,
                     message => "Open log is $open->{record_id}, not $args{log_id}" };
        }
        my $line = '[' . ($args{stamp} // 'commit gate') . '] ' . $text;
        $dbh->do(
            "UPDATE log
                SET comments  = CONCAT(COALESCE(comments, ''), IF(COALESCE(comments, '') = '', '', '\\n'), ?),
                    details   = CONCAT(COALESCE(details,  ''), IF(COALESCE(details,  '') = '', '', '\\n'), ?),
                    last_mod_date = CURDATE()
              WHERE record_id = ?",
            undef, $line, $line, $open->{record_id}
        );
        return { success => 1, log_id => $open->{record_id} };
    } catch {
        { success => 0, error => "$_" };
    };
    return $result;
}

# Pack one active row for work_status (AI report + stale-page sync).
sub _status_payload {
    my ($todo, $open_row) = @_;
    my $todo_status = eval { $todo->status } // '';
    my $active = ($open_row || "$todo_status" eq '5') ? 1 : 0;
    my $out = {
        success      => 1,
        record_id    => eval { $todo->record_id } // 0,
        todo_status  => $todo_status,
        active       => $active,
        subject      => (eval { $todo->subject } // ''),
        last_mod_by  => (eval { $todo->last_mod_by } // ''),
    };
    if ($open_row) {
        $out->{log_id}     = $open_row->{record_id};
        $out->{start_time} = $open_row->{start_time} // '';
        $out->{start_date} = $open_row->{start_date} // '';
        $out->{actor}      = $open_row->{username} // '';
        $out->{abstract}   = $open_row->{abstract} // '';
    }
    return $out;
}

# ===========================================================================
# PUBLIC: work_status — read-only. Status 5 = being worked.
#   record_id => one todo
#   no record_id => { success, active => [ ... ] } all open logs / status 5
# ===========================================================================
sub work_status {
    my ($class, $c, %args) = @_;
    my $record_id = $args{record_id};

    my $result = try {
        my $dbh = $c->model('DBEncy')->storage->dbh;

        if ($record_id) {
            my ($dbh2, $todo, undef) = eval { _todo_ctx($c, $record_id) };
            if ($@ && $@ =~ /Todo not found/) {
                return { success => 0, graceful => 1,
                         message => "Todo $record_id not found" };
            }
            die $@ if $@;
            my $open_row = _open_log_row($dbh2, $record_id);
            return _status_payload($todo, $open_row);
        }

        # All currently-being-worked: open log OR todo.status = 5.
        my $rows = $dbh->selectall_arrayref(
            q{
                SELECT t.record_id, t.status, t.subject, t.last_mod_by,
                       l.record_id AS log_id, l.start_time, l.start_date,
                       l.username AS actor, l.abstract
                FROM todo t
                LEFT JOIN log l
                  ON l.todo_record_id = t.record_id
                 AND l.end_time = '00:00:00'
                 AND l.status != 3
                WHERE t.status = 5
                   OR (l.record_id IS NOT NULL)
                ORDER BY t.record_id
            },
            { Slice => {} }
        ) || [];

        my @active;
        my %seen;
        for my $r (@$rows) {
            my $id = $r->{record_id} // next;
            next if $seen{$id}++;
            push @active, {
                record_id   => 0 + $id,
                todo_status => $r->{status} // '',
                active      => 1,
                subject     => $r->{subject} // '',
                last_mod_by => $r->{last_mod_by} // '',
                log_id      => $r->{log_id} ? 0 + $r->{log_id} : undef,
                start_time  => $r->{start_time} // '',
                start_date  => $r->{start_date} // '',
                actor       => $r->{actor} // '',
                abstract    => $r->{abstract} // '',
            };
        }
        return { success => 1, count => scalar(@active), active => \@active };
    } catch {
        die $_;  # caller logs via log_with_details
    };
    return $result;
}

# ===========================================================================
# PUBLIC: toggle_start — UI/API "Start". Does NOT stop an active session.
#   { action => 'opened'|'already_active', log_id, todo_status }
# ===========================================================================
sub toggle_start {
    my ($class, $c, %args) = @_;
    # Starting work is a good moment to clear clocks left open on finished todos.
    __PACKAGE__->reap_orphan_logs($c);
    my $record_id = $args{record_id} or die "Missing record_id\n";
    my $username  = $args{username} // 'api';
    my $summary   = $args{summary} // '';

    my ( $today, $now_hms ) = _clock($c);

    my $result = try {
        my ($dbh, $todo, $proj_code) = _todo_ctx($c, $record_id);

        # Already being worked (status 5 or open log)? Report — do not Stop.
        # Stale ▶ Start and a second API open_log must not kill the session.
        my $open_row = _open_log_row($dbh, $record_id);
        my $todo_status = eval { $todo->status } // '';
        if ($open_row || "$todo_status" eq '5') {
            my $payload = _status_payload($todo, $open_row);
            $payload->{action} = 'already_active';
            $payload->{already_active} = 1;
            return $payload;
        }

        # Not active: open a new log + todo -> 5.
        my $sitename_val = eval { $todo->sitename } || $c->session->{SiteName} || 'CSC';
        my $due_date_val = eval {
            my $dd = $todo->due_date;
            $dd ? (ref($dd) ? $dd->ymd : substr("$dd",0,10)) : $today;
        } // $today;
        $dbh->do(
            'INSERT INTO log (todo_record_id, username, sitename, project_code, abstract, details, start_date, due_date, start_time, end_time, time, status, priority, last_mod_by, last_mod_date, group_of_poster, comments) VALUES (?,?,?,?,?,?,?,?,?,"00:00:00","00:00:00",2,?,?,?,?,?)',
            undef,
            $record_id, $username, $sitename_val, $proj_code,
            'Started: ' . ($todo->subject // ''),
            "Work begun by $username" . (defined $args{note} && length $args{note} ? " [$args{note}]" : ''),
            $today, $due_date_val, $now_hms,
            (eval { $todo->priority } // 5), $username, $today,
            ($c->session->{group} || ''), (eval { $todo->comments } // '')
        );
        my $new_log_id = $dbh->last_insert_id(undef, undef, 'log', 'record_id');
        $dbh->do("UPDATE todo SET status=5, last_mod_by=?, last_mod_date=? WHERE record_id=?",
            undef, $username, $today, $record_id);

        # Soft guidance when Start has no executable work order (todo #2350).
        # Append-only — never wipe comments. UI/API Start both use toggle_start.
        my $desc = eval { $todo->description } // '';
        my $has_work_order = ($desc =~ /ROOT\s+CAUSE|CODER_READY|(?m)^\s*DO\s*:/i) ? 1 : 0;
        unless ($has_work_order) {
            my $cmt = eval { $todo->comments } // '';
            unless ($cmt =~ /WORK_ORDER_NEEDED/) {
                my $hint = "WORK_ORDER_NEEDED: description lacks ROOT/DO/DO NOT/ACCEPT — "
                    . "Director must fill a work order before Coder runs ($today).\n";
                $dbh->do("UPDATE todo SET comments=? WHERE record_id=?",
                    undef, $cmt . $hint, $record_id);
            }
        }

        return { success => 1, action => 'opened', log_id => ($new_log_id // 0),
                 todo_status => 5, already_active => 0,
                 work_order_missing => $has_work_order ? 0 : 1 };
    } catch {
        die $_;  # caller logs via log_with_details (audit trail requirement)
    };
    return $result;
}

# A recurring template is the clock. Stop/Done must not close it.
# The log row for that calendar day is the lock.
sub _is_occurrence_template {
    my ($todo) = @_;
    return 0 unless $todo;
    return 1 if eval { $todo->is_recurring };
    my $comments = eval { $todo->comments } // '';
    return $comments =~ /hk_day_slot:/ ? 1 : 0;
}

sub occurrence_lock_marker {
    my ($class, $date) = @_;
    return undef unless defined $date && $date =~ /^(\d{4}-\d{2}-\d{2})$/;
    return "occurrence_lock:$1";
}

sub locked_on_date {
    my ($class, $c, $date, $ids) = @_;
    my $marker = $class->occurrence_lock_marker($date) or return {};
    my @ids = grep { defined $_ && $_ =~ /^\d+$/ } @{ $ids || [] };
    return {} unless @ids && $c;
    my $dbh = eval { $c->model('DBEncy')->storage->dbh };
    return {} unless $dbh;
    my $in = join(',', @ids);
    my $sth = $dbh->prepare(
        "SELECT DISTINCT todo_record_id FROM log WHERE comments LIKE ? AND todo_record_id IN ($in)"
    );
    $sth->execute('%' . $marker . '%');
    my %locked;
    while ( my ($id) = $sth->fetchrow_array ) {
        $locked{$id} = 1;
    }
    return \%locked;
}

# Write one completed log for this calendar day. Do not change the template
# status to done, and do not replace the template comments.
sub lock_occurrence {
    my ($class, $c, %args) = @_;
    my $record_id = $args{record_id} or die "Missing record_id\n";
    my $username  = $args{username} // 'api';
    my $kind      = ($args{kind} // '') eq 'stop' ? 'stop' : 'done';
    my ( $today, $now_hms ) = _clock($c);
    my $lock_date = $class->occurrence_lock_marker($args{lock_date})
        ? $args{lock_date}
        : $today;
    my $marker = $class->occurrence_lock_marker($lock_date);

    my $result = try {
        my ($dbh, $todo, $proj_code) = _todo_ctx($c, $record_id);
        die "Not a recurring occurrence\n" unless _is_occurrence_template($todo);

        my $existing = $dbh->selectrow_hashref(
            'SELECT record_id FROM log WHERE todo_record_id=? AND comments LIKE ? LIMIT 1',
            undef, $record_id, '%' . $marker . '%'
        );
        my $st = eval { $todo->status } // '';
        if ("$st" eq '5') {
            $dbh->do(
                'UPDATE todo SET status=1, last_mod_by=?, last_mod_date=? WHERE record_id=?',
                undef, $username, $today, $record_id
            );
            $st = 1;
        }
        if ($existing) {
            return {
                success => 1, already_locked => 1, locked => 1,
                log_id => $existing->{record_id}, lock_date => $lock_date,
                todo_status => $st,
            };
        }

        my $summary = $args{summary} // '';
        $summary = ($kind eq 'stop' ? 'Stopped' : 'Done')
            . " $lock_date: " . ($todo->subject // '')
            if $summary eq '';
        $summary .= " [$args{note}]" if defined $args{note} && length $args{note};
        my $log_comments = "$marker $kind\n$summary";

        my $open_row = _open_log_row($dbh, $record_id);
        if ($open_row) {
            my ($dur_hms, $dur_mins) = _duration_hms(
                $open_row->{start_time}, $now_hms, $open_row->{start_date}, $lock_date
            );
            # A log left open for half a day or more is not a work session: the
            # window was closed instead of the clock. Record the close honestly and
            # bill nothing rather than inventing hours (Shanta, 2026-11-04).
            if ($dur_mins > 720) {
                $log_comments .= "\nauto-closed stale log: $dur_mins min elapsed, 0 billed";
                $dur_hms  = '00:00:00';
                $dur_mins = 0;
            }
            $dbh->do(
                'UPDATE log SET end_time=?, time=?, status=3, last_mod_by=?, last_mod_date=?, start_date=?, comments=? WHERE record_id=?',
                undef, $now_hms, $dur_hms, $username, $today, $lock_date, $log_comments, $open_row->{record_id}
            );
            return {
                success => 1, locked => 1, log_id => $open_row->{record_id},
                lock_date => $lock_date, duration_mins => $dur_mins, todo_status => $st,
            };
        }

        $dbh->do(
            'INSERT INTO log (todo_record_id, username, sitename, project_code, abstract, details, start_date, due_date, start_time, end_time, time, status, priority, last_mod_by, last_mod_date, group_of_poster, comments) VALUES (?,?,?,?,?,?,?,?,?,?,?,3,?,?,?,?,?)',
            undef,
            $record_id, $username, (eval { $todo->sitename } || ''), $proj_code,
            "Locked $lock_date: " . ($todo->subject // ''),
            $summary,
            $lock_date, $lock_date,
            $now_hms, $now_hms, '00:01:00',
            (eval { $todo->priority } // 5), $username, $today,
            ($c->session->{group} || ''), $log_comments
        );
        my $new_id = $dbh->last_insert_id(undef, undef, 'log', 'record_id');
        return {
            success => 1, locked => 1, log_id => ($new_id // 0),
            lock_date => $lock_date, duration_mins => 1, todo_status => $st,
        };
    } catch {
        die $_;
    };
    return $result;
}

# ===========================================================================
# PUBLIC: close_log — stop work WITHOUT marking done. Graceful when no log
# is open (returns graceful flag; caller logs at warn, never error).
# A recurring template is locked to lock_date (or viewer today) instead.
#   { success, log_id, duration_mins, todo_status } or { success=>0, graceful=>1 }
# ===========================================================================
sub close_log {
    my ($class, $c, %args) = @_;
    # A todo already at status 3 must never keep an open clock; sweep those first.
    __PACKAGE__->reap_orphan_logs($c);
    my $record_id = $args{record_id} or die "Missing record_id\n";
    my $username  = $args{username} // 'api';
    my $summary   = $args{summary} // '';

    my ( $today, $now_hms ) = _clock($c);

    my $result = try {
        my ($dbh, $todo, undef) = eval { _todo_ctx($c, $record_id) };
        if ($@ && $@ =~ /Todo not found/) {
            # Bad record_id from the caller — a client error, not a server
            # fault. Graceful so it warns instead of creating an error-audit
            # todo (todo 2249: probe with record_id 999999).
            return { success => 0, graceful => 1,
                     message => "Todo $record_id not found" };
        }
        die $@ if $@;
        $todo or die "Todo not found\n";

        if ( _is_occurrence_template($todo) ) {
            return $class->lock_occurrence($c,
                record_id => $record_id,
                username  => $username,
                summary   => $summary,
                note      => $args{note},
                lock_date => $args{lock_date},
                kind      => 'stop',
            );
        }

        my $open_row = _open_log_row($dbh, $record_id);
        unless ($open_row) {
            # Graceful: nothing open to close. NOT an error condition.
            # Status 5 with no log is a stuck "being worked" row (stale page /
            # agent never closed). Clear it to idle (2) so Stop actually recovers.
            my $st = eval { $todo->status } // '';
            if ("$st" eq '5') {
                $dbh->do("UPDATE todo SET status=2, last_mod_by=?, last_mod_date=? WHERE record_id=?",
                    undef, $username, $today, $record_id);
                return { success => 1, graceful => 1, recovered => 1, todo_status => 2,
                         message => "No open log for todo $record_id; cleared stuck status 5 -> 2" };
            }
            return { success => 0, graceful => 1, todo_status => $st,
                     message => "No open log found for todo $record_id" };
        }

        my $win = $class->close_log_window(
            start_time     => $open_row->{start_time},
            now_hms        => $now_hms,
            start_date     => $open_row->{start_date},
            today          => $today,
            requested_mins => $args{duration_mins},
        );
        my ($dur_hms, $dur_mins) = ($win->{dur_hms}, $win->{dur_mins});
        my $close_summary = $summary ne '' ? $summary
                            : ("Stopped: " . ($todo->subject // '') . " after ${dur_mins} min by $username");
        $close_summary .= " [$args{note}]" if defined $args{note} && length $args{note};
        $close_summary .= ' [' . $win->{note} . ']' if $win->{note};
        # preserve_comments: APPEND the close summary instead of replacing the
        # comments. The commit gate writes into the running log (blocked attempts)
        # and the ledger todo keeps its finding lines in comments; a plain replace
        # erases both the moment the cycle it was serving commits.
        my $keep = $args{preserve_comments} ? 1 : 0;
        my $log_cur  = $keep ? ($open_row->{comments} // '') : '';
        # _open_log_row does not select comments; read them when appending.
        if ($keep && !length $log_cur) {
            $log_cur = $dbh->selectrow_array(
                "SELECT COALESCE(comments, '') FROM log WHERE record_id = ?", undef, $open_row->{record_id}
            ) // '';
        }
        my $todo_cur = $keep ? eval { $todo->comments } // '' : '';
        my $log_comments  = $keep
            ? join("\n", grep { length } ($log_cur,  $close_summary))
            : $close_summary;
        my $todo_comments = $keep
            ? join("\n", grep { length } ($todo_cur, $close_summary))
            : $close_summary;
        # A ledger todo accumulates a line per cycle; keep the tail bounded.
        $log_comments  = substr($log_comments,  -8000) if length($log_comments)  > 8000;
        $todo_comments = substr($todo_comments, -8000) if length($todo_comments) > 8000;

        $dbh->do(
            'UPDATE log SET end_time=?, time=?, status=3, last_mod_by=?, last_mod_date=?, comments=? WHERE record_id=?',
            undef, $win->{end_hms}, $dur_hms, $username, $today, $log_comments, $open_row->{record_id}
        );
        # Summary ALSO into the todo comments.
        $dbh->do("UPDATE todo SET status=2, last_mod_by=?, last_mod_date=?, comments=? WHERE record_id=?",
            undef, $username, $today, $todo_comments, $record_id);

        return { success => 1, log_id => $open_row->{record_id}, duration_mins => $dur_mins,
                 todo_status => 2 };
    } catch {
        die $_;  # caller logs via log_with_details
    };
    return $result;
}

# ===========================================================================
# PUBLIC: done_with_log — mark DONE (status 3). Closes any open log with the
# summary; if none open, inserts a completed log. Summary lives in the LOG;
# the todo status becomes 3.
#   { success, log_closed, todo_status } or { already_done => 1 }
# ===========================================================================
sub done_with_log {
    my ($class, $c, %args) = @_;
    my $record_id = $args{record_id} or die "Missing record_id\n";
    my $username  = $args{username} // 'api';
    my $summary   = $args{summary} // '';

    my ( $today, $now_hms ) = _clock($c);

    my $result = try {
        my ($dbh, $todo, undef) = _todo_ctx($c, $record_id);

        if ( _is_occurrence_template($todo) ) {
            return $class->lock_occurrence($c,
                record_id => $record_id,
                username  => $username,
                summary   => $summary,
                note      => $args{note},
                lock_date => $args{lock_date},
                kind      => 'done',
            );
        }

        my $done_summary = $summary ne '' ? $summary
                           : ('Done: ' . ($todo->subject // '') . " by $username");
        $done_summary .= " [$args{note}]" if defined $args{note} && length $args{note};

        my $open_row = _open_log_row($dbh, $record_id);
        my $todo_status = eval { $todo->status } // '';

        # Already done and no running log: report, do not insert a second log.
        if ("$todo_status" eq '3' && !$open_row) {
            return { success => 1, already_done => 1, log_closed => 0, todo_status => 3 };
        }

        my $log_closed = 0;
        if ($open_row) {
            my ($dur_hms, $dur_mins) = _duration_hms($open_row->{start_time}, $now_hms);
            $dbh->do(
                'UPDATE log SET end_time=?, time=?, status=3, last_mod_by=?, last_mod_date=?, comments=? WHERE record_id=?',
                undef, $now_hms, $dur_hms, $username, $today, $done_summary, $open_row->{record_id}
            );
            $log_closed = 1;
        } else {
            _insert_completed_log($c,
                record_id => $record_id, username => $username,
                summary   => $done_summary,
                duration_mins => $args{duration_mins});
        }

        $dbh->do("UPDATE todo SET status=3, last_mod_by=?, last_mod_date=? WHERE record_id=?",
            undef, $username, $today, $record_id);

        return { success => 1, log_closed => $log_closed, todo_status => 3,
                 already_done => ("$todo_status" eq '3') ? 1 : 0 };
    } catch {
        die $_;  # caller logs via log_with_details
    };
    return $result;
}

__PACKAGE__->meta->make_immutable;
1;
