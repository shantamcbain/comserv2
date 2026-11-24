package Comserv::Model::AI2::Provider::Grok;

use Moose;
extends 'Catalyst::Model';
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)

use Try::Tiny;
use LWP::UserAgent;
use JSON qw(decode_json encode_json);
use File::Spec;

use Comserv::Util::Logging;

# SuperGrok / X Premium+ chat models Hermes pins (docs/guides/xai-grok-oauth.md).
# Used when the live /v1/models call fails but the prepaid OAuth token is present
# so the picker still offers the same set this workstation chats with.
my @SUPERGROK_CHAT_FALLBACK = qw(
    grok-4.7
    grok-4.6
    grok-build-0.1
    grok-4.3
    grok-4.20-0309-reasoning
    grok-4.20-0309-non-reasoning
    grok-4.20-multi-agent-0309
);

# x.AI list price table — USD per 1M tokens, standard (< 200k prompt) tier.
#
# x.AI's GET /v1/models returns NO pricing field at all. Downstream we used to
# read that as "price 0" and therefore "free", which labelled every Grok model
# free (and leaked the whole paid x.AI catalog to guests). This table is the
# authoritative fallback so cost is displayed and role-filtered correctly.
#
# Source: docs.x.ai/developers/pricing (per-million USD). Kept as a table
# because x.AI publishes no machine-readable price endpoint; entries missing
# here are reported as price_known => 0 (NOT free) rather than as zero-cost.
my %XAI_PRICING = (
    'grok-4.6'                      => [ 2.00,  6.00 ],
    'grok-4.5'                      => [ 2.00,  6.00 ],
    'grok-4.3'                      => [ 1.25,  2.50 ],
    'grok-4.20-0309-reasoning'      => [ 1.25,  2.50 ],
    'grok-4.20-0309-non-reasoning'  => [ 1.25,  2.50 ],
    'grok-4.20-multi-agent-0309'    => [ 1.25,  2.50 ],
    'grok-build-0.1'                => [ 1.00,  2.00 ],
    'grok-4.1-fast'                 => [ 0.20,  0.50 ],
    'grok-4-1-fast'                 => [ 0.20,  0.50 ],
    'grok-4.1-fast-reasoning'       => [ 0.20,  0.50 ],
    'grok-4.1-fast-non-reasoning'   => [ 0.20,  0.50 ],
    'grok-3-mini'                   => [ 0.30,  0.50 ],
    'grok-3'                        => [ 3.00, 15.00 ],
    'grok-4'                        => [ 3.00, 15.00 ],
    'grok-2-latest'                 => [ 2.00, 10.00 ],
    'grok-2'                        => [ 2.00, 10.00 ],
);

# Look up list price for a model id. Returns (prompt, completion, known).
# $known is 0 for ids absent from the table — the caller MUST treat those as
# "cost unknown" (paid-by-default), never as free.
sub _xai_price {
    my ($id) = @_;
    return (undef, undef, 0) unless defined $id && length $id;
    my $row = $XAI_PRICING{$id};
    return (undef, undef, 0) unless $row;
    return ( $row->[0], $row->[1], 1 );
}

has 'logging' => (
    is      => 'ro',
    lazy    => 1,
    default => sub { Comserv::Util::Logging->instance },
);

# ===================================================================
# AI2::Provider::Grok — x.AI (grok) model listing + sync.
#
# Mirrors v1 Model::AI::Router::list_grok_models / sync_models: resolves
# the API key from UserApiKeys (admin-gated), hits https://api.x.ai/v1/models,
# and returns the catalog. No raw SQL — uses DBIx::Class like v1.
# ===================================================================

# Path to Hermes auth.json (override for tests). Never log file contents.
sub hermes_auth_json_path {
    return $ENV{COMSERV_HERMES_AUTH_JSON} if $ENV{COMSERV_HERMES_AUTH_JSON};
    if ($ENV{HERMES_HOME}) {
        return File::Spec->catfile($ENV{HERMES_HOME}, 'auth.json');
    }
    my $home = $ENV{HOME} || '';
    return File::Spec->catfile($home, '.hermes', 'auth.json');
}

