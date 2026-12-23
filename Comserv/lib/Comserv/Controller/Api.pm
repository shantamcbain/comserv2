package Comserv::Controller::Api;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use File::Spec;
use File::Path qw(mkpath);
use JSON::MaybeXS;
use DateTime;
use Comserv::Util::AppTime;
use Comserv::Util::CalendarFeed;
use Comserv::Util::UserPreferences;
use Digest::SHA qw(sha256_hex);
use Comserv::Util::Logging;
use Comserv::Util::ApiTokenValidator;
use Comserv::Util::ApiDbRead;
use Comserv::Util::ApiSecretCompare;
use Comserv::Util::DocumentationConfig;
use Comserv::Util::ModelCatalog;
use Comserv::Util::TodoLog;
use Comserv::Util::AccessCheck;
use Comserv::Util::AI::UsageDedupe;
use Comserv::Util::ApkDownload;
use Crypt::URandom ();   # OS CSPRNG for API bearer tokens (no rand())

# Resolve the default model for the AI Focus-Tune picker from the SAME shared
# catalog every other AI surface uses (ModelCatalog::default_for) — NEVER a
# hardcoded slug. Returns "provider|model" (e.g. "openrouter|...:free"). If the
# catalog is empty there is genuinely no dynamic default, so we return '' (the
# caller must then fall back to a real listed model, not invent one).
sub _focus_default_model {
    my ($c) = @_;
    my $def = eval { Comserv::Util::ModelCatalog->default_for($c, page => 'chat') };
    return $def if $def && $def =~ /\|/;
    my $cat = eval { Comserv::Util::ModelCatalog->catalog($c) } || [];
    return $cat->[0]{value} if @$cat && $cat->[0]{value};
    return '';
}

# Live external (Grok/xAI, OpenRouter, ...) model list for the AI Focus-Tune
# picker. Pulled from Model::AI2::Router::get_available_models — the SAME source
# the chat dropdown and ModelCatalog use — which performs a real list_models()
# call against each provider's API. This is the dynamic list: it reflects what
# the provider actually offers for the configured key, NOT a stale DB snapshot
# in UserApiKeys.metadata.available_models. No hardcoded fallback is added.
sub _focus_external_models {
    my ($c) = @_;
    my @out;
    eval {
        my $router = $c->model('AI2::Router');
        my $all    = $router->get_available_models($c);
        return unless $all && ref($all) eq 'ARRAY';
        for my $m (@$all) {
            next unless $m && ref($m) eq 'HASH';
            my $prov = $m->{provider} // '';
            next if $prov eq 'ollama';                 # Ollama handled separately
            next if $m->{disabled} || $m->{needs_key}; # skip unconfigured stubs
            my $name = $m->{name} // $m->{id} // '';
            next unless $name;

            # Carry real cost through so the picker can show "$X/$Y per 1M"
            # instead of guessing. price_known == 0 means the provider published
            # no price (x.AI /v1/models) — the client must render that as
            # "cost not published", never as "free".
            my $known = $m->{price_known};
            $known = ( defined $m->{price_prompt} || defined $m->{price_completion}
                       || ($m->{pricing} && %{$m->{pricing}}) ) ? 1 : 0
                unless defined $known;

            push @out, {
                name             => $name,
                provider         => $prov,
                label            => $m->{label} // $name,
                price_prompt     => $m->{price_prompt},
                price_completion => $m->{price_completion},
                price_known      => $known ? 1 : 0,
                price_tier       => Comserv::Util::ModelCatalog->_price_tier($m),
            };
        }
    };
    if ($@) {
        Comserv::Util::Logging->instance->log_with_details(
            $c, 'warn', __FILE__, __LINE__, 'api_focus',
            "Live external model list failed: $@");
    }
    return @out;
}

BEGIN { extends 'Catalyst::Controller'; }

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

sub _check_admin {
    my ($self, $c) = @_;

    unless ($c->session->{username} && $c->session->{user_id}) {
        $c->res->status(401);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error => 'Not authenticated. Please log in first.',
            code => 'not_authenticated'
        }));
        $c->detach();
    }

    unless ($c->stash->{is_admin}) {
        $c->res->status(403);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error => 'Admin role required.',
            code => 'insufficient_permissions'
        }));
        $c->detach();
    }
}

=head2 api_generate_token

POST /api/generate-token - Generate a new API token for authenticated user

Requires: User logged in with admin role
Body (optional): { token_name, expires_in_days }

Returns: { success, token, message }
Note: Token is only returned once - store it securely!
=cut

sub api_generate_token :Local :Args(0) {
    my ($self, $c) = @_;
    
    $self->_check_admin($c);
    
    my $params;
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw_body = do { local $/; <$body> };
                $params = decode_json($raw_body);
            } else {
                $params = decode_json($body);
            }
        }
    };
    if ($@) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error => "Invalid JSON: $@",
            code => 'json_parse_error'
        }));
        $c->detach();
    }
    
    my $token_name = $params->{token_name} || 'API Token ' . Comserv::Util::AppTime->today_utc_ymd;
    my $expires_in_days = $params->{expires_in_days};
    
    my $schema = $c->model('DBEncy');
    my $username = $c->session->{username};
    
    my $user = $schema->resultset('User')->search({
        username => $username
    })->first;
    
    unless ($user) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error => 'Current user not found in database',
            code => 'user_not_found'
        }));
        $c->detach();
    }
    
    my $token = _generate_random_token();
    my $token_hash = sha256_hex($token);
    
    my $expires_at;
    if ($expires_in_days && $expires_in_days =~ /^\d+$/) {
        my $dt = Comserv::Util::AppTime->now_dt->add(days => $expires_in_days);
        $expires_at = $dt;
    }
    
    my $api_token = $schema->resultset('ApiToken')->create({
        user_id => $user->id,
        token_hash => $token_hash,
        token_name => $token_name,
        is_active => 1,
        created_at => Comserv::Util::AppTime->now_dt,
        expires_at => $expires_at,
    });
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_generate_token',
        "API token generated for user: $username, token_id: $api_token->id");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        message => 'API token generated successfully',
        token => $token,
        token_id => $api_token->id,
        token_name => $token_name,
        expires_at => $expires_at ? $expires_at->iso8601 : undef,
        warning => 'Store this token securely. It will not be displayed again.'
    }));
    $c->detach();
}

=head2 api_list_tokens

GET /api/tokens - List all API tokens for authenticated user

Requires: User logged in with admin role

Returns: { success, tokens: [ { id, token_name, created_at, expires_at, is_active, last_used_at } ] }
=cut

sub api_list_tokens :Local :Args(0) {
    my ($self, $c) = @_;
    
    $self->_check_admin($c);
    
    my $schema = $c->model('DBEncy');
    my $username = $c->session->{username};
    
    my $user = $schema->resultset('User')->search({
        username => $username
    })->first;
    
    unless ($user) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error => 'Current user not found in database',
            code => 'user_not_found'
        }));
        $c->detach();
    }
    
    my @tokens = $schema->resultset('ApiToken')->search({
        user_id => $user->id
    })->all;
    
    my @token_list = map {
        {
            id => $_->id,
            token_name => $_->token_name,
            is_active => $_->is_active,
            created_at => $_->created_at ? $_->created_at->iso8601 : undef,
            expires_at => $_->expires_at ? $_->expires_at->iso8601 : undef,
            last_used_at => $_->last_used_at ? $_->last_used_at->iso8601 : undef,
            revoked_at => $_->revoked_at ? $_->revoked_at->iso8601 : undef,
        }
    } @tokens;
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        tokens => \@token_list
    }));
    $c->detach();
}

=head2 api_revoke_token

DELETE /api/tokens/:token_id - Revoke an API token

Requires: User logged in with admin role
Token ownership verified (user can only revoke own tokens)

Returns: { success, message }
=cut

sub api_revoke_token :Local :Args(1) {
    my ($self, $c, $token_id) = @_;
    
    $self->_check_admin($c);
    
    my $schema = $c->model('DBEncy');
    my $username = $c->session->{username};
    
    my $user = $schema->resultset('User')->search({
        username => $username
    })->first;
    
    unless ($user) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error => 'Current user not found in database',
            code => 'user_not_found'
        }));
        $c->detach();
    }
    
    my $api_token = ($token_id && $token_id =~ /^\d+$/)
        ? $schema->resultset('ApiToken')->find($token_id) : undef;

    # Own token: always. Another user's token: only when that user is a bot-eligible
    # (non-admin, developer/devops/editor-only) account; never another admin's token.
    my $owner_name = $username;
    if ($api_token && $api_token->user_id != $user->id) {
        my $owner = eval { $api_token->user };
        unless ($owner && _api_is_bot_user($owner)) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_revoke_token',
                "Refused: admin=$username tried to revoke token_id=$token_id owned by a non-bot account");
            $api_token = undef;
        }
        else {
            $owner_name = $owner->username;
        }
    }

    unless ($api_token) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error => 'Token not found, or it belongs to an account that is not a bot account',
            code => 'token_not_found'
        }));
        $c->detach();
    }
    
    $api_token->update({
        is_active => 0,
        revoked_at => Comserv::Util::AppTime->now_dt
    });
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_revoke_token',
        "API token revoked: by=$username, owner=$owner_name, token_id=$token_id");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        message => 'API token revoked successfully'
    }));
    $c->detach();
}

=head2 api_list_todos

GET /api/todos - List all todos (Bypass keyword/token for local/workstation.local)

Returns: { success, todos: [ { ... } ] }
=cut

sub api_list_todos :Path('todos') :Args(0) {
    my ($self, $c) = @_;
    
    # Check if request is from localhost or workstation.local
    my $address = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    
    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({
                success => 0,
                error => $validation->{error} || 'Authentication required',
                code => $validation->{code} || 'unauthorized'
            }));
            $c->detach();
        }
    }
    
    my $schema = $c->model('DBEncy');

    # Honor query parameters so callers can actually search/filter.
    # Mirrors the web /todo action's subject/description/comments LIKE logic.
    my $search_term     = $c->request->query_parameters->{search}     || '';
    my $project_id      = $c->request->query_parameters->{project_id} || '';
    my $status_filter   = $c->request->query_parameters->{status}    || '';
    my $sitename_filter = $c->request->query_parameters->{sitename}  || '';

    my $cond = {};
    if ($sitename_filter) {
        $cond->{sitename} = $sitename_filter;
    }
    if ($status_filter ne '') {
        $cond->{status} = $status_filter;
    }
    if ($project_id ne '') {
        $cond->{project_id} = $project_id;
    }
    if ($search_term) {
        # Per-word OR matching: a row matches if ANY query word appears in ANY
        # of the searchable fields. Relevance ranking (below) then orders by how
        # many distinct words matched, so "git worktree" floats rows with both up.
        my @words = grep { length } split(/\s+/, $search_term);
        my @field_or;
        for my $w (@words) {
            push @field_or, (
                { subject     => { 'like', "%$w%" } },
                { description => { 'like', "%$w%" } },
                { comments    => { 'like', "%$w%" } },
            );
            # Numeric word (optionally "#2520") also matches the todo id.
            if ($w =~ /^#?(\d+)$/) {
                push @field_or, { record_id => $1 };
            }
        }
        $cond->{'-or'} = \@field_or if @field_or;
    }

    my @todos = $schema->resultset('Todo')->search($cond);

    # Relevance ranking: when a search term is present, order results by the
    # number of DISTINCT matched query words across subject/description/comments
    # (desc) so the strongest hits surface first and low-relevance noise sinks.
    my @todo_list;
    if ($search_term) {
        my @qwords = grep { length } split(/\s+/, lc($search_term));
        my @scored;
        for my $t (@todos) {
            my %cols = $t->get_columns;
            my $hay = lc(join(' ', $cols{subject} // '', $cols{description} // '', $cols{comments} // ''));
            my $score = 0;
            my %seen;
            for my $w (@qwords) {
                next if $seen{$w}++;
                $score++ if index($hay, $w) >= 0;
            }
            push @scored, { row => \%cols, score => $score };
        }
        @scored = sort { $b->{score} <=> $a->{score} || $a->{row}{record_id} <=> $b->{row}{record_id} } @scored;
        @todo_list = map { $_->{row} } @scored;
    } else {
        @todo_list = map { { $_->get_columns } } @todos;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_list_todos',
        "Todos listed via API (Local: $is_local)" . ($search_term ? " search='$search_term'" : '') .
        " -> " . scalar(@todo_list) . " rows");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        count => scalar(@todo_list),
        todos => \@todo_list
    }));
    $c->detach();
}

=head2 api_todo_create

POST /api/todo/create - Create a new todo (Bypass keyword/token for local/workstation.local)

Required JSON fields: subject, start_date, due_date, priority, status
Optional JSON fields: description, project_id, project_code, assigned_to, developer

Optional columns honoured at create time (previously silently ignored, which
forced a create-then-update workaround):
    reporter owner is_blocking blocked_by_todo_id parent_id sort_order
    todo_type billable estimated_man_hours comments company_code
    time_of_day scheduled_date scheduled_start scheduled_end
    plan_id point_rate role_category is_fixed is_recurring

Set is_blocking => 1 on anything urgent: Util::TodoRanking dampens a
priority-1 todo to 5 unless is_blocking is set (or the text matches outage
keywords), so a bare P1 will not surface in the Focus Queue.

Returns: { success, message, todo_id, todo: { ... } }
=cut

sub api_todo_create :Path('todo/create') :Args(0) {
    my ($self, $c) = @_;
    
    # Check if request is from localhost or workstation.local
    # Identity first (session / Bearer token); LAN bypass only per _api_lan_bypass_mode().
    my $gate = $self->_api_gate($c, module => 'todo', action => 'create', defer_site => 1) or return;

    my $params;
    eval {
        # Using decode_json directly here
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw_body = do { local $/; <$body> };
                $params = decode_json($raw_body);
            } else {
                $params = decode_json($body);
            }
        }
    };
    if ($@) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Invalid JSON: $@", code => 'json_parse_error' }));
        $c->detach();
    }
    
    my $schema = $c->model('DBEncy');
    my $current_user = $gate->{lan} ? ($c->session->{username} || 'system') : $gate->{username};
    
    my @required = qw(subject start_date due_date priority status);
    my @missing = grep { !defined $params->{$_} || $params->{$_} eq '' } @required;
    if (@missing) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Missing required fields: " . join(', ', @missing), code => 'validation_error' }));
        $c->detach();
    }
    
    my $start_date = $params->{start_date};
    my $due_date = $params->{due_date};
    if ($start_date gt $due_date) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Start date cannot be after due date", code => 'date_validation_error' }));
        $c->detach();
    }
    
    my $project_id = $params->{project_id} || 1;
    my $project;
    eval {
        $project = $schema->resultset('Project')->find($project_id);
        die "Project $project_id not found" unless $project;
    };
    if ($@) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Invalid project_id: $@", code => 'invalid_project' }));
        $c->detach();
    }

    # recurrence_rule / creator_timezone are validated before anything is written.
    for my $err (_api_validate_recurrence($params)) {
        $self->_json_error($c, 400, $err, 'validation_error');
    }

    my $sitename = $self->_sitename_for_write($c, $params, $project, $gate, module => 'todo', action => 'create');

    # Identity columns come from the authenticated caller, never the body.
    delete @{$params}{qw(user_id username_of_poster group_of_poster)} if ref $params eq 'HASH';

    my $poster_user_id;
    if (!$gate->{lan} && $gate->{user_id}) {
        $poster_user_id = $gate->{user_id};
    } else {
        my $poster_name = $params->{assigned_to} || $params->{developer} || $current_user;
        my $poster_row = $schema->resultset('User')->search(
            { username => $poster_name },
            { rows => 1 }
        )->single;
        $poster_user_id = $poster_row ? $poster_row->id : undef;
    }

    # user_id is NOT NULL and carries an FK to users.id, so it must resolve to a real
    # user. Fall back to the session user, then fail with a clear validation error
    # rather than letting the INSERT die with a raw DBI/FK exception.
    $poster_user_id = $c->session->{user_id} unless defined $poster_user_id;
    unless ($poster_user_id
        && $schema->resultset('User')->find($poster_user_id)) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => 0,
            error   => 'Could not resolve a valid user for this todo. Pass "developer" '
                     . 'or "assigned_to" matching an existing username.',
            code    => 'invalid_user',
        }));
        $c->detach();
    }

    # Optional columns a caller may set at create time.
    #
    # Historically these were silently dropped: the INSERT below listed only a
    # fixed set, so passing reporter / owner / is_blocking appeared to succeed
    # but stored nothing — callers had to create-then-update as a workaround.
    # Now they are honoured when present. Only real Todo columns are accepted
    # (whitelist), and anything not supplied keeps its documented default.
    #
    # Note is_blocking matters for ranking: Util::TodoRanking dampens a
    # priority-1 todo to 5 unless is_blocking is set, so a P1 created without
    # it is invisible in the Focus Queue.
    my %OPTIONAL_CREATE_COLUMNS = map { $_ => 1 } qw(
        reporter owner is_blocking blocked_by_todo_id parent_id
        sort_order todo_type billable estimated_man_hours comments
        company_code time_of_day scheduled_date scheduled_start scheduled_end
        plan_id point_rate role_category is_fixed is_recurring
        recurrence_rule creator_timezone
    );

    my %create = (
        subject => $params->{subject},
        description => $params->{description} || '',
        project_id => $project_id,
        start_date => $start_date,
        due_date => $due_date,
        priority => $params->{priority},
        status => $params->{status},
        developer => $params->{assigned_to} || $params->{developer} || $current_user,
        sitename => $sitename,
        date_time_posted => Comserv::Util::AppTime->now_utc,
        username_of_poster => $current_user,
        last_mod_by => $current_user,
        last_mod_date => Comserv::Util::AppTime->today_ymd_for($c),
        parent_todo => '',
        estimated_man_hours => 0,
        accumulative_time => '00:00:00',
        group_of_poster => $self->_api_poster_group($c, $gate, $sitename),
        project_code => $params->{project_code} || 'system',
        share => 0,
        user_id => $poster_user_id,
    );

    # Copy through any optional column the caller actually supplied.
    for my $col (keys %OPTIONAL_CREATE_COLUMNS) {
        next unless exists $params->{$col} && defined $params->{$col};
        $create{$col} = $params->{$col};
    }

    my $todo = $schema->resultset('Todo')->create(\%create);
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_create',
        "Todo created via API: ID=" . $todo->id . ", Subject=" . $params->{subject}
        . " by $current_user (" . _api_via_note($gate, $params->{actor} // $params->{username}) . ")");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        message => 'Todo created successfully',
        todo_id => $todo->id,
        todo => $self->_todo_to_hash($todo)
    }));
    $c->detach();
}

# Thin AI/local aliases. DB writes stay in Controller::Inventory.
# Phone app logs in through /user/do_login and sends that session cookie.
# Accept the same admin session the web Inventory gate uses. Do not widen
# the other API endpoints that still call _api_authenticate directly.
sub _session_is_admin {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} // [];
    my $is_admin = 0;
    if (ref($roles) eq 'ARRAY') {
        $is_admin = grep { lc($_) eq 'admin' } @$roles;
    } elsif (!ref($roles) && $roles) {
        $is_admin = ($roles =~ /\badmin\b/i) ? 1 : 0;
    }
    $is_admin ||= 1 if ($c->session->{username} // '') eq 'Shanta';
    return $is_admin ? 1 : 0;
}

sub _api_authenticate_inventory {
    my ($self, $c) = @_;
    return undef if $self->_session_is_admin($c);
    return $self->_api_authenticate($c);
}

sub api_inventory_items :Path('inventory/items') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_items($c);
}

sub api_inventory_item_create :Path('inventory/item/create') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_item_create($c);
}

sub api_inventory_item_update :Path('inventory/item/update') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_item_update($c);
}

# GET /api/app/context — everything the Android app needs to know about where it
# is: the site this domain + login resolves to, the sites the user may use, and
# who they are. The phone must never guess a site: a guessed site shows another
# site's supplier list and files items in the wrong place.
# List-form git. No shell. Empty string if git is missing or the path is refused.
sub _git_line {
    my ($root, @args) = @_;
    return '' unless defined $root && $root =~ m{^/[\w./-]+$} && -d $root;
    my $pid = open(my $fh, '-|', 'git', '-C', $root, @args);
    return '' unless $pid;
    my $line = <$fh> // '';
    close $fh;
    chomp $line;
    return $line;
}

# Same identity the web debug bar prints (pagetop.tt / Root::auto): the checkout
# this process is running, not the primary tree and not a baked "main" stamp.
# The phone's ping badge and /api/app/version serverInfo must show that too.
sub _app_live_identity {
    my ($c) = @_;
    my $home = eval { $c->config->{home} } // '';
    my $git_root = '';
    if ($home && -e "$home/../.git") {
        $git_root = "$home/..";
    } elsif ($home && -e "$home/.git") {
        $git_root = $home;
    }
    my $branch = $git_root ? _git_line($git_root, 'rev-parse', '--abbrev-ref', 'HEAD') : '';
    my $commit = $git_root ? _git_line($git_root, 'rev-parse', '--short', 'HEAD') : '';
    my $workflow = eval {
        require Comserv::Util::SystemInfo;
        Comserv::Util::SystemInfo->get_app_workflow($home);
    } || $branch || 'main';
    $branch = $workflow if $branch eq '';
    my $label = ($commit ne '') ? "$branch\@$commit" : $branch;
    return {
        branch   => $branch,
        commit   => $commit,
        workflow => $workflow,
        label    => $label,
    };
}

# Which server is answering? Deliberately unauthenticated and data-free: the
# phone must be able to show "dev :3001 main c17663f" (or "production, old
# build") before anything else works — that is what makes a change testable.
# Git comes from the running checkout, the same source as the web debug bar.
sub api_app_ping :Path('app/ping') :Args(0) {
    my ($self, $c) = @_;
    my $id   = _app_live_identity($c);
    my $port = $c->req->uri->port || '';
    my $env  = $port eq '5000' ? 'production'
             : $port eq '3001' ? 'dev'
             : ($id->{workflow} || "port_$port");

    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success  => 1,
        service  => 'comserv2',
        port     => "$port",
        host     => scalar($c->req->uri->host // ''),
        env      => $env,
        workflow => $id->{workflow},
        git      => { branch => $id->{branch}, commit => $id->{commit} },
        pid      => $$,
        time     => scalar(localtime),
    }));
    $c->detach;
}

sub api_app_context :Path('app/context') :Args(0) {
    my ($self, $c) = @_;
    require JSON;
    require Comserv::Util::AppSessionAuth;

    # Cookie session (comserv_session / comserv_session_<port>) or Bearer.
    # No LAN bypass: an unauthenticated caller must get 401 {success:0, code}.
    my $id = Comserv::Util::AppSessionAuth->identify($c);
    unless ($id && $id->{ok}) {
        Comserv::Util::AppSessionAuth->reject($c, $id);
    }

    my $username = $id->{username} || '';
    my $inv      = $c->controller('Inventory');
    my ($sites, $current) = $inv->_app_site_names($c);

    # A shared host name that resolves to no site: use the identity's site,
    # then the user's own site, rather than any hardcoded default.
    $current = $id->{sitename} if (!defined $current || !length $current) && $id->{sitename};
    $current = $sites->[0] // '' unless defined $current && length $current;

    my ($item_count, $supplier_count) = (0, 0);
    eval {
        my $schema = $inv->_schema($c);
        $item_count = $schema->resultset('Accounting::InventoryItem')
            ->search({ sitename => $current, status => 'active' })->count if length $current;
        $supplier_count = $schema->resultset('Accounting::InventorySupplier')
            ->search({ sitename => $current, status => 'active' })->count if length $current;
    };

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_app_context',
        "context user=" . ($username || '?') . " site=" . ($current || '?')
        . " domain=" . ($c->req->uri->host // '?')
        . " uid=" . ($c->session->{user_id} // '-')
        . " cookie=" . ((defined $c->req->header('Cookie') && length $c->req->header('Cookie')) ? 'present' : 'NONE')
        . " ua=" . substr($c->req->header('User-Agent') // '-', 0, 24)
        . " app=" . ($c->req->header('X-App-Version') // '-'));

    $c->res->content_type('application/json');
    $c->res->body(JSON::encode_json({
        success        => 1,
        username       => $username,
        user           => $username,
        sitename       => $current,
        roles          => $id->{roles} || [],
        authenticated  => 1,
        domain         => scalar($c->req->uri->host // ''),
        sites          => $sites,
        item_count     => $item_count,
        supplier_count => $supplier_count,
    }));
    $c->detach;
}

sub api_inventory_item_find :Path('inventory/item/find') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_item_find($c);
}

sub api_inventory_sites :Path('inventory/sites') :Args(0) {
    my ($self, $c) = @_;
    # Deliberately not auth-gated: this returns site NAMES only (no inventory
    # data) and the app needs it to offer the picker before a session is sorted.
    # Gating it is why the picker came up empty on the phone.
    $c->controller('Inventory')->api_sites($c);
}

sub api_inventory_suppliers :Path('inventory/suppliers') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_suppliers($c);
}

sub api_inventory_supplier_create :Path('inventory/supplier/create') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_supplier_create($c);
}

sub api_inventory_bom_add :Path('inventory/bom/add') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_bom_add($c);
}

sub api_inventory_bom :Path('inventory/bom') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_bom($c);
}

sub api_inventory_stock :Path('inventory/stock') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory')->api_stock($c);
}

sub api_inventory_need :Path('inventory/need') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory::PurchaseOrder')->api_need($c);
}

# GET /api/inventory/locations — thin wrapper so the app has one documented
# route next to the other /api/inventory/* calls it already uses.
sub api_inventory_locations :Path('inventory/locations') :Args(0) {
    my ($self, $c) = @_;
    # _api_authenticate* answers the 401 itself and returns undef when it denies,
    # so the result has to gate the call: running api_locations anyway would
    # answer a denied request with data.
    my $user = $self->_api_authenticate_inventory($c);
    return if !defined $user && ($c->res->status || 200) != 200;
    return $c->controller('Inventory')->api_locations($c);
}

