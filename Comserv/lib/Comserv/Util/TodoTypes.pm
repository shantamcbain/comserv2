package Comserv::Util::TodoTypes;

use strict;
use warnings;
use Exporter 'import';
use DateTime;

our @EXPORT_OK = qw(
    TODO_TYPES TODO_TYPE_LABELS TODO_TYPE_ICONS
    RECURRENCE_RULES RECURRENCE_RULE_LABELS
    is_valid_todo_type is_valid_recurrence_rule
    todo_type_icon todo_type_label
    recurrence_label recurring_matches_date
    is_calendar_fixture
);

# All valid todo types — add new types here, never in the DB schema.
# Values are the keys stored in todo.todo_type.
use constant TODO_TYPES => [qw(task appointment event meeting reminder)];

# Human-readable labels for each type
use constant TODO_TYPE_LABELS => {
    task        => 'Task',
    appointment => 'Appointment',
    event       => 'Event',
    meeting     => 'Meeting',
    reminder    => 'Reminder',
};

# Display icons (emoji) per type — used in badges and calendar cells
use constant TODO_TYPE_ICONS => {
    task        => '',
    appointment => "\x{1F4CC}",    # 📌
    event       => "\x{1F382}",    # 🎂  (birthday / calendar event)
    meeting     => "\x{1F91D}",    # 🤝
    reminder    => "\x{1F514}",    # 🔔
};

# All valid recurrence rules — add new cadences here.
# Values are the keys stored in todo.recurrence_rule.
use constant RECURRENCE_RULES => [qw(daily weekdays weekly biweekly monthly yearly)];

# Human-readable labels for recurrence rules
use constant RECURRENCE_RULE_LABELS => {
    daily     => 'Every Day',
    weekdays  => 'Weekdays (Mon–Fri)',
    weekly    => 'Every Week',
    biweekly  => 'Every Two Weeks',
    monthly   => 'Every Month',
    yearly    => 'Every Year',
};

# ── Helpers ──────────────────────────────────────────────────────────────────

sub is_valid_todo_type {
    my ($type) = @_;
    return 0 unless defined $type && length $type;
    my %valid = map { $_ => 1 } @{ +TODO_TYPES };
    return $valid{lc $type} ? 1 : 0;
}

sub is_valid_recurrence_rule {
    my ($rule) = @_;
    return 0 unless defined $rule && length $rule;
    my %valid = map { $_ => 1 } @{ +RECURRENCE_RULES };
    return $valid{lc $rule} ? 1 : 0;
}

sub todo_type_icon {
    my ($type) = @_;
    return '' unless defined $type;
    return TODO_TYPE_ICONS->{ lc $type } // '';
}

sub todo_type_label {
    my ($type) = @_;
    return 'Task' unless defined $type && length $type;
    return TODO_TYPE_LABELS->{ lc $type } // ucfirst(lc $type);
}