# Read SuperGrok prepaid OAuth access_token from Hermes auth store.
# Shape: { providers => { 'xai-oauth' => { tokens => { access_token => ... } } } }
# Returns the token string or undef. NEVER log the token.
sub _supergrok_oauth_token_from_file {
    my ($path) = @_;
    return undef unless $path && -r $path;
    my $raw;
    {
        open my $fh, '<', $path or return undef;
        local $/;
        $raw = <$fh>;
        close $fh;
    }
    return undef unless defined $raw && length $raw;
    my $data = eval { decode_json($raw) };
    return undef unless $data && ref $data eq 'HASH';
    my $tok = eval {
        $data->{providers}{'xai-oauth'}{tokens}{access_token}
    };
    return undef unless defined $tok && length $tok;
    return $tok;
}

sub _remember_source {
    my ($self, $source, $key) = @_;
    $self->{_last_cred_source} = $source;
    return $key;
}

# Last resolved credential class: explicit|supergrok_oauth|k8s|env_grok|env_xai|db.
# Used so the catalog can label SuperGrok separately from a pay-per-token key.
sub credential_source {
    my ($self, $c) = @_;
    return $self->{_last_cred_source} if $self->{_last_cred_source};
    $self->_resolve_api_key($c) if $c;
    return $self->{_last_cred_source} || '';
}

sub _read_secret_file {
    my ($path) = @_;
    return undef unless $path && -r $path;
    open my $fh, '<', $path or return undef;
    my $k = do { local $/; <$fh> };
    close $fh;
    return undef unless defined $k;
    $k =~ s/\A\s+|\s+\z//g;
    return length($k) ? $k : undef;
}

# Container/runtime secret paths only (K8s CSI + compose mount at
# /home/comserv/.comserv/secrets). Do NOT put the workstation copy
# ~/.comserv/secrets/supergrok_oauth first — it is often a stale sync and
# shadows a fresh Hermes xai-oauth token (Git dashboard 403 bad-credentials,
# todo #2355). That host path is tried AFTER Hermes auth.json.
sub _runtime_secret_paths {
    my @paths = (
        '/run/secrets/supergrok_oauth',
        '/run/secrets/xai_oauth_token',
        '/home/comserv/.comserv/secrets/supergrok_oauth',
    );
    if ($ENV{COMSERV_SECRETS_DIR}) {
        push @paths, File::Spec->catfile($ENV{COMSERV_SECRETS_DIR}, 'supergrok_oauth');
    }
    return @paths;
}

sub _workstation_secret_paths {
    my $home = $ENV{HOME} || '';
    return $home
        ? (File::Spec->catfile($home, '.comserv', 'secrets', 'supergrok_oauth'))
        : ();
}

# Human-facing auth errors for UI (Git dashboard, chat). Never echo full JWT bodies.
sub _sanitize_provider_error {
    my ($code, $body) = @_;
    $body //= '';
    $body =~ s/\s+/ /g;
    # x.AI answers 403 for BOTH "credential rejected" and "subscription/credit
    # limit reached". Collapsing both into "login expired" sent humans to
    # re-auth a perfectly valid token AND hid the real cause from Router's
    # _credits_exhausted, so the free-model fallback never engaged and the turn
    # just dead-ended (todo #2374).
    if ($body =~ /spending.?limit|personal-team-blocked|out of credits|add credits|upgrade at/i
        && $body !~ /unauthenticated|bad-credentials|invalid.?token|token could not be validated/i) {
        return 'SuperGrok/xAI quota or spending limit reached — add credits or wait for the reset; falling back to a free model';
    }
    if ($code == 401 || $code == 403
        || $body =~ /unauthenticated|bad-credentials|invalid.?token|token could not be validated/i) {
        return 'SuperGrok/xAI login expired or invalid — re-auth (hermes auth add xai-oauth) then run script/sync_supergrok_token.pl';
    }
    # Keep short; strip obvious token-shaped blobs
    $body =~ s/eyJ[A-Za-z0-9_\-]{20,}\.[A-Za-z0-9_\-.]{10,}/[redacted-jwt]/g;
    return length($body) > 180 ? substr($body, 0, 180) . '…' : $body;
}

