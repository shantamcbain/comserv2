package Comserv::Util::CalendarFeed;

# Calendar phase 1 (Nov 2026): reminder offsets, read-only ICS feed with VALARM,
# feed-token handling and log redaction. Pure helpers, no Catalyst context needed
# except where a $schema is passed. All access decisions go through
# Comserv::Util::AccessCheck. See root/Documentation/CalendarFeed.md.

use strict;
use warnings;
use utf8;
use Encode qw(encode_utf8 decode_utf8);
use Digest::SHA qw(sha256_hex);
use MIME::Base64 qw(encode_base64);
use Comserv::Util::AccessCheck;
use Comserv::Util::TodoTypes qw(is_calendar_fixture recurring_matches_date);
use Comserv::Util::HealthKitchen::SlotRecipe;
use Comserv::Util::HealthKitchen::MealSlots;

our $TOKEN_NAME     = 'calendar-feed';
our $SCOPE_MODULES  = 'calendar,todo';
our $SCOPE_ACTIONS  = 'read';
our $MAX_OFFSETS    = 5;
our $MAX_OFFSET_MIN = 4 * 7 * 24 * 60;     # 4 weeks
our $RATE_WINDOW    = 60;                  # seconds
our $RATE_MAX       = 20;                  # requests per token per window (per worker)
our $PAST_DAYS      = 30;
our $FUTURE_DAYS    = 365;

# ---------------------------------------------------------------- reminders ----