# GET  /api/app/consignment/count?location_id=N
# POST /api/app/consignment/count  {location_id, count_id, counts:{colour:n}, confirm, apply}
# The colours are the container's, not whatever a photo reader saw.
sub api_app_consignment_count :Path('app/consignment/count') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    require Comserv::Util::ConsignmentCountRun;
    my $run = Comserv::Util::ConsignmentCountRun->new(
        root => eval { $c->path_to->stringify } || '.',
    );
    my $method = uc($c->req->method || '');
    if ($method eq 'GET') {
        my $r = $run->sheet_for_location($c,
            sitename => $site, location_id => scalar $c->req->param('location_id'));
        unless ($r->{ok}) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
                'api_app_consignment_count', $r->{error} || 'no sheet');
            return $self->_json_error($c, 404, $r->{error} || 'Not a consignment container', 'not_consignment');
        }
        delete $r->{ok};
        return $self->_json_ok($c, $r);
    }
    unless ($method eq 'POST') {
        return $self->_json_error($c, 405, 'GET or POST required', 'method_not_allowed');
    }
    my $p = $self->_api_read_json($c);
    $p = {} unless ref $p eq 'HASH';
    my $r = $run->save_app_counts($c,
        sitename    => $site,
        location_id => $p->{location_id},
        count_id    => $p->{count_id},
        counts      => $p->{counts},
        apply       => $p->{apply} ? 1 : 0,
        confirm     => $p->{confirm} ? 1 : 0,
    );
    unless ($r->{ok}) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__,
            'api_app_consignment_count', $r->{error} || 'rejected');
        return $self->_json_error($c, 400, $r->{error} || 'Could not save the count', 'count_rejected');
    }
    delete $r->{ok};
    return $self->_json_ok($c, $r);
}

sub api_inventory_po_create :Path('inventory/po/create') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory::PurchaseOrder')->api_po_create($c);
}

sub api_inventory_po_receive :Path('inventory/po/receive') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory::PurchaseOrder')->api_po_receive($c);
}

sub api_inventory_draft_from_mail :Path('inventory/invoice/draft_from_mail') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory::PurchaseOrder')->api_draft_from_mail($c);
}

sub api_inventory_stock_reserve :Path('inventory/stock/reserve') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory::PurchaseOrder')->api_stock_reserve($c);
}

sub api_inventory_stock_unreserve :Path('inventory/stock/unreserve') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_authenticate_inventory($c);
    $c->controller('Inventory::PurchaseOrder')->api_stock_unreserve($c);
}

# Session gate for the phone barcode routes. Existing inventory aliases keep
# the LAN bypass. App-context work can later point this at ModuleAccess.
# Inventory permission used by the phone gate below and by Chat-with-AI's
# photo/barcode intent (Model::AI2::PhotoIntent), so both decide the same way.
sub inventory_allowed {
    my ($self, $c) = @_;
    my $allowed = $self->_session_is_admin($c);
    if (eval { require Comserv::Util::ModuleAccess; 1 }) {
        my $mod = 'Comserv::Util::ModuleAccess';
        if ($mod->can('inventory_access')) {
            $allowed = $mod->inventory_access($c) ? 1 : 0;
        } elsif ($mod->can('allows')) {
            $allowed = $mod->allows($c, 'inventory') ? 1 : 0;
        } elsif ($mod->can('can_access')) {
            $allowed = $mod->can_access($c, 'inventory') ? 1 : 0;
        }
    }
    return $allowed ? 1 : 0;
}

sub _api_inventory_session_gate {
    my ($self, $c) = @_;
    my $uid = eval { $c->session->{user_id} };
    unless (defined $uid && $uid ne '' && $uid) {
        $self->_json_error($c, 401, 'Not authenticated. Please log in first.', 'not_authenticated');
        return;
    }

    my $hdr = eval { $c->req->header('X-Sitename') };
    my $sent = defined $hdr && $hdr =~ /\S/;
    my $resolved;
    if ($sent) {
        my $clean = $hdr;
        $clean =~ s/[^a-zA-Z0-9._-]//g;
        if (length $clean) {
            my $site_model = eval { $c->model('Site') };
            if ($site_model && $site_model->can('get_site_details_by_name')) {
                my $row = eval { $site_model->get_site_details_by_name($c, $clean) };
                $resolved = $clean if $row;
            } elsif (($c->stash->{SiteName} // '') eq $clean) {
                $resolved = $clean;
            }
        }
        unless ($resolved) {
            $self->_json_error($c, 400, 'Unknown site.', 'unknown_site');
            return;
        }
    } else {
        $resolved = $c->stash->{SiteName} || $c->session->{SiteName};
        unless ($resolved) {
            my $root = eval { $c->controller('Root') };
            if ($root && $root->can('fetch_and_set')) {
                eval { $root->fetch_and_set($c, 'SiteName') };
                if ($@) {
                    $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
                        '_api_inventory_session_gate', "fetch_and_set failed: $@");
                }
                $resolved = $c->stash->{SiteName};
            }
        }
        unless ($resolved) {
            $self->_json_error($c, 400, 'Unknown site.', 'unknown_site');
            return;
        }
    }
    $c->stash->{SiteName} = $resolved;
    $c->session->{SiteName} = $resolved;

    unless ($self->inventory_allowed($c)) {
        $self->_json_error($c, 403, 'Forbidden.', 'forbidden');
        return;
    }
    return $resolved;
}

sub _api_read_json {
    my ($self, $c) = @_;
    my $body = eval { $c->request->body };
    return {} unless $body;
    my $raw = '';
    my $p;
    eval {
        if (ref($body) && $body->can('seek')) {
            seek($body, 0, 0);
            $raw = do { local $/; <$body> };
        } else {
            $raw = "$body";
        }
        $p = (defined $raw && $raw =~ /\S/) ? decode_json($raw) : {};
    };
    if ($@ || (defined $raw && $raw =~ /\S/ && ref $p ne 'HASH')) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_read_json',
            "JSON parse failed: $@");
        $self->_json_error($c, 400, 'Invalid JSON.', 'json_parse_error');
        return;
    }
    return $p || {};
}

sub api_inventory_item_by_barcode :Path('inventory/item/by_barcode') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $inv = eval { $c->controller('Inventory') };
    unless ($inv) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_inventory_item_by_barcode',
            'Inventory controller missing');
        $self->_json_error($c, 500, 'Inventory controller missing.', 'server_error');
        return;
    }
    require Comserv::Util::InventoryBarcode;
    my $r = Comserv::Util::InventoryBarcode->by_barcode(
        $c, $site, $inv, $c->req->params->{barcode}, $c->req->params->{barcode_type});
    $self->_json_ok($c, $r);
}

sub api_inventory_product_lookup :Path('inventory/product_lookup') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $barcode = $c->req->params->{barcode};
    unless (defined $barcode && $barcode =~ /\S/) {
        $self->_json_error($c, 400, 'barcode is required', 'barcode_required');
        return;
    }
    require Comserv::Util::ProductLookup;
    my $r = Comserv::Util::ProductLookup->lookup($c,
        barcode  => $barcode,
        save     => $c->req->params->{save} ? 1 : 0,
        sitename => $site,
    );
    $self->_json_ok($c, $r);
}

sub api_inventory_item_ency_links :Path('inventory/item/ency_links') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    require Comserv::Util::InventoryBarcode;
    my $method = uc($c->req->method || 'GET');
    my $r;
    if ($method eq 'GET') {
        $r = Comserv::Util::InventoryBarcode->ency_links($c, $site, $c->req->params->{item_id});
    } elsif ($method eq 'POST') {
        my $p = $self->_api_read_json($c) or return;
        $r = Comserv::Util::InventoryBarcode->ency_links_update($c, $site, $p);
    } else {
        $self->_json_error($c, 405, 'GET or POST required', 'method_not_allowed');
        return;
    }
    unless ($r && $r->{ok}) {
        $self->_json_error($c, ($r->{status} || 400), ($r->{error} || 'Request failed'), ($r->{code} || 'bad_request'));
        return;
    }
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

sub api_inventory_photo_upload :Path('inventory/photo/upload') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    unless (uc($c->req->method || '') eq 'POST') {
        $self->_json_error($c, 405, 'POST required', 'method_not_allowed');
        return;
    }
    my $item_id = $c->req->param('item_id');
    $item_id = $c->req->params->{item_id} unless defined $item_id;
    my $upload = eval { $c->req->upload('photo') };
    require Comserv::Util::ItemImage;
    my $r = Comserv::Util::ItemImage->save($c, $upload, $site, $item_id);
    unless ($r && $r->{ok}) {
        $self->_json_error($c, ($r->{status} || 400), ($r->{error} || 'Upload failed'), ($r->{code} || 'bad_request'));
        return;
    }
    $self->_json_ok($c, {
        item_id      => $r->{item_id},
        image_path   => $r->{image_path},
        # The Android client originally read "path". Keep both names.
        path         => $r->{image_path},
        bytes        => $r->{bytes},
        content_type => $r->{content_type},
    });
}

# ---------------------------------------------------------------------------
# Shared photo / barcode reader. ONE code path for the Android app, the web
# inventory pages and Chat-with-AI (Model::AI2::PhotoIntent calls the same
# Comserv::Util::Inventory::PhotoRead subs). Only the view differs.
#   POST /api/app/photo/read           multipart photo, mode=items|invoice [, location_id] -> 202
#   GET  /api/app/photo/read/<id>      the read, matched lines, totals, supplier
#   POST /api/app/photo/reparse        {read_id, raw_text}
#   POST /api/app/photo/confirm        {read_id, lines, create_invoice, supplier_id|supplier_create, ...}
#   POST /api/app/photo/rerun          {read_id [, sitename (admin)]}  -> 202
#   POST /api/app/photo/cancel         {read_id [, sitename (admin)]}  stop a reading job
#   POST /api/app/photo/delete         {read_id [, sitename (admin)]}
#   GET  /api/app/photo/reads          admin only
#   POST /api/app/photo/scan           {barcode?, description?}
#   POST /api/app/photo/scan/apply     {item_id | create, action, qty, location_id, to_location_id, ...}
# Session only (_api_inventory_session_gate); the site comes from that gate.
# ---------------------------------------------------------------------------

sub _photo_reader {
    my ($self, $c) = @_;
    require Comserv::Util::Inventory::PhotoRead;
    my $root = eval { $c->config->{home} } || eval { $c->path_to()->stringify } || '.';
    return Comserv::Util::Inventory::PhotoRead->new(root => $root);
}

sub _photo_fail {
    my ($self, $c, $r) = @_;
    $self->_json_error($c, ($r->{status} || 400), ($r->{error} || 'Request failed'), ($r->{code} || 'bad_request'));
}

sub _photo_post_json {
    my ($self, $c) = @_;
    unless (uc($c->req->method || '') eq 'POST') {
        $self->_json_error($c, 405, 'POST required', 'method_not_allowed');
        return;
    }
    my $p = $self->_api_read_json($c);
    return ref $p eq 'HASH' ? $p : {};
}

sub _json_202 {
    my ($self, $c, $payload) = @_;
    $c->res->status(202);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ success => 1, %{ $payload || {} } }));
    $c->detach();
}

# Admins may act on another site's read from the photo_reads list.
sub _photo_target_site {
    my ($self, $c, $site, $p) = @_;
    my $admin = $self->_session_is_admin($c);
    my $want = ref $p eq 'HASH' ? $p->{sitename} : undef;
    return ($admin && defined $want && $want =~ /\S/) ? ($want, 1) : ($site, $admin);
}

sub api_app_photo_read :Path('app/photo/read') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    unless (uc($c->req->method || '') eq 'POST') {
        $self->_json_error($c, 405, 'POST required', 'method_not_allowed');
        return;
    }
    my $upload = eval { $c->req->upload('photo') };
    unless ($upload && $upload->tempname) {
        $self->_json_error($c, 400, 'No photo supplied.', 'no_photo');
        return;
    }
    my $pr = $self->_photo_reader($c);
    my $r  = $pr->queue($c,
        sitename    => $site,
        user_id     => $c->session->{user_id},
        username    => $c->session->{username},
        mode        => scalar($c->req->param('mode')),
        location_id => scalar($c->req->param('location_id')),
        image_path  => $upload->tempname,
        mime        => ($upload->type || 'image/jpeg'),
    );
    return $self->_photo_fail($c, $r) unless $r->{ok};
    $pr->spawn_worker($c, $site, $r->{read_id});
    $self->_json_202($c, { read_id => $r->{read_id}, status => $r->{status} });
}

sub api_app_photo_read_get :Path('app/photo/read') :Args(1) {
    my ($self, $c, $read_id) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my ($tsite, $admin) = $self->_photo_target_site($c, $site, { sitename => scalar $c->req->param('sitename') });
    my $schema = eval { $c->model('DBEncy') };
    my $r = $self->_photo_reader($c)->view($c, $schema,
        sitename => $tsite, user_id => $c->session->{user_id}, read_id => $read_id, is_admin => $admin);
    return $self->_photo_fail($c, $r) unless $r->{ok};
    $self->_json_ok($c, $r->{read});
}

sub api_app_photo_reparse :Path('app/photo/reparse') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my $r = $self->_photo_reader($c)->reparse($c,
        sitename => $site, user_id => $c->session->{user_id}, read_id => $p->{read_id}, raw_text => $p->{raw_text});
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

sub api_app_photo_confirm :Path('app/photo/confirm') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my $schema = eval { $c->model('DBEncy') };
    unless ($schema) {
        $self->_json_error($c, 503, 'Database not available', 'db_unavailable');
        return;
    }
    my $r = $self->_photo_reader($c)->confirm($c, $schema,
        sitename => $site,
        user_id  => $c->session->{user_id},
        username => $c->session->{username},
        create_invoice => ($p->{create_invoice} ? 1 : 0),
        keep_photo     => ($p->{keep_photo} ? 1 : 0),
        map { ($_ => $p->{$_}) } qw(read_id lines supplier_id supplier_create invoice_number
                                     invoice_date tax shipping total attach_photo_index),
    );
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

sub api_app_photo_rerun :Path('app/photo/rerun') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my ($tsite, $admin) = $self->_photo_target_site($c, $site, $p);
    my $pr = $self->_photo_reader($c);
    my $r = $pr->rerun($c, sitename => $tsite, user_id => $c->session->{user_id},
        read_id => $p->{read_id}, is_admin => $admin);
    return $self->_photo_fail($c, $r) unless $r->{ok};
    $pr->spawn_worker($c, $tsite, $r->{read_id});
    $self->_json_202($c, { read_id => $r->{read_id}, status => $r->{status} });
}

sub api_app_photo_cancel :Path('app/photo/cancel') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my ($tsite, $admin) = $self->_photo_target_site($c, $site, $p);
    my $r = $self->_photo_reader($c)->cancel($c, sitename => $tsite,
        user_id => $c->session->{user_id}, read_id => $p->{read_id}, is_admin => $admin);
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

sub api_app_photo_delete :Path('app/photo/delete') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my ($tsite, $admin) = $self->_photo_target_site($c, $site, $p);
    my $r = $self->_photo_reader($c)->delete_photo($c, sitename => $tsite,
        user_id => $c->session->{user_id}, read_id => $p->{read_id}, is_admin => $admin);
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

sub api_app_photo_reads :Path('app/photo/reads') :Args(0) {
    my ($self, $c) = @_;
    $self->_api_inventory_session_gate($c) or return;
    my $r = $self->_photo_reader($c)->list_reads($c, is_admin => $self->_session_is_admin($c),
        kept_only => ($c->req->param('kept') ? 1 : 0));
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

sub api_app_photo_scan :Path('app/photo/scan') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my $schema = eval { $c->model('DBEncy') };
    my $r = $self->_photo_reader($c)->scan($c, $schema, sitename => $site,
        barcode => $p->{barcode}, description => $p->{description}, inv => eval { $c->controller('Inventory') });
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

sub api_app_photo_scan_apply :Path('app/photo/scan/apply') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my $schema = eval { $c->model('DBEncy') };
    my $r = $self->_photo_reader($c)->scan_apply($c, $schema,
        sitename => $site, user_id => $c->session->{user_id}, username => $c->session->{username},
        map { ($_ => $p->{$_}) } qw(item_id create action qty location_id to_location_id unit_cost supplier_id));
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

# One confirm for a whole container count. Same decisions as scan/apply, but
# the batch is one transaction and a line with no location uses the container
# the photo was taken of.
sub api_app_photo_count_confirm :Path('app/photo/count/confirm') :Args(0) {
    my ($self, $c) = @_;
    my $site = $self->_api_inventory_session_gate($c) or return;
    my $p = $self->_photo_post_json($c) or return;
    my $schema = eval { $c->model('DBEncy') };
    unless ($schema) {
        $self->_json_error($c, 503, 'Database not available', 'db_unavailable');
        return;
    }
    my $r = $self->_photo_reader($c)->count_confirm($c, $schema,
        sitename => $site, user_id => $c->session->{user_id}, username => $c->session->{username},
        read_id => $p->{read_id}, decisions => $p->{decisions});
    return $self->_photo_fail($c, $r) unless $r->{ok};
    delete $r->{ok};
    $self->_json_ok($c, $r);
}

=head2 api_list_documentation

GET /api/documentation - List all documentation pages (Bypass keyword/token for local/workstation.local)

Returns: { success, pages: [ { ... } ] }
=cut

sub api_list_documentation :Path('documentation') :Args(0) {
    my ($self, $c) = @_;
    
    # Check if request is from localhost or workstation.local
    my $address = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    
    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
    }
    
    my $config = Comserv::Util::DocumentationConfig->instance;
    my $pages = $config->get_pages();
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_list_documentation',
        "Documentation listed via API (Local: $is_local)");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        count => scalar(@$pages),
        pages => $pages
    }));
    $c->detach();
}

=head2 api_create_project

POST /api/project/create - Create a new project or sub-project (Bypass auth for local requests)

Body (JSON):
  name, description, start_date, end_date, status, project_code,
  project_size, estimated_man_hours, developer_name, client_name,
  sitename, comments, parent_id (optional)

Returns: { success, project_id, project }
=cut

sub api_create_project :Path('project/create') :Args(0) {
    my ($self, $c) = @_;

    my $address  = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);

    my $api_user;
    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
        my $schema = $c->model('DBEncy');
        my $api_token = $schema->resultset('ApiToken')->find($validation->{api_token_id});
        $api_user = $api_token->user if $api_token;
    }

    my $params;
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw_body = do { local $/; <$body> };
                $params = decode_json($raw_body);
            } else {
                $params = decode_json($body);
            }
        }
    };
    if ($@) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Invalid JSON: $@", code => 'json_parse_error' }));
        $c->detach();
    }

    my @required = qw(name start_date end_date status);
    my @missing  = grep { !defined $params->{$_} || $params->{$_} eq '' } @required;
    if (@missing) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => 'Missing required fields: ' . join(', ', @missing), code => 'validation_error' }));
        $c->detach();
    }

    my $current_user = $api_user ? $api_user->username : ($c->session->{username} || 'system');
    my $schema       = $c->model('DBEncy');

    my $parent_id = $params->{parent_id} || undef;
    $parent_id    = undef if defined $parent_id && $parent_id eq '';

    my $parent;
    if ($parent_id) {
        $parent = eval { $schema->resultset('Project')->find($parent_id) };
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_create_project',
            "parent_id $parent_id not found: $@") if $@;
    }
    my $sitename = $self->_sitename_for_write($c, $params, $parent);
    my $pgate = $api_user
        ? { username => $api_user->username, user_id => $api_user->id, lan => 0,
            roles => _api_roles_list($api_user->roles), via => 'token',
            token => _api_token_scope($c, $schema) }
        : { lan => 1 };
    # NOTE: a LAN caller (127.0.0.1 / ::1 / 192.168.1.x, no token) skips this check,
    # same as before; only token callers are checked here.
    $self->_api_authorize($c, $pgate, module => 'project', action => 'create', sitename => $sitename)
        unless $pgate->{lan};

    my $project;
    eval {
        $project = $schema->resultset('Project')->create({
            name                => $params->{name},
            description         => $params->{description}          || '',
            start_date          => $params->{start_date},
            end_date            => $params->{end_date},
            status              => $params->{status}               || 'Requested',
            project_code        => $params->{project_code}         || '',
            project_size        => $params->{project_size}         || 3,
            estimated_man_hours => $params->{estimated_man_hours}  || 0,
            developer_name      => $params->{developer_name}       || $current_user,
            client_name         => $params->{client_name}          || $sitename,
            sitename            => $sitename,
            comments            => $params->{comments}             || '',
            username_of_poster  => $current_user,
            group_of_poster     => $self->_api_poster_group($c, $pgate, $sitename),
            date_time_posted    => Comserv::Util::AppTime->now_utc,
            parent_id           => $parent_id,
            record_id           => 0,
        });
    };
    if ($@) {
        my $err = "$@"; $err =~ s/\s+at\s+.*//s;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_create_project', "Error: $err");
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Failed to create project: $err" }));
        $c->detach();
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_create_project',
        "Project created via API: ID=" . $project->id . ", Name=" . $project->name);

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success    => 1,
        message    => 'Project created successfully',
        project_id => $project->id,
        project    => { $project->get_columns },
    }));
    $c->detach();
}

=head2 api_list_projects

GET /api/projects - List all projects (Bypass keyword/token for local/workstation.local)

Returns: { success, projects: [ { ... } ] }
=cut

sub api_list_projects :Path('projects') :Args(0) {
    my ($self, $c) = @_;
    
    # Check if request is from localhost or workstation.local
    my $address = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    
    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
    }
    
    my $schema = $c->model('DBEncy');

    # Honor a `search` query param (name / project_code / description) so the
    # project list is actually searchable via the API.
    my $search_term = $c->request->query_parameters->{search} || '';
    my $sitename_filter = $c->request->query_parameters->{sitename} || '';

    my $cond = {};
    if ($sitename_filter) {
        $cond->{sitename} = $sitename_filter;
    }
    if ($search_term) {
        # Per-word OR matching so multi-word queries match rows containing ANY
        # of the words; relevance ranking (below) orders by how many matched.
        # Numeric tokens also match id (exact or prefix).
        my @words = grep { length } split(/\s+/, $search_term);
        my @field_or;
        for my $w (@words) {
            push @field_or, (
                { name         => { 'like', "%$w%" } },
                { project_code => { 'like', "%$w%" } },
                { description  => { 'like', "%$w%" } },
            );
            if ($w =~ /^\d+$/) {
                push @field_or, { id => $w };
                push @field_or, { id => { 'like', "$w%" } };
            }
        }
        $cond->{'-or'} = \@field_or if @field_or;
    }

    my @projects = $schema->resultset('Project')->search($cond);

    # Relevance ranking: when a search term is present, order by the number of
    # DISTINCT matched query words across name/project_code/description (desc).
    my @project_list;
    if ($search_term) {
        my @qwords = grep { length } split(/\s+/, lc($search_term));
        my @scored;
        for my $p (@projects) {
            my %cols = $p->get_columns;
            my $hay = lc(join(' ', $cols{id} // '', $cols{name} // '', $cols{project_code} // '', $cols{description} // ''));
            my $score = 0;
            my %seen;
            for my $w (@qwords) {
                next if $seen{$w}++;
                $score++ if index($hay, $w) >= 0;
            }
            push @scored, { row => \%cols, score => $score };
        }
        @scored = sort { $b->{score} <=> $a->{score} || $a->{row}{id} <=> $b->{row}{id} } @scored;
        @project_list = map { $_->{row} } @scored;
    } else {
        @project_list = map { { $_->get_columns } } @projects;
    }
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_list_projects',
        "Projects listed via API (Local: $is_local)" . ($search_term ? " search='$search_term'" : '') .
        " -> " . scalar(@project_list) . " rows");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        count => scalar(@project_list),
        projects => \@project_list
    }));
    $c->detach();
}

=head2 api_get_project

GET /api/projects/:project_id - Get one project with its associated todos

This endpoint is intentionally session-free for localhost/workstation.local, like
the list endpoints above.  It is the machine-readable equivalent of the project
details page and returns the complete direct todo collection, including done rows.
=cut

sub api_get_project :Path('projects') :Args(1) {
    my ($self, $c, $project_id) = @_;

    my $address = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1'
        || $address =~ /^192\.168\.1\./);

    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({
                success => 0,
                error => $validation->{error} || 'Authentication required',
                code => $validation->{code} || 'unauthorized'
            }));
            $c->detach();
        }
    }

    unless (defined $project_id && $project_id =~ /^\d+$/) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => 'Invalid project ID' }));
        $c->detach();
    }

    my $schema  = $c->model('DBEncy');
    my $project = $schema->resultset('Project')->find($project_id);
    unless ($project) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Project $project_id not found" }));
        $c->detach();
    }

    my @todos = map { { $_->get_columns } }
        $schema->resultset('Todo')->search(
            { project_id => $project_id },
            { order_by => { -asc => 'start_date' } }
        )->all;

    my @sub_projects = map {
        my %columns = $_->get_columns;
        \%columns;
    } $schema->resultset('Project')->search(
        { parent_id => $project_id },
        { order_by => { -asc => 'name' } }
    )->all;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_get_project',
        "Project $project_id fetched via API with " . scalar(@todos) . " direct todos");

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        project => { $project->get_columns },
        todos => \@todos,
        todo_count => scalar(@todos),
        sub_projects => \@sub_projects,
        sub_project_count => scalar(@sub_projects),
    }));
    $c->detach();
}

=head2 api_list_chat

GET /api/chat - List chat conversations (Bypass keyword/token for local/workstation.local)

Returns: { success, conversations: [ { ... } ] }
=cut