sub resolve_prepaid_key {
    my ($self, $c) = @_;
    $self->{_last_cred_source} = undef;
    # 1) True runtime secrets (pods / compose as comserv user)
    for my $p ($self->_runtime_secret_paths) {
        my $k = _read_secret_file($p);
        return $self->_remember_source('supergrok_file', $k) if $k;
    }
    # 2) Env
    if ($ENV{SUPERGROK_OAUTH_TOKEN} && length $ENV{SUPERGROK_OAUTH_TOKEN}) {
        return $self->_remember_source('supergrok_env', $ENV{SUPERGROK_OAUTH_TOKEN});
    }
    if ($ENV{XAI_OAUTH_TOKEN} && length $ENV{XAI_OAUTH_TOKEN}) {
        return $self->_remember_source('supergrok_env', $ENV{XAI_OAUTH_TOKEN});
    }
    # 3) Live Hermes OAuth store (workstation freshest after hermes auth refresh)
    my $oauth = _supergrok_oauth_token_from_file($self->hermes_auth_json_path);
    if ($oauth) {
        return $self->_remember_source('supergrok_oauth', $oauth);
    }
    # 4) Host secrets dir last (may lag Hermes — keep for containers that only mount it)
    for my $p ($self->_workstation_secret_paths) {
        my $k = _read_secret_file($p);
        return $self->_remember_source('supergrok_file', $k) if $k;
    }
    my $schema = eval { $c && $c->model('DBEncy')->schema } or return undef;
    # Oct 30 2026: was "first active row of ANY user" (could pick another user's own key). Now the shared lookup:
    # own row -> site row -> owner/system row.
    require Comserv::Util::AI::UserKeys;
    for my $svc (qw(supergrok xai-oauth)) {
        my $r = Comserv::Util::AI::UserKeys->get_user_key($c, $svc, schema => $schema, allow_owner => 1);
        my $dbk = $r->{key} or next;
        return $self->_remember_source('db_supergrok', $dbk);
    }
    return undef;
}

sub resolve_paid_key {
    my ($self, $c) = @_;
    $self->{_last_cred_source} = undef;
    # 2026-10-26: DB first (own row -> site row -> workstation-wide row), then /run/secrets,
    # then env (GROK_API_KEY / XAI_API_KEY) as the last resort. Shared lookup:
    # Comserv::Util::AI::ApiKeyResolver. This key is pay-as-you-go x.ai, not Super Grok.
    require Comserv::Util::AI::ApiKeyResolver;
    my $r = Comserv::Util::AI::ApiKeyResolver->resolve($c, 'grok', system => 1);
    return undef unless $r->{key};
    my $src = $r->{source} // '';
    return $self->_remember_source($src =~ /^db_/ ? 'db' : $src eq 'k8s_secret' ? 'k8s'
        : $src eq 'env_GROK_API_KEY' ? 'env_grok' : $src eq 'env_XAI_API_KEY' ? 'env_xai' : $src, $r->{key});
}

sub _resolve_api_key {
    my ($self, $c, $api_key) = @_;
    $self->{_last_cred_source} = undef;
    if ($api_key && length $api_key) {
        return $self->_remember_source('explicit', $api_key);
    }
    return $self->resolve_prepaid_key($c) || $self->resolve_paid_key($c);
}

sub is_prepaid_source {
    my ($self) = @_;
    my $s = $self->{_last_cred_source} || '';
    return $s =~ /supergrok|oauth/ ? 1 : 0;
}

sub _is_chat_model_id {
    my ($id) = @_;
    return 0 unless $id;
    return $id !~ /embed|rerank|bge|nomic|clip|whisper|tts|imagine-image|imagine-video/i;
}

sub _label_models {
    my ($self, @ids) = @_;
    my $prepaid = $self->is_prepaid_source;
    my @out;
    for my $id (@ids) {
        next unless $id && _is_chat_model_id($id);

        # Attach real list price. x.AI's /v1/models carries no pricing, so we
        # use the local table. $known is 0 when the id is not in the table —
        # those are NOT free; the UI shows "cost not published" instead of $0.
        my ($pp, $pc, $known) = _xai_price($id);

        push @out, {
            id      => $id,
            label   => $prepaid ? "SuperGrok: $id" : $id,
            prepaid => $prepaid ? 1 : 0,
            price_prompt     => ($known ? $pp : undef),
            price_completion => ($known ? $pc : undef),
            price_known      => $known ? 1 : 0,
        };
    }
    # Pin grok-4.7 first (Shanta Nov 21: no cost difference vs 4.6, use the better model).
    @out = sort {
        ($b->{id} eq 'grok-4.7') <=> ($a->{id} eq 'grok-4.7')
        || $a->{id} cmp $b->{id}
    } @out;
    return @out;
}

