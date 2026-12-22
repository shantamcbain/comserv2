package Comserv::Model::AI2::Provider::OpenRouter;

use Moose;
extends 'Catalyst::Model';
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)

use Try::Tiny;
use LWP::UserAgent;
use JSON qw(decode_json encode_json);

use Comserv::Util::Logging;
use Comserv::Util::AI::ReplyBudget;

has 'logging' => (
    is      => 'ro',
    lazy    => 1,
    default => sub { Comserv::Util::Logging->instance },
);

# ===================================================================
# AI2::Provider::OpenRouter — OpenAI-compatible aggregator.
#
# OpenRouter exposes an OpenAI-compatible API at https://openrouter.ai/api/v1.
# Mirrors the Grok provider: admin-gated key resolution from UserApiKeys
# (service => 'openrouter'), lists /api/v1/models, returns the catalog.
# Chat completion is handled generically by v1 Model::AI::Provider's
# OpenAI-compatible client (endpoint guessed from the service name) once the
# Router selects an 'openrouter' model. No raw SQL.
# ===================================================================

sub _resolve_api_key {
    my ($self, $c, $api_key, %o) = @_;

    # 2026-10-26 (Shanta): the DB is the source of keys; env / secret files are the LAST resort.
    # Shared lookup lives in Comserv::Util::AI::ApiKeyResolver (own row -> site row -> workstation-wide
    # row, DB error retried once and logged). Callers with no session (usage_live, daily eval, guard)
    # pass system => 1. Chat stays logged-in only; guests only via the opt-in stash flag (is_guest_chat).
    require Comserv::Util::AI::ApiKeyResolver;
    my $user_id  = eval { $c->session->{user_id} };
    my $guest_ok = !defined $user_id && $o{guest} && is_guest_chat($c);
    my $system   = $o{system} ? 1 : 0;
    my $r = Comserv::Util::AI::ApiKeyResolver->resolve($c, 'openrouter',
        api_key  => $api_key,
        user_id  => $user_id,
        system   => $system,
        guest_ok => $guest_ok,
        db_row   => sub { my ($cc, undef, %x) = @_; _db_key($cc, $x{user_id}) },   # Oct 30 2026: UserKeys precedence (own -> site -> owner)
    );
    $self->{_last_key_source} = $r->{source};
    $self->{_last_key_why}    = $r->{why};
    $self->{_last_key_owner}  = $r->{key_owner} // ($r->{key} ? 'owner' : undef);   # 'user' = the user's own key: bills to them, not the shared caps
    $self->{_last_key_row_id} = $r->{row_id};
    if ($r->{key} && ref $c && eval { $c->can('stash') }) { require Comserv::Util::AI::UserKeys; $c->stash->{ai_key_tags} = Comserv::Util::AI::UserKeys->usage_tags($r) }
    $self->{_last_key_user_id} = $r->{user_id};
    return $r->{key} if $r->{key};
    # workstation key files (~/.comserv/secrets/api_keys.env, ~/.bashrc, ~/.hermes/.env): system callers AND logged-in
    # users (Oct 30 2026, Shanta: chat said 'No active openrouter API key found' when the DB had no row though the
    # workstation config had one). Never for guests. Order stays DB -> env/secret -> config files.
    return undef unless $system || defined $user_id;
    my $k = shared_file_key();
    if ($k) { $self->{_last_key_source} = 'workstation_config'; $self->{_last_key_why} = undef }
    return $k;
}

# ---- Guest chat (public sites, no session user_id) -----------------------
# Only the /ai2/chat controller sets stash ai_guest_chat, and only when the
# session has no user_id. Background/no-session callers never carry the flag.
our $GUEST_LIMIT  = 10;      # chat calls per IP per window
our $GUEST_WINDOW = 3600;    # seconds
my %GUEST_HITS;              # ip => [epoch, ...]  (per process, in memory)

sub is_guest_chat {
    my ($c) = @_;
    return 0 unless $c;
    my $uid = eval { $c->session->{user_id} };
    return 0 if defined $uid && length $uid;
    return eval { $c->stash->{ai_guest_chat} } ? 1 : 0;
}

# Free = OpenRouter ':free' id or the app's FREE_MODEL; never a PaidBlock id.
sub guest_model_ok {
    my ($model) = $_[-1];
    return 0 unless defined $model && length $model;
    $model =~ s/^[^|]+\|//;
    require Comserv::Util::AI::PaidBlock;
    return 0 if Comserv::Util::AI::PaidBlock->blocked_on_openrouter($model);
    return ($model =~ /:free$/i || $model eq $Comserv::Util::AI::PaidBlock::FREE_MODEL) ? 1 : 0;
}

