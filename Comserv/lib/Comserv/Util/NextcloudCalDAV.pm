package Comserv::Util::NextcloudCalDAV;

use strict;
use warnings;

use DateTime;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use URI::Escape qw(uri_unescape);
use Comserv::Util::CalendarFeed;
use Comserv::Util::NextcloudAdmin;
use Comserv::Util::NextcloudBindings;
use Comserv::Util::Logging;

# One-way push, Comserv -> Nextcloud CalDAV (todo #2892).
#
# Sources: todos of type appointment / meeting / event (plus is_fixed and
# "yard visit" recurring todos) for the chosen SiteName, UID todo-<id>@comserv;
# ency.event rows owned by the user, UID event-<id>@comserv.
# Credentials never leave Util::NextcloudAdmin::dav_request (app_secrets
# nextcloud_app_password). The calendar can only be the admin account's own
# (default "personal"). Nothing else on the calendar is touched: only
# resources named todo-<n>.ics / event-<n>.ics are updated or deleted.
#
# CalendarSyncMap is OPTIONAL. Without the table every item is PUT each run
# (idempotent, UID-based); with it unchanged items are skipped.
# Deletes happen only when the source row is gone or cancelled (todo status
# 4/CANCELLED). Done items stay on the calendar as history.

my $CF = 'Comserv::Util::CalendarFeed';
my $logging = Comserv::Util::Logging->instance;

our @SYNC_TYPES = qw(appointment meeting event class);