sub api_list_chat :Path('chat') :Args(0) {
    my ($self, $c) = @_;
    
    # Check if request is from localhost or workstation.local
    my $address = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    
    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
    }
    
    my $schema = $c->model('DBEncy');
    my @conversations = $schema->resultset('AiConversation')->search(
        {},
        { order_by => { -desc => 'created_at' }, rows => 50 }
    )->all;
    
    my @conv_list = map { { $_->get_columns } } @conversations;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_list_chat',
        "Chat conversations listed via API (Local: $is_local)");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        count => scalar(@conv_list),
        conversations => \@conv_list
    }));
    $c->detach();
}

=head2 api_get_chat_messages

GET /api/chat/messages/:conversation_id - Get messages for a conversation

Returns: { success, messages: [ { ... } ] }
=cut

sub api_get_chat_messages :Path('chat/messages') :Args(1) {
    my ($self, $c, $conversation_id) = @_;
    
    # Check if request is from localhost or workstation.local
    my $address = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    
    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
    }
    
    my $schema = $c->model('DBEncy');
    my @messages = $schema->resultset('AiMessage')->search(
        { conversation_id => $conversation_id },
        { order_by => { -asc => 'created_at' } }
    )->all;
    
    my @message_list = map { { $_->get_columns } } @messages;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_get_chat_messages',
        "Messages for conversation $conversation_id listed via API (Local: $is_local)");
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        count => scalar(@message_list),
        messages => \@message_list
    }));
    $c->detach();
}

=head2 api_create_chat_message

POST /api/chat/message - Create a new chat message (logging)

Required JSON fields: content, role, conversation_id
Optional: agent_type, model_used, metadata

Returns: { success, message_id, conversation_id }
=cut

sub api_create_chat_message :Path('chat/message') :Args(0) {
    my ($self, $c) = @_;
    
    # Check if request is from localhost or workstation.local
    my $address = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    
    my $api_user_id = 1; # Default to admin if local
    
    # Verify if default user exists to prevent foreign key violations
    try {
        my $user_check = $c->model('DBEncy::User')->find($api_user_id);
        unless ($user_check) {
            # Fallback to first available user
            my $fallback_user = $c->model('DBEncy::User')->first();
            $api_user_id = $fallback_user ? $fallback_user->id : 1;
        }
    } catch {
        # Fallback to 1 if anything goes wrong, but at least we tried
        $api_user_id = 1;
    };
    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
        
        my $schema = $c->model('DBEncy');
        my $api_token = $schema->resultset('ApiToken')->find($validation->{api_token_id});
        $api_user_id = $api_token->user_id if $api_token;
    }
    
    my $params;
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw_body = do { local $/; <$body> };
                $params = decode_json($raw_body);
            } else {
                $params = decode_json($body);
            }
        }
    };
    if ($@) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Invalid JSON: $@", code => 'json_parse_error' }));
        $c->detach();
    }
    
    my $schema = $c->model('DBEncy');
    
    my @required = qw(content role);
    my @missing = grep { !defined $params->{$_} || $params->{$_} eq '' } @required;
    if (@missing) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Missing required fields: " . join(', ', @missing), code => 'validation_error' }));
        $c->detach();
    }
    
    my $conversation_id = $params->{conversation_id};
    unless ($conversation_id) {
        my $title = $params->{title} || 'API Conversation';
        my $conversation = $schema->resultset('AiConversation')->create({
            user_id => $api_user_id,
            title => $title,
            status => 'active',
            metadata => $params->{metadata} || '{}'
        });
        $conversation_id = $conversation->id;
    }
    
    my $message = $schema->resultset('AiMessage')->create({
        conversation_id => $conversation_id,
        user_id => $api_user_id,
        role => $params->{role},
        content => $params->{content},
        agent_type => $params->{agent_type} || 'chat',
        model_used => $params->{model_used} || 'unknown',
        metadata => $params->{metadata} || '{}',
        ip_address => $address,
        user_role => 'api'
    });
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_create_chat_message',
        "Message created via API: ID=" . $message->id . ", ConvID=" . $conversation_id);
    
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        message_id => $message->id,
        conversation_id => $conversation_id
    }));
    $c->detach();
}

=head2 api_system_logs

GET /api/system_logs - Query system_log table for AI agents and monitoring tools

Optional query params:
  level     - filter by level: error, warn, info (default: all)
  limit     - max records to return (default: 100, max: 1000)
  since     - ISO datetime string, return only records after this time
  sitename  - filter by sitename
  subroutine - filter by subroutine name (partial match)
  search    - search message text (partial match)

Returns: { success, count, logs: [ { id, timestamp, level, file, line, subroutine, message, sitename, username, system_identifier } ] }
=cut

sub api_system_logs :Path('system_logs') :Args(0) {
    my ($self, $c) = @_;

    my $address  = $c->req->address;
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);

    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
    }

    my $level      = $c->req->param('level')      // '';
    my $limit      = $c->req->param('limit')      // 100;
    my $since      = $c->req->param('since')      // '';
    my $sitename   = $c->req->param('sitename')   // '';
    my $subroutine = $c->req->param('subroutine') // '';
    my $search     = $c->req->param('search')     // '';

    $limit = int($limit);
    $limit = 100  if $limit < 1;
    $limit = 1000 if $limit > 1000;

    my %where;
    $where{level}      = $level                        if $level;
    $where{sitename}   = $sitename                     if $sitename;
    $where{subroutine} = { -like => "%$subroutine%" }  if $subroutine;
    $where{message}    = { -like => "%$search%" }      if $search;
    $where{timestamp}  = { '>' => $since }             if $since;

    my $schema = $c->model('DBEncy');
    my @logs;
    eval {
        @logs = $schema->resultset('SystemLog')->search(
            \%where,
            { order_by => { -desc => 'timestamp' }, rows => $limit }
        )->all;
    };
    if ($@) {
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Database error: $@" }));
        $c->detach();
    }

    my @log_list = map { { $_->get_columns } } @logs;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_system_logs',
        "system_logs queried via API: level=$level limit=$limit count=" . scalar(@log_list) . " (Local: $is_local)");

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        count   => scalar(@log_list),
        filters => {
            level      => $level      || undef,
            since      => $since      || undef,
            sitename   => $sitename   || undef,
            subroutine => $subroutine || undef,
            search     => $search     || undef,
            limit      => $limit,
        },
        logs => \@log_list,
    }));
    $c->detach();
}

=head2 api_hardware_metrics

GET /api/hardware_metrics - Read-only query of hardware_metrics for agents/monitoring

Same localhost / 192.168.1.0/24 LAN bypass as GET /api/system_logs (no Bearer
required from trusted LAN; remote callers need a valid API token). Does not
require aiusagemonitor member admin login.

Optional query params:
  hostname     - exact hostname filter
  metric_name  - exact metric_name filter
  since        - datetime string (e.g. 2025-09-01 00:00:00); inclusive lower bound
  until        - datetime string; inclusive upper bound
  limit        - max rows (default 2000, max 5000)

Year-long history is supported (UI dashboard caps at 168h; this API does not).
Returns newest-first. Uses an id-floor heuristic when a time window is given so
timestamp filters do not full-scan the large insert-only table.

Returns: { success, count, filters, metrics: [ { timestamp, hostname,
system_identifier, metric_name, metric_value, unit, level } ] }
=cut

sub api_hardware_metrics :Path('hardware_metrics') :Args(0) {
    my ($self, $c) = @_;

    my $address  = $c->req->address // '';
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);

    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
    }

    my $hostname    = $c->req->param('hostname')    // '';
    my $metric_name = $c->req->param('metric_name') // '';
    my $since       = $c->req->param('since')       // '';
    my $until       = $c->req->param('until')       // '';
    my $limit       = $c->req->param('limit')       // 2000;

    $limit = int($limit) if defined $limit && $limit =~ /^-?\d+$/;
    $limit = 2000 if !defined $limit || $limit < 1;
    $limit = 5000 if $limit > 5000;

    # Reject obvious injection in datetime params (expect ISO-ish / SQL datetime)
    for my $dt_label (['since', \$since], ['until', \$until]) {
        my ($label, $ref) = @$dt_label;
        next unless $$ref;
        unless ($$ref =~ /^\d{4}-\d{2}-\d{2}(?:[ T]\d{2}:\d{2}(?::\d{2})?)?$/) {
            $c->res->status(400);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => "Invalid $label datetime (use YYYY-MM-DD[ HH:MM:SS])" }));
            $c->detach();
        }
        $$ref =~ s/T/ /;
    }

    my %where;
    $where{hostname}    = $hostname    if $hostname ne '';
    $where{metric_name} = $metric_name if $metric_name ne '';

    if ($since ne '' && $until ne '') {
        $where{timestamp} = { -between => [$since, $until] };
    } elsif ($since ne '') {
        $where{timestamp} = { '>=' => $since };
    } elsif ($until ne '') {
        $where{timestamp} = { '<=' => $until };
    }

    my $schema = $c->model('DBEncy');
    my @rows;
    eval {
        my $rs = $schema->resultset('HardwareMetrics');

        # hardware_metrics is large and insert-only; PK id tracks recency.
        # When a time window is requested, bound by id first (same heuristic as
        # Admin::HardwareMonitor) to avoid full-scan Lost-connection timeouts.
        if ($since ne '' || $until ne '') {
            my $max_id = $rs->get_column('id')->max;
            if (defined $max_id) {
                my $hours = 24 * 7;  # default window guess when only until given
                if ($since ne '' && $since =~ /^(\d{4})-(\d{2})-(\d{2})/) {
                    require Time::Local;
                    my ($Y, $M, $D) = ($1, $2, $3);
                    my $epoch = eval { Time::Local::timelocal(0, 0, 0, $D, $M - 1, $Y) };
                    if (defined $epoch) {
                        $hours = int((time() - $epoch) / 3600) + 24;
                    }
                }
                $hours = 24 if $hours < 24;
                $hours = 24 * 366 if $hours > 24 * 366;  # cap ~1y+
                my $id_floor = $max_id - int(50_000 * $hours);
                $id_floor = 0 if $id_floor < 0;
                $where{id} = { '>=' => $id_floor };
            }
        }

        @rows = $rs->search(
            \%where,
            {
                order_by => { -desc => 'id' },
                rows     => $limit,
                columns  => [qw(timestamp hostname system_identifier metric_name metric_value unit level)],
            }
        )->all;
    };
    if ($@) {
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Database error: $@" }));
        $c->detach();
    }

    my @metrics = map {
        {
            timestamp         => $_->timestamp . '',
            hostname          => $_->hostname,
            system_identifier => $_->system_identifier,
            metric_name       => $_->metric_name,
            metric_value      => (defined $_->metric_value ? $_->metric_value + 0 : undef),
            unit              => $_->unit,
            level             => $_->level,
        }
    } @rows;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_hardware_metrics',
        "hardware_metrics queried via API: hostname=$hostname metric_name=$metric_name "
        . "since=$since until=$until limit=$limit count=" . scalar(@metrics) . " (Local: $is_local)");

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        count   => scalar(@metrics),
        filters => {
            hostname    => ($hostname    ne '' ? $hostname    : undef),
            metric_name => ($metric_name ne '' ? $metric_name : undef),
            since       => ($since       ne '' ? $since       : undef),
            until       => ($until       ne '' ? $until       : undef),
            limit       => $limit,
        },
        metrics => \@metrics,
    }));
    $c->detach();
}


=head2 api_ai_usage

GET /api/ai_usage - Read-only query of ai_usage_logs for agents/monitoring

Same localhost / 192.168.1.0/24 LAN bypass as GET /api/system_logs and
GET /api/hardware_metrics (no Bearer required from trusted LAN; remote callers
need a valid API token).

Optional query params:
  days - lookback window in days (default 7, min 1, max 365)

Returns newest-first rows (capped at 200) plus a summary of calls/tokens/cost
and error counts by provider and model for the full window.

Column mapping (response field <- DB column):
  created_at    <- created_at
  provider      <- provider
  model         <- model
  status        <- status
  error_message <- error_message
  tokens        <- total_tokens
  cost          <- estimated_cost_usd
  duration_ms   <- duration_ms
  (also included: prompt_tokens, completion_tokens, request_type, site_id)

Returns: { success, days, count, summary, rows }

=cut

sub api_ai_usage :Path('ai_usage') :Args(0) {
    my ($self, $c) = @_;

    my $address  = $c->req->address // '';
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);

    unless ($is_local) {
        my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($validation->{valid}) {
            $c->res->status($validation->{code} || 401);
            $c->res->content_type('application/json');
            $c->res->body(encode_json({ success => 0, error => $validation->{error} || 'Authentication required' }));
            $c->detach();
        }
    }

    my $days = $c->req->param('days') // 7;
    $days = int($days) if defined $days && $days =~ /^-?\d+$/;
    $days = 7   if !defined $days || $days < 1;
    $days = 365 if $days > 365;

    my $since = DateTime->now->subtract(days => $days)->ymd . ' 00:00:00';

    my $schema = $c->model('DBEncy');
    my @row_list;
    my %by_provider;
    my %by_model;
    my %by_status;
    my $total_calls  = 0;
    my $total_tokens = 0;
    my $total_cost   = 0;
    my $error_count  = 0;
    my $deduped_pairs = 0;

    eval {
        my $rs = $schema->resultset('AiUsageLog')->search(
            { created_at => { '>=' => $since } },
            { order_by => { -desc => 'created_at' } }
        );

        # Read every row into a plain hash first, then fold each paired
        # openrouter_call audit row into its feature row so one request is
        # counted once (todo #2883). ?raw=1 returns the old per-row feed.
        my @all;
        while (my $r = $rs->next) {
            my $created = $r->created_at;
            my $epoch   = Comserv::Util::AI::UsageDedupe->to_epoch($created);
            if (defined $created && ref($created) && $created->can('iso8601')) {
                $created = $created->iso8601();
            } elsif (defined $created) {
                $created = "$created";
            }
            push @all, {
                created_at         => $created,
                created_epoch      => $epoch,
                user_id            => $r->user_id,
                provider           => $r->provider // 'unknown',
                model              => $r->model // 'unknown',
                status             => $r->status // 'unknown',
                error_message      => $r->error_message,
                tokens             => 0 + ($r->total_tokens // 0),
                prompt_tokens      => 0 + ($r->prompt_tokens // 0),
                completion_tokens  => 0 + ($r->completion_tokens // 0),
                cost               => 0 + ($r->estimated_cost_usd // 0),
                duration_ms        => (defined $r->duration_ms ? 0 + $r->duration_ms : undef),
                request_type       => $r->request_type,
                site_id            => $r->site_id,
            };
        }
        my $raw = $c->req->param('raw') ? 1 : 0;
        my ($rows_c, $pairs) = $raw ? (\@all, 0)
            : Comserv::Util::AI::UsageDedupe->collapse(\@all);
        $deduped_pairs = $pairs;

        for my $row (@$rows_c) {
            my $prov   = $row->{provider};
            my $mod    = $row->{model};
            my $status = $row->{status};
            my $tok    = $row->{tokens};
            my $cost   = $row->{cost};
            my $is_err = ($status ne 'success') ? 1 : 0;

            $total_calls++;
            $total_tokens += $tok;
            $total_cost   += $cost;
            $error_count  += $is_err;
            $by_status{$status}++;

            $by_provider{$prov}{calls}  = ($by_provider{$prov}{calls}  // 0) + 1;
            $by_provider{$prov}{tokens} = ($by_provider{$prov}{tokens} // 0) + $tok;
            $by_provider{$prov}{cost}   = ($by_provider{$prov}{cost}   // 0) + $cost;
            $by_provider{$prov}{errors} = ($by_provider{$prov}{errors} // 0) + $is_err;

            my $mk = "$prov|$mod";
            $by_model{$mk}{provider} = $prov;
            $by_model{$mk}{model}    = $mod;
            $by_model{$mk}{calls}    = ($by_model{$mk}{calls}  // 0) + 1;
            $by_model{$mk}{tokens}   = ($by_model{$mk}{tokens} // 0) + $tok;
            $by_model{$mk}{cost}     = ($by_model{$mk}{cost}   // 0) + $cost;
            $by_model{$mk}{errors}   = ($by_model{$mk}{errors} // 0) + $is_err;

            if (@row_list < 200) {
                push @row_list, {
                    created_at         => $row->{created_at},
                    provider           => $prov,
                    model              => $mod,
                    status             => $status,
                    error_message      => $row->{error_message},
                    tokens             => $tok,
                    prompt_tokens      => $row->{prompt_tokens},
                    completion_tokens  => $row->{completion_tokens},
                    cost               => $cost,
                    duration_ms        => $row->{duration_ms},
                    request_type       => $row->{request_type},
                    site_id            => $row->{site_id},
                    ($row->{paired_audit} ? (paired_audit => 1) : ()),
                };
            }
        }
    };
    if ($@) {
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => "Database error: $@" }));
        $c->detach();
    }

    # Round costs for JSON friendliness
    for my $p (values %by_provider) {
        $p->{cost} = 0 + sprintf('%.6f', $p->{cost} // 0);
    }
    for my $m (values %by_model) {
        $m->{cost} = 0 + sprintf('%.6f', $m->{cost} // 0);
    }

    my $summary = {
        days          => $days,
        since         => $since,
        total_calls   => $total_calls,
        total_tokens  => $total_tokens,
        total_cost    => 0 + sprintf('%.6f', $total_cost),
        error_count   => $error_count,
        deduped_pairs => $deduped_pairs,
        by_status     => \%by_status,
        by_provider   => \%by_provider,
        by_model      => \%by_model,
    };

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_ai_usage',
        "ai_usage queried via API: days=$days rows=" . scalar(@row_list)
        . " total_calls=$total_calls (Local: $is_local)");

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 1,
        days    => $days,
        count   => scalar(@row_list),
        summary => $summary,
        rows    => \@row_list,
    }));
    $c->detach();
}


=head2 _api_authenticate

Shared auth gate for the data endpoints. Requests originating from localhost or the
192.168.1.0/24 LAN bypass token validation (development/workstation convenience); everything
else must present a valid API token.

Returns the C<User> row behind the API token when one was used, or undef for local requests.
Detaches with a JSON error response when authentication fails.

=cut

sub _api_authenticate {
    my ($self, $c) = @_;

    my $address  = $c->req->address // '';
    my $is_local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./);
    if ($is_local) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_api_authenticate',
            "allowed: LAN/local bypass from $address (no credentials needed)");
        return undef;
    }

    # The Android app logs in exactly like the web app and carries that session
    # cookie. Without this, every inventory call from outside the LAN answered 401
    # and the app showed empty lists (e.g. "no suppliers") as if the data were gone.
    my $uid = eval { $c->session->{user_id} };
    if (defined $uid && $uid ne '') {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_api_authenticate',
            "allowed: live session uid=$uid user='" . (eval { $c->session->{username} } // '?')
            . "' from $address");
        return eval { $c->session->{username} } || 1;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_api_authenticate',
        "no session for this request from $address (cookie="
        . (defined $c->req->header('Cookie') ? 'present' : 'NONE') . ") - trying API token");

    my $validation = Comserv::Util::ApiTokenValidator->validate_from_request($c);
    unless ($validation->{valid}) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_authenticate',
            "denied: " . ($validation->{error} || 'no valid session or API token') . " from $address");
        $self->_json_error($c, $validation->{code} || 401,
            $validation->{error} || 'Authentication required', 'unauthorized');
    }

    my $api_token = $c->model('DBEncy')->resultset('ApiToken')->find($validation->{api_token_id});
    return $api_token ? $api_token->user : undef;
}

=head2 _parse_json_body

Decode the JSON request body. Detaches with a 400 when the body is not valid JSON.

=cut

sub _parse_json_body {
    my ($self, $c) = @_;

    my $params;
    eval {
        my $body = $c->request->body;
        if ($body) {
            if (ref($body) && $body->can('seek')) {
                seek($body, 0, 0);
                my $raw_body = do { local $/; <$body> };
                $params = decode_json($raw_body);
            }
            else {
                $params = decode_json($body);
            }
        }
    };
    if ($@) {
        return $self->_json_error($c, 400, "Invalid JSON: $@", 'json_parse_error');
    }

    unless (ref $params eq 'HASH') {
        return $self->_json_error($c, 400, 'Request body must be a JSON object', 'validation_error');
    }

    return $params;
}

=head2 _json_error

Emit a JSON error response and detach.

=cut

sub _json_error {
    my ($self, $c, $status, $message, $code) = @_;

    $c->res->status($status || 400);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success => 0,
        error   => $message,
        ($code ? (code => $code) : ()),
    }));
    $c->detach();
}

=head2 _json_ok

Emit a JSON success response and detach.

=cut

sub _json_ok {
    my ($self, $c, $payload) = @_;

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ success => 1, %{ $payload || {} } }));
    $c->detach();
}

=head2 _apply_updates

Copy whitelisted fields from the request params onto a DBIC row.

Only keys present in the request are touched, so a partial update leaves every other column
alone. An explicit JSON null clears a nullable column. Returns the list of changed field names.

=cut

sub _apply_updates {
    my ($self, $row, $params, $allowed, $nullable) = @_;

    my %nullable = map { $_ => 1 } @{ $nullable || [] };
    my %updates;

    for my $field (@$allowed) {
        next unless exists $params->{$field};

        my $value = $params->{$field};

        if (!defined $value || (!ref $value && $value eq '')) {
            next unless $nullable{$field};
            $updates{$field} = undef;
            next;
        }

        $updates{$field} = $value;
    }

    return () unless %updates;

    $row->update(\%updates);
    return sort keys %updates;
}

=head2 api_todo_update

POST /api/todo/update - Update an existing todo (bypass token for local/workstation.local)

Body: { record_id | todo_id, <any updatable field> }

Only the fields present in the body are changed. Nullable fields (parent_id,
blocked_by_todo_id, plan_id, scheduled_date) accept an explicit null to clear them.

Returns: { success, message, updated: [ field, ... ], todo: { ... } }

=cut