# Parse "-PT60M,-PT15M" (RFC 5545 DURATION, before the start). Returns
# (\@normalised, \@rejected). A missing leading '-' is accepted and added.
sub parse_offsets {
    my ($class, $str) = @_;
    my (@ok, @bad, %seen);
    for my $raw (split /[,\s]+/, ($str // '')) {
        next unless length $raw;
        my $v = uc $raw;
        $v = "-$v" if $v =~ /^P/;
        my $m = $class->offset_minutes($v);
        if (!defined $m || $m <= 0 || $m > $MAX_OFFSET_MIN) { push @bad, $raw; next }
        my $n = $class->minutes_to_duration($m);
        next if $seen{$n}++;
        push @ok, $n;
    }
    if (@ok > $MAX_OFFSETS) { push @bad, splice(@ok, $MAX_OFFSETS) }
    # largest offset first (earliest alarm first)
    @ok = sort { $class->offset_minutes($b) <=> $class->offset_minutes($a) } @ok;
    return (\@ok, \@bad);
}

sub offset_minutes {
    my ($class, $v) = @_;
    return undef unless defined $v
        && $v =~ /^-P(?:(\d+)W)?(?:(\d+)D)?(?:T(?=\d)(?:(\d+)H)?(?:(\d+)M)?)?$/
        && $v ne '-P';
    my ($w, $d, $h, $mi) = map { $_ // 0 } ($1, $2, $3, $4);
    return (($w * 7 + $d) * 24 + $h) * 60 + $mi;
}

sub minutes_to_duration {
    my ($class, $m) = @_;
    return "-P" . ($m / 1440) . "D" if $m % 1440 == 0;
    my $h = int($m / 60); my $mi = $m % 60;
    return '-PT' . ($h ? "${h}H" : '') . ($mi ? "${mi}M" : '');
}

sub offsets_human {
    my ($class, $list) = @_;
    return join ', ', map {
        my $m = $class->offset_minutes($_) // 0;
        $m % 1440 == 0 ? ($m / 1440) . ' day(s) before'
      : $m % 60   == 0 ? ($m / 60) . ' hour(s) before'
      :                  "$m min before"
    } @{ $list || [] };
}

# Reminders live in todo_reminders (Result TodoReminder) so the todo table and
# every existing todo query keep working before Schema Compare runs.
sub load_reminders {
    my ($class, $schema, @ids) = @_;
    my %out;
    @ids = grep { defined && /^\d+$/ } @ids or return \%out;
    eval {
        for my $r ($schema->resultset('TodoReminder')->search({ todo_record_id => { -in => \@ids } })->all) {
            my ($ok) = $class->parse_offsets($r->offsets);
            $out{ $r->todo_record_id } = $ok if @$ok;
        }
        1;
    };
    return \%out;
}

# Returns { ok => 1, offsets => [...], rejected => [...] } or { ok => 0, error }.
sub save_reminders {
    my ($class, $schema, $todo_id, $str, $now) = @_;
    return { ok => 0, error => 'bad todo id' } unless defined $todo_id && $todo_id =~ /^\d+$/;
    my ($ok, $bad) = $class->parse_offsets($str);
    my $res = eval {
        my $rs = $schema->resultset('TodoReminder');
        my $row = $rs->search({ todo_record_id => $todo_id })->single;
        if (!@$ok) { $row->delete if $row }
        elsif ($row) { $row->update({ offsets => join(',', @$ok), updated_at => $now }) }
        else { $rs->create({ todo_record_id => $todo_id, offsets => join(',', @$ok), updated_at => $now }) }
        1;
    };
    return { ok => 0, error => 'Reminders table not available yet (run Schema Compare)', rejected => $bad } unless $res;
    return { ok => 1, offsets => $ok, rejected => $bad };
}

# ------------------------------------------------------------------- tokens ----

sub new_token {
    require Crypt::URandom;
    my $b = Crypt::URandom::urandom(32);
    my $t = encode_base64($b, '');
    $t =~ tr{+/}{-_}; $t =~ s/=+$//;
    return $t;                                  # 43 url-safe chars, 256 bits
}

sub hash_token { return sha256_hex($_[1] // '') }

sub _ct_eq {
    my ($a, $b) = @_;
    return 0 unless defined $a && defined $b && length $a == length $b;
    my $r = 0; $r |= ord(substr($a, $_, 1)) ^ ord(substr($b, $_, 1)) for 0 .. length($a) - 1;
    return $r == 0 ? 1 : 0;
}

# Validate a feed token. Fails CLOSED. Returns { ok => 1, user_id, token_id, scope }
# or { ok => 0, code }. $now_dt: DateTime in UTC (Comserv::Util::AppTime->now_dt).
sub validate_token {
    my ($class, $schema, $plain, $now_dt) = @_;
    my $deny = sub { return { ok => 0, code => $_[0] } };
    return $deny->('format') unless defined $plain && $plain =~ /^[A-Za-z0-9_-]{43,128}$/;
    my $h = $class->hash_token($plain);
    my $row = eval { $schema->resultset('ApiToken')->search({ token_hash => $h }, { rows => 1 })->single };
    return $deny->('lookup') if $@;
    return $deny->('unknown') unless $row && _ct_eq($row->token_hash, $h);
    my $res = eval {
        return $deny->('kind')     unless ($row->token_name // '') eq $TOKEN_NAME;
        return $deny->('inactive') unless $row->is_active;
        return $deny->('revoked')  if $row->revoked_at;
        if (my $exp = $row->expires_at) {
            require Comserv::Util::AppTime;
            $exp = Comserv::Util::AppTime->parse_stored($exp) unless ref $exp;
            return $deny->('expiry') unless ref $exp && $now_dt;
            return $deny->('expired') if DateTime->compare($exp, $now_dt) <= 0;
        }
        my $scope = Comserv::Util::AccessCheck->token_scope($schema, $row->id);
        # Feed tokens MUST carry the calendar read own_only scope; unscoped = refused.
        return $deny->('scope') unless $scope && !$scope->{_scope_error}
            && $scope->{own_only}
            && _has($scope->{scope_modules}, 'calendar')
            && _has($scope->{scope_actions}, 'read')
            && !_has_other($scope->{scope_actions}, 'read');
        return { ok => 1, user_id => $row->user_id, token_id => $row->id, scope => $scope, row => $row };
    };
    return $res && ref $res ? $res : $deny->('error');
}

sub _has { my ($l, $v) = @_; return 0 unless defined $l; return scalar grep { lc($_) eq $v } split /\s*,\s*/, $l }
sub _has_other { my ($l, $v) = @_; return 1 unless defined $l; return scalar grep { lc($_) ne $v } split /\s*,\s*/, $l }

# ---------------------------------------------------------- rate limiting ----

my %RATE;
sub rate_ok {
    my ($class, $key, $now) = @_;
    $now //= time;
    my $b = $RATE{$key} ||= [];
    @$b = grep { $_ > $now - $RATE_WINDOW } @$b;
    return 0 if @$b >= $RATE_MAX;
    push @$b, $now;
    %RATE = map { $_ => $RATE{$_} } grep { @{ $RATE{$_} } } keys %RATE if keys %RATE > 5000;
    return 1;
}
sub _rate_reset { %RATE = () }

# ---------------------------------------------------------------- redaction ----

sub redact {
    my ($class, $s) = @_;
    return $s unless defined $s;
    $s =~ s{(\bcalendar/feed/)[^\s/?#"'<>]+}{$1\[REDACTED\]}g;
    $s =~ s{([?&](?:token|feed_token)=)[^&\s"'<>]+}{$1\[REDACTED\]}gi;
    return $s;
}

# ---------------------------------------------------------- public host ----

# Public domains must be HTTPS. LAN/.local/localhost may be plain http.
sub transport_ok {
    my ($class, %a) = @_;
    my $host = lc($a{host} // ''); $host =~ s/:\d+$//;
    return 1 if $a{secure};
    # X-Forwarded-Proto counts only from a trusted proxy (Comserv::Util::ClientIP list).
    if (lc($a{forwarded_proto} // '') eq 'https' && defined $a{remote}) {
        require Comserv::Util::ClientIP;
        return 1 if Comserv::Util::ClientIP->is_trusted_proxy($a{remote});
    }
    return 1 if $host eq 'localhost' || $host =~ /\.local$/ || $host =~ /^127\./ || $host eq '::1'
        || $host =~ /^192\.168\./ || $host =~ /^10\./ || $host !~ /\./;
    return 0;
}

# ---------------------------------------------------------------- ICS text ----

sub ics_escape {
    my ($class, $s) = @_;
    $s = '' unless defined $s;
    $s =~ s/\r\n?/\n/g;
    $s =~ s/\\/\\\\/g;
    $s =~ s/;/\\;/g;
    $s =~ s/,/\\,/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/[\x00-\x08\x0B-\x1F\x7F]//g;
    return $s;
}

# Fold a content line at 75 octets (RFC 5545 3.1) without splitting UTF-8 chars.
sub ics_fold {
    my ($class, $line) = @_;
    my @out; my $cur = ''; my $limit = 75;
    for my $ch (split //, $line) {
        my $len = length encode_utf8($ch);
        if (length(encode_utf8($cur)) + $len > $limit) { push @out, $cur; $cur = ''; $limit = 74 }
        $cur .= $ch;
    }
    push @out, $cur;
    return join "\r\n ", @out;
}

# Strip private material from a todo description for the feed: internal-note
# sections, credential-looking lines, and links that are not app URLs.
sub public_description {
    my ($class, $text, $app_base) = @_;
    $text = '' unless defined $text;
    $text =~ s/^#+\s*(?:internal|admin|private)[^\n]*\n.*?(?=^#+\s|\z)//gims;
    $text = join "\n", grep { !/(?:password|passwd|secret|api[_ -]?key|token|bearer)\s*[:=]/i } split /\n/, $text;
    my $base = $app_base // '';
    $base =~ s{/+$}{};
    $text =~ s{\bhttps?://[^\s<>"']+}{ (length $base && index(lc $&, lc "$base/") == 0) || lc $& eq lc $base ? $& : '[link removed]' }ge;
    $text = substr($text, 0, 2000) . '...' if length $text > 2000;
    return $text;
}

sub _dt_utc { my ($s) = @_; $s =~ s/[-:]//g; $s =~ s/ /T/; return $s . 'Z' }

# Stored todo times (scheduled_start / scheduled_end) are Pacific wall-clock
# times, NOT UTC. Emitting them with a Z suffix showed items 8 hours early
# (Dec 2026 fix), so they go out as local times with
# TZID=America/Vancouver plus a VTIMEZONE block. DTSTAMP stays real UTC.
our $TZID = 'America/Vancouver';
sub _dt_local { my ($s) = @_; $s =~ s/[-:]//g; $s =~ s/ /T/; return $s }

# VTIMEZONE built from the server's own tz database (tzdata 2026f has
# America/Vancouver on permanent -0700, no DST; an older database would have
# PST/PDT). If Jan and Jul offsets match the zone is emitted as one fixed
# STANDARD component, otherwise as US-rule DAYLIGHT/STANDARD.
# VTIMEZONE for America/Vancouver, built from the server's own tz database so it
# matches current rules (tzdata 2026f: DST until 2026-03-08, then permanent
# -0700). Observances before the start year are dropped, but the last one at
# or before Jan 1 of that year is kept as the initial observance; later
# transitions keep their real dates (one-off, no RRULE).
my %VTZ_CACHE;
sub vtimezone_lines {
    my ($year) = @_;
    require DateTime; require DateTime::TimeZone;
    $year = DateTime->now->year unless $year && $year =~ /\A\d{4}\z/;
    my $tz = DateTime::TimeZone->new(name => $TZID);
    my $fmt = sub { my $s = shift; my $sg = $s < 0 ? '-' : '+'; $s = abs $s; sprintf('%s%02d%02d', $sg, int($s / 3600), int(($s % 3600) / 60)) };
    my $local = sub { my ($epoch, $off) = @_; DateTime->from_epoch(epoch => $epoch + $off, time_zone => 'UTC')->strftime('%Y%m%dT%H%M%S') };
    # Transitions found by scanning the tz database in 1-hour steps from 1970 on
    # (about 30 years; cached per process).
    my @tr;
    if (!exists $VTZ_CACHE{$TZID}) {
        my $end = DateTime->new(year => 2040, month => 1, day => 1, time_zone => 'UTC')->epoch;
        my $t0 = DateTime->new(year => 2020, month => 1, day => 1, time_zone => 'UTC')->epoch; my $prev = $tz->offset_for_datetime(DateTime->from_epoch(epoch => $t0, time_zone => 'UTC'));
        my @found;
        for (my $e = $t0 + 21600; $e <= $end; $e += 21600) {
            my $d = DateTime->from_epoch(epoch => $e, time_zone => 'UTC');
            my $o = $tz->offset_for_datetime($d);
            next if $o == $prev;
            my ($lo, $hi) = ($e - 21600, $e);          # bisect to the second
            while ($hi - $lo > 1) { my $m = int(($lo + $hi) / 2);
                $tz->offset_for_datetime(DateTime->from_epoch(epoch => $m, time_zone => 'UTC')) == $prev ? ($lo = $m) : ($hi = $m) }
            my $at = DateTime->from_epoch(epoch => $hi, time_zone => 'UTC');
            push @found, { epoch => $hi, total => $o, is_dst => $tz->is_dst_for_datetime($at), abbr => $tz->short_name_for_datetime($at) };
            $prev = $o;
        }
        $VTZ_CACHE{$TZID} = \@found;
    }
    @tr = @{ $VTZ_CACHE{$TZID} };
    if (!@tr) {   # fallback: single observance from the offset in January of $year
        my $d = DateTime->new(year => $year, month => 1, day => 1, hour => 12, time_zone => 'UTC');
        my $o = $tz->offset_for_datetime($d);
        return ('BEGIN:VTIMEZONE', "TZID:$TZID", 'BEGIN:STANDARD', 'TZOFFSETFROM:' . $fmt->($o), 'TZOFFSETTO:' . $fmt->($o),
            'TZNAME:' . $tz->short_name_for_datetime($d), 'DTSTART:19700101T000000', 'END:STANDARD', 'END:VTIMEZONE');
    }
    my $jan1 = DateTime->new(year => $year, month => 1, day => 1, time_zone => 'UTC')->epoch;
    my (@keep, $prev);
    for my $i (0 .. $#tr) {
        if ($tr[$i]{epoch} < $jan1) { $prev = $i; next }
        push @keep, $i;
    }
    unshift @keep, $prev if defined $prev;
    @keep = (0) unless @keep;
    my @L = ('BEGIN:VTIMEZONE', "TZID:$TZID");
    my $from = defined $prev ? $tr[$prev]{total} : $tr[0]{total} - ($tr[0]{is_dst} ? 3600 : 0);
    for my $i (@keep) {
        my $c = $tr[$i];
        push @L, $c->{is_dst} ? 'BEGIN:DAYLIGHT' : 'BEGIN:STANDARD',
            'TZOFFSETFROM:' . $fmt->($from), 'TZOFFSETTO:' . $fmt->($c->{total}), "TZNAME:$c->{abbr}",
            'DTSTART:' . $local->($c->{epoch}, $from),
            $c->{is_dst} ? 'END:DAYLIGHT' : 'END:STANDARD';
        $from = $c->{total};
    }
    push @L, 'END:VTIMEZONE';
    return @L;
}

# events: [{ uid, summary, description, url, sitename, start_date, start_dt, end_dt, offsets }]
#   start_dt/end_dt 'YYYY-MM-DD HH:MM:SS' Pacific wall clock (TZID America/Vancouver);
#   else all-day on start_date.
sub build_ics {
    my ($class, %a) = @_;
    my $stamp = _dt_utc($a{now} // '1970-01-01 00:00:00');
    # caldav => 1 builds a calendar OBJECT for a CalDAV PUT: RFC 4791 forbids
    # METHOD there, and the subscription refresh hints do not apply.
    my @L = ('BEGIN:VCALENDAR', 'VERSION:2.0', 'PRODID:-//Comserv//Calendar Feed 1.0//EN',
             'CALSCALE:GREGORIAN');
    push @L, 'METHOD:PUBLISH' unless $a{caldav};
    push @L, 'X-WR-CALNAME:' . $class->ics_escape($a{name} // 'Comserv');
    push @L, 'REFRESH-INTERVAL;VALUE=DURATION:PT30M', 'X-PUBLISHED-TTL:PT30M' unless $a{caldav};
    push @L, "X-WR-TIMEZONE:$TZID";
    if (grep { $_->{start_dt} } @{ $a{events} || [] }) {
        push @L, vtimezone_lines(DateTime->now->year);
    }
    for my $e (@{ $a{events} || [] }) {
        push @L, 'BEGIN:VEVENT', 'UID:' . $class->ics_escape($e->{uid}), "DTSTAMP:$stamp";
        if ($e->{start_dt}) {
            push @L, "DTSTART;TZID=$TZID:" . _dt_local($e->{start_dt});
            push @L, "DTEND;TZID=$TZID:" . _dt_local($e->{end_dt}) if $e->{end_dt};
        } else {
            (my $d = $e->{start_date}) =~ s/-//g;
            push @L, "DTSTART;VALUE=DATE:$d";
            if ($e->{end_date}) { (my $x = $e->{end_date}) =~ s/-//g; push @L, "DTEND;VALUE=DATE:$x" }
        }
        push @L, 'SUMMARY:' . $class->ics_escape($e->{summary});
        push @L, 'DESCRIPTION:' . $class->ics_escape($e->{description}) if defined $e->{description} && length $e->{description};
        push @L, 'LOCATION:' . $class->ics_escape($e->{location}) if defined $e->{location} && length $e->{location};
        push @L, 'URL:' . $e->{url} if $e->{url} && $e->{url} =~ m{^https?://[^\s"<>]+$};
        push @L, 'CATEGORIES:' . $class->ics_escape($e->{sitename}) if $e->{sitename};
        if ($e->{rrule} && $e->{rrule} =~ /^FREQ=/) {
            my $rr = $e->{rrule};
            $rr =~ s/[^A-Z0-9=;,:_-]//g;
            push @L, "RRULE:$rr" if $rr =~ /^FREQ=/;
        }
        push @L, 'STATUS:' . ($e->{done} ? 'CANCELLED' : 'CONFIRMED');
        for my $o (@{ $e->{offsets} || [] }) {
            next unless defined $class->offset_minutes($o);
            push @L, 'BEGIN:VALARM', 'ACTION:DISPLAY', "TRIGGER:$o",
                     'DESCRIPTION:' . $class->ics_escape($e->{summary}), 'END:VALARM';
        }
        push @L, 'END:VEVENT';
    }
    push @L, 'END:VCALENDAR';
    return join('', map { $class->ics_fold($_) . "\r\n" } @L);
}

# ------------------------------------------------------------ feed content ----

# The owner's SiteNames from user_site_roles at request time ('none' grants nothing),
# narrowed by calendar.visible_sites when set, each checked with AccessCheck
# (todo read, own_only via the token scope).
sub feed_sites {
    my ($class, $schema, $user, $scope, $visible) = @_;
    my %names;
    eval {
        for my $r ($schema->resultset('UserSiteRole')->search({ user_id => $user->{user_id}, is_active => 1 })->all) {
            my $s = eval { $schema->resultset('Site')->find($r->site_id) } or next;
            my $n = $s->name // ''; $names{$n} = 1 if length $n;
        }
        1;
    } or return [];
    if ($visible && ref $visible eq 'ARRAY' && @$visible) {
        my %v = map { $_ => 1 } @$visible;
        %names = map { $_ => 1 } grep { $v{$_} } keys %names;
    }
    my @ok;
    for my $site (sort keys %names) {
        next if Comserv::Util::AccessCheck->is_no_rights_site($site);
        my $acc = Comserv::Util::AccessCheck->check($schema, user => $user, module => 'calendar',
            action => 'read', sitename => $site, token => $scope, legacy_roles => [qw(admin developer)]);
        my $acc2 = $acc->{ok} ? Comserv::Util::AccessCheck->check($schema, user => $user, module => 'todo',
            action => 'read', sitename => $site, token => $scope, legacy_roles => [qw(admin developer)]) : $acc;
        push @ok, $site if $acc->{ok} && $acc2->{ok};
    }
    return \@ok;
}

sub feed_events {
    my ($class, $schema, %a) = @_;
    my $user = $a{user}; my $sites = $a{sites} || [];
    return [] unless @$sites;
    my $own = $class->_viewer_where($user);
    my @todos = eval { $schema->resultset('Todo')->search(
        { -and => [ $own, { sitename => { -in => $sites } },
                    $class->_in_date_window($a{from}, $a{to}),
                    { status => { -not_in => [qw(3 4 DONE CANCELLED)] } } ] },
        { order_by => ['start_date', 'record_id'], rows => 1000 })->all };
    my $rem = $class->load_reminders($schema, map { $_->record_id } @todos);
    my $base = $a{app_base} // ''; $base =~ s{/+$}{};
    my @ev;
    for my $t (@todos) {
        # Defence in depth: never emit a record the user does not own.
        next unless Comserv::Util::AccessCheck->owns('todo', $t, $user);
        my $id = $t->record_id;
        # Prefer scheduled_start (timed) or scheduled_date (all-day) so an item
        # dated only on scheduled_date is not shown on its (older) start_date.
        my ($ss, $se) = (eval { $t->get_column('scheduled_start') }, eval { $t->get_column('scheduled_end') });
        $ss = $class->ymd($ss) ? $ss : '';
        $ss = "$ss" if defined $ss && $ss ne '';
        $se = "$se" if defined $se && $se ne '';
        my $sd = $class->ymd(eval { $t->get_column('scheduled_date') })
              || $class->ymd(eval { $t->get_column('start_date') })
              || $class->ymd(eval { $t->get_column('due_date') })
              || next;
        my $url = length $base ? "$base/todo/details?record_id=$id" : undef;
        my $desc = $class->public_description($t->get_column('description'), $base);
        $desc .= ($desc ? "\n\n" : '') . "Todo #$id: $url" if $url;
        my %e = (uid => "todo-$id\@comserv", summary => $t->get_column('subject'), description => $desc,
                 url => $url, sitename => $t->get_column('sitename'), offsets => $rem->{$id} || [],
                 todo_type => (eval { $t->get_column('todo_type') } // ''),
                 is_fixed  => (eval { $t->get_column('is_fixed') } ? 1 : 0),
                 is_recurring => (eval { $t->get_column('is_recurring') } ? 1 : 0),
                 comments => (eval { $t->get_column('comments') } // ''),
                 project_id => (eval { $t->get_column('project_id') } // ''),
                 time_of_day => (eval { $t->get_column('time_of_day') } // ''));
        my $rr = $class->_event_rrule($t);
        $e{rrule} = $rr if $rr;
        if ($ss && $ss =~ /^\d{4}-\d\d-\d\d[ T]\d\d:\d\d(:\d\d)?/ && substr($ss, 0, 10) ne '0000-00-00') {
            $ss =~ s/T/ /; $ss .= ':00' if length $ss == 16;
            $e{start_dt} = substr($ss, 0, 19);
            if ($se && $se =~ /^\d{4}-\d\d-\d\d[ T]\d\d:\d\d/ && $se gt $ss) { $se =~ s/T/ /; $se .= ':00' if length $se == 16; $e{end_dt} = substr($se, 0, 19) }
        } else {
            $e{start_date} = $sd;
            require DateTime;
            my ($y, $m, $d) = split /-/, $sd;
            my $dt = eval { DateTime->new(year => $y, month => $m, day => $d)->add(days => 1) };
            $e{end_date} = $dt->ymd if $dt;
        }
        push @ev, \%e;
    }
    return \@ev;
}


# ---------------------------------------------------------- date helpers ----

# YYYY-MM-DD from a date, datetime, or DateTime object. Zero / invalid dates
# are empty so a scheduled_date of 0000-00-00 does not win.
sub ymd {
    my ($class, $v) = @_;
    return '' unless defined $v && $v ne '';
    return $v->ymd if ref($v) && eval { $v->can('ymd') };
    my $s = "$v";
    return $1 if $s =~ /^(\d{4}-\d{2}-\d{2})/ && $1 ne '0000-00-00';
    return '';
}

# Minutes from midnight for scheduled_start or time_of_day. Untimed = 24*60
# so they sort after timed items in the same personal/work group.
sub _time_sort_key {
    my ($class, $h) = @_;
    my $ss = $h->{scheduled_start} // '';
    $ss = $ss->strftime('%Y-%m-%d %H:%M:%S') if ref($ss) && eval { $ss->can('strftime') };
    $ss = "$ss";
    return $1 * 60 + $2 if $ss =~ /(?:^|[ T])(\d{1,2}):(\d{2})/;
    my $tod = $h->{time_of_day} // '';
    $tod = sprintf('%02d:%02d', $tod->hours, $tod->minutes) if ref($tod) && eval { $tod->can('hours') };
    $tod = "$tod";
    return $1 * 60 + $2 if $tod =~ /^(\d{1,2}):(\d{2})/;
    return 24 * 60;
}

# Personal appointments first: is_fixed, or appointment/meeting/event/reminder
# (and lunch/break subjects via is_calendar_fixture).
sub is_personal_item {
    my ($class, $h) = @_;
    return 0 unless $h && ref $h eq 'HASH';
    return 1 if $h->{is_fixed};
    return is_calendar_fixture($h) ? 1 : 0;
}

# Date-window predicate for feed_events: the usual start/due range, or a
# scheduled_date / scheduled_start that falls in [from, to] (inclusive).
sub _in_date_window {
    my ($class, $from, $to) = @_;
    return {
        -or => [
            { -and => [
                { -or => [
                    { start_date => { '>=', $from } },
                    { due_date   => { '>=', $from } },
                ] },
                { start_date => { '<=', $to } },
            ] },
            { scheduled_date  => { -between => [ $from, $to ] } },
            { scheduled_start => { -between => [ "$from 00:00:00", "$to 23:59:59" ] } },
            # Recurring series whose stored start is before the window still occur inside it.
            { -and => [
                { is_recurring => 1 },
                { -or => [
                    { start_date => { '<=', $to } },
                    { start_date => undef },
                ] },
            ] },
        ],
    };
}

# User's todos for one day across feed_sites (calendar phase 1 filter).
# No worktree/branch filter — this is the person's real day.
# Returns { date, sites, items } where items are hashrefs for JSON/HTML.
# The url field is the relative /todo/details?record_id=ID path.
sub my_day_items {
    my ($class, $schema, %a) = @_;
    my $user  = $a{user} || {};
    my $date  = $class->ymd($a{date});
    my $sites = $class->feed_sites($schema, $user, $a{scope}, $a{visible});
    return { date => $date, sites => $sites, items => [] } unless $date && @$sites;

    my $own = $class->_viewer_where($user);
    my @todos = eval { $schema->resultset('Todo')->search(
        { -and => [
            $own,
            { sitename => { -in => $sites } },
            { status   => { -not_in => [qw(3 4 DONE CANCELLED)] } },
            { -or => [
                { start_date      => $date },
                { due_date        => $date },
                { scheduled_date  => $date },
                { scheduled_start => { -like => "$date%" } },
                { -and => [
                    { is_recurring => 1 },
                    { -or => [
                        { start_date => { '<=', $date } },
                        { start_date => undef },
                    ] },
                ] },
            ] },
        ] },
        { order_by => ['scheduled_start', 'time_of_day', 'sort_order', 'record_id'], rows => 1000 }
    )->all };
    @todos = () if $@;

    my %seen;
    my @items;
    for my $t (@todos) {
        next unless Comserv::Util::AccessCheck->owns('todo', $t, $user);
        my $id = eval { $t->record_id } or next;
        next if $seen{$id}++;
        if (eval { $t->get_column('is_recurring') }) {
            # A due_date / scheduled_date / scheduled_start / start_date on
            # $date is kept even when the recurrence rule does not fire today.
            unless ($class->_direct_date_match($t, $date)) {
                my $sd = $class->ymd(eval { $t->get_column('start_date') });
                next if $sd && $sd gt $date;
                next unless recurring_matches_date($t, $date);
            }
        }
        push @items, $class->_todo_to_my_day_item($t, $date);
    }
    $class->_merge_hk_intake($schema, $user, $date, \@items);
    @items = sort {
        ($b->{is_personal} <=> $a->{is_personal})
        || ($class->_time_sort_key($a) <=> $class->_time_sort_key($b))
        || (($a->{sort_order} // 0) <=> ($b->{sort_order} // 0))
        || (($a->{record_id}  // 0) <=> ($b->{record_id}  // 0))
    } @items;
    return { date => $date, sites => $sites, items => \@items };
}

# Attach today's IntakeLog state (MealSlots->intake_state) to hk_day_slot items.
# Does not change the todo; IntakeLog is the source of truth.
sub _merge_hk_intake {
    my ($class, $schema, $user, $date, $items) = @_;
    return unless $schema && $items && grep { $_->{hk_slot} } @$items;
    my $uid = $user->{user_id};
    return unless defined $uid && "$uid" =~ /^\d+$/;
    my $st = eval {
        Comserv::Util::HealthKitchen::MealSlots->intake_state(
            $schema, { user_id => $uid }, $date, { any_site => 1 }
        );
    } || {};
    for my $h (@$items) {
        my $slot = $h->{hk_slot} or next;
        my $site = $h->{sitename} // '';
        my $row  = ( $st->{by_site}{$site} && $st->{by_site}{$site}{$slot} )
                || $st->{by_slot}{$slot}
                || {};
        $h->{hk_started}  = $row->{started};
        $h->{hk_ended}    = $row->{ended};
        $h->{hk_done}     = $row->{done} ? 1 : 0;
        $h->{hk_duration} = $row->{duration};
    }
}

sub _col_str {
    my ($t, $col) = @_;
    my $v = eval { $t->get_column($col) };
    return '' unless defined $v && $v ne '';
    return $v->ymd if ref($v) && eval { $v->can('ymd') };
    return $v->strftime('%Y-%m-%d %H:%M:%S') if ref($v) && eval { $v->can('strftime') };
    return "$v";
}

sub _norm_dt {
    my ($s) = @_;
    return undef unless defined $s && $s =~ /^\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}/;
    $s =~ s/T/ /;
    $s .= ':00' if length $s == 16;
    return substr($s, 0, 19);
}

# Owner / assignee / poster match for this viewer. Todo has no assigned_to
# column: assignment is developer (also owner, username_of_poster, user_id).
# Plain column equality so indexes can be used. On the live ency.todo table
# owner, developer, and username_of_poster are utf8mb4_unicode_520_ci, so
# '=' already matches without regard to case (e.g. 'Shanta' = 'shanta').
# AccessCheck::owns remains the case-insensitive Perl-side check.
sub _viewer_where {
    my ($class, $user) = @_;
    my $uid = $user->{user_id};
    my $un  = $user->{username} // '';
    my @or;
    push @or, { user_id => $uid } if defined $uid && "$uid" =~ /^\d+$/;
    if (length $un) {
        push @or, { owner => $un };
        push @or, { developer => $un };
        push @or, { username_of_poster => $un };
    }
    return @or ? { -or => \@or } : { user_id => -1 };
}

# True when a stored date column already equals the requested day.
sub _direct_date_match {
    my ($class, $t, $date) = @_;
    return 0 unless $date;
    return 1 if ($class->ymd(eval { $t->get_column('start_date') }) || '') eq $date;
    return 1 if ($class->ymd(eval { $t->get_column('due_date') }) || '') eq $date;
    return 1 if ($class->ymd(eval { $t->get_column('scheduled_date') }) || '') eq $date;
    my $ss = _col_str($t, 'scheduled_start');
    return 1 if $ss && $ss =~ /^\Q$date\E/;
    return 0;
}

# Map a stored recurrence_rule to an ICS RRULE value, or undef.
sub _event_rrule {
    my ($class, $t) = @_;
    return unless eval { $t->get_column('is_recurring') };
    my $rule = eval { $t->get_column('recurrence_rule') } // '';
    $rule =~ s/^RRULE://i;
    $rule =~ s/^\s+//;
    $rule =~ s/\s+$//;
    return unless length $rule;
    my $lc = lc $rule;
    my %map = (
        daily    => 'FREQ=DAILY',
        weekdays => 'FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR',
        weekly   => 'FREQ=WEEKLY',
        biweekly => 'FREQ=WEEKLY;INTERVAL=2',
        monthly  => 'FREQ=MONTHLY',
        yearly   => 'FREQ=YEARLY',
    );
    return $map{$lc} if $map{$lc};
    if ($lc =~ /freq=/) {
        $rule = uc $rule;
        $rule =~ s/[^A-Z0-9=;,:_-]//g;
        return $rule if $rule =~ /^FREQ=/;
    }
    return;
}

# Rebase a datetime onto $date, keeping the clock time (PT wall clock as stored).
sub _rebase_dt {
    my ($dt, $date) = @_;
    return $dt unless $dt && $date && $date =~ /^\d{4}-\d{2}-\d{2}$/;
    return $dt unless $dt =~ /^\d{4}-\d{2}-\d{2}[ T](\d{2}:\d{2}(?::\d{2})?)/;
    my $clock = $1;
    $clock .= ':00' if length $clock == 5;
    return "$date $clock";
}

sub _todo_to_my_day_item {
    my ($class, $t, $date) = @_;
    my $id    = $t->record_id;
    my $stype = lc(_col_str($t, 'todo_type') || 'task') || 'task';
    my $fixed = (eval { $t->get_column('is_fixed') } || 0) ? 1 : 0;
    my $tod   = _col_str($t, 'time_of_day');
    $tod = $1 if $tod && $tod =~ /^(\d{1,2}:\d{2}(?::\d{2})?)/;
    $tod = undef unless $tod;
    my $start = _norm_dt(_col_str($t, 'scheduled_start'));
    my $end   = _norm_dt(_col_str($t, 'scheduled_end'));
    my $rec   = (eval { $t->get_column('is_recurring') } || 0) ? 1 : 0;
    # Times are America/Vancouver (PT) wall-clock values as stored. Rebase
    # only recurring series onto the requested date. A non-recurring todo
    # that matched by due_date, scheduled_date, or a multi-day span keeps
    # its real timestamps; do not invent a time on $date.
    if ($date && $rec) {
        $start = _rebase_dt($start, $date) if $start;
        $end   = _rebase_dt($end,   $date) if $end;
    }
    my $h = {
        record_id       => 0 + $id,
        subject         => scalar(_col_str($t, 'subject')),
        sitename        => scalar(_col_str($t, 'sitename')),
        todo_type       => $stype,
        is_fixed        => $fixed,
        scheduled_start => $start,
        scheduled_end   => $end,
        time_of_day     => $tod,
        sort_order      => 0 + (eval { $t->get_column('sort_order') } || 0),
        status          => scalar(_col_str($t, 'status')),
        priority        => 0 + (eval { $t->get_column('priority') } || 0),
        is_blocking     => (eval { $t->get_column('is_blocking') } || 0) ? 1 : 0,
        url             => "/todo/details?record_id=$id",
    };
    my $pid = eval { $t->get_column('project_id') };
    if (defined $pid && "$pid" =~ /^\d+$/ && $pid > 0) {
        $h->{project_id} = 0 + $pid;
        $h->{project_url} = "/project/details?project_id=" . $h->{project_id};
        my $proj = eval { $t->project };
        my $pname = $proj ? eval { $proj->name } : undef;
        $h->{project_name} = $pname if defined $pname && length $pname;
    }
    $h->{is_personal} = $class->is_personal_item($h);
    my $hk = Comserv::Util::HealthKitchen::SlotRecipe->parse_slot(_col_str($t, 'comments'));
    $h->{hk_slot} = $hk if $hk && Comserv::Util::HealthKitchen::MealSlots->is_hk_day_slot($hk);
    my $start_day = $start ? substr($start, 0, 10) : '';
    my $end_day   = $end   ? substr($end,   0, 10) : '';
    # Recurring clocks have been rebased onto $date. Non-recurring times
    # count only when they fall on $date, or the stored span covers $date.
    # Otherwise show no time (do not reuse another day's clock or invent one).
    my $times_on_date = 1;
    if ($date && !$rec && $start_day) {
        $times_on_date = ($start_day eq $date)
                      || ($end_day && $start_day le $date && $end_day ge $date);
    }
    my $time_lbl = '';
    if ($times_on_date && ($h->{scheduled_start} // '') =~ /(?:[ T])(\d{1,2}:\d{2})/) {
        $time_lbl = $1;
        if (($h->{scheduled_end} // '') =~ /(?:[ T])(\d{1,2}:\d{2})/) {
            $time_lbl .= "-$1";
        }
    }
    elsif ($times_on_date && ($h->{time_of_day} // '') =~ /^(\d{1,2}:\d{2})/) {
        $time_lbl = $1;
    }
    $h->{time_lbl} = $time_lbl;
    return $h;
}

1;
