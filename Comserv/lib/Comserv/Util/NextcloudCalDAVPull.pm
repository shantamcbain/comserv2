package Comserv::Util::NextcloudCalDAVPull;

use strict;
use warnings;

use DateTime;
use DateTime::TimeZone;
use Encode qw(decode_utf8);
use URI::Escape qw(uri_unescape);
use Comserv::Util::CalendarFeed;
use Comserv::Util::NextcloudAdmin;
use Comserv::Util::NextcloudBindings;

# Pull step, Nextcloud -> Comserv (#2892, Dec 8 2026).
#
# For each enabled pull binding (calendar_binding, direction pull/both):
#   * calendar-query the calendar for VEVENTs in the feed window
#     (CalendarFeed PAST_DAYS back, FUTURE_DAYS ahead; recurring series that
#     overlap the window are included);
#   * skip objects the push owns: UID ending in @comserv, or named
#     todo-<n>.ics / event-<n>.ics  (no echo);
#   * new object  -> create a todo owned by the binding (sitename, username,
#     project, todo_type) and record it in calendar_sync_map by Nextcloud UID +
#     etag + href. That object becomes the CANONICAL calendar copy of the todo:
#     the push updates it in place and never makes a todo-<n> duplicate;
#   * same etag   -> nothing;
#   * new etag    -> update ONLY the mapped fields of that todo;
#   * object gone -> never delete the todo; append one comment proposing what
#     to do, and mark the map row (etag REMOTE-DELETED) so the push does not
#     re-create it.
# Mapped fields: SUMMARY -> subject; DESCRIPTION (+ LOCATION line) ->
# description; DTSTART/DTEND/DURATION (TZID-correct, stored as America/Vancouver
# wall clock like every other todo) -> start_date, due_date, scheduled_date,
# time_of_day, scheduled_start, scheduled_end, is_fixed; RRULE ->
# is_recurring / recurrence_rule when it is a plain KEY=VALUE rule.
# Todo rows are created with the same columns/defaults as POST /api/todo/create.

my $CF = 'Comserv::Util::CalendarFeed';
my $B  = 'Comserv::Util::NextcloudBindings';
our $LOCAL_TZ = 'America/Vancouver';
our $REMOTE_DELETED = 'REMOTE-DELETED';
our $POSTER = 'nextcloud_sync';
my %RRULE_FREQ = map { $_ => 1 } qw(SECONDLY MINUTELY HOURLY DAILY WEEKLY MONTHLY YEARLY);

# ---------------------------------------------------------------- parsing

sub _unescape_text {
    my ($v) = @_;
    return '' unless defined $v;
    $v =~ s/\\([nN])/\n/g;
    $v =~ s/\\([,;\\])/$1/g;
    return $v;
}

