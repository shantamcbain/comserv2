package Comserv::Model::AI2::DailyPlanContext;
# Phase 1 (todo #2840): server-side Daily Planning context for POST /ai2/chat
# when context=daily_plan. Read-only. The client may send a date; it must not
# send the todo list -- any client "todos" field is ignored.
#
# Prefer CalendarFeed::my_day_items when present (todo #2841, may land in
# this worktree). Else CalendarFeed::feed_sites + our loader. Else
# user_site_roles + the Todo model. Overdue items are added by this
# module because my_day_items is the day's scheduled list only.
#
# Ownership: every todo that reaches the prompt must pass AccessCheck->owns
# (user_id / owner / username_of_poster / developer), the same rule as
# /api/planning/my_day. If AccessCheck or own_where cannot be used, the
# loader fails closed and returns no todos.
#
# Feature flag (same pattern as HerbsThenWeb: $c->config->{...}{enabled} // 1):
#   $c->config->{AI2}{daily_plan_context}{enabled}
# Default is ON for logged-in users when the key is unset. Turn it off by
# setting AI2.daily_plan_context.enabled to 0 in the Catalyst config.
use strict;
use warnings;
use DateTime;
use Comserv::Util::AppTime;

# Caps keep the system prompt from swallowing the user's question.
use constant MAX_TODOS => 60;
use constant MAX_CHARS => 8000;
use constant MAX_DESC  => 160;
use constant USER_TZ   => 'America/Vancouver';
# Safety cap after the date+own filter, not instead of it.
use constant MAX_QUERY_ROWS => 1000;

our @DONE_STATUSES = (3, 4, 'DONE', 'Completed', 'completed', 'Closed', 'closed', 'Done');
my %DONE = map { $_ => 1 } @DONE_STATUSES;

# ---- date ----

sub today_ymd {
    my ($class, $c) = @_;
    if ($c) {
        my $d = eval { Comserv::Util::AppTime->today_ymd_for($c) };
        return $d if $d && $d =~ /^\d{4}-\d{2}-\d{2}$/;
    }
    return Comserv::Util::AppTime->app_strftime('%Y-%m-%d');
}

# Valid YYYY-MM-DD, else today in PT (America/Vancouver). $today is injectable for tests.
sub parse_date {
    my ($class, $raw, $today) = @_;
    $today ||= $class->today_ymd;
    return $today unless defined $raw && !ref($raw) && $raw =~ /\S/;
    return $today unless $raw =~ /^\s*(\d{4})-(\d{2})-(\d{2})\s*$/;
    my ($y, $m, $d) = ($1, $2, $3);
    my $dt = eval { DateTime->new(year => $y, month => $m, day => $d, time_zone => USER_TZ) };
    return $today unless $dt && $dt->ymd eq sprintf('%04d-%02d-%02d', $y, $m, $d);
    return $dt->ymd;
}

# ---- guests / flag ----