sub api_todo_update :Path('todo/update') :Args(0) {
    my ($self, $c) = @_;

    my $gate   = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;
    my $params = $self->_parse_json_body($c);

    my $todo_id = $params->{record_id} || $params->{todo_id} || $params->{id};
    unless ($todo_id) {
        $self->_json_error($c, 400, 'Missing required field: record_id', 'validation_error');
    }

    my $schema = $c->model('DBEncy');
    my $todo   = $schema->resultset('Todo')->find($todo_id);
    unless ($todo) {
        $self->_json_error($c, 404, "Todo $todo_id not found", 'not_found');
    }
    $self->_api_authorize($c, $gate, module => 'todo', action => 'update',
        sitename => ($todo->sitename // ''), record => $todo);
    # Moving a todo to another site needs a role there too.
    if (defined $params->{sitename} && !ref $params->{sitename} && $params->{sitename} ne ''
        && $params->{sitename} ne ($todo->sitename // '')) {
        $self->_api_authorize($c, $gate, module => 'todo', action => 'update',
            sitename => $params->{sitename}, record => $todo);
    }
    for my $err (_api_validate_recurrence($params)) {
        $self->_json_error($c, 400, $err, 'validation_error');
    }

    # Validate a referenced project before pointing the todo at it
    if ($params->{project_id}) {
        unless ($schema->resultset('Project')->find($params->{project_id})) {
            $self->_json_error($c, 400, "Invalid project_id: $params->{project_id}", 'invalid_project');
        }
    }

    # Keep the date range coherent using whichever side is being changed
    my $start_date = defined $params->{start_date} ? $params->{start_date} : $todo->start_date;
    my $due_date   = defined $params->{due_date}   ? $params->{due_date}   : $todo->due_date;
    if ($start_date && $due_date && "$start_date" gt "$due_date") {
        $self->_json_error($c, 400, 'Start date cannot be after due date', 'date_validation_error');
    }

    # A todo may not block itself
    if (defined $params->{blocked_by_todo_id} && $params->{blocked_by_todo_id}
        && $params->{blocked_by_todo_id} == $todo->record_id) {
        $self->_json_error($c, 400, 'A todo cannot be blocked by itself', 'validation_error');
    }

    my @allowed = qw(
        subject description project_id project_code sitename
        start_date due_date scheduled_date priority status
        estimated_man_hours accumulative_time comments
        developer owner reporter company_code
        parent_id parent_todo sort_order is_blocking blocked_by_todo_id
        plan_id share billable todo_type
        time_of_day scheduled_start scheduled_end is_fixed is_recurring
        recurrence_rule creator_timezone
    );
    my @nullable = qw(parent_id blocked_by_todo_id plan_id scheduled_date comments recurrence_rule creator_timezone);

    my $current_user = $gate->{lan} ? ($c->session->{username} || 'system') : $gate->{username};

    my @updated;
    eval {
        @updated = $self->_apply_updates($todo, $params, \@allowed, \@nullable);
        if (@updated) {
            $todo->update({
                last_mod_by   => $current_user,
                last_mod_date => Comserv::Util::AppTime->today_ymd_for($c),
            });
        }
    };
    if ($@) {
        my $err = "$@"; $err =~ s/\s+at\s+.*//s;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_todo_update',
            "Failed to update todo $todo_id: $err");
        $self->_json_error($c, 500, "Failed to update todo: $err", 'update_failed');
    }

    unless (@updated) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_todo_update',
            "Todo $todo_id update requested with no recognised fields");
        $self->_json_ok($c, {
            message => 'No updatable fields supplied — nothing changed',
            updated => [],
            todo    => $self->_todo_to_hash($todo),
        });
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_update',
        "Todo updated via API: ID=$todo_id, fields=" . join(',', @updated)
        . " by $current_user (" . _api_via_note($gate, $params->{actor} // $params->{username}) . ")");

    $self->_json_ok($c, {
        message => 'Todo updated successfully',
        todo_id => $todo->record_id,
        updated => \@updated,
        todo    => $self->_todo_to_hash($todo),
    });
}

=head2 api_todo_update_by_id

PUT|POST /api/todo/update/<record_id>  { status?, priority?, description?, developer?, comments? }

Replaces the old Todo.pm route of the same path (Hermes reprioritize skills use it).
Same 5-field allowlist and the same response shape { success, message, todo }, but
gated like /api/todo/update: identity, then AccessCheck against the stored todo.

=cut

sub api_todo_update_by_id :Path('todo/update') :Args(1) {
    my ($self, $c, $todo_id) = @_;
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;
    my $params = $self->_parse_json_body($c) || {};
    unless (defined $todo_id && $todo_id =~ /^\d+$/) {
        $self->_json_error($c, 400, 'record_id must be a number', 'validation_error');
    }
    my $todo = $c->model('DBEncy')->resultset('Todo')->find($todo_id);
    $self->_json_error($c, 404, "Todo not found: $todo_id", 'not_found') unless $todo;
    $self->_api_authorize($c, $gate, module => 'todo', action => 'update',
        sitename => ($todo->sitename // ''), record => $todo) or return;

    my %allowed = map { $_ => 1 } qw(status priority description developer comments);
    my %update = map { $_ => $params->{$_} } grep { $allowed{$_} && !ref $params->{$_} } keys %$params;
    if (%update) {
        my $actor = $gate->{lan} ? 'system' : $gate->{username};
        $update{last_mod_by}   = $actor;
        $update{last_mod_date} = Comserv::Util::AppTime->today_ymd_for($c);
        $todo->update(\%update);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_update_by_id',
            "Todo updated via API: record_id=$todo_id, Fields=" . join(',', sort keys %update)
            . " by $actor (" . _api_via_note($gate, $params->{actor} // $params->{username}) . ")");
    }
    $self->_json_ok($c, { message => 'Todo updated successfully', todo => _api_todo_legacy_hash($todo) });
}

=head2 api_todo_get

GET /api/todo/<record_id> - one todo { success, message, todo } (same shape as the old
Todo.pm api_todo_read). Session or Bearer token only (no LAN bypass: the old route was
dev-only + token), then AccessCheck read on the stored todo.

=cut

sub api_todo_get :Path('todo') :Args(1) {
    my ($self, $c, $todo_id) = @_;
    my $gate = $self->_api_gate($c, module => 'todo', action => 'read', defer_site => 1, no_lan => 1) or return;
    unless (defined $todo_id && $todo_id =~ /^\d+$/) {
        $self->_json_error($c, 404, "Todo not found: " . _api_log_name($todo_id), 'not_found');
    }
    my $todo = $c->model('DBEncy')->resultset('Todo')->find($todo_id);
    $self->_json_error($c, 404, "Todo not found: $todo_id", 'not_found') unless $todo;
    $self->_api_authorize($c, $gate, module => 'todo', action => 'read',
        sitename => ($todo->sitename // ''), record => $todo) or return;
    my $logs = _api_todo_log_rows($c->model('DBEncy'), $todo_id);
    $self->_json_ok($c, {
        message => 'Todo retrieved',
        todo    => _api_todo_legacy_hash($todo),
        logs    => $logs,
    });
}

=head2 api_planning_my_day

GET /api/planning/my_day?date=YYYY-MM-DD

The caller's todos for that day (default today) across every SiteName from
calendar phase 1 (CalendarFeed::feed_sites + my_day_items). Also returns
an C<agenda> object that groups those items: personal/HealthKitchen first,
then up to four worktree/project work groups, then data entry. Auth:
session or Bearer token (no LAN bypass). A calendar-feed token is accepted
when its scope is calendar,todo / read / own_only.

=cut

sub api_planning_my_day :Path('planning/my_day') :Args(0) {
    my ($self, $c) = @_;
    $c->res->header('Cache-Control' => 'private, no-store');
    my $method = uc($c->req->method // '');
    unless ($method eq 'GET' || $method eq 'HEAD') {
        $c->res->header('Allow' => 'GET, HEAD');
        $self->_json_error($c, 405, 'GET only', 'method_not_allowed');
        return;
    }
    my $gate = $self->_api_gate($c, module => 'todo', action => 'read', defer_site => 1, no_lan => 1) or return;

    my $date = $c->req->param('date');
    $date = Comserv::Util::AppTime->today_ymd_for($c) unless defined $date && $date ne '';
    unless ($date =~ /^\d{4}-\d{2}-\d{2}$/) {
        $self->_json_error($c, 400, 'date must be YYYY-MM-DD', 'validation_error');
        return;
    }

    my $schema = $c->model('DBEncy');
    my $user = { user_id => $gate->{user_id}, username => $gate->{username}, roles => $gate->{roles} };
    if (my $row = eval { $schema->resultset('User')->find($gate->{user_id}) }) {
        $user->{username} = scalar(eval { $row->get_column('username') }) // $user->{username};
        $user->{roles}    = scalar(eval { $row->get_column('roles') })    // $user->{roles};
    }
    my $visible = eval { Comserv::Util::UserPreferences->new->get($c, $gate->{user_id}, 'calendar.visible_sites') };
    my $out = eval {
        Comserv::Util::CalendarFeed->my_day_items(
            $schema, user => $user, scope => $gate->{token}, visible => $visible, date => $date,
        );
    };
    if ($@ || !$out) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_planning_my_day',
            "my_day_items failed for user=" . _api_log_name($gate->{username}));
        $self->_json_error($c, 500, 'Could not build the day list', 'query_failed');
        return;
    }
    my @items = map { { %$_ } } @{ $out->{items} || [] };
    # Build the agenda from 0/1 flags first. JSON boolean refs (\1/\0)
    # are always true in Perl, so they must be applied after grouping.
    my $agenda = eval {
        require Comserv::Util::DailyAgenda;
        my $map = Comserv::Util::DailyAgenda->site_domain_map($schema);
        Comserv::Util::DailyAgenda->build(
            \@items, schema => $schema, site_domains => $map,
        );
    };
    my $agenda_err = $@;
    if ($agenda_err || ref($agenda) ne 'HASH') {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_planning_my_day',
            "DailyAgenda->build failed for user=" . _api_log_name($gate->{username}) . ": " . ($agenda_err || 'empty result'));
        $agenda = {
            personal             => [],
            work_groups          => [],
            work_overflow_groups => 0,
            data_entry           => [],
        };
    }
    for my $it (@items) {
        $it->{is_personal} = $it->{is_personal} ? \1 : \0;
        $it->{is_fixed}    = $it->{is_fixed}    ? \1 : \0;
        $it->{is_blocking} = $it->{is_blocking} ? \1 : \0;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_planning_my_day',
        sprintf("my_day user=%s via=%s date=%s items=%d sites=%s",
            _api_log_name($gate->{username}), _api_log_name($gate->{via}), $date,
            scalar(@items), join(',', @{ $out->{sites} || [] })));
    $self->_json_ok($c, {
        date     => $date,
        username => $gate->{username},
        sites    => $out->{sites} || [],
        items    => \@items,
        agenda   => $agenda,
    });
}

=head2 api_project_get

GET /api/project/<id> - one project { success, message, project } (same shape as the old
Todo.pm api_project_read). Session or Bearer token only (no LAN bypass), then AccessCheck
read on the stored project.

=cut

sub api_project_get :Path('project') :Args(1) {
    my ($self, $c, $project_id) = @_;
    my $gate = $self->_api_gate($c, module => 'project', action => 'read', defer_site => 1, no_lan => 1) or return;
    unless (defined $project_id && $project_id =~ /^\d+$/) {
        $self->_json_error($c, 404, "Project not found: " . _api_log_name($project_id), 'not_found');
    }
    my $p = $c->model('DBEncy')->resultset('Project')->find($project_id);
    $self->_json_error($c, 404, "Project not found: $project_id", 'not_found') unless $p;
    $self->_api_authorize($c, $gate, module => 'project', action => 'read',
        sitename => ($p->sitename // ''), record => $p) or return;
    $self->_json_ok($c, { message => 'Project retrieved', project => {
        id => $p->id, name => $p->name, project_code => $p->project_code,
        description => $p->description, sitename => $p->sitename, status => $p->status } });
}

# Response shape of the removed Todo.pm API routes (kept for existing callers).
sub _api_todo_legacy_hash {
    my ($todo) = @_;
    return {
        id                 => $todo->id,
        subject            => $todo->subject,
        description        => $todo->description,
        project_id         => $todo->project_id,
        start_date         => $todo->start_date ? "${\$todo->start_date}" : undef,
        due_date           => $todo->due_date   ? "${\$todo->due_date}"   : undef,
        priority           => $todo->priority,
        status             => $todo->status,
        developer          => $todo->developer,
        sitename           => $todo->sitename,
        date_time_posted   => $todo->date_time_posted || undef,
        username_of_poster => $todo->username_of_poster,
        accumulative_time  => $todo->accumulative_time || 0,
        comments           => $todo->comments,
    };
}

# Log rows for GET /api/todo/<id>. Existing todo fields stay unchanged aside
# from the added comments field. Actor is the log username.
sub _api_todo_log_hash {
    my ($log) = @_;
    my $start = $log->start_time;
    my $end   = $log->end_time;
    $start = defined $start ? "$start" : undef;
    $end   = defined $end   ? "$end"   : undef;
    my $notes = $log->comments;
    return {
        id         => $log->record_id,
        start_time => $start,
        end_time   => $end,
        comments   => $notes,
        notes      => $notes,
        actor      => $log->username,
    };
}

sub _api_todo_log_rows {
    my ($schema, $todo_id) = @_;
    return [] unless $schema && defined $todo_id;
    my @rows = eval {
        $schema->resultset('Log')->search(
            { todo_record_id => $todo_id },
            { order_by => { -desc => 'record_id' } },
        )->all;
    };
    return [] if $@;
    return [ map { _api_todo_log_hash($_) } @rows ];
}

sub api_project_update :Path('project/update') :Args(0) {
    my ($self, $c) = @_;

    my $gate   = $self->_api_gate($c, module => 'project', action => 'update', defer_site => 1) or return;
    my $params = $self->_parse_json_body($c);

    my $project_id = $params->{project_id} || $params->{id};
    unless ($project_id) {
        $self->_json_error($c, 400, 'Missing required field: project_id', 'validation_error');
    }

    my $schema  = $c->model('DBEncy');
    my $project = $schema->resultset('Project')->find($project_id);
    unless ($project) {
        $self->_json_error($c, 404, "Project $project_id not found", 'not_found');
    }
    $self->_api_authorize($c, $gate, module => 'project', action => 'update',
        sitename => ($project->sitename // ''), record => $project);
    if (defined $params->{sitename} && !ref $params->{sitename} && $params->{sitename} ne ''
        && $params->{sitename} ne ($project->sitename // '')) {
        $self->_api_authorize($c, $gate, module => 'project', action => 'update',
            sitename => $params->{sitename}, record => $project);
    }

    # Guard against a project becoming its own parent
    if (defined $params->{parent_id} && $params->{parent_id}
        && $params->{parent_id} == $project->id) {
        $self->_json_error($c, 400, 'A project cannot be its own parent', 'validation_error');
    }

    # Append mode for comments — add without destroying what is already there
    if (defined $params->{append_comments} && $params->{append_comments} ne '') {
        my $existing = $project->comments // '';
        $params->{comments} = $existing eq ''
            ? $params->{append_comments}
            : $existing . "\n" . $params->{append_comments};
    }

    my @allowed = qw(
        name description start_date end_date status
        project_code project_size estimated_man_hours
        developer_name client_name sitename comments
        parent_id sort_order priority
    );
    my @nullable = qw(parent_id);

    my @updated;
    eval {
        @updated = $self->_apply_updates($project, $params, \@allowed, \@nullable);
    };
    if ($@) {
        my $err = "$@"; $err =~ s/\s+at\s+.*//s;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_project_update',
            "Failed to update project $project_id: $err");
        $self->_json_error($c, 500, "Failed to update project: $err", 'update_failed');
    }

    unless (@updated) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_project_update',
            "Project $project_id update requested with no recognised fields");
        $self->_json_ok($c, {
            message => 'No updatable fields supplied — nothing changed',
            updated => [],
            project => { $project->get_columns },
        });
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_project_update',
        "Project updated via API: ID=$project_id, fields=" . join(',', @updated)
        . " by " . ($gate->{lan} ? 'lan-caller' : $gate->{username})
        . " (" . _api_via_note($gate, $params->{actor} // $params->{username}) . ")");

    $self->_json_ok($c, {
        message    => 'Project updated successfully',
        project_id => $project->id,
        updated    => \@updated,
        project    => { $project->get_columns },
    });
}

sub _todo_to_hash {
    my ($self, $todo) = @_;

    # Resolve the attached project via the existing belongs_to(project)
    # relationship so API/AI-agent callers see the SAME project name + link
    # the web detail page renders (record.project.name ->
    # /project/details?project_id=<id>), instead of only a raw project_id.
    my $project = $todo->project;
    my $project_name = $project ? $project->name : undef;
    my $project_link = $project ? "/project/details?project_id=" . $project->id : undef;

    return {
        id => $todo->id,
        subject => $todo->subject,
        description => $todo->description,
        project_id => $todo->project_id,
        project_name => $project_name,
        project_link => $project_link,
        start_date => $todo->start_date,
        due_date => $todo->due_date,
        priority => $todo->priority,
        status => $todo->status,
        assigned_to => $todo->developer,
        sitename => $todo->sitename,
        posted_by => $todo->username_of_poster,
        accumulative_time => $todo->accumulative_time || 0,
    };
}

# 32-char bearer token from the OS CSPRNG (Crypt::URandom), NOT Perl's rand()
# — rand() is a non-cryptographic PRNG whose state is guessable from a few
# outputs, which made issued API tokens predictable.
#
# Output shape is unchanged: 32 characters from [a-zA-Z0-9-_]. Bytes are mapped
# through the charset with rejection sampling above the largest multiple of the
# charset size (64 = 4*16) so no character is favoured (a plain `byte % 64`
# would not bias here, but rejecting keeps it correct if the charset changes).
sub _generate_random_token {
    my @chars = ('a'..'z', 'A'..'Z', 0..9, '-', '_');
    my $n     = scalar @chars;        # 64
    my $limit = 256 - (256 % $n);     # 256 here: every byte is usable
    my $token = '';
    while (length($token) < 32) {
        for my $byte (unpack('C*', Crypt::URandom::urandom(64))) {
            next if $byte >= $limit;
            $token .= $chars[$byte % $n];
            last if length($token) >= 32;
        }
    }
    return $token;
}

# ----------------------------------------------------------------------------
# Time-log open/close actions (project 240 TODOLIST-UI)
#
# Mirror Comserv::Controller::Todo::open_log / close_log / done_with_log exactly,
# but authorize via the same local-network bypass used by /api/todos (localhost /
# 192.168.1.*), so an agent or script can drive the same log bookkeeping the
# Start/Done buttons perform without holding a browser session.
# ----------------------------------------------------------------------------

# COMSERV_API_LAN_BYPASS_WRITES = warn (default) | off
#   warn: LAN/localhost callers may still skip login on non-GET routes that use
#         _api_local_ok, but each such call is logged (address, route, whether an
#         X-Forwarded-For header was present; never bodies).
#   off : non-GET requests through _api_local_ok are refused. GET/HEAD unchanged.
# Any other value is treated as warn. This only affects _api_local_ok; the inline
# copies of the LAN check elsewhere in this file are not rewired yet.
sub _api_lan_bypass_mode {
    my $v = lc($ENV{COMSERV_API_LAN_BYPASS_WRITES} // 'warn');
    $v =~ s/^\s+|\s+$//g;
    return $v eq 'off' ? 'off' : 'warn';
}

sub _api_local_ok {
    my ($c) = @_;
    my $address = $c->req->address // '';
    my $local = ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./) ? 1 : 0;
    return 0 unless $local;

    my $method = uc($c->req->method // 'GET');
    return 1 if $method eq 'GET' || $method eq 'HEAD';

    my $route = '/' . ($c->req->path // '');
    $route =~ s/[^A-Za-z0-9_\/.\-]/?/g;
    my $has_xff = defined($c->req->header('X-Forwarded-For')) ? 'yes' : 'no';
    my $mode = _api_lan_bypass_mode();
    my $logging = Comserv::Util::Logging->instance;
    if ($mode eq 'off') {
        $logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_local_ok',
            "LAN bypass REFUSED (mode=off) $method $route from $address (x-forwarded-for: $has_xff)");
        return 0;
    }
    $logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_local_ok',
        "LAN bypass used (mode=warn) $method $route from $address (x-forwarded-for: $has_xff)");
    return 1;
}

sub _api_log_unauthorized {
    my ($c) = @_;
    $c->res->status(403);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ success => 0, error => 'Local network only' }));
    $c->detach();
}

# Refusal to send after _api_identity failed and the LAN bypass did not apply.
# A local caller whose bypass is switched off (flag=off, non-GET) gets a 403 that says
# how to authenticate; everyone else gets the identity error (401/403).
sub _api_gate_refusal {
    my ($c) = @_;
    my $err  = $c->stash->{api_identity_error}
            || { status => 401, error => 'Authentication required: log in, or send Authorization: Bearer <token>', code => 'unauthorized' };
    my $auth = $c->req->header('Authorization') // '';
    my $address = $c->req->address // '';
    if ($auth !~ /^Bearer\s+\S/ && ($address eq '127.0.0.1' || $address eq '::1' || $address =~ /^192\.168\.1\./)) {
        $err = { status => 403, code => 'forbidden',
                 error => 'LAN bypass is disabled for writes (COMSERV_API_LAN_BYPASS_WRITES=off): log in or send Authorization: Bearer <token>' };
    }
    return $err;
}

# Identity-first gate for the todo / write routes (todo API auth plan).
#   1. _api_identity: session user, or Bearer token user, holding an allowed role.
#   2. else, ONLY if no Bearer token was presented, the legacy LAN bypass via
#      _api_local_ok (warn mode logs it, off mode refuses non-GET).
# A Bearer token that was presented but is bad (revoked/expired/inactive/no role)
# is refused and never falls through to the LAN bypass.
# Returns { username, user_id, via, lan } or sends a JSON error and detaches.
#
# Fine-grained access (Oct 2026): _api_gate($c, module => M, action => A,
# sitename => S, record => R [, defer_site => 1]). With a module the identity step
# accepts any logged-in / token user and Comserv::Util::AccessCheck decides
# (admin/developer pass; others need user_site_roles + role_permissions rows;
# legacy role list while role_permissions is empty). defer_site => 1 skips the
# check here; the caller then runs _api_authorize / _sitename_for_write once the
# site and record are known. Without a module the old behaviour is unchanged.
# The LAN bypass (lan => 1) is NOT authorised per module (behaviour unchanged).
sub _api_gate {
    my ($self, $c, %opt) = @_;
    my $id = _api_identity($c, ($opt{module} ? (any_role => 1) : ()));
    if ($id) {
        my $gate = { username => $id->{username}, user_id => $id->{user_id}, via => $id->{via}, lan => 0,
                     roles => $id->{roles} || [], token => $id->{token} };
        if ($opt{module} && !$opt{defer_site}) {
            $self->_api_authorize($c, $gate, %opt,
                sitename => ($opt{sitename} // $c->stash->{SiteName} // $c->session->{SiteName} // 'CSC'))
                or return undef;
        }
        return $gate;
    }

    # no_lan => 1: session or Bearer token only (single-record reads added Oct 2026).
    my $auth = $c->req->header('Authorization') // '';
    return { username => undef, user_id => undef, via => 'lan', lan => 1 }
        if !$opt{no_lan} && $auth !~ /^Bearer\s+\S/ && _api_local_ok($c);

    my $err = $opt{no_lan}
        ? ($c->stash->{api_identity_error}
           || { status => 401, error => 'Authentication required: log in, or send Authorization: Bearer <token>', code => 'unauthorized' })
        : _api_gate_refusal($c);
    $c->res->header('WWW-Authenticate' => 'Bearer') if $err->{status} == 401;
    my $route = '/' . ($c->req->path // '');
    $route =~ s/[^A-Za-z0-9_\/.\-]/?/g;
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_gate',
        "API write/todo access refused ($err->{status}) for $route from " . ($c->req->address // '?'));
    $self->_json_error($c, $err->{status}, $err->{error}, $err->{code});
    return undef;
}

# Runs Comserv::Util::AccessCheck for an authenticated gate. Returns the result on
# success; otherwise logs, sends a 403 JSON error and detaches. LAN gates pass.
sub _api_authorize {
    my ($self, $c, $gate, %opt) = @_;
    return { ok => 1, mode => 'lan' } if !$gate || $gate->{lan};
    my $schema = $c->model('DBEncy');
    my $r = Comserv::Util::AccessCheck->check($schema,
        user     => { user_id => $gate->{user_id}, username => $gate->{username}, roles => $gate->{roles} },
        module   => $opt{module}, action => $opt{action},
        sitename => $opt{sitename} // '', record => $opt{record},
        token    => $gate->{token});
    return $r if $r->{ok};
    my $route = '/' . ($c->req->path // '');
    $route =~ s/[^A-Za-z0-9_\/.\-]/?/g;
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_authorize',
        sprintf('Access refused (%s) user=%s via=%s module=%s action=%s site=%s route=%s',
            $r->{code}, _api_log_name($gate->{username}), _api_log_name($gate->{via}),
            _api_log_name($opt{module}), _api_log_name($opt{action}), _api_log_name($opt{sitename}), $route));
    $self->_json_error($c, $r->{status} || 403, $r->{error}, $r->{code});
    return undef;
}

sub _api_request_site {
    my ($c) = @_;
    return $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
}

# Load the stored todo and run AccessCheck against ITS site and owner. Returns the
# todo (or 1 when it does not exist: the route reports not-found itself), or undef
# after sending the 403. LAN gates pass unchanged.
sub _api_todo_guard {
    my ($self, $c, $gate, $record_id, $action) = @_;
    return 1 if !$gate || $gate->{lan};
    my $todo = (defined $record_id && !ref $record_id && $record_id =~ /^\d+$/)
        ? eval { $c->model('DBEncy')->resultset('Todo')->find($record_id) } : undef;
    $self->_api_authorize($c, $gate, module => 'todo', action => $action,
        sitename => ($todo ? ($todo->sitename // '') : _api_request_site($c)), record => $todo) or return undef;
    return $todo || 1;
}

# group_of_poster for a new row: the caller's role on that site (admin/developer
# first), not a hardcoded 'admin'. LAN bypass callers keep 'admin' (unchanged).
sub _api_poster_group {
    my ($self, $c, $gate, $sitename) = @_;
    return 'admin' if !$gate || $gate->{lan};
    return eval { Comserv::Util::AccessCheck->poster_group($c->model('DBEncy'),
        { user_id => $gate->{user_id}, roles => $gate->{roles} }, $sitename) } || 'user';
}

# Scope columns of the Bearer token on this request (undef when none / not yet in DB).
sub _api_token_scope {
    my ($c, $schema) = @_;
    my $v = $c->stash->{api_token_validation};
    my $tid = $v ? $v->{api_token_id} : undef;
    unless ($tid) {
        my $auth = $c->req->header('Authorization') // '';
        return undef unless $auth =~ /^Bearer\s+\S/;
        my $vv = eval { Comserv::Util::ApiTokenValidator->validate_from_request($c) };
        $tid = $vv && $vv->{valid} ? $vv->{api_token_id} : undef;
    }
    return undef unless $tid;
    return Comserv::Util::AccessCheck->token_scope($schema || $c->model('DBEncy'), $tid, sub {
        Comserv::Util::Logging->instance->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_token_scope', $_[0]) });
}

# recurrence_rule: <=255 chars, RRULE-like KEY=VALUE;... starting with FREQ=.
# creator_timezone: a valid IANA name. Returns a list of error strings (empty = ok).
our %RRULE_FREQ = map { $_ => 1 } qw(SECONDLY MINUTELY HOURLY DAILY WEEKLY MONTHLY YEARLY);
sub _api_validate_recurrence {
    my ($p) = @_;
    return () unless ref $p eq 'HASH';
    my @err;
    if (exists $p->{recurrence_rule} && defined $p->{recurrence_rule} && $p->{recurrence_rule} ne '') {
        my $r = $p->{recurrence_rule};
        if (ref $r || length($r) > 255) {
            push @err, 'recurrence_rule must be a string of at most 255 characters';
        } else {
            $r =~ s/^RRULE://i;
            my @parts = split /;/, $r;
            my $ok = @parts && !grep { !/^[A-Z]+=[A-Za-z0-9,:+\-]+$/ } @parts;
            $ok &&= $parts[0] =~ /^FREQ=([A-Z]+)$/ && $RRULE_FREQ{$1};
            push @err, 'recurrence_rule must look like FREQ=WEEKLY;BYDAY=MO,WE (KEY=VALUE pairs separated by ;)' unless $ok;
            $p->{recurrence_rule} = $r if $ok;
        }
    }
    if (exists $p->{creator_timezone} && defined $p->{creator_timezone} && $p->{creator_timezone} ne '') {
        my $tz = $p->{creator_timezone};
        my $ok = !ref($tz) && length($tz) <= 64 && $tz =~ m{^[A-Za-z0-9_+\-/]+$}
              && eval { require DateTime::TimeZone; DateTime::TimeZone->is_valid_name($tz) };
        push @err, 'creator_timezone must be a valid IANA time zone name, e.g. America/Vancouver' unless $ok;
    }
    return @err;
}

# Actor for the log rows: the authenticated user; body actor/username only for the
# legacy LAN bypass (unchanged behaviour there).
sub _api_actor {
    my ($gate, $body_actor) = @_;
    return $gate->{username} unless $gate->{lan};
    return $body_actor // 'api';
}

# Free-text audit note: how the caller authenticated, plus the body actor kept only
# as "on behalf of" when it differs from the authenticated user.
sub _api_via_note {
    my ($gate, $body_actor) = @_;
    my $note = 'via: ' . $gate->{via};
    if (!$gate->{lan} && defined $body_actor && !ref($body_actor) && length $body_actor) {
        my $ba = $body_actor;
        $ba =~ s/[^A-Za-z0-9_.@ \-]/?/g;
        $ba = substr($ba, 0, 64);
        $note .= "; on behalf of: $ba" if lc($ba) ne lc($gate->{username} // '');
    }
    return $note;
}

=head2 api_workday_check

GET /api/workday/check

Read-only workstation report: open logs older than 12 hours, status-5 todos
with no log row, Hermes processes, branch servers other than :4006, and
branch HEADs that are 14 days old and still ahead of main.

=cut

sub api_workday_check :Path('workday/check') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'read', defer_site => 1) or return;
    unless (($c->req->method || '') =~ /^(GET|HEAD)$/i) {
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'GET only' }));
        return;
    }
    my $r = $self->_api_authorize($c, $gate, module => 'todo', action => 'read', sitename => _api_request_site($c)) or return;
    if ($r->{own_only}) {
        $self->_json_error($c, 403, 'Your role may not read the workstation workday report', 'own_only');
        return;
    }
    require Comserv::Util::WorkdayStandard;
    my $ws = eval { Comserv::Util::TodoLog->work_status($c) };
    my $rows = ($ws && ref $ws->{active} eq 'ARRAY') ? $ws->{active} : [];
    my $report = eval { Comserv::Util::WorkdayStandard->check(work_rows => $rows) };
    if ($@ || !$report) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_workday_check', "check failed: $@");
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => "$@" }));
        return;
    }
    my $n = $report->{counts} || {};
    # Freshness: docs vs code, projects vs their rows, todos whose state has drifted.
    # Read-only, branch-scoped, and never allowed to break the existing report.
    my $fresh = eval {
        require Comserv::Util::FreshnessSource;
        Comserv::Util::FreshnessSource->build($c);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_workday_check',
            "freshness audit failed: $@");
        $report->{freshness} = { success => 0, error => "$@" };
    } elsif ($fresh) {
        $report->{freshness} = $fresh;
        my $ft = $fresh->{totals}{findings} // 0;
        $report->{ok} = 0 if $ft;
        $n->{freshness} = $ft;
        $report->{counts} = $n;
    }
    my @roles = @{ $gate->{roles} || [] };
    my $role = Comserv::Util::WorkdayStandard->role_class(@roles);
    $report->{session} = {
        sitename  => ($c->stash->{SiteName} || $c->session->{SiteName} || ''),
        username  => ($gate->{username} || ''),
        roles     => \@roles,
        role_class => $role,
        log_style => Comserv::Util::WorkdayStandard->log_style($role),
        via       => ($gate->{via} || ''),
    };
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_workday_check',
        sprintf('stale_logs=%d no_log=%d hermes=%d extra_servers=%d stale_commits=%d',
            $n->{stale_logs} // 0, $n->{started_without_log} // 0,
            $n->{hermes} // 0, $n->{extra_servers} // 0, $n->{stale_commits} // 0));
    $c->res->body(encode_json($report));
}

=head2 api_workday_end_of_day

POST /api/workday/end_of_day { confirm: 1 }

Stops every registered branch server except :4006 and signals Hermes
dashboard/gateway processes on this host. Does not close todo logs.

=cut

sub api_workday_end_of_day :Path('workday/end_of_day') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;
    my $data = $self->_api_json_body($c);
    unless ($data->{confirm}) {
        $self->_json_error($c, 400, 'confirm:1 required', 'confirm');
        return;
    }
    require Comserv::Util::WorkdayStandard;
    my $ws = eval { Comserv::Util::TodoLog->work_status($c) };
    my $rows = ($ws && ref $ws->{active} eq 'ARRAY') ? $ws->{active} : [];
    my $res = eval {
        Comserv::Util::WorkdayStandard->end_of_day(confirm => 1, work_rows => $rows);
    };
    if ($@ || !$res) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_workday_end_of_day', "end_of_day failed: $@");
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => "$@" }));
        return;
    }
    $self->logging->log_with_details($c, ($res->{success} ? 'info' : 'warn'), __FILE__, __LINE__,
        'api_workday_end_of_day',
        'stopped=' . scalar(@{ $res->{stopped} || [] })
        . ' hermes=' . scalar(@{ $res->{hermes_signaled} || [] })
        . ' errors=' . scalar(@{ $res->{errors} || [] }));
    $c->res->body(encode_json($res));
}

=head2 api_todo_work_status

GET /api/todo/work_status              — all todos currently being worked (status 5 / open log)
GET /api/todo/work_status?record_id=N  — one todo's work-status report

Read-only. Status 5 = being worked. Used by agents before Start/Stop/Done and
to recover a leftover open log. Same payload shape as open_log already_active.

=cut

sub api_todo_work_status :Path('todo/work_status') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'read', defer_site => 1) or return;

    unless (($c->req->method || '') =~ /^(GET|HEAD)$/i) {
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'GET only' }));
        return;
    }

    my $record_id = $c->req->query_parameters->{record_id}
                 || $c->req->params->{record_id};
    if ($record_id) {
        $self->_api_todo_guard($c, $gate, $record_id, 'read') or return;
    } else {
        # The site-wide list cannot be filtered per owner, so own_only callers need a record_id.
        my $r = $self->_api_authorize($c, $gate, module => 'todo', action => 'read', sitename => _api_request_site($c)) or return;
        if ($r->{own_only}) {
            $self->_json_error($c, 403, 'Your role may only read its own todos: pass record_id', 'own_only');
            return;
        }
    }

    my $res = eval {
        Comserv::Util::TodoLog->work_status($c,
            record_id => ($record_id ? $record_id : undef),
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        unless ($res && $res->{graceful}) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_todo_work_status',
                "Failed work_status" . ($record_id ? " for todo $record_id" : '') . ": $err");
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_todo_work_status',
                "work_status graceful" . ($record_id ? " for todo $record_id" : '') . ": $err");
        }
        $c->res->body(encode_json({ success => 0, error => "$err", graceful => ($res && $res->{graceful}) ? 1 : 0 }));
        return;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_work_status',
        $record_id
            ? "work_status todo $record_id status=" . ($res->{todo_status} // '') . " active=" . ($res->{active} // 0)
            : "work_status list count=" . ($res->{count} // 0));
    $c->res->body(encode_json($res));
}

=head2 api_todo_open_log

POST /api/todo/open_log  { record_id, actor?, username?, notes? }
Opens a work log for a todo (status -> 5). Mirrors Todo::open_log SQL.
If the todo is already being worked (status 5 / open log), returns
already_active=1 and does NOT stop the session.

IDENTITY CONTRACT: the caller MUST self-identify via C<actor> (legacy alias C<username>).
The default is the neutral string C<api> so no single agent (Hermes, the in-app AI editor,
a future Android/iOS app, or an external ENcy integrator) impersonates another actor or the
site owner. Pass C<actor> explicitly; do not rely on the default for attributable work.

=cut

sub api_todo_open_log :Path('todo/open_log') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;

    my $data = $self->_api_json_body($c);
    my $record_id = $data->{record_id};
    unless ($record_id) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Missing record_id' }));
        return;
    }
    $self->_api_todo_guard($c, $gate, $record_id, 'update') or return;
    my $body_actor = $data->{actor} // $data->{username};
    my $username   = _api_actor($gate, $body_actor);
    my $via_note   = _api_via_note($gate, $body_actor);

    # Clock lives inside TodoLog (UTC HMS + viewer today).
    my $res = eval {
        Comserv::Util::TodoLog->toggle_start($c,
            record_id => $record_id,
            username  => $username,
            summary   => ($data->{summary} // ''),
            note      => $via_note,
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        unless ($res && $res->{graceful}) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_todo_open_log',
                "Failed open_log for todo $record_id: $err");
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_todo_open_log',
                "open_log graceful for todo $record_id: $err");
        }
        $c->res->body(encode_json({ success => 0, error => "$err" }));
        return;
    }
    if (($res->{action} // '') eq 'already_active' || $res->{already_active}) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_open_log',
            "Start skipped — todo $record_id already being worked (status 5, log_id=" . ($res->{log_id}//0) . ")");
        $c->res->body(encode_json({
            success => 1, already_active => 1, todo_status => ($res->{todo_status} // 5),
            log_id => ($res->{log_id}//0), actor => ($res->{actor}//''),
            start_time => ($res->{start_time}//''), subject => ($res->{subject}//''),
        }));
        return;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_open_log',
        "Log opened for todo $record_id by $username ($via_note) (log_id=$res->{log_id})");
    $c->res->body(encode_json({ success => 1, log_id => ($res->{log_id} // 0),
                                todo_status => ($res->{todo_status} // 5), already_active => 0 }));
}

=head2 api_todo_close_log

POST /api/todo/close_log  { record_id, notes?, username? }
Closes an open work log (status -> 3) and sets todo back to IN PROGRESS (2).
Mirrors Todo::close_log SQL.

=cut

sub api_todo_close_log :Path('todo/close_log') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;

    my $data = $self->_api_json_body($c);
    my $record_id = $data->{record_id};
    unless ($record_id) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Missing record_id' }));
        return;
    }
    $self->_api_todo_guard($c, $gate, $record_id, 'update') or return;
    my $body_actor = $data->{actor} // $data->{username};
    my $username   = _api_actor($gate, $body_actor);
    my $via_note   = _api_via_note($gate, $body_actor);
    my $notes      = $data->{notes} // '';

    # Clock lives inside TodoLog (UTC HMS + viewer today).
    my $res = eval {
        Comserv::Util::TodoLog->close_log($c,
            record_id => $record_id,
            username  => $username,
            summary   => ($notes // ''),
            note      => $via_note,
            lock_date => $data->{lock_date},
            # Corrected end time: the caller supplies the real or estimated
            # minutes (session evidence, or the day end as a last resort). Without
            # it the clock bills elapsed time, capped at one day.
            duration_mins => $data->{duration_mins},
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        if ($res && $res->{graceful}) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_todo_close_log',
                "close_log graceful for todo $record_id: $err");
            $c->res->status(200);
            $c->res->body(encode_json({ success => 0, graceful => 1, error => "$err" }));
        } else {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_todo_close_log',
                "Failed close_log for todo $record_id: $err");
            $c->res->body(encode_json({ success => 0, error => "$err" }));
        }
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_close_log',
        $res->{recovered}
            ? "Recovered stuck status 5 -> 2 for todo $record_id (no open log)"
            : "Closed log $res->{log_id} for todo $record_id ($res->{duration_mins} min) by $username ($via_note)");
    $c->res->body(encode_json({ success => 1, duration_mins => ($res->{duration_mins} // 0),
                                todo_status => ($res->{todo_status} // 2),
                                recovered => ($res->{recovered} ? 1 : 0) }));
}

=head2 api_todo_done_with_log

POST /api/todo/done_with_log  { record_id, notes?, username? }
Closes an open log (if any) AND marks the todo DONE (status 3).
Mirrors Todo::done_with_log SQL.

=cut

sub api_todo_done_with_log :Path('todo/done_with_log') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;

    my $data = $self->_api_json_body($c);
    my $record_id = $data->{record_id};
    unless ($record_id) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Missing record_id' }));
        return;
    }
    $self->_api_todo_guard($c, $gate, $record_id, 'update') or return;
    my $body_actor = $data->{actor} // $data->{username};
    my $username   = _api_actor($gate, $body_actor);
    my $via_note   = _api_via_note($gate, $body_actor);
    my $notes      = $data->{notes} // '';

    # Clock lives inside TodoLog (UTC HMS + viewer today).
    my $res = eval {
        Comserv::Util::TodoLog->done_with_log($c,
            record_id => $record_id,
            username  => $username,
            summary   => ($notes // ''),
            note      => $via_note,
            lock_date => $data->{lock_date},
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_todo_done_with_log',
            "Failed done_with_log for todo $record_id: $err");
        $c->res->body(encode_json({ success => 0, error => "$err" }));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_done_with_log',
        "Todo $record_id marked done by $username ($via_note) (log closed if open)");
    $c->res->body(encode_json({
        success => 1,
        log_closed => ($res->{log_closed} ? 1 : 0),
        todo_status => ($res->{todo_status} // 3),
        already_done => ($res->{already_done} ? 1 : 0),
    }));
}

=head2 _api_json_body

Read and JSON-decode the request body (best-effort). Returns a hashref.

=cut

sub _api_json_body {
    my ($self, $c) = @_;
    my $body_fh = $c->req->body;
    my $body    = $body_fh ? do { local $/; <$body_fh> } : '';
    my $data;
    eval { require JSON; $data = JSON::decode_json($body) if $body; };
    return $data && ref($data) eq 'HASH' ? $data : {};
}

# ----------------------------------------------------------------------------
# AI "Top 5" for the Focus Queue (project 240 TODOLIST-UI / Phase 5b)
#
# Returns the 5 items the AI judges most worth doing next, each with a
# one-line rationale. The AI reasons over BOTH planning sources, combined:
#
#   (a) open todos — the FULL scored CSC-open set (top 50 by ap_score), and
#   (b) plan docs  — BOTH the on-disk root/Documentation/*.tt/* plan corpus AND
#                    the DB DailyPlan rows (planning-system plans + their open
#                    phase todos).
#
# The AI is asked to return up to 5 picks. Each pick is either a real todo
# ({"record_id": <int>, ...}) it can link to, or a plan-doc-only next step
# ({"plan_item": {...}, ...}) that has no todo yet — surfaced as advisory text,
# never mutated. The selection is INDEPENDENT of the Focus Queue's Role/Site/
# Project filter toggles. Advisory only: never reorders, closes, or mutates.
#
# Reuses the existing AI2 provider (Model::AI2::Provider::Ollama) so there is
# no second AI path. Default model = curated local Ollama; if unavailable,
# fall back to the Router's default model.
# ----------------------------------------------------------------------------

use File::Find ();
use Encode     ();

sub api_focus_top5 :Path('focus/top5') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    unless (_api_local_ok($c)) { _api_log_unauthorized($c); return; }

    my $data = $self->_api_json_body($c);
    my $req_model = $data->{model} // '';
    $req_model =~ s/^\s+|\s+$//g;
    my $now_epoch = time();

    # ── Resolve which model(s) to ask (honors the UI's explicit choice; falls
    #    back to the chat system's current model so the button works with no
    #    selection). @targets / $can_select / @models feed the tail below. ──
    my @targets;
    my @models;
    my $can_select = 0;
    my $roles = $c->session->{roles} || [];
    if (ref($roles) eq 'ARRAY') { $can_select = grep { $_ =~ /^(admin|developer|editor)$/i } @$roles; }

    my $req_host = $data->{host} // '';
    my @req_models = ref($data->{models}) eq 'ARRAY' ? @{ $data->{models} } : ();
    if (@req_models) {
        for my $m (@req_models) {
            if (ref($m) eq 'HASH' && $m->{name}) {
                push @targets, { name => $m->{name}, host => $m->{host} // '' };
            } elsif (!ref($m) && $m) {
                push @targets, { name => $m, host => '' };
            }
        }
    } elsif ($req_model) {
        push @targets, { name => $req_model, host => $req_host };
    }

    # Build the list of selectable models for the UI (same facade the chat
    # header dropdown uses). Surfaced in the response so the UI can label hosts.
    # Default comes from the chat system's CURRENT model when available; if that
    # is missing we fall back to the shared catalog default (ModelCatalog) rather
    # than a hardcoded localhost Ollama slug.
    my ($def_prov, $def_name) = split(/\|/, _focus_default_model($c), 2);
    my $default_model = $def_name // '';
    my $cfg_host      = 'localhost';
    my $ai_facade     = eval { $c->model('AI') };
    if ($ai_facade) {
        my ($host, $port, $cur, $inst) = eval { $ai_facade->get_current_config($c, $can_select) };
        $cfg_host      = $host      if $host;
        $default_model = $cur       if $cur;
        if ($inst && ref($inst) eq 'ARRAY') {
            for my $m (@$inst) {
                my $n = ref($m) ? ($m->{name} // $m->{model} // $m) : $m;
                push @models, { name => $n, provider => 'ollama', host => $host } if $n;
            }
        }
        my @ext = _focus_external_models($c);
        for my $m (@ext) {
            push @models, { name => $m->{name}, provider => $m->{provider} // 'external',
                            label => $m->{label} // ($m->{name} // ''), host => '' };
        }
    }
    # Default the target to the chat system's current model when none passed.
    # Only when it is a real (non-empty) model — never invent one.
    unless (@targets || !$default_model) {
        push @targets, { name => $default_model, host => '' };
    }
    push @models, { name => $default_model, provider => 'ollama', host => $cfg_host }
        if $default_model && !($default_model eq ($models[0]{name} // '') && @models);
    my %seen; @models = grep { !$seen{ $_->{name} }++ } @models;

    # ── Delegate the AI work to Model::AI2::FocusTune (the SAME brain the
    #    Chat-with-AI focustune agent uses). One implementation, two callers. ──
    my $tune = $c->model('AI2::FocusTune');
    my ($top, $rbid) = $tune->gather_candidates($c, $now_epoch);
    my @plan_docs = $tune->plan_docs($c);
    my ($system, $user_prompt) = $tune->build_prompt($c, $top, \@plan_docs);

    my @results;
    for my $tgt (@targets) {
        push @results, $tune->run_one($c, $tgt, $system, $user_prompt, $can_select);
    }

    my @parsed_results = map { $tune->parse_result($c, $_, $top, $rbid, $now_epoch) } @results;
    my $payload = $parsed_results[0];
    $payload->{models} = \@models;
    $payload->{note}   = 'Advisory + tuning preview only — does not reorder, close, or mutate any todo or plan. Independent of Focus Queue filters. Reads both plan docs and the todo system.'
                        . (@targets > 1 ? ' Batch comparison of ' . scalar(@targets) . ' models.' : '');
    if (@targets > 1) {
        $payload->{results} = \@parsed_results;
    }
    $c->res->body(encode_json($payload));
}

# ----------------------------------------------------------------------------
# GET /api/focus/models — list the models the AI Focus-Tune picker can offer.
# Uses Comserv::Model::AI (the SAME facade the chat-header model dropdown uses)
# so this reflects every actually-available model, not a guessed localhost list.
# Local-network bypass.
# ----------------------------------------------------------------------------

sub api_focus_models :Path('focus/models') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    unless (_api_local_ok($c)) { _api_log_unauthorized($c); return; }

    my @models;
    my $can_select = 0;
    my $roles = $c->session->{roles} || [];
    if (ref($roles) eq 'ARRAY') { $can_select = grep { $_ =~ /^(admin|developer|editor)$/i } @$roles; }

    eval {
        my $ai = $c->model('AI');
        # Installed Ollama models (what the chat header shows).
        my ($host, $port, $current_model, $installed) = $ai->get_current_config($c, $can_select);
        if ($installed && ref($installed) eq 'ARRAY') {
            for my $m (@$installed) {
                my $n = ref($m) ? ($m->{name} // $m->{model} // $m) : $m;
                next unless $n;
                push @models, { name => $n, provider => 'ollama', host => $host };
            }
        }
        # External (Grok/xAI, OpenRouter, ...) models — sourced from the SAME
        # live catalog the chat dropdown uses (Model::AI2::Router::get_available_models),
        # which does a real list_models() call against each provider's API. This
        # is the dynamic list: it reflects what the provider actually offers for
        # the configured key, not a stale DB snapshot. No hardcoded fallback.
        my @ext = _focus_external_models($c);
        for my $m (@ext) {
            push @models, { name => $m->{name}, provider => $m->{provider} // 'external',
                            label => $m->{label} // ($m->{name} // '') };
        }
    };
    my %seen; @models = grep { !$seen{ $_->{name} }++ } @models;
    # Attach real per-token pricing (USD per 1M) from the live Router catalog so
    # the picker can show cost like the chat dropdown does. Keyed by provider|name.
    my %price_by_model;
    my $price_src;
    eval { $price_src = $c->model('AI2::Router')->get_available_models($c); };
    $price_src = undef if $@;
    if ($price_src && ref($price_src) eq 'ARRAY') {
        for my $m (@$price_src) {
            next unless $m && ref($m) eq 'HASH' && $m->{name};
            my $svc  = $m->{provider} // '';
            my $key  = "$svc|" . $m->{name};
            $price_by_model{$key} = {
                price_prompt     => ($m->{price_prompt}     // 0) + 0,
                price_completion => ($m->{price_completion} // 0) + 0,
                price_tier       => $m->{price_tier} // '',
                free             => ($m->{free} || (($m->{name} // '') =~ /:free$/)) ? 1 : 0,
                local            => ($svc eq 'ollama') ? 1 : 0,
            };
        }
    }
    for my $m (@models) {
        my $k = ($m->{provider} // '') . '|' . $m->{name};
        if (my $p = $price_by_model{$k}) {
            $m->{price_prompt}     = $p->{price_prompt};
            $m->{price_completion} = $p->{price_completion};
            $m->{price_tier}       = $p->{price_tier};
            $m->{free}             = $p->{free};
            $m->{local}            = $p->{local};
        }
    }
    # The pre-selected default MUST be one of the dynamic models we just listed —
    # never a hardcoded slug that isn't actually an option. Prefer the shared
    # catalog default, but only if it is present in the live list; otherwise fall
    # back to the first listed (dynamic) model. Surfaced as `default` so the JS
    # picker pre-checks the right option instead of inventing one client-side.
    my $default = '';
    my $cat_def = _focus_default_model($c);
    if ($cat_def && $cat_def =~ /\|/) {
        my (undef, $cn) = split(/\|/, $cat_def, 2);
        if (grep { $_->{name} eq $cn } @models) { $default = $cat_def; }
        elsif ($cn && $cat_def =~ /^openrouter\|/) {
            # Guest default must be selectable even if the OpenRouter list
            # fetch timed out this request. Model is a live :free slug.
            unshift @models, {
                name => $cn, provider => 'openrouter', label => $cn, free => 1,
            };
            $default = $cat_def;
        }
    }
    unless ($default) {
        $default = (@models && $models[0]{provider})
            ? ($models[0]{provider} . '|' . $models[0]{name}) : '';
    }
    $c->res->body(encode_json({ success => 1, models => \@models, default => $default }));
}

# ============================================================================
# TodoRank agent endpoints (project #287 TODOAGENT, plan
# Documentation/TodoRankAgentPlan.tt Phases 1-tail/3/4). All AI work delegates
# to Model::AI2::TodoRank. DRY-RUN BY DEFAULT: pass {"apply": true} to write.
# ============================================================================

# GET /api/todo/duplicates?sitename=CSC — normalized-subject grouping of open
# todos (plan Phase 1 helper). Read-only; never deletes anything.
sub api_todo_duplicates :Path('todo/duplicates') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    unless (_api_local_ok($c)) { _api_log_unauthorized($c); return; }

    my $req = $c->req->params;
    my $site = $req->{sitename} || $c->stash->{SiteName} || 'CSC';
    my %groups;
    eval {
        my $schema = $c->model('DBEncy')->schema;
        my @rows = $schema->resultset('Todo')->search(
            { sitename => $site, status => { -not_in => [3, 4, '3', '4'] } },
            { columns => [qw(record_id subject project_id priority status)],
              order_by => { -asc => 'record_id' }, rows => 2000 },
        )->all;
        for my $t (@rows) {
            my $subj = lc($t->subject // '');
            $subj =~ s/[^a-z0-9]+/ /g;
            $subj =~ s/^\s+|\s+$//g;
            next unless length $subj > 8;   # too-short subjects group everything
            push @{ $groups{$subj} }, {
                record_id  => $t->record_id,
                subject    => $t->subject // '',
                project_id => $t->project_id,
                priority   => $t->priority,
                status     => $t->status,
            };
        }
    };
    if ($@) {
        $self->_json_error($c, 500, "duplicate scan failed: $@", 'scan_failed');
    }
    my @dupes = grep { @{ $_->{todos} } > 1 }
                map { { key => $_, todos => $groups{$_} } } sort keys %groups;
    $self->_json_ok($c, {
        success       => 1,
        sitename      => $site,
        groups        => \@dupes,
        group_count   => scalar(@dupes),
        note          => 'Advisory only — duplicates are FLAGGED for human merge, never auto-deleted.',
    });
}

# POST /api/todo/rank — the TodoRank coordinator (plan Phase 3).
# Body: { sitename?, project_id?, model | models[], apply? (default false), limit? }
# Lists open todos scoped to the branch/site/project, batches them (~15),
# asks the model per batch, and returns per-record proposals + a diff of what
# WOULD change. With apply:true it writes only differing values as
# last_mod_by='ai-todorank'. Never closes/deletes rows; status=5 dates frozen.
sub api_todo_rank :Path('todo/rank') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;

    my $data = $self->_api_json_body($c);
    my $apply = ($data->{apply} && "$data->{apply}" eq '1') ? 1 : 0;
    {
        # Ranking touches many todos of a site: read for a dry run, update to apply.
        # own_only roles are refused (the batch is not limited to their records).
        my $rsite = (defined $data->{sitename} && !ref $data->{sitename} && $data->{sitename} ne '')
            ? $data->{sitename} : _api_request_site($c);
        my $r = $self->_api_authorize($c, $gate, module => 'todo', action => ($apply ? 'update' : 'read'),
            sitename => $rsite) or return;
        if ($r->{own_only}) {
            $self->_json_error($c, 403, 'Ranking covers other users\' todos; your role is limited to its own', 'own_only');
            return;
        }
    }
    if ($apply) {
        my $body_actor = $data->{actor} // $data->{username};
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_rank',
            'todo/rank apply=1 requested by ' . _api_log_name(_api_actor($gate, $body_actor))
            . ' (' . _api_via_note($gate, $body_actor) . ')');
    }

    # Resolve target model(s): same contract as /api/focus/top5.
    my @targets;
    if (ref($data->{models}) eq 'ARRAY') {
        for my $m (@{ $data->{models} }) {
            push @targets, ref($m) ? { name => $m->{name}, host => $m->{host} // '' }
                                   : { name => "$m", host => '' } if ref($m) ? $m->{name} : $m;
        }
    }
    elsif (my $one = ($data->{model} // '') =~ s/^\s+|\s+$//gr) {
        push @targets, { name => $one, host => $data->{host} // '' };
    }
    unless (@targets) {
        $self->_json_error($c, 400, 'Missing required field: model (or models[])', 'validation_error');
    }

    my $rank = eval { $c->model('AI2::TodoRank') };
    unless ($rank) {
        $self->_json_error($c, 500, 'AI2::TodoRank model not available', 'model_missing');
    }

    # Branch/SiteName/role context: which branch instance am I serving, which
    # coordination project owns it, who is asking. The agent ranks SITE
    # OPERATIONS for this SiteName only — no git, no cross-site view.
    my $bctx  = $rank->branch_context($c);
    my @roles = ref($c->session->{roles}) eq 'ARRAY' ? @{ $c->session->{roles} } : ();

    my ($rows, $rbid) = $rank->gather_todos($c,
        sitename  => $data->{sitename},
        project_id=> $data->{project_id} // $bctx->{project_id},
    );
    unless (@$rows) {
        $self->_json_ok($c, { success => 1, message => 'No open todos matched the scope',
                              batches => 0, results => [], dry_run => \!$apply });
    }

    my $limit = ($data->{limit} && $data->{limit} =~ /^\d+$/) ? $data->{limit} : 200;
    @$rows = @$rows[0 .. ($#$rows < $limit - 1 ? $#$rows : $limit - 1)];

    # apply=1 writes to every todo in the batch: each STORED todo must pass the
    # update check for its own site. If any fails the whole apply is refused
    # (nothing written, no AI call), and the refused record_ids are reported.
    if ($apply && !$gate->{lan}) {
        my $schema = $c->model('DBEncy');
        my @denied;
        for my $row (@$rows) {
            my $rid = $row->{record_id};
            my $t = (defined $rid && $rid =~ /^\d+$/) ? eval { $schema->resultset('Todo')->find($rid) } : undef;
            my $r = Comserv::Util::AccessCheck->check($schema,
                user => { user_id => $gate->{user_id}, username => $gate->{username}, roles => $gate->{roles} },
                module => 'todo', action => 'update', sitename => ($t ? ($t->sitename // '') : ''),
                record => $t, token => $gate->{token});
            push @denied, $rid unless $t && $r->{ok};
        }
        if (@denied) {
            my @shown = map { _api_log_name($_) } @denied[0 .. ($#denied < 49 ? $#denied : 49)];
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_todo_rank',
                'todo/rank apply refused for ' . _api_log_name($gate->{username}) . ': ' . scalar(@denied)
                . ' todo(s) not allowed: ' . join(',', @shown));
            $c->res->status(403);
            $c->res->body(encode_json({ success => 0, code => 'forbidden',
                error => 'apply refused: you may not update ' . scalar(@denied) . ' of the todos in scope (nothing was written)',
                denied_record_ids => \@shown }));
            $c->detach();
        }
    }

    my @all_changes;
    my $total_proposed = 0;
    my @batch_errors;
    my $bs = eval { $rank->can('BATCH_SIZE') } ? Comserv::Model::AI2::TodoRank->BATCH_SIZE : 15;
    my %pctx = (
        sitename     => $data->{sitename} // $rank->_sitename($c),
        branch       => $bctx->{branch},
        project_name => $bctx->{project_name},
        roles        => \@roles,
    );
    while (@$rows) {
        my @batch = splice(@$rows, 0, $bs);
        my ($system, $user_prompt) = $rank->build_prompt(\@batch, \%pctx);
        my $res = $rank->run_batch($c, $targets[0], $system, $user_prompt);
        unless ($res && $res->{success}) {
            push @batch_errors, ($res && $res->{error}) || 'AI ranking unavailable';
            next;
        }
        my $parsed = $rank->parse_result($res, [ map { $_->{record_id} } @batch ]);
        $total_proposed += scalar keys %{ $parsed->{proposals} };
        my $applied = $rank->apply_proposals($c, $rbid, $parsed->{proposals},
                                             apply => $apply, model => $targets[0]{name});
        push @all_changes, @{ $applied->{changed} };
    }

    $self->_json_ok($c, {
        success        => \1,
        model          => $targets[0]{name},
        sitename       => $pctx{sitename},
        branch         => $bctx->{branch},
        project_id     => $bctx->{project_id},
        project_name   => $bctx->{project_name},
        requester_roles=> \@roles,
        scoped_todos   => 0 + (scalar keys %$rbid),
        proposed       => $total_proposed,
        changed        => \@all_changes,
        change_count   => scalar(@all_changes),
        batch_errors   => \@batch_errors,
        applied        => $apply ? \1 : \0,
        dry_run        => $apply ? \0 : \1,
        note           => 'DRY-RUN by default: changed[] shows what WOULD be written. '
                        . 'Re-post with {"apply":true} after review. Writes are attributed to ai-todorank.',
    });
}

# Gather the plan-doc context for api_focus_top5: BOTH the on-disk planning
# corpus (root/Documentation/**/*.{tt,md} that look like plan docs) AND the DB
# DailyPlan rows (with their open phase todos). Pure, no mutation; returns an
# array of hashrefs: { title, name, path, plan_id?, status?, open_phase_todos?,
# next_steps? }. The on-disk scan is bounded and best-effort (errors logged).
sub _focus_top5_plan_docs {
    my ($c) = @_;
    my @docs;

    # ── DB DailyPlan rows (planning-system plans) + their open phase todos ──
    eval {
        my $schema = $c->model('DBEncy');
        my @plans  = $schema->resultset('DailyPlan')->search(
            { status => { '!=' => 'completed' } },
            { order_by => { -desc => 'last_modified' }, rows => 50 }
        )->all;
        for my $pl (@plans) {
            my %h = (
                title   => $pl->plan_name,
                name    => $pl->plan_name,
                path    => 'DailyPlan:' . $pl->plan_name,
                plan_id => $pl->id,
                status  => $pl->status,
            );
            # Open phase todos that already exist for this plan.
            my @pt;
            eval {
                my @rows = $schema->resultset('Todo')->search(
                    { plan_id => $pl->id, status => { '!=' => '3' } },
                    { order_by => { -asc => 'priority' }, rows => 200 }
                )->all;
                @pt = map { { record_id => $_->record_id, priority => $_->priority,
                              subject => $_->subject } } @rows;
            };
            $h{open_phase_todos} = \@pt if @pt;
            push @docs, \%h;
        }
    };
    $c->log->warn("api_focus_top5: could not load DailyPlan rows: $@") if $@;

    # ── On-disk planning corpus (root/Documentation/**) ──
    eval {
        my $docs_root = $c->path_to('root', 'Documentation');
        my @tt_files;
        File::Find::find({
            wanted => sub {
                return unless -f $_;
                return unless /\.(tt|md)$/i;
                push @tt_files, $File::Find::name;
            },
            no_chdir => 1,
        }, $docs_root);

        # Bound the scan: cap files and prefer names that look like plan docs.
        my @planish = grep { m{([Pp]lan|roadmap|phase|strategy|design|proposal|todo)}i } @tt_files;
        my @chosen = @planish ? @planish : @tt_files;
        @chosen = @chosen[0 .. 60] if @chosen > 60;

        my $cap_bytes = 4_000;   # per-doc excerpt cap to bound the prompt
        for my $f (@chosen) {
            my $txt;
            eval {
                open my $fh, '<:raw', $f or return;
                local $/; $txt = <$fh>; close $fh;
                # Drop the leading Template-Toolkit META/POD-ish header cruft and
                # HTML tags so the AI sees the plan's prose, not markup.
                $txt =~ s/\[%[^%]*%\]//g;
                $txt =~ s/<[^>]+>//g;
                $txt = Encode::decode('UTF-8', $txt, Encode::FB_DEFAULT) if defined $txt;
                $txt = substr($txt, 0, $cap_bytes) if length($txt) > $cap_bytes;
            };
            next unless defined $txt && length($txt) > 40;
            my $rel = $f;
            $rel =~ s{^\Q$docs_root\E/?}{}i;
            # Pull a terse "next step" list: lines that look like pending work.
            my @steps = map { s/^\s*[-*]\s*//r }
                        grep { /^\s*[-*]\s*\S/ && /next|todo|phase|step|task|implement|add|fix|create|wire/i }
                        split /\n/, $txt;
            push @docs, {
                title => $rel,
                name  => $rel,
                path  => 'Documentation/' . $rel,
                next_steps => [ @steps ? @steps[0 .. ($#steps > 9 ? 9 : $#steps)] : () ],
            };
        }
    };
    $c->log->warn("api_focus_top5: could not scan on-disk plan docs: $@") if $@;

    return @docs;
}

# ----------------------------------------------------------------------------
# Local DB diagnostics / admin helpers (localhost-bypassed)
# ----------------------------------------------------------------------------

=head2 api_db_inspect

GET /api/db/inspect - Return current DB connection user, existing application
DB users, and current grants for the runtime DB user.
=cut

sub api_db_inspect :Path('db/inspect') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    unless (_api_local_ok($c)) { _api_log_unauthorized($c); return; }

    my $info = eval { $c->model('DBEncy')->get_connection_info() };
    my $error = $@ || '';

    my ($current_user, $users, $grants);
    if ($info && ref($info) eq 'HASH' && $info->{current_username}) {
        $current_user = $info->{current_username};
        my $dbh = eval { $c->model('DBEncy')->schema->storage->dbh };
        if ($dbh) {
            $users = eval {
                my $sth = $dbh->prepare(
                    "SELECT user, host FROM mysql.user WHERE user IN (?, ?, ?, ?)"
                );
                $sth->execute('comserv_app','comserv_admin','comserv_user',$current_user);
                $sth->fetchall_arrayref({});
            };
            $grants = eval {
                my $sth = $dbh->prepare("SHOW GRANTS");
                $sth->execute();
                $sth->fetchall_arrayref();
            };
        }
    }

    $c->res->body(encode_json({
        success => 1,
        current_user => $current_user,
        connection_info => $info,
        users => $users,
        grants => $grants,
        credentials_diag => {},
        error => ($error ? "$error" : undef),
    }));
}

=head2 api_db_users

GET /api/db/users - List DB user/host entries for the known accounts.
=cut

sub api_db_users :Path('db/users') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    unless (_api_local_ok($c)) { _api_log_unauthorized($c); return; }

    my $dbh = eval { $c->model('DBEncy')->schema->storage->dbh };
    unless ($dbh) {
        $c->res->body(encode_json({ success => 0, error => 'No DB handle' }));
        return;
    }

    my $rows = eval {
        my $sth = $dbh->prepare(
            "SELECT user, host, plugin, password_expired FROM mysql.user WHERE user IN (?, ?, ?)"
        );
        $sth->execute('comserv_app','comserv_admin','shanta_forager');
        $sth->fetchall_arrayref({});
    };

    $c->res->body(encode_json({
        success => 1,
        users => ($rows || []),
        error => ($@ ? "$@" : undef),
    }));
}

=head2 api_db_switch_user

POST /api/db/switch_user  { user, password }
Verifies the given credentials against the live DB host/db, and if they work,
reconnects DBEncy as that user (in-process) and persists it to .env as the
preferred app user. Falls back to the previous working user on failure.
=cut

sub api_db_switch_user :Path('db/switch_user') :Args(0) {
    my ($self, $c) = @_;

    # Accept both JSON API calls and plain form POSTs from /admin.
    my $data = eval { $self->_api_json_body($c) } || {};
    my $is_form = !$data->{user};
    if ($is_form) {
        $data->{user}      = $c->request->params->{user}      // '';
        $data->{return_to} = $c->request->params->{return_to} // '';
    }

    my $return_to = $data->{return_to} // '';

    # Admin users can switch via the /admin page form; local 127.0.0.1 callers
    # can still use the JSON endpoint directly.
    my $is_admin = eval {
        my $auth = Comserv::Util::AdminAuth->new();
        $auth->check_admin_access($c, 'admin_dashboard');
    } ? 1 : 0;
    unless ($is_admin || _api_local_ok($c)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_db_switch_user',
            'Unauthorized switch attempt');
        return $self->_switch_user_response($c, 0, 'admin access required', $return_to);
    }

    my $user = $data->{user} // '';
    my $pass = $data->{password} // '';

    # If no password was supplied, look it up from the dbi/*.json secret file
    # that RemoteDB uses as the source of truth for this workstation.
    unless ($pass) {
        eval {
            require JSON;
            my $home = $ENV{HOME} || '/home/shanta';
            my $secret = "$home/.comserv/secrets/dbi/db_production_mysql.json";
            if (-f $secret) {
                open my $fh, '<', $secret or return;
                local $/; my $raw = <$fh>; close $fh;
                my $data = JSON::decode_json($raw);
                for my $conn_name (keys %$data) {
                    my $cfg = $data->{$conn_name};
                    next unless ref($cfg) eq 'HASH';
                    if (($cfg->{username} // '') eq $user && ($cfg->{password} // '') ne '') {
                        $pass = $cfg->{password};
                        last;
                    }
                }
            }
        };
    }

    unless ($user && $pass) {
        return $self->_switch_user_response($c, 0, 'user not recognised or no stored password', $return_to);
    }

    my $conn = eval { $c->model('DBEncy')->get_connection_info } || {};
    my $host = $conn->{host} || '192.168.1.20';
    my $port = $conn->{port} || 3307;
    my $db   = $conn->{database} || 'ency';

    my $ok = 0;
    my $err = '';
    my $probe = eval {
        require Comserv::Util::DbConfigPassword;
        Comserv::Util::DbConfigPassword->new->test_login(
            { db_type => 'mysql', host => $host, port => $port, database => $db, username => $user },
            $pass
        );
    };
    if ($probe && $probe->{ok}) {
        $ok = 1;
    } else {
        $err = $@ || ($probe && $probe->{error}) || 'authentication failed';
    }

    unless ($ok) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_db_switch_user',
            "Switch to '$user' rejected: $err");
        return $self->_switch_user_response($c, 0, $err, $return_to, { user => $user });
    }

    # Reconnect DBEncy as the new user (in-process). If this fails, fall back.
    my $reconnected = 0;
    eval {
        $reconnected = $c->model('DBEncy')->reconnect_as($c, $user, $pass) ? 1 : 0;
    };
    if (!$reconnected) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_db_switch_user',
            "Switch to '$user' verified but in-process reconnect failed");
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_db_switch_user',
        "Switched active DB user to '$user' (reconnected=$reconnected)");

    return $self->_switch_user_response($c, 1, undef, $return_to, {
        user => $user,
        reconnected => $reconnected,
    });
}

sub _switch_user_response {
    my ($self, $c, $success, $error, $return_to, $extra) = @_;
    $extra ||= {};

    if ($return_to) {
        if ($success) {
            $c->flash->{success_msg} = "Switched active DB user to $extra->{user}.";
        } else {
            $c->flash->{error_msg} = "Could not switch to $extra->{user}: $error";
        }
        $c->response->redirect($return_to);
        return;
    }

    $c->res->content_type('application/json');
    if ($success) {
        $c->res->body(encode_json({ success => 1, switched => 1, %$extra }));
    } else {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => $error, switched => 0 }));
    }
}

=head2 api_db_apply_grants

POST /api/db/apply_grants - Create comserv_app/comserv_admin users and apply
limited DML / DDL grants on the runtime database. Uses the current connection,
so call this while connected as a user with CREATE USER + GRANT privileges.
=cut

sub api_db_apply_grants :Path('db/apply_grants') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    unless (_api_local_ok($c)) { _api_log_unauthorized($c); return; }

    my $data = $self->_api_json_body($c);
    my $app_password   = $data->{app_password}   // $data->{password} // '';
    my $admin_password = $data->{admin_password} // $data->{password} // '';
    unless ($app_password && $admin_password) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'app_password and admin_password required' }));
        return;
    }

    my $dbh = eval { $c->model('DBEncy')->schema->storage->dbh };
    unless ($dbh) {
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => 'Could not get DB handle' }));
        return;
    }

    my $db = eval {
        my $row = $dbh->selectrow_arrayref("SELECT DATABASE()");
        $row ? $row->[0] : '';
    } // '';
    unless ($db) {
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => 'No current database selected' }));
        return;
    }

    my @log;
    my $ok = 1;
    my $err = '';

    # ---- SQL injection guard ------------------------------------------------
    # How the GRANT / CREATE USER SQL is assembled (policy and behaviour are
    # unchanged — only the text construction):
    #   * the database name is the only identifier that comes from outside; it is
    #     validated with Comserv::Util::SqlIdent::check($name) and rejected (400)
    #     when check() returns undef;
    #   * the account names (comserv_app / comserv_admin) and the host ('%') are
    #     fixed constants in this sub, not request input, so they are only quoted;
    #   * every string literal (passwords, user@host identities) is escaped with
    #     SqlIdent::quote_value($dbh, $value), so a quote/backslash can never
    #     terminate the literal and no second statement can be appended.
    require Comserv::Util::SqlIdent;
    unless (Comserv::Util::SqlIdent->can('check') && Comserv::Util::SqlIdent->can('quote_value')) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'api_db_apply_grants', 'Comserv::Util::SqlIdent unavailable - refusing to build GRANT SQL');
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => 'SqlIdent helper unavailable' }));
        return;
    }
    my $_reject = sub {
        my ($what, $value) = @_;
        # Never echo a password back; identifiers are safe to name in the error.
        my $e = "Rejected $what"
              . ($what eq 'password' ? '' : (defined $value ? ": '$value'" : ': undef'))
              . ' (invalid characters or length)';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'api_db_apply_grants', "Rejected $what (invalid identifier/literal)");
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => $e, database => $db, log => \@log }));
        return;
    };

    my $db_ident = Comserv::Util::SqlIdent::check($db);
    return $_reject->('database name', $db) unless defined $db_ident;

    # The two accounts this endpoint provisions (constants, see note above).
    my @accounts = (
        { user => 'comserv_app',   host => '%', password => $app_password,   role => 'app'   },
        { user => 'comserv_admin', host => '%', password => $admin_password, role => 'admin' },
    );

    my (@create_sql, %quoted);
    for my $acct (@accounts) {
        my $pw = Comserv::Util::SqlIdent::quote_value($dbh, $acct->{password});
        return $_reject->('password', '') unless defined $pw;

        # Quoted user@host identity, reused verbatim by CREATE USER and GRANT so
        # both refer to the same account.
        my $who = Comserv::Util::SqlIdent::quote_value($dbh, $acct->{user})
                . '@' . Comserv::Util::SqlIdent::quote_value($dbh, $acct->{host});
        $quoted{ $acct->{role} } = { who => $who, pw => $pw };

        push @create_sql, "CREATE USER IF NOT EXISTS $who IDENTIFIED BY $pw";
    }

    my @statements = (
        @create_sql,
        "GRANT SELECT, INSERT, UPDATE, DELETE ON `$db_ident`.* TO $quoted{app}{who}",
        "GRANT ALL PRIVILEGES ON `$db_ident`.* TO $quoted{admin}{who}",
        "FLUSH PRIVILEGES",
    );

    for my $sql (@statements) {
        my $res = eval { $dbh->do($sql); 1; };
        if ($@ || !$res) {
            $ok = 0;
            $err = $@ || $dbh->errstr || 'unknown';
            push @log, { sql => $sql, ok => 0, error => "$err" };
            last;
        }
        push @log, { sql => $sql, ok => 1 };
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_db_apply_grants',
        "Applied grants for $db: ok=$ok") if $ok;

    $c->res->status($ok ? 200 : 500);
    $c->res->body(encode_json({
        success => $ok,
        database => $db,
        log => \@log,
        error => $ok ? undef : "$err",
    }));
}