sub list_models {
    my ($self, $c, $api_key, %opts) = @_;
    my $mode = $opts{mode} || 'auto';
    if ($mode eq 'prepaid') {
        $api_key = $api_key || $self->resolve_prepaid_key($c);
    }
    elsif ($mode eq 'paid') {
        $api_key = $api_key || $self->resolve_paid_key($c);
    }
    else {
        $api_key = $self->_resolve_api_key($c, $api_key);
    }
    return { success => 0, error => 'No active SuperGrok/Grok credential found' } unless $api_key;

    # eval #33: when the live list fails (OAuth often 403s /v1/models) the
    # page poll retried every ~20 s, waiting up to 8 s and logging a warning
    # each time (1,846 warnings in 7 days). Cache the fallback catalog: 15 min
    # after the first failure, then 6 hours on a repeated 403, and log only
    # once per streak (Nov 23 2026).
    our %LIVE_FAIL_UNTIL;
    our %LIVE_FAIL_STREAK;
    our %LIVE_FAIL_LOGGED;
    my $fail_key = $mode . '|' . substr($api_key, -6);
    if (($LIVE_FAIL_UNTIL{$fail_key} || 0) > time && $self->is_prepaid_source) {
        my @out = $self->_label_models(@SUPERGROK_CHAT_FALLBACK);
        return { success => 1, models => \@out, count => scalar @out,
                 source => $self->{_last_cred_source} || '', fallback => 1 };
    }

    my $ua  = LWP::UserAgent->new(timeout => 8);
    my $res = try {
        $ua->get('https://api.x.ai/v1/models',
            'Authorization' => "Bearer $api_key",
            'Content-Type'  => 'application/json',
        );
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'grok_list_models', "x.AI request failed: $_");
        return undef;
    };

    if ($res && $res->is_success) {
        my $data = try { decode_json($res->decoded_content) } catch { undef };
        if ($data) {
            my @ids = grep { $_ } map { $_->{id} } @{ $data->{data} || [] };
            my @out = $self->_label_models(@ids);
            if (@out) {
                delete $LIVE_FAIL_STREAK{$fail_key};
                delete $LIVE_FAIL_LOGGED{$fail_key};
                delete $LIVE_FAIL_UNTIL{$fail_key};
                return { success => 1, models => \@out, count => scalar @out,
                         source => $self->{_last_cred_source} || '' };
            }
        }
    }

    # Prepaid token present but /v1/models failed (OAuth sometimes 403s the
    # catalog). Still offer the Hermes SuperGrok chat set so the picker works.
    if ($self->is_prepaid_source) {
        my @out = $self->_label_models(@SUPERGROK_CHAT_FALLBACK);
        my $code = $res ? $res->code : 'none';
        my $streak = ++$LIVE_FAIL_STREAK{$fail_key};
        my $ttl = ($streak > 1 && "$code" eq '403') ? 6 * 3600 : 15 * 60;
        $LIVE_FAIL_UNTIL{$fail_key} = time + $ttl;
        unless ($LIVE_FAIL_LOGGED{$fail_key}) {
            my $hrs = $ttl >= 3600 ? sprintf('%.0f hours', $ttl / 3600) : sprintf('%d min', $ttl / 60);
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'grok_list_models',
                "Live x.AI model list failed (HTTP $code); using SuperGrok prepaid fallback catalog for $hrs"
                . ($streak > 1 ? ' (repeated failure, further warnings suppressed until success or cache expiry)' : ''));
            $LIVE_FAIL_LOGGED{$fail_key} = 1;
        }
        return { success => 1, models => \@out, count => scalar @out,
                 source => $self->{_last_cred_source} || '', fallback => 1 };
    }

    return { success => 0, error => 'Provider API error' };
}