# Lunch, breaks, appointments, meetings — calendar fixtures, not work.
# Daily Plan priorities must never surface these.
sub is_calendar_fixture {
    my ($h) = @_;
    return 0 unless $h && ref($h) eq 'HASH';
    my $type = lc($h->{todo_type} // '');
    return 1 if $type =~ /^(appointment|meeting|event|reminder)$/;
    my $subj = $h->{subject} // '';
    return 1 if $subj =~ /\b(lunch|break|standup|daily\.?standup|morning\s*break|afternoon\s*break)\b/i;
    return 0;
}

sub recurrence_label {
    my ($rule) = @_;
    return '' unless defined $rule && length $rule;
    return RECURRENCE_RULE_LABELS->{ lc $rule } // ucfirst(lc $rule);
}

sub _get_todo_start_date_str {
    my ($todo) = @_;
    return '' unless $todo->can('start_date') && defined $todo->start_date;
    my $sr = $todo->start_date;
    my $sd = ref($sr) ? $sr->ymd : "$sr";
    return length($sd) >= 10 ? substr($sd, 0, 10) : '';
}

sub recurring_matches_date {
    my ($todo, $date_str) = @_;
    return 0 unless $date_str && $date_str =~ /^(\d{4})-(\d{2})-(\d{2})$/;
    my ($y, $m, $d) = ($1, $2+0, $3+0);

    my $rule = '';
    if ($todo->can('recurrence_rule') && defined $todo->recurrence_rule) {
        $rule = lc($todo->recurrence_rule);
    }
    $rule =~ s/^\s+//;
    $rule =~ s/\s+$//;
    $rule =~ s/^rrule://;

    return 1 unless $rule;

    # RFC-style RRULE (FREQ=DAILY, FREQ=WEEKLY;BYDAY=WE, FREQ=MONTHLY;INTERVAL=3, ...)
    # Reused by calendar / daily-plan / My day. Unknown FREQ still matches (legacy).
    if ($rule =~ /freq=/) {
        return _rrule_matches_date($todo, $date_str, $y, $m, $d, $rule);
    }

    if ($rule eq 'daily') {
        return 1;
    } elsif ($rule eq 'weekdays') {
        my $dow = eval { DateTime->new(year => $y, month => $m, day => $d)->day_of_week };
        return ($dow && $dow >= 1 && $dow <= 5) ? 1 : 0;
    } elsif ($rule eq 'weekly' || $rule eq 'biweekly') {
        my $sd = _get_todo_start_date_str($todo);
        return 1 unless $sd && $sd =~ /^(\d{4})-(\d{2})-(\d{2})$/;
        my ($sy, $sm, $sday) = ($1, $2+0, $3+0);
        my $anchor_dt = eval { DateTime->new(year => $sy, month => $sm, day => $sday) };
        my $target_dt = eval { DateTime->new(year => $y,  month => $m,  day => $d)  };
        return 1 unless $anchor_dt && $target_dt;
        return 0 unless $anchor_dt->day_of_week == $target_dt->day_of_week;
        if ($rule eq 'weekly') {
            return 1;
        } else {
            my $days_diff = abs($target_dt->delta_days($anchor_dt)->delta_days);
            my $weeks = int($days_diff / 7);
            return ($weeks % 2 == 0) ? 1 : 0;
        }
    } elsif ($rule eq 'monthly') {
        my $sd = _get_todo_start_date_str($todo);
        return 1 unless $sd && $sd =~ /^\d{4}-\d{2}-(\d{2})$/;
        return ($d == $1+0) ? 1 : 0;
    } elsif ($rule eq 'yearly') {
        my $sd = _get_todo_start_date_str($todo);
        return 1 unless $sd && $sd =~ /^\d{4}-(\d{2})-(\d{2})$/;
        return ($m == $1+0 && $d == $2+0) ? 1 : 0;
    }

    return 1;
}

sub _rrule_warn {
    my ($msg) = @_;
    warn "Comserv::Util::TodoTypes: $msg\n";
}

# Parse a BYDAY list into { ord => N|undef, dow => 1-7 } entries.
# Unparsable tokens are returned separately so the caller can fall back
# instead of matching against an empty set.
sub _parse_byday_tokens {
    my ($byday) = @_;
    my %map = (mo => 1, tu => 2, we => 3, th => 4, fr => 5, sa => 6, su => 7);
    my (@ok, @bad);
    for my $raw (split /,/, $byday // '') {
        my $tok = $raw;
        $tok =~ s/^\s+//;
        $tok =~ s/\s+$//;
        next unless length $tok;
        if ($tok =~ /^(-?\d+)?(mo|tu|we|th|fr|sa|su)$/) {
            my $ord = (defined $1 && $1 ne '') ? $1 + 0 : undef;
            push @ok, { ord => $ord, dow => $map{$2} };
        } else {
            push @bad, $raw;
        }
    }
    return (\@ok, \@bad);
}

# Parse BYMONTHDAY (1-31 or -1..-31). Invalid tokens are reported separately.
sub _parse_bymonthday_tokens {
    my ($raw) = @_;
    my (@ok, @bad);
    for my $tok (split /,/, $raw // '') {
        $tok =~ s/^\s+//;
        $tok =~ s/\s+$//;
        next unless length $tok;
        if ($tok =~ /^-?[1-9]\d*$/ && abs($tok) >= 1 && abs($tok) <= 31) {
            push @ok, $tok + 0;
        } else {
            push @bad, $tok;
        }
    }
    return (\@ok, \@bad);
}

# Day-of-month for the Nth weekday (dow 1=Mon..7=Sun) in a month. ord may be
# negative (e.g. -1 = last). Undef if that week does not exist in the month.
sub _nth_weekday_day_of_month {
    my ($year, $month, $ord, $dow) = @_;
    return unless $ord && $dow && $ord != 0;
    if ($ord > 0) {
        my $first = eval { DateTime->new(year => $year, month => $month, day => 1) } or return;
        my $delta = $dow - $first->day_of_week;
        $delta += 7 if $delta < 0;
        my $day = 1 + $delta + 7 * ($ord - 1);
        my $last = DateTime->last_day_of_month(year => $year, month => $month)->day;
        return ($day <= $last) ? $day : undef;
    }
    my $last_dt = eval { DateTime->last_day_of_month(year => $year, month => $month) } or return;
    my $delta = $last_dt->day_of_week - $dow;
    $delta += 7 if $delta < 0;
    my $day = $last_dt->day - $delta - 7 * (abs($ord) - 1);
    return ($day >= 1) ? $day : undef;
}

sub _nth_weekday_day_of_year {
    my ($year, $ord, $dow) = @_;
    return unless $ord && $dow && $ord != 0;
    if ($ord > 0) {
        my $first = eval { DateTime->new(year => $year, month => 1, day => 1) } or return;
        my $delta = $dow - $first->day_of_week;
        $delta += 7 if $delta < 0;
        my $day_of_year = 1 + $delta + 7 * ($ord - 1);
        my $is_leap = DateTime->new(year => $year, month => 1, day => 1)->is_leap_year;
        my $max = $is_leap ? 366 : 365;
        return ($day_of_year <= $max) ? $day_of_year : undef;
    }
    my $last = eval { DateTime->new(year => $year, month => 12, day => 31) } or return;
    my $delta = $last->day_of_week - $dow;
    $delta += 7 if $delta < 0;
    my $day_of_year = $last->day_of_year - $delta - 7 * (abs($ord) - 1);
    return ($day_of_year >= 1) ? $day_of_year : undef;
}

sub _monthday_in_month {
    my ($dt, $n) = @_;
    return 0 unless $dt && $n;
    if ($n > 0) {
        return $dt->day == $n ? 1 : 0;
    }
    if ($n < 0) {
        my $last = DateTime->last_day_of_month(year => $dt->year, month => $dt->month)->day;
        return $dt->day == ($last + $n + 1) ? 1 : 0;
    }
    return 0;
}

# True when $target_dt is the Nth (or last) weekday described by @$byday
# within the month (or, if $in_year, the year).
sub _ordinal_byday_matches {
    my ($target_dt, $byday, $in_year) = @_;
    my $y = $target_dt->year;
    my $m = $target_dt->month;
    for my $b (@$byday) {
        my $ord = $b->{ord};
        next unless defined $ord && $ord != 0;
        if ($in_year) {
            my $doy = _nth_weekday_day_of_year($y, $ord, $b->{dow});
            return 1 if defined $doy && $target_dt->day_of_year == $doy;
        } else {
            my $dom = _nth_weekday_day_of_month($y, $m, $ord, $b->{dow});
            return 1 if defined $dom && $target_dt->day == $dom;
        }
    }
    return 0;
}

sub _rrule_matches_date {
    my ($todo, $date_str, $y, $m, $d, $rule, $opt) = @_;
    $opt ||= {};
    my %p;
    for my $part (split /;/, $rule) {
        next unless defined $part && $part ne '';
        my ($k, $v) = split /=/, $part, 2;
        next unless defined $k && defined $v;
        $p{$k} = $v;
    }
    my $freq = $p{freq} || '';
    my $interval = ($p{interval} && $p{interval} =~ /^[1-9]\d*$/) ? $p{interval} + 0 : 1;

    if ($p{until}) {
        my $u = $p{until};
        $u = "$1-$2-$3" if $u =~ /^(\d{4})(\d{2})(\d{2})/;
        return 0 if $u =~ /^\d{4}-\d{2}-\d{2}$/ && $date_str gt $u;
    }

    my $sd = _get_todo_start_date_str($todo);
    return 0 if $sd && $date_str lt $sd;

    my $target_dt = eval { DateTime->new(year => $y, month => $m, day => $d) };
    return 0 unless $target_dt;

    my ($anchor_dt, $sy, $sm, $sday);
    if ($sd && $sd =~ /^(\d{4})-(\d{2})-(\d{2})$/) {
        ($sy, $sm, $sday) = ($1, $2+0, $3+0);
        $anchor_dt = eval { DateTime->new(year => $sy, month => $sm, day => $sday) };
    }

    my $matches = _rrule_matches_freq(
        $freq, $interval, \%p, $target_dt, $anchor_dt, $sy, $sm, $sday, $date_str
    );
    return 0 unless $matches;

    # COUNT is 1-based from the series start. Walk matching dates so a later
    # occurrence past COUNT is excluded.
    if (!$opt->{skip_count} && $p{count} && $p{count} =~ /^[1-9]\d*$/ && $anchor_dt) {
        my $limit = $p{count} + 0;
        my $n = _rrule_count_upto($todo, $rule, $anchor_dt, $target_dt);
        return 0 if $n == 0 || $n > $limit;
    }

    return 1;
}

sub _rrule_count_upto {
    my ($todo, $rule, $anchor_dt, $target_dt) = @_;
    my $n = 0;
    my $cursor = $anchor_dt->clone;
    my $guard = 0;
    while (DateTime->compare($cursor, $target_dt) <= 0) {
        last if ++$guard > 40000;
        my $cs = $cursor->ymd;
        if (_rrule_matches_date($todo, $cs, $cursor->year, $cursor->month, $cursor->day, $rule, { skip_count => 1 })) {
            $n++;
        }
        $cursor->add(days => 1);
    }
    if ($guard > 40000) {
        _rrule_warn("COUNT walk exceeded 40000 days from " . $anchor_dt->ymd . " to " . $target_dt->ymd);
    }
    return $n;
}

sub _rrule_matches_freq {
    my ($freq, $interval, $p, $target_dt, $anchor_dt, $sy, $sm, $sday, $date_str) = @_;
    my $dow = $target_dt->day_of_week;    # 1=Mon .. 7=Sun

    if ($freq eq 'daily') {
        return 1 if $interval == 1;
        return 0 unless $anchor_dt;
        my $days = $anchor_dt->delta_days($target_dt)->delta_days;
        return ($days % $interval == 0) ? 1 : 0;
    }

    if ($freq eq 'weekly') {
        if ($p->{byday}) {
            my ($ok, $bad) = _parse_byday_tokens($p->{byday});
            if (@$bad) {
                _rrule_warn("unparsable BYDAY token(s) '@{[join(',', @$bad)]}' in WEEKLY RRULE; falling back");
            }
            my @dows;
            if (@$ok) {
                # WEEKLY uses the weekday; an ordinal (1MO) is ignored here.
                my %seen;
                @dows = grep { !$seen{$_}++ } map { $_->{dow} } @$ok;
            } elsif ($anchor_dt) {
                @dows = ($anchor_dt->day_of_week);
            } else {
                # Do not leave the allowed set empty so the rule never matches.
                return 1 if $interval == 1;
                return 0 unless $anchor_dt;
            }
            my %want = map { $_ => 1 } @dows;
            return 0 unless $want{$dow};
        } else {
            return 0 unless $anchor_dt && $anchor_dt->day_of_week == $dow;
        }
        return 1 if $interval == 1;
        return 0 unless $anchor_dt;
        my $a_mon = $anchor_dt->clone->subtract(days => $anchor_dt->day_of_week - 1);
        my $t_mon = $target_dt->clone->subtract(days => $target_dt->day_of_week - 1);
        my $weeks = int($a_mon->delta_days($t_mon)->delta_days / 7);
        return ($weeks % $interval == 0) ? 1 : 0;
    }

    if ($freq eq 'monthly') {
        return 0 unless _monthly_day_ok($p, $target_dt, $sday);
        return 1 if $interval == 1;
        return 0 unless defined $sy;
        my $months = ($target_dt->year - $sy) * 12 + ($target_dt->month - $sm);
        return ($months >= 0 && $months % $interval == 0) ? 1 : 0;
    }

    if ($freq eq 'yearly') {
        return 0 unless _yearly_day_ok($p, $target_dt, $sm, $sday);
        return 1 if $interval == 1;
        return 0 unless defined $sy;
        my $years = $target_dt->year - $sy;
        return ($years >= 0 && $years % $interval == 0) ? 1 : 0;
    }

    # Unknown FREQ: preserve the previous "match any date" behaviour.
    return 1;
}

sub _monthly_day_ok {
    my ($p, $target_dt, $sday) = @_;
    my $monthday_ok = 0;

    my ($mdays, $mbad);
    if ($p->{bymonthday}) {
        ($mdays, $mbad) = _parse_bymonthday_tokens($p->{bymonthday});
        if (@$mbad) {
            _rrule_warn("unparsable BYMONTHDAY token(s) '@{[join(',', @$mbad)]}' in MONTHLY RRULE; falling back");
        }
        if (!@$mdays) {
            push @$mdays, $sday if $sday;
        }
        if (@$mdays) {
            my $hit = 0;
            $hit ||= _monthday_in_month($target_dt, $_) for @$mdays;
            return 0 unless $hit;
            $monthday_ok = 1;
        }
    }

    if ($p->{byday}) {
        my ($ok, $bad) = _parse_byday_tokens($p->{byday});
        if (@$bad) {
            _rrule_warn("unparsable BYDAY token(s) '@{[join(',', @$bad)]}' in MONTHLY RRULE; falling back");
        }
        if (!@$ok) {
            # Fall back to the start day-of-month rather than an empty set.
            return ($sday && $target_dt->day == $sday) ? 1 : 0;
        }
        my $has_ord = grep { defined $_->{ord} && $_->{ord} != 0 } @$ok;
        if ($has_ord) {
            return _ordinal_byday_matches($target_dt, $ok, 0) ? 1 : 0;
        }
        # Plain BYDAY=MO,FR: every such weekday in the month.
        my %want = map { $_->{dow} => 1 } @$ok;
        return $want{ $target_dt->day_of_week } ? 1 : 0;
    }

    return 1 if $monthday_ok;
    # No BYDAY / no usable BYMONTHDAY: same day-of-month as the series start.
    return 0 unless $sday;
    return ($target_dt->day == $sday) ? 1 : 0;
}

sub _yearly_day_ok {
    my ($p, $target_dt, $sm, $sday) = @_;
    my $monthday_ok = 0;

    if ($p->{bymonth}) {
        my %months;
        for my $tok (split /,/, $p->{bymonth}) {
            $tok =~ s/^\s+//;
            $tok =~ s/\s+$//;
            $months{ $tok + 0 } = 1 if $tok =~ /^([1-9]|1[0-2])$/;
        }
        if (%months) {
            return 0 unless $months{ $target_dt->month };
        } else {
            _rrule_warn("unparsable BYMONTH token(s) '$p->{bymonth}' in YEARLY RRULE; falling back");
            return 0 unless defined $sm && $target_dt->month == $sm;
        }
    }

    my ($mdays, $mbad);
    if ($p->{bymonthday}) {
        ($mdays, $mbad) = _parse_bymonthday_tokens($p->{bymonthday});
        if (@$mbad) {
            _rrule_warn("unparsable BYMONTHDAY token(s) '@{[join(',', @$mbad)]}' in YEARLY RRULE; falling back");
        }
        if (!@$mdays && $sday) {
            push @$mdays, $sday;
        }
        if (@$mdays) {
            my $hit = 0;
            $hit ||= _monthday_in_month($target_dt, $_) for @$mdays;
            return 0 unless $hit;
            $monthday_ok = 1;
        }
    }

    if ($p->{byday}) {
        my ($ok, $bad) = _parse_byday_tokens($p->{byday});
        if (@$bad) {
            _rrule_warn("unparsable BYDAY token(s) '@{[join(',', @$bad)]}' in YEARLY RRULE; falling back");
        }
        if (!@$ok) {
            return (defined $sm && $target_dt->month == $sm && $target_dt->day == $sday) ? 1 : 0;
        }
        my $has_ord = grep { defined $_->{ord} && $_->{ord} != 0 } @$ok;
        if ($has_ord) {
            # With BYMONTH, ordinals are the Nth weekday of that month;
            # without it, the Nth weekday of the year.
            my $in_year = $p->{bymonth} ? 0 : 1;
            return _ordinal_byday_matches($target_dt, $ok, $in_year) ? 1 : 0;
        }
        my %want = map { $_->{dow} => 1 } @$ok;
        return $want{ $target_dt->day_of_week } ? 1 : 0;
    }

    return 1 if $monthday_ok;
    # Default: same month and day as the series start (BYMONTH already applied).
    return 0 unless defined $sday;
    if (!$p->{bymonth}) {
        return 0 unless defined $sm && $target_dt->month == $sm;
    }
    return ($target_dt->day == $sday) ? 1 : 0;
}

1;