# Owner sitename for a write: explicit param, else the related project's
# sitename (3d work stays 3d even if the agent hit workstation/CSC), else
# the request Host's SiteName, else CSC. CSC is the coder, not the default owner.
#
# With ($gate, module => M, action => A) it also refuses (403, detach) a site the
# caller has no permission on (Comserv::Util::AccessCheck). LAN gates unchanged.
sub _sitename_for_write {
    my ($self, $c, $params, $related, $gate, %opt) = @_;
    my $site = $self->_sitename_for_write_pick($c, $params, $related);
    if ($gate && $opt{module}) {
        $self->_api_authorize($c, $gate, %opt, sitename => $site) or return undef;
    }
    return $site;
}

sub _sitename_for_write_pick {
    my ($self, $c, $params, $related) = @_;
    $params //= {};
    my $given = $params->{sitename};
    if (defined $given && !ref $given && $given ne '') {
        return $given;
    }
    if ($related) {
        my $from_proj = eval { $related->sitename };
        if ($@) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                '_sitename_for_write', "related sitename read failed: $@");
        }
        return $from_proj if defined $from_proj && $from_proj ne '';
    }
    my $from_req = $c->stash->{SiteName} || $c->session->{SiteName} || '';
    return $from_req if $from_req ne '';
    return 'CSC';
}

