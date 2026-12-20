package Comserv::Model::AI::Usage;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Try::Tiny;
use JSON;
use DateTime;
use LWP::UserAgent;
use Comserv::Util::Logging;

has 'logging' => (
    is      => 'ro',
    lazy    => 1,
    default => sub { Comserv::Util::Logging->instance },
);

=head1 NAME

Comserv::Model::AI::Usage - AI usage logging, cost estimation, and plan quota integration

=head1 DESCRIPTION

Central place to record every AI call (local + paid providers) for:
- Billing / overage tracking
- Plan quota enforcement (free daily local calls)
- Capacity monitoring

This replaces the giant _log_ai_usage private method that used to live in AI.pm.

=cut

=head2 log

    $usage->log($c, %args);

Required/important args:
    user_id, site_id, provider, model, prompt_tokens, completion_tokens, total_tokens
    duration_ms, request_type, conversation_id, status, error_message, ollama_host
    metadata (hashref)

Optional:
    guest_session_id, estimated_cost_usd
    grounding (hashref from Comserv::Model::AI2::Grounding::ledger_fields —
      grounded, golden_hit_count, candidate_hit_count, snippet_ids,
      flagged_count, feature; see Comserv::Util::AI::Ledger)

This method also reads the current membership plan and writes:
    plan_id, plan_ai_requests_per_day, within_free_quota, billing_status

=cut

# ---- Provenance: which site, domain, port and server produced this row ------
# Dec 17 2026: rows were landing with site_id NULL and no host identity, so
# per-site and per-host AI usage reports could not count them. The app already
# knows all four values; resolve them in one place and let every writer reuse it.
my %SITE_ID_BY_NAME;

# Hostname or IPv4 only. HTTP_HOST is client-controlled; anything else would
# be written into the usage ledger and pollute it.
sub _ledger_host {
    my ($host) = @_;
    return undef unless defined $host;
    $host =~ s/^\s+|\s+$//g;
    $host =~ s/:\d+\z//;
    return undef if $host eq '' || length($host) > 253;
    if ($host =~ /\A(?:\d{1,3}\.){3}\d{1,3}\z/) {
        return undef if grep { $_ > 255 } split /\./, $host;
        return $host;
    }
    return undef if $host =~ /[^A-Za-z0-9.\-]/ || $host =~ /\A[-.]|[-.]\z|\.\./;
    my @labels = split /\./, $host;
    return undef if grep { length($_) < 1 || length($_) > 63 } @labels;
    return lc $host;
}

sub _site_id_from_name {
    my ($schema, $name) = @_;
    return undef unless $schema && defined $name && length $name;
    my $key = $name;
    $key =~ s/^\s+|\s+$//g;
    return undef unless length $key;
    # Hits only. A miss or a DB error must not stick for the life of a
    # Starman worker: a site created later would stay unresolved.
    return $SITE_ID_BY_NAME{$key} if exists $SITE_ID_BY_NAME{$key};
    # NOTE: search({...}, {rows => 1})->get_column('id')->first throws
    # "Generic Subquery Limit does not work on resultsets without an order".
    # Fetch the row, read the id. Match on sites.name (column collation).
    # A DBIC arrayref is an OR of conditions, not a bind, so the old
    # [ 'LOWER(TRIM(name)) = ?', $key ] form never ran. Raw SQL does not
    # belong here.
    my $site = eval {
        $schema->resultset('Site')->search(
            { name => $key },
            { order_by => { -asc => 'me.id' } },
        )->first;
    };
    if ($@) {
        # Caller has no request. Logging accepts an undefined context.
        Comserv::Util::Logging->instance->log_with_details(
            undef, 'warn', __FILE__, __LINE__, '_site_id_from_name',
            "Site name lookup failed: $@");
        return undef;
    }
    my $id = $site ? $site->id : undef;
    return undef unless defined $id;
    $SITE_ID_BY_NAME{$key} = $id;
    return $id;
}

sub _pick {
    for my $v (@_) {
        return $v if defined $v && !ref $v && length $v;
    }
    return undef;
}

