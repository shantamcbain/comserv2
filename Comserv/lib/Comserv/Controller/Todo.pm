package Comserv::Controller::Todo;
use Moose;
use namespace::autoclean;
use DateTime;
use Comserv::Util::AppTime;
use DateTime::Format::ISO8601;
use Data::Dumper;
use JSON::MaybeXS;
use Comserv::Util::Logging;
use Comserv::Util::AccessControl;
use Comserv::Util::AccessCheck;
use Comserv::Util::ApiTokenValidator;
use Comserv::Util::PointSystem;
use Comserv::Util::Priority ();
use Comserv::Util::ProjectDependencies;
use Comserv::Util::TodoLog;
use Comserv::Util::UserPreferences;
use Comserv::Util::CalendarFeed;
use Comserv::Util::TodoDescription;
use Comserv::Util::TodoRanking;
use Comserv::Util::TodoTypes qw(recurring_matches_date is_valid_todo_type);
BEGIN { extends 'Catalyst::Controller'; }

# App-relative path plus query. $c->req->path has no mount prefix.
# $c->req->uri->path_query includes the mount, and do_login then
# prefixes uri_for('/') again, so the login return would be doubled.
sub login_return_path_from {
    my ($path, $query) = @_;
    $path = '' unless defined $path;
    $path =~ s{\A/+}{};
    $path = '/' . $path;
    $query = '' unless defined $query;
    $query =~ s{\A\?}{};
    $path .= '?' . $query if $query ne '';
    return $path;
}

sub _login_return_path {
    my ($c) = @_;
    return login_return_path_from($c->req->path, $c->req->uri->query);
}

sub _send_to_login {
    my ($self, $c, $why) = @_;
    my $return_to = _login_return_path($c);
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'begin', $why);
    $c->res->redirect($c->uri_for('/user/login', { return_to => $return_to }));
    $c->detach;
}

# Helper method to get status name from code
sub get_status_name {
    my ($self, $status_code) = @_;
    my %status_map = (
        1 => 'NEW',
        2 => 'IN PROGRESS',
        3 => 'DONE'
    );
    return $status_map{$status_code} // "Unknown ($status_code)";
}

# Helper method to get priority name from code (1-10 scale)
sub priority_options {
    return Comserv::Util::Priority::priority_options();
}

sub get_priority_name {
    my ($self, $priority_code) = @_;
    my $map = $self->priority_options;
    return $map->{$priority_code} // "Priority $priority_code";
}

# Helper method to convert numeric status to string for database storage
sub convert_status_to_string {
    my ($self, $status_code) = @_;
    my %status_map = (
        1 => 'NEW',
        2 => 'IN PROGRESS', 
        3 => 'DONE'
    );
    return $status_map{$status_code} // $status_code;
}

sub normalize_status {
    my ($self, $val) = @_;
    return 1 unless defined $val;
    return $val + 0 if $val =~ /^\d+$/;
    my $lc = lc($val);
    $lc =~ s/[-_ ]+//g;
    return 1 if $lc eq 'new';
    return 2 if $lc =~ /^in?progress$|^inprog$|^inprocess$/;
    return 3 if $lc =~ /^done$|^completed$|^complete$/;
    return 4 if $lc =~ /^cancel/;
    return 1;
}