# ----------------------------------------------------------------------------
# Identity for the read-only DB/secrets endpoints (todo API auth plan, step 2)
#
# _api_identity($c) accepts ONLY: (a) a logged-in session user holding an allowed
# role, else (b) a valid Bearer token (ApiTokenValidator: active, not revoked, not
# expired) whose user is active and holds an allowed role. The LAN/localhost bypass
# is deliberately NOT accepted here. On failure it returns undef and leaves
# { status, error, code } in $c->stash->{api_identity_error}.
# ----------------------------------------------------------------------------

our @API_ALLOWED_ROLES = qw(admin developer devops editor);

sub _api_roles_list {
    my ($raw) = @_;
    my @r = ref($raw) eq 'ARRAY' ? @$raw
          : (defined $raw && !ref($raw) ? split(/[\s,;|]+/, $raw) : ());
    return [ grep { length } map { lc } grep { defined && !ref } @r ];
}

sub _api_identity {
    my ($c, %opt) = @_;
    my %ok = map { lc($_) => 1 } @{ $opt{allowed_roles} || \@API_ALLOWED_ROLES };
    my $any = $opt{any_role} ? 1 : 0;   # AccessCheck decides; used by _api_gate with a module
    delete $c->stash->{api_identity_error};

    my $fail = sub {
        my ($status, $error, $code) = @_;
        $c->stash->{api_identity_error} = { status => $status, error => $error, code => $code };
        return undef;
    };

    # (a) browser/app session. Do not create a session just to look for one.
    my $session_denied = 0;
    my $has_session = $c->can('sessionid') ? ($c->sessionid ? 1 : 0) : 1;
    if ($has_session) {
        my $s = $c->session || {};
        if ($s->{username} && $s->{user_id}) {
            my $roles = _api_roles_list($s->{roles});
            if ($any || grep { $ok{$_} } @$roles) {
                return { username => $s->{username}, user_id => $s->{user_id},
                         roles => $roles, via => 'session' };
            }
            $session_denied = 1;
        }
    }

    # (b) Bearer token
    my $auth = $c->req->header('Authorization') // '';
    if ($auth =~ /^Bearer\s+\S/) {
        my $v = Comserv::Util::ApiTokenValidator->validate_from_request($c);
        unless ($v->{valid}) {
            my $code = $v->{code} || 401;
            my $status = $code == 403 ? 403 : $code == 500 ? 500 : 401;
            return $fail->($status, $v->{error} || 'Authentication required', 'unauthorized');
        }
        my $row  = eval { $c->model('DBEncy')->resultset('ApiToken')->find($v->{api_token_id}) };
        my $user = $row ? eval { $row->user } : undef;
        return $fail->(403, 'Token user not found', 'forbidden') unless $user;
        return $fail->(403, 'Token user is not active', 'forbidden')
            if lc($user->status // '') ne 'active';
        my $roles = _api_roles_list($user->roles);
        return $fail->(403, 'Token user has no role permitted for this endpoint', 'forbidden')
            unless $any || grep { $ok{$_} } @$roles;
        my $scope = Comserv::Util::AccessCheck->token_scope($c->model('DBEncy'), $row->id, sub {
            Comserv::Util::Logging->instance->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_identity', $_[0]) });
        my $tname = defined $v->{token_name} && length $v->{token_name} ? $v->{token_name} : $v->{api_token_id};
        $tname =~ s/[^A-Za-z0-9_.\-]/_/g;
        return { username => $user->username, user_id => $user->id,
                 roles => $roles, via => "token:$tname", token => $scope };
    }

    return $fail->(403, 'Your account has no role permitted for this endpoint', 'forbidden') if $session_denied;
    return $fail->(401, 'Authentication required: log in, or send Authorization: Bearer <token>', 'unauthorized');
}

# Controller-side wrapper: returns the identity, or sends the JSON error and detaches.
sub _api_require_identity {
    my ($self, $c, %opt) = @_;
    my $id = _api_identity($c, %opt);
    return $id if $id;
    my $e = $c->stash->{api_identity_error} || { status => 401, error => 'Authentication required', code => 'unauthorized' };
    $c->res->header('WWW-Authenticate' => 'Bearer') if $e->{status} == 401;
    my $route = '/' . ($c->req->path // '');
    $route =~ s/[^A-Za-z0-9_\/.\-]/?/g;
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_api_require_identity',
        "API identity refused ($e->{status}) for $route from " . ($c->req->address // '?'));
    $self->_json_error($c, $e->{status}, $e->{error}, $e->{code});
}

sub _api_log_name { my ($s) = @_; $s = '' unless defined $s; $s =~ s/[^A-Za-z0-9_.:\-]/?/g; return substr($s, 0, 64) }

=head2 api_db_read

GET /api/db/read?table=<name>&filter=<col>[__op]:<value>[,...]&columns=a,b&limit=&offset=&order=col[:desc]&total=1

Read-only SELECT through DBIC with bind parameters. Auth: session user or Bearer token
with a role of admin/developer/devops/editor (no LAN bypass). Table and column names are
checked against the live schema, blocked tables are refused, secret-looking columns are
returned as C<***masked***> and cannot be filtered or ordered on. Without C<table> it
lists the readable tables. See Comserv::Util::ApiDbRead for the allow/deny lists.

=cut

sub api_db_read :Path('db/read') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    $c->res->header('Cache-Control' => 'no-store');

    my $method = uc($c->req->method // '');
    unless ($method eq 'GET' || $method eq 'HEAD') {
        $c->res->header('Allow' => 'GET, HEAD');
        $self->_json_error($c, 405, 'GET only', 'method_not_allowed');
    }

    my $id = $self->_api_require_identity($c);

    my $q = $c->req->query_parameters || {};
    my %p = map { $_ => $q->{$_} } qw(table filter columns limit offset order total);

    my $schema = eval { $c->model('DBEncy')->schema };
    $self->_json_error($c, 500, 'Database not available', 'db_unavailable') unless $schema;

    my $res = eval { Comserv::Util::ApiDbRead->query($schema, \%p) };
    my $err = $@;
    my $who = _api_log_name($id->{username});
    my $via = _api_log_name($id->{via});
    my $tname = _api_log_name(ref $p{table} ? '' : $p{table});

    if ($err) {
        if (ref $err eq 'HASH') {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_db_read',
                "api_db_read user=$who via=$via table=$tname refused status=$err->{status} code=$err->{code}");
            $self->_json_error($c, $err->{status}, $err->{error}, $err->{code});
        }
        my $short = substr("$err", 0, 200);
        $short =~ s/\s+/ /g;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_db_read',
            "api_db_read user=$who via=$via table=$tname query failed: $short");
        $self->_json_error($c, 500, 'Query failed', 'query_failed');
    }

    my $nrows = $res->{tables} ? scalar(@{ $res->{tables} }) : $res->{count};
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_db_read',
        sprintf("api_db_read user=%s via=%s table=%s columns_req=%d filter_cols=[%s] rows=%d",
            $who, $via, ($res->{tables} ? '(list)' : $tname),
            ($res->{columns_requested} // 0),
            join(',', map { _api_log_name($_) } @{ $res->{filter_columns} || [] }),
            $nrows));

    $c->res->status(200);
    $c->res->body(encode_json({ success => \1, %$res }));
    $c->detach();
}

=head2 api_secrets_compare

GET /api/secrets/compare?name=cloudflare

Returns only C<{ name, source, length, same_as_file }> for the named secret (db|file|env|none).
Never the value, a prefix, a suffix or a hash. Auth: session user or Bearer token whose user
has role admin, developer or devops.

=cut

sub api_secrets_compare :Path('secrets/compare') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    $c->res->header('Cache-Control' => 'no-store');

    my $method = uc($c->req->method // '');
    unless ($method eq 'GET' || $method eq 'HEAD') {
        $c->res->header('Allow' => 'GET, HEAD');
        $self->_json_error($c, 405, 'GET only', 'method_not_allowed');
    }

    my $id = $self->_api_require_identity($c, allowed_roles => [qw(admin developer devops)]);

    my $name = ($c->req->query_parameters || {})->{name};
    unless (Comserv::Util::ApiSecretCompare->allowed_name($name)) {
        $self->_json_error($c, 400, 'Unknown secret name (allowed: ' . join(', ', sort keys %Comserv::Util::ApiSecretCompare::NAMES) . ')', 'unknown_secret_name');
    }

    my $dbh = eval { $c->model('DBEncy')->schema->storage->dbh };
    my $res = eval { Comserv::Util::ApiSecretCompare->compare($name, dbh => $dbh) };
    unless ($res) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_secrets_compare',
            "api_secrets_compare name=$name failed");
        $self->_json_error($c, 500, 'Compare failed', 'compare_failed');
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_secrets_compare',
        sprintf("api_secrets_compare user=%s via=%s name=%s source=%s length=%d",
            _api_log_name($id->{username}), _api_log_name($id->{via}), $name, $res->{source}, $res->{length}));

    $c->res->status(200);
    $c->res->body(encode_json({ success => \1, %$res }));
    $c->detach();
}

=head2 api_app_version

GET /api/app/version - Public version metadata for the Android app updater.

Returns: { success, versionCode, versionName, apkUrl, releaseNotes }

No auth required (clients hit this before login to decide whether to update).
=cut

sub api_app_version :Path('app/version') :Args(0) {
    my ($self, $c) = @_;
    my $id = _app_live_identity($c);
    my $client_ip = eval { $c->req->address } || '';
    my $server = eval {
        require Comserv::Util::Logging;
        Comserv::Util::Logging->get_system_identifier();
    } || $id->{workflow};

    # The APK on the NFS share is the only build artifact that exists; its
    # version.json is written by the Android gradle publish, not by an agent.
    # Read that one first. Never advertise a checkout versionCode higher than
    # the published stamp: the phone updates only when versionCode is strictly
    # greater, and Android will not install a lower code. Hand-bumping the
    # git copy (Hermes did this) makes the update badge stick on an APK that
    # is not actually newer.
    my $nfs_path = '/data/nfs/inventory-apks/version.json';
    my $checkout = $c->path_to('root/static/app/version.json')->stringify;
    my $path = (-r $nfs_path) ? $nfs_path : $checkout;
    my $json_data = {};
    if (-r $path) {
        local $/;
        open my $fh, '<', $path;
        my $raw = <$fh>;
        close $fh;
        $json_data = eval { decode_json($raw) } || {};
    }

    # A published stamp that post-dates the APK it advertises was not written by
    # the gradle publish (that copies the APK first, then writes the stamp a
    # second later). A hand-edited stamp has already put the update badge on a
    # build that was not newer, so withhold it: no update beats a false one.
    if (($path // '') eq $nfs_path) {
        my $apk = '/data/nfs/inventory-apks/ComservInventory.apk';
        if (-r $apk) {
            my $skew = (stat($nfs_path))[9] - (stat($apk))[9];
            if ($skew > 600) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_app_version',
                    "published version.json is ${skew}s newer than the APK it advertises; withholding versionCode "
                    . ($json_data->{versionCode} // '?') . ' (hand edit of the stamp?)');
                $json_data->{versionCode}  = 0;
                $json_data->{versionName}  = '0.0.0';
                $json_data->{releaseNotes} = 'Update withheld: the published stamp does not match the published APK.';
            }
        }
    }

    # A hand-edited checkout copy must not outrun the published stamp.
    if (-r $nfs_path && -r $checkout) {
        my $git_code = eval {
            local $/;
            open my $gfh, '<', $checkout or die $!;
            my $graw = <$gfh>;
            close $gfh;
            my $g = decode_json($graw);
            $g->{versionCode} // 0;
        } || 0;
        my $pub_code = $json_data->{versionCode} // 0;
        if ($git_code && $pub_code && $git_code != $pub_code) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_app_version',
                "checkout version.json code $git_code ignored; serving published $pub_code from $path");
        }
    }

    $json_data->{serverInfo} = {
        domain   => eval { $c->req->uri->host } || 'dev.computersystemconsulting.ca',
        clientIp => $client_ip,
        server   => $server,
        workflow => $id->{workflow},
        git      => $id->{label},
        dbEnv    => ($ENV{DATABASE_ENVIRONMENT} || 'PRODUCTION'),
    };

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json($json_data));
    $c->detach();
}