# VEVENTs of one iCalendar text: [ { NAME => { value, params{} } , ... } ]
sub parse_ics {
    my ($class, $text) = @_;
    return [] unless defined $text;
    $text =~ s/\r\n?/\n/g;
    $text =~ s/\n[ \t]//g;              # unfold
    my (@ev, $cur, $depth);
    for my $line (split /\n/, $text) {
        if ($line =~ /\ABEGIN:VEVENT\s*\z/i) { $cur = { _other => [] }; $depth = 0; next }
        next unless $cur;
        if ($line =~ /\ABEGIN:/i) { $depth++; next }
        if ($line =~ /\AEND:VEVENT\s*\z/i && !$depth) { push @ev, $cur; undef $cur; next }
        if ($line =~ /\AEND:/i) { $depth-- if $depth; next }
        next if $depth;                   # inside VALARM etc.
        my ($head, $value) = $line =~ /\A([^:]+):(.*)\z/s or next;
        my ($name, @p) = split /;/, $head;
        my %params = map { my ($k, $v) = split /=/, $_, 2; (uc($k // '') => do { (my $x = $v // '') =~ s/\A"|"\z//g; $x }) } @p;
        $name = uc $name;
        if ($name eq 'EXDATE' || $name eq 'RDATE') { push @{ $cur->{_other} }, $name; next }
        $cur->{$name} //= { value => $value, params => \%params };
    }
    return \@ev;
}

# Master VEVENT (no RECURRENCE-ID) and how many overrides were ignored.
sub master_vevent {
    my ($class, $events) = @_;
    my @m = grep { !$_->{'RECURRENCE-ID'} } @{ $events || [] };
    my $overrides = grep { $_->{'RECURRENCE-ID'} } @{ $events || [] };
    return ($m[0], $overrides);
}

# One DTSTART/DTEND property -> DateTime in $LOCAL_TZ, plus flags.
sub to_local {
    my ($class, $prop) = @_;
    return undef unless $prop && defined $prop->{value};
    my $v = $prop->{value}; $v =~ s/\s+//g;
    my $p = $prop->{params} || {};
    if (($p->{VALUE} // '') =~ /\ADATE\z/i || $v =~ /\A\d{8}\z/) {
        my ($y, $m, $d) = $v =~ /\A(\d{4})(\d\d)(\d\d)\z/ or return undef;
        my $dt = eval { DateTime->new(year => $y, month => $m, day => $d, time_zone => 'floating') } or return undef;
        return { dt => $dt, all_day => 1, note => '' };
    }
    my ($y, $mo, $d, $h, $mi, $s, $z) = $v =~ /\A(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)(Z?)\z/ or return undef;
    my $note = '';
    my $tz = $z ? 'UTC' : ($p->{TZID} // '');
    $tz =~ s{\A/}{};
    if ($tz eq '') { $tz = $LOCAL_TZ }   # floating time: read as Pacific wall clock
    elsif (!DateTime::TimeZone->is_valid_name($tz)) { $note = "unknown TZID '$tz' read as $LOCAL_TZ"; $tz = $LOCAL_TZ }
    my $dt = eval { DateTime->new(year => $y, month => $mo, day => $d, hour => $h, minute => $mi, second => $s, time_zone => $tz) } or return undef;
    $dt->set_time_zone($LOCAL_TZ);
    return { dt => $dt, all_day => 0, note => $note };
}

sub _duration_secs {
    my ($v) = @_;
    return undef unless defined $v && $v =~ /\A([+-])?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?\z/;
    return undef if ($1 // '') eq '-';
    return (($2 // 0) * 7 + ($3 // 0)) * 86400 + ($4 // 0) * 3600 + ($5 // 0) * 60 + ($6 // 0);
}

# RRULE -> (is_recurring, recurrence_rule, until_ymd|undef, note)
sub map_rrule {
    my ($class, $rule) = @_;
    return (0, undef, undef, '') unless defined $rule && length $rule;
    $rule =~ s/\ARRULE://i; $rule =~ s/\s+//g;
    my @parts = split /;/, $rule;
    my $ok = @parts && !grep { !/\A[A-Z]+=[A-Za-z0-9,:+\-]+\z/ } @parts;
    $ok &&= $parts[0] =~ /\AFREQ=([A-Z]+)\z/ && $RRULE_FREQ{$1};
    $ok &&= length($rule) <= 255;
    return (0, undef, undef, "repeat rule '$rule' not copied (not a plain KEY=VALUE rule)") unless $ok;
    my ($until) = $rule =~ /(?:\A|;)UNTIL=(\d{8})/;
    $until = join('-', $until =~ /\A(\d{4})(\d\d)(\d\d)\z/) if $until;
    return (1, $rule, $until, '');
}

# Pure: mapped todo fields for one VEVENT. Returns (\%fields, \@notes) or (undef, [reason]).
sub vevent_fields {
    my ($class, $ev, %opt) = @_;
    return (undef, ['no VEVENT']) unless ref $ev eq 'HASH';
    my @notes;
    my $summary = _unescape_text($ev->{SUMMARY} && $ev->{SUMMARY}{value});
    $summary =~ s/\s+/ /g; $summary =~ s/\A\s+|\s+\z//g;
    $summary = '(no title)' unless length $summary;
    my $desc = _unescape_text($ev->{DESCRIPTION} && $ev->{DESCRIPTION}{value});
    my $loc  = _unescape_text($ev->{LOCATION} && $ev->{LOCATION}{value});
    $desc .= ($desc ne '' ? "\n\n" : '') . "Location: $loc" if $loc ne '';
    my $st = $class->to_local($ev->{DTSTART}) or return (undef, ['no usable DTSTART']);
    push @notes, $st->{note} if $st->{note};
    my %f = (subject => substr($summary, 0, 255), description => $desc);
    my ($rec, $rule, $until, $rnote) = $class->map_rrule($ev->{RRULE} && $ev->{RRULE}{value});
    push @notes, $rnote if $rnote;
    push @notes, 'exceptions (EXDATE/RDATE) not copied' if $rec && @{ $ev->{_other} || [] };
    $f{is_recurring} = $rec ? 1 : 0;
    $f{recurrence_rule} = $rule;
    my $start = $st->{dt};
    my $end;
    if ($ev->{DTEND}) {
        my $en = $class->to_local($ev->{DTEND});
        $end = $en->{dt} if $en && $en->{all_day} == $st->{all_day};
    } elsif (defined(my $secs = _duration_secs($ev->{DURATION} && $ev->{DURATION}{value}))) {
        $end = $start->clone->add(seconds => $secs);
    }
    if ($st->{all_day}) {
        $end = $start->clone->add(days => 1) unless $end && $end > $start;   # DTEND is exclusive
        my $last = $end->clone->subtract(days => 1);
        %f = (%f, start_date => $start->ymd, scheduled_date => $start->ymd, due_date => $last->ymd,
              time_of_day => undef, scheduled_start => undef, scheduled_end => undef, is_fixed => 0);
    } else {
        my $fmt = '%Y-%m-%d %H:%M:%S';
        %f = (%f, start_date => $start->ymd, scheduled_date => undef, time_of_day => $start->strftime('%H:%M:%S'),
              scheduled_start => $start->strftime($fmt),
              scheduled_end => ($end && $end > $start ? $end->strftime($fmt) : undef),
              due_date => ($end && $end > $start ? $end->ymd : $start->ymd), is_fixed => 1);
    }
    if ($rec) {
        # A series runs past its first day: UNTIL, else one year (Shanta to confirm).
        $f{due_date} = $until && $until ge $f{start_date} ? $until
                     : do { my ($y, $m, $d) = split /-/, $f{start_date}; DateTime->new(year => $y, month => $m, day => $d)->add(years => 1)->ymd };
        push @notes, 'COUNT limit not copied; series end set one year out' if ($rule // '') =~ /(?:\A|;)COUNT=/;
    }
    return (\%f, \@notes);
}

# Pure: columns for a NEW todo, same set and defaults as POST /api/todo/create.
sub create_fields {
    my ($class, $binding, $mapped, %ctx) = @_;
    my $today = $ctx{today} // DateTime->now(time_zone => $LOCAL_TZ)->ymd;
    my $now   = $ctx{now_utc} // DateTime->now(time_zone => 'UTC')->strftime('%Y-%m-%d %H:%M:%S');
    my $tag = "nc_calendar:$binding->{calendar}";
    $tag .= "\nnc_kind:$binding->{kind}" if ($binding->{kind} // 'none') ne 'none';
    my $note = "[$today $POSTER] Imported from Nextcloud calendar " . ($binding->{label} || $binding->{calendar})
             . ($ctx{uid} ? " (UID $ctx{uid})" : '') . '.';
    $note .= ' Not copied: ' . join('; ', @{ $ctx{notes} }) . '.' if $ctx{notes} && @{ $ctx{notes} };
    return {
        %$mapped,
        project_id         => $binding->{project_id} || 1,
        project_code       => $binding->{project_code} || $ctx{project_code} || 'system',
        todo_type          => $binding->{todo_type} || 'appointment',
        sitename           => $binding->{sitename},
        user_id            => $ctx{user_id},
        developer          => $binding->{username},
        priority           => 5,
        status             => 1,
        date_time_posted   => $now,
        username_of_poster => $POSTER,
        last_mod_by        => $POSTER,
        last_mod_date      => $today,
        parent_todo        => '',
        estimated_man_hours => 0,
        accumulative_time  => '00:00:00',
        group_of_poster    => 'admin',
        share              => 0,
        creator_timezone   => $LOCAL_TZ,
        comments           => "$tag\n$note",
    };
}

our @MAPPED_COLUMNS = qw(subject description start_date due_date scheduled_date time_of_day
                         scheduled_start scheduled_end is_fixed is_recurring recurrence_rule);

# Pure: decide what to do with each remote object.
#   $objects: [ { name, etag, uid } ]  (uid from the object's VEVENT)
#   $map:     { uid => { source_id, etag, dav_href } }  pulled rows for this calendar
# Returns list of { action => skip_ours|new|unchanged|changed|remote_deleted|bad, ... }.
sub plan_actions {
    my ($class, $objects, $map) = @_;
    my (@out, %seen);
    for my $o (@{ $objects || [] }) {
        my $uid = $o->{uid} // '';
        if ($uid =~ /\@comserv\z/i || ($o->{name} // '') =~ /\A(?:todo|event)-\d+\.ics\z/) {
            push @out, { %$o, action => 'skip_ours' }; next;
        }
        if ($uid eq '')          { push @out, { %$o, action => 'bad', reason => 'no UID' }; next }
        if (length $uid > 100)   { push @out, { %$o, action => 'bad', reason => 'UID longer than 100 characters' }; next }
        $seen{$uid} = 1;
        my $m = $map->{$uid};
        if (!$m)                                   { push @out, { %$o, action => 'new' } }
        elsif (($m->{etag} // '') eq ($o->{etag} // '')) { push @out, { %$o, action => 'unchanged', todo_id => $m->{source_id} } }
        else                                       { push @out, { %$o, action => 'changed', todo_id => $m->{source_id} } }
    }
    for my $uid (sort keys %{ $map || {} }) {
        next if $seen{$uid};
        my $m = $map->{$uid};
        next if ($m->{etag} // '') eq $REMOTE_DELETED;
        push @out, { uid => $uid, name => (($m->{dav_href} // '') =~ m{([^/]+)\z})[0], action => 'remote_deleted', todo_id => $m->{source_id} };
    }
    return @out;
}

# ---------------------------------------------------------------- DAV

sub _xml_unescape {
    my ($s) = @_;
    $s =~ s/&#13;//g; $s =~ s/&#10;/\n/g;
    $s =~ s/&lt;/</g; $s =~ s/&gt;/>/g; $s =~ s/&quot;/"/g; $s =~ s/&apos;/'/g;
    $s =~ s/&#(\d+);/chr($1)/ge; $s =~ s/&amp;/&/g;
    return $s;
}

# All VEVENT objects overlapping [from, to] (UTC ymd): [ { name, etag, uid, ics } ] or (undef, err).
sub fetch_objects {
    my ($class, $calendar, $from, $to) = @_;
    my $path = Comserv::Util::NextcloudCalDAV->_cal_path($calendar);
    (my $f = $from) =~ s/-//g; (my $t = $to) =~ s/-//g;
    my $body = qq{<?xml version="1.0" encoding="utf-8"?>
<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
 <d:prop><d:getetag/><c:calendar-data/></d:prop>
 <c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">
  <c:time-range start="${f}T000000Z" end="${t}T235959Z"/>
 </c:comp-filter></c:comp-filter></c:filter>
</c:calendar-query>};
    my $r = Comserv::Util::NextcloudAdmin::dav_request('REPORT', $path, depth => 1,
        content_type => 'application/xml; charset=utf-8', body => $body);
    return (undef, $r->{error} || "REPORT failed (HTTP $r->{code})") unless ($r->{code} // 0) == 207;
    my $xml = $r->{body} // '';
    $xml = decode_utf8($xml) unless utf8::is_utf8($xml);
    my @out;
    while ($xml =~ m{<(?:[a-z]+:)?response\b[^>]*>(.*?)</(?:[a-z]+:)?response>}gsi) {
        my $b = $1;
        my ($href) = $b =~ m{<(?:[a-z]+:)?href[^>]*>(.*?)</(?:[a-z]+:)?href>}si or next;
        my ($name) = uri_unescape($href) =~ m{([^/]+\.ics)\z} or next;
        my ($etag) = $b =~ m{<(?:[a-z]+:)?getetag[^>]*>(.*?)</(?:[a-z]+:)?getetag>}si;
        my ($data) = $b =~ m{<(?:[a-z]+:)?calendar-data[^>]*>(.*?)</(?:[a-z]+:)?calendar-data>}si;
        $etag = _xml_unescape($etag // '');
        my $ics = _xml_unescape($data // '');
        my ($ev) = Comserv::Util::NextcloudCalDAVPull->master_vevent($class->parse_ics($ics));
        my $uid = $ev && $ev->{UID} ? $ev->{UID}{value} : '';
        $uid =~ s/\s+\z//;
        push @out, { name => $name, etag => $etag, uid => $uid, ics => $ics, href => $path . $name };
    }
    return (\@out, '');
}

# ---------------------------------------------------------------- run

sub _append_comment {
    my ($todo, $text) = @_;
    my $old = $todo->get_column('comments') // '';
    $todo->update({ comments => ($old ne '' ? "$old\n" : '') . $text, last_mod_by => $POSTER,
                    last_mod_date => DateTime->now(time_zone => $LOCAL_TZ)->ymd });
}

# Pulled map rows for one calendar: { uid => {source_id, etag, dav_href, row} }
sub _pulled_map {
    my ($class, $schema, $nc_user, $calendar) = @_;
    my %m;
    for my $r ($schema->resultset('CalendarSyncMap')->search({ nc_user => $nc_user, calendar => $calendar, source_type => 'todo' })->all) {
        my $uid = $r->uid;
        next if $uid =~ /\@comserv\z/i;
        $m{$uid} = { source_id => $r->source_id, etag => $r->etag, dav_href => $r->dav_href, row => $r };
    }
    return \%m;
}

# opts: schema, username (optional filter), dry_run, bindings (optional rows; else table, or seed
# rows in dry-run when the table is missing), from/to (ymd)
sub pull {
    my ($class, %a) = @_;
    my $schema = $a{schema} or die "schema required\n";
    my %sum = (imported => 0, updated => 0, unchanged => 0, skipped_ours => 0, remote_deleted => 0,
               errors => [], items => []);
    my $nc_user = Comserv::Util::NextcloudAdmin::admin_user();
    my @rows = $a{bindings} ? @{ $a{bindings} } : $B->all($schema);
    if (!@rows && !$a{bindings}) {
        if ($B->table_ready($schema)) { push @{ $sum{items} }, 'no calendar bindings; nothing to pull'; return \%sum }
        unless ($a{dry_run}) { push @{ $sum{errors} }, 'calendar_binding table missing (run Schema Compare); live pull refused'; return \%sum }
        @rows = $B->seed_rows;
        push @{ $sum{items} }, 'calendar_binding table missing: dry-run uses the proposed seed bindings';
    }
    my $map_ok = eval { $schema->resultset('CalendarSyncMap')->search({}, { rows => 1 })->count; 1 } ? 1 : 0;
    unless ($map_ok || $a{dry_run}) { push @{ $sum{errors} }, 'calendar_sync_map table missing; live pull refused'; return \%sum }
    my $today = DateTime->now(time_zone => 'UTC');
    my $from = $a{from} // $today->clone->subtract(days => $Comserv::Util::CalendarFeed::PAST_DAYS)->ymd;
    my $to   = $a{to}   // $today->clone->add(days => $Comserv::Util::CalendarFeed::FUTURE_DAYS)->ymd;

    for my $b ($B->pull_bindings(\@rows, username => $a{username}, nc_user => $nc_user)) {
        my $cal = $b->{calendar};
        my $tag = "$cal [" . "$b->{sitename}/$b->{username}/$b->{kind}]";
        my ($objs, $err) = $class->fetch_objects($cal, $from, $to);
        unless ($objs) { push @{ $sum{errors} }, "$cal: $err"; next }
        my $map = $map_ok ? $class->_pulled_map($schema, $nc_user, $cal) : {};
        my $user = eval { $schema->resultset('User')->search({ username => $b->{username} })->single };
        unless ($user) { push @{ $sum{errors} }, "$tag: Comserv user '$b->{username}' not found"; next }
        my $project = eval { $schema->resultset('Project')->find($b->{project_id} || 1) };
        unless ($project) { push @{ $sum{errors} }, "$tag: project $b->{project_id} not found"; next }
        my %by_uid = map { ($_->{uid} // '') => $_ } @$objs;
        for my $act ($class->plan_actions($objs, $map)) {
            my $what = $act->{action};
            my $label = "$tag: " . ($act->{name} // '?');
            if ($what eq 'skip_ours') { $sum{skipped_ours}++; next }
            if ($what eq 'unchanged') { $sum{unchanged}++; next }
            if ($what eq 'bad') { push @{ $sum{items} }, "$label skipped: $act->{reason}"; next }
            if ($what eq 'remote_deleted') {
                $sum{remote_deleted}++;
                push @{ $sum{items} }, "$label removed in Nextcloud -> todo #$act->{todo_id} " . ($a{dry_run} ? 'would get a comment (not deleted)' : 'commented (not deleted)');
                next if $a{dry_run};
                eval {
                    my $t = $schema->resultset('Todo')->find($act->{todo_id});
                    _append_comment($t, '[' . DateTime->now(time_zone => $LOCAL_TZ)->ymd . " $POSTER] Removed from Nextcloud calendar "
                        . ($b->{label} || $cal) . '. Todo kept. Proposal: cancel it in Comserv (status Cancelled) if it is no longer wanted, '
                        . 'or ask for it to be re-created on the calendar.') if $t;
                    $map->{$act->{uid}}{row}->update({ etag => $REMOTE_DELETED, last_synced_at => _utc_now() });
                    1;
                } or push @{ $sum{errors} }, "$label: $@";
                next;
            }
            my $obj = $by_uid{$act->{uid}};
            my ($ev, $overrides) = $class->master_vevent($class->parse_ics($obj->{ics}));
            my ($f, $notes) = $class->vevent_fields($ev);
            unless ($f) { push @{ $sum{items} }, "$label skipped: $notes->[0]"; next }
            push @$notes, "$overrides changed occurrence(s) not copied" if $overrides;
            if (($ev->{STATUS}{value} // '') =~ /\ACANCELLED\z/i && $what eq 'new') {
                push @{ $sum{items} }, "$label skipped: event is cancelled"; next;
            }
            my $when = $f->{scheduled_start} ? "$f->{scheduled_start}" . ($f->{scheduled_end} ? "-" . substr($f->{scheduled_end}, 11, 5) : '')
                                             : "$f->{start_date} (all day)";
            my $rep = $f->{is_recurring} ? " repeats $f->{recurrence_rule}" : '';
            if ($what eq 'new') {
                $sum{imported}++;
                push @{ $sum{items} }, "$label " . ($a{dry_run} ? 'would import' : 'imported') . ": \"$f->{subject}\" $when$rep -> "
                    . "$b->{sitename}/$b->{username} project $b->{project_id} $b->{todo_type}" . (@$notes ? ' (' . join('; ', @$notes) . ')' : '');
                next if $a{dry_run};
                eval {
                    $schema->txn_do(sub {
                        my $t = $schema->resultset('Todo')->create($class->create_fields($b, $f,
                            user_id => $user->id, project_code => $project->get_column('project_code'), uid => $obj->{uid}, notes => $notes));
                        $schema->resultset('CalendarSyncMap')->create({
                            source_type => 'todo', source_id => $t->id, uid => $obj->{uid}, nc_user => $nc_user, calendar => $cal,
                            dav_href => $obj->{href}, etag => $obj->{etag}, content_hash => undef,
                            last_synced_at => _utc_now(), created_at => _utc_now(),
                        });
                        $sum{items}[-1] .= " = todo #" . $t->id;
                    });
                    1;
                } or do { $sum{imported}--; push @{ $sum{errors} }, "$label: import failed: $@" };
                next;
            }
            # changed
            $sum{updated}++;
            push @{ $sum{items} }, "$label " . ($a{dry_run} ? 'would update' : 'updated') . " todo #$act->{todo_id}: \"$f->{subject}\" $when$rep";
            next if $a{dry_run};
            eval {
                my $t = $schema->resultset('Todo')->find($act->{todo_id}) or die "todo $act->{todo_id} is gone\n";
                $t->update({ (map { $_ => $f->{$_} } @MAPPED_COLUMNS), last_mod_by => $POSTER,
                             last_mod_date => DateTime->now(time_zone => $LOCAL_TZ)->ymd });
                _append_comment($t, '[' . DateTime->now(time_zone => $LOCAL_TZ)->ymd . " $POSTER] Not copied from Nextcloud edit: "
                    . join('; ', @$notes) . '.') if @$notes;
                # content_hash cleared: the push re-baselines from the todo without rewriting the object.
                $map->{$act->{uid}}{row}->update({ etag => $obj->{etag}, dav_href => $obj->{href}, content_hash => undef, last_synced_at => _utc_now() });
                1;
            } or do { $sum{updated}--; push @{ $sum{errors} }, "$label: update failed: $@" };
        }
    }
    return \%sum;
}

sub _utc_now { DateTime->now(time_zone => 'UTC')->strftime('%Y-%m-%d %H:%M:%S') }

require Comserv::Util::NextcloudCalDAV;

1;