# Returns { site_id, sitename, domain, port, server }. Never dies: a CLI or
# background caller has no request, so those fields simply come back undef.
sub provenance {
    my ($c, $schema, $sitename_arg) = @_;

    my %p;
    # $sitename_arg is the caller's sitename (log() used to read $args{sitename}
    # before this helper existed). It wins over the session.
    $p{sitename} = _pick(
        $sitename_arg,
        (eval { $c->session->{SiteName} }),
        (eval { $c->stash->{SiteName} }),
        (eval { $c->stash->{site_name} }),
        (eval { $c->config->{sitename} }),
    );

    # SiteID lives in the session for browser requests and in the stash for
    # requests built by SiteSetup; name is the last resort (and the only one
    # available to background jobs that inherit a site's config).
    my $sid = _pick(
        (eval { $c->session->{SiteID} }),
        (eval { $c->stash->{SiteID} }),
        (eval { $c->stash->{site_id} }),
    );
    $sid = _site_id_from_name($schema, $p{sitename}) if !$sid && defined $p{sitename};
    $p{site_id} = $sid;

    my $env = eval { $c->req->env } || {};
    my $raw_domain = _pick(
        $env->{'comserv.orig_http_host'},
        $env->{HTTP_HOST},
        (eval { $c->req->uri->host }),
        $ENV{COMSERV_DOMAIN},
    );
    $p{domain} = _ledger_host($raw_domain);

    $p{port} = _pick(
        $env->{SERVER_PORT},
        (eval { $c->req->uri->port }),
        $ENV{COMSERV_PORT},
    );

    $p{server} = _pick(
        (eval { require Comserv::Util::Logging; Comserv::Util::Logging->get_system_identifier() }),
        $ENV{SYSTEM_IDENTIFIER},
        (eval { require Sys::Hostname; Sys::Hostname::hostname() }),
        $ENV{HOSTNAME},
    );

    return \%p;
}