sub is_guest {
    my ($class, $user) = @_;
    return 1 unless $user && ref($user) eq 'HASH';
    my $uid = $user->{user_id};
    return 1 unless defined $uid && length($uid) && $uid =~ /\S/;
    my $un = lc($user->{username} // '');
    return 1 if $un eq '' || $un eq 'guest' || $un eq 'anonymous';
    return 0;
}

sub user_from_c {
    my ($class, $c) = @_;
    return {} unless $c;
    return {
        user_id  => eval { $c->session->{user_id} },
        username => eval { $c->session->{username} } // '',
        roles    => eval { $c->session->{roles} } || [],
    };
}

# Default ON when the config key is unset, matching HerbsThenWeb.
# Guests are never enabled. $c may be a real Catalyst context or a test stub
# that implements config() and optionally session().
sub feature_enabled {
    my ($class, $c) = @_;
    my $user = $class->user_from_c($c);
    return 0 if $class->is_guest($user) && eval { $c->session };
    my $flag = eval { $c->config->{AI2}{daily_plan_context}{enabled} };
    return 0 if defined $flag && !$flag;
    return 1;
}

# True when the client asked for context=daily_plan, or the originating
# page is /planning/daily* or /planning/my_day* (covers /ai/widget sending
# page_path but forgetting context=).
sub request_wants_daily_plan {
    my ($class, %args) = @_;
    my $ctx = lc($args{context} // '');
    return 1 if $ctx eq 'daily_plan';
    my $path = $args{page_path} // '';
    $path =~ s/\?.*//;
    return 1 if $path =~ m{^/planning/(?:daily|my_day)(?:/|$)};
    return 0;
}

sub date_from_page_path {
    my ($class, $path) = @_;
    $path = '' unless defined $path;
    $path =~ s/\?.*//;
    return $1 if $path =~ m{^/planning/(?:daily|my_day)/(\d{4}-\d{2}-\d{2})(?:/|$)};
    return '';
}

# Entry used by /ai2/chat. Flag off means no context is built.
sub context_for_chat {
    my ($class, $c, %args) = @_;
    unless ($class->feature_enabled($c)) {
        return { ok => 0, reason => 'disabled', context => '', date => '', sites => [] };
    }
    return $class->build($c, %args);
}

# ---- AccessCheck (fail closed if it cannot be loaded) ----

# Override in tests to simulate a missing module. Returns the class name or ''.
sub _access_check {
    return eval { require Comserv::Util::AccessCheck; 'Comserv::Util::AccessCheck' } || '';
}

sub own_where_for {
    my ($class, $user) = @_;
    my $ac = $class->_access_check or return;
    return unless $user && ref($user) eq 'HASH';
    return unless (defined $user->{user_id} && $user->{user_id} =~ /^\d+$/)
               || (defined $user->{username} && length $user->{username});
    my $cond = eval { $ac->own_where('todo', $user) };
    return if $@ || !$cond || ref($cond) ne 'HASH';
    return $cond;
}

# True only when owns() is explicitly true. Any error or undef is a deny.
sub item_is_owned {
    my ($class, $item, $user, $schema) = @_;
    my $ac = $class->_access_check or return 0;
    return 0 unless $item && $user && ref($user) eq 'HASH';
    my $target = $item;
    unless (_has_own_fields($item)) {
        my $id = $item->{record_id} || $item->{id};
        return 0 unless $id && $schema && ref($schema);
        $target = eval { $schema->resultset('Todo')->find($id) } or return 0;
    }
    my $ok = eval { $ac->owns('todo', $target, $user) };
    return ($ok && !$@) ? 1 : 0;
}

sub _has_own_fields {
    my ($item) = @_;
    return 0 unless $item && ref($item);
    for my $k (qw(user_id owner developer username_of_poster)) {
        my $v;
        if (ref($item) eq 'HASH') {
            $v = $item->{$k};
        } else {
            $v = eval { $item->get_column($k) };
            $v = eval { $item->{$k} } if !defined $v;
        }
        return 1 if defined $v && $v ne '';
    }
    return 0;
}

sub owned_items {
    my ($class, $items, $user, $schema) = @_;
    return [] unless $items && ref($items) eq 'ARRAY';
    return [] unless $class->_access_check;
    return [] unless $user && ref($user) eq 'HASH';
    return [ grep { $class->item_is_owned($_, $user, $schema) } @$items ];
}

# ---- sites ----

sub can_use_feed_sites {
    return eval { require Comserv::Util::CalendarFeed; Comserv::Util::CalendarFeed->can('feed_sites') } ? 1 : 0;
}

sub can_use_my_day_items {
    return eval { require Comserv::Util::CalendarFeed; Comserv::Util::CalendarFeed->can('my_day_items') } ? 1 : 0;
}

# Case-insensitive unique names, trimmed, 'none' dropped. First spelling wins.
# If AccessCheck cannot be loaded, fail closed (no sites) rather than skipping
# the no-rights-site filter.
sub dedupe_sites {
    my ($class, $sites) = @_;
    $sites = [] unless $sites && ref($sites) eq 'ARRAY';
    my $ac = $class->_access_check;
    return [] unless $ac;
    my %seen;
    my @out;
    for my $raw (@$sites) {
        next unless defined $raw && !ref($raw);
        my $s = $raw;
        $s =~ s/^\s+|\s+$//g;
        next unless length $s;
        next if $ac->is_no_rights_site($s);
        next if lc($s) eq 'none';
        my $key = lc $s;
        next if $seen{$key}++;
        push @out, $s;
    }
    return \@out;
}

# Raw SiteNames from user_site_roles (may contain duplicates). Fallback path.
sub role_sitenames {
    my ($class, $schema, $user_id) = @_;
    return [] unless $schema && defined $user_id;
    my @names;
    eval {
        my @rows = $schema->resultset('UserSiteRole')->search({
            user_id   => $user_id,
            site_id   => { '!=' => undef },
            is_active => 1,
        })->all;
        for my $r (@rows) {
            my $site = eval { $schema->resultset('Site')->find($r->site_id) } or next;
            my $n = eval { $site->name } // '';
            push @names, $n if length $n;
        }
        1;
    };
    return \@names;
}

# Site list for the user: CalendarFeed::feed_sites when present, else roles.
# Always deduplicated. $visible is left undef so "all sites" is the default
# (calendar.visible_sites would narrow; phase 1 is all-sites).
sub sites_for_user {
    my ($class, $schema, $user, %opt) = @_;
    return [] unless $user && $user->{user_id};
    my $raw;
    my $use_feed = !$opt{force_fallback} && $class->can_use_feed_sites;
    if ($use_feed) {
        $raw = eval {
            Comserv::Util::CalendarFeed->feed_sites($schema, $user, $opt{token}, $opt{visible});
        };
        $raw = undef unless $raw && ref($raw) eq 'ARRAY';
    }
    if (!$raw) {
        $raw = $class->role_sitenames($schema, $user->{user_id});
    }
    return $class->dedupe_sites($raw);
}

# ---- classify / format (pure; used by the test) ----

sub _ymd {
    my ($v) = @_;
    return '' unless defined $v && $v ne '';
    if (ref $v) {
        $v = eval { $v->can('ymd') ? $v->ymd : "$v" } // '';
    }
    $v = "$v";
    return length($v) >= 10 && $v =~ /^(\d{4}-\d{2}-\d{2})/ ? $1 : '';
}

sub is_done {
    my ($class, $status) = @_;
    return 0 unless defined $status;
    return $DONE{$status} ? 1 : 0;
}

# Returns 'today', 'overdue', or undef (future / undated / done).
sub classify_item {
    my ($class, $item, $date) = @_;
    return unless $item && ref($item) eq 'HASH' && $date;
    return if $class->is_done($item->{status});
    return 'today' if $item->{matches_date} || $item->{recurring_today};
    my $start = _ymd($item->{start_date});
    my $due   = _ymd($item->{due_date});
    return 'today'   if $start && $start eq $date;
    return 'today'   if !$start && $due && $due eq $date;
    return 'overdue' if $start && $start lt $date;
    return 'overdue' if !$start && $due && $due lt $date;
    return;
}

sub _clip {
    my ($s, $n) = @_;
    $s = '' unless defined $s;
    $s =~ s/\s+/ /g;
    $s =~ s/^\s+|\s+$//g;
    return $s if length($s) <= $n;
    return substr($s, 0, $n - 1) . '...';
}

sub format_item_line {
    my ($class, $item) = @_;
    $item ||= {};
    my $id   = $item->{record_id} // $item->{id} // '?';
    my $site = $item->{sitename} // '';
    my $subj = _clip($item->{subject} // '(no subject)', 120);
    my $time = $item->{time_of_day} // '';
    $time =~ s/:00$// if $time =~ /^\d{2}:\d{2}:00$/;
    my $ss = $item->{scheduled_start} // '';
    my $se = $item->{scheduled_end} // '';
    my $when = '';
    if ($ss && $se) {
        $when = _ymd($ss) eq _ymd($se)
            ? (substr($ss, 11, 5) . '-' . substr($se, 11, 5))
            : "$ss-$se";
    } elsif ($time) {
        $when = $time;
    } else {
        my $start = _ymd($item->{start_date});
        my $due   = _ymd($item->{due_date});
        $when = $start && $due && $start ne $due ? "start $start due $due"
              : $start ? "start $start"
              : $due   ? "due $due"
              : '';
    }
    my $st = defined $item->{status}   ? "status=$item->{status}"     : '';
    my $pr = defined $item->{priority} ? "priority=$item->{priority}" : '';
    my $desc = _clip($item->{description} // '', MAX_DESC);
    my $site_bit = length($site) ? " [$site]" : '';
    my $line = "- #$id$site_bit $subj";
    $line .= " | $when" if $when;
    my $meta = join(' ', grep { length } $st, $pr);
    $line .= " | $meta" if $meta;
    $line .= " | $desc" if $desc;
    return $line;
}

# Build the system-prompt block from already-classified item hashes.
# Client-supplied todo lists are not accepted here: only $args{items}.
sub format_context {
    my ($class, %args) = @_;
    my $date  = $args{date} || $class->today_ymd;
    my $sites = $class->dedupe_sites($args{sites} || []);
    my $items = $args{items};
    $items = [] unless $items && ref($items) eq 'ARRAY';
    # Defence: never honour a client "todos" array even if a caller passes one.
    my @today;
    my @overdue;
    for my $it (@$items) {
        next unless $it && ref($it) eq 'HASH';
        my $bucket = $class->classify_item($it, $date) or next;
        if ($bucket eq 'today') { push @today, $it }
        else { push @overdue, $it }
    }
    my $max = $args{max_todos} || MAX_TODOS;
    $max = MAX_TODOS if $max > MAX_TODOS || $max < 1;
    my $max_chars = $args{max_chars} || MAX_CHARS;
    $max_chars = MAX_CHARS if $max_chars > MAX_CHARS || $max_chars < 200;

    my $today_n   = scalar @today;
    my $overdue_n = scalar @overdue;
    my $kept_today = @today > $max ? $max : scalar @today;
    my @keep_today = $kept_today ? @today[0 .. $kept_today - 1] : ();
    my $room = $max - $kept_today;
    my $kept_overdue = @overdue > $room ? $room : scalar @overdue;
    my @keep_overdue = $kept_overdue ? @overdue[0 .. $kept_overdue - 1] : ();

    my @lines = (
        "Daily plan for $date (America/Vancouver).",
        'This block is built on the server for the logged-in user. It is read-only:',
        'do not claim you saved, rescheduled, or created anything. Use this list as',
        'the source of truth for today\'s todos; ignore any todo list in the page',
        'extract or in the client request.',
        'Sites: ' . (@$sites ? join(', ', @$sites) : '(none)'),
        "Scheduled today ($today_n):",
    );
    push @lines, @keep_today ? map { $class->format_item_line($_) } @keep_today
                             : ('- (none)');
    push @lines, "Overdue ($overdue_n):";
    push @lines, @keep_overdue ? map { $class->format_item_line($_) } @keep_overdue
                               : ('- (none)');

    my $text = join("\n", @lines);
    my $truncated = 0;
    if (length($text) > $max_chars) {
        $text = substr($text, 0, $max_chars - 16) . "\n...[truncated]\n";
        $truncated = 1;
    }
    my $omitted = ($today_n - $kept_today) + ($overdue_n - $kept_overdue);
    if ($omitted > 0) {
        $truncated = 1;
        my $note = "($omitted more todos omitted by the size cap.)";
        if (length($text) + 1 + length($note) <= $max_chars) {
            $text .= "\n$note";
        }
    }
    return {
        text         => $text,
        truncated    => $truncated,
        today_count  => $today_n,
        overdue_count=> $overdue_n,
        date         => $date,
        sites        => $sites,
    };
}

# ---- load + build ----

sub _col {
    my ($row, $name) = @_;
    return unless $row;
    return $row->{$name} if ref($row) eq 'HASH';
    return eval { $row->get_column($name) };
}

sub _row_to_item {
    my ($class, $row, $date) = @_;
    return $row if $row && ref($row) eq 'HASH' && exists $row->{subject};
    my $item = {
        record_id       => _col($row, 'record_id'),
        sitename        => _col($row, 'sitename'),
        subject         => _col($row, 'subject'),
        description     => _col($row, 'description'),
        status          => _col($row, 'status'),
        priority        => _col($row, 'priority'),
        start_date      => _col($row, 'start_date'),
        due_date        => _col($row, 'due_date'),
        time_of_day     => _col($row, 'time_of_day'),
        scheduled_start => _col($row, 'scheduled_start'),
        scheduled_end   => _col($row, 'scheduled_end'),
        scheduled_date  => _col($row, 'scheduled_date'),
        user_id         => _col($row, 'user_id'),
        owner           => _col($row, 'owner'),
        developer       => _col($row, 'developer'),
        username_of_poster => _col($row, 'username_of_poster'),
        is_recurring    => (eval { $row->can('is_recurring') && $row->is_recurring } ? 1 : 0)
                           || (_col($row, 'is_recurring') ? 1 : 0),
    };
    if ($item->{is_recurring} && $date) {
        my $ok = eval {
            require Comserv::Util::TodoTypes;
            Comserv::Util::TodoTypes::recurring_matches_date($row, $date);
        };
        $item->{matches_date} = $ok ? 1 : 0;
    }
    return $item;
}

# SQL window: today's scheduled items plus overdue items, before any row cap.
# Recurring rows are included so classify_item can keep the ones that match.
sub date_scope_cond {
    my ($class, $date) = @_;
    return unless $date && $date =~ /^\d{4}-\d{2}-\d{2}$/;
    my $empty_start = { -or => [
        { start_date => undef },
        { start_date => '' },
        { start_date => '0000-00-00' },
    ] };
    return {
        -or => [
            { start_date      => $date },
            { scheduled_date  => $date },
            { scheduled_start => { -like => "$date%" } },
            { is_recurring    => 1 },
            { start_date      => { '<', $date } },
            { -and => [ $empty_start, { due_date => $date } ] },
            { -and => [ $empty_start, { due_date => { '<', $date } } ] },
        ],
    };
}

# Fallback / overdue loader. Always applies own_where in the query and owns()
# on each row. If the ownership filter cannot be built, returns no rows.
sub load_items {
    my ($class, $schema, $sites, $date, $user) = @_;
    return [] unless $schema && $sites && @$sites && $date;
    my $own = $class->own_where_for($user);
    return [] unless $own;
    my $date_cond = $class->date_scope_cond($date);
    return [] unless $date_cond;
    my @done = @DONE_STATUSES;
    my @rows;
    eval {
        @rows = $schema->resultset('Todo')->search(
            {
                -and => [
                    { sitename => { -in => [ @$sites ] } },
                    { status   => { -not_in => \@done } },
                    $own,
                    $date_cond,
                ],
            },
            {
                order_by => [ 'start_date', 'time_of_day', 'priority', 'record_id' ],
                rows     => MAX_QUERY_ROWS,
            }
        )->all;
        1;
    } or return [];
    my @items;
    for my $row (@rows) {
        my $item = $class->_row_to_item($row, $date);
        next unless $class->item_is_owned($item, $user, $schema);
        push @items, $item;
    }
    return \@items;
}

# Overdue-only supplement. my_day_items lists the day's scheduled todos, not
# items whose start/due is already past. A row is kept only when owns() is
# explicitly true (fail closed).
sub load_overdue_items {
    my ($class, $schema, $sites, $date, $user) = @_;
    return [] unless $class->_access_check && $user;
    my $all = $class->load_items($schema, $sites, $date, $user);
    my @overdue;
    for my $it (@$all) {
        next unless ($class->classify_item($it, $date) // '') eq 'overdue';
        next unless $class->item_is_owned($it, $user, $schema);
        push @overdue, $it;
    }
    return \@overdue;
}

# Main entry: returns { ok, reason, context, date, sites, truncated, ... }.
# $args{todos} (client list) is deliberately ignored. Tests may pass items/sites/user.
# Every path (my_day_items, feed_sites + load_items, injected items) is
# filtered through owns() before the prompt is built.
sub build {
    my ($class, $c, %args) = @_;
    my $user = $args{user} || $class->user_from_c($c);
    if ($class->is_guest($user)) {
        return { ok => 0, reason => 'guest', context => '', date => '', sites => [] };
    }
    my $date = $class->parse_date($args{date}, $args{today});
    my $schema = $args{schema};
    $schema ||= eval { $c->model('DBEncy') } if $c;
    my $sites = $args{sites};
    $sites = $class->sites_for_user($schema, $user, force_fallback => $args{force_fallback} ? 1 : 0)
        unless $sites && ref($sites) eq 'ARRAY';
    $sites = $class->dedupe_sites($sites);

    # Never use $args{todos} -- that would be a client-supplied list.
    my $items = $args{items};
    if (!$items && !$args{force_fallback} && $class->can_use_my_day_items && $schema) {
        my $out = eval {
            require Comserv::Util::CalendarFeed;
            Comserv::Util::CalendarFeed->my_day_items(
                $schema,
                user    => $user,
                date    => $date,
                scope   => $args{token},
                visible => $args{visible},
            );
        };
        $out = undef if $@;
        if ($out && ref($out) eq 'HASH') {
            $sites = $class->dedupe_sites($out->{sites} || $sites);
            my @today_items = map {
                my $h = { %$_ };
                $h->{matches_date} = 1;
                $h;
            } @{ $out->{items} || [] };
            @today_items = @{ $class->owned_items(\@today_items, $user, $schema) };
            my $overdue = $class->load_overdue_items($schema, $sites, $date, $user);
            $items = [ @today_items, @$overdue ];
        }
    }
    if (!$items) {
        $items = $class->load_items($schema, $sites, $date, $user);
    }
    else {
        $items = $class->owned_items($items, $user, $schema);
    }

    my $fmt = $class->format_context(
        date      => $date,
        sites     => $sites,
        items     => $items,
        max_todos => $args{max_todos},
        max_chars => $args{max_chars},
    );
    return {
        ok            => 1,
        reason        => '',
        context       => $fmt->{text} // '',
        date          => $date,
        sites         => $sites,
        truncated     => $fmt->{truncated} ? 1 : 0,
        today_count   => $fmt->{today_count},
        overdue_count => $fmt->{overdue_count},
    };
}

1;