sub api_inventory_item_by_barcode_alt :Path('inventory/item_by_barcode') :Args(0) {
    my ($self, $c) = @_;
    my $barcode = $c->req->param('barcode') || $c->req->param('upc') || '';
    $barcode =~ s/^\s+|\s+$//g;

    unless ($barcode) {
        $c->res->status(400);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => \0, error => 'Barcode parameter required' }));
        $c->detach();
    }

    my $item = eval { $c->model('DBEncy')->resultset('InventoryItem')->find({ barcode => $barcode }) };
    if ($item) {
        $c->res->status(200);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({
            success => \1,
            source  => 'comserv_db',
            item    => {
                id          => $item->id,
                sku         => $item->sku,
                name        => $item->name,
                category    => $item->category,
                description => $item->description,
                barcode     => $item->barcode,
                image_path  => $item->image_path
            }
        }));
        $c->detach();
    }

    require HTTP::Tiny;
    my $http = HTTP::Tiny->new(timeout => 5);
    my $off_url = "https://world.openfoodfacts.org/api/v0/product/$barcode.json";
    my $res = $http->get($off_url);
    if ($res->{success} && $res->{content}) {
        my $map = eval { decode_json($res->{content}) };
        if ($map && $map->{status} && $map->{status} == 1) {
            my $p = $map->{product} || {};
            my $pname = $p->{product_name_en} || $p->{product_name} || '';
            my $pcat  = $p->{categories} || $p->{category} || 'Pantry';
            $pcat =~ s/,.*//;
            my $pimg  = $p->{image_url} || $p->{image_front_url} || '';
            my $pbrand = $p->{brands} || '';
            my $pingredients = $p->{ingredients_text_en} || $p->{ingredients_text} || '';
            my $nutr = $p->{nutriments} || {};
            my $kcal = $nutr->{'energy-kcal_100g'} || $nutr->{'energy-kcal'} || 0;
            my $prot = $nutr->{'proteins_100g'} || $nutr->{'proteins'} || 0;
            my $carb = $nutr->{'carbohydrates_100g'} || $nutr->{'carbohydrates'} || 0;
            my $sod  = $nutr->{'sodium_100g'} || $nutr->{'sodium'} || 0;

            my $pdesc = $pbrand ? "Brand: $pbrand." : "";
            if ($pingredients) {
                $pdesc .= " Ingredients: $pingredients.";
            }

            if ($pname) {
                $c->res->status(200);
                $c->res->content_type('application/json');
                $c->res->body(encode_json({
                    success => \1,
                    source  => 'open_food_facts',
                    item    => {
                        sku         => "SKU-$barcode",
                        name        => $pname,
                        category    => $pcat,
                        description => $pdesc,
                        barcode     => $barcode,
                        image_path  => $pimg,
                        ingredients => $pingredients,
                        nutrition   => {
                            calories => $kcal,
                            protein  => $prot,
                            carbs    => $carb,
                            sodium   => $sod
                        }
                    }
                }));
                $c->detach();
            }
        }
    }

    my $upc_url = "https://api.upcitemdb.com/prod/trial/lookup?upc=$barcode";
    my $upc_res = $http->get($upc_url);
    if ($upc_res->{success} && $upc_res->{content}) {
        my $upc_map = eval { decode_json($upc_res->{content}) };
        if ($upc_map && $upc_map->{items} && ref($upc_map->{items}) eq 'ARRAY' && @{$upc_map->{items}}) {
            my $first = $upc_map->{items}->[0];
            my $title = $first->{title} || '';
            my $cat   = $first->{category} || 'General';
            $cat =~ s/>.*//;
            my $desc  = $first->{description} || "Barcode: $barcode";
            my $imgs  = $first->{images} || [];
            my $img   = ref($imgs) eq 'ARRAY' && @$imgs ? $imgs->[0] : '';

            if ($title) {
                $c->res->status(200);
                $c->res->content_type('application/json');
                $c->res->body(encode_json({
                    success => \1,
                    source  => 'upcitemdb',
                    item    => {
                        sku         => "SKU-$barcode",
                        name        => $title,
                        category    => $cat,
                        description => $desc,
                        barcode     => $barcode,
                        image_path  => $img
                    }
                }));
                $c->detach();
            }
        }
    }

    $c->res->status(404);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ success => \0, error => "Barcode $barcode not found in Comserv or public UPC database." }));
    $c->detach();
}

sub api_log_error :Path('log/error') :Args(0) {
    my ($self, $c) = @_;
    my $raw = $c->req->body ? do { local $/; my $b = $c->req->body; <$b> } : '{}';
    my $json_data = eval { decode_json($raw) } || {};

    my $level    = $json_data->{level} || 'error';
    my $msg      = $json_data->{message} || 'Mobile app error';
    my $stack    = $json_data->{stack_trace} || '';
    my $screen   = $json_data->{screen} || 'AndroidApp';
    my $username = $c->session->{username} || $json_data->{username} || 'Guest';

    # What a developer needs when the phone only shows "unknown error": the
    # call that failed, its status, the raw body, and which build sent it.
    my $endpoint = $json_data->{endpoint} || '';
    my $status   = $json_data->{status}   || '';
    my $resp     = $json_data->{response} || '';
    my $app_ver  = $json_data->{app_version} || '';
    my $base_url = $json_data->{base_url} || '';

    my $detail = '';
    $detail .= " endpoint=$endpoint" if $endpoint;
    $detail .= " status=$status"     if $status;
    $detail .= " app=$app_ver"        if $app_ver;
    $detail .= " base=$base_url"      if $base_url;
    if ($resp) {
        my $clip = $resp;
        $clip =~ s/\s+/ /g;
        $clip = substr($clip, 0, 800) . (length($resp) > 800 ? '…' : '');
        $detail .= " response=$clip";
    }

    require Comserv::Util::Logging;
    # warn+ is what Logging writes to system_log. A client "info" trace would
    # otherwise stay in the text log only. Do not INSERT here: that duplicated
    # the row and dropped the username.
    my $log_level = ($level =~ /^(warn|error|critical)$/i) ? lc($level) : 'warn';
    eval {
        Comserv::Util::Logging->instance->log_with_details(
            $c,
            $log_level,
            "AndroidApp::$screen",
            0,
            "mobile_app_error",
            "[$username]$detail $msg" . ($stack ? "\nStack: " . substr($stack, 0, 3000) : "")
        );
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_log_error',
            "mobile error log failed: $@");
    }

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ success => \1, message => 'Error logged to Comserv admin logs' }));
    $c->detach();
}

=head2 api_app_server_info

GET /api/app/server-info - Which server is delivering this page.

Reports the same facts the web debug bar prints (root/pagetop.tt): domain,
client IP, server identifier, workflow (worktree name), the live git
branch/commit of the checkout that is running, the build stamp, the database
environment/user and the port that answered.  Also returns the worktree/port
table the admin git page renders (root/config/worktrees.json) with a live
"is a server listening" flag, so the phone can switch target ports and see
which worktrees are actually up.

Logged-in session required.  Servers that predate this action answer 404 and
the app simply hides the badge.

=head3 JSON

  { success, domain, clientIp, server, serverHost, serverIp, workflow, port,
    git, gitInfo: {branch, commit}, build: {branch, commit, date, host},
    dbEnv, dbUser,
    targets: [ {name, label, port, host, url, running} ] }

=cut

my $_app_server_info_cache;            # { at => epoch, targets => [...] }
my $_app_server_info_cache_ttl = 15;   # seconds — ports change rarely, phones poll

# Which of these TCP ports on this box actually has a listener right now.
# Localhost connect failures are immediate (ECONNREFUSED), so the whole sweep
# costs milliseconds even with every port down.
sub _app_ports_listening {
    my ($ports) = @_;
    my %up;
    require IO::Socket::INET;
    for my $p (@$ports) {
        next unless defined $p && $p =~ /^\d+$/ && $p > 0;
        my $sock = IO::Socket::INET->new(
            PeerAddr => '127.0.0.1',
            PeerPort => $p,
            Proto    => 'tcp',
            Timeout  => 0.2,
        );
        if ($sock) { $up{$p} = 1; close $sock; }
    }
    return \%up;
}

# The worktree/port list from root/config/worktrees.json — the exact source the
# admin git dashboard reads — annotated with a live listening check.
sub _app_server_targets {
    my $now = time;
    if (!$_app_server_info_cache
        || ($now - $_app_server_info_cache->{at}) > $_app_server_info_cache_ttl) {
        my $list = eval { Comserv::Util::Git->new->build_worktree_list() } || [];
        my @ports = map  { $_->{port} }
                    grep { ref $_ eq 'HASH' && ($_->{port} // 0) > 0 } @$list;
        my $up    = _app_ports_listening(\@ports);
        my @built;
        for my $t (@$list) {
            next unless ref $t eq 'HASH';
            next if $t->{external};                    # non-Comserv repo: no Catalyst port
            my $port = int($t->{port} // 0);
            next unless $port > 0;
            push @built, {
                name    => $t->{name}  // '',
                label   => $t->{label} // ($t->{name} // ''),
                port    => $port,
                host    => $t->{host}  // 'workstation.local',
                url     => $t->{url}   // '/',
                running => $up->{$port} ? \1 : \0,
            };
        }
        $_app_server_info_cache = { at => $now, targets => \@built };
    }
    return $_app_server_info_cache->{targets};
}

sub api_app_server_info :Path('app/server-info') :Args(0) {
    my ($self, $c) = @_;

    require Comserv::Util::AppSessionAuth;
    my $ident = Comserv::Util::AppSessionAuth->identify($c);
    unless ($ident && $ident->{ok}) {
        # Keep error='not_authenticated' so existing app clients still match,
        # and add code so the 401 shape is {success:0, error, code}.
        $ident = { %{ $ident || {} }, error => 'not_authenticated', code => 'not_authenticated', status => 401 }
            if !$ident || ($ident->{code} // '') eq 'not_authenticated';
        Comserv::Util::AppSessionAuth->reject($c, $ident);
    }

    require Comserv::Util::SystemInfo;
    require Comserv::Util::Git;

    my $home = $c->config->{home} // '';
    my $sys  = eval { Comserv::Util::SystemInfo::get_system_info() } || {};
    my $id   = _app_live_identity($c);
    my $workflow   = $id->{workflow};
    my $identifier = eval { Comserv::Util::Logging->get_system_identifier() } || '';
    my $git_branch = $id->{branch};
    my $git_commit = $id->{commit};

    my $build = {};
    my $version_file = $home ? "$home/version.json" : '';
    if ($version_file && -r $version_file) {
        $build = eval {
            local $/;
            open my $fh, '<', $version_file or die "open: $!";
            my $raw = <$fh>;
            close $fh;
            decode_json($raw);
        } || {};
    }

    my $db_env = eval {
        require Comserv::Util::DatabaseEnv;
        Comserv::Util::DatabaseEnv->new->get_active_environment($c);
    } || $c->stash->{active_db_environment} || 'production';

    my $db_user = $c->stash->{active_db_user}
        // $c->config->{db_username}
        // $c->config->{db_user}
        // $ENV{COMSERV_DB_USER}
        // '';

    my $port = $c->req->uri->port // 0;

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success    => \1,
        domain     => '' . $c->req->uri->host,
        clientIp   => '' . $c->req->address,
        server     => $identifier,
        serverHost => $sys->{hostname} // '',
        serverIp   => $sys->{ip}       // '',
        workflow   => $workflow,
        sitename   => $c->stash->{SiteName} // $c->session->{SiteName} // '',
        port       => 0 + $port,
        git        => $id->{label},
        gitInfo    => { branch => $git_branch, commit => $git_commit },
        build      => {
            branch => $build->{branch}     // '',
            commit => $build->{commit}     // '',
            date   => $build->{build_date} // '',
            host   => $build->{build_host} // '',
        },
        dbEnv   => $db_env,
        dbUser  => $db_user,
        targets => _app_server_targets(),
    }));
    $c->detach();
}
=head2 api_app_download

GET /api/app/download - Direct download for the Android APK with correct APK MIME type.

Returns: APK file stream with application/vnd.android.package-archive
=cut

sub api_app_download :Path('app/download') :Args(0) {
    my ($self, $c) = @_;

    my $nfs_path = '/data/nfs/inventory-apks/ComservInventory.apk';
    my $local_path = $c->path_to('root/static/app/ComservInventory.apk')->stringify;

    my $target_path = (-r $nfs_path) ? $nfs_path : ((-r $local_path) ? $local_path : '');

    unless ($target_path && -r $target_path) {
        $c->res->status(404);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => 'APK file not found' }));
        $c->detach();
    }

    $c->res->status(200);
    $c->res->content_type('application/vnd.android.package-archive');
    $c->res->header('Content-Disposition' => 'attachment; filename="ComservInventory.apk"');
    $c->res->header('Content-Length' => -s $target_path);

    open my $fh, '<:raw', $target_path or do {
        $c->res->status(500);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ success => 0, error => 'Could not open APK file' }));
        $c->detach();
    };

    $c->res->body($fh);
    $c->detach();
}

our %PENDING_REMOTE_NAV;

sub api_browser_navigate :Path('browser/navigate') :Args(0) {
    my ($self, $c) = @_;
    my $raw = $c->req->body ? do { local $/; my $b = $c->req->body; <$b> } : '{}';
    my $json_data = eval { decode_json($raw) } || {};
    my $target_url = $json_data->{target_url} || $c->req->param('target_url') || '/';

    $PENDING_REMOTE_NAV{global} = {
        target_url => $target_url,
        timestamp  => time()
    };

    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ success => 1, target_url => $target_url, message => "Navigation command sent to workstation browser" }));
    $c->detach();
}

sub api_browser_poll :Path('browser/poll') :Args(0) {
    my ($self, $c) = @_;
    my $cmd = $PENDING_REMOTE_NAV{global};
    if ($cmd && (time() - $cmd->{timestamp} < 30)) {
        delete $PENDING_REMOTE_NAV{global};
        $c->res->status(200);
        $c->res->content_type('application/json');
        $c->res->body(encode_json({ pending => 1, target_url => $cmd->{target_url} }));
        $c->detach();
    }
    $c->res->status(200);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({ pending => 0 }));
    $c->detach();
}

# ----------------------------------------------------------------------------
# Bot API tokens (todo API auth plan, step 3). Admin SESSION only: no Bearer token,
# no LAN bypass. Nothing here creates a user; it only mints/lists/revokes tokens for
# an EXISTING non-admin bot user.
# ----------------------------------------------------------------------------

our @BOT_ALLOWED_ROLES = qw(developer devops editor);

# A bot account: active, not admin, has at least one role and ONLY developer/devops/editor.
sub _api_bot_user_problem {
    my ($user) = @_;
    return 'Bot user not found' unless $user;
    return 'Bot user is not active' if lc($user->status // '') ne 'active';
    my $roles = _api_roles_list($user->roles);
    return 'Refusing to mint a token for an admin account' if grep { $_ eq 'admin' } @$roles;
    return 'Bot user has no role; it needs developer, devops or editor' unless @$roles;
    my %ok = map { $_ => 1 } @BOT_ALLOWED_ROLES;
    my @bad = grep { !$ok{$_} } @$roles;
    return 'Bot user holds roles that are not allowed for bot tokens (' . join(',', map { _api_log_name($_) } @bad)
         . '); only developer, devops and editor are allowed' if @bad;
    return undef;
}
sub _api_is_bot_user { return defined(_api_bot_user_problem($_[0])) ? 0 : 1 }

# Admin session gate: returns { username, user_id } or sends the JSON error and detaches.
sub _api_admin_session {
    my ($self, $c) = @_;
    my $has_session = $c->can('sessionid') ? ($c->sessionid ? 1 : 0) : 1;
    my $s = $has_session ? ($c->session || {}) : {};
    unless ($s->{username} && $s->{user_id}) {
        $self->_json_error($c, 401, 'Admin login required (session only; API tokens and the LAN bypass are not accepted here)', 'not_authenticated');
        return undef;
    }
    my $is_admin = $c->stash->{is_admin} || (grep { $_ eq 'admin' } @{ _api_roles_list($s->{roles}) });
    unless ($is_admin) {
        $self->_json_error($c, 403, 'Admin role required.', 'insufficient_permissions');
        return undef;
    }
    return { username => $s->{username}, user_id => $s->{user_id} };
}

sub _api_dt_str {
    my ($v) = @_;
    return undef unless defined $v && "$v" ne '';
    return ref($v) && $v->can('iso8601') ? $v->iso8601 : "$v";
}

# 256-bit random token from the kernel CSPRNG, URL-safe, with a recognisable prefix.
sub _api_new_bot_token {
    require MIME::Base64;
    open my $r, '<:raw', '/dev/urandom' or die "no CSPRNG available\n";
    my $got = read($r, my $buf, 32);
    close $r;
    die "short read from CSPRNG\n" unless $got && $got == 32;
    my $b = MIME::Base64::encode_base64($buf, '');
    $b =~ tr{+/}{-_}; $b =~ s/=+$//;
    return 'cbt_' . $b;
}

=head2 api_admin_bot_token

POST /api/admin/bot_token  { username, token_name?, expires_in_days? (default 90, max 365) }

Admin SESSION only. Mints a Bearer token owned by an existing, active, non-admin bot user
whose roles are only developer/devops/editor. The plaintext token is in the response ONCE,
is never logged, and only its sha256 is stored. Who minted it for whom is logged.

=cut

sub api_admin_bot_token :Path('admin/bot_token') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    $c->res->header('Cache-Control' => 'no-store');
    my $admin = $self->_api_admin_session($c) or return;

    unless (uc($c->req->method // '') eq 'POST') {
        return $self->_json_error($c, 405, 'POST only', 'method_not_allowed');
    }
    my $data = $self->_api_json_body($c);

    my $uname = $data->{username};
    unless (defined $uname && !ref($uname) && $uname =~ /^[A-Za-z0-9_.@\-]{1,100}$/) {
        return $self->_json_error($c, 400, 'username (an existing bot user) is required', 'validation_error');
    }
    my $days = defined $data->{expires_in_days} && $data->{expires_in_days} ne '' ? $data->{expires_in_days} : 90;
    unless (!ref($days) && $days =~ /^\d+$/ && $days >= 1 && $days <= 365) {
        return $self->_json_error($c, 400, 'expires_in_days must be a whole number from 1 to 365', 'validation_error');
    }
    my $tname = defined $data->{token_name} && !ref($data->{token_name}) && length $data->{token_name}
        ? $data->{token_name} : "bot token $uname " . Comserv::Util::AppTime->today_utc_ymd;
    $tname =~ s/[^\w .:@\-]/_/g;
    $tname = substr($tname, 0, 100);

    # Optional scope: comma lists (or JSON arrays) of sites / modules / actions, and own_only.
    # Omitted = the token inherits its user's rights; set = intersection with them.
    my %scope;
    for my $k (qw(scope_sites scope_modules scope_actions)) {
        my ($v, $e) = Comserv::Util::AccessCheck->normalise_scope($data->{$k}, $k);
        return $self->_json_error($c, 400, $e, 'validation_error') if $e;
        $scope{$k} = $v if defined $v;
    }
    if (defined $data->{own_only} && $data->{own_only} ne '') {
        return $self->_json_error($c, 400, 'own_only must be 0 or 1', 'validation_error')
            unless !ref($data->{own_only}) && $data->{own_only} =~ /^[01]$/
                || JSON::MaybeXS::is_bool($data->{own_only});
        $scope{own_only} = $data->{own_only} ? 1 : 0;
    }

    my $schema = $c->model('DBEncy');
    my $user   = $schema->resultset('User')->search({ username => $uname }, { rows => 1 })->single;
    if (my $problem = _api_bot_user_problem($user)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'api_admin_bot_token',
            "Bot token REFUSED for user=" . _api_log_name($uname) . " requested by admin=$admin->{username}: $problem");
        return $self->_json_error($c, 403, $problem, 'forbidden');
    }

    my $token = eval { _api_new_bot_token() };
    unless (defined $token) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_admin_bot_token', 'Could not generate a random token');
        return $self->_json_error($c, 500, 'Could not generate a secure token', 'token_generation_failed');
    }
    my $expires_at = Comserv::Util::AppTime->now_dt->add(days => $days);
    my $row = eval {
        $schema->resultset('ApiToken')->create({
            user_id    => $user->id,
            token_hash => sha256_hex($token),
            token_name => $tname,
            is_active  => 1,
            created_at => Comserv::Util::AppTime->now_dt,
            expires_at => $expires_at,
            %scope,
        });
    };
    unless ($row) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_admin_bot_token', 'Token insert failed');
        return $self->_json_error($c, 500, 'Could not store the token', 'token_store_failed');
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_admin_bot_token',
        'Bot API token minted: token_id=' . $row->id . ' for user=' . $user->username
        . " by admin=$admin->{username}, expires_in_days=$days, name=" . _api_log_name($tname)
        . ', scope=' . join(' ', map { "$_=" . _api_log_name($scope{$_}) } sort keys %scope));

    $c->res->status(200);
    $c->res->body(encode_json({
        success    => 1,
        message    => 'Bot token created',
        token      => $token,
        token_id   => $row->id + 0,
        username   => $user->username,
        token_name => $tname,
        expires_at => _api_dt_str($expires_at),
        (map { $_ => $scope{$_} } qw(scope_sites scope_modules scope_actions own_only)),
        warning    => 'Store this token in the bot\'s own secret file now. It is shown once and cannot be retrieved later.',
    }));
    $c->detach();
}