sub log {
    my ($self, $c, %args) = @_;

    eval {
        my $schema = $c->model('DBEncy')->schema;
        return unless $schema;

        # Callers that pass sitename (not a session) still resolve a site.
        # Strip it so it cannot leak into a later column hash.
        my $sitename_arg = $args{sitename};
        delete $args{sitename};
        my $prov        = provenance($c, $schema, $sitename_arg);
        my $user_id     = $args{user_id}     // $c->session->{user_id};
        my $site_id     = $args{site_id}     // $prov->{site_id};
        my $guest_id    = $args{guest_session_id} // $c->session->{guest_session_id};
        my $provider    = $args{provider}    // 'ollama';
        my $model       = $args{model}       // 'unknown';
        my $pt          = $args{prompt_tokens}     // 0;
        my $ct          = $args{completion_tokens} // 0;
        my $tot         = $args{total_tokens}      // ($pt + $ct);
        my $dur_ms      = $args{duration_ms};
        my $req_type    = $args{request_type} // 'chat';
        my $conv_id     = $args{conversation_id};
        my $status      = $args{status} // 'success';
        my $err_msg     = $args{error_message};
        my $ollama_host = $args{ollama_host};
        my $ip          = $c->request ? $c->request->address : undef;
        my $meta        = $args{metadata} || {};

        # Ledger grounding fields (Golden Data / Anti-Hallucination). Always
        # mirrored into metadata.grounding; real columns only once schema-compare
        # has added them to ai_usage_logs (see Comserv::Util::AI::Ledger).
        require Comserv::Util::AI::Ledger;
        my $ledger_cols = Comserv::Util::AI::Ledger->prepare($schema, $args{grounding}, $meta);

        $pt  += 0; $ct += 0; $tot += 0;

        # Model failover (AISYSTEM plan §5e): attempt/fallback facts ride in
        # metadata.fallover, like metadata.grounding.
        $meta->{fallover} = $args{fallover} if ref $args{fallover} eq 'HASH';
        # One-ledger tags (AISYSTEM item 4): every row says which worktree /
        # branch served it, for which site and user, unless the caller set them.
        $meta->{branch}   //= _app_branch($c);
        $meta->{sitename} //= $prov->{sitename};
        $meta->{username} //= eval { $c->session->{username} };
        $meta->{domain}   //= $prov->{domain};
        $meta->{port}     //= $prov->{port};
        $meta->{server}   //= $prov->{server};
        delete $meta->{$_} for grep { !defined $meta->{$_} } qw(branch sitename username domain port server);
        # Oct 30 2026: who pays. A user's own key (key_owner=user) bills to that user and is kept OUT of the owner's
        # shared caps (~/.comserv/ai_caps.json; Router::openrouter_spend skips billing_status=user_key). Still logged + tagged.
        my $kt = ref $args{key_tags} eq 'HASH' ? $args{key_tags} : (eval { ref $c->stash->{ai_key_tags} eq 'HASH' ? $c->stash->{ai_key_tags} : undef } || {});
        $meta->{key_owner}  //= $kt->{key_owner}  if defined $kt->{key_owner};
        $meta->{key_row_id} //= $kt->{key_row_id} if defined $kt->{key_row_id};
        $meta->{bill_to_user_id} //= $kt->{bill_to_user_id} if defined $kt->{bill_to_user_id};
        # A "success" with no text is not a success (Ollama and some
        # providers answer 200 with nothing). With text but 0 tokens the
        # provider just did not report usage: keep success, flag it.
        if ($status eq 'success' && exists $args{response_text}) {
            (my $txt = $args{response_text} // '') =~ s/^\s+|\s+$//g;
            if (!length $txt) {
                $status  = 'error';
                $err_msg = $err_msg || 'empty_output: provider returned success with no text';
                $meta->{empty_output} = 1;
            } elsif (!$tot) {
                $meta->{tokens_unreported} = 1;
            }
        }

        my $cost = $args{estimated_cost_usd};
        unless (defined $cost) {
            $cost = $self->_estimate_cost_usd($provider, $model, $pt, $ct);
        }
        # :free slugs cost $0 unless the provider actually charged
        # (actual_cost_usd > 0). Token-rate estimates must not book dollars.
        if ($model =~ /:free\z/) {
            my $actual = $args{actual_cost_usd};
            my $was = $cost;
            $cost = (defined $actual && $actual > 0) ? $actual : 0;
            $meta->{cost_zeroed_free} = 0 + $was if !$cost && $was && $was > 0;
        }

        # === Plan quota integration ===
        my $plan_id = undef;
        my $plan_quota = 0;
        my $within_free = 1;
        my $bill_status = 'free';

        eval {
            my $memb_model = $c->model('Membership');
            if ($memb_model && $site_id) {
                $plan_quota = $memb_model->get_ai_daily_quota_for_site($c, $site_id, $user_id) || 0;

                my $active_mem = $memb_model->get_active_plan($c, $user_id, $site_id);
                $plan_id = $active_mem ? $active_mem->id : undef;

                my ($is_within, $used_today) = $memb_model->is_ai_call_within_free_quota($c, $site_id, $provider, $user_id);
                $within_free = $is_within ? 1 : 0;

                my $is_paid_provider = $provider && lc($provider) ne 'ollama';
                if ($is_paid_provider) {
                    $bill_status = 'paid_provider';
                } elsif ($plan_quota > 0 && !$within_free) {
                    $bill_status = 'overage';
                } else {
                    $bill_status = 'free';
                }

                $meta->{plan_quota} = $plan_quota;
                $meta->{used_today_before_this} = $used_today;
                $meta->{within_free_quota} = $within_free;
            }
        };

        $bill_status = 'user_key' if ($meta->{key_owner} // '') eq 'user';
        $schema->resultset('AiUsageLog')->create({
            user_id                  => $user_id,
            site_id                  => $site_id,
            guest_session_id         => $guest_id,
            provider                 => $provider,
            model                    => $model,
            prompt_tokens            => $pt,
            completion_tokens        => $ct,
            total_tokens             => $tot,
            estimated_cost_usd       => $cost,
            duration_ms              => $dur_ms,
            request_type             => $req_type,
            conversation_id          => $conv_id,
            status                   => $status,
            error_message            => $err_msg,
            ip_address               => $ip,
            ollama_host              => $ollama_host,
            plan_id                  => $plan_id,
            plan_ai_requests_per_day => $plan_quota,
            within_free_quota        => $within_free,
            billing_status           => $bill_status,
            metadata                 => (ref($meta) ? encode_json($meta) : $meta),
            %$ledger_cols,
        });

        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'log',
            sprintf("Logged AI usage: provider=%s model=%s tokens=%s/%s cost=%.6f site=%s user=%s status=%s",
                $provider, $model, $pt, $ct, $cost, $site_id//'-', $user_id//'-', $status)
            . Comserv::Util::AI::Ledger->log_suffix($args{grounding}));
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'log',
            "Failed to write ai_usage_logs: $@");
    }
}

=head2 _estimate_cost_usd (internal)

Very rough per-token cost estimates. Used only when provider does not return usage.

=cut

sub _estimate_cost_usd {
    my ($self, $provider, $model, $prompt_tokens, $completion_tokens) = @_;

    $provider  ||= '';
    $model     ||= '';

    # Very rough pricing (2026 estimates) - update as needed
    my %pricing = (
        'grok' => {
            default => { prompt => 0.000002, completion => 0.000006 },
            'grok-4' => { prompt => 0.000002, completion => 0.000006 },
            'grok-4.6' => { prompt => 0.000002, completion => 0.000006 },
        },
        'supergrok' => {
            default => { prompt => 0.000002, completion => 0.000006 },
            'grok-4.6' => { prompt => 0.000002, completion => 0.000006 },
        },
        'openrouter' => {
            default => { prompt => 0.0000005, completion => 0.0000015 },
        },
        'openai' => {
            'gpt-4o' => { prompt => 0.000005, completion => 0.000015 },
            default  => { prompt => 0.000002, completion => 0.000002 },
        },
    );

    my $p = lc($provider);
    my $m = lc($model);
    return sprintf('%.6f', 0) if $m =~ /:free\z/;

    my $rates = $pricing{$p} && $pricing{$p}{$m} ? $pricing{$p}{$m} : $pricing{$p}{default};
    $rates ||= { prompt => 0, completion => 0 };

    my $cost = ($prompt_tokens * $rates->{prompt}) + ($completion_tokens * $rates->{completion});
    return sprintf("%.6f", $cost);
}

sub _load_config {
    my ($self, $c) = @_;
    my $path;
    eval { $path = $c->path_to('root', 'config', 'ai_usage.json') if $c && $c->can('path_to') };
    $path ||= 'root/config/ai_usage.json';
    my $cfg = {
        alert_percent                 => 80,
        supergrok_monthly_limit_usd   => 30,
        supergrok_monthly_request_limit => 400,
    };
    if ($path && -e $path && open my $fh, '<', $path) {
        my $raw = do { local $/; <$fh> };
        close $fh;
        my $parsed = eval { decode_json($raw) };
        if (ref($parsed) eq 'HASH') {
            $cfg->{$_} = $parsed->{$_} for keys %$parsed;
        }
    }
    return $cfg;
}

# Daily rollup from ai_usage_logs — which models ran and what they cost.
sub daily_model_summary {
    my ($self, $c, $days) = @_;
    $days = 14 unless $days && $days =~ /^\d+$/;
    my @rows;
    eval {
        my $schema = $c->model('DBEncy')->schema or return;
        my $since = DateTime->now->subtract(days => $days)->ymd . ' 00:00:00';
        my $rs = $schema->resultset('AiUsageLog')->search({
            created_at    => { '>=' => $since },
            request_type  => { -not_in => [qw(grok_balance_check provider_snapshot openrouter_call)] },
        }, { order_by => { -desc => 'created_at' }, rows => 2000 });
        my %by;
        while (my $log = $rs->next) {
            my $day = '';
            if (my $ts = $log->created_at) {
                $day = $ts->can('ymd') ? $ts->ymd : substr("$ts", 0, 10);
            }
            my $prov = $log->provider || 'unknown';
            my $mod  = $log->model || 'unknown';
            next if $mod eq '_api_snapshot' || $mod eq 'xai-usage-check';
            my $k = "$day\t$prov\t$mod";
            $by{$k}{day}      = $day;
            $by{$k}{provider} = $prov;
            $by{$k}{model}    = $mod;
            $by{$k}{calls}   += 1;
            $by{$k}{ok}      += (($log->status || '') eq 'success') ? 1 : 0;
            $by{$k}{tokens}  += $log->total_tokens || 0;
            $by{$k}{cost}    += $log->estimated_cost_usd || 0;
        }
        @rows = sort { $b->{day} cmp $a->{day} || $a->{provider} cmp $b->{provider} || $a->{model} cmp $b->{model} }
                values %by;
        for my $r (@rows) {
            $r->{cost} = sprintf('%.4f', $r->{cost} || 0);
            $r->{cost_per_ok} = ($r->{ok} && $r->{ok} > 0)
                ? sprintf('%.5f', ($r->{cost} || 0) / $r->{ok})
                : '0.00000';
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'daily_model_summary',
            "Failed to build daily model summary: $@");
    }
    return \@rows;
}

# Git branch of the serving app tree, read once from .git/HEAD (no git exec).
my $APP_BRANCH;
sub _app_branch {
    my ($c) = @_;
    return $APP_BRANCH if defined $APP_BRANCH;
    $APP_BRANCH = '';
    eval {
        my $dir = $c->path_to('') . '';
        for (1 .. 4) {
            my $g = "$dir/.git";
            if (-f $g) {   # worktree: "gitdir: /path/.git/worktrees/<name>"
                open my $fh, '<', $g or die; my $l = <$fh>; close $fh;
                ($g) = $l =~ /^gitdir:\s*(\S+)/ or die;
            }
            if (-d $g && -f "$g/HEAD") {
                open my $fh, '<', "$g/HEAD" or die; my $h = <$fh>; close $fh;
                $APP_BRANCH = $h =~ m{^ref:\s*refs/heads/(\S+)} ? $1 : substr($h, 0, 12);
                last;
            }
            $dir =~ s{/[^/]+/?$}{} or last;
        }
        1;
    };
    return $APP_BRANCH;
}

our %OR_STATUS_CACHE;   # 60s: usage_live, the page and every paid failover candidate ask
sub fetch_openrouter_status {
    my ($self, $c) = @_;
    return { %{ $OR_STATUS_CACHE{data} }, cached => 1 }
        if $OR_STATUS_CACHE{at} && time - $OR_STATUS_CACHE{at} < 60;
    my $out = { provider => 'openrouter', source => 'openrouter_auth_key', ok => 0 };
    my $key;
    eval {
        my $prov = $c->model('AI2::Provider::OpenRouter');
        $key = $prov->_resolve_api_key($c, undef, system => 1) if $prov && $prov->can('_resolve_api_key');
    };
    unless ($key) {
        $out->{error} = 'No OpenRouter API key';
        return $out;
    }
    my $ua = LWP::UserAgent->new(timeout => 10);
    my $res = eval {
        $ua->get('https://openrouter.ai/api/v1/auth/key',
            Authorization => "Bearer $key",
            Accept        => 'application/json',
        );
    };
    if ($@ || !$res) {
        $out->{error} = "OpenRouter request failed: $@";
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'fetch_openrouter_status', $out->{error});
        return $out;
    }
    $out->{http_status} = $res->code;
    unless ($res->is_success) {
        $out->{error} = 'OpenRouter returned ' . $res->status_line;
        return $out;
    }
    my $data = eval { decode_json($res->decoded_content) } || {};
    my $d = $data->{data} || $data;
    $out->{ok}          = 1;
    $out->{usage}       = 0 + ($d->{usage} // 0);
    $out->{limit}       = defined $d->{limit} ? 0 + $d->{limit} : undef;
    $out->{remaining}   = defined $d->{limit_remaining} ? 0 + $d->{limit_remaining} : undef;
    $out->{is_free_tier}= $d->{is_free_tier} ? 1 : 0;
    $out->{auto_fill}   = 0;
    if ($out->{limit} && $out->{limit} > 0) {
        $out->{pct} = sprintf('%.1f', 100 * $out->{usage} / $out->{limit});
    }
    $out->{exhausted} = (defined $out->{remaining} && $out->{remaining} <= 0) ? 1 : 0;
    # Key spend windows as OpenRouter reports them (UTC day/week/month).
    for my $w (qw(daily weekly monthly)) {
        $out->{"usage_$w"} = 0 + $d->{"usage_$w"} if defined $d->{"usage_$w"};
    }
    $out->{day_usd}   = $out->{usage_daily}   if defined $out->{usage_daily};
    $out->{week_usd}  = $out->{usage_weekly}  if defined $out->{usage_weekly};
    $out->{month_usd} = $out->{usage_monthly} if defined $out->{usage_monthly};
    # Account balance: GET /api/v1/credits (total_credits - total_usage).
    my $cr = eval {
        my $r = $ua->get('https://openrouter.ai/api/v1/credits',
            Authorization => "Bearer $key", Accept => 'application/json');
        $r && $r->is_success ? decode_json($r->decoded_content) : undef;
    };
    if (ref $cr eq 'HASH') {
        my $cd = $cr->{data} || $cr;
        if (defined $cd->{total_credits}) {
            $out->{total_credits} = 0 + $cd->{total_credits};
            $out->{total_usage}   = 0 + ($cd->{total_usage} // 0);
            $out->{balance_usd}   = 0 + sprintf('%.4f', $out->{total_credits} - $out->{total_usage});
            $out->{exhausted}     = 1 if $out->{balance_usd} <= 0;
        }
    }
    $out->{fetched_at} = time;
    %OR_STATUS_CACHE = (at => time, data => { %$out });
    return $out;
}

sub supergrok_month_status {
    my ($self, $c) = @_;
    my $cfg = $self->_load_config($c);
    my $out = {
        provider      => 'supergrok',
        source        => 'internal_logs+allowance',
        ok            => 0,
        limit_usd     => 0 + ($cfg->{supergrok_monthly_limit_usd} || 30),
        limit_calls   => 0 + ($cfg->{supergrok_monthly_request_limit} || 400),
        alert_percent => 0 + ($cfg->{alert_percent} || 80),
        spend_usd     => 0,
        calls         => 0,
    };
    eval {
        my $schema = $c->model('DBEncy')->schema or return;
        my $start = DateTime->now->truncate(to => 'month')->ymd . ' 00:00:00';
        # SuperGrok only — never mix xAI grok (auto-fill pay-per-token) into this meter.
        my $rs = $schema->resultset('AiUsageLog')->search({
            provider     => 'supergrok',
            created_at   => { '>=' => $start },
            request_type => { -not_in => [qw(grok_balance_check provider_snapshot openrouter_call)] },
            status       => 'success',
        });
        while (my $row = $rs->next) {
            next if ($row->model || '') =~ /^(xai-usage-check|_api_snapshot)$/;
            $out->{calls}     += 1;
            $out->{spend_usd} += $row->estimated_cost_usd || 0;
            $out->{tokens}    += $row->total_tokens || 0;
        }
        $out->{ok} = 1;
    };
    if ($@) {
        $out->{error} = "$@";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'supergrok_month_status',
            "Failed SuperGrok month rollup: $@");
    }
    $out->{spend_usd} = sprintf('%.4f', $out->{spend_usd} || 0);
    my $pct_usd   = $out->{limit_usd}   > 0 ? 100 * $out->{spend_usd} / $out->{limit_usd} : 0;
    my $pct_calls = $out->{limit_calls} > 0 ? 100 * $out->{calls} / $out->{limit_calls} : 0;
    $out->{pct} = sprintf('%.1f', $pct_usd > $pct_calls ? $pct_usd : $pct_calls);
    $out->{over_threshold} = ($out->{pct} + 0) >= $out->{alert_percent} ? 1 : 0;
    $out->{source} = 'internal_logs_only';
    $out->{live_quota} = 0;
    $out->{quota_note} = 'xAI does not publish SuperGrok remaining %. grok.com Settings → Usage is the 43% bar. Numbers below are only our logged SuperGrok chat turns.';
    return $out;
}

# xAI pay-per-token (provider grok) — auto-fill is ON. Informational only.
sub grok_month_status {
    my ($self, $c) = @_;
    my $out = {
        provider    => 'grok',
        source      => 'internal_logs',
        ok          => 0,
        auto_fill   => 1,
        spend_usd   => 0,
        calls       => 0,
        tokens      => 0,
    };
    eval {
        my $schema = $c->model('DBEncy')->schema or return;
        my $start = DateTime->now->truncate(to => 'month')->ymd . ' 00:00:00';
        my $rs = $schema->resultset('AiUsageLog')->search({
            provider     => 'grok',
            created_at   => { '>=' => $start },
            request_type => { -not_in => [qw(grok_balance_check provider_snapshot openrouter_call)] },
            status       => 'success',
        });
        while (my $row = $rs->next) {
            next if ($row->model || '') =~ /^(xai-usage-check|_api_snapshot|_alert_)/;
            $out->{calls}     += 1;
            $out->{spend_usd} += $row->estimated_cost_usd || 0;
            $out->{tokens}    += $row->total_tokens || 0;
        }
        $out->{ok} = 1;
    };
    if ($@) {
        $out->{error} = "$@";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'grok_month_status',
            "Failed xAI grok month rollup: $@");
    }
    $out->{spend_usd} = sprintf('%.4f', $out->{spend_usd} || 0);
    return $out;
}