# Chat completion against x.AI (Grok). Migrated from v1 Model::Grok::chat.
# Returns { success, response, model, usage } to match the v2 shape.
sub chat {
    my ($self, $c, %args) = @_;

    my $api_key = $self->_resolve_api_key($c, $args{api_key});
    return { success => 0, error => 'No active grok API key found' } unless $api_key;

    my $messages = $args{messages} || [];
    return { success => 0, error => 'No messages provided' }
        unless ref($messages) eq 'ARRAY' && @$messages;

    my $harm = eval {
        require Comserv::Util::AI::HarmRefusal;
        Comserv::Util::AI::HarmRefusal::scan_messages($messages);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'chat',
            "HarmRefusal failed closed: $@");
        return { success => 0, refused => 1, error => 'Chat safety check failed. The question was not sent.' };
    }
    if ($harm) {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'chat',
            Comserv::Util::AI::HarmRefusal::log_line($harm, eval { $c->session->{user_id} }));
        return Comserv::Util::AI::HarmRefusal::reply_hash($harm);
    }

    my $model = $args{model} || ($self->is_prepaid_source ? 'grok-4.7' : 'grok-3');
    # Never send "supergrok/grok-4.6" / "supergrok|grok-4.6" to x.AI — bare id only
    # (CSC-20260914-4380). Router should already strip; belt-and-suspenders here.
    $model =~ s/^(?:supergrok|grok-oauth|grok|x-ai)[|\/]//i if defined $model;
    my $payload = {
        model       => $model,
        messages    => $messages,
        temperature => 0.7,
        max_tokens  => $args{max_tokens} // 2048,
    };
    if ($args{use_search}) {
        $payload->{search_parameters} = { mode => 'auto' };
    }

    my $ua = LWP::UserAgent->new(timeout => 180);
    $ua->agent('Comserv-AI/1.0');
    my $req = HTTP::Request->new(POST => 'https://api.x.ai/v1/chat/completions');
    $req->header('Content-Type'  => 'application/json');
    $req->header('Authorization' => "Bearer $api_key");
    $req->content(encode_json($payload));

    my $res = try { $ua->request($req) } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'grok_chat', "x.AI request failed: $_");
        # Pass the transport failure through VERBATIM so Router's
        # _credits_exhausted can match it ("can't connect", "timed out")
        # and fall through to the free-model chain instead of dead-ending.
        return { success => 0, error => "Can't connect to api.x.ai:443: $_" };
    };
    unless ($res && $res->is_success) {
        my $code = $res ? $res->code : 599;
        my $raw  = $res ? ($res->decoded_content // '') : 'no response';
        my $safe = _sanitize_provider_error($code, substr($raw, 0, 300));
        # A 403 is NOT automatically an auth failure: x.AI also returns 403 for
        # a spent subscription ("personal-team-blocked:spending-limit"). Flagging
        # that as auth_failed made callers (Git.pm suggest_commit_message) tell
        # the user to re-auth when the real fix is credits/fallback
        # (todo #2374 / #2375).
        my $is_quota = ($raw =~ /spending.?limit|personal-team-blocked|out of credits|add credits|upgrade at/i
            && $raw !~ /unauthenticated|bad-credentials|invalid.?token|token could not be validated/i) ? 1 : 0;
        my $auth_fail = (!$is_quota
            && ($code == 401 || $code == 403
                || $raw =~ /unauthenticated|bad-credentials|invalid.?token/i)) ? 1 : 0;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'grok_chat',
            "x.AI chat HTTP $code source=" . ($self->{_last_cred_source} || '?')
                . " auth_failed=$auth_fail detail=" . substr($safe, 0, 120));
        # Keep a machine-readable prefix so Router fallback can still match 401/403/429.
        return {
            success => 0,
            error   => $auth_fail
                ? $safe
                : "$code $safe",
            ($auth_fail ? (auth_failed => 1) : ()),
        };
    }

    my $data = try { decode_json($res->decoded_content) } catch { undef };
    return { success => 0, error => 'Bad JSON from Grok' } unless $data;

    my $text = '';
    if ($data->{choices} && ref($data->{choices}) eq 'ARRAY' && @{$data->{choices}}) {
        $text = $data->{choices}[0]{message}{content} // '';
    }
    return { success => 1, response => $text, model => $data->{model} || $model, usage => $data->{usage} || {} };
}

# Admin-only sync: returns the live catalog (UI stores it in metadata if desired).
sub sync_models {
    my ($self, $c, $api_key) = @_;
    return $self->list_models($c, $api_key);
}

__PACKAGE__->meta->make_immutable;

1;