=head2 api_admin_bot_tokens

GET /api/admin/bot_tokens[?username=...]  Admin SESSION only. Metadata only (never the token or its hash)
for tokens owned by non-admin accounts.

=cut

sub api_admin_bot_tokens :Path('admin/bot_tokens') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    $c->res->header('Cache-Control' => 'no-store');
    my $admin = $self->_api_admin_session($c) or return;

    unless (uc($c->req->method // '') =~ /^(GET|HEAD)$/) {
        return $self->_json_error($c, 405, 'GET only', 'method_not_allowed');
    }
    my $only = $c->req->query_parameters->{username};
    my @rows = $c->model('DBEncy')->resultset('ApiToken')->search({}, {
        prefetch => 'user', order_by => { -desc => 'me.id' }, rows => 500,
    })->all;
    my @out;
    for my $t (@rows) {
        my $u = eval { $t->user } or next;
        my $roles = _api_roles_list($u->roles);
        next if grep { $_ eq 'admin' } @$roles;
        next if defined $only && length $only && lc($u->username // '') ne lc($only);
        push @out, {
            id           => $t->id + 0,
            username     => $u->username,
            token_name   => $t->token_name,
            created_at   => _api_dt_str($t->created_at),
            expires_at   => _api_dt_str($t->expires_at),
            revoked_at   => _api_dt_str($t->revoked_at),
            last_used_at => _api_dt_str($t->last_used_at),
            is_active    => $t->is_active ? 1 : 0,
            bot_eligible => _api_is_bot_user($u) ? 1 : 0,
            (map { my $sc = $_; map { ($_ => ($sc ? $sc->{$_} : undef)) } qw(scope_sites scope_modules scope_actions own_only) }
                Comserv::Util::AccessCheck->token_scope($c->model('DBEncy'), $t->id)),
        };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_admin_bot_tokens',
        "Bot token list read by admin=$admin->{username}, rows=" . scalar(@out));
    $c->res->status(200);
    $c->res->body(encode_json({ success => 1, count => scalar(@out), tokens => \@out }));
    $c->detach();
}

sub api_healthkitchen_dashboard :Path('healthkitchen/dashboard') :Args(0) {
    my ($self, $c) = @_;

    # Session (unchanged) or Bearer token with module healthkitchen (read for GET,
    # update for POST); a token acts as its user. See Util::HealthKitchen::ApiAuth.
    require Comserv::Util::HealthKitchen::ApiAuth;
    my $hk_auth = 'Comserv::Util::HealthKitchen::ApiAuth';
    my $hk_id   = $hk_auth->identify($c);
    $hk_auth->reject($c, $hk_id) unless $hk_id->{ok};
    $hk_auth->run_as($c, $hk_id, sub { $self->_api_healthkitchen_dashboard_run($c) });
    return;
}

sub _api_healthkitchen_dashboard_run {
    my ($self, $c) = @_;

    require Comserv::Util::HealthKitchen::AppDashboard;
    my $dash = 'Comserv::Util::HealthKitchen::AppDashboard';
    unless ( $dash->allowed($c) ) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'api_healthkitchen_dashboard',
            'healthkitchen dashboard refused: no access');
        $c->res->status(403);
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body(encode_json({ success => 0, error => 'Add Health Kitchen to your account to use this feature.' }));
        $c->detach;
        return;
    }

    if ( ( $c->req->method // '' ) eq 'POST' ) {
        my $res = eval { $dash->apply( $c, $c->req->params ) };
        if ( my $err = $@ ) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_healthkitchen_dashboard',
                "dashboard action failed: $err");
            $res = { ok => 0, error => 'Could not update Health Kitchen.' };
        }
        $res = { ok => 0, error => 'Could not update Health Kitchen.' } unless ref $res eq 'HASH';
        $c->res->status( $res->{ok} ? 200 : 400 );
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body(encode_json({
            success => $res->{ok} ? 1 : 0,
            ( $res->{error} ? ( error => "$res->{error}" ) : () ),
            ( $res->{id} ? ( id => $res->{id} + 0 ) : () ),
        }));
        $c->detach;
        return;
    }

    my $body = eval { $dash->payload($c) };
    if ( my $err = $@ ) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'api_healthkitchen_dashboard',
            "dashboard read failed: $err");
        $c->res->status(500);
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body(encode_json({ success => 0, error => 'Could not load Health Kitchen.' }));
        $c->detach;
        return;
    }
    $c->res->status(200);
    $c->res->content_type('application/json; charset=utf-8');
    $c->res->body(encode_json($body));
    $c->detach;
}

=head2 api_commit_gate_events

GET /api/commit_gate/events?since=YYYY-MM-DD&limit=500

Read-only. Returns every recorded commit attempt plus a per-class tally. The
weekly skill cron is the intended caller: it reads this, counts the classes that
keep blocking commits, and sharpens the prevention skill.

=cut

sub api_commit_gate_events :Path('commit_gate/events') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'read', defer_site => 1) or return;

    unless (($c->req->method || '') =~ /^(GET|HEAD)$/i) {
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'GET only' }));
        return;
    }

    my $q     = $c->req->query_parameters;
    my $since = $q->{since} // '';
    $since = '' unless $since =~ /^\d{4}-\d{2}-\d{2}$/;
    my $limit = $q->{limit} // 500;
    $limit = 500 unless $limit =~ /^\d+$/ && $limit > 0;
    $limit = 2000 if $limit > 2000;

    require Comserv::Util::CommitGate;
    my $rs = eval { $c->model('DBEncy')->resultset('CommitGateEvent') };
    my $rows = eval {
        $rs or die "no resultset\n";
        my $where = $since ? { created_at => { '>=' => "$since 00:00:00" } } : {};
        [ $rs->search($where, { order_by => { -desc => 'id' }, rows => $limit })->all ];
    };
    if (!$rows) {
        # Most likely the table has not been created yet (schema-compare Create
        # Table is a human click). Not a server fault: say what to do instead of
        # filing an error-audit todo.
        $c->res->body(encode_json({
            success => 0,
            error   => 'commit_gate_event is not readable yet. Create the table in /admin/schema_compare (Result files without tables -> CommitGateEvent -> Create Table).',
            detail  => substr("$@", 0, 200),
        }));
        return;
    }

    my @events = map {
        my $r = $_;
        {
            id             => $r->id,
            cycle_id       => $r->cycle_id,
            attempt        => $r->attempt,
            created_at     => ($r->created_at ? '' . $r->created_at : undef),
            branch         => $r->branch,
            username       => $r->username,
            todo_record_id => $r->todo_record_id,
            log_id         => $r->log_id,
            msg_secs       => $r->msg_secs,
            review_secs    => $r->review_secs,
            commit_secs    => $r->commit_secs,
            fix_secs       => $r->fix_secs,
            total_secs     => $r->total_secs,
            blocked        => $r->blocked,
            resolved       => $r->resolved,
            finding_count  => $r->finding_count,
            worst_severity => $r->worst_severity,
            classes        => $r->classes,
            findings       => (eval { JSON->new->decode($r->findings_json // '[]') } || []),
            fix_report     => $r->fix_report,
        }
    } @$rows;

    $c->res->body(encode_json({
        success => 1,
        since   => $since,
        count   => scalar @events,
        events  => \@events,
        tally   => Comserv::Util::CommitGate::tally(\@events),
    }));
}

=head2 api_commit_gate_fix_report

POST /api/commit_gate/fix_report
  { cycle_id, notes, fix_mins?, actor? }

The agent's "what was done" hook. The event row is written by the commit request
itself; this fills in the part only the fixer knows: how long the fix took and
what changed. The account is appended to the cycle's measured work-log row too,
which is where a human reads it later.

Graceful 404 for an unknown cycle (a stale page must not file an error todo).

=cut

sub api_commit_gate_fix_report :Path('commit_gate/fix_report') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;

    unless (($c->req->method || '') =~ /^POST$/i) {
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'POST only' }));
        return;
    }

    my $data     = $self->_api_json_body($c);
    my $cycle_id = $data->{cycle_id} // '';
    my $notes    = $data->{notes} // $data->{summary} // '';
    my $actor    = _api_actor($gate, $data->{actor});
    unless ($cycle_id =~ /^[A-Za-z0-9_-]{8,40}$/) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'Missing or malformed cycle_id' }));
        return;
    }
    $notes = substr($notes, 0, 4000) if length $notes > 4000;

    my $fix_mins = $data->{fix_mins};
    my $fix_secs = (defined $fix_mins && "$fix_mins" =~ /^\d+$/) ? $fix_mins * 60 : undef;
    $fix_secs = 7200 if defined $fix_secs && $fix_secs > 7200;

    my $rs  = eval { $c->model('DBEncy')->resultset('CommitGateEvent') };
    my $row = $rs ? eval {
        $rs->search({ cycle_id => $cycle_id }, { order_by => { -desc => 'id' }, rows => 1 })->first;
    } : undef;

    unless ($row) {
        $c->res->status(404);
        $c->res->body(encode_json({ success => 0, error => "No recorded attempt for cycle $cycle_id" }));
        return;
    }

    my %set = (actor => $actor);
    $set{fix_secs}   = $fix_secs if defined $fix_secs;
    $set{fix_report} = $notes    if length $notes;
    my $ok = eval { $row->update(\%set); 1 };
    if (!$ok) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'api_commit_gate_fix_report', "update failed: $@");
        $c->res->status(500);
        $c->res->body(encode_json({ success => 0, error => 'Could not record the fix report' }));
        return;
    }

    # Put the account where a human will read it: on the cycle's measured log row
    # and as a FIX line in the ledger.
    if (length $notes) {
        if ($row->log_id) {
            my $log = eval { $c->model('DBEncy')->resultset('Log')->find($row->log_id) };
            if ($log) {
                my $cur = $log->comments // '';
                eval { $log->update({ comments => $cur . " What the fixer did: $notes" }) };
            }
        }
        require Comserv::Util::CommitGate;
        my $root = '' . $c->path_to('');
        $root =~ s{/$}{};
        my $ledger = Comserv::Util::CommitGate::ledger_todo_id($root);
        require DateTime;
        my $day = DateTime->now(time_zone => 'UTC')->ymd;
        Comserv::Util::CommitGate::append_ledger($c, $ledger, [
            sprintf('%s | info | FIX | cycle %s | +%s min | %s',
                $day, substr($cycle_id, 0, 8),
                (defined $fix_mins && "$fix_mins" =~ /^\d+$/ ? $fix_mins : '?'),
                substr($notes, 0, 200)),
        ]);
    }

    $c->res->body(encode_json({
        success  => 1,
        cycle_id => $cycle_id,
        attempt  => $row->attempt,
        fix_secs => $row->fix_secs,
        log_id   => $row->log_id,
    }));
}

=head2 api_todo_log_measured_work

POST /api/todo/log_measured_work
  { record_id, minutes, summary?, actor? }

Bills work whose duration another process MEASURED (a build clock, a commit cycle)
as its own completed log row. It deliberately does not touch todo status or any
open window: closing the agent's open log for it would end a session mid-work.
Use close_log when the caller is the one working.

=cut

sub api_todo_log_measured_work :Path('todo/log_measured_work') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    my $gate = $self->_api_gate($c, module => 'todo', action => 'update', defer_site => 1) or return;

    unless (($c->req->method || '') =~ /^POST$/i) {
        $c->res->status(405);
        $c->res->body(encode_json({ success => 0, error => 'POST only' }));
        return;
    }

    my $data      = $self->_api_json_body($c);
    my $record_id = $data->{record_id};
    my $minutes   = $data->{minutes};
    unless ($record_id && defined $minutes && "$minutes" =~ /^\d+$/ && $minutes >= 1) {
        $c->res->status(400);
        $c->res->body(encode_json({ success => 0, error => 'record_id and minutes (>=1) are required' }));
        return;
    }
    my $body_actor = $data->{actor} // $data->{username};
    my $username   = _api_actor($gate, $body_actor);
    my $via_note   = _api_via_note($gate, $body_actor);

    my $res = eval {
        Comserv::Util::TodoLog->log_measured_work($c,
            record_id => $record_id,
            username  => $username,
            minutes   => $minutes,
            abstract  => $data->{abstract},
            summary   => ($data->{summary} // '') . ($via_note ? " $via_note" : ''),
        );
    };
    if ($@ || !$res || !$res->{success}) {
        my $err = $@ || ($res && $res->{message}) || 'unknown error';
        # An unknown todo is a client error, not a server fault.
        if ("$err" =~ /Todo not found/) {
            $c->res->status(404);
            $c->res->body(encode_json({ success => 0, error => "Todo $record_id not found" }));
            return;
        }
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'api_todo_log_measured_work', "Failed measured log for todo $record_id: $err");
        $c->res->body(encode_json({ success => 0, error => "$err" }));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'api_todo_log_measured_work',
        "Billed measured $res->{duration_mins} min on log $res->{log_id} for todo $record_id by $username");
    $c->res->body(encode_json({
        success       => 1,
        log_id        => $res->{log_id},
        duration_mins => $res->{duration_mins},
    }));
}


# ============================================================================
# Pages JSON API (create / update) — shares Controller::Pages::create_page_record
# and update_page_record so every page goes through the same validation and
# SensitiveContentCheck (patterns + local Ollama).
# ============================================================================

sub _api_page_hash {
    my ($page) = @_;
    return undef unless $page;
    return {
        id          => $page->id,
        sitename    => $page->sitename,
        menu        => $page->menu,
        page_code   => $page->page_code,
        page_type   => $page->page_type,
        title       => $page->title,
        description => $page->description,
        keywords    => $page->keywords,
        status      => $page->status,
        roles       => $page->roles,
        share_with  => $page->share_with,
        link_order  => $page->link_order,
        created_by  => $page->created_by,
        url         => '/page/' . ($page->page_code // ''),
    };
}

sub _api_pages_gate {
    my ($self, $c) = @_;
    my $gate = $self->_api_gate($c, no_lan => 1) or return undef;
    my @roles = map { lc($_) } @{ $gate->{roles} || [] };
    my %has   = map { $_ => 1 } @roles;
    unless ($has{admin} || $has{developer} || $has{editor}) {
        $self->_json_error($c, 403, 'Admin, developer, or editor role required for Pages API', 'forbidden');
        return undef;
    }
    $gate->{is_admin} = $has{admin} ? 1 : 0;
    return $gate;
}

sub _api_emit_page_save_error {
    my ($self, $c, $res) = @_;
    my $status = 400;
    my $code   = 'page_save_error';
    if ($res->{blocked}) {
        $status = 422;
        $code   = 'sensitive_content_blocked';
    } elsif ($res->{needs_confirmation}) {
        $status = 422;
        $code   = 'sensitive_content_warning';
    } elsif ($res->{exists}) {
        $status = 409;
        $code   = 'duplicate_page_code';
    }
    $c->res->status($status);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success            => 0,
        code               => $code,
        error              => $res->{error} || 'Page save failed',
        ($res->{blocked}            ? (blocked            => 1) : ()),
        ($res->{needs_confirmation} ? (needs_confirmation => 1) : ()),
        ($res->{sensitive_check}    ? (sensitive_check    => $res->{sensitive_check}) : ()),
    }));
    $c->detach();
}

# Page JSON fields must be scalars. page_code cannot contain spaces or
# slashes. roles must be the pages-admin role list; only an admin may
# include public (status is already admin-only).
sub _api_pages_clean {
    my ($self, $c, $params, $gate, $mode) = @_;
    for my $k (qw(sitename menu submenu page_code title body description keywords link_order roles share_with status page_type)) {
        next unless exists $params->{$k} && defined $params->{$k};
        if (ref $params->{$k}) {
            return $self->_json_error($c, 400, "$k must be a string or number, not a JSON object or array", 'validation_error');
        }
    }

    if ($mode eq 'create' && (!defined $params->{page_code} || $params->{page_code} !~ /\S/)) {
        return $self->_json_error($c, 400, 'page_code is required', 'validation_error');
    }
    if (defined $params->{page_code} && $params->{page_code} ne ''
        && $params->{page_code} !~ /\A[A-Za-z0-9][A-Za-z0-9._-]{0,80}\z/) {
        return $self->_json_error($c, 400,
            'page_code may only contain letters, digits, dot, underscore and hyphen (no spaces or slashes)',
            'validation_error');
    }
    if ($mode eq 'create' && (!defined $params->{title} || $params->{title} !~ /\S/)) {
        return $self->_json_error($c, 400, 'title is required', 'validation_error');
    }

    for my $k (qw(menu submenu)) {
        next unless exists $params->{$k} && defined $params->{$k} && $params->{$k} ne '';
        if ($params->{$k} !~ /\A[A-Za-z0-9_-]{1,40}\z/) {
            return $self->_json_error($c, 400, "$k must be 1-40 letters, digits, underscore or hyphen", 'validation_error');
        }
    }

    if (exists $params->{link_order} && defined $params->{link_order} && "$params->{link_order}" ne '') {
        if ($params->{link_order} !~ /\A-?\d{1,6}\z/) {
            return $self->_json_error($c, 400, 'link_order must be an integer', 'validation_error');
        }
    }

    if (exists $params->{share_with} && defined $params->{share_with} && $params->{share_with} ne '') {
        my $sw = $params->{share_with};
        if (length($sw) > 500 || $sw =~ /[\r\n]/) {
            return $self->_json_error($c, 400, 'share_with is too long or contains a newline', 'validation_error');
        }
        for my $part (split /\s*,\s*/, $sw) {
            next if $part eq '';
            if ($part !~ /\A[A-Za-z0-9._-]{1,40}\z/) {
                return $self->_json_error($c, 400, 'share_with must be a comma-separated list of site names', 'validation_error');
            }
        }
    }

    if (exists $params->{roles} && defined $params->{roles} && $params->{roles} ne '') {
        my %allowed = map { $_ => 1 } qw(public normal member editor developer helpdesk admin WorkshopLeader);
        my @got;
        for my $r (split /\s*,\s*/, $params->{roles}) {
            next if $r eq '';
            if (!$allowed{$r}) {
                return $self->_json_error($c, 400, "Unknown role: $r", 'validation_error');
            }
            if (!$gate->{is_admin} && $r eq 'public') {
                return $self->_json_error($c, 403, 'Only an admin may set the public role', 'forbidden');
            }
            push @got, $r;
        }
        $params->{roles} = join(',', @got) if @got;
    }

    if ($gate->{is_admin} && exists $params->{status} && defined $params->{status} && $params->{status} ne '') {
        if ($params->{status} !~ /\A(?:draft|active|inactive)\z/) {
            return $self->_json_error($c, 400, 'status must be draft, active, or inactive', 'validation_error');
        }
    }
    return 1;
}

sub api_pages_create :Path('pages/create') :Args(0) {
    my ($self, $c) = @_;
    if (uc($c->req->method // '') ne 'POST') {
        return $self->_json_error($c, 405, 'POST required', 'method_not_allowed');
    }
    my $gate = $self->_api_pages_gate($c) or return;
    my $params = $self->_parse_json_body($c);
    return unless ref $params eq 'HASH';
    $self->_api_pages_clean($c, $params, $gate, 'create') or return;

    my $current_site = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    my $target_site  = $params->{sitename} || $current_site;
    if ($current_site ne 'CSC' && $target_site ne $current_site) {
        return $self->_json_error($c, 403, "You can only create pages for your own site ($current_site)", 'forbidden');
    }

    my $pages_ctrl = $c->controller('Pages');
    my $status = $gate->{is_admin} ? ($params->{status} || 'draft') : 'draft';
    my %page_data = (
        sitename    => $target_site,
        menu        => $params->{menu} || 'main',
        page_code   => $params->{page_code},
        title       => $params->{title},
        body        => $params->{body} // '',
        description => $params->{description} // '',
        keywords    => $params->{keywords} // '',
        link_order  => $params->{link_order} || 0,
        page_type   => $pages_ctrl->_normalize_page_type($params->{page_type}),
        status      => $status,
        roles       => $params->{roles} || ($gate->{is_admin} ? 'public' : 'editor,admin'),
        share_with  => $params->{share_with} // '',
        created_by  => $gate->{username} || 'api',
    );
    $page_data{submenu} = $params->{submenu} if defined $params->{submenu} && $params->{submenu} ne '';

    my $res = $pages_ctrl->create_page_record($c, \%page_data, {
        confirm_sensitive_warnings => ($params->{confirm_sensitive_warnings} ? 1 : 0),
    });
    unless ($res->{success}) {
        $self->_api_emit_page_save_error($c, $res);
        return;
    }

    $c->res->status(201);
    $c->res->content_type('application/json');
    $c->res->body(encode_json({
        success         => 1,
        page            => _api_page_hash($res->{page}),
        sensitive_check => $res->{sensitive_check},
    }));
    $c->detach();
}

sub api_pages_update :Path('pages/update') :Args(0) {
    my ($self, $c) = @_;
    if (uc($c->req->method // '') ne 'POST' && uc($c->req->method // '') ne 'PUT' && uc($c->req->method // '') ne 'PATCH') {
        return $self->_json_error($c, 405, 'POST, PUT, or PATCH required', 'method_not_allowed');
    }
    my $gate = $self->_api_pages_gate($c) or return;
    my $params = $self->_parse_json_body($c);
    return unless ref $params eq 'HASH';
    $self->_api_pages_clean($c, $params, $gate, 'update') or return;

    my $current_site = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    my $rs = $c->model('DBEncy')->resultset('Page');
    my $page;
    if (defined $params->{id} && $params->{id} =~ /^\d+$/) {
        $page = $rs->find($params->{id});
    } elsif (defined $params->{page_code} && $params->{page_code} =~ /\S/) {
        my $lookup_site = $params->{sitename} || $current_site;
        $page = $rs->search({ sitename => $lookup_site, page_code => $params->{page_code} }, { rows => 1 })->single;
    } else {
        return $self->_json_error($c, 400, 'Provide id or page_code to identify the page to update', 'validation_error');
    }

    unless ($page) {
        return $self->_json_error($c, 404, 'Page not found', 'not_found');
    }
    if ($current_site ne 'CSC' && $page->sitename ne $current_site) {
        return $self->_json_error($c, 403, "You can only edit pages from your own site ($current_site)", 'forbidden');
    }
    if (defined $params->{sitename} && $current_site ne 'CSC' && $params->{sitename} ne $current_site) {
        return $self->_json_error($c, 403, "You can only assign pages to your own site ($current_site)", 'forbidden');
    }

    my $pages_ctrl = $c->controller('Pages');
    my %upd;
    for my $f (qw(sitename menu submenu page_code title body description keywords link_order roles share_with)) {
        $upd{$f} = $params->{$f} if exists $params->{$f};
    }
    if (exists $params->{page_type}) {
        $upd{page_type} = $pages_ctrl->_normalize_page_type($params->{page_type});
    }
    if (exists $params->{status}) {
        $upd{status} = $gate->{is_admin} ? $params->{status} : $page->status;
    }

    my $res = $pages_ctrl->update_page_record($c, $page, \%upd, {
        confirm_sensitive_warnings => ($params->{confirm_sensitive_warnings} ? 1 : 0),
    });
    unless ($res->{success}) {
        $self->_api_emit_page_save_error($c, $res);
        return;
    }

    $self->_json_ok($c, {
        page            => _api_page_hash($res->{page}),
        sensitive_check => $res->{sensitive_check},
    });
}

1;