# Fire a system-error audit when SuperGrok hits 80% — once per calendar day.
sub maybe_alert_supergrok {
    my ($self, $c, $status) = @_;
    $status ||= $self->supergrok_month_status($c);
    return $status unless $status->{over_threshold};

    my $already = 0;
    eval {
        my $schema = $c->model('DBEncy')->schema or return;
        my $today  = DateTime->now->ymd . ' 00:00:00';
        $already = $schema->resultset('AiUsageLog')->search({
            provider     => 'supergrok',
            model        => '_alert_supergrok',
            request_type => 'provider_snapshot',
            created_at   => { '>=' => $today },
        })->count;
    };
    if ($already) {
        $status->{alerted_today} = 1;
        return $status;
    }

    my $msg = sprintf(
        '[Error] SuperGrok usage at %s%% of monthly allowance (\$%s / \$%s, %s requests). Review /ai/usage',
        $status->{pct}, $status->{spend_usd}, $status->{limit_usd}, $status->{calls}
    );
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'maybe_alert_supergrok', $msg);
    eval {
        $self->log($c,
            provider          => 'supergrok',
            model             => '_alert_supergrok',
            request_type      => 'provider_snapshot',
            prompt_tokens     => 0,
            completion_tokens => 0,
            total_tokens      => 0,
            estimated_cost_usd=> $status->{spend_usd},
            status            => 'success',
            metadata          => { pct => $status->{pct}, alert => 1 },
        );
    };
    $status->{alerted_now} = 1;
    $status->{alert_msg}   = $msg;
    return $status;
}

sub snapshot_provider_status {
    my ($self, $c) = @_;
    my $or = $self->fetch_openrouter_status($c);
    my $sg = $self->maybe_alert_supergrok($c);
    my $xk = $self->grok_month_status($c);
    eval {
        if ($or->{ok}) {
            $self->log($c,
                provider          => 'openrouter',
                model             => '_api_snapshot',
                request_type      => 'provider_snapshot',
                estimated_cost_usd=> $or->{usage} || 0,
                prompt_tokens     => 0,
                completion_tokens => 0,
                total_tokens      => 0,
                status            => 'success',
                metadata          => { limit => $or->{limit}, remaining => $or->{remaining}, pct => $or->{pct} },
            );
        }
    };
    return { openrouter => $or, supergrok => $sg, grok => $xk };
}

1;

__PACKAGE__->meta->make_immutable;

__END__

=head1 USAGE (from thin controller or other models)

    $c->model('AI')->usage->log($c,
        provider => 'grok',
        model    => 'grok-4-fast-reasoning',
        prompt_tokens => 120,
        completion_tokens => 340,
        ...
    );

Or via facade helper:

    $c->model('AI')->log_usage($c, %args);

=cut