# Helper method to filter todos by date range
sub filter_todos_by_date_range {
    my ($self, $c, $todos, $start_date, $end_date, $include_overdue) = @_;
    
    $include_overdue //= 1;

    my @done_vals = (3, 4, 'DONE', 'Completed', 'completed', 'Closed', 'closed', 'Done');
    my %done_set  = map { $_ => 1 } @done_vals;

    my $today = Comserv::Util::AppTime->today_ymd_for($c);
    my @filtered_todos = grep {
        my $todo = $_;
        my $include_todo = 0;
        my $sd_raw = $todo->start_date // '';
        my $dd_raw = $todo->due_date   // '';
        $sd_raw = ref($sd_raw) ? $sd_raw->ymd : "$sd_raw";
        $dd_raw = ref($dd_raw) ? $dd_raw->ymd : "$dd_raw";
        my $sd = length($sd_raw) >= 10 ? substr($sd_raw, 0, 10) : '';
        my $dd = length($dd_raw) >= 10 ? substr($dd_raw, 0, 10) : '';
        my $is_done = exists $done_set{ $todo->status // '' };

        # Primary anchor: start_date (the scheduled date set by reschedule).
        # When start_date is set, it IS the calendar display date — ignore due_date for placement.
        if ($sd && $sd ge $start_date && $sd le $end_date) {
            $include_todo = 1;
        }

        # due_date as fallback ONLY when start_date is not set.
        # If start_date is set (todo has been scheduled), do NOT also show it on its due_date.
        if (!$sd && $dd && $dd ge $start_date && $dd le $end_date) {
            $include_todo = 1;
        }

        # Overdue: show in current range only when start_date is before range start.
        # If start_date is set and is in the future, it is NOT overdue — it is just upcoming.
        if ($include_overdue && !$is_done) {
            if ($sd && $sd lt $start_date) {
                # Has a scheduled date in the past — genuinely overdue
                $include_todo = 1;
            } elsif (!$sd && $dd && $dd lt $start_date) {
                # No schedule date but due date is past — overdue by deadline
                $include_todo = 1;
            }
        }

        # Undated open todos — show only in today's single-day view
        if (!$sd && !$dd && !$is_done && $start_date eq $end_date && $start_date eq $today) {
            $include_todo = 1;
        }

        # Recurring events: inject into any single-day view where recurrence rule matches.
        # DB flag is authoritative; keyword is fallback for un-migrated rows.
        # Use start_date as lower bound; fall back to today so new recurring todos
        # don't appear in the past when start_date is not set.
        if (!$is_done && $start_date eq $end_date
            && ($todo->can('is_recurring') ? $todo->is_recurring : _is_recurring($todo->subject // ''))) {
            my $effective_start = $sd || $today;
            if ($effective_start le $start_date) {
                if (recurring_matches_date($todo, $start_date)) {
                    $include_todo = 1;
                }
            }
        }

        $include_todo;
    } @$todos;

    # Deduplicate recurring events by time_of_day: when multiple recurring records
    # exist for the same time slot (e.g. CSC Break + Shanta Break both at 10:00),
    # keep only the one belonging to the current user's username, or the first found.
    my $session_user = eval { $c->session->{username} } // '';
    my %seen_rec_time;
    my @deduped;
    for my $todo (@filtered_todos) {
        my $is_rec = $todo->can('is_recurring') ? $todo->is_recurring : _is_recurring($todo->subject // '');
        if ($is_rec && $start_date eq $end_date) {
            my $tod = '';
            eval { $tod = $todo->time_of_day // '' };
            $tod = ref($tod) ? sprintf('%02d:%02d', $tod->hours // 0, $tod->minutes // 0) : "$tod";
            $tod = substr($tod, 0, 5);
            my $key = lc($todo->subject // '') . '|' . $tod;
            if (!$seen_rec_time{$key}) {
                $seen_rec_time{$key} = $todo;
                push @deduped, $todo;
            } else {
                # Prefer the record owned by the current user
                my $existing_user = eval { $seen_rec_time{$key}->username_of_poster // '' } // '';
                my $this_user     = eval { $todo->username_of_poster // '' } // '';
                if ($this_user eq $session_user && $existing_user ne $session_user) {
                    # Replace with this user's version
                    @deduped = grep { $_ != $seen_rec_time{$key} } @deduped;
                    $seen_rec_time{$key} = $todo;
                    push @deduped, $todo;
                }
            }
        } else {
            push @deduped, $todo;
        }
    }

    return \@deduped;
}
has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

sub _get_user_accessible_sites {
    my ($self, $c) = @_;
    my $is_csc = (uc($c->session->{SiteName} || '') eq 'CSC') ? 1 : 0;
    my @sites;
    eval {
        if ($is_csc) {
            my $site_model = $c->model('Site');
            my $all = $site_model->get_all_sites($c) || [];
            my %seen;
            for my $s (@$all) {
                my $n = eval { $s->name } // '';
                push @sites, $n if $n && !$seen{$n}++;
            }
            my @todo_sites = $c->model('DBEncy')->resultset('Todo')->search(
                { sitename => { '!=' => undef } },
                { columns => ['sitename'], distinct => 1 }
            )->all;
            for my $r (@todo_sites) {
                my $n = eval { $r->get_column('sitename') } // '';
                push @sites, $n if $n && !$seen{$n}++;
            }
            @sites = sort @sites;
        } else {
            my $user_id = $c->session->{user_id};
            if ($user_id) {
                my @rows = $c->model('DBEncy')->resultset('UserSiteRole')->search(
                    { user_id => $user_id, site_id => { '!=' => undef }, is_active => 1 }
                )->all;
                my %seen;
                for my $r (@rows) {
                    eval {
                        my $site = $c->model('DBEncy')->resultset('Site')->find($r->site_id);
                        if ($site && $site->name && !$seen{$site->name}++) {
                            push @sites, $site->name;
                        }
                    };
                }
            }
        }
    };
    push @sites, $c->session->{SiteName} unless grep { $_ eq ($c->session->{SiteName} || '') } @sites;
    return @sites ? \@sites : [$c->session->{SiteName}];
}

# Saved subset of the user's SiteNames (pref calendar.visible_sites), limited to
# the sites the user really has ($all_sites). Empty list = no preference.
sub _calendar_visible_sites {
    my ($self, $c, $all_sites) = @_;
    my $uid = $c->session->{user_id} or return [];
    my $pref = eval { Comserv::Util::UserPreferences->new->get($c, $uid, 'calendar.visible_sites') };
    return [] unless ref $pref eq 'ARRAY' && @$pref;
    my %mine = map { $_ => 1 } @{ $all_sites || [] };
    return [ grep { $mine{$_} } @$pref ];
}

sub _get_filtered_calendar_sites {
    my ($self, $c, $all_sites) = @_;
    my $session = $c->session;
    my $saved_filter = $session->{cal_filter_site} // '';
    # One todo, many sites (Nov 2026): with no single-site filter picked, show the
    # subset of the user's own SiteNames saved in user prefs (calendar.visible_sites),
    # so a todo is filed once and shows on every site the user follows.
    unless ($saved_filter) {
        my $vis = $self->_calendar_visible_sites($c, $all_sites);
        return $vis if @$vis;
    }
    my $filter_site = $saved_filter ? $saved_filter : ($session->{SiteName} || '');
    return $all_sites unless $filter_site && $filter_site ne '';
    return (grep { $_ eq $filter_site } @$all_sites) ? [$filter_site] : $all_sites;
}

# Web guard for JSON todo actions: loads the stored todo, runs AccessCheck for its
# site and owner. Returns 1, or sends {"ok":0,...} with 403 and returns 0.
sub _web_todo_guard {
    my ($self, $c, $record_id, $action, $legacy) = @_;
    my $todo = (defined $record_id && !ref $record_id && $record_id =~ /^\d+$/)
        ? eval { $c->model('DBEncy')->resultset('Todo')->find($record_id) } : undef;
    my $acc = Comserv::Util::AccessCheck->check_session($c, module => 'todo', action => $action,
        record => $todo, ($todo ? (sitename => ($todo->sitename // '')) : ()), legacy_roles => $legacy);
    return 1 if $acc->{ok};
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_web_todo_guard',
        "Todo $action refused ($acc->{code}) for " . ($c->session->{username} // 'Guest'));
    $c->response->status(403);
    $c->response->content_type('application/json');
    $c->response->body(JSON::MaybeXS::encode_json({ ok => 0, success => 0, error => $acc->{error} || 'Not allowed' }));
    return 0;
}

# Page version: on refusal flash the reason and redirect (detaches).
sub _web_todo_guard_page {
    my ($self, $c, $record_id, $action, $legacy, $back) = @_;
    my $todo = (defined $record_id && !ref $record_id && $record_id =~ /^\d+$/)
        ? eval { $c->model('DBEncy')->resultset('Todo')->find($record_id) } : undef;
    my $acc = Comserv::Util::AccessCheck->check_session($c, module => 'todo', action => $action,
        record => $todo, ($todo ? (sitename => ($todo->sitename // '')) : ()), legacy_roles => $legacy);
    return 1 if $acc->{ok};
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_web_todo_guard_page',
        "Todo $action refused ($acc->{code}) for " . ($c->session->{username} // 'Guest'));
    $c->flash->{error_msg} = $acc->{error} || 'You do not have permission for this todo.';
    $c->response->redirect($c->uri_for($back || '/todo'));
    $c->detach();
}

# Site-level check (no single record): create on a target site, bulk actions.
sub _web_site_guard {
    my ($self, $c, $action, $sitename, $legacy) = @_;
    return Comserv::Util::AccessCheck->check_session($c, module => 'todo', action => $action,
        (defined $sitename && $sitename ne '' ? (sitename => $sitename) : ()), legacy_roles => $legacy);
}

# own_only read (role_permissions): the caller sees only their own todos.
sub _own_only_user {
    my ($self, $c) = @_;
    my $acc = $c->stash->{todo_access} or return undef;
    return undef unless $acc->{ok} && $acc->{own_only};
    return { user_id => $c->session->{user_id}, username => $c->session->{username} };
}

sub _apply_user_filter {
    my ($self, $c, $todos) = @_;
    if (my $u = $self->_own_only_user($c)) {
        $todos = [ grep { Comserv::Util::AccessCheck->owns('todo', $_, $u) } @$todos ];
    }
    my $filter_user = $c->session->{cal_filter_user} // '';
    return $todos unless $filter_user && $filter_user ne '';
    my @filtered = grep {
        my $dev = eval { $_->developer }          // '';
        my $uop = eval { $_->username_of_poster } // '';
        $dev eq $filter_user || $uop eq $filter_user;
    } @$todos;
    return \@filtered;
}

# Apply restrictions to the entire controller
sub begin :Private {
    my ($self, $c) = @_;

    # Log the path the user is accessing
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'begin', "User accessing path: " . $c->req->uri);

    # API paths handle their own auth — skip session-based checks
    return 1 if $c->req->path =~ m{^api/};

    # AJAX update endpoints require only a valid session, not admin/developer
    if ($c->req->path =~ m{^todo/(?:update_time|update_time_and_date|update_priority|update_status|update_display_date|mark_done|reschedule_single|quick_close|quick_priority|reschedule|day_drop|update_recurring_time|open_log|close_log)\b}) {
        unless ($c->session->{user_id}) {
            $c->stash(json => { success => 0, error => 'Not authenticated' });
            $c->forward('View::JSON');
            $c->detach;
        }
        return 1;
    }

    # Fetch the user's roles from the session
    my $roles = $c->session->{roles} || [];

    # Ensure roles are an array reference
    if (ref $roles ne 'ARRAY') {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'begin', "Invalid or undefined roles in session for user: " . ($c->session->{username} || 'Guest'));

        # Stash the current path so it can be used for redirection after login
        $c->stash->{template} = $c->req->uri;

        # Set error message for session problems
        $c->stash->{error_msg} = "Session expired or invalid. Please log in again.";

        # Redirect to login
        # Keep the requested todo path + query so login returns the user to it.
        $self->_send_to_login($c, 'Redirecting to login page due to missing or invalid roles.');
    }

    # Shared data-driven check (Comserv::Util::AccessCheck): admin/developer pass;
    # while role_permissions is empty only admin/developer pass (old behaviour);
    # once it has rows, a user_site_roles role with a todo/read row passes too.
    my $acc = Comserv::Util::AccessCheck->check_session($c, module => 'todo', action => 'read',
        legacy_roles => [qw(admin developer)]);
    $c->stash(todo_access => $acc);
    unless ($acc->{ok}) {
        # Not logged in: send to login and remember the todo link (path + query,
        # e.g. /todo/details?record_id=N) so login returns the user to it, the
        # same way /planning/my_day does. User.pm sanitises return_to.
        my $todo_user = $c->session->{username} // '';
        unless ($c->session->{user_id} || ($todo_user ne '' && $todo_user ne 'anonymous' && $todo_user ne 'Guest')) {
            $self->_send_to_login($c, 'Redirecting logged-out visitor to the login page.');
        }

        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'begin', "Unauthorized access attempt by user: " . ($c->session->{username} || 'Guest'));

        # Stash the current path for potential use
        $c->stash->{redirect_to} = $c->req->uri;

        # Redirect unauthorized users to the home page with an error message
        $c->stash->{error_msg} = "Unauthorized access. You do not have permission to view this page.";
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'begin', "Redirecting unauthorized user to the home page.");
        $c->res->redirect($c->uri_for('/'));
        $c->detach;
    }

    # If we get here, the user is authorized
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'begin', "User authorized to access Todo: " . ($c->session->{username} || 'Guest'));

    # Flag pages that render todo_card.tt so js_load.tt loads the shared
    # Start/Done delegated handler (daily-plan-utils.js) exactly once, instead
    # of relying on a brittle per-URL match list. Any Todo route that renders a
    # todo card sets this; the main /todo list + day/week/month were previously
    # missing from js_load.tt and had dead Start/Done buttons.
    if ($c->req->path =~ m{^todo(?:/$|/details|/day|/week|/month|/edit|/delete)}) {
        $c->stash(needs_todo_card_js => 1);
    }
}

# Main todo action with filtering capabilities
sub todo :Path('/todo') :Args(0) {
    my ( $self, $c ) = @_;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'todo', 'Fetching todos for the todo page');

    # Get filter parameters from query string
    my $filter_type = $c->request->query_parameters->{filter} || 'all';
    my $search_term = $c->request->query_parameters->{search} || '';
    my $project_id = $c->request->query_parameters->{project_id} || '';
    my $status_filter = $c->request->query_parameters->{status} || '';
    my $sitename_filter = $c->request->query_parameters->{sitename} || '';

    # Get a DBIx::Class::Schema object
    my $schema = $c->model('DBEncy');

    # Jump-by-number: "2447" / "#2447" opens that todo; a HelpDesk ticket
    # number like CSC-20260928-9565 opens that ticket. Lookups use DBIC
    # (placeholder-bound); nothing from the search box is interpolated into SQL.
    (my $jump = $search_term) =~ s/^\s+|\s+$//g;
    if ($jump =~ /^#?(\d{1,10})$/) {
        my $rid = $1;
        my $hit = eval { $schema->resultset('Todo')->find($rid) };
        if ($hit) {
            $c->res->redirect($c->uri_for('/todo/details', { record_id => $hit->record_id }));
            $c->detach;
        }
        $c->stash(error_msg => "No todo #$rid found; searching text instead.");
    } elsif ($jump =~ /^([A-Za-z0-9]{1,20}-\d{8}-\d{4})$/) {
        my $tn = uc $1;
        my $tk = eval { $schema->resultset('SupportTicket')->search({ ticket_number => $tn }, { rows => 1 })->single };
        if ($tk) {
            $c->res->redirect($c->uri_for('/HelpDesk/ticket/view/' . $tk->ticket_number));
            $c->detach;
        }
        $c->stash(error_msg => "No HelpDesk ticket $tn found; searching todo text instead.");
    }

    # Get a DBIx::Class::ResultSet object
    my $rs = $schema->resultset('Todo');

    # Build the search conditions
    my $search_conditions = {};
    
    # Handle sitename filtering
    if ($sitename_filter && $sitename_filter ne 'all') {
        $search_conditions->{sitename} = $sitename_filter;
    } else {
        # Default to user's current site if no specific site filter is applied
        $search_conditions->{sitename} = $c->session->{SiteName};
    }

    # Only show non-completed todos by default (unless explicitly filtering for completed)
    if ($status_filter eq 'completed') {
        $search_conditions->{status} = 3;  # completed status (numeric)
    } elsif ($status_filter eq 'in_progress') {
        $search_conditions->{status} = 2;  # in progress status (numeric)
    } elsif ($status_filter eq 'new') {
        $search_conditions->{status} = 1;  # new status (numeric)
    } elsif ($status_filter ne 'all') {
        $search_conditions->{status} = { '!=' => 3 };  # exclude completed todos (numeric)
    }

    # Add project filter if specified
    if ($project_id) {
        $search_conditions->{project_id} = $project_id;
    }

    # Apply date filters first
    my $now = Comserv::Util::AppTime->now_user_dt($c);
    my $today = $now->ymd;
    my $date_conditions = [];

    if ($filter_type eq 'day' || $filter_type eq 'today') {
        # Today's todos: show todos that are due today, start today, or are active and overdue
        $date_conditions = [
            { due_date => $today },                    # Due today
            { start_date => $today },                  # Starting today
            { '-and' => [                              # Overdue but not completed
                { due_date => { '<' => $today } },
                { status => { '!=' => 3 } }
            ]}
        ];
    } elsif ($filter_type eq 'week') {
        # This week's todos
        my $start_of_week = $now->clone->subtract(days => $now->day_of_week - 1)->ymd;
        my $end_of_week = $now->clone->add(days => 7 - $now->day_of_week)->ymd;

        push @$date_conditions, {
            '-and' => [
                { start_date => { '<=' => $end_of_week } },
                { '-or' => [
                    { due_date => { '>=' => $start_of_week } },
                    { status => { '!=' => 3 } }  # Not completed
                ]}
            ]
        };
    } elsif ($filter_type eq 'month') {
        # This month's todos
        my $start_of_month = $now->clone->set_day(1)->ymd;
        my $end_of_month = $now->clone->set_day($now->month_length)->ymd;

        push @$date_conditions, {
            '-and' => [
                { start_date => { '<=' => $end_of_month } },
                { '-or' => [
                    { due_date => { '>=' => $start_of_month } },
                    { status => { '!=' => 3 } }  # Not completed
                ]}
            ]
        };
    }

    # Combine search and date conditions properly
    if ($search_term && @$date_conditions) {
        # Both search and date filters - combine with AND logic
        $search_conditions->{'-and'} = [
            { '-or' => [
                { subject => { 'like', "%$search_term%" } },
                { description => { 'like', "%$search_term%" } },
                { comments => { 'like', "%$search_term%" } }
            ]},
            { '-or' => $date_conditions }
        ];
    } elsif ($search_term) {
        # Only search term - use OR logic for search fields
        $search_conditions->{'-or'} = [
            { subject => { 'like', "%$search_term%" } },
            { description => { 'like', "%$search_term%" } },
            { comments => { 'like', "%$search_term%" } }
        ];
    } elsif (@$date_conditions) {
        # Only date filter - use OR logic for date conditions
        $search_conditions->{'-or'} = $date_conditions;
    }

    # Fetch todos with the applied filters (no DB ordering — we rank in Perl
    # via the shared TodoRanking score so the main list matches the Focus Queue).
    if (my $u = $self->_own_only_user($c)) {
        $search_conditions = { -and => [ $search_conditions, Comserv::Util::AccessCheck->own_where('todo', $u) ] };
    }
    my @todos = $rs->search(
        $search_conditions,
        { order_by => { -asc => ['record_id'] } }
    );

    # Rank every fetched row by the shared score (project 240 / TodoRanking.pm).
    # Project priority is stamped here so /todo and the Focus Queue order the
    # same way. A failed map leaves the field unset and the score uses 5.
    my %row_by_id = map { $_->record_id => { $_->get_columns } } @todos;
    my $now_epoch = time();
    my $pp_map = eval { Comserv::Util::TodoRanking::load_project_priorities($schema) };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'todo',
            "Project priority map failed, overall order uses default 5: $@");
        $pp_map = {};
    }
    $pp_map ||= {};
    for my $t (@todos) {
        my $h = $row_by_id{$t->record_id};
        $h->{project_priority} = $pp_map->{$h->{project_id}}
            if $h->{project_id} && exists $pp_map->{$h->{project_id}};
        Comserv::Util::TodoRanking::score_todo($h, {
            now_epoch => $now_epoch,
            row_by_id => \%row_by_id,
        });
    }
    @todos = sort {
        ($row_by_id{$a->record_id}{ap_score} // 0) <=> ($row_by_id{$b->record_id}{ap_score} // 0)
        || ($row_by_id{$a->record_id}{priority} // 5) <=> ($row_by_id{$b->record_id}{priority} // 5)
        || ($a->due_date // '') cmp ($b->due_date // '')
    } @todos;

    # Fetch all projects for the filter dropdown
    my $projects = [];
    eval {
        my $project_controller = $c->controller('Project');
        if ($project_controller) {
            $projects = $project_controller->fetch_projects_with_subprojects($c) || [];
        }
    };

    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'todo',
            "Error fetching projects: $@");
    }

    # Fetch all sites for the filter dropdown (only for CSC admins)
    my $sites = [];
    my $is_csc_admin = 0;
    my $roles = $c->session->{roles} || [];
    if (grep { $_ eq 'admin' } @$roles) {
        $is_csc_admin = 1;
        eval {
            my $site_model = $c->model('Site');
            if ($site_model) {
                $sites = $site_model->get_all_sites($c) || [];
            }
        };

        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'todo',
                "Error fetching sites: $@");
        }
    }

    # Process todos to add status and priority names
    my @processed_todos;
    foreach my $todo (@todos) {
        my %todo_data = $todo->get_columns;
        $todo_data{status_name} = $self->get_status_name($todo->status);
        $todo_data{priority_name} = $self->get_priority_name($todo->priority);
        push @processed_todos, \%todo_data;
    }

    # Add the todos and filter info to the stash
    $c->stash(
        todos => \@processed_todos,
        sitename => $c->session->{SiteName},
        filter_type => $filter_type,
        search_term => $search_term,
        project_id => $project_id,
        status_filter => $status_filter,
        sitename_filter => $sitename_filter,
        projects => $projects,
        sites => $sites,
        is_csc_admin => $is_csc_admin,
        template => 'todo/todo.tt',
    );

    $c->forward($c->view('TT'));
}
sub details :Path('/todo/details') :Args {
    my ( $self, $c ) = @_;

    # Get the record_id from the request parameters
    my $record_id = $c->request->parameters->{record_id};

    if ($c->req->param('delete')
        && uc($c->req->method || '') eq 'POST'
        && $c->req->param('confirm')) {
        $self->_perform_todo_delete($c, $record_id);
        return;
    }

    # Get a DBIx::Class::Schema object
    my $schema = $c->model('DBEncy');

    # Get a DBIx::Class::ResultSet object
    my $rs = $schema->resultset('Todo');

    # Fetch the todo with the given record_id
    my $todo = $rs->find($record_id);
    # The stored record's site and owner decide (not just the request site).
    $self->_web_todo_guard_page($c, $record_id, 'read', [qw(admin developer)]) if $todo;

    # Check if the todo was found
    if (defined $todo) {
        # Calculate accumulative_time using the Log model
        my $log_model = $c->model('Log');
        my $accumulative_time_in_seconds = $log_model->calculate_accumulative_time($c, $record_id);

        # Convert accumulative_time from seconds to hours and minutes
        my $hours = int($accumulative_time_in_seconds / 3600);
        my $minutes = int(($accumulative_time_in_seconds % 3600) / 60);

        # Format the total time as 'HH:MM'
        my $accumulative_time = sprintf("%02d:%02d", $hours, $minutes);

        # Fetch project data for the project dropdown
        my $project_controller = $c->controller('Project');
        my $projects = [];
        eval {
            # Ensure we fetch projects for the same site as the todo record
            my $orig_site = $c->session->{SiteName};
            if ($todo && $todo->sitename) {
                $c->session->{SiteName} = $todo->sitename;
            }
            $projects = $project_controller->fetch_projects_with_subprojects($c) || [];
            # Restore original site after fetching
            $c->session->{SiteName} = $orig_site;
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'details',
                "Error fetching projects: $@");
        }

        # Fetch rescheduling / interval history for this todo
        my @intervals;
        eval {
            @intervals = $schema->resultset('TodoInterval')->search(
                { todo_record_id => $record_id },
                { order_by => { -desc => 'record_id' } }
            )->all;
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'details',
            "Interval fetch error: $@") if $@;

        # Fetch AI conversations linked to this task
        my @ai_conversations;
        eval {
            @ai_conversations = $schema->resultset('AiConversation')->search(
                { task_id => $record_id },
                { order_by => { -desc => 'updated_at' }, rows => 10 }
            );
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'details',
            "AI conv fetch error: $@") if $@;

        my $current_status   = $self->normalize_status($todo->get_column('status'));
        my $current_priority = $todo->get_column('priority') // 5;

        my %error_source = ();
        my $subj = $todo->get_column('subject') // '';
        if ($subj =~ /^\[(Error|AUDIT)\]/i) {
            my $comments = $todo->get_column('comments') // '';
            my $desc     = $todo->get_column('description') // '';
            if ($comments =~ /^Server:/m) {
                $error_source{server}   = ($comments =~ /^Server:\s*(.+)/m)   ? $1 : '';
                $error_source{branch}   = ($comments =~ /^Branch:\s*(.+)/m)   ? $1 : '';
                $error_source{file}     = ($comments =~ /^File:\s*(.+)/m)     ? $1 : '';
                $error_source{function} = ($comments =~ /^Function:\s*(.+)/m) ? $1 : '';
            } else {
                ($error_source{server})   = $desc =~ /\[([a-zA-Z0-9._-]+:\d+)\]/;
                ($error_source{branch})   = $desc =~ m{/worktrees/([^/]+)/};
                ($error_source{file})     = $desc =~ m{(Comserv/[^\s\]]+\.pm(?::\d+)?)};
                ($error_source{function}) = $desc =~ /\] (\S+) - /;
            }
            $_ = ($_ // '') =~ s/^\s+|\s+$//gr for values %error_source;
        }

        # Add the todo, accumulative_time, projects, and interval history to the stash
        $c->stash(
            record            => $todo,
            current_status    => $current_status,
            current_priority  => $current_priority,
            build_priority    => $self->priority_options,
            accumulative_time => $accumulative_time,
            projects          => $projects,
            todo_intervals    => \@intervals,
            ai_conversations  => \@ai_conversations,
            error_source      => \%error_source,
            reminder_offsets  => (Comserv::Util::CalendarFeed->load_reminders($c->model('DBEncy'), $todo->record_id)->{$todo->record_id} || []),
            reminder_human    => Comserv::Util::CalendarFeed->offsets_human(Comserv::Util::CalendarFeed->load_reminders($c->model('DBEncy'), $todo->record_id)->{$todo->record_id}),
            return_to         => $c->request->params->{return_to} || $c->request->headers->referer || $c->uri_for($self->action_for('todo')),
        );

        # Set the template to 'todo/details.tt'
        $c->stash(template => 'todo/details.tt');
    } else {
        # Handle the case where the todo is not found
        $c->response->body('Todo not found');
    }
}

sub add_project :Path('/todo/add_project') :Args(0) {
    my ($self, $c) = @_;
    
    # Log the action
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_project', 
        'Redirecting to add_project form from todo context');
    
    # Forward to the Project controller's add_project action
    $c->forward('/project/addproject');
}

sub addtodo :Path('/todo/addtodo') :Args(0) {
    my ($self, $c) = @_;

    # Logging the start of the addtodo method
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'addtodo', 'Initiating addtodo subroutine'
    );
    {
        my $acc = $self->_web_site_guard($c, 'create', undef, [qw(admin developer)]);
        unless ($acc->{ok}) {
            $c->flash->{error_msg} = $acc->{error} || 'You may not add todos on this site.';
            $c->response->redirect($c->uri_for('/todo'));
            $c->detach();
        }
    }

    # Fetch project data from the Project Controller
    my $project_controller = $c->controller('Project');
    my $projects = $project_controller->fetch_projects_with_subprojects($c);

    # Capture return URL from referer or parameter
    my $return_to = $c->request->params->{return_to} || $c->request->headers->referer || $c->uri_for($self->action_for('todo'));
    
    # Fetch the project_id from query parameters (if any)
    my $project_id = $c->request->query_parameters->{project_id};
    my $current_project;

    # Attempt to locate the current project based on project_id
    if ($project_id) {
        my $schema = $c->model('DBEncy');
        $current_project = $schema->resultset('Project')->find($project_id);
        if ($current_project) {
            $self->logging->log_with_details(
                $c, 'info', __FILE__, __LINE__, 'addtodo',
                "Located current project with ID: $project_id (" . $current_project->name . ")"
            );
        } else {
            $self->logging->log_with_details(
                $c, 'warn', __FILE__, __LINE__, 'addtodo',
                "Invalid project ID passed in query: $project_id"
            );
        }
    }

    # Fetch all users to populate the user drop-down
    my $schema = $c->model('DBEncy');
    my @users = $schema->resultset('User')->search({}, { order_by => 'id' });

    # Log a message confirming users were fetched
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'addtodo',
        'Fetched users to populate user_id dropdown'
    );

    my %status_options = (
        1 => 'NEW',
        2 => 'IN PROGRESS',
        3 => 'DONE'
    );

    # Add the projects, sitename, and users to the stash
    my $add_is_csc = (uc($c->session->{SiteName} || '') eq 'CSC') ? 1 : 0;
    my $add_sites  = [];
    eval {
        if ($add_is_csc) {
            my @site_rows = $c->model('DBEncy')->resultset('Site')->search(
                {}, { order_by => 'name' }
            )->all;
            $add_sites = \@site_rows;
        } else {
            my $user_id = $c->session->{user_id};
            if ($user_id) {
                my @rows = $c->model('DBEncy')->resultset('UserSiteRole')->search(
                    { user_id => $user_id, site_id => { '!=' => undef }, is_active => 1 }
                )->all;
                my %seen;
                for my $r (@rows) {
                    eval {
                        my $site = $c->model('DBEncy')->resultset('Site')->find($r->site_id);
                        if ($site && $site->name && !$seen{$site->name}++) {
                            push @$add_sites, $site;
                        }
                    };
                }
            }
            push @$add_sites, $c->model('DBEncy')->resultset('Site')->search(
                { name => $c->session->{SiteName} }
            )->first
                unless grep { $_->name eq ($c->session->{SiteName} || '') } @$add_sites;
        }
    };

    $c->stash(
        projects        => $projects,
        current_project => $current_project,
        users           => \@users,
        build_priority  => $self->priority_options,
        default_priority => Comserv::Util::Priority::default_priority(),
        build_status    => \%status_options,
        return_to       => $return_to,
        start_date      => $c->request->params->{start_date} || Comserv::Util::AppTime->today_ymd_for($c),
        time_of_day     => $c->request->params->{time_of_day},
        sites           => $add_sites,
        is_csc          => $add_is_csc,
        description_template => Comserv::Util::TodoDescription->template,
        template        => 'todo/addtodo.tt'
    );

    # Log the end of the addtodo subroutine
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'addtodo', 'Completed addtodo subroutine'
    );
}

sub debug :Local {
    my ($self, $c) = @_;

    # Dev-only diagnostic: development server (CATALYST_ENV=development) AND a
    # global admin (stored users.roles). Anything else gets a plain 404.
    unless (($ENV{CATALYST_ENV} // '') eq 'development'
            && Comserv::Util::AccessCheck->is_global_admin($c->model('DBEncy'), $c->session->{user_id})) {
        $c->response->status(404);
        $c->response->body('Not found');
        return;
    }

    # Print the @INC path
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'debug', "INC: " . join(", ", @INC));

    # Check if the DateTime plugin is installed
    my $is_installed = eval {
        require Template::Plugin::DateTime;
        1;
    };
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'debug', "DateTime plugin is " . ($is_installed ? "" : "not ") . "installed");

    $c->response->body("Debugging information has been logged");
}

sub edit :Path('/todo/edit') :Args(1) {
    my ($self, $c, $record_id) = @_;
    $self->_web_todo_guard_page($c, $record_id, 'update', [qw(admin developer)], '/todo/details?record_id=' . (($record_id // '') =~ /^(\d+)$/ ? $1 : ''));

    # Log the entry into the edit action
    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'edit',
        "Entered edit action for record_id: " . ($record_id || 'undefined')
    );

    # Error handling for record_id
    unless ($record_id) {
        $self->logging->log_with_details(
            $c, 'error', __FILE__, __LINE__, 'edit.record_id',
            'Record ID is missing in the URL.'
        );
        $c->stash(
            error_msg => 'Record ID is required but was not provided.',
            template  => 'todo/todo.tt',
        );
        return;
    }

    # Initialize the schema to fetch data
    my $schema = $c->model('DBEncy');

    # Fetch the todo item with the given record_id
    my $todo = $schema->resultset('Todo')->find($record_id);

    if (!$todo) {
        $self->logging->log_with_details(
            $c, 'error', __FILE__, __LINE__, 'edit.record_not_found',
            "Todo item not found for record ID: $record_id."
        );
        $c->stash(
            error_msg => "No todo item found for record ID: $record_id.",
            template  => 'todo/todo.tt',
        );
        return;
    }

    # Fetch project data from the Project Controller
    my $project_controller = $c->controller('Project');
    my $projects = $project_controller->fetch_projects_with_subprojects($c);

    # Capture return URL from referer or parameter
    my $return_to = $c->request->params->{return_to} || $c->request->headers->referer || $c->uri_for($self->action_for('todo'));

    # Fetch all users to populate the user drop-down
    my @users = $schema->resultset('User')->search({}, { order_by => 'id' });

    # Calculate accumulative_time using the Log model
    my $log_model = $c->model('Log');
    my $accumulative_time_in_seconds = $log_model->calculate_accumulative_time($c, $record_id);

    # Convert accumulative_time from seconds to hours and minutes
    my $hours = int($accumulative_time_in_seconds / 3600);
    my $minutes = int(($accumulative_time_in_seconds % 3600) / 60);

    # Format the total time as 'HH:MM'
    my $accumulative_time = sprintf("%02d:%02d", $hours, $minutes);

    my %status_options = (
        1 => 'NEW',
        2 => 'IN PROGRESS',
        3 => 'DONE'
    );

    # Add the todo, projects, and users to the stash
    my $current_status   = $self->normalize_status($todo->get_column('status'));
    my $current_priority = $todo->get_column('priority') // 5;

    my $edit_is_csc = (uc($c->session->{SiteName} || '') eq 'CSC') ? 1 : 0;
    my $edit_sites = [];
    eval {
        if ($edit_is_csc) {
            my @site_rows = $c->model('DBEncy')->resultset('Site')->search(
                {}, { order_by => 'name' }
            )->all;
            $edit_sites = \@site_rows;
        } else {
            my $uid = $c->session->{user_id};
            if ($uid) {
                my @rows = $c->model('DBEncy')->resultset('UserSiteRole')->search(
                    { user_id => $uid, site_id => { '!=' => undef }, is_active => 1 }
                )->all;
                my %seen;
                for my $r (@rows) {
                    eval {
                        my $site = $c->model('DBEncy')->resultset('Site')->find($r->site_id);
                        if ($site && $site->name && !$seen{$site->name}++) {
                            push @$edit_sites, $site;
                        }
                    };
                }
            }
            unless (grep { $_->name eq ($c->session->{SiteName} || '') } @$edit_sites) {
                my $cur = $c->model('DBEncy')->resultset('Site')->search(
                    { name => $c->session->{SiteName} }
                )->first;
                push @$edit_sites, $cur if $cur;
            }
        }
    };

    my $todo_sitename = eval { $todo->get_column('sitename') } // '';

    $c->stash(
        record           => $todo,
        reminder_offsets_str => join(',', @{ Comserv::Util::CalendarFeed->load_reminders($c->model('DBEncy'), $todo->record_id)->{$todo->record_id} || [] }),
        description_template => Comserv::Util::TodoDescription->template,
        current_status   => $current_status,
        current_priority => $current_priority,
        projects         => $projects,
        users            => \@users,
        accumulative_time => $accumulative_time,
        build_priority   => $self->priority_options,
        build_status     => \%status_options,
        return_to        => $return_to,
        sites            => $edit_sites,
        is_csc           => $edit_is_csc,
        todo_sitename    => $todo_sitename,
        form_data        => { sitename => $todo_sitename },
        template         => 'todo/edit.tt'
    );

    $self->logging->log_with_details(
        $c, 'info', __FILE__, __LINE__, 'edit',
        "Successfully loaded edit form for record ID: $record_id"
    );
}
sub modify :Path('/todo/modify') :Args(1) {
    my ( $self, $c, $record_id ) = @_;
    $self->_web_todo_guard_page($c, $record_id, 'update', [qw(admin developer)], '/todo/details?record_id=' . (($record_id // '') =~ /^(\d+)$/ ? $1 : ''));

    # Log the entry into the modify action
    $self->logging->log_with_details(
        $c,
        'info',
        __FILE__,
        __LINE__,
        'modify',
        "Entered modify action for record_id: " . ( $record_id || 'undefined' )
    );

    # Error handling for record_id
    unless ($record_id) {
        $self->logging->log_with_details(
            $c,
            'error',
            __FILE__,
            __LINE__,
            'modify.record_id',
            'Record ID is missing in the URL.'
        );
        $c->stash(
            error_msg => 'Record ID is required but was not provided.',
            form_data => $c->request->params, # Preserve form values
            template  => 'todo/details.tt',    # Re-render the form
        );
        return; # Return to allow the user to fix the error
    }

    # Initialize the schema to fetch data
    my $schema = $c->model('DBEncy');

    # Fetch the todo item with the given record_id
    my $todo = $schema->resultset('Todo')->find($record_id);

    if (!$todo) {
        $self->logging->log_with_details(
            $c,
            'error',
            __FILE__,
            __LINE__,
            'modify.record_not_found',
            "Todo item not found for record ID: $record_id."
        );
        $c->stash(
            error_msg => "No todo item found for record ID: $record_id.",
            form_data => $c->request->params, # Preserve form values
            template  => 'todo/details.tt',    # Re-render the form
        );
        return;
    }

    # Retrieve form data from the user's request
    my $form_data = $c->request->params;

    # Log form data for debugging
    $self->logging->log_with_details(
        $c,
        'debug',
        __FILE__,
        __LINE__,
        'modify.form_data',
        "Form data received: " . join(", ", map { "$_: $form_data->{$_}" } keys %$form_data)
    );

    # Validate mandatory fields (example: "sitename" is required)
    unless ($form_data->{sitename}) {
        $self->logging->log_with_details(
            $c,
            'warn',
            __FILE__,
            __LINE__,
            'modify.validation',
            'Sitename is required but missing in the form data.'
        );
        $c->stash(
            error_msg => 'Sitename is required. Please provide it.',
            form_data => $form_data,          # Preserve form values
            record    => $todo,              # Pass the current todo item
            template  => 'todo/details.tt',   # Re-render the form
        );
        return; # Early exit to allow the user to fix the error
    }

    # Declare and initialize variables with form data or defaults
    my $parent_todo = $form_data->{parent_todo} || $todo->parent_todo || '';
    my $accumulative_time = $form_data->{accumulative_time} || 0;

    # Log the start of the update process
    $self->logging->log_with_details(
        $c,
        'info',
        __FILE__,
        __LINE__,
        'modify.update',
        "Updating todo item with record ID: $record_id."
    );

    # Capture old values before update
    my $old_due_date   = $todo->due_date   // '';
    my $old_start_date = $todo->start_date // '';
    my $old_status     = $todo->status     // '';
    my $new_due_date   = $form_data->{due_date} || Comserv::Util::AppTime->ymd_plus_days_for($c, 7);
    my $today          = Comserv::Util::AppTime->today_ymd_for($c);
    my $current_user   = $c->session->{username} || 'system';

    my $old_type = eval { $todo->get_column('todo_type') } // 'task';
    my $new_type = $form_data->{todo_type};
    if (defined $new_type && $new_type ne '') {
        $new_type = lc $new_type;
        unless (is_valid_todo_type($new_type)) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'modify.todo_type',
                "Rejected invalid todo_type '$new_type' for record $record_id; keeping '$old_type'");
            $new_type = $old_type || 'task';
        }
    } else {
        $new_type = $old_type || 'task';
    }

    # Attempt to update the todo record
    eval {
        $todo->update({
            sitename             => $form_data->{sitename},
            start_date           => $form_data->{start_date}      || $todo->get_column('start_date'),
            parent_todo          => $parent_todo,
            due_date             => $new_due_date,
            subject              => $form_data->{subject},
            description          => $form_data->{description},
            estimated_man_hours  => $form_data->{estimated_man_hours} // $todo->get_column('estimated_man_hours'),
            comments             => defined($form_data->{comments}) ? $form_data->{comments} : $todo->get_column('comments'),
            accumulative_time    => $accumulative_time || $todo->get_column('accumulative_time'),
            reporter             => defined($form_data->{reporter}) && $form_data->{reporter} ne '' ? $form_data->{reporter} : $todo->get_column('reporter'),
            company_code         => defined($form_data->{company_code}) && $form_data->{company_code} ne '' ? $form_data->{company_code} : $todo->get_column('company_code'),
            owner                => defined($form_data->{owner}) && $form_data->{owner} ne '' ? $form_data->{owner} : $todo->get_column('owner'),
            developer            => defined($form_data->{developer}) && $form_data->{developer} ne '' ? $form_data->{developer} : $todo->get_column('developer'),
            username_of_poster   => $c->session->{username},
            status               => $self->normalize_status($form_data->{status}),
            priority             => ($form_data->{priority} && $form_data->{priority} =~ /^\d+$/) ? $form_data->{priority} : $todo->get_column('priority'),
            time_of_day          => ($form_data->{time_of_day} && $form_data->{time_of_day} ne '') ? $form_data->{time_of_day} : $todo->get_column('time_of_day'),
            share                => $form_data->{share} // $todo->get_column('share') // 0,
            last_mod_by          => $current_user,
            last_mod_date        => $today,
            user_id              => $todo->get_column('user_id'),
            project_id           => ($form_data->{project_id} && $form_data->{project_id} ne '') ? $form_data->{project_id} : $todo->get_column('project_id'),
            date_time_posted     => $form_data->{date_time_posted} || $todo->get_column('date_time_posted') || $today . ' 00:00:00',
            todo_type        => $new_type,
            is_recurring     => defined($form_data->{is_recurring}) ? ($form_data->{is_recurring} ? 1 : 0) : $todo->get_column('is_recurring'),
            recurrence_rule  => $form_data->{recurrence_rule}  || $todo->get_column('recurrence_rule')  || undef,
            creator_timezone => $form_data->{creator_timezone} || $todo->get_column('creator_timezone') || undef,
            is_fixed         => defined($form_data->{is_fixed})
                ? ($form_data->{is_fixed} ? 1 : 0)
                : ($todo->get_column('is_fixed') // (($form_data->{todo_type} // $todo->get_column('todo_type') // 'task') =~ /^(appointment|meeting)$/ ? 1 : 0)),
        });
        $self->_save_reminders_from_form($c, $todo->record_id, $form_data->{reminder_offsets});
    };
    if ($@) {
        $self->logging->log_with_details(
            $c,
            'error',
            __FILE__,
            __LINE__,
            'modify.update_failure',
            "Failed to update todo item for record ID: $record_id. Error: $@"
        );
        $c->stash(
            error_msg => "An error occurred while updating the record: $@",
            form_data => $form_data,          # Preserve form values
            record    => $todo,              # Pass the current todo item
            template  => 'todo/details.tt',   # Re-render the form
        );
        return; # Early exit on database error
    }

    # Log the successful update
    $self->logging->log_with_details(
        $c,
        'info',
        __FILE__,
        __LINE__,
        'modify.success',
        "Todo item successfully updated for record ID: $record_id."
    );

    # --- Rescheduling interval log ---
    # If the due_date changed, create a TodoInterval record to track the move.
    # This builds an audit trail showing how many times and how far a task was deferred.
    if ($old_due_date && $new_due_date && $old_due_date ne $new_due_date) {
        eval {
            $schema->resultset('TodoInterval')->create({
                todo_record_id => $record_id,
                start_date     => $old_start_date || $today,
                end_date       => $today,
                interval_type  => 'rescheduled',
                status         => "from:$old_due_date to:$new_due_date",
                last_mod_by    => $current_user,
                last_mod_date  => $today,
            });
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'modify.reschedule',
                "Logged reschedule for todo $record_id: $old_due_date -> $new_due_date by $current_user");
        };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'modify.reschedule',
                "Could not write TodoInterval for todo $record_id: $@");
        }
    }

    # --- Award completion points ---
    my $new_status = $form_data->{status} // '';
    my $was_done   = ($old_status eq '3' || $old_status eq 'DONE');
    my $is_done    = ($new_status eq '3' || $new_status eq 'DONE');
    if ($is_done && !$was_done) {
        $todo->discard_changes;
        my $rate    = $todo->point_rate;
        my $billed  = $todo->billable // 1;
        if ($rate && $rate > 0 && $billed) {
            my $minutes = $todo->accumulative_time || ($todo->estimated_man_hours ? $todo->estimated_man_hours * 60 : 0);
            my $hours   = $minutes / 60;
            my $points  = sprintf('%.4f', $hours * $rate);
            if ($points > 0) {
                my $dev_username = $todo->developer || $current_user;
                my $dev_user = eval { $schema->resultset('User')->find({ username => $dev_username }) };
                if ($dev_user) {
                    eval {
                        my $ps = Comserv::Util::PointSystem->new(c => $c);
                        $ps->credit(
                            user_id          => $dev_user->id,
                            amount           => $points,
                            transaction_type => 'todo_completion',
                            description      => sprintf('Todo #%d completed: %s (%.2f hrs @ %.4f/hr)',
                                $record_id, ($todo->subject // ''), $hours, $rate),
                            reference_type   => 'todo',
                            reference_id     => $record_id,
                        );
                        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'modify.points',
                            "Awarded $points pts to $dev_username for todo #$record_id completion");
                    };
                    if ($@) {
                        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'modify.points',
                            "Failed to award completion points for todo $record_id: $@");
                    }
                }
            }
        }
    }

    # Trigger reschedule so edited todo is placed correctly in the sequential schedule
    eval { $self->_do_reschedule($c) };

    # Handle successful update
    $c->flash->{success_msg} = "Todo item with ID $record_id has been successfully updated.";

    if ($form_data->{return_to}) {
        $c->response->redirect($form_data->{return_to});
        $c->detach();
    }

    $c->response->redirect($c->uri_for('/todo/details', { record_id => $record_id }));
    $c->detach();
}

=head2 delete_todo

GET  /todo/delete/:id  — confirm
POST /todo/delete/:id  — delete (admin/editor)

Named delete_todo (not delete): Catalyst treats an action named C<delete>
as HTTP DELETE only, so GET /todo/delete/N 404s. Path is /todo/remove/:id
(the word "delete" in the path also 404'd). Details also accepts
?delete=1 on the existing /todo/details route.

=cut

sub delete_todo :Path('remove') :Args(1) {
    my ($self, $c, $record_id) = @_;
    if (uc($c->req->method || '') eq 'POST' && $c->req->param('confirm')) {
        $self->_perform_todo_delete($c, $record_id);
        return;
    }
    $c->response->redirect($c->uri_for('/todo/details', {
        record_id => $record_id,
        delete    => 1,
    }));
    $c->detach();
}

sub _perform_todo_delete {
    my ($self, $c, $record_id) = @_;

    my $roles = $c->stash->{user_roles} || $c->session->{roles} || [];
    $roles = [$roles] unless ref $roles eq 'ARRAY';
    my $del_todo = ($record_id && $record_id =~ /^\d+$/)
        ? eval { $c->model('DBEncy')->resultset('Todo')->find($record_id) } : undef;
    my $acc = Comserv::Util::AccessCheck->check_session($c, module => 'todo', action => 'delete',
        record => $del_todo, ($del_todo ? (sitename => ($del_todo->sitename // '')) : ()),
        legacy_roles => [qw(admin developer editor)]);
    my $can_delete = $acc->{ok};
    unless ($can_delete) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'delete',
            'Delete denied for ' . ($c->session->{username} || 'Guest'));
        $c->flash->{error_msg} = 'You do not have permission to delete todos.';
        $c->response->redirect($c->uri_for('/todo/details', { record_id => $record_id }));
        $c->detach();
    }

    unless ($record_id && $record_id =~ /^\d+$/) {
        $c->flash->{error_msg} = 'Record ID is required.';
        $c->response->redirect($c->uri_for('/todo'));
        $c->detach();
    }

    my $todo = eval { $c->model('DBEncy')->resultset('Todo')->find($record_id) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'delete',
            "Lookup failed for $record_id: $@");
    }
    unless ($todo) {
        $c->flash->{error_msg} = "Todo #$record_id not found.";
        $c->response->redirect($c->uri_for('/todo'));
        $c->detach();
    }

    my $subject = eval { $todo->subject } // '';
    eval { $todo->delete };
    if ($@) {
        my $err = "$@";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'delete',
            "Failed to delete todo #$record_id: $err");
        $c->flash->{error_msg} = "Could not delete todo #$record_id.";
        $c->response->redirect($c->uri_for('/todo/details', { record_id => $record_id }));
        $c->detach();
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'delete',
        "Deleted todo #$record_id ($subject) by " . ($c->session->{username} || 'unknown'));
    $c->flash->{success_msg} = "Deleted todo #$record_id.";
    $c->response->redirect($c->uri_for('/todo'));
    $c->detach();
}

# Reminder offsets from the add/edit form (e.g. "-PT60M,-PT15M"). Invalid entries
# are dropped and reported in the flash; the todo itself is always saved.
sub _save_reminders_from_form {
    my ($self, $c, $todo_id, $raw) = @_;
    return unless defined $raw;
    my $res = Comserv::Util::CalendarFeed->save_reminders($c->model('DBEncy'), $todo_id, $raw,
        Comserv::Util::AppTime->now_utc);
    my @notes;
    push @notes, 'Reminder value(s) not understood and skipped: ' . join(', ', @{ $res->{rejected} })
        . ' (use e.g. -PT60M, -PT15M, -P1D).' if $res->{rejected} && @{ $res->{rejected} };
    push @notes, 'Reminders were not saved: ' . $res->{error} unless $res->{ok};
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_save_reminders_from_form',
        "todo $todo_id: " . join(' ', @notes)) if @notes;
    $c->flash->{reminder_warning} = join(' ', @notes) if @notes;
    return $res;
}

sub create :Local {
    my ( $self, $c ) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create', 'Creating new todo item');

    # Retrieve and validate required fields
    my @required_fields = ('subject', 'start_date', 'due_date', 'priority', 'status');
    my $params = $c->request->params;

    # Create needs the create permission on the TARGET site.
    {
        my $target = $params->{sitename} || $c->session->{SiteName} || 'default_site';
        my $acc = $self->_web_site_guard($c, 'create', $target, [qw(admin developer)]);
        unless ($acc->{ok}) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create', "Todo create refused ($acc->{code}) on $target");
            $c->flash->{error_msg} = $acc->{error} || 'You may not add todos on that site.';
            $c->response->redirect($c->uri_for('/todo'));
            $c->detach();
        }
    }
    
    # Log all received parameters for debugging
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'create', 
        "Received parameters: " . join(', ', map { "$_=" . ($params->{$_} // 'undef') } keys %$params));
    
    # Validate required fields
    my @missing_fields = grep { !defined $params->{$_} || $params->{$_} eq '' } @required_fields;
    if (@missing_fields) {
        $self->logging->log_with_details($c,  'warn', __FILE__, __LINE__, 'create', 
            "Missing required fields: " . join(', ', @missing_fields));
        $c->stash->{error_msg} = "Missing required fields: " . join(', ', @missing_fields);
        $c->stash->{template} = 'todo/addtodo.tt';
        $c->detach();
    }

    # Set default values
    my $schema = $c->model('DBEncy');
    my $current_user = $c->session->{username} || 'system';
    my $current_date = Comserv::Util::AppTime->today_ymd_for($c);
    
    # Process project information
    my $selected_project_id = $params->{manual_project_id} || $params->{project_id};
    my $project_code = 'default_code';
    
    # If no project ID provided, get a default project or create one
    if (!$selected_project_id || $selected_project_id eq '') {
        eval {
            # Try to find a default project
            my $default_project = $schema->resultset('Project')->search({
                -or => [
                    { name => 'Default' },
                    { project_code => 'default_code' }
                ]
            })->first;
            
            if ($default_project) {
                $selected_project_id = $default_project->id;
                $project_code = $default_project->project_code;
                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'create', 
                    "Using default project ID: $selected_project_id, code: $project_code");
            } else {
                # Set to 1 as fallback (assume project ID 1 exists)
                $selected_project_id = 1;
                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'create', 
                    "No project specified, using fallback project ID: $selected_project_id");
            }
        };
        if ($@) {
            $selected_project_id = 1; # Final fallback
            $self->logging->log_with_details($c,  'warn', __FILE__, __LINE__, 'create', 
                "Error finding default project, using fallback: $@");
        }
    } else {
        eval {
            my $project = $schema->resultset('Project')->find($selected_project_id);
            $project_code = $project->project_code if $project;
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'create', 
                "Using project ID: $selected_project_id, code: $project_code");
        };
        if ($@) {
            $self->logging->log_with_details($c,  'warn', __FILE__, __LINE__, 'create', 
                "Error fetching project: $@");
        }
    }

    # Validate and format dates
    my ($start_date, $due_date);
    eval {
        # HTML date inputs come in YYYY-MM-DD format, no need to parse as ISO8601
        if ($params->{start_date} && $params->{start_date} =~ /^\d{4}-\d{2}-\d{2}$/) {
            $start_date = $params->{start_date};
        }
        if ($params->{due_date} && $params->{due_date} =~ /^\d{4}-\d{2}-\d{2}$/) {
            $due_date = $params->{due_date};
        }
        
        if ($start_date && $due_date && $start_date gt $due_date) {
            die "Start date cannot be after due date";
        }
    };
    if ($@) {
        $self->logging->log_with_details($c,  'warn', __FILE__, __LINE__, 'create', 
            "Date validation failed: $@");
        $c->stash->{error_msg} = "Invalid date: $@";
        $c->stash->{template} = 'todo/addtodo.tt';
        $c->detach();
    }

    # Process accumulative time
    my $accumulative_time = 0;
    if (defined $params->{accumulative_time} && $params->{accumulative_time} =~ /^\d+$/) {
        $accumulative_time = $params->{accumulative_time};
    }

    # Get user info
    my $user_id = $c->session->{user_id};
    unless ($user_id) {
        $self->logging->log_with_details($c,  'warn', __FILE__, __LINE__, 'create', 
            'User ID not found in session');
        $c->stash->{error_msg} = 'User not authenticated';
        $c->stash->{template} = 'user/login.tt';
        $c->detach();
    }

    # Create a new todo record with error handling
    my $todo;
    
    # Log the data being inserted for debugging
    my $insert_data = {
        sitename => $params->{sitename} || $c->session->{SiteName} || 'default_site',
        start_date => $start_date,
        parent_todo => $params->{parent_todo} || '',
        due_date => $due_date,
        subject => $params->{subject},
        description => $params->{description} || '',
        estimated_man_hours => $params->{estimated_man_hours} || 0,
        comments => $params->{comments} || '',
        accumulative_time => $accumulative_time,
        reporter => $params->{reporter} || $current_user,
        company_code => $params->{company_code} || 'default',
        owner => $params->{owner} || $current_user,
        project_code => $project_code,
        developer => $params->{developer} || $current_user,
        username_of_poster => $current_user,
        status => $self->convert_status_to_string($params->{status}) || 'NEW',
        priority => $params->{priority} || Comserv::Util::Priority::default_priority(),
        time_of_day => ($params->{time_of_day} && $params->{time_of_day} ne '') ? $params->{time_of_day} : undef,
        share => $params->{share} ? 1 : 0,
        last_mod_by => $current_user,
        last_mod_date => $current_date,
        user_id => $user_id,
        group_of_poster => (ref $c->session->{roles} eq 'ARRAY' && @{$c->session->{roles}}) 
                          ? $c->session->{roles}->[0] 
                          : 'user',
        project_id => $selected_project_id,
        date_time_posted => $params->{date_time_posted} || $current_date,
        billable   => defined($params->{billable})   ? ($params->{billable}   ? 1 : 0) : 1,
        point_rate => ($params->{point_rate} && $params->{point_rate} =~ /^\d+(\.\d+)?$/) ? $params->{point_rate} : undef,
        todo_type        => $params->{todo_type}        || 'task',
        is_recurring     => $params->{is_recurring}     ? 1 : 0,
        recurrence_rule  => $params->{recurrence_rule}  || undef,
        creator_timezone => $params->{creator_timezone} || undef,
        is_fixed         => defined($params->{is_fixed})
            ? ($params->{is_fixed} ? 1 : 0)
            : (($params->{todo_type} // 'task') =~ /^(appointment|meeting)$/ ? 1 : 0),
    };
    
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'create', 
        "About to create todo with data: " . Dumper($insert_data));
    
    eval {
        $todo = $schema->resultset('Todo')->create($insert_data);
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create', 
            "Successfully created todo with ID: " . $todo->id);
        $self->_save_reminders_from_form($c, $todo->id, $params->{reminder_offsets});
            
    };
    
    # Check for errors from eval
    if ($@) {
        my $error = $@;
        $self->logging->log_with_details($c,  'warn', __FILE__, __LINE__, 'create', 
            "Failed to create todo: $error");
        $c->stash->{error_msg} = "Failed to create todo: $error";
        $c->stash->{template} = 'todo/addtodo.tt';
        $c->detach();
    }

    # Trigger reschedule so new todo is placed in the sequential schedule
    eval { $self->_do_reschedule($c) };

    # Redirect to the todo list or return_to URL with success message
    $c->flash->{success_msg} = "Successfully created todo: " . $todo->subject;
    my $redirect_url = $params->{return_to} || $c->uri_for($self->action_for('todo'));
    $c->response->redirect($redirect_url);
}

=head2 update_time

POST /todo/update_time - Update the time_of_day for a todo item (AJAX endpoint for drag-and-drop)

=cut

sub update_time :Path('/todo/update_time') :Args(0) {
    my ($self, $c) = @_;
    
    # Get parameters
    my $record_id = $c->request->params->{record_id};
    # Shared check against the stored todo (site + own_only); legacy = any logged-in user, as before.
    $self->_web_todo_guard($c, $record_id, 'update', ['*']) or return;
    my $time_of_day = $c->request->params->{time_of_day};
    
    # Validate parameters
    unless ($record_id && $time_of_day) {
        $c->stash(
            json => {
                success => 0,
                error => 'Missing required parameters: record_id and time_of_day'
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Get the todo item
    my $schema = $c->model('DBEncy');
    my $todo = $schema->resultset('Todo')->find($record_id);
    
    unless ($todo) {
        $c->stash(
            json => {
                success => 0,
                error => "Todo not found: $record_id"
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Update the time_of_day
    eval {
        my $sd = $todo->start_date // '';
        $sd = ref($sd) ? $sd->ymd : "$sd";
        $sd = substr($sd, 0, 10) if length($sd) >= 10;
        $sd ||= Comserv::Util::AppTime->today_ymd_for($c);
        my $time_hhmm = $time_of_day;
        $time_hhmm =~ s/:00$//;
        my $est = $todo->estimated_man_hours // 30;
        $est ||= 30;
        my ($th, $tm) = $time_of_day =~ /^(\d{1,2}):(\d{2})/;
        $th //= 9; $tm //= 0;
        my $end_min = $th * 60 + $tm + $est;
        my $eh = int($end_min / 60) % 24;
        my $em = $end_min % 60;
        my $end_time = sprintf('%02d:%02d:00', $eh, $em);
        $c->model('DBEncy')->storage->dbh->do(
            'UPDATE todo SET time_of_day=?, scheduled_start=?, scheduled_end=? WHERE record_id=?',
            undef, $time_of_day, "$sd $time_of_day", "$sd $end_time", $record_id
        );
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_time',
            "Updated time_of_day for todo $record_id to $time_of_day");
    };
    
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_time',
            "Failed to update time_of_day for todo $record_id: $@");
        $c->stash(
            json => {
                success => 0,
                error => "Failed to update todo: $@"
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Return success
    $c->stash(
        json => {
            success => 1,
            message => 'Todo time updated successfully',
            todo_id => $record_id,
            new_time => $time_of_day
        }
    );
    $c->forward('View::JSON');
}

=head2 update_recurring_time

POST /todo/update_recurring_time - Move a recurring event to a new time slot.
mode=today  : Creates a non-recurring exception clone for exception_date/time_of_day;
              shifts original's start_date to the day after exception_date so the
              original no longer appears on that date.
mode=all    : Updates time_of_day (and optionally start_date) on the original record.

=cut

sub update_recurring_time :Path('/todo/update_recurring_time') :Args(0) {
    my ($self, $c) = @_;

    my $record_id      = $c->request->params->{record_id};
    # Shared check against the stored todo (site + own_only); legacy = any logged-in user, as before.
    $self->_web_todo_guard($c, $record_id, 'update', ['*']) or return;
    my $time_of_day    = $c->request->params->{time_of_day};
    my $mode           = $c->request->params->{mode} // 'all';
    my $exception_date = $c->request->params->{exception_date};

    unless ($record_id && $time_of_day) {
        $c->stash(json => { success => 0, error => 'Missing record_id or time_of_day' });
        $c->forward('View::JSON');
        return;
    }

    my $schema = $c->model('DBEncy');
    my $todo = $schema->resultset('Todo')->find($record_id);
    unless ($todo) {
        $c->stash(json => { success => 0, error => "Todo not found: $record_id" });
        $c->forward('View::JSON');
        return;
    }

    my $today = Comserv::Util::AppTime->today_ymd_for($c);
    my $target_date = $exception_date || $today;

    if ($mode eq 'today') {
        eval {
            $schema->txn_do(sub {
                my $next_day_dt = DateTime->new(
                    year  => substr($target_date, 0, 4),
                    month => substr($target_date, 5, 2),
                    day   => substr($target_date, 8, 2),
                )->add(days => 1);
                my $next_day = $next_day_dt->ymd;

                $schema->resultset('Todo')->create({
                    sitename            => $todo->sitename,
                    subject             => $todo->subject,
                    description         => $todo->description // '',
                    status              => $todo->status,
                    priority            => $todo->priority // 5,
                    start_date          => $target_date,
                    time_of_day         => $time_of_day,
                    due_date            => $todo->due_date,
                    estimated_man_hours => $todo->estimated_man_hours // 0,
                    project_id          => $todo->project_id,
                    project_code        => $todo->project_code // '',
                    developer           => $todo->developer // '',
                    owner               => $todo->owner // '',
                    reporter            => $todo->reporter // '',
                    username_of_poster  => $todo->username_of_poster // '',
                    user_id             => $todo->user_id,
                    group_of_poster     => $todo->group_of_poster // 'user',
                    accumulative_time   => 0,
                    billable            => $todo->billable // 1,
                    is_blocking         => 0,
                    todo_type           => $todo->todo_type // 'appointment',
                    is_recurring        => 0,
                    recurrence_rule     => undef,
                    creator_timezone    => $todo->creator_timezone,
                    last_mod_by         => 'recurring_exception',
                    last_mod_date       => $today,
                    date_time_posted    => $today,
                    company_code        => $todo->company_code // 'default',
                    share               => $todo->share // 0,
                    parent_todo         => $todo->record_id,
                    comments            => 'Exception from recurring event ' . $record_id,
                });

                $todo->update({ start_date => $next_day, last_mod_date => $today });
            });
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'update_recurring_time', "today-mode error: $@");
            $c->stash(json => { success => 0, error => "$@" });
            $c->forward('View::JSON');
            return;
        }
    } else {
        my %upd = (time_of_day => $time_of_day, last_mod_date => $today);
        $upd{start_date} = $target_date if $exception_date;
        eval { $todo->update(\%upd) };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
                'update_recurring_time', "all-mode error: $@");
            $c->stash(json => { success => 0, error => "$@" });
            $c->forward('View::JSON');
            return;
        }
    }

    $c->stash(json => { success => 1, mode => $mode, todo_id => $record_id });
    $c->forward('View::JSON');
}

=head2 update_priority

POST /todo/update_priority - Update priority for a todo item (AJAX endpoint for inline priority select)

=cut

sub update_status :Path('/todo/update_status') :Args(0) {
    my ($self, $c) = @_;

    my $record_id = $c->request->params->{record_id};
    # Shared check against the stored todo (site + own_only); legacy = any logged-in user, as before.
    $self->_web_todo_guard($c, $record_id, 'update', ['*']) or return;
    my $status    = $c->request->params->{status};

    unless ($record_id && defined $status) {
        $c->stash(json => { success => 0, error => 'Missing record_id or status' });
        $c->forward('View::JSON');
        return;
    }

    my $todo = $c->model('DBEncy')->resultset('Todo')->find($record_id);
    unless ($todo) {
        $c->stash(json => { success => 0, error => "Todo not found: $record_id" });
        $c->forward('View::JSON');
        return;
    }

    # last_mod_date = viewer calendar day; log end_time = UTC HMS (matches TodoLog).
    my $today   = Comserv::Util::AppTime->today_ymd_for($c);
    my $now_hms = Comserv::Util::AppTime->now_hms_utc;

    eval { $todo->update({ status => $status, last_mod_date => $today }) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_status',
            "Failed to update status for todo $record_id: $@");
        $c->stash(json => { success => 0, error => "Failed to update: $@" });
        $c->forward('View::JSON');
        return;
    }

    my $log_id;
    if ($status == 3 || $status eq 'DONE' || $status eq 'Done' || $status eq 'done') {
        eval {
            my $username  = $c->session->{username}  || 'system';
            my $sitename  = $c->session->{SiteName}  || eval { $todo->sitename } || 'CSC';
            my $group     = $c->session->{group}     || (ref($c->session->{roles}) eq 'ARRAY' ? $c->session->{roles}[0] : '') || 'user';

            my $start_date = $today;
            if (eval { $todo->start_date }) {
                my $sd = ref($todo->start_date) ? $todo->start_date->ymd : "${\$todo->start_date}";
                $start_date = substr($sd, 0, 10) if length($sd) >= 10;
            }

            my $dbh = $c->model('DBEncy')->storage->dbh;

            # 1. Find an open log (end_time = sentinel 00:00:00, status != 3) using raw SQL
            #    to bypass DBIx::Class TIME column inflator which corrupts time comparisons.
            my $open_row = $dbh->selectrow_hashref(
                "SELECT record_id, start_time FROM log WHERE todo_record_id=? AND end_time='00:00:00' AND status!=3 ORDER BY record_id DESC LIMIT 1",
                undef, $record_id
            );

            my ($start_hms, $dur_mins);

            if ($open_row) {
                my $raw_start = $open_row->{start_time} // '09:00:00';
                $raw_start = "$raw_start";
                $start_hms = ($raw_start =~ /^\d{1,2}:\d{2}/) ? $raw_start : '09:00:00';
                $start_hms = substr($start_hms, 0, 8);

                my ($sh, $sm) = ($start_hms =~ /^(\d+):(\d+)/);
                my ($eh, $em) = ($now_hms   =~ /^(\d{2}):(\d{2})/);
                $dur_mins = ($eh * 60 + $em) - ($sh * 60 + $sm);
                $dur_mins = 1 if $dur_mins <= 0;
                my $dur_hms = sprintf('%02d:%02d:00', int($dur_mins / 60), $dur_mins % 60);

                $dbh->do(
                    'UPDATE log SET end_time=?, time=?, status=3, last_mod_by=?, last_mod_date=?, details=? WHERE record_id=?',
                    undef, $now_hms, $dur_hms, $username, $today,
                    'Auto-closed when todo marked done', $open_row->{record_id}
                );
                $log_id = $open_row->{record_id};

                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_status',
                    "Closed open log $log_id for todo $record_id: $dur_mins min (raw SQL)");
            } else {
                # No open log — estimate duration intelligently via raw SQL to avoid inflator
                $dur_mins = undef;

                # 2a. Average duration from past closed logs for this exact todo
                my $rows_a = $dbh->selectall_arrayref(
                    "SELECT TIME_TO_SEC(time) AS secs FROM log WHERE todo_record_id=? AND status=3 AND time!='00:00:00'",
                    { Slice => {} }, $record_id
                );
                if ($rows_a && @$rows_a) {
                    my ($total, $count) = (0, 0);
                    for my $r (@$rows_a) {
                        my $s = $r->{secs} // 0;
                        $total += $s; $count++;
                    }
                    $dur_mins = int($total / $count / 60) if $count > 0;
                }

                # 2b. Average from logs with similar abstract
                if (!$dur_mins && eval { $todo->subject }) {
                    my $kw = substr($todo->subject, 0, 40);
                    $kw =~ s/[%_\\]//g;
                    my $rows_b = $dbh->selectall_arrayref(
                        "SELECT TIME_TO_SEC(time) AS secs FROM log WHERE abstract LIKE ? AND status=3 AND time!='00:00:00' LIMIT 50",
                        { Slice => {} }, "%$kw%"
                    );
                    if ($rows_b && @$rows_b) {
                        my ($total, $count) = (0, 0);
                        for my $r (@$rows_b) {
                            my $s = $r->{secs} // 0;
                            $total += $s; $count++;
                        }
                        $dur_mins = int($total / $count / 60) if $count > 0;
                    }
                }

                # 2c. estimated_man_hours from todo record
                if (!$dur_mins) {
                    my $emh = eval { $todo->estimated_man_hours } // 0;
                    $dur_mins = $emh if $emh > 0;
                }

                # 2d. Industry-standard defaults by todo_type
                if (!$dur_mins) {
                    my $ttype = lc(eval { $todo->todo_type } // 'task');
                    my %type_defaults = (
                        task => 30, appointment => 60, meeting => 60,
                        event => 120, reminder => 5,
                    );
                    $dur_mins = $type_defaults{$ttype} // 30;
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_status',
                        "Using industry default $dur_mins min for type '$ttype' on todo $record_id");
                }

                # Derive start from scheduled time_of_day; end = now
                my $start_raw = eval { $todo->time_of_day } // '';
                $start_raw = ref($start_raw)
                    ? sprintf('%02d:%02d:00', $start_raw->hours//0, $start_raw->minutes//0)
                    : "$start_raw";
                $start_hms = ($start_raw =~ /^\d{1,2}:\d{2}/) ? substr($start_raw, 0, 8) : '09:00:00';

                my $dur_hms  = sprintf('%02d:%02d:00', int($dur_mins / 60), $dur_mins % 60);
                my $proj_code = eval {
                    my $p = $c->model('DBEncy')->resultset('Project')->find(eval { $todo->project_id } // 0);
                    $p ? ($p->project_code // '') : '';
                } // '';
                my $abstract = eval { $todo->subject } // 'Completed todo';
                my $priority = eval { $todo->priority } // 5;
                my $comments = eval { $todo->comments } // '';

                $dbh->do(
                    'INSERT INTO log (todo_record_id, username, sitename, project_code, abstract, details, start_date, due_date, start_time, end_time, time, group_of_poster, status, priority, last_mod_by, last_mod_date, comments, points_processed) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,3,?,?,?,?,0)',
                    undef,
                    $record_id, $username, $sitename, $proj_code,
                    $abstract,
                    "Auto-log: estimated $dur_mins min (no open log found)",
                    $start_date, $today,
                    $start_hms, $now_hms, $dur_hms,
                    $group,
                    $priority, $username, $today, $comments
                );
                $log_id = $dbh->last_insert_id(undef, undef, 'log', 'record_id');
            }
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_status',
            "Auto-log error for todo $record_id: $@") if $@;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_status',
        "Updated status for todo $record_id to $status");
    $c->stash(json => { success => 1, todo_id => $record_id, new_status => $status, log_id => $log_id });
    $c->forward('View::JSON');
}

sub update_priority :Path('/todo/update_priority') :Args(0) {
    my ($self, $c) = @_;

    my $record_id = $c->request->params->{record_id};
    # Shared check against the stored todo (site + own_only); legacy = any logged-in user, as before.
    $self->_web_todo_guard($c, $record_id, 'update', ['*']) or return;
    my $priority  = $c->request->params->{priority};

    unless ($record_id && defined $priority && $priority =~ /^\d+$/) {
        $c->stash(json => { success => 0, error => 'Missing or invalid record_id/priority' });
        $c->forward('View::JSON');
        return;
    }

    my $todo = $c->model('DBEncy')->resultset('Todo')->find($record_id);
    unless ($todo) {
        $c->stash(json => { success => 0, error => "Todo not found: $record_id" });
        $c->forward('View::JSON');
        return;
    }

    eval { $todo->update({ priority => $priority }) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_priority',
            "Failed to update priority for todo $record_id: $@");
        $c->stash(json => { success => 0, error => "Failed to update: $@" });
        $c->forward('View::JSON');
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_priority',
        "Updated priority for todo $record_id to $priority");
    $c->stash(json => { success => 1, todo_id => $record_id, new_priority => $priority });
    $c->forward('View::JSON');
}

=head2 update_time_and_date

POST /todo/update_time_and_date - Update both time_of_day and start_date for a todo item (AJAX endpoint for week view drag-and-drop)

=cut

sub update_time_and_date :Path('/todo/update_time_and_date') :Args(0) {
    my ($self, $c) = @_;
    
    # Get parameters
    my $record_id = $c->request->params->{record_id};
    # Shared check against the stored todo (site + own_only); legacy = any logged-in user, as before.
    $self->_web_todo_guard($c, $record_id, 'update', ['*']) or return;
    my $time_of_day = $c->request->params->{time_of_day};
    my $start_date = $c->request->params->{start_date};
    
    # Validate parameters
    unless ($record_id && $time_of_day && $start_date) {
        $c->stash(
            json => {
                success => 0,
                error => 'Missing required parameters: record_id, time_of_day, and start_date'
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Get the todo item
    my $schema = $c->model('DBEncy');
    my $todo = $schema->resultset('Todo')->find($record_id);
    
    unless ($todo) {
        $c->stash(
            json => {
                success => 0,
                error => "Todo not found: $record_id"
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Update both time_of_day and start_date
    eval {
        my $est = $todo->estimated_man_hours // 30;
        $est ||= 30;
        my ($th, $tm) = $time_of_day =~ /^(\d{1,2}):(\d{2})/;
        $th //= 9; $tm //= 0;
        my $end_min = $th * 60 + $tm + $est;
        my $eh = int($end_min / 60) % 24;
        my $em = $end_min % 60;
        my $end_time = sprintf('%02d:%02d:00', $eh, $em);
        $c->model('DBEncy')->storage->dbh->do(
            'UPDATE todo SET time_of_day=?, start_date=?, scheduled_start=?, scheduled_end=? WHERE record_id=?',
            undef, $time_of_day, $start_date, "$start_date $time_of_day", "$start_date $end_time", $record_id
        );
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_time_and_date',
            "Updated time_of_day to $time_of_day and start_date to $start_date for todo $record_id");
    };
    
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_time_and_date',
            "Failed to update todo $record_id: $@");
        $c->stash(
            json => {
                success => 0,
                error => "Failed to update todo: $@"
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Return success
    $c->stash(
        json => {
            success => 1,
            message => 'Todo time and date updated successfully',
            todo_id => $record_id,
            new_time => $time_of_day,
            new_date => $start_date
        }
    );
    $c->forward('View::JSON');
}

=head2 update_display_date

POST /todo/update_display_date - Update the display date for a todo (for month view drag-and-drop)
Month view displays by due_date if present, otherwise start_date.
This endpoint updates the appropriate field to move the todo to a new date.

=cut

sub update_display_date :Path('/todo/update_display_date') :Args(0) {
    my ($self, $c) = @_;
    
    # Get parameters
    my $record_id = $c->request->params->{record_id};
    # Shared check against the stored todo (site + own_only); legacy = any logged-in user, as before.
    $self->_web_todo_guard($c, $record_id, 'update', ['*']) or return;
    my $time_of_day = $c->request->params->{time_of_day};
    my $display_date = $c->request->params->{display_date};
    
    # Validate parameters
    unless ($record_id && $display_date) {
        $c->stash(
            json => {
                success => 0,
                error => 'Missing required parameters: record_id and display_date'
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Get the todo item
    my $schema = $c->model('DBEncy');
    my $todo = $schema->resultset('Todo')->find($record_id);
    
    unless ($todo) {
        $c->stash(
            json => {
                success => 0,
                error => "Todo not found: $record_id"
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Month view displays by due_date if present, otherwise start_date
    # Update the field that's being displayed
    my $update_fields = {};
    
    if ($todo->due_date) {
        # Todo has a due_date, so it's displayed by due_date - update due_date
        $update_fields->{due_date} = $display_date;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_display_date',
            "Updating due_date to $display_date for todo $record_id (displayed by due_date)");
    } else {
        # Todo doesn't have due_date, so it's displayed by start_date - update start_date
        $update_fields->{start_date} = $display_date;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_display_date',
            "Updating start_date to $display_date for todo $record_id (displayed by start_date)");
    }
    
    # Also update time_of_day if provided
    if ($time_of_day) {
        $update_fields->{time_of_day} = $time_of_day;
    }
    
    # Update the todo record
    eval {
        $todo->update($update_fields);
    };
    
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_display_date',
            "Failed to update todo $record_id: $@");
        $c->stash(
            json => {
                success => 0,
                error => "Failed to update todo: $@"
            }
        );
        $c->forward('View::JSON');
        return;
    }
    
    # Return success
    $c->stash(
        json => {
            success => 1,
            message => 'Todo display date updated successfully',
            todo_id => $record_id,
            display_date => $display_date,
            updated_field => $todo->due_date ? 'due_date' : 'start_date'
        }
    );
    $c->forward('View::JSON');
}

sub day :Path('/todo/day') :Args {
    my ( $self, $c, $date_arg ) = @_;

    # Validate the date_arg if it's defined — always produce a plain YYYY-MM-DD string
    my $date;
    if (defined $date_arg) {
        my $iso8601 = DateTime::Format::ISO8601->new;
        my $dt_parsed;
        eval { $dt_parsed = $iso8601->parse_datetime($date_arg) };
        $date = $dt_parsed ? $dt_parsed->ymd : Comserv::Util::AppTime->today_ymd_for($c);
    } else {
        $date = Comserv::Util::AppTime->today_ymd_for($c);
    }

    # Calculate the previous and next dates
    my $dt = DateTime::Format::ISO8601->parse_datetime($date);
    my $previous_date = $dt->clone->subtract(days => 1)->strftime('%Y-%m-%d');
    my $next_date = $dt->clone->add(days => 1)->strftime('%Y-%m-%d');

    # Get the Todo model
    my $todo_model = $c->model('Todo');

    my $calendar_sites          = $self->_get_user_accessible_sites($c);
    my $filtered_calendar_sites = $self->_get_filtered_calendar_sites($c, $calendar_sites);
    my $todos = $todo_model->get_all_todos_for_calendar($c, $filtered_calendar_sites);
    $todos = $self->_apply_user_filter($c, $todos);

    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'day',
        "Fetched " . scalar(@$todos) . " total todos for sites " . join(',', @$filtered_calendar_sites));

    # Filter todos for the given day using the shared method
    my $filtered_todos = $self->filter_todos_by_date_range($c, $todos, $date, $date, 1);
    
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'day',
        "After date filtering: " . scalar(@$filtered_todos) . " todos remain for date $date");

    # Sort todos by time_of_day (lane anchor), then by the shared ranking score
    # (ap_score) so substantive work surfaces above p1 noise. Falls back to priority
    # when ap_score is absent. (project 240 / TodoRanking.pm)
    my $now_epoch_day = time();
    my %day_score;
    my $day_pp = eval { Comserv::Util::TodoRanking::load_project_priorities($c->model('DBEncy')) };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'day',
            "Project priority map failed, day order uses default 5: $@");
        $day_pp = {};
    }
    $day_pp ||= {};
    for my $dt (@$filtered_todos) {
        my %h = $dt->get_columns;
        $h{project_priority} = $day_pp->{$h{project_id}}
            if $h{project_id} && exists $day_pp->{$h{project_id}};
        Comserv::Util::TodoRanking::score_todo(\%h, { now_epoch => $now_epoch_day });
        $day_score{$dt->record_id} = $h{ap_score};
    }
    my @sorted_todos = sort {
        ($a->time_of_day // '00:00:00') cmp ($b->time_of_day // '00:00:00') ||
        ($day_score{$a->record_id} // 99999) <=> ($day_score{$b->record_id} // 99999) ||
        ($a->priority // 10) <=> ($b->priority // 10) ||
        ($a->start_date // '') cmp ($b->start_date // '')
    } @$filtered_todos;

    # Branch awareness: on a worktree server (app_workflow != main) only keep
    # todos that belong to the current branch's project tree. This mirrors the
    # Planning.pm Focus Queue branch scope so the day view shows only what this
    # branch is actually scheduled to work on.
    my $cur_branch = $c->stash->{app_workflow} || 'main';
    my %branch_scope;
    if ($cur_branch ne 'main') {
        my $hint = '';
        my $list = eval { Comserv::Controller::Planning::_build_worktree_list($c) } || [];
        my ($wt) = grep { ($_->{name} || '') eq $cur_branch } @$list;
        $hint = $wt->{project_id} if $wt;
        my @branch_pids = eval {
            Comserv::Util::ProjectDependencies::resolve_branch_project_ids(
                $c, $cur_branch, $hint
            );
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'day',
                "Branch scope resolve failed for '$cur_branch': $@");
        }
        %branch_scope = map { $_ => 1 } @branch_pids;
    }

    # The day view shows ONLY todos actually scheduled for this date.
    # A todo is "scheduled for the day" when its start_date equals the date,
    # OR (when it has no start_date) its due_date equals the date.
    # Past-dated open todos (overdue) and undated open todos are NOT dumped
    # into the day list — they belong in the todos/backlog views, not the
    # day schedule. Recurring fixtures (breaks/appointments) still inject via
    # the shared date-range filter above.
    my @overdue_todos;
    my @today_todos;

    my %_done_set = map { $_ => 1 } (3, 4, 'DONE', 'Completed', 'completed', 'Closed', 'closed', 'Done');
    foreach my $todo (@sorted_todos) {
        my $is_done  = exists $_done_set{ $todo->status // '' };
        my $sd_raw   = $todo->start_date // '';
        my $dd_raw   = $todo->due_date   // '';
        $sd_raw = ref($sd_raw) ? $sd_raw->ymd : "$sd_raw";
        $dd_raw = ref($dd_raw) ? $dd_raw->ymd : "$dd_raw";
        my $sd = length($sd_raw) >= 10 ? substr($sd_raw, 0, 10) : '';
        my $dd = length($dd_raw) >= 10 ? substr($dd_raw, 0, 10) : '';

        # Branch gate (worktree servers only).
        if (%branch_scope) {
            my %h = $todo->get_columns;
            next unless Comserv::Util::FocusRanking::todo_matches_branch(
                \%h, $cur_branch, \%branch_scope
            );
        }

        my $is_rec = $todo->can('is_recurring') ? $todo->is_recurring : _is_recurring($todo->subject // '');
        my $scheduled =
            (!$is_done && $sd && $sd eq $date)                       # start_date == date
         || (!$is_done && !$sd && $dd && $dd eq $date)             # due date == date, no start
         || (!$is_done && $is_rec && recurring_matches_date($todo, $date)); # recurring fixture for date

        if ($scheduled) {
            push @today_todos, $todo;
        }
        # Overdue items are intentionally NOT pushed into today's day view.
    }

    # Request filter only. Does not change the session calendar filter.
    # filter=schedule is the Health Kitchen day: recurring personal blocks.
    if ( ($c->req->param('filter') // '') eq 'schedule' ) {
        @today_todos = grep {
            my $comments = eval { $_->comments } // '';
            $comments =~ /hk_day_slot:/;
        } @today_todos;
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'day',
            "filter=schedule -> " . scalar(@today_todos) . " day blocks");
    }

    # Health Kitchen day slots -> real recipes (name + ingredients on the card,
    # in-place "Mark made" after Done). Read-only on GET: derived for display,
    # nothing persisted. Owner + site scoped; only the user's own slot todos.
    my %hk_recipe_cards;
    eval {
        require Comserv::Util::HealthKitchen::SlotRecipe;
        my @hk = grep { ( eval { $_->comments } // '' ) =~ /hk_day_slot:|hk_recipe:/ } @today_todos;
        if (@hk) {
            %hk_recipe_cards = %{ Comserv::Util::HealthKitchen::SlotRecipe->cards_for_todos(
                $c->model('DBEncy'), \@hk, $date, $c->session->{user_id},
                {   username => $c->session->{username},
                    sitename => ( $c->stash->{SiteName} || $c->session->{SiteName} ) } ) };
        }
    };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'day',
        "hk slot recipe lookup failed: $@") if $@;

    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'day',
        "Branch='$cur_branch' scope=" . scalar(keys %branch_scope)
        . " -> " . scalar(@today_todos) . " scheduled todos (overdue excluded from day view)");

    my %proj_name_map;
    eval {
        my @prows = $c->model('DBEncy')->resultset('Project')->search(
            {}, { columns => [qw(id name)] }
        )->all;
        %proj_name_map = map { $_->id => $_->name } @prows;
    };

    # Fetch AI conversations active on this date (admin/developer/editor only)
    my @ai_daily_conversations;
    my $user_roles_day = $c->session->{roles} || [];
    $user_roles_day = [split(/\s*,\s*/, $user_roles_day)] if !ref($user_roles_day) && $user_roles_day;
    my $can_see_ai_day = ref($user_roles_day) eq 'ARRAY'
        ? (grep { $_ =~ /^(admin|developer|editor)$/i } @$user_roles_day) ? 1 : 0
        : 0;
    if ($can_see_ai_day) {
        eval {
            my $day_start = $date . ' 00:00:00';
            my $day_end   = $date . ' 23:59:59';
            @ai_daily_conversations = $c->model('DBEncy')->resultset('AiConversation')->search(
                { updated_at => { '>=' => $day_start, '<=' => $day_end } },
                { order_by => { -desc => 'updated_at' }, prefetch => 'project' }
            );
        };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'day',
            "AI daily conv fetch error: $@") if $@;
    }

    if ($c->req->param('embed')) {
        $c->stash(no_wrapper => 1);
    }

    my $day_is_csc = (uc($c->session->{SiteName} || '') eq 'CSC') ? 1 : 0;
    my @day_all_sitenames = sort @{ $calendar_sites };

    my @day_all_usernames;
    eval {
        my $filter_site = exists $c->session->{cal_filter_site}
            ? ($c->session->{cal_filter_site} // '') : '';
        my $site_for_users = $filter_site || ($c->session->{SiteName} // '');
        my $ac = Comserv::Util::AccessControl->new();
        @day_all_usernames = @{ $ac->active_usernames_for_site($c, $site_for_users) };
    };

    my %active_todos;
    eval {
        my $dbh = $c->model('DBEncy')->storage->dbh;
        my $rows = $dbh->selectcol_arrayref(
            "SELECT DISTINCT todo_record_id FROM log WHERE end_time='00:00:00' AND status!=3"
        );
        %active_todos = map { $_ => 1 } @$rows if $rows;
    };

    my %occurrence_locked;
    eval {
        my @ids = map { $_->record_id } @today_todos;
        %occurrence_locked = %{ Comserv::Util::TodoLog->locked_on_date($c, $date, \@ids) };
    };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'day',
        "occurrence lock lookup failed: $@") if $@;

    $c->stash(
        todos                  => \@today_todos,
        overdue_todos          => \@overdue_todos,
        sitename               => $c->session->{SiteName},
        date                   => $date,
        previous_date          => $previous_date,
        next_date              => $next_date,
        proj_name_map          => \%proj_name_map,
        ai_daily_conversations => \@ai_daily_conversations,
        is_csc                 => $day_is_csc,
        ap_all_sitenames       => \@day_all_sitenames,
        ap_all_usernames       => \@day_all_usernames,
        cal_filter_site  => do { my $sf = $c->session->{cal_filter_site} // ''; $sf ? $sf : ($c->session->{SiteName} || '') },
        cal_filter_user        => ($c->session->{cal_filter_user} // ''),
        active_todos           => \%active_todos,
        occurrence_locked      => \%occurrence_locked,
        hk_recipe_cards        => \%hk_recipe_cards,
        template               => 'todo/day.tt',
    );

    $c->forward($c->view('TT'));
}
sub week :Path('/todo/week') :Args {
    my ($self, $c, $date) = @_;

    # Get the Todo model
    my $todo_model = $c->model('Todo');

    # Always produce a plain YYYY-MM-DD string (URL may contain T00:00:00)
    {
        my $iso8601 = DateTime::Format::ISO8601->new;
        my $dt_parsed;
        eval { $dt_parsed = $iso8601->parse_datetime($date) } if defined $date;
        $date = $dt_parsed ? $dt_parsed->ymd : Comserv::Util::AppTime->today_ymd_for($c);
    }

    # Calculate the start and end of the week
    my $dt = DateTime::Format::ISO8601->parse_datetime($date);
    my $start_of_week = $dt->clone->subtract(days => $dt->day_of_week - 1)->strftime('%Y-%m-%d');
    my $end_of_week = $dt->clone->add(days => 7 - $dt->day_of_week)->strftime('%Y-%m-%d');

    # Calculate previous and next week dates
    my $prev_week_date = $dt->clone->subtract(days => 7)->strftime('%Y-%m-%d');
    my $next_week_date = $dt->clone->add(days => 7)->strftime('%Y-%m-%d');
    
    # Create the week start DateTime object adjusted to Sunday for template use
    # start_of_week is Monday-based, so we need to go back to the Sunday before
    my $start_dt = DateTime::Format::ISO8601->parse_datetime($start_of_week);
    # Go back to Sunday (day_of_week 7, but we want to go back 1 day from Monday)
    $start_dt = $start_dt->subtract(days => 1);
    
    # Generate array of dates for the week (7 days starting from Sunday)
    my @week_dates = ();
    my $today_str = Comserv::Util::AppTime->today_ymd_for($c);
    for my $day_offset (0..6) {
        my $current_date = $start_dt->clone->add(days => $day_offset);
        my $d_str = $current_date->strftime('%Y-%m-%d');
        push @week_dates, {
            date_str => $d_str,
            day_num  => $current_date->day,
            day_name => $current_date->strftime('%A'),
            is_today => ($d_str eq $today_str),
            prev_date => $current_date->clone->subtract(days => 1)->ymd,
            next_date => $current_date->clone->add(days => 1)->ymd,
        };
    }

    my $calendar_sites_w         = $self->_get_user_accessible_sites($c);
    my $filtered_calendar_sites_w = $self->_get_filtered_calendar_sites($c, $calendar_sites_w);
    my $todos = $todo_model->get_all_todos_for_calendar($c, $filtered_calendar_sites_w);
    $todos = $self->_apply_user_filter($c, $todos);

    # Filter todos for the given week using the shared method
    my $filtered_todos = $self->filter_todos_by_date_range($c, $todos, $start_of_week, $end_of_week, 1);

    # Sort todos by time_of_day, then priority, then start_date
    my @sorted_todos = sort { 
        ($a->time_of_day // '00:00:00') cmp ($b->time_of_day // '00:00:00') ||
        ($a->priority // 10) <=> ($b->priority // 10) ||
        ($a->start_date // '') cmp ($b->start_date // '')
    } @$filtered_todos;

    my %week_proj_map;
    eval {
        my @prows = $c->model('DBEncy')->resultset('Project')->search(
            {}, { columns => [qw(id name)] }
        )->all;
        %week_proj_map = map { $_->id => $_->name } @prows;
    };

    # Pre-build todos_by_date and overdue list in Perl so recurrence rules are applied correctly.
    # TT2 cannot compute day-of-week, so weekly/biweekly injection must happen here.
    my %week_todos_by_date;
    my @week_overdue_todos;
    my $first_day = $week_dates[0]{date_str};
    my @done_vals = (3, 4, 'DONE', 'Completed', 'completed', 'Closed', 'closed', 'Done');
    my %done_set  = map { $_ => 1 } @done_vals;

    for my $todo (@sorted_todos) {
        my $sd_raw = $todo->start_date // '';
        my $dd_raw = $todo->due_date   // '';
        $sd_raw = ref($sd_raw) ? $sd_raw->ymd : "$sd_raw";
        $dd_raw = ref($dd_raw) ? $dd_raw->ymd : "$dd_raw";
        my $sd = length($sd_raw) >= 10 ? substr($sd_raw, 0, 10) : '';
        my $dd = length($dd_raw) >= 10 ? substr($dd_raw, 0, 10) : '';

        my $is_done = exists $done_set{ $todo->status // '' };
        my $is_rec  = ($todo->can('is_recurring') ? $todo->is_recurring : 0)
                      || ($todo->subject // '') =~ /\b(lunch|break|standup|morning.break|afternoon.break)\b/i;

        if ($is_rec && !$is_done) {
            my $effective_start = $sd || Comserv::Util::AppTime->today_ymd_for($c);
            for my $day_info (@week_dates) {
                my $d_str = $day_info->{date_str};
                next if $effective_start gt $d_str;
                next unless recurring_matches_date($todo, $d_str);
                my $already = grep { $_->record_id == $todo->record_id }
                              @{ $week_todos_by_date{$d_str} // [] };
                push @{ $week_todos_by_date{$d_str} }, $todo unless $already;
            }
        } else {
            my $anchor = $sd || $dd;
            next unless $anchor;
            if ($anchor lt $first_day) {
                push @week_overdue_todos, $todo unless $is_done;
            } else {
                my $already = grep { $_->record_id == $todo->record_id }
                              @{ $week_todos_by_date{$anchor} // [] };
                push @{ $week_todos_by_date{$anchor} }, $todo unless $already;
            }
        }
    }

    my $week_is_csc = (uc($c->session->{SiteName} || '') eq 'CSC') ? 1 : 0;
    my @week_all_usernames;
    eval {
        my $filter_site = exists $c->session->{cal_filter_site}
            ? ($c->session->{cal_filter_site} // '') : '';
        my $site_for_users = $filter_site || ($c->session->{SiteName} // '');
        my $ac = Comserv::Util::AccessControl->new();
        @week_all_usernames = @{ $ac->active_usernames_for_site($c, $site_for_users) };
    };

    # Add the todos to the stash
    $c->stash(
        todos => \@sorted_todos,
        week_todos_by_date => \%week_todos_by_date,
        week_overdue_todos => \@week_overdue_todos,
        sitename => $c->session->{SiteName},
        start_of_week => $start_of_week,
        end_of_week => $end_of_week,
        prev_week_date => $prev_week_date,
        next_week_date => $next_week_date,
        week_dates => \@week_dates,
        proj_name_map => \%week_proj_map,
        ap_all_sitenames => $calendar_sites_w,
        ap_all_usernames => \@week_all_usernames,
        cal_filter_site  => do { my $sf = $c->session->{cal_filter_site} // ''; $sf ? $sf : ($c->session->{SiteName} || '') },
        cal_filter_user  => ($c->session->{cal_filter_user} // ''),
        is_csc           => $week_is_csc,
        template => 'todo/week.tt',
    );

    $c->forward($c->view('TT'));
}

sub month :Path('/todo/month') :Args {
    my ($self, $c, $date) = @_;

    # Get the Todo model
    my $todo_model = $c->model('Todo');

    # Always produce a plain YYYY-MM-DD string (URL may contain T00:00:00)
    {
        my $iso8601 = DateTime::Format::ISO8601->new;
        my $dt_parsed;
        eval { $dt_parsed = $iso8601->parse_datetime($date) } if defined $date;
        $date = $dt_parsed ? $dt_parsed->ymd : Comserv::Util::AppTime->today_ymd_for($c);
    }

    # Parse the date
    my $dt = DateTime::Format::ISO8601->parse_datetime($date);

    # Calculate the start and end of the month
    my $start_of_month = $dt->clone->set_day(1)->strftime('%Y-%m-%d');
    my $end_of_month = $dt->clone->set_day($dt->month_length)->strftime('%Y-%m-%d');

    # Calculate previous and next month dates
    my $prev_month_date = $dt->clone->subtract(months => 1)->set_day(1)->strftime('%Y-%m-%d');
    my $next_month_date = $dt->clone->add(months => 1)->set_day(1)->strftime('%Y-%m-%d');

    my $calendar_sites_m          = $self->_get_user_accessible_sites($c);
    my $filtered_calendar_sites_m = $self->_get_filtered_calendar_sites($c, $calendar_sites_m);
    my $todos = $todo_model->get_all_todos_for_calendar($c, $filtered_calendar_sites_m);
    $todos = $self->_apply_user_filter($c, $todos);

    # Filter todos for the given month using the shared method
    my $filtered_todos = $self->filter_todos_by_date_range($c, $todos, $start_of_month, $end_of_month, 1);

    # Sort todos by time_of_day, then priority, then start_date
    my @sorted_todos = sort { 
        ($a->time_of_day // '00:00:00') cmp ($b->time_of_day // '00:00:00') ||
        ($a->priority // 10) <=> ($b->priority // 10) ||
        ($a->start_date // '') cmp ($b->start_date // '')
    } @$filtered_todos;

    # Organize todos by day of month (use due_date if available, otherwise start_date)
    my %todos_by_day;
    foreach my $todo (@sorted_todos) {
        my $display_date = $todo->due_date || $todo->start_date;
        if ($display_date) {
            my $todo_date = DateTime::Format::ISO8601->parse_datetime($display_date);
            # Only add to calendar if the display date is within this month
            if ($todo_date->year == $dt->year && $todo_date->month == $dt->month) {
                my $day = $todo_date->day;
                push @{$todos_by_day{$day}}, $todo;
            }
        }
    }

    # Create a calendar structure
    my @calendar;
    my $first_day = DateTime->new(year => $dt->year, month => $dt->month, day => 1);
    my $day_of_week = $first_day->day_of_week % 7; # 0 for Sunday, 6 for Saturday

    # Add empty cells for days before the first day of the month
    for (my $i = 0; $i < $day_of_week; $i++) {
        push @calendar, { day => '', todos => [] };
    }

    # Add cells for each day of the month
    for (my $day = 1; $day <= $dt->month_length; $day++) {
        push @calendar, {
            day => $day,
            date => sprintf("%04d-%02d-%02d", $dt->year, $dt->month, $day),
            todos => $todos_by_day{$day} || []
        };
    }

    # Get today's date for highlighting
    my $today = Comserv::Util::AppTime->today_ymd_for($c);

    my $month_is_csc = (uc($c->session->{SiteName} || '') eq 'CSC') ? 1 : 0;

    # Add the todos and calendar to the stash
    $c->stash(
        todos => \@sorted_todos,
        calendar => \@calendar,
        sitename => $c->session->{SiteName},
        month_name => $dt->month_name,
        year => $dt->year,
        start_of_month => $start_of_month,
        end_of_month => $end_of_month,
        prev_month_date => $prev_month_date,
        next_month_date => $next_month_date,
        today => $today,
        ap_all_sitenames => $calendar_sites_m,
        cal_visible_sites => $self->_calendar_visible_sites($c, $calendar_sites_m),
        cal_filter_site  => do { my $sf = $c->session->{cal_filter_site} // ''; $sf ? $sf : ($c->session->{SiteName} || '') },
        cal_filter_user  => ($c->session->{cal_filter_user} // ''),
        is_csc           => $month_is_csc,
        template => 'todo/month.tt',
    );

    $c->forward($c->view('TT'));
}

# The old dev-only REST routes (api_todo_read, api_todo_update /api/todo/update/<id>,
# api_project_read /api/project/<id>) were removed Oct 2026: they skipped the site and
# own_only checks. Api.pm serves /api/todo/<id>, /api/todo/update/<id> and
# /api/project/<id> with the same response shape, gated by Comserv::Util::AccessCheck.


sub quick_close :Path('quick_close') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    my $body_fh = $c->req->body;
    my $body = $body_fh ? do { local $/; <$body_fh> } : '';
    my $data;
    eval { require JSON; $data = JSON::decode_json($body) if $body; };
    my $record_id = $data->{record_id} if $data;
    unless ($record_id) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Missing record_id"}');
        return;
    }

    # Shared data-driven check: same legacy roles as before while role_permissions is empty.
    my $qc_todo = $record_id =~ /^\d+$/ ? eval { $c->model('DBEncy')->resultset('Todo')->find($record_id) } : undef;
    my $qc_acc = Comserv::Util::AccessCheck->check_session($c, module => 'todo', action => 'update',
        record => $qc_todo, ($qc_todo ? (sitename => ($qc_todo->sitename // '')) : ()),
        legacy_roles => [qw(admin developer editor devops)]);
    unless ($qc_acc->{ok}) {
        $c->response->status(403);
        $c->response->body(JSON::MaybeXS::encode_json({ ok => 0, error => $qc_acc->{error} || 'Not allowed' }));
        return;
    }

    my $today   = Comserv::Util::AppTime->today_ymd_for($c);
    my $now_hms = Comserv::Util::AppTime->now_hms_utc;
    my ($deps_resolved, $cross_blocker_count);
    eval {
        my $dbh  = $c->model('DBEncy')->storage->dbh;
        my $todo = $c->model('DBEncy')->resultset('Todo')->find($record_id);
        die "Todo not found\n" unless $todo;

        $todo->update({
            status        => 3,
            last_mod_by   => $username,
            last_mod_date => $today,
        });

        $deps_resolved = Comserv::Util::ProjectDependencies::resolve_for_closed_todo($c, $todo);
        my $sitename_val_cb = eval { $todo->sitename } || $c->session->{SiteName} || '';
        my $is_csc_cb = (($c->session->{SiteName} // '') eq 'CSC' || $sitename_val_cb eq 'CSC') ? 1 : 0;
        $cross_blocker_count = Comserv::Util::ProjectDependencies::active_cross_blocker_count(
            $c, $sitename_val_cb, $is_csc_cb
        );

        my $proj_code = '';
        if ($todo->project_id) {
            my $proj = eval { $c->model('DBEncy')->resultset('Project')->find($todo->project_id) };
            $proj_code = $proj ? ($proj->project_code || '') : '';
        }
        my $sitename_val = eval { $todo->sitename } || $c->session->{SiteName} || '';
        my $priority_val = eval { $todo->priority } // 5;
        my $group_val    = $c->session->{group} || '';

        my $open_row = $dbh->selectrow_hashref(
            "SELECT record_id, start_time FROM log WHERE todo_record_id=? AND end_time='00:00:00' AND status!=3 ORDER BY record_id DESC LIMIT 1",
            undef, $record_id
        );

        if ($open_row) {
            my $raw_start = $open_row->{start_time} // '09:00:00';
            $raw_start = "$raw_start";
            my $start_hms = ($raw_start =~ /^\d{1,2}:\d{2}/) ? substr($raw_start, 0, 8) : '09:00:00';
            my ($sh, $sm) = ($start_hms =~ /^(\d+):(\d+)/);
            my ($eh, $em) = ($now_hms   =~ /^(\d{2}):(\d{2})/);
            my $dur_mins  = ($eh * 60 + $em) - ($sh * 60 + $sm);
            $dur_mins = 1 if $dur_mins <= 0;
            my $dur_hms = sprintf('%02d:%02d:00', int($dur_mins / 60), $dur_mins % 60);

            $dbh->do(
                'UPDATE log SET end_time=?, time=?, status=3, last_mod_by=?, last_mod_date=?, details=? WHERE record_id=?',
                undef, $now_hms, $dur_hms, $username, $today,
                'Closed via quick-close button on DailyPlan by ' . $username,
                $open_row->{record_id}
            );
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'quick_close',
                "Closed open log ${\$open_row->{record_id}} for todo $record_id ($dur_mins min)");
        } else {
            my $abstract = eval { $todo->subject } // 'Quick-closed todo';
            $dbh->do(
                'INSERT INTO log (todo_record_id, username, sitename, project_code, abstract, details, start_date, due_date, start_time, end_time, time, status, priority, last_mod_by, last_mod_date, group_of_poster, comments, points_processed) VALUES (?,?,?,?,?,?,?,?,?,?,?,3,?,?,?,?,?,0)',
                undef,
                $record_id, $username, $sitename_val, $proj_code,
                $abstract,
                'Quick-closed from Active Priorities panel by ' . $username,
                $today, $today, $now_hms, $now_hms, '00:01:00',
                $priority_val, $username, $today, $group_val, ''
            );
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'quick_close',
            "Failed quick_close for todo $record_id: $@");
        $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$@")) . '}');
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'quick_close',
        "Todo $record_id quick-closed by $username"
        . ($deps_resolved ? " ($deps_resolved cross-project dep(s) resolved)" : ''));
    $c->response->body(encode_json({
        ok                  => 1,
        deps_resolved       => $deps_resolved // 0,
        cross_blocker_count => $cross_blocker_count // 0,
    }));
}

sub quick_priority :Path('quick_priority') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');
    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Login required"}');
        return;
    }
    my $body_fh = $c->req->body;
    my $body = $body_fh ? do { local $/; <$body_fh> } : '';
    my $data;
    eval { require JSON; $data = JSON::decode_json($body) if $body; };
    my $record_id = $data->{record_id} if $data;
    $self->_web_todo_guard($c, $record_id, 'update', ['*']) or return;
    my $priority  = $data->{priority}  if $data;
    unless ($record_id && defined $priority && $priority =~ /^\d+$/) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Missing record_id or priority"}');
        return;
    }
    $priority = int($priority);
    $priority = 1 if $priority < 1;
    $priority = 10 if $priority > 10;
    eval {
        my $todo = $c->model('DBEncy')->resultset('Todo')->find($record_id);
        die "Todo not found\n" unless $todo;
        $todo->update({ priority => $priority, last_mod_by => $username });
    };
    if ($@) {
        $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$@")) . '}');
        return;
    }
    $c->response->body('{"ok":1}');
}

sub triage_stale :Path('triage_stale') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    # Global admin from the stored users.roles (not session roles, which include
    # site roles merged at login): triage touches todos on every site.
    unless ($username && $username ne 'anonymous'
            && Comserv::Util::AccessCheck->is_global_admin($c->model('DBEncy'), $c->session->{user_id})) {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    require POSIX;
    my $now_epoch = time();
    my $count     = 0;

    eval {
        my @done_statuses = (3, 4, 'DONE', 'Completed', 'completed', 'Closed', 'closed', 'Done');
        my @rows = $c->model('DBEncy')->resultset('Todo')->search(
            { status => { -not_in => \@done_statuses } },
            { columns => [qw(record_id priority last_mod_date date_time_posted)] }
        )->all;

        for my $row (@rows) {
            my $activity_str = $row->last_mod_date || $row->date_time_posted || '';
            next unless $activity_str =~ /^(\d{4})-(\d{2})-(\d{2})/;
            my $act_epoch = POSIX::mktime(0, 0, 0, $3, $2 - 1, $1 - 1900);
            my $days_stale = int(($now_epoch - $act_epoch) / 86400);
            next unless $days_stale > 180;
            my $new_priority = ($row->priority || 5) + 2;
            $new_priority = 10 if $new_priority > 10;
            $row->update({ priority => $new_priority });
            $count++;
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'triage_stale', "Error: $@");
        $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$@")) . '}');
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'triage_stale',
        "Triaged $count stale todos by $username");
    $c->response->body('{"ok":1,"count":' . $count . '}');
}

sub _is_recurring {
    my ($subject) = @_;
    return ($subject // '') =~ /\b(lunch|break|standup|daily.standup|morning.break|afternoon.break|morning break|afternoon break)\b/i;
}

sub _fixed_event_duration_mins {
    my ($fe) = @_;
    my $est = $fe->estimated_man_hours // 0;
    return $est if $est > 0;

    my $ss = $fe->scheduled_start // '';
    my $se = $fe->scheduled_end   // '';
    $ss = ref($ss) ? $ss->strftime('%Y-%m-%d %H:%M:%S') : "$ss";
    $se = ref($se) ? $se->strftime('%Y-%m-%d %H:%M:%S') : "$se";
    if ($ss =~ /(\d{1,2}):(\d{2})/) {
        my $start_abs = int($1) * 60 + int($2);
        if ($se =~ /(\d{1,2}):(\d{2})/) {
            my $diff = int($1) * 60 + int($2) - $start_abs;
            return $diff if $diff > 0;
        }
    }

    my $subj = lc($fe->subject // '');
    return 60 if $subj =~ /\blunch\b/;
    return 15 if $subj =~ /\bbreak\b/;
    return 30;
}

sub _estimate_mins_heuristic {
    my ($subject) = @_;
    my $s = lc($subject // '');
    return 15  if $s =~ /morning.break|afternoon.break|\bbreak\b/;
    return 60  if $s =~ /\blunch\b/;
    return 15  if $s =~ /audit|morning audit|check|verify|review|standup|daily standup/;
    return 30  if $s =~ /meeting|call|discuss|triage/;
    return 60  if $s =~ /fix|debug|investigate|diagnose|resolve|test|patch/;
    return 120 if $s =~ /design|plan|spec|document|write|research|analyse|analyze/;
    return 240 if $s =~ /implement|build|create|develop|integrate|refactor|migration/;
    return 30;
}

sub _sched_work_end {
    my ($start_min, $est_mins, $blocked_ref) = @_;
    my @sorted    = sort { $a->[0] <=> $b->[0] } @$blocked_ref;
    my $cursor    = $start_min;
    my $remaining = $est_mins;
    for my $b (@sorted) {
        my ($bs, $be) = @$b;
        next if $be  <= $cursor;
        last if $bs  >= $cursor + $remaining;
        $remaining -= ($bs - $cursor) if $bs > $cursor;
        $cursor = $be;
    }
    return $cursor + $remaining;
}

sub _reschedule_classify_roles {
    my ($project_name, $project_code, $subject) = @_;
    my $text = lc(join(' ', grep { defined $_ && $_ ne '' }
        $project_name // '', $project_code // '', $subject // ''));
    my @roles;
    push @roles, 'editor'
        if $text =~ /\b(ency|encyclopedia|document|content|wiki|article|unresolved|constituent|glossary|editorial|text.?content|page.?content|data.?entry|accounting|invoice|ledger|payroll)\b/;
    push @roles, 'admin'
        if $text =~ /\b(helpdesk|help.desk|ticket|server.?health|health.?monitor|disk|security|backup|smtp|certificate|ssl|dns|network|deploy|docker|container|production.?server|prod.?server)\b/;
    push @roles, 'developer'
        if $text =~ /\b(catalyst|schema|database|db|migration|module|controller|api|script|perl|javascript|js|css|html|refactor|implement|debug|build|3d.?print|inventory|shop|workshop|membership|planning|points|comserv|infrastructure|upgrade|fix|test|code|system|json|endpoint|programming)\b/;
    push @roles, 'general' unless @roles;
    return join(',', @roles);
}

sub _reschedule_matches_focus {
    my ($todo, $focus, $proj_info) = @_;
    return 1 if !$focus || $focus eq 'all';
    my $subj = $todo->subject // '';
    if ($focus eq 'errors') {
        return $subj =~ /^\[Error\]|Morning Audit/i;
    }
    my ($pname, $pcode) = ('', '');
    if ($todo->project_id && $proj_info && ref($proj_info) eq 'HASH') {
        my $p = $proj_info->{ $todo->project_id };
        if ($p && ref($p) eq 'HASH') {
            $pname = $p->{name}         // '';
            $pcode = $p->{project_code} // '';
        }
    }
    my $roles = _reschedule_classify_roles($pname, $pcode, $subj);
    return $roles =~ /\bdeveloper\b/ if $focus eq 'programming';
    return $roles =~ /\beditor\b/    if $focus eq 'accounting';
    return 1;
}

sub _reschedule_date_ymd {
    my ($val) = @_;
    return '' unless defined $val && $val ne '';
    $val = $val->ymd if ref $val && eval { $val->can('ymd') };
    return length($val) >= 10 ? substr($val, 0, 10) : "$val";
}

sub _reschedule_time_min {
    my ($todo) = @_;
    my $tod = $todo->time_of_day // '';
    $tod = ref($tod) ? sprintf('%02d:%02d', $tod->hours // 0, $tod->minutes // 0) : "$tod";
    return 9 * 60 unless $tod =~ /^(\d{1,2}):(\d{2})/;
    return $1 * 60 + $2;
}

sub _reschedule_clamp_day_min {
    my ($abs_min) = @_;
    return 0    if !defined $abs_min || $abs_min < 0;
    return 1439 if $abs_min >= 1440;    # 23:59 — MySQL rejects 24:00:00
    return int($abs_min);
}

sub _reschedule_abs_to_time_str {
    my ($abs_min) = @_;
    $abs_min = _reschedule_clamp_day_min($abs_min);
    return sprintf('%02d:%02d:00', int($abs_min / 60), $abs_min % 60);
}

sub _reschedule_abs_to_datetime {
    my ($date, $abs_min) = @_;
    $abs_min = _reschedule_clamp_day_min($abs_min);
    return sprintf('%s %02d:%02d:00', $date, int($abs_min / 60), $abs_min % 60);
}

sub _reschedule_clamp_priority {
    my ($p) = @_;
    $p = 5 unless defined $p && $p =~ /^-?\d+$/;
    $p = int($p);
    $p = 9 if $p > 9;
    $p = 1 if $p < 1;
    return $p;
}

# Match Planning.pm rules for which todos appear on a given calendar day.
sub _reschedule_on_calendar_date {
    my ($todo, $view_date, $is_today) = @_;
    return 0 unless $view_date;
    my $sd = _reschedule_date_ymd($todo->start_date);
    my $dd = _reschedule_date_ymd($todo->due_date);
    return 1 if $sd && $sd eq $view_date;
    return 1 if !$sd && $dd && $dd eq $view_date;
    return 1 if $is_today && $sd && $sd lt $view_date;
    return 1 if $is_today && !$sd && $dd && $dd lt $view_date;
    return 1 if $is_today && !$sd && !$dd;
    return 0;
}

sub _reschedule_request_opts {
    my ($c) = @_;
    my %opts = (
        focus      => 'all',
        scope      => 'all',
        date       => '',
        user       => '',
        sites      => [],
        record_ids => [],
    );
    my $body_fh = $c->req->body;
    my $body    = $body_fh ? do { local $/; <$body_fh> } : '';
    if ($body && $body =~ /\S/) {
        eval {
            require JSON;
            my $data = JSON::decode_json($body);
            if (ref($data) eq 'HASH') {
                $opts{focus} = $data->{focus} // 'all';
                $opts{scope} = $data->{scope} // 'all';
                $opts{date}  = $data->{date}  // '';
                $opts{user}  = $data->{user}  // '';
                if (ref($data->{sites}) eq 'ARRAY') {
                    $opts{sites} = [grep { defined $_ && length $_ } @{ $data->{sites} }];
                }
                if (ref($data->{record_ids}) eq 'ARRAY') {
                    $opts{record_ids} = [
                        grep { defined $_ && $_ =~ /^\d+$/ }
                        map  { 0 + $_ } @{ $data->{record_ids} }
                    ];
                }
            }
        };
    }
    return \%opts;
}

sub _do_reschedule {
    my ($self, $c) = @_;

    require POSIX;
    my $req        = _reschedule_request_opts($c);
    my $req_focus  = $req->{focus} // 'all';
    my $req_scope  = $req->{scope} // 'all';
    my $req_date   = $req->{date}  // '';
    my $req_user   = $req->{user}  // '';
    my @req_sites  = @{ $req->{sites} // [] };
    my @req_ids    = @{ $req->{record_ids} // [] };
    my $calendar_scope = ($req_scope eq 'calendar');
    my $username   = $c->session->{username} // '';
    my $sitename   = $c->session->{SiteName} // '';
    my $roles      = $c->session->{roles} || [];
    my @rl         = ref($roles) eq 'ARRAY' ? @$roles : ($roles);
    my $is_admin   = grep { /^(admin)$/i } @rl;
    my $is_csc     = ($sitename eq 'CSC' && $is_admin) || $username eq 'Shanta';

    my $now_epoch  = time();
    my $today_dt   = Comserv::Util::AppTime->now_user_dt($c);
    my $today      = $today_dt->ymd;
    my $view_date  = ($req_date && $req_date =~ /^\d{4}-\d{2}-\d{2}$/) ? $req_date : $today;
    my $count      = 0;
    my @errors;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reschedule.start',
        sprintf(
            'user=%s scope=%s view_date=%s today=%s focus=%s sites=[%s] user_filter=%s record_ids=%d csc=%s',
            $username, $req_scope, $view_date, $today, $req_focus,
            join(',', @req_sites), ($req_user || '-'), scalar(@req_ids),
            $is_csc ? 'yes' : 'no'
        ));

    eval {
        my @done_statuses = (3, 4, 'DONE', 'Completed', 'completed', 'Closed', 'closed', 'Done');

        # Build the todo WHERE clause.
        # CSC super-admin (Shanta) schedules ALL open todos across every site.
        # Other admins schedule todos for their accessible sites + personally assigned.
        my %todo_where = ( status => { -not_in => \@done_statuses } );

        unless ($is_csc) {
            my @allowed_sites = ($sitename);
            eval {
                my $uid = $c->session->{user_id};
                if ($uid) {
                    my @sr = $c->model('DBEncy')->resultset('UserSiteRole')->search(
                        { user_id => $uid, site_id => { '!=' => undef }, is_active => 1 }
                    )->all;
                    my %seen = ($sitename => 1);
                    for my $r (@sr) {
                        eval {
                            my $s = $c->model('DBEncy')->resultset('Site')->find($r->site_id);
                            push @allowed_sites, $s->name
                                if $s && $s->name && !$seen{$s->name}++;
                        };
                    }
                }
            };
            $todo_where{-or} = [
                { sitename           => { -in => \@allowed_sites } },
                { developer          => $username },
                { username_of_poster => $username },
            ];
        }

        my @rows = $c->model('DBEncy')->resultset('Todo')->search(
            \%todo_where,
            {
                columns => [qw(record_id priority status is_blocking
                               due_date start_date last_mod_date
                               date_time_posted estimated_man_hours
                               blocked_by_todo_id sitename developer
                               username_of_poster project_id subject
                               time_of_day is_recurring todo_type
                               recurrence_rule is_fixed)],
            }
        )->all;

        # Load fixed/recurring events (all sites for CSC, allowed sites for others)
        my %fixed_where = (
            -or => [
                { is_recurring => 1 },
                { todo_type    => { -in => [qw(appointment meeting)] } },
                { is_fixed     => 1 },
            ],
        );
        unless ($is_csc) {
            my @allowed_sites = ($sitename);
            $fixed_where{sitename} = { -in => \@allowed_sites };
        }
        my @fixed_events = $c->model('DBEncy')->resultset('Todo')->search(
            \%fixed_where,
            {
                columns => [qw(record_id start_date time_of_day
                               estimated_man_hours is_recurring
                               todo_type recurrence_rule subject
                               scheduled_start scheduled_end)],
            }
        )->all;

        # Build blocked-slot lookup per date (cached)
        my %blocked_cache;
        my $get_blocked = sub {
            my ($date_str) = @_;
            return $blocked_cache{$date_str} if exists $blocked_cache{$date_str};
            my @intervals;
            for my $fe (@fixed_events) {
                my $fe_sd = ref($fe->start_date) ? $fe->start_date->ymd : ($fe->start_date // '');
                $fe_sd = substr($fe_sd, 0, 10) if length($fe_sd) >= 10;
                my $effective_start = $fe_sd || $today;
                next if $effective_start gt $date_str;

                my $matches = 0;
                if ($fe->is_recurring) {
                    $matches = recurring_matches_date($fe, $date_str);
                } elsif ($fe_sd eq $date_str) {
                    $matches = 1;
                }
                next unless $matches;

                my $tod = $fe->time_of_day // '';
                next unless $tod =~ /^(\d{1,2}):(\d{2})/;
                my $abs_start = $1 * 60 + $2;
                my $dur = _fixed_event_duration_mins($fe);
                push @intervals, [$abs_start, $abs_start + $dur];
            }
            $blocked_cache{$date_str} = [sort { $a->[0] <=> $b->[0] } @intervals];
            return $blocked_cache{$date_str};
        };

        # Build project sort_order + name lookup
        my (%proj_sort, %proj_info);
        {
            my @pids = grep { defined $_ && $_ > 0 } map { $_->project_id } @rows;
            if (@pids) {
                my @projs = $c->model('DBEncy')->resultset('Project')->search(
                    { id => { -in => \@pids } },
                    { columns => [qw(id sort_order name project_code)] }
                )->all;
                for my $p (@projs) {
                    $proj_sort{ $p->id } = $p->sort_order // 9999;
                    $proj_info{ $p->id } = {
                        name         => $p->name         // '',
                        project_code => $p->project_code // '',
                    };
                }
            }
        }

        # Deduplicate by record_id (OR queries can return same row twice)
        { my %seen; @rows = grep { !$seen{$_->record_id}++ } @rows; }

        if (@req_sites) {
            my %site_ok = map { $_ => 1 } @req_sites;
            @rows         = grep { $site_ok{ $_->sitename // '' } } @rows;
            @fixed_events = grep { $site_ok{ $_->sitename // '' } } @fixed_events;
        }

        if ($req_focus && $req_focus ne 'all' && !@req_ids) {
            @rows = grep { _reschedule_matches_focus($_, $req_focus, \%proj_info) } @rows;
        }

        if ($calendar_scope) {
            if (@req_ids) {
                my %id_ok = map { $_ => 1 } @req_ids;
                @rows = grep { $id_ok{ $_->record_id } } @rows;
            } else {
                my $is_today = ($view_date eq $today);
                @rows = grep { _reschedule_on_calendar_date($_, $view_date, $is_today) } @rows;
            }
            if ($req_user) {
                @rows = grep {
                    ($_->developer // '') eq $req_user
                        || ($_->username_of_poster // '') eq $req_user
                } @rows;
            }
        }

        # Calendar: preserve on-screen time order. Global: priority sort.
        if ($calendar_scope) {
            @rows = sort {
                _reschedule_time_min($a) <=> _reschedule_time_min($b)
                    || ($a->record_id // 0) <=> ($b->record_id // 0)
            } @rows;
        } else {
            @rows = sort {
                (($b->subject // '') =~ /^\[Error\]|Morning Audit/i ? 1 : 0)
                    <=> (($a->subject // '') =~ /^\[Error\]|Morning Audit/i ? 1 : 0)
                || ($b->is_blocking || 0) <=> ($a->is_blocking || 0)
                || ($proj_sort{ $a->project_id || 0 } // 9999) <=> ($proj_sort{ $b->project_id || 0 } // 9999)
                || (($a->priority || 9) <=> ($b->priority || 9))
                || (($a->due_date || '9999-12-31') cmp ($b->due_date || '9999-12-31'))
            } @rows;
        }

        # Pre-fetch average log durations per todo (in minutes)
        my %log_duration_mins;
        {
            my @todo_ids = map { $_->record_id } @rows;
            if (@todo_ids) {
                eval {
                    my @log_rows = $c->model('DBEncy')->resultset('Log')->search(
                        { todo_record_id => { -in => \@todo_ids } },
                        { columns => [qw(todo_record_id start_time end_time)] }
                    )->all;
                    my %durations;
                    for my $lr (@log_rows) {
                        my ($st, $et) = ($lr->start_time // '', $lr->end_time // '');
                        next unless $st =~ /^(\d+):(\d+)/ && $et =~ /^(\d+):(\d+)/;
                        my $dur = ($et =~ /^(\d+):(\d+)/)[0] * 60 + ($et =~ /^(\d+):(\d+)/)[1]
                                - ($st =~ /^(\d+):(\d+)/)[0] * 60 - ($st =~ /^(\d+):(\d+)/)[1];
                        push @{ $durations{ $lr->todo_record_id } }, $dur if $dur > 0;
                    }
                    for my $tid (keys %durations) {
                        my @d = @{ $durations{$tid} };
                        my $sum = 0; $sum += $_ for @d;
                        my $avg = $sum / scalar(@d);
                        $log_duration_mins{$tid} = $avg if $avg >= 5;
                    }
                };
            }
        }

        # Work window: 05:00–22:00 (matches calendar grid)
        my $WORK_START_MIN = 5 * 60;   # 300
        my $WORK_END_MIN   = 22 * 60;  # 1320 — 10 PM (calendar spans 5 AM–10 PM)
        my $sched_end_min  = $calendar_scope ? (23 * 60 + 59) : $WORK_END_MIN;
        my $sched_day_mins = $sched_end_min - $WORK_START_MIN;

        my $init_dt;
        if ($calendar_scope) {
            $init_dt = DateTime->new(
                year      => substr($view_date, 0, 4),
                month     => substr($view_date, 5, 2),
                day       => substr($view_date, 8, 2),
                time_zone => Comserv::Util::AppTime->timezone_for($c),
            );
        } else {
            $init_dt = $today_dt->clone;
        }

        # For today, start from NOW (current minute within the day window).
        # If before 5 AM, start from 5 AM. If past end, roll to next day at 5 AM.
        my $now_total_min = $today_dt->hour * 60 + $today_dt->minute;
        my $init_slot_min;
        if ($calendar_scope && $view_date ne $today) {
            $init_slot_min = 0;
        } elsif ($now_total_min >= $sched_end_min) {
            $init_dt->add(days => 1) unless $calendar_scope;
            $init_slot_min = 0;
        } else {
            $init_slot_min = $now_total_min > $WORK_START_MIN
                ? $now_total_min - $WORK_START_MIN
                : 0;
        }

        # Group todos by site+assignee lane (skip fixed/recurring). Each user at a
        # site gets an independent timeline so different users may share a slot.
        my %todos_by_lane;
        for my $todo (@rows) {
            my $is_rec   = $todo->can('is_recurring') ? ($todo->is_recurring // 0) : 0;
            my $is_fixed = $todo->can('is_fixed')     ? ($todo->is_fixed     // 0) : 0;
            my $ttype    = $todo->can('todo_type')    ? ($todo->todo_type    // 'task') : 'task';
            next if $is_rec || $is_fixed
                 || $ttype eq 'appointment' || $ttype eq 'meeting';
            my $site = eval { $todo->sitename } // '';
            $site = '_none' unless defined $site && length $site;
            my $user = $todo->developer // $todo->username_of_poster // '';
            $user = '_unassigned' unless defined $user && length $user;
            my $lane = $site . "\0" . $user;
            push @{ $todos_by_lane{$lane} }, $todo;
        }

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reschedule.queue',
            sprintf(
                'calendar=%s rows=%d lanes=%d init_slot_min=%d sched_end=%02d:%02d',
                $calendar_scope ? 'yes' : 'no',
                scalar(@rows),
                scalar(keys %todos_by_lane),
                $init_slot_min,
                int($sched_end_min / 60), $sched_end_min % 60
            ));

        # Schedule each lane independently from the same NOW cursor.
        for my $lane (sort keys %todos_by_lane) {
            my $cur_dt       = $init_dt->clone;
            my $cur_slot_min = $init_slot_min;

            for my $todo (@{ $todos_by_lane{$lane} }) {
                # Duration: prefer log avg > stored > heuristic, min 5 min
                my $stored_mins    = $todo->estimated_man_hours // 0;
                my $heuristic_mins = exists $log_duration_mins{ $todo->record_id }
                    ? int($log_duration_mins{ $todo->record_id } + 0.5)
                    : _estimate_mins_heuristic($todo->subject // '');
                my $est_mins = ($stored_mins > $heuristic_mins) ? $stored_mins : $heuristic_mins;
                $est_mins = 5 if $est_mins < 5;

                # Roll to next work day if cursor is at or past end of work day
                if ($cur_slot_min >= $sched_day_mins) {
                    if ($calendar_scope) {
                        $cur_slot_min = $sched_day_mins - 1;
                    } else {
                        $cur_dt->add(days => 1);
                        $cur_slot_min = 0;
                    }
                }

                my $new_start = $calendar_scope ? $view_date : $cur_dt->ymd;
                my $blocked   = $get_blocked->($new_start);

                # If cursor lands inside a fixed event (e.g. midway through lunch),
                # advance to after that event. Repeat in case of back-to-back events.
                my $slot_abs = $WORK_START_MIN + $cur_slot_min;
                my $advanced = 1;
                while ($advanced) {
                    $advanced = 0;
                    for my $b (sort { $a->[0] <=> $b->[0] } @$blocked) {
                        my ($bs, $be) = @$b;
                        if ($slot_abs >= $bs && $slot_abs < $be) {
                            $slot_abs = $be;
                            $advanced = 1;
                        }
                    }
                }

                # If advancing pushed us past end of day, roll to next day
                if ($slot_abs >= $sched_end_min) {
                    if ($calendar_scope) {
                        $slot_abs = $sched_end_min - 1;
                        $cur_slot_min = $slot_abs - $WORK_START_MIN;
                    } else {
                        $cur_dt->add(days => 1);
                        $cur_slot_min = 0;
                        $new_start = $cur_dt->ymd;
                        $blocked   = $get_blocked->($new_start);
                        $slot_abs  = $WORK_START_MIN;
                    }
                } else {
                    $cur_slot_min = $slot_abs - $WORK_START_MIN;
                }

                $slot_abs = _reschedule_clamp_day_min($slot_abs);
                my $new_time_str = _reschedule_abs_to_time_str($slot_abs);

                # scheduled_end: work through any fixed events that fall within
                # the work period (e.g. todo wrapping lunch gets +60 min gap).
                my $end_abs_min  = _sched_work_end($slot_abs, $est_mins, $blocked);
                my $end_capped   = _reschedule_clamp_day_min(
                    $end_abs_min > $sched_end_min ? $sched_end_min : $end_abs_min
                );
                $end_capped = $slot_abs if $end_capped < $slot_abs;
                my $end_time_str = _reschedule_abs_to_time_str($end_capped);

                # Next todo starts 1 min after this one's scheduled_end
                if ($end_abs_min >= $sched_end_min) {
                    if ($calendar_scope) {
                        $cur_slot_min = $sched_day_mins - 1;
                    } else {
                        $cur_dt->add(days => 1);
                        $cur_slot_min = 0;
                    }
                } else {
                    $cur_slot_min = $end_abs_min - $WORK_START_MIN + 1;
                }

                # Priority adjustments based on staleness and due date
                my $new_priority = _reschedule_clamp_priority($todo->priority || 5);
                my $activity_str = _reschedule_date_ymd($todo->last_mod_date)
                    || ($todo->date_time_posted // '');
                if ($activity_str =~ /^(\d{4})-(\d{2})-(\d{2})$/) {
                    my $act_epoch  = POSIX::mktime(0, 0, 0, $3, $2 - 1, $1 - 1900);
                    my $days_stale = int(($now_epoch - $act_epoch) / 86400);
                    $new_priority  = ($new_priority + 2 <= 9) ? $new_priority + 2 : 9
                        if $days_stale > 180;
                }
                my $due_ymd = _reschedule_date_ymd($todo->due_date);
                if ($due_ymd =~ /^(\d{4})-(\d{2})-(\d{2})$/) {
                    my $due_epoch      = POSIX::mktime(0, 0, 0, $3, $2 - 1, $1 - 1900);
                    my $days_until_due = int(($due_epoch - $now_epoch) / 86400);
                    if ($days_until_due < 0) {
                        $new_priority = ($new_priority - 2 >= 1) ? $new_priority - 2 : 1;
                    } elsif ($days_until_due <= 7) {
                        $new_priority = ($new_priority - 1 >= 1) ? $new_priority - 1 : 1;
                    }
                }
                $new_priority = ($new_priority - 1 >= 1) ? $new_priority - 1 : 1
                    if $todo->is_blocking;
                $new_priority = _reschedule_clamp_priority($new_priority);

                my $est_mins_int = int($est_mins + 0.5) || 5;

                # Cap start_date at the todo's own due_date so urgent/audit todos
                # are never pushed months into the future.  due_date itself is
                # never modified — only start_date, time_of_day, and scheduled_*.
                my $todo_due = do {
                    my $d = $todo->due_date;
                    $d ? (ref($d) ? $d->ymd : substr("$d", 0, 10)) : '';
                };
                $new_start = $todo_due
                    if !$calendar_scope && $todo_due && $new_start gt $todo_due;

                my $sched_start_dt = _reschedule_abs_to_datetime($new_start, $slot_abs);
                my $sched_end_dt   = _reschedule_abs_to_datetime($new_start, $end_capped);
                my $rid            = $todo->record_id;
                my ($rows_affected, $update_err);
                eval {
                    $rows_affected = $c->model('DBEncy')->storage->dbh->do(
                        'UPDATE todo SET start_date=?, time_of_day=?, scheduled_start=?, scheduled_end=?, estimated_man_hours=?, priority=?, last_mod_by=?, last_mod_date=? WHERE record_id=?',
                        undef,
                        $new_start, $new_time_str,
                        $sched_start_dt, $sched_end_dt,
                        $est_mins_int, $new_priority, 'reschedule', $today,
                        $rid
                    );
                    die "no row updated" unless $rows_affected && $rows_affected > 0;
                    1;
                };
                if ($@) {
                    $update_err = "$@";
                    chomp $update_err;
                }
                if ($update_err) {
                    my $subj = $todo->subject // '';
                    $subj = substr($subj, 0, 80);
                    my $detail = sprintf(
                        'id=%d site=%s dev=%s subject="%s" start=%s time=%s end=%s pri=%s est=%s err=%s',
                        $rid,
                        $todo->sitename // '',
                        $todo->developer // $todo->username_of_poster // '',
                        $subj,
                        $new_start,
                        $new_time_str,
                        $sched_end_dt,
                        $new_priority,
                        $est_mins_int,
                        $update_err
                    );
                    push @errors, $detail;
                    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'reschedule.update',
                        "FAILED $detail");
                } else {
                    $count++;
                }
            }
        }
    };
    die $@ if $@;

    my $err_total = scalar @errors;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'reschedule.done',
        sprintf(
            'user=%s ok=%d failed=%d scope=%s view_date=%s focus=%s',
            $username, $count, $err_total, $req_scope, $view_date, $req_focus
        ));
    if ($err_total) {
        my $sample = join(' | ', @errors[0 .. ($err_total > 5 ? 4 : $err_total - 1)]);
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'reschedule.errors',
            "sample_errors: $sample" . ($err_total > 5 ? " | ...and " . ($err_total - 5) . " more" : ''));
    }

    return ($count, \@errors, $today, $req_focus, \@req_sites, $req_scope, $view_date);
}

sub reschedule :Path('reschedule') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    # Bulk reschedule touches many todos of the site: update on the site, and own_only
    # roles are refused. Legacy: admin only (as before; global admin from users.roles,
    # a site admin on its own site).
    my $acc = $self->_web_site_guard($c, 'update', undef, [qw(admin)]);
    unless ($username && $username ne 'anonymous' && $acc->{ok} && !$acc->{own_only}) {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    $c->session->{planning_sync_deps} = 1;

    require JSON;
    my ($count, $errors, $today, $focus, $sites, $scope, $view_date) = eval { $self->_do_reschedule($c) };
    if ($@) {
        my $fatal = "$@";
        chomp $fatal;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'reschedule.fatal',
            "Reschedule aborted for $username: $fatal");
        $c->response->body('{"ok":0,"error":' . JSON::encode_json($fatal) . '}');
        return;
    }

    my @err_list = @{ $errors // [] };
    $c->response->body(JSON::encode_json({
        ok            => 1,
        count         => $count // 0,
        error_count   => scalar(@err_list),
        today         => $today // '',
        focus         => $focus // 'all',
        scope         => $scope // 'all',
        date          => $view_date // '',
        sites         => $sites // [],
        errors        => \@err_list,
        error_samples => [ @err_list[0 .. ($#err_list > 4 ? 4 : $#err_list)] ],
    }));
}

sub open_log :Path('open_log') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    my $body_fh = $c->req->body;
    my $body    = $body_fh ? do { local $/; <$body_fh> } : '';
    my $data;
    eval { require JSON; $data = JSON::decode_json($body) if $body; };
    # HTMX submits hx-vals as form parameters, while API callers send JSON.
    # Accept both request shapes for this shared work-log action.
    $data ||= { $c->req->params };
    my $record_id = $data->{record_id} if $data;
    unless ($record_id) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Missing record_id"}');
        return;
    }
    # Shared data-driven check against the stored todo (site + own_only); same
    # legacy role list as before while role_permissions is empty.
    $self->_web_todo_guard($c, $record_id, 'update', [qw(admin developer editor devops)]) or return;

    # Clock lives inside TodoLog (UTC HMS + viewer today).
    my $res = eval {
        Comserv::Util::TodoLog->toggle_start($c,
            record_id => $record_id,
            username  => ($username || $data->{actor} // 'api'),
            summary   => ($data->{summary} // ''),
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        unless ($res && $res->{graceful}) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'open_log',
                "Failed open_log for todo $record_id: $err");
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'open_log',
                "open_log graceful for todo $record_id: $err");
        }
        $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$err")) . '}');
        return;
    }
    if (($res->{action} // '') eq 'already_active' || $res->{already_active}) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'open_log',
            "Start skipped — todo $record_id already being worked (status 5, log_id=" . ($res->{log_id}//0) . ")");
        $c->response->body('{"ok":1,"already_active":1,"log_id":' . ($res->{log_id}//0) . ',"todo_status":' . ($res->{todo_status}//5) . '}');
        return;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'open_log',
        "Log opened for todo $record_id by $username (log_id=$res->{log_id})");
    $c->response->body('{"ok":1,"log_id":' . ($res->{log_id} // 0) . ',"todo_status":' . ($res->{todo_status}//5) . '}');
}

sub close_log :Path('close_log') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    my $body_fh = $c->req->body;
    my $body    = $body_fh ? do { local $/; <$body_fh> } : '';
    my $data;
    eval { require JSON; $data = JSON::decode_json($body) if $body; };
    my $record_id = $data->{record_id} if $data;
    unless ($record_id) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Missing record_id"}');
        return;
    }
    # Shared data-driven check against the stored todo (site + own_only); same
    # legacy role list as before while role_permissions is empty.
    $self->_web_todo_guard($c, $record_id, 'update', [qw(admin developer editor devops)]) or return;

    # Clock lives inside TodoLog (UTC HMS + viewer today).
    my $res = eval {
        Comserv::Util::TodoLog->close_log($c,
            record_id => $record_id,
            username  => ($username || $data->{actor} // 'api'),
            summary   => ($data->{notes} // $data->{summary} // ''),
            lock_date => $data->{lock_date},
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        if ($res && $res->{graceful}) {
            # Nothing open to close — caller mistake, not a server fault.
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'close_log',
                "close_log graceful for todo $record_id: $err");
            $c->response->status(200);
            $c->response->body('{"ok":0,"graceful":1,"error":' . (JSON::encode_json("$err")) . '}');
        } else {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'close_log',
                "Failed close_log for todo $record_id: $err");
            $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$err")) . '}');
        }
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'close_log',
        $res->{recovered}
            ? "Recovered stuck status 5 -> 2 for todo $record_id (no open log)"
            : "Closed log $res->{log_id} for todo $record_id ($res->{duration_mins} min)");
    $c->response->body('{"ok":1,"duration_mins":' . ($res->{duration_mins} // 0)
        . ',"todo_status":' . ($res->{todo_status}//2)
        . ',"locked":' . ($res->{locked} ? 1 : 0)
        . ',"already_locked":' . ($res->{already_locked} ? 1 : 0)
        . ',"recovered":' . ($res->{recovered} ? 1 : 0) . '}');
}

sub done_with_log :Path('done_with_log') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Login required"}');
        return;
    }

    my $body_fh = $c->req->body;
    my $body    = $body_fh ? do { local $/; <$body_fh> } : '';
    my $data;
    eval { require JSON; $data = JSON::decode_json($body) if $body; };
    $data = {
        record_id => $c->req->param('record_id'),
        lock_date => $c->req->param('lock_date'),
        notes     => $c->req->param('notes'),
    } unless ref $data eq 'HASH' && $data->{record_id};
    my $record_id = $data->{record_id} if $data;
    unless ($record_id) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Missing record_id"}');
        return;
    }
    # Shared data-driven check against the stored todo (site + own_only); same
    # legacy role list as before while role_permissions is empty.
    $self->_web_todo_guard($c, $record_id, 'update', [qw(admin developer editor devops user normal)]) or return;

    my $notes = $data->{notes} // '';

    # Clock lives inside TodoLog (UTC HMS + viewer today).
    my $res = eval {
        Comserv::Util::TodoLog->done_with_log($c,
            record_id => $record_id,
            username  => ($username || $data->{actor} // 'api'),
            summary   => ($notes // ''),
            lock_date => $data->{lock_date},
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'done_with_log',
            "Failed done_with_log for todo $record_id: $err");
        $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$err")) . '}');
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'done_with_log',
        "Todo $record_id marked done by $username" . ($res->{log_closed} ? " (log closed)" : " (completed log inserted)"));
    $c->response->body('{"ok":1,"already_done":' . ($res->{already_done} ? 1 : 0)
        . ',"locked":' . ($res->{locked} ? 1 : 0)
        . ',"already_locked":' . ($res->{already_locked} ? 1 : 0)
        . ',"todo_status":' . ($res->{todo_status}//3) . '}');
}

sub next_step :Path('next_step') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json');

    my $username = $c->session->{username} // '';
    unless ($username && $username ne 'anonymous') {
        $c->response->status(403);
        $c->response->body('{"ok":0,"error":"Admin role required"}');
        return;
    }

    my $body_fh = $c->req->body;
    my $body    = $body_fh ? do { local $/; <$body_fh> } : '';
    my $data;
    eval { require JSON; $data = JSON::decode_json($body) if $body; };
    my $record_id = $data->{record_id} if $data;
    $self->_web_todo_guard($c, $record_id, 'update', [qw(admin developer editor devops)]) or return;
    unless ($record_id) {
        $c->response->status(400);
        $c->response->body('{"ok":0,"error":"Missing record_id"}');
        return;
    }

    my $today = Comserv::Util::AppTime->today_ymd_for($c);
    my $time  = Comserv::Util::AppTime->now_hms_utc;
    my $next_todo_id;

    eval {
        my $schema = $c->model('DBEncy');
        my $todo   = $schema->resultset('Todo')->find($record_id);
        die "Todo not found\n" unless $todo;

        my $open_log = $schema->resultset('Log')->search({
            todo_record_id => $record_id,
            end_time       => '00:00:00',
        }, { order_by => { -desc => 'record_id' } })->first;

        if ($open_log) {
            my $start = $open_log->start_time || '00:00:00';
            my ($sh, $sm, $ss) = split(':', $start);
            $sh = int($sh // 0); $sm = int($sm // 0); $ss = int($ss // 0);
            my ($eh, $em, $es) = split(':', $time);
            $eh = int($eh // 0); $em = int($em // 0); $es = int($es // 0);
            my $elapsed_secs = ($eh * 3600 + $em * 60 + $es) - ($sh * 3600 + $sm * 60 + $ss);
            $elapsed_secs = 0 if $elapsed_secs < 0;
            my $elapsed = sprintf('%02d:%02d:%02d',
                int($elapsed_secs / 3600),
                int(($elapsed_secs % 3600) / 60),
                $elapsed_secs % 60);

            $open_log->update({
                end_time      => $time,
                time          => $elapsed,
                status        => 3,
                last_mod_by   => $username,
                last_mod_date => $today,
                details       => ($open_log->details || '') . "\nCompleted by $username at $today $time.",
            });

            my $existing_accum = $todo->accumulative_time || '00:00:00';
            my ($ah, $am, $as_) = split(':', $existing_accum);
            $ah = int($ah // 0); $am = int($am // 0); $as_ = int($as_ // 0);
            my $total_secs = ($ah * 3600 + $am * 60 + $as_) + $elapsed_secs;
            my $new_accum  = sprintf('%02d:%02d:%02d',
                int($total_secs / 3600),
                int(($total_secs % 3600) / 60),
                $total_secs % 60);
            $todo->update({
                status            => 3,
                accumulative_time => $new_accum,
                last_mod_by       => $username,
                last_mod_date     => $today,
            });
        } else {
            $todo->update({
                status        => 3,
                last_mod_by   => $username,
                last_mod_date => $today,
            });
        }

        if ($todo->parent_id) {
            my $next = $schema->resultset('Todo')->search({
                parent_id  => $todo->parent_id,
                sort_order => { '>' => ($todo->sort_order || 0) },
                status     => { '!=' => 3 },
            }, {
                order_by => { -asc => 'sort_order' },
                rows     => 1,
            })->first;

            if ($next) {
                $next_todo_id = $next->record_id;

                my $proj_code = '';
                if ($next->project_id) {
                    my $proj = eval { $schema->resultset('Project')->find($next->project_id) };
                    $proj_code = $proj ? ($proj->project_code || '') : '';
                }

                $schema->resultset('Log')->create({
                    todo_record_id  => $next->record_id,
                    username        => $username,
                    sitename        => $next->sitename || $c->session->{SiteName},
                    project_code    => $proj_code,
                    abstract        => 'Started: ' . $next->subject,
                    details         => 'Work begun automatically via Next Step by ' . $username,
                    start_date      => $today,
                    due_date        => $next->due_date || $today,
                    start_time      => $time,
                    end_time        => '00:00:00',
                    time            => '00:00:00',
                    status          => 2,
                    priority        => $next->priority || 5,
                    last_mod_by     => $username,
                    last_mod_date   => $today,
                    group_of_poster => $c->session->{group} || '',
                    comments        => $next->comments || '',
                });

                $next->update({
                    status        => 2,
                    last_mod_by   => $username,
                    last_mod_date => $today,
                });
            }
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'next_step',
            "Failed next_step for todo $record_id: $@");
        $c->response->body('{"ok":0,"error":' . (JSON::encode_json("$@")) . '}');
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'next_step',
        "next_step by $username: todo $record_id done" .
        ($next_todo_id ? ", advanced to $next_todo_id" : ", no next step found"));

    my $body_out = '{"ok":1,"closed_todo_id":' . $record_id;
    $body_out .= ',"next_todo_id":' . $next_todo_id if $next_todo_id;
    $body_out .= '}';
    $c->response->body($body_out);
}

1;