sub is_sync_item {
    my ($class, $e) = @_;
    return 0 unless ref $e eq 'HASH';
    return 1 if grep { lc($e->{todo_type} // '') eq $_ } @SYNC_TYPES;
    return 1 if $e->{is_fixed};
    return 1 if ($e->{summary} // '') =~ /\byard\s+visit\b/i;
    return 0;
}

our $DEFAULT_CALENDAR = $ENV{COMSERV_NEXTCLOUD_CALENDAR} || 'personal_shared_by_Shanta';
sub default_calendar { $DEFAULT_CALENDAR }

sub resource_name {
    my ($class, $uid) = @_;
    return undef unless defined $uid && $uid =~ /\A(todo|event)-(\d+)\@comserv\z/;
    return "$1-$2.ics";
}

# iCalendar body for one event hash (see CalendarFeed::build_ics). $stamp is
# the DTSTAMP time; use a fixed one to hash content independent of the clock.
sub ics_for {
    my ($class, $e, $stamp) = @_;
    return $CF->build_ics(name => 'Comserv', caldav => 1, now => $stamp, events => [$e]);
}

# Link back to the todo in Comserv (Dec 9 2026, todo #2892). Put in the VEVENT
# URL property and as the first line of DESCRIPTION, so a synced event in
# Nextcloud opens its todo. Base URL: COMSERV_PUBLIC_BASE_URL, else the public
# app (https://computersystemconsulting.ca: /todo/details answers 302 to the
# login/home page there, not 404, and it is the same Catalyst app).
our $DEFAULT_PUBLIC_BASE_URL = 'https://computersystemconsulting.ca';
sub public_base_url {
    my $b = $ENV{COMSERV_PUBLIC_BASE_URL};
    $b = $DEFAULT_PUBLIC_BASE_URL unless defined $b && $b =~ m{\Ahttps?://[^\s"'<>/]+(?:/[^\s"'<>]*)?\z};
    $b =~ s{/+\z}{};
    return $b;
}
sub todo_link {
    my ($class, $id) = @_;
    return undef unless defined $id && $id =~ /\A\d+\z/;
    return $class->public_base_url . "/todo/details?record_id=$id";
}
# Pure: a routine meal opens the kitchen, not the todo. URL is the one-slot
# mark page when comments carry hk_day_slot:<key>, else the Health Kitchen page.
# DESCRIPTION lists both, and the old "Open in Comserv: /todo/details" line is
# removed so the reminder mail does not detour through the todo.
sub add_meal_links {
    my ($class, $e) = @_;
    return $e unless ref $e eq 'HASH';
    my $base = $class->public_base_url;
    my $page = "$base/healthkitchen";
    my ($slot) = ( $e->{comments} // '' ) =~ /hk_day_slot:([a-z][a-z0-9_]{0,31})/;
    my $mark = $slot ? "$base/healthkitchen/mark/$slot" : undef;
    $e->{url} = $mark || $page;
    my $block = "Health Kitchen: $page";
    $block .= "\nMark done: $mark" if $mark;
    my $desc = $e->{description} // '';
    # feed_events appends "Todo #N: <todo url>", and an older sync prefixed
    # "Open in Comserv: <todo url>". Neither belongs on a meal reminder.
    $desc =~ s/^Open in Comserv: \Q$base\E\/todo\/details\?record_id=\d+\n*//m;
    $desc =~ s/\n*Todo #\d+: \Q$base\E\/todo\/details\?record_id=\d+\s*\z//;
    return $e if index($desc, $block) >= 0;
    $desc =~ s/\A\s+//;
    $e->{description} = length $desc ? "$block\n\n$desc" : $block;
    return $e;
}

# Pure: set URL and prefix DESCRIPTION with "Open in Comserv: <url>". Idempotent.
sub add_todo_link {
    my ($class, $e, $id) = @_;
    my $url = $class->todo_link($id) or return $e;
    $e->{url} = $url;
    my $line = "Open in Comserv: $url";
    my $desc = $e->{description} // '';
    return $e if index($desc, $line) >= 0;
    $desc =~ s/\A\s+//;
    $e->{description} = length $desc ? "$line\n\n$desc" : $line;
    return $e;
}

sub _now_utc { return DateTime->now(time_zone => 'UTC')->strftime('%Y-%m-%d %H:%M:%S') }

sub _cal_path {
    my ($class, $calendar) = @_;
    # Default: Shanta's own Personal calendar, shared read-write with cscadmin
    # (appears on cscadmin's DAV as personal_shared_by_Shanta, Dec 8 2026).
    $calendar = $class->default_calendar unless defined $calendar && $calendar =~ /\A[A-Za-z0-9._-]{1,100}\z/ && $calendar !~ /\A\.+\z/;
    return '/remote.php/dav/calendars/' . Comserv::Util::NextcloudAdmin::admin_user() . "/$calendar/";
}

# { name => etag } for every .ics resource in the calendar, or (undef, error).
sub list_remote {
    my ($class, $calendar) = @_;
    my $path = $class->_cal_path($calendar);
    my $res = Comserv::Util::NextcloudAdmin::dav_request('PROPFIND', $path, depth => 1,
        content_type => 'application/xml; charset=utf-8',
        body => '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>');
    return (undef, $res->{error} || "PROPFIND failed (HTTP $res->{code})") unless $res->{code} == 207;
    my %have;
    while ($res->{body} =~ m{<(?:d:)?response\b[^>]*>(.*?)</(?:d:)?response>}gsi) {
        my $b = $1;
        my ($href) = $b =~ m{<(?:d:)?href[^>]*>(.*?)</(?:d:)?href>}si or next;
        my ($etag) = $b =~ m{<(?:d:)?getetag[^>]*>(.*?)</(?:d:)?getetag>}si;
        my ($name) = uri_unescape($href) =~ m{([^/]+\.ics)\z} or next;
        $etag = '' unless defined $etag;
        $etag =~ s/&quot;/"/g;
        $have{$name} = $etag;
    }
    return (\%have, '');
}

sub _etag_of {
    my ($class, $path) = @_;
    my $res = Comserv::Util::NextcloudAdmin::dav_request('PROPFIND', $path, depth => 0,
        content_type => 'application/xml; charset=utf-8',
        body => '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>');
    return undef unless $res->{code} == 207;
    my ($etag) = $res->{body} =~ m{<(?:d:)?getetag[^>]*>(.*?)</(?:d:)?getetag>}si;
    $etag =~ s/&quot;/"/g if defined $etag;
    return $etag;
}

# PUT one resource. Existing resource: If-Match with its etag (one retry with a
# fresh etag on 412; this is a one-way push so Comserv wins). New: If-None-Match: *.
sub put_event {
    my ($class, $calendar, $name, $ics, $etag, %o) = @_;
    my $path = $class->_cal_path($calendar) . $name;
    my %opt = (content_type => 'text/calendar; charset=utf-8', body => encode_utf8($ics));
    for my $try (1, 2) {
        my $r = Comserv::Util::NextcloudAdmin::dav_request('PUT', $path,
            %opt, ($etag ? (if_match => $etag) : (if_none_match => '*')));
        return { ok => 1, created => ($r->{code} == 201 ? 1 : 0), etag => $r->{etag}, path => $path } if $r->{ok};
        if ($r->{code} == 412 && $try == 1 && !$o{no_retry}) {
            $etag = $class->_etag_of($path);
            next;
        }
        return { ok => 0, error => $r->{error} || "PUT $name failed (HTTP $r->{code})" };
    }
}

sub delete_event {
    my ($class, $calendar, $name, $etag) = @_;
    my $r = Comserv::Util::NextcloudAdmin::dav_request('DELETE', $class->_cal_path($calendar) . $name,
        ($etag ? (if_match => $etag) : ()));
    return $r->{ok} || $r->{code} == 404 ? { ok => 1 } : { ok => 0, error => "DELETE $name failed (HTTP $r->{code})" };
}

# Events to push: todos via CalendarFeed::feed_events + ency.event rows.
sub desired_events {
    my ($class, $schema, %a) = @_;
    my $user = $a{user};
    my $today = DateTime->now(time_zone => 'UTC');
    my $from = $today->clone->subtract(days => $Comserv::Util::CalendarFeed::PAST_DAYS)->ymd;
    my $to   = $today->clone->add(days => $Comserv::Util::CalendarFeed::FUTURE_DAYS)->ymd;
    my $todos = $CF->feed_events($schema, user => $user, sites => $a{sites}, from => $from, to => $to,
        app_base => '') || [];
    my %want = map { $_->{uid} => $_ } grep { $class->is_sync_item($_) } @$todos;
    $class->apply_agenda_time($_) for values %want;
    my @rows = eval { $schema->resultset('Event')->search({
        user_id => $user->{user_id}, end_date => { '>=' => $from },
        status  => { -not_like => 'cancel%' },
    })->all };
    for my $r (@rows) {
        my $id = $r->get_column('event_id');
        my $s = $CF->ymd($r->get_column('start_date')) or next;
        my $e = $CF->ymd($r->get_column('end_date')); $e = $s if !$e || $e lt $s;
        my ($y, $m, $d) = split /-/, $e;
        my $end = DateTime->new(year => $y, month => $m, day => $d)->add(days => 1)->ymd;   # DTEND is exclusive
        $want{"event-$id\@comserv"} = {
            uid => "event-$id\@comserv", summary => $r->get_column('event_name') // 'Event',
            description => $CF->public_description($r->get_column('description'), ''),
            location => $r->get_column('location'), start_date => $s, end_date => $end,
            sitename => 'BMaster', offsets => [],
        };
    }
    return \%want;
}

# Should a calendar resource that is no longer wanted be deleted? Only when its
# source row is gone or cancelled; out-of-window or done items are left alone.
sub _source_gone {
    my ($class, $schema, $name) = @_;
    my ($type, $id) = $name =~ /\A(todo|event)-(\d+)\.ics\z/ or return 0;
    if ($type eq 'todo') {
        my $t = eval { $schema->resultset('Todo')->find($id) } or return $@ ? 0 : 1;
        my $st = eval { $t->get_column('status') } // '';
        return $st =~ /\A(?:4|CANCELLED)\z/i ? 1 : 0;
    }
    my $e = eval { $schema->resultset('Event')->find($id) } or return $@ ? 0 : 1;
    return (eval { $e->get_column('status') } // '') =~ /\Acancel/i ? 1 : 0;
}

# Routine meals / breaks / HealthKitchen day slots (Dec 8 2026: they clutter
# Personal). Option A, existing data only:
#   1. comments carry hk_day_slot:<slot>  (Health Kitchen day-slot todos 2638-2642)
#   2. DAILY recurring and project 296 "Health Kitchen" or 300 "Health Kitchen planner" (#2660)
#   3. a DAILY recurring item whose subject is a break / meal / coffee / plate
#      (the routine breaks 2522-2524 sit in project 1, project_code "daily")
# A one-off food task ("take the roast out of the freezer") is not recurring
# and has no slot tag, so it stays on Personal.
our @HK_PROJECT_IDS = (296, 300);
# Clock time for the CalDAV push = the agenda's time field, time_of_day
# (Planning day view places items by it), applied on the item's own date.
# Falls back to scheduled_start only when time_of_day is empty. The duration
# comes from scheduled_start/scheduled_end (default 1 hour if unknown).
sub apply_agenda_time {
    my ($class, $e) = @_;
    return unless ref $e eq 'HASH';
    my $tod = $e->{time_of_day} // '';
    $tod = $tod->strftime('%H:%M:%S') if ref($tod) && eval { $tod->can('strftime') };
    return unless "$tod" =~ /\A(\d{1,2}):(\d{2})(?::(\d{2}))?\z/;
    my $clock = sprintf('%02d:%02d:%02d', $1, $2, $3 // 0);
    my $date;
    if ($e->{start_dt} && $e->{start_dt} =~ /\A(\d{4}-\d\d-\d\d)/) { $date = $1 }
    elsif ($e->{start_date} && $e->{start_date} =~ /\A(\d{4}-\d\d-\d\d)/) { $date = $1 }
    return unless $date;
    my $dur = 3600;
    if ($e->{start_dt} && $e->{end_dt}) {
        require DateTime;
        my $p = sub { my ($s) = @_; my @x = $s =~ /\A(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d)(?::(\d\d))?/ or return; DateTime->new(year=>$x[0],month=>$x[1],day=>$x[2],hour=>$x[3],minute=>$x[4],second=>$x[5]//0) };
        my ($a, $b) = ($p->($e->{start_dt}), $p->($e->{end_dt}));
        $dur = $b->epoch - $a->epoch if $a && $b && $b->epoch > $a->epoch;
    }
    require DateTime;
    my @d = split /-/, $date; my @c = split /:/, $clock;
    my $st = DateTime->new(year=>$d[0],month=>$d[1],day=>$d[2],hour=>$c[0],minute=>$c[1],second=>$c[2]);
    my $en = $st->clone->add(seconds => $dur);
    $e->{start_dt} = $st->strftime('%Y-%m-%d %H:%M:%S');
    $e->{end_dt}   = $en->strftime('%Y-%m-%d %H:%M:%S');
    delete $e->{start_date}; delete $e->{end_date};
    return 1;
}

sub is_routine_meal {
    my ($class, $e) = @_;
    return 0 unless ref $e eq 'HASH';
    return 1 if ($e->{comments} // '') =~ /hk_day_slot:[a-z0-9_]+/;
    my $daily = $e->{is_recurring} && ($e->{rrule} // '') =~ /\AFREQ=DAILY\b/ && ($e->{rrule} // '') !~ /BYDAY=/;
    return 1 if $daily && grep { ($e->{project_id} // '') eq $_ } @HK_PROJECT_IDS;
    return 1 if $daily && ($e->{summary} // '') =~ /\b(?:break|lunch|breakfast|dinner|meal|beverage|coffee|plate|happy\s*hour|snack)\b/i;
    return 0;
}

# Default since Dec 8 2026 7:23 AM PT: Shanta's "HealthKitchen" calendar,
# shared read-write with cscadmin (healthkitchen_shared_by_Shanta). Set
# COMSERV_NEXTCLOUD_MEALS_CALENDAR=none to turn the meals calendar off.
our $DEFAULT_MEALS_CALENDAR = 'healthkitchen_shared_by_Shanta';
sub meals_calendar {
    my $c = $ENV{COMSERV_NEXTCLOUD_MEALS_CALENDAR} // $DEFAULT_MEALS_CALENDAR;
    return undef if lc $c eq 'none' || $c eq '';
    return undef unless $c =~ /\A[A-Za-z0-9._-]{1,100}\z/ && $c !~ /\A\.+\z/;
    return $c;
}

# Does a calendar exist in the admin's calendar home? (PROPFIND Depth 0)
sub calendar_exists {
    my ($class, $calendar) = @_;
    return 0 unless defined $calendar && length $calendar;
    my $r = Comserv::Util::NextcloudAdmin::dav_request('PROPFIND', $class->_cal_path($calendar), depth => 0,
        content_type => 'application/xml; charset=utf-8',
        body => '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>');
    return $r->{code} == 207 ? 1 : 0;
}

# opts: schema, user {user_id, username}, sites [..], calendar, dry_run, only {uid=>1}
# Push one set of wanted events to one calendar. $remote is { name => etag }.
sub _push_set {
    my ($class, $schema, $cal, $remote, $want, $sum, %a) = @_;
    my $nc_user = Comserv::Util::NextcloudAdmin::admin_user();
    my %map;
    my $have_map = eval {
        $map{ $_->uid } = $_ for $schema->resultset('CalendarSyncMap')->search({ nc_user => $nc_user, calendar => $cal })->all; 1 };
    $have_map = 0 unless $have_map;
    my $now = _now_utc();
    for my $uid (sort keys %$want) {
        next if $a{only} && !$a{only}{$uid};
        my $e = $want->{$uid};
        my $name = $e->{_dav_name} // $class->resource_name($uid) or next;
        my $hash = sha256_hex(encode_utf8($class->ics_for($e, '1970-01-01 00:00:00')));
        my $m = $map{$uid};
        my $etag = $remote->{$name};
        if ($e->{_pulled}) {
            # Object created in Nextcloud and imported by the pull: it is the
            # canonical copy. Never re-create it, never overwrite a Nextcloud edit.
            my $label = "$cal: $uid (todo #$e->{_todo_id}, from Nextcloud)";
            if (!$m || ($m->etag // '') eq 'REMOTE-DELETED' || !defined $etag) {
                $sum->{unchanged}++; push @{ $sum->{items} }, "$label not pushed: removed in Nextcloud"; next;
            }
            if (($m->etag // '') ne $etag) {
                $sum->{unchanged}++; push @{ $sum->{items} }, "$label not pushed: changed in Nextcloud, pull first"; next;
            }
            if (!defined $m->content_hash) {
                $sum->{unchanged}++; push @{ $sum->{items} }, "$label baseline recorded, not rewritten";
                $m->update({ content_hash => $hash, last_synced_at => $now }) unless $a{dry_run};
                next;
            }
            if ($m->content_hash eq $hash) { $sum->{unchanged}++; push @{ $sum->{items} }, "$label unchanged"; next }
        }
        elsif ($m && defined $etag && ($m->etag // '') eq $etag && ($m->content_hash // '') eq $hash) {
            $sum->{unchanged}++; push @{ $sum->{items} }, "$cal: $uid unchanged"; next;
        }
        if ($a{dry_run}) { push @{ $sum->{items} }, "$cal: $uid would " . (defined $etag ? 'update' : 'create'); next }
        my $r = $class->put_event($cal, $name, $class->ics_for($e, $now), $etag, no_retry => ($e->{_pulled} ? 1 : 0));
        unless ($r->{ok}) { push @{ $sum->{errors} }, "$cal: $uid: $r->{error}"; next }
        $r->{created} ? $sum->{created}++ : $sum->{updated}++;
        push @{ $sum->{items} }, "$cal: $uid " . ($r->{created} ? 'created' : 'updated');
        if ($have_map) {
            my ($type, $id) = $e->{_pulled} ? ('todo', $e->{_todo_id}) : $uid =~ /\A(todo|event)-(\d+)\@/;
            eval { $schema->resultset('CalendarSyncMap')->update_or_create({
                source_type => $type, source_id => $id, uid => $uid, nc_user => $nc_user, calendar => $cal,
                dav_href => $r->{path}, etag => $r->{etag}, content_hash => $hash,
                last_synced_at => $now, created_at => $now,
            }, { key => 'calendar_sync_map_src' }); 1 } or $have_map = 0;
        }
    }
}

# Delete owned (todo-N / event-N) objects on $cal that are not in $keep, when
# $why->($name) is true. Never touches other objects (e.g. Example event).
sub _delete_set {
    my ($class, $cal, $remote, $keep, $why, $sum, %a) = @_;
    for my $name (sort keys %$remote) {
        next unless $name =~ /\A(?:todo|event)-\d+\.ics\z/;
        next if $keep->{$name};
        next unless $why->($name);
        if ($a{dry_run}) { push @{ $sum->{items} }, "$cal: $name would delete"; next }
        my $r = $class->delete_event($cal, $name, $remote->{$name});
        unless ($r->{ok}) { push @{ $sum->{errors} }, "$cal: $name: $r->{error}"; next }
        $sum->{deleted}++; push @{ $sum->{items} }, "$cal: $name deleted";
    }
}

# opts: schema, user {user_id, username}, sites [..], calendar, meals_calendar, dry_run, only {uid=>1}
# Personal calendar gets everything except routine meals / HealthKitchen items.
# Those go to the meals calendar only if one is configured AND exists; otherwise
# they are skipped, and any copy of them the sync owns on Personal is removed
# (so an item she deleted by hand does not come back on Personal).
sub sync {
    my ($class, %a) = @_;
    my $schema = $a{schema} or die "schema required\n";
    my %sum = (created => 0, updated => 0, unchanged => 0, deleted => 0, skipped_meals => 0, errors => [], items => []);
    # Which calendars? calendar_binding rows for this user when the table exists
    # (Schema Compare), else the env / built-in defaults used since Dec 8.
    # An explicit calendar / meals_calendar argument (script --calendar) wins.
    my $username = ref $a{user} eq 'HASH' ? $a{user}{username} : undef;
    my @rows = eval { Comserv::Util::NextcloudBindings->all($schema) };
    my $tg = Comserv::Util::NextcloudBindings->resolve_push_targets(\@rows, $username,
        personal => $class->default_calendar, meals => $class->meals_calendar);
    push @{ $sum{items} }, "push targets from $tg->{source}";
    my $cal = $a{calendar} // $tg->{personal};
    my $want = $class->desired_events($schema, user => $a{user}, sites => $a{sites} || ['Shanta']);

    # Todos imported by the pull keep their Nextcloud object (canonical copy):
    # route them there under their own UID, never as a todo-<n> duplicate.
    my %pulled_by_cal;
    for my $row (eval { $class->pulled_rows($schema) }) {
        my $uid = "todo-$row->{source_id}\@comserv";
        my $e = delete $want->{$uid} or next;
        $pulled_by_cal{ $row->{calendar} }{ $row->{uid} } = { %$e, uid => $row->{uid}, _pulled => 1,
            _todo_id => $row->{source_id}, _dav_name => (($row->{dav_href} // '') =~ m{([^/]+)\z})[0] };
    }

    # Comserv-owned todos: link back to the todo (URL property + first DESCRIPTION
    # line), on both the Personal and the HealthKitchen calendar. Pulled items were
    # taken out above, so imported Nextcloud events are not rewritten for the link.
    for my $uid (keys %$want) {
        next unless $uid =~ /\Atodo-(\d+)\@comserv\z/;
        # A meal or drink tick goes to the kitchen (mark page, or the page itself).
        # Everything else still opens its todo.
        if ( $class->is_routine_meal( $want->{$uid} ) ) { $class->add_meal_links( $want->{$uid} ) }
        else { $class->add_todo_link( $want->{$uid}, $1 ) }
    }

    my (%personal, %meals);
    for my $uid (keys %$want) {
        if ($uid =~ /\Atodo-/ && $class->is_routine_meal($want->{$uid})) { $meals{$uid} = $want->{$uid} }
        else { $personal{$uid} = $want->{$uid} }
    }
    my $name_of = sub { $class->resource_name($_[0]) // '' };
    my %personal_names = map { $name_of->($_) => 1 } keys %personal;
    my %meal_names     = map { $name_of->($_) => 1 } keys %meals;

    my %remote_of;
    my $remote_for = sub {
        my $c = shift;
        return $remote_of{$c} if $remote_of{$c};
        my ($r, $e) = $class->list_remote($c);
        push @{ $sum{errors} }, "$c: $e" unless $r;
        return $remote_of{$c} = $r;
    };

    if ($cal) {
        if (my $remote = $remote_for->($cal)) {
            $class->_push_set($schema, $cal, $remote, \%personal, \%sum, %a);
            # Personal: remove owned objects whose source is gone/cancelled, and owned
            # routine-meal objects (they belong on the meals calendar, or nowhere).
            $class->_delete_set($cal, $remote, \%personal_names,
                sub { my $n = shift; $meal_names{$n} || $class->_source_gone($schema, $n) }, \%sum, %a) unless $a{only};
        } else { return \%sum }
    } else {
        push @{ $sum{items} }, "no personal push calendar bound for " . ($username // '?') . "; " . scalar(keys %personal) . " item(s) not pushed";
    }

    my $mcal = exists $a{meals_calendar} ? $a{meals_calendar} : $tg->{meals};
    if ($mcal && $cal && lc $mcal eq lc $cal) {
        push @{ $sum{items} }, "meals calendar is the Personal calendar; routine meals skipped";
        $mcal = undef;
    }
    if ($mcal && !$class->calendar_exists($mcal)) {
        push @{ $sum{items} }, "meals calendar '$mcal' does not exist; routine meals skipped";
        $mcal = undef;
    }
    if ($mcal) {
        if (my $mremote = $remote_for->($mcal)) {
            $class->_push_set($schema, $mcal, $mremote, \%meals, \%sum, %a);
            $class->_delete_set($mcal, $mremote, \%meal_names,
                sub { $class->_source_gone($schema, $_[0]) }, \%sum, %a) unless $a{only};
        }
    } else {
        $sum{skipped_meals} = scalar keys %meals;
        push @{ $sum{items} }, "skipped routine meal $_" for sort keys %meals;
    }

    for my $pc (sort keys %pulled_by_cal) {
        my $remote = $remote_for->($pc) or next;
        my %set = %{ $pulled_by_cal{$pc} };
        if ($a{only}) { %set = map { $_ => $set{$_} } grep { $a{only}{$_} || $a{only}{"todo-$set{$_}{_todo_id}\@comserv"} } keys %set }
        $class->_push_set($schema, $pc, $remote, \%set, \%sum, %a, only => undef);
    }
    return \%sum;
}

# calendar_sync_map rows created by the pull (Nextcloud UID, not @comserv), as hashes.
sub pulled_rows {
    my ($class, $schema) = @_;
    my $nc_user = Comserv::Util::NextcloudAdmin::admin_user();
    return grep { ($_->{uid} // '') !~ /\@comserv\z/i }
        map { +{ $_->get_columns } }
        $schema->resultset('CalendarSyncMap')->search({ source_type => 'todo', nc_user => $nc_user })->all;
}

1;