# 1 = allowed (and counted), 0 = over the per-IP limit. $now is injectable.
sub guest_rate_ok {
    my ($ip, $now) = @_;
    $ip = 'unknown' unless defined $ip && length $ip;
    $now //= time;
    if (keys %GUEST_HITS > 5000) {
        for my $k (keys %GUEST_HITS) {
            @{ $GUEST_HITS{$k} } = grep { $now - $_ < $GUEST_WINDOW } @{ $GUEST_HITS{$k} };
            delete $GUEST_HITS{$k} unless @{ $GUEST_HITS{$k} };
        }
    }
    my $h = $GUEST_HITS{$ip} ||= [];
    @$h = grep { $now - $_ < $GUEST_WINDOW } @$h;
    return 0 if @$h >= $GUEST_LIMIT;
    push @$h, $now;
    return 1;
}
sub _guest_rate_reset { %GUEST_HITS = () }

# Workstation files, same names as script/load_shared_keys.pl, plus ~/.hermes/.env.
# Returns the value only; never logged.
sub shared_file_key {
    my $home = shift // $ENV{HOME} or return undef;
    for my $f ("$home/.comserv/secrets/api_keys.env", "$home/.bashrc", "$home/.hermes/.env") {
        next unless -r $f && open(my $fh, '<', $f);
        my $k;
        while (my $l = <$fh>) {
            ($k) = $l =~ /^\s*(?:export\s+)?OPENROUTER_API_KEY\s*=\s*['"]?([^'"\s#]+)/ or next;
            last if $k =~ /^\S{8,}$/ && $k !~ /^\$/;
            undef $k;
        }
        close $fh;
        return $k if $k;
    }
    return undef;
}

sub _db_key {
    my ($c, $user_id) = @_;
    # Oct 30 2026: was "own -> site -> ANY site_id-NULL row" (could pick another user's own key). Now the shared rule in
    # Comserv::Util::AI::UserKeys: own row -> site row (owner's) -> owner/system row. Returns ($row, $scope).
    require Comserv::Util::AI::UserKeys;
    return Comserv::Util::AI::UserKeys->find_row($c, 'openrouter', user_id => $user_id, allow_owner => 1);
}

sub list_models {
    my ($self, $c, $api_key) = @_;

    $api_key = $self->_resolve_api_key($c, $api_key);
    return { success => 0, error => 'No active openrouter API key found' } unless $api_key;

    my $ua  = LWP::UserAgent->new(timeout => 8);
    my $res = try {
        $ua->get('https://openrouter.ai/api/v1/models',
            'Authorization' => "Bearer $api_key",
            'Content-Type'  => 'application/json',
        );
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'openrouter_list_models', "OpenRouter request failed: $_");
        return undef;
    };
    return { success => 0, error => 'Provider API error' } unless $res && $res->is_success;

    my $data = try { decode_json($res->decoded_content) } catch { undef };
    return { success => 0, error => 'Bad JSON from provider' } unless $data;

    # OpenRouter returns { data: [ { id, name, pricing => { prompt, completion,
    #   request, image, web_search, ... }, ... } ] }. Pricing values are USD
    # *per token* as strings (e.g. "0.000001"). We keep the raw pricing object
    # and also expose per-1M-token USD numbers so downstream surfaces can sort,
    # filter and display by real cost without re-deriving it. (AIMPS-P1 / #253)
    my @out = map {
        my $m = $_;
        my $p = $m->{pricing} || {};
        my $pp = _per_million($p->{prompt});
        my $pc = _per_million($p->{completion});
        {
            id             => $m->{id},
            label          => ($m->{name} || $m->{id}),
            pricing        => $p,                       # raw hash, kept intact
            price_prompt     => $pp,                    # USD / 1M input tokens
            price_completion => $pc,                    # USD / 1M output tokens
        }
    } grep { $_->{id} }
      @{ $data->{data} || [] };

    return { success => 1, models => \@out, count => scalar @out };
}

# OpenRouter reports per-token USD prices as strings; convert to per-1M USD.
# Returns a number (0 when missing/non-numeric).
sub _per_million {
    my ($v) = @_;
    return 0 unless defined $v && $v =~ /^-?\d+(?:\.\d+)?$/;
    return $v * 1_000_000;
}

# Chat completion against OpenRouter (OpenAI-compatible). Returns the v2 shape.
sub _chat_http {
    my ($self, $c, %args) = @_;

    # 2026-10-15 last-line guard: OpenRouter is never called for any grok id
    # or deepseek-v4-pro. Callers should have rerouted grok to Super Grok.
    my $guest = is_guest_chat($c);
    if ($guest) {
        unless (guest_model_ok($args{model})) {
            eval { $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'openrouter_chat',
                "Guest chat refused non-free model " . ($args{model} // '(none)')) };
            return { success => 0, error => 'Guests can use free models only. Please log in to use other models.' };
        }
        require Comserv::Util::AI::GuestGuard;
        my $ip = Comserv::Util::AI::GuestGuard->client_ip($c);
        unless (guest_rate_ok($ip)) {
            eval { $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'openrouter_chat',
                "Guest chat rate limit hit for " . ($ip // 'unknown')) };
            return { success => 0, rate_limited => 1,
                     error => "You've reached the guest chat limit for now ($GUEST_LIMIT messages per hour). Please try again later, or log in to keep chatting." };
        }
    }

    require Comserv::Util::AI::PaidBlock;
    if (Comserv::Util::AI::PaidBlock->blocked_on_openrouter($args{model} // '')) {
        my $was = $args{model};
        $args{model} = $Comserv::Util::AI::PaidBlock::FREE_MODEL;
        eval { $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'openrouter_chat',
            "Blocked paid OpenRouter model $was; sent $args{model} instead") };
    }

    my $api_key = $self->_resolve_api_key($c, $args{api_key}, ($guest ? (guest => 1) : ()));
    unless ($api_key) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'openrouter_chat',
            "No active openrouter API key found (user=" . ($c->session->{username} // 'Guest')
            . ", reason=" . ($self->{_last_key_why} // 'unknown') . ")");
        return { success => 0, error => ($guest ? 'Chat is not available to guests right now. Please log in.' : 'No active openrouter API key found') };
    }
    # A guest never supplies a key and never sees why a call failed upstream.

    my $messages = $args{messages} || [];
    return { success => 0, error => 'No messages provided' }
        unless ref($messages) eq 'ARRAY' && @$messages;

    my $harm = eval {
        require Comserv::Util::AI::HarmRefusal;
        # %args is the parameter list of _chat_http, a few lines above.
        if (($args{purpose} // '') eq 'code_review') {
            Comserv::Util::AI::HarmRefusal::scan_review_messages($messages);
        } else {
            Comserv::Util::AI::HarmRefusal::scan_messages($messages);
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'openrouter_chat',
            "HarmRefusal failed closed: $@");
        return { success => 0, refused => 1, error => 'Chat safety check failed. The question was not sent.' };
    }
    if ($harm) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'openrouter_chat',
            Comserv::Util::AI::HarmRefusal::log_line($harm, eval { $c->session->{user_id} }));
        return Comserv::Util::AI::HarmRefusal::reply_hash($harm);
    }

    my $model = $args{model};
    $model =~ s/^[^|]+\|// if $model;   # drop any "provider|" prefix
    unless ($model) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'openrouter_chat',
            "No model specified for OpenRouter chat (user=" . ($c->session->{username} // 'Guest') . ")");
        return { success => 0, error => 'No model specified' };
    }
    my $payload = {
        model       => $model,
        messages    => $messages,
        temperature => 0.7,
        # 4096 default; implement/coding calls get 16384 (ReplyBudget, todo #2758).
        max_tokens  => Comserv::Util::AI::ReplyBudget->reply_max_tokens($c, %args),
        # Ask OpenRouter for the billed cost of this call (usage.cost) so the
        # Ledger audit row carries real dollars, not a token-rate guess.
        usage       => { include => JSON::true },
    };
    # Reasoning models spend max_tokens thinking; cap the thinking share so a
    # short job (commit message) still gets an answer (ReplyBudget, todo #2883).
    # Only models that think by default get the param; others are untouched.
    if (my $rp = Comserv::Util::AI::ReplyBudget->reasoning_param($c, %args, model => $model)) {
        $payload->{reasoning} = $rp;
    }

    my $ua = LWP::UserAgent->new(timeout => 180);
    $ua->agent('Comserv-AI/1.0');
    my $req = HTTP::Request->new(POST => 'https://openrouter.ai/api/v1/chat/completions');
    $req->header('Content-Type'  => 'application/json');
    $req->header('Authorization' => "Bearer $api_key");
    $req->content(encode_json($payload));

    my $res = try { $ua->request($req) } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'openrouter_chat', "OpenRouter request threw: $_ (model=$model, user="
            . ($c->session->{username} // 'Guest') . ")");
        return undef;
    };
    unless ($res && $res->is_success) {
        my $status = $res ? $res->status_line : 'no response';
        my $body   = $res ? substr($res->decoded_content // '', 0, 600) : '';
        # Surface OpenRouter's own error text (e.g. "X is not a valid model ID")
        # in the returned error, not just the HTTP status. The caller logs this
        # string into the error-audit todo, and a bare "400 Bad Request" gives
        # no way to tell a bad model id from a bad key or a rate limit.
        my $detail = try {
            my $j = decode_json($res->decoded_content // '{}');
            ref($j->{error}) eq 'HASH' ? $j->{error}{message} : $j->{error};
        } catch { undef };
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'openrouter_chat',
            "OpenRouter HTTP failure: $status (model=$model, user="
            . ($c->session->{username} // 'Guest') . ") body=$body");
        return { http_sent => 1, http_status => $status, success => 0, error => "OpenRouter provider error: $status"
                                      . ($detail ? " - $detail" : '') };
    }

    my $data = try { decode_json($res->decoded_content) } catch { undef };
    unless ($data) {
        my $body = substr($res->decoded_content // '', 0, 600);
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'openrouter_chat', "Bad JSON from OpenRouter (model=$model) body=$body");
        return { http_sent => 1, success => 0, error => 'Bad JSON from OpenRouter' };
    }

    # Thinking-only replies are a failure, not an answer (ReplyBudget, todo #2758).
    my ($text, $cut_err) = Comserv::Util::AI::ReplyBudget->extract_reply_text($data,
        coding => Comserv::Util::AI::ReplyBudget->is_coding_call($c, %args));
    if ($cut_err) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'openrouter_chat',
            "$cut_err (model=$model, user=" . ($c->session->{username} // 'Guest') . ")");
        return { http_sent => 1, id => $data->{id}, upstream => $data->{provider},
                 success => 0, truncated => 1, error => "OpenRouter $cut_err",
                 model => $data->{model} || $model, usage => $data->{usage} || {} };
    }
    unless (defined $text && length $text) {
        my $body = substr($res->decoded_content // '', 0, 600);
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'openrouter_chat',
            "OpenRouter empty content (model=$model, user="
            . ($c->session->{username} // 'Guest') . ") body=$body");
        return {
            http_sent => 1, id => $data->{id}, upstream => $data->{provider},
            success => 0,
            error   => 'OpenRouter returned empty content',
            model   => $data->{model} || $model,
            usage   => $data->{usage} || {},
        };
    }
    # finish_reason=length with partial content: the answer was cut off. The
    # editor must not offer a cut-off code block for Approve (todo #2924, E4).
    my $finish = eval { lc($data->{choices}[0]{finish_reason} // '') } // '';
    return { http_sent => 1, id => $data->{id}, upstream => $data->{provider},
             success => 1, response => $text, model => $data->{model} || $model, usage => $data->{usage} || {},
             finish_reason => $finish, ($finish eq 'length' ? (reply_cut => 1) : ()) };
}

# Admin-only sync: returns the live catalog (UI stores it in metadata if desired).
sub sync_models {
    my ($self, $c, $api_key) = @_;
    return $self->list_models($c, $api_key);
}

# ===================================================================
# chat() — every OpenRouter chat call goes through here and is written to
# the Ledger (ai_usage_logs, request_type 'openrouter_call') with branch,
# sitename, user and a purpose tag, whether or not the caller also logs its
# own feature row. These audit rows are excluded from the usage totals
# (UsageMonitor EXCLUDED_REQUEST_TYPES) and used for the unlogged-spend
# reconciliation against OpenRouter's billed spend. Pass purpose => '...'
# to tag a call explicitly; otherwise it is derived from the caller.
# ===================================================================
sub chat {
    my ($self, $c, %args) = @_;
    my $t0 = eval { require Time::HiRes; Time::HiRes::time() } || time;
    my $r  = $self->_chat_http($c, %args);
    if (ref $r eq 'HASH' && delete $r->{http_sent}) {
        my $ms = int(((eval { Time::HiRes::time() } || time) - $t0) * 1000);
        $self->_audit_ledger($c, %args, result => $r, duration_ms => $ms);
    }
    return $r;
}

our %PURPOSE_BY_SUB = (
    'Comserv::Controller::AI::generate'      => 'ai_editor_generate',
    'Comserv::Controller::AI::chat'          => 'ai_chat',
    'Comserv::Controller::AI2::test_model'   => 'model_test',
);

sub purpose_from_chain {
    my ($chain) = @_;
    for my $sub (@{ $chain || [] }) {
        return $PURPOSE_BY_SUB{$sub} if $PURPOSE_BY_SUB{$sub};
        return 'focus_tune'  if $sub =~ /FocusTune|focustune/i;
        return 'title'       if $sub =~ /title/i;
        return 'eval'        if $sub =~ /Eval/;
        return 'organizer'   if $sub =~ /Organizer|DecisionRank|TodaysFocus/i;
    }
    for my $sub (@{ $chain || [] }) {
        next if $sub =~ /::Router::|::Chat::/;
        (my $short = $sub) =~ s/^Comserv:://;
        return lc join '_', grep { length } split /::/, $short;
    }
    return @{ $chain || [] } ? 'router' : 'unknown';
}

sub _audit_ledger {
    my ($self, $c, %a) = @_;
    return if $ENV{COMSERV_NO_OR_AUDIT};
    my $ok = eval {
        my $r = $a{result} || {};
        my $u = ref $r->{usage} eq 'HASH' ? $r->{usage} : {};
        my @chain;
        for my $i (1 .. 12) {
            my @f = caller($i) or last;
            next if $f[3] =~ /Provider::OpenRouter::|^Try::Tiny|__ANON__|^\(eval\)/;
            push @chain, $f[3];
            last if @chain >= 4;
        }
        # Router::_chat_one forwards its ROUTING purpose (coding/chat/title...)
        # for ReplyBudget. That is not an audit tag: keep the caller-derived tag
        # and record the routing purpose beside it. A direct caller's explicit
        # purpose => 'tag' still wins (todo #2883).
        my $purpose = ($a{via_router} ? undef : $a{purpose}) // purpose_from_chain(\@chain);
        my $cost = $u->{cost};
        my $model = $r->{model} || $a{model} || 'unknown';
        $model =~ s/^[^|]+\|//;
        my $schema = $c->model('DBEncy')->schema or die "no schema\n";
        require Comserv::Model::AI::Usage;
        # Dec 17 2026: this insert used to read session->{SiteID} only, so every
        # router call landed with site_id NULL even though the site was known.
        my $prov = Comserv::Model::AI::Usage::provenance($c, $schema);
        my $meta = {
            audit => 1, purpose => $purpose, caller => join(' < ', @chain),
            ($a{via_router} && defined $a{purpose} && !ref $a{purpose} ? (route_purpose => $a{purpose}) : ()),
            cost_source => (defined $cost ? 'openrouter_usage' : 'none'),
            (defined $r->{id}       ? (generation_id => $r->{id})       : ()),
            (defined $r->{upstream} ? (upstream      => $r->{upstream}) : ()),
            (ref $u->{prompt_tokens_details} eq 'HASH' && defined $u->{prompt_tokens_details}{cached_tokens}
                ? (cached_tokens => 0 + $u->{prompt_tokens_details}{cached_tokens}) : ()),
            branch   => (eval { Comserv::Model::AI::Usage::_app_branch($c) } || undef),
            sitename => $prov->{sitename},
            username => (eval { $c->session->{username} } || undef),
            domain   => $prov->{domain},
            port     => $prov->{port},
            server   => $prov->{server},
        };
        delete $meta->{$_} for grep { !defined $meta->{$_} } keys %$meta;
        my $pt = 0 + ($u->{prompt_tokens} // 0);
        my $ct = 0 + ($u->{completion_tokens} // 0);
        $schema->resultset('AiUsageLog')->create({
            user_id            => (eval { $c->session->{user_id} } || undef),
            site_id            => $prov->{site_id},
            provider           => 'openrouter',
            model              => substr($model, 0, 100),
            prompt_tokens      => $pt,
            completion_tokens  => $ct,
            total_tokens       => 0 + ($u->{total_tokens} // ($pt + $ct)),
            estimated_cost_usd => (defined $cost ? 0 + $cost : 0),
            duration_ms        => $a{duration_ms},
            request_type       => 'openrouter_call',
            status             => ($r->{success} ? 'success' : 'error'),
            error_message      => ($r->{success} ? undef : substr($r->{error} // '', 0, 500)),
            metadata           => encode_json($meta),
        });
        1;
    };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'openrouter_audit',
        "Ledger audit row failed: $@") unless $ok;
    return $ok ? 1 : 0;
}

__PACKAGE__->meta->make_immutable;

1;
