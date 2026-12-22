package Comserv::Util::AI::HermesOverrunGuard;

# Hermes overrun guard (Oct 3 2026).
# Trips within minutes on Hermes thrash (>= 20 assistant calls / 15 min) or the
# OpenRouter day/week/month caps; drops Hermes to the cheapest working model
# (or pauses it), backs up ~/.hermes/config.yaml, writes notice/log/events and
# a Ledger row; auto-restores when every window is clear.
# Runs from script/hermes_overrun_guard.pl (cron */5) and the 5-minute health
# evaluator loop in script/comserv_server.pl. flock + min interval = idempotent.

use strict;
use Comserv::Util::AppTime ();
use warnings;
use JSON::PP ();
use HTTP::Tiny;
use Fcntl qw(:flock);
use POSIX qw(strftime);
use Comserv::Util::AI::PaidBlock ();
use Comserv::Util::AI::ModelChains ();
use Comserv::Util::AI::ModelTrial ();
use Comserv::Util::Logging ();
use File::Copy ();
use Time::Local qw(timegm timelocal);

# Oct 30 2026 (Shanta): no hard-coded caps. Real caps come from ONE shared file (~/.comserv/ai_caps.json) via
# ModelChains->channel_caps (repo data/ai_model_chains.json is the fallback). %CAPS is only the fail-safe (0 = no paid room).
our %CAPS = (day => 0, week => 0, month => 0);
# What copies of this guard from before Oct 28 hard-coded; used ONLY to predict whether such an old copy would trip.
# OpenRouter caps from the shared file (repo json not known here); %CAPS fail-safe if missing.
sub shared_or_caps { require Comserv::Util::AI::ModelChains; my $c = eval { Comserv::Util::AI::ModelChains->channel_caps(undef, 'openrouter') }; return $c || { %CAPS } }
our %OLD_CODE_CAPS = (day => 1.65, week => 11.50, month => 50);
our $NEAR_CAP_FRAC = 0.6;
# Oct 29 2026 (Shanta, fix B): every log line, notice and alert names WHERE it ran ([:3001 main], [:4005 planning], [cron aisystem]),
# and each run records its GUARD_VERSION in the shared state file. A copy older than the newest recorded version logs one
# SKIPPED line and does nothing (no trip, no restore, no config write). Bump this on every guard behaviour change.
our $GUARD_VERSION = 20261101;   # 20261101: :4006 is the only trip owner unless it missed a call
# Code Guard review: a newer version only wins while it is alive. If it has not run for $VERSION_STALE_S (3 guard intervals),
# the running copy takes over (so removing/stopping the newer copy can never lock every copy out). SKIPPED is logged at most
# once per $SKIP_LOG_EVERY_S per instance; the first skip of an episode also raises a notice + desktop alert.
our $VERSION_STALE_S  = 900;
our $SKIP_LOG_EVERY_S = 3600;
# Nov 1 2026 (Shanta): :4006 is the master for usage trips. The aisystem cron (no port, this worktree) is that
# server's scheduled call. Every other server skips unless the master has missed one call. Health eval is 5 min;
# 10 min is one missed call plus slack so a slow tick is not a miss.
our $MASTER_PORT   = 4006;
our $MASTER_MISS_S = 600;
our $THRASH_N      = 20;
our $THRASH_WINDOW = 900;

our %THRASH_LIMITS = (
    xai_direct      => 30,    # x.ai API key (cash) - Oct 26: tracked apart from Super Grok
    supergrok       => 240,   # runaway brake only; quota is policed by supergrok_daily_guard (Oct 8 replay: normal loops 20-37/15min, 2 parallel agents 113)
    openrouter_paid => 30,
    openrouter_free => 60,
    ollama          => 120,
    other           => 20,
);

# Cheapest first. 'health' = key in data/ai_model_health.json (circuit must not be open).
# 'default' is what Hermes sends to the provider: NEVER provider-prefixed (Oct 5 2026:
# model.default 'openrouter/cohere/...' with provider openrouter -> HTTP 400 'not a valid
# model ID' -> every new session fell through fallback_providers to paid v4-pro).
our @CANDIDATES = (
    # Dec 11 2026: ernie-5.5-flash-preview:free removed. It is no longer free, and
    # hermes_fallback_chain in data/ai_model_chains.json (_chains_20261208) does not
    # list it. chain_candidates appends any leftover @CANDIDATES entry as a last-resort
    # hop, so leaving ernie here still routed the guard to it.
    # Nov 22 2026 (Shanta): north-mini-code:free removed (gone from OpenRouter).
    # Oct 13 2026 (Shanta): north-mini free, then 64K Ollama, then the rest.
    { name => 'ollama-launch/gemma4-64k:latest', provider => 'ollama-launch',
      default => 'gemma4-64k:latest', base_url => 'http://127.0.0.1:11434/v1',
      api_mode => 'chat_completions', ollama => 'gemma4-64k:latest', free => 1 },
    { name => 'openrouter/nvidia/nemotron-3.5-lightning:free', provider => 'openrouter',
      default => 'nvidia/nemotron-3.5-lightning:free', base_url => 'https://openrouter.ai/api/v1',
      api_mode => 'chat_completions', health => 'openrouter|nvidia/nemotron-3.5-lightning:free', free => 1 },
    { name => 'ollama-launch/qwen2.5-coder:14b', provider => 'ollama-launch',
      default => 'qwen2.5-coder:14b', base_url => 'http://127.0.0.1:11434/v1',
      api_mode => 'chat_completions', ollama => 'qwen2.5-coder:14b', free => 1 },
);
# Super Grok (flat-rate subscription, weekly quota). Preferred on thrash trips and first
# in the permanent fallback chain while supergrok_guard_state.json says it has allotment.
# Oct 31 2026 (Shanta: 'not impressed with grok build'): grok-build-0.1 dropped; Super Grok is grok-4.7.
our %SUPERGROK = ( name => 'xai-oauth/grok-4.7', provider => 'xai-oauth',
    default => 'grok-4.7', base_url => 'https://api.x.ai/v1', api_mode => 'codex_responses',
    supergrok => 1 );
# Proposal #34a (eval report 35, Oct 13 2026, Shanta: 'Yes, do all three'): when the OpenRouter $ cap trips and
# Super Grok still has daily budget (supergrok_daily_guard daily_budget), go to grok-4.7.
our %SUPERGROK_CAPS = ( %SUPERGROK, name => 'xai-oauth/grok-4.7', default => 'grok-4.7', sg_budget => 1 );
our $BANNED_RE      = qr/deepseek-v4-pro/i;   # never written anywhere by the guard
# Paid models whose recent use (last 10 min) trips the guard early once the day is
# at $NEAR_CAP_FRAC of the cap (proposal #34b adds tencent/hy4-preview).
our @PAID_WATCH     = ('deepseek-v4-pro', 'tencent/hy4-preview', 'x-ai/grok', 'qwen/qwen3-coder');   # Oct 21: 98 % stop paid coder
# Oct 15 2026 (Shanta): grok only through xai-oauth (Super Grok). Any OpenRouter grok id is
# BLOCKED, not just watched: set_model/set_aliases/write_fallback_providers rewrite it, and
# every run sweeps config default, aliases, fallback, auxiliary and delegation (or_grok_block_plan).
our $OR_GROK_RE     = qr{(?:^openrouter/.*grok|^x-ai/|/x-ai/|^~?x-ai/)}i;
# Nov 12 2026 (Shanta): when Super Grok is unavailable the switch target is particle-1 (cap_exempt);
# $FREE_SAFE is the first free OpenRouter step still in the JSON chain (nemotron).
our $SWITCH_SAFE    = { provider => 'openrouter', default => 'particle-ai/particle-1' };
our $FREE_SAFE      = { provider => 'openrouter', default => 'nvidia/nemotron-3.5-lightning:free' };
our $PAID_WATCH_RE  = do { my $a = join '|', map { quotemeta } @PAID_WATCH; qr/$a/i };
our $OR_MODELS_URL  = 'https://openrouter.ai/api/v1/models';
our $OR_CACHE_TTL   = 6 * 3600;
our $OR_CACHE_STALE = 7 * 86400;
our ($UNPRICED_IN, $UNPRICED_OUT) = (2e-6, 4e-6);   # $/token when endpoint prices are unknown
# Oct 31 2026 (Shanta): x.ai direct API published prices, $/token [in, out, cached in] (x.ai /v1/language-models, Oct 31 2026).
# XaiBilling is a stub, so x.ai cash is estimated as tokens x price and counted in the SHARED cash caps with OpenRouter.
our %XAI_PRICE = ('grok-4.7' => [2e-6, 6e-6, 0.5e-6], 'grok-4.6' => [2e-6, 6e-6, 0.5e-6], 'grok-4.5' => [2e-6, 6e-6, 0.3e-6]);
sub xai_price_call {
    my ($c) = @_;
    my $p = $XAI_PRICE{ $c->{model} // '' } or return ($c->{in} // 0) * $UNPRICED_IN + ($c->{out} // 0) * $UNPRICED_OUT * 1.5;
    my $in = $c->{in} // 0; my $cache = $c->{cache} // 0; $cache = $in if $cache > $in;
    return ($in - $cache) * $p->[0] + $cache * $p->[2] + ($c->{out} // 0) * $p->[1];
}
our @PROVIDER_PREFIXES = qw(openrouter ollama-launch ollama xai-oauth xai);
our @MODEL_KEYS = qw(provider default base_url api_mode);

my $J = JSON::PP->new->canonical->utf8;

sub new {
    my ($class, %a) = @_;
    my $home = $a{home} // $ENV{HOME} // '/home/shanta';
    my $hh   = "$home/.hermes";
    my $self = {
        hermes_home  => $hh,
        config       => "$hh/config.yaml",
        state_file   => "$hh/overrun_guard_state.json",
        skip_file    => "$hh/overrun_guard_skips.json",
        fallback_seen_file => "$hh/overrun_fallback_seen.json",
        notice_file  => "$hh/overrun_notice.txt",
        session_notice => "$hh/overrun_session_notice.json",
        events_file  => "$hh/overrun_guard_events.jsonl",
        log_file     => "$hh/logs/overrun_guard.log",
        agent_log    => $a{agent_log} // "$hh/logs/agent.log",
        lock_file    => "$hh/overrun_guard.lock",
        state_db     => "$hh/state.db",
        or_cache     => "$hh/cache/overrun_guard_openrouter_models.json",
        supergrok_state_file => "$hh/supergrok_guard_state.json",
        hermes_bin   => $a{hermes_bin} // "$home/.local/bin/hermes",
        # Dec 17 2026: every model/alias/fallback/auxiliary write is mirrored to
        # peer Hermes installs (Mint). A peer must set absolute config and
        # hermes_bin. The runner fills those from HERMES_GUARD_PEER_CONFIG and
        # HERMES_GUARD_PEER_BIN, or from this account's home when those are unset.
        # A missing path skips the peer write. A failed backup also skips it.
        # never fatal - the local switch has already happened.
        peers        => $a{peers} // [],
        app_root     => $a{app_root} // '.',
        base_urls    => $a{base_urls} // [ $ENV{COMSERV_GUARD_URL} // (), 'http://127.0.0.1:4006', 'http://127.0.0.1:3001' ],
        min_interval => $a{min_interval} // 240,
        ollama_url   => $a{ollama_url} // 'http://127.0.0.1:11434',
        dry_run      => $a{dry_run} // 0,
        now          => $a{now},
        port         => $a{port} // $ENV{COMSERV_GUARD_PORT},
        %a,
    };
    return bless $self, $class;
}

sub _now { my $s = shift; defined $s->{now} ? $s->{now} : time }

sub pt { my $e = shift // time; local $ENV{TZ} = Comserv::Util::AppTime->app_tz; POSIX::tzset(); strftime('%a %b %d %H:%M PT', localtime $e) }

# ---- pure decision ---------------------------------------------------------
# in: thrash (int|undef), openrouter {ok,day_usd,...}, state {tripped}, caps, thrash_n,
#     thrash_by_class {ok, counts}, limits (hash). 
# When thrash_by_class ok: use per-class counts vs limits for thrash reasons (legacy thrash ignored for reasons).
# Else: legacy thrash behaviour exactly.
sub decide {
    my (%in) = @_;
    my $caps = $in{caps} || shared_or_caps();
    my $tn   = $in{thrash_n} // $THRASH_N;
    my $st   = $in{state} || {};
    my $or   = $in{openrouter} || {};
    my $tbc  = $in{thrash_by_class};
    my $lims = $in{limits} || \%THRASH_LIMITS;
    my @r;
    my $known = 1;
    my $use_tbc = ref $tbc eq 'HASH' && $tbc->{ok};
    if ($use_tbc) {
        my $counts = $tbc->{counts} || {};
        for my $cl (sort keys %$counts) {
            # Nov 11 2026 (Shanta t393u): a cap-exempt model (trials.*.cap_exempt, e.g. particle-1) is never a thrash hand-off
            next if $cl =~ /^model:(.+)\z/ && ref $in{cap_exempt} eq 'HASH' && $in{cap_exempt}{$1};
            my $n = $counts->{$cl} // 0;
            my $lim = exists($lims->{$cl}) ? $lims->{$cl} : ($lims->{other} // 20);
            if ($n >= $lim) {
                push @r, sprintf('thrash: %d %s calls in 15 min (limit %d)', $n, $cl, $lim);
            }
        }
        # legacy thrash/thrash_n ignored for reasons; thrash part treated as known
    } elsif (defined $in{thrash} && !ref($in{thrash}) && $in{thrash} =~ /^-?\d+(?:\.\d+)?$/) {
        # A hashref must not count: on this Perl, 0+$hashref is the memory address,
        # so `thrash => {}` would otherwise trip "limit 20" every time.
        push @r, "thrash: $in{thrash} Hermes calls in 15 min (limit $tn)" if $in{thrash} >= $tn;
    } elsif (!defined $in{thrash}) { $known = 0 }
    if ($or->{ok}) {
        for my $w (qw(day week month)) {
            my $v = $or->{"${w}_usd"};
            next unless defined $v && defined $caps->{$w};
            push @r, sprintf('OpenRouter %s $%.2f over $%.2f cap', $w, $v, $caps->{$w}) if $v >= $caps->{$w};
        }
    } else { $known = 0 }
    # Oct 28 2026 (Shanta, flapping): a restore needs an AUTHORITATIVE OpenRouter reading: every capped window present, and not the
    # live-estimate-only fallback ({live_only}: only an agent.log day estimate when /ai/usage_live was unreachable). Such a reading
    # looks "under every cap" (tiny day figure, no week/month) and restored a tripped guard while day was still $6.31 over $3.
    # It may still TRIP (an estimate over the cap is real), but it can never clear a trip.
    if ($or->{ok}) {
        $known = 0 if $or->{live_only} || $or->{stale};
        for my $w (qw(day week month)) { $known = 0 if defined $caps->{$w} && !defined $or->{"${w}_usd"} }
    }
    # x.ai direct API (cash, own cap): enforced apart from OpenRouter and from the Super Grok quota
    if (ref $in{xai_direct} eq 'HASH' && defined $in{xai_direct}{cap_day} && $in{xai_direct}{cap_day} > 0
        && ($in{xai_direct}{usd} // 0) >= $in{xai_direct}{cap_day}) {
        push @r, sprintf('x.ai direct day $%.2f over $%.2f cap', $in{xai_direct}{usd}, $in{xai_direct}{cap_day});
    }
    my $v4pro_recent = $in{v4pro_recent} // 0;
    if ($v4pro_recent && $or->{ok}) {
        my $dv = $or->{day_usd} // 0;
        my $dc = $caps->{day};
        if (defined $dc && $dv >= $NEAR_CAP_FRAC * $dc && $dv < $dc) {
            my $wm = $in{watch_model} // 'v4-pro';
            $wm = 'v4-pro' if $wm =~ /deepseek-v4-pro/i;
            push @r, sprintf('OpenRouter %s active near cap: day $%.2f >= $%.2f', $wm, $dv, $NEAR_CAP_FRAC * $dc);
        }
    }
    my $over = @r ? 1 : 0;
    # Oct 31 2026 (Shanta): only an authoritative reading can restore a trip. A live-estimate-only, stale, or partial reading
    # (missing day/week/month) can still trip, but never restores (Oct 30 11:03:59 restore with day $6.31 still over $3).
    my $authoritative = ($or->{ok} && !$or->{live_only} && !$or->{stale}
                         && defined $or->{day_usd} && defined $or->{week_usd} && defined $or->{month_usd}) ? 1 : 0;
    my $action = $over ? ($st->{tripped} ? 'hold' : 'trip')
               : $st->{tripped} ? (($known && $authoritative) ? 'restore' : 'hold')
               : 'none';
    return { action => $action, reasons => \@r, over => $over, known => $known, authoritative => $authoritative };
}

# pure: strip a repeated provider prefix ('openrouter/openrouter/x' or 'openrouter/x'
# with provider openrouter -> 'x').
sub normalize_model_id {
    my ($provider, $id) = @_;
    return $id unless defined $id;
    $id =~ s/^\s+|\s+$//g;
    $id =~ s/^['"]|['"]$//g;
    if (defined $provider && length $provider) { 1 while $id =~ s{^\Q$provider\E/}{} }
    return $id;
}

# pure: strip any known provider prefix (for comparing ids written in different forms).
sub bare_model_id {
    my ($id) = @_;
    return '' unless defined $id;
    my $re = join '|', map { quotemeta } @PROVIDER_PREFIXES;
    1 while $id =~ s{^(?:$re)/}{};
    return $id;
}

# pure: provider-qualified alias form ('openrouter/cohere/north-mini-code:free').
sub alias_value {
    my ($c) = @_;
    return $c->{provider} . '/' . normalize_model_id($c->{provider}, $c->{default});
}

# pure: normalize an alias value ('openrouter/openrouter/x' -> 'openrouter/x').
sub normalize_alias {
    my ($v) = @_;
    return $v unless defined $v && $v =~ m{^([^/]+)/(.+)$};
    my ($p, $rest) = ($1, $2);
    return "$p/" . normalize_model_id($p, $rest);
}

# pure: classify an API call record from parse_api_calls into a thrash class for per-provider limits.
sub classify_call {
    my ($call) = @_;
    return 'other' unless ref $call eq 'HASH';
    my $p = lc( $call->{provider} // '' );
    my $m = $call->{model} // '';
    if ($p =~ /^(xai-oauth|supergrok)$/) {
        return 'supergrok';
    }
    return 'xai_direct' if $p eq 'xai';   # Oct 26: x.ai API key = cash, not the Super Grok quota
    if ($p eq 'openrouter') {
        return 'openrouter_free' if $m =~ /:free\z/;
        return 'openrouter_paid';
    }
    if ($p =~ /^(ollama|ollama-launch|custom)$/ || ($p =~ /ollama/ && $m !~ m{/})) {
        return 'ollama';
    }
    return 'other';
}

# pure: how a call is billed (Oct 26, Shanta: track and enforce Super Grok, x.ai direct and OpenRouter
# separately, each by the cash spent in that system). Returns
#   supergrok  - xai-oauth: flat-rate quota, no cash
#   xai_direct - provider xai (API key): cash billed by x.ai
#   openrouter - any OpenRouter call (free ids cost 0; an OpenRouter grok id is still billed by OpenRouter)
#   ollama / other
sub billing_channel {
    my ($provider, $model) = @_;
    my $p = lc($provider // '');
    return 'supergrok'  if $p =~ /^(?:xai-oauth|supergrok)$/;
    return 'xai_direct' if $p eq 'xai';
    return 'openrouter' if $p eq 'openrouter';
    return 'ollama'     if $p =~ /ollama|^custom$/;
    return 'other';
}

# pure: "provider/model (channel)" label that is shown in every alert, so the message names what is billing.
sub billing_label {
    my ($provider, $model) = @_;
    my $ch = billing_channel($provider, $model);
    my $what = ($ch eq 'openrouter' && $model =~ /grok/i) ? 'OpenRouter grok (paid)'
             : $ch eq 'openrouter' ? ($model =~ /:free\z/ ? 'OpenRouter free' : 'OpenRouter paid')
             : $ch eq 'xai_direct' ? 'x.ai direct API (paid)'
             : $ch eq 'supergrok'  ? 'Super Grok quota' : $ch;
    return sprintf('%s/%s [%s]', $provider // '?', $model // '?', $what);
}

# pure: is there room for the paid step of the Hermes chain? No OpenRouter money-cap reason and the
# day/week/month use is still well inside the caps (day < 60 %, week and month < 90 %).
sub paid_room {
    my ($or, $caps, $reasons) = @_;
    return @{ [ paid_room_why($or, $caps, $reasons) ] } ? 0 : 1;
}

# pure: the reasons the paid step has no room right now (empty list = room). Plain words for notices, e.g.
# 'OpenRouter month $45.82 of $50 over the 90% rule'.
sub paid_room_why {
    my ($or, $caps, $reasons) = @_;
    my @w;
    push @w, 'an OpenRouter money cap is already hit' if grep { /^OpenRouter/ } @{ $reasons || [] };
    return (@w, 'OpenRouter usage unknown') unless ref $or eq 'HASH' && $or->{ok} && !$or->{live_only};
    $caps ||= \%CAPS;
    # Oct 31 2026: an estimate-only or stale reading is not proof of room for paid models.
    push @w, 'OpenRouter reading is a live estimate only' if $or->{live_only};
    push @w, 'OpenRouter reading is stale' if $or->{stale};
    my %frac = (day => $NEAR_CAP_FRAC, week => 0.9, month => 0.9);
    for my $w (qw(day week month)) {
        my ($v, $cap) = ($or->{"${w}_usd"}, $caps->{$w});
        next unless defined $v && defined $cap;
        push @w, sprintf('OpenRouter %s $%.2f of $%s over the %d%% rule', $w, $v, 0 + $cap, int($frac{$w} * 100 + 0.5)) if $v >= $frac{$w} * $cap;
    }
    return @w;
}

# pure: why a live call is not allowed right now (undef = allowed). %pol: tripped, allowed_paid {model=>1},
# xai_direct_cap_day, or_over (OpenRouter cap reached).
sub offender_reason {
    my ($provider, $model, %pol) = @_;
    $provider //= ''; $model //= '';
    return "approved trial stopped: $pol{trial_stopped}{$model}" if ref $pol{trial_stopped} eq 'HASH' && $pol{trial_stopped}{$model};
    my $ch = billing_channel($provider, $model);
    if ($ch eq 'openrouter') {
        return 'OpenRouter grok is blocked (grok only through Super Grok)' if is_or_grok($provider, $model);
        return 'banned model (v4-pro / glm)' if $model =~ $BANNED_RE || $model =~ /glm/i;
        return undef if $model =~ /:free\z/;
        # Oct 28 2026 (Shanta): an ACTIVE approved trial model (state begun, not stopped, under its own hard cap / task limit; see
        # trial_tick) is allowed even while the OpenRouter day/week/month cap is hit or the guard is tripped. Its own cap still
        # stops it: a stopped trial is returned as an offender above. Grok/banned checks above still apply; every other paid model stays blocked.
        return undef if ref $pol{trial_active} eq 'HASH' && $pol{trial_active}{$model};
        my $ok_paid = ref $pol{allowed_paid} eq 'HASH' && $pol{allowed_paid}{$model};
        return 'OpenRouter cap reached - no paid model is allowed' if $pol{or_over};
        return 'paid model not in the Hermes chain and not an active probation/trial model while the guard is tripped' if $pol{tripped} && !$ok_paid;
        return 'paid model not in the Hermes chain and not an active probation/trial model (only the chain paid step is allowed when Super Grok is unavailable)'
            if $pol{sg_unavailable} && !$ok_paid;
        return undef;
    }
    if ($ch eq 'xai_direct') {
        # Oct 31 2026 (Shanta): x.ai grok in the Hermes chain is a paid step under the SHARED cash caps (x.ai spend is added
        # to the OpenRouter day/week/month totals in run), so it is stopped by the same shared cap, not by xai_direct caps.
        if (ref $pol{allowed_paid} eq 'HASH' && $pol{allowed_paid}{$model}) {
            return 'shared cash cap reached (OpenRouter + x.ai) - no paid model is allowed' if $pol{or_over};
            return undef;
        }
        my $cap = $pol{xai_direct_cap_day} // 0;
        return 'x.ai direct API is off (cash cap $0)' if $cap <= 0;
        return 'x.ai direct API cap reached' if $pol{xai_over};
    }
    return undef;
}

# pure: sessions (from live_spend {recent}) running on a disallowed model/provider.
sub session_offenders {
    my ($recent, %pol) = @_;
    my @out;
    for my $r (sort { ($b->{last_t} // 0) <=> ($a->{last_t} // 0) } values %{ $recent || {} }) {
        my $why = offender_reason($r->{provider}, $r->{model}, %pol) or next;
        push @out, { %$r, reason => $why, label => billing_label($r->{provider}, $r->{model}) };
    }
    return \@out;
}

# pure: the highest-spending models of the last window as readable text, for trip alerts.
sub billing_summary {
    my ($recent, $n) = @_;
    my %by;
    for my $r (values %{ $recent || {} }) {
        my $k = "$r->{provider}\0$r->{model}";
        $by{$k} ||= { provider => $r->{provider}, model => $r->{model}, usd => 0, calls => 0 };
        $by{$k}{usd} += $r->{usd} // 0; $by{$k}{calls} += $r->{calls} // 0;
    }
    my @top = sort { $b->{usd} <=> $a->{usd} || $b->{calls} <=> $a->{calls} } values %by;
    @top = @top[0 .. ($n // 3) - 1] if @top > ($n // 3);
    return [ map { { %$_, label => billing_label($_->{provider}, $_->{model}) } } @top ];
}

our $CLEAR_RUNS = 2;
our $COOLDOWN_S = 1800;
    # Oct 28 2026 hysteresis: a trip is restored only after this many consecutive runs each with an authoritative reading under every cap
    # (a single clear-looking reading, e.g. a bad/partial fetch, no longer clears a trip). Tests set it to 1.
sub paid_only_trip {
    my ($kind, $cm) = @_;
    return 0 unless ($kind // '') eq 'caps' && ref $cm eq 'HASH';
    return (($cm->{provider} // '') =~ /^(?:xai-oauth|xai|supergrok)$/ && length($cm->{default} // '')) ? 1 : 0;
}

sub trip_kind {
    my ($reasons) = @_;
    my $rs = $reasons || [];
    return 'caps' if grep { /^(?:OpenRouter|x\.ai direct)/ } @$rs;
    return 'caps' if grep { /^thrash: \d+ supergrok / } @$rs;
    return 'thrash';
}

# pure: Super Grok usable? (supergrok_daily_guard state: mode grok, not locked/off, quota left)
sub supergrok_available {
    my ($sg) = @_;
    return 0 unless ref $sg eq 'HASH' && %$sg;
    return 0 if $sg->{locked} || $sg->{off_today};
    return 0 if ($sg->{mode} // 'grok') ne 'grok';
    return 0 if defined $sg->{remaining} && $sg->{remaining} =~ /^[\d.]+$/ && $sg->{remaining} <= 5;
    return 1;
}

# pure: Super Grok has daily budget left per supergrok_daily_guard (daily_budget block of
# supergrok_guard_state.json). Unlike supergrok_available this ignores 'mode', which is
# 'openrouter' whenever Hermes was moved off Super Grok (e.g. by this guard). (proposal #34a, eval report 35)
sub supergrok_budget_left {
    my ($sg) = @_;
    return 0 unless ref $sg eq 'HASH' && %$sg;
    return 0 if $sg->{locked};
    # 2026-10-17: never hand Hermes to Super Grok at/above the weekly hard stop.
    my $hard = $sg->{hard_week_cap} // 100;
    for my $u ($sg->{build}, (ref $sg->{daily_budget} eq 'HASH' ? $sg->{daily_budget}{used_now_pct} : undef)) {
        return 0 if defined $u && $u =~ /^[\d.]+$/ && $hard =~ /^[\d.]+$/ && $u >= $hard;
    }
    my $b = $sg->{daily_budget};
    if (ref $b eq 'HASH' && %$b) {
        # off_today is sticky. A later reading with room is the budget.
        return 0 if $b->{over} || $b->{switch_off} || $b->{week_off};
        my $rem = $b->{remaining_today_pct};
        $rem = ($b->{effective_budget_pct} // 0) - ($b->{used_today_pct} // 0) unless defined $rem && $rem =~ /^-?[\d.]+$/;
        return ($rem =~ /^-?[\d.]+$/ && $rem > 0) ? 1 : 0;
    }
    return 0 if $sg->{off_today};
    # app pacing unreachable: trust the daily guard's own call. deferred_mode 'grok' means it
    # wanted Super Grok but held off because this guard had tripped.
    my $want = ($sg->{mode} // '') eq 'grok' || ($sg->{deferred_mode} // '') eq 'grok';
    return ($want && ($sg->{remaining} // 0) > 5) ? 1 : 0;
}

# pure: is candidate $c writable right now? Validated id, never banned, never double-prefixed.
# Oct 10 2026: Hermes needs ~64K context. An Ollama model qualifies only if its
# effective context (Modelfile PARAMETER num_ctx, else OLLAMA_CONTEXT_LENGTH, else
# Ollama's 4096 default) is >= $HERMES_MIN_CTX. ollama_ctx => { model => ctx } comes
# from ollama_ctx_map(); unknown (Ollama down) keeps only models in %KNOWN_CTX_OK.
our $HERMES_MIN_CTX = 65536;
our %KNOWN_CTX_OK = ('gemma4-64k:latest' => 65536);

# pure
sub ollama_ctx_ok {
    my ($model, $map) = @_;
    return 1 unless defined $model;
    my $ctx = ref $map eq 'HASH' ? $map->{$model} : undef;
    $ctx //= $KNOWN_CTX_OK{$model};
    return (defined $ctx && $ctx >= $HERMES_MIN_CTX) ? 1 : 0;
}

# pure: drop Ollama fallback entries below the Hermes context floor. Returns (\@kept, \@dropped).
sub filter_ollama_ctx {
    my ($list, $map) = @_;
    my (@k, @d);
    for my $e (@{ $list || [] }) {
        if (($e->{provider} // '') =~ /^(?:ollama|ollama-launch|custom:ollama)/ && !ollama_ctx_ok($e->{model}, $map)) {
            push @d, $e;
        } else { push @k, $e }
    }
    return (\@k, \@d);
}

sub candidate_ok {
    my ($c, %in) = @_;
    my $d = $c->{default} // '';
    return 0 if !length $d || $d =~ $BANNED_RE;
    return 0 if normalize_model_id($c->{provider}, $d) ne $d;
    # Nov 11 2026 (Shanta t393u): a cap-exempt chain step (trials.*.cap_exempt, particle-1) stays usable when the cash caps have no room
    my $exempt = ref $in{cap_exempt} eq 'HASH' && $in{cap_exempt}{$d} ? 1 : 0;
    return 0 if $c->{paid} && ((!$in{paid_ok} && !$exempt) || $d =~ /glm/i || is_or_grok($c->{provider}, $d));   # paid chain step only inside the caps
    return supergrok_budget_left($in{supergrok}) if $c->{sg_budget};
    return supergrok_available($in{supergrok}) if $c->{supergrok};
    if ($c->{ollama}) {
        my $t = $in{ollama_models};
        return 0 if exists $in{ollama_ctx} && !ollama_ctx_ok($c->{ollama}, $in{ollama_ctx});
        return (ref $t eq 'ARRAY' && grep { $_ eq $c->{ollama} } @$t) ? 1 : 0;
    }
    if (($c->{provider} // '') eq 'openrouter') {
        my $ids = $in{or_ids};
        return 0 unless ref $ids eq 'HASH' && $ids->{$d};   # must be in the OpenRouter models list
        my $h = ($in{health} || {})->{ $c->{health} // '' };
        return 0 if $h && ($h->{state} // '') eq 'open';
    }
    return 1;
}

# pure: candidate order. thrash: Super Grok first; $ caps: free first, then Super Grok, then Ollama.
# $ caps + Super Grok daily budget left: grok-4.7 first (proposal #34a, eval report 35).
# pure: candidate hashes for the configured Hermes chain (data/ai_model_chains.json hermes_fallback_chain,
# then hermes_emergency_chain). Free/local steps reuse the vetted @CANDIDATES entries; the paid step is
# built here and flagged paid => 1 (candidate_ok then needs paid_ok = room under the OpenRouter caps).
sub chain_candidates {
    my (%in) = @_;
    my $all = $in{candidates} || \@CANDIDATES;
    my $find = sub {
        my ($prov, $model) = @_;
        for my $c (@$all) { return {%$c} if ($c->{provider} // '') eq $prov && ($c->{default} // '') eq $model }
        return undef;
    };
    my (@main, %seen);
    for my $st (@{ $in{chain} || [] }, @{ $in{emergency} || [] }) {
        my ($t, $prov, $m) = ($st->{tier}, $st->{provider}, $st->{model});
        my $cand;
        if ($t eq 'supergrok') { $cand = { %SUPERGROK_CAPS, default => $m, name => "xai-oauth/$m" } }
        elsif ($t eq 'paid' && $prov =~ /^xai(?:_direct)?\z/) {
            # Oct 31 2026 (Shanta): paid x.ai direct grok (API key = cash), after Super Grok, inside the SHARED OpenRouter+x.ai caps.
            $cand = { name => "xai/$m", provider => 'xai', default => $m, base_url => 'https://api.x.ai/v1',
                      api_mode => 'chat_completions', paid => 1, xai => 1 };
        }
        elsif ($t eq 'paid')   {
            next if is_or_grok($prov, $m) || $m =~ /glm/i || $m =~ $BANNED_RE;
            $cand = { name => "openrouter/$m", provider => 'openrouter', default => $m, base_url => 'https://openrouter.ai/api/v1',
                      api_mode => 'chat_completions', health => "openrouter|$m", paid => 1 };
        }
        elsif ($t eq 'local')  { $cand = $find->('ollama-launch', $m) || { name => "ollama-launch/$m", provider => 'ollama-launch', default => $m,
                      base_url => 'http://127.0.0.1:11434/v1', api_mode => 'chat_completions', ollama => $m, free => 1 } }
        # Nov 20 2026 (Shanta): free steps on another provider (nous = Nous Portal) keep that provider;
        # only the base_url differs (set_model writes it when the guard switches to the step).
        else                   { $cand = $find->($prov, $m) || { name => "$prov/$m", provider => $prov, default => $m,
                      base_url => ($prov eq 'nous' ? 'https://inference-api.nousresearch.com/v1' : 'https://openrouter.ai/api/v1'), api_mode => 'chat_completions', health => "$prov|$m", free => 1 } }
        next if $seen{ $cand->{name} }++;
        push @main, $cand;
    }
    # anything in @CANDIDATES the chain did not name stays as a last-resort tail
    for my $c (@$all) { push @main, {%$c} unless $seen{ $c->{name} }++ }
    return @main;
}

sub candidate_order {
    my ($kind, $cands, $sg, %opt) = @_;
    # Nov 12 2026 (Shanta): when a Hermes chain is configured, cash trips follow it
    # (Super Grok -> particle-1 -> ... -> ernie -> north-mini last). Thrash follows the same
    # list but skips paid cash models that are not cap_exempt (particle-1 stays; luna/x.ai do not).
    if (ref $opt{chain} eq 'ARRAY' && @{ $opt{chain} }) {
        my @all = chain_candidates(candidates => $cands, chain => $opt{chain}, emergency => $opt{emergency});
        return @all if ($kind // 'thrash') eq 'caps';
        my $ex = ref $opt{cap_exempt} eq 'HASH' ? $opt{cap_exempt} : {};
        return grep {
            $_->{supergrok} || $_->{sg_budget} || $_->{free} || $_->{ollama}
            || $ex->{ $_->{default} // '' }
        } @all;
    }
    my @c  = @{ $cands || \@CANDIDATES };
    my @or = grep { !$_->{ollama} } @c;
    my @ol = grep {  $_->{ollama} } @c;
    if (($kind // 'thrash') eq 'caps') {
        return ({%SUPERGROK_CAPS}, @or, {%SUPERGROK}, @ol) if supergrok_budget_left($sg);
        # 2026-10-17: no Super Grok budget -> free models only (north-mini first);
        # never fall onto Super Grok the daily guard has ruled out.
        return (@or, @ol);
    }
    return ({%SUPERGROK}, @or, @ol);
}

# pure: first usable candidate for this trip kind, or undef (pause).
sub pick_target {
    my (%in) = @_;
    for my $c (candidate_order($in{kind}, $in{candidates}, $in{supergrok}, chain => $in{chain}, emergency => $in{emergency}, cap_exempt => $in{cap_exempt})) {
        return { %$c } if candidate_ok($c, %in);
    }
    return undef;
}

# pure: permanent fallback chain: Super Grok, validated :free OpenRouter, then Ollama.
sub fallback_chain {
    my (%in) = @_;
    my @out;
    # Oct 26: with a configured Hermes chain the fallback list is Super Grok build, then the chain's
    # non-Super-Grok steps in order (the paid step, luna on probation, only inside the caps; north-mini last), then the emergency tail.
    my @order = (ref $in{chain} eq 'ARRAY' && @{ $in{chain} })
        # Oct 31 2026: no Super Grok entry here - the primary is already grok-4.7, so the
        # fallback list is luna (probation) then north-mini (grok-build-0.1 dropped).
        ? (grep { !$_->{sg_budget} } chain_candidates(chain => [ grep { $_->{tier} ne 'supergrok' } @{ $in{chain} } ], emergency => $in{emergency}))
        : (@CANDIDATES);
    for my $c (@order) {
        my $ok = $c->{ollama}
            ? (ollama_ctx_ok($c->{ollama}, $in{ollama_ctx})
               && (!defined $in{ollama_models} || candidate_ok($c, %in)))   # ollama down now != gone
            : candidate_ok($c, %in);
        push @out, { provider => $c->{provider}, model => $c->{default} } if $ok;
    }
    @out = ({ provider => 'ollama-launch', model => 'gemma4-64k:latest' }) unless @out;
    return \@out;
}

# pure: does the current fallback_providers list contain a banned / invalid / double-prefixed id?
sub fallback_bad {
    my (%in) = @_;
    my $ids = $in{or_ids};
    my @bad;
    for my $e (@{ $in{current} || [] }) {
        my ($p, $m) = ($e->{provider} // '', $e->{model} // '');
        if ($m =~ $BANNED_RE)                          { push @bad, "$p/$m banned"; next }
        if (normalize_model_id($p, $m) ne $m)          { push @bad, "$p/$m double-prefixed"; next }
        if ($p eq 'openrouter' && ref $ids eq 'HASH' && !$ids->{$m}) { push @bad, "$p/$m not an OpenRouter model id"; next }
        if ($p =~ /^(?:ollama|ollama-launch)/ && exists $in{ollama_ctx} && !ollama_ctx_ok($m, $in{ollama_ctx})) {
            push @bad, "$p/$m context below $HERMES_MIN_CTX"; next;
        }
    }
    return \@bad;
}

# pure: auxiliary.<task> entries on OpenRouter must use a valid :free id (else provider auto,
# which follows main + the safe fallback chain). Returns { task => { provider, model } } to set.
sub aux_plan {
    my (%in) = @_;
    my $ids = $in{or_ids};
    my ($free) = map { $_->{default} } grep { !$_->{ollama} && candidate_ok($_, %in) } @CANDIDATES;
    my %set;
    for my $t (sort keys %{ $in{auxiliary} || {} }) {
        my $e = $in{auxiliary}{$t};
        next unless ($e->{provider} // '') eq 'openrouter';
        my $m = $e->{model} // '';
        next unless length $m;
        my $nm = normalize_model_id('openrouter', $m);
        my $good = $nm eq $m && $m =~ /:free\z/ && $m !~ $BANNED_RE && (ref $ids ne 'HASH' || $ids->{$m});
        next if $good;
        $set{$t} = $free ? { provider => 'openrouter', model => $free } : { provider => 'auto', model => '' };
    }
    return \%set;
}

# pure: everything a trip would write.
sub build_trip_plan {
    my (%in) = @_;
    my $kind   = trip_kind($in{reasons});
    my $target = pick_target(%in, kind => $kind);
    # Nov 11 2026 (Shanta t393u): Hermes already on a cap-exempt model (particle-1) stays on it through any trip
    my $cm = $in{current_model} || {};
    my $ex = ref $in{cap_exempt} eq 'HASH' ? $in{cap_exempt} : {};
    if (length($cm->{default} // '') && $ex->{ $cm->{default} } && $cm->{default} !~ $BANNED_RE) {
        $target = { %$cm, name => alias_value($cm), cap_exempt => 1 };
    }
    my $paused = $target ? 0 : 1;
    $target ||= { %{ (grep { $_->{ollama} } @CANDIDATES)[0] }, placeholder => 1 };
    # Todo #2759: when the trip is an OpenRouter cap, do not keep a paid target
    # (e.g. cap-exempt particle-1) that the enforce gate would immediately block.
    # GuardAutoMove is Comserv/lib/Comserv/Util/AI/GuardAutoMove.pm. A failed
    # require or a die in safe_trip_target must be logged, not swallowed: this
    # sub is pure and has no $s, so the audit log is the only trail.
    my $have_move = eval { require Comserv::Util::AI::GuardAutoMove; 1 };
    if ($@ || !$have_move) {
        my $err = $@ || 'GuardAutoMove require returned false';
        eval { require Comserv::Util::Logging; Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'build_trip_plan', "GuardAutoMove require failed: $err") };
    }
    else {
        my $safe = eval {
            Comserv::Util::AI::GuardAutoMove->safe_trip_target($target,
                reasons       => $in{reasons} || [],
                allowed_paid  => $in{allowed_paid} || {},
                trial_active  => $in{trial_active} || {},
                trial_stopped => $in{trial_stopped} || {},
                chain         => $in{chain} || [],
                emergency     => $in{emergency} || [],
                ($in{candidates} ? (candidates => $in{candidates}) : ()),
                supergrok     => $in{supergrok},
            );
        };
        if ($@) {
            my $err = $@;
            eval { require Comserv::Util::Logging; Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'build_trip_plan', "safe_trip_target failed: $err") };
        }
        $target = $safe if ref $safe eq 'HASH';
    }
    return {
        kind => $kind, target => $target, paused => $paused,
        model     => { map { ($_ => $target->{$_}) } @MODEL_KEYS },
        aliases   => alias_rewrite_plan(aliases => $in{aliases}, safe => alias_value($target), cap_exempt => $ex),
        fallback  => fallback_chain(%in),
        auxiliary => aux_plan(%in),
    };
}

# pure: saved model, cleaned for restore (normalized; banned -> Super Grok, else first usable).
sub clean_saved_model {
    my (%in) = @_;
    my $m = { %{ $in{saved_model} || {} } };
    return $m unless defined $m->{default} && length $m->{default};
    $m->{default} = normalize_model_id($m->{provider}, $m->{default});
    if ($m->{default} =~ $BANNED_RE) {
        my $t = pick_target(%in, kind => 'thrash') || { %SUPERGROK };
        $m = { map { ($_ => $t->{$_}) } @MODEL_KEYS };
        $m->{replaced_banned} = 1;
    }
    return $m;
}

# pure: saved aliases, cleaned for restore (normalized; banned -> Super Grok coding SKU).
sub clean_saved_aliases {
    my ($saved) = @_;
    my %out;
    for my $a (keys %{ $saved || {} }) {
        my $v = normalize_alias($saved->{$a});
        $v = alias_value(\%SUPERGROK) if defined $v && $v =~ $BANNED_RE;
        $out{$a} = $v;
    }
    return \%out;
}

# pure: is today's PT day locked off Super Grok by supergrok_daily_guard.py
# (the single owner of the daily Super Grok switch, Oct 9 2026)?
sub supergrok_daily_off {
    my ($sg, $now) = @_;
    return 0 unless ref $sg eq 'HASH' && $sg->{off_today} && ($sg->{mode} // 'grok') ne 'grok';
    # Oct 11 2026: the lock lasts for the WORK day (starts day_start_hour PT, default 5).
    my $h = (defined $sg->{day_start_hour} && $sg->{day_start_hour} =~ /^\d+$/) ? $sg->{day_start_hour} : 5;
    my $today = do { local $ENV{TZ} = Comserv::Util::AppTime->app_tz; POSIX::tzset(); my $d = POSIX::strftime('%Y-%m-%d', localtime(($now // time) - $h * 3600)); $d };
    POSIX::tzset();
    return (($sg->{lock_date} // '') eq $today) ? 1 : 0;
}

# pure: the daily guard's cheap model (from its state file), never banned.
sub supergrok_daily_target {
    my ($sg) = @_;
    my $m = { provider => $sg->{switch_provider} || 'openrouter', default => $sg->{switch_model} || $SWITCH_SAFE->{default},
              base_url => $sg->{switch_base_url} || 'https://openrouter.ai/api/v1', api_mode => $sg->{switch_api_mode} || 'chat_completions' };
    $m->{default} = $FREE_SAFE->{default} if $m->{default} =~ $BANNED_RE || $m->{default} =~ /glm/i;   # Oct 13: glm removed; Dec 11: free step is nemotron
    return $m;
}

# pure: everything a restore would write.
sub build_restore_plan {
    my (%in) = @_;
    my $st   = $in{state} || {};
    my $want = clean_saved_model(%in, saved_model => $st->{saved_model});
    # Daily Super Grok lock today: a restore must not bring grok back before the
    # next PT day (or a manual override, which clears the daily guard's lock).
    my $daily_off = (($want->{provider} // '') =~ /^(?:xai-oauth|xai|supergrok)$/ && supergrok_daily_off($in{supergrok}, $in{now})) ? 1 : 0;
    $want = { %{ supergrok_daily_target($in{supergrok}) }, daily_lock => 1 } if $daily_off;
    my $dec  = restore_model_decision(current_default => ($in{current_model} || {})->{default},
                                      target => $st->{target_default} // $st->{target},
                                      saved_model => $want);
    return {
        decision  => $dec,
        model     => $dec->{restore_default} ? { map { ($_ => $want->{$_}) } grep { defined $want->{$_} } @MODEL_KEYS } : undef,
        aliases   => do {
            my $al = clean_saved_aliases($st->{saved_aliases});
            if ($daily_off) {
                my $cheap = "$want->{provider}/$want->{default}";
                $al->{$_} = $cheap for grep { exists $al->{$_} } qw(code coder);
            }
            $al;
        },
        daily_lock => $daily_off,
        fallback  => fallback_chain(%in),
        auxiliary => aux_plan(%in),
    };
}

# die before writing anything invalid (belt and braces).
sub assert_safe_model {
    my ($m) = @_;
    my $d = $m->{default} // '';
    die "refusing to write banned model $d\n" if $d =~ $BANNED_RE;
    die "refusing to write double-prefixed model $m->{provider}/$d\n"
        if defined $m->{provider} && normalize_model_id($m->{provider}, $d) ne $d;
    return 1;
}

# pure: is (provider, model) an OpenRouter grok?
sub is_or_grok {
    my ($provider, $model) = @_;
    $provider //= ''; $model //= '';
    return 0 unless length $model;
    return 1 if $model =~ $OR_GROK_RE;
    return 1 if $provider eq 'openrouter' && $model =~ /grok/i;
    return 0;
}

# pure: Super Grok usable right now (supergrok_daily_guard state: mode grok, no hard cap).
sub supergrok_open {
    my ($sg) = @_;
    return 0 unless ref $sg eq 'HASH' && %$sg;
    return 0 if $sg->{hard_cap} || ($sg->{mode} // '') ne 'grok';
    return 1;
}

# pure: replacement {provider, default} for an OpenRouter grok id.
sub or_grok_replacement {
    my ($model, $sg) = @_;
    (my $bare = bare_model_id($model // '')) =~ s{^~?x-ai/}{};
    $bare =~ s/:.*\z//;
    return { %$FREE_SAFE } unless supergrok_open($sg) && $bare =~ /^grok[\w.-]*\z/;
    return { %SUPERGROK, default => $bare };
}

# pure: alias value with any OpenRouter grok rewritten.
sub fix_alias_value {
    my ($v, $sg) = @_;
    return $v unless defined $v && $v =~ m{^([^/]+)/(.+)$};
    return $v unless is_or_grok($1, $2) || is_or_grok('', $v);
    return alias_value(or_grok_replacement($2, $sg));
}

# pure: what the per-run block would rewrite. in: current_model, aliases, current_fallback,
# auxiliary, delegation, supergrok. out: { model, aliases, fallback, auxiliary, delegation, why }.
sub or_grok_block_plan {
    my (%c) = @_;
    my $sg = $c{supergrok};
    my (%out, @why);
    my $cm = $c{current_model} || {};
    if (is_or_grok($cm->{provider}, $cm->{default})) {
        my $r = or_grok_replacement($cm->{default}, $sg);
        $out{model} = { map { ($_ => $r->{$_}) } @MODEL_KEYS };
        push @why, "model $cm->{provider}/$cm->{default} -> $r->{provider}/$r->{default}";
    }
    my %al;
    for my $a (sort keys %{ $c{aliases} || {} }) {
        my $v = $c{aliases}{$a}; my $n = fix_alias_value($v, $sg);
        next if !defined $v || $n eq $v;
        $al{$a} = $n; push @why, "alias $a $v -> $n";
    }
    $out{aliases} = \%al if %al;
    my $fb = $c{current_fallback} || [];
    if (grep { is_or_grok($_->{provider}, $_->{model}) } @$fb) {
        my (@n, %seen);
        for my $e (@$fb) {
            my $x = is_or_grok($e->{provider}, $e->{model})
                ? do { my $r = or_grok_replacement($e->{model}, $sg); { provider => $r->{provider}, model => $r->{default} } } : $e;
            push @n, $x unless $seen{"$x->{provider}/$x->{model}"}++;
        }
        $out{fallback} = \@n; push @why, 'fallback had OpenRouter grok';
    }
    my %ax;
    for my $t (sort keys %{ $c{auxiliary} || {} }) {
        my $e = $c{auxiliary}{$t};
        next unless is_or_grok($e->{provider}, $e->{model});
        $ax{$t} = { provider => $FREE_SAFE->{provider}, model => $FREE_SAFE->{default} };
        push @why, "auxiliary $t $e->{provider}/$e->{model} -> north-mini";
    }
    $out{auxiliary} = \%ax if %ax;
    my $dl = $c{delegation} || {};
    if (is_or_grok($dl->{provider}, $dl->{model})) {
        $out{delegation} = { provider => $FREE_SAFE->{provider}, model => $FREE_SAFE->{default} };
        push @why, "delegation $dl->{model} -> north-mini";
    }
    $out{why} = \@why;
    return \%out;
}

# Aliases that must not point at paid coding models while tripped.
our @DANGEROUS_ALIASES = qw(code coder code-paid flash delegate hy3);   # Oct 13: glm alias removed
# Already-safe aliases we never rewrite.
our @SAFE_ALIAS_KEEP = qw(cheap director local xai git reasoner editor deepseek);

# pure: which aliases to rewrite to $safe (full openrouter/...:free or ollama slug).
# Returns { set => {alias=>new}, saved => {alias=>old_value} }.
sub alias_rewrite_plan {
    my (%in) = @_;
    my $cur  = $in{aliases} || {};
    my $safe = $in{safe} || alias_value({%SUPERGROK});
    my (%set, %saved);
    my %seen;
    my @check = grep { !$seen{$_}++ } @{ $in{dangerous} || \@DANGEROUS_ALIASES },
        grep { ($cur->{$_} // '') =~ $BANNED_RE } sort keys %$cur;
    for my $a (@check) {
        my $v = $cur->{$a};
        next unless defined $v && length $v;
        next if $v eq $safe;
        next if ($v =~ /:free\z/ || $v =~ /^ollama/ || $v =~ m{^xai-oauth/}) && $v !~ $BANNED_RE;
        # Nov 11 2026 (Shanta t393u): an alias on a cap-exempt model (openrouter/particle-ai/particle-1) is left alone
        next if ref $in{cap_exempt} eq 'HASH' && do { (my $b = $v) =~ s{^openrouter/}{}; $in{cap_exempt}{$b} };
        $set{$a} = $safe;
        $saved{$a} = $v;
    }
    return { set => \%set, saved => \%saved };
}

# pure: should restore put back saved_model.default?
# If the user changed model.default during the trip (current != what we set as target),
# leave it alone. Only restore the default when it still matches the guard target.
sub restore_model_decision {
    my (%in) = @_;
    my $cur    = $in{current_default};
    my $target = $in{target};
    my $saved  = $in{saved_model} || {};
    my $saved_d = $saved->{default};
    return { restore_default => 0, reason => 'no_saved' } unless defined $saved_d && length $saved_d;
    if (defined $cur && defined $target && length $cur && length $target
        && bare_model_id($cur) ne bare_model_id($target)) {
        return { restore_default => 0, reason => 'manual_default_preserved', current => $cur, target => $target, saved => $saved_d };
    }
    return { restore_default => 1, reason => 'restore_saved', saved => $saved_d };
}

# ---- live OpenRouter estimate (agent.log parse for ~1min day cap response) ----
# pure
sub parse_api_calls {
    my ($text, $since_epoch, %opt) = @_;
    return [] unless defined $text;
    my $want_all = $opt{all};
    my @lines = split /\n/, $text;
    # Hermes processes write agent.log in DIFFERENT zones (TUI/agent lines in UTC, CLI /
    # dashboard lines in local time, interleaved - seen Oct 7 2026). With an anchor (the
    # file mtime) walk backwards and give each timestamped line the reading (UTC or
    # local) closest to the line after it; lines are appended in real time.
    my %epoch_of;
    if (defined $opt{anchor}) {
        # Local readings are in the workstation's zone, not the process zone:
        # Comserv.pm sets TZ=UTC inside the app, which made both readings equal.
        local $ENV{TZ} = $opt{tz} // $ENV{HERMES_LOG_TZ} // Comserv::Util::AppTime->app_tz;
        POSIX::tzset();
        my $ref = $opt{anchor};
        for my $i (reverse 0 .. $#lines) {
            next unless $lines[$i] =~ /^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})/;
            my @tm = ($6, $5, $4, $3, $2 - 1, $1);
            my $u = eval { timegm(@tm) };
            my $l = eval { timelocal(@tm) };
            next unless defined $u;
            my $pick = $u;
            if (defined $l && $l != $u) {
                my ($du, $dl) = (abs($ref - $u), abs($ref - $l));
                if ($du > 7200 && $dl > 7200) {          # long gap: time must not run forwards
                    my @ok = grep { $_ <= $ref + 120 } ($u, $l);
                    $pick = @ok ? (sort { $b <=> $a } @ok)[0] : ($u < $l ? $u : $l);
                } else {
                    $pick = $dl < $du ? $l : $u;
                }
            }
            $epoch_of{$i} = $pick;
            $ref = $pick;
        }
    }
    POSIX::tzset();   # back to the caller's zone (local TZ restored on block exit)
    my @out;
    for my $li (0 .. $#lines) {
        my $line = $lines[$li];
        next unless $line =~ /provider=\S+/;
        # 2026-10-06 16:12:40,123 INFO [sess] ... model=... provider=XXX in=.. out=.. [cache=..] [upstream=..]
        if ($line =~ m{^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2}),\d+\s+\w+\s+\[([^\]]+)\].*?model=(\S+)\s+provider=(\S+)\s+in=(\d+)\s+out=(\d+)}) {
            my ($y, $mo, $d, $H, $M, $S, $sess, $model, $prov, $in, $out) = ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11);
            my ($cache) = $line =~ m{\bcache=(\d+)/\d+};
            my ($up)    = $line =~ m{\bupstream=(\S+)};
            my $t = $epoch_of{$li} // timegm($S, $M, $H, $d, $mo-1, $y);
            next if defined $since_epoch && $t < $since_epoch;
            if (!$want_all && $prov ne 'openrouter') { next; }
            push @out, {
                t => $t,
                session => $sess,
                model => $model,
                provider => $prov,
                in => 0 + $in,
                out => 0 + $out,
                cache => defined $cache ? 0 + $cache : 0,
                upstream => $up,
            };
        }
    }
    return \@out;
}

# pure
sub price_call {
    my ($call, $endpoints) = @_;
    return undef unless ref $call eq 'HASH' && ($call->{provider} // '') eq 'openrouter';
    my $model = $call->{model};
    return 0 if defined $model && $model =~ /:free$/;
    return undef unless ref $endpoints eq 'HASH' && ref $endpoints->{$model} eq 'HASH';
    my $eps = $endpoints->{$model};
    return undef unless %$eps;
    my $up = lc( $call->{upstream} // '' );
    my $p;
    # agent.log 'upstream=' is the first word of the provider name ('Sail' for 'Sail Research')
    my ($pk) = $up ? (exists $eps->{$up} ? ($up) : grep { index($_, "$up ") == 0 } sort keys %$eps) : ();
    if (defined $pk) {
        $p = $eps->{$pk};
    } else {
        # most expensive by prompt (conservative)
        my $maxp = -1;
        for my $k (keys %$eps) {
            my $pp = $eps->{$k}[0] // 0;
            if ($pp > $maxp) { $maxp = $pp; $p = $eps->{$k}; }
        }
    }
    return undef unless ref $p eq 'ARRAY';
    my ($prompt, $completion, $cache_read) = @$p;
    my $in = $call->{in} // 0;
    my $out = $call->{out} // 0;
    my $cache = $call->{cache} // 0;
    my $cst;
    if (defined $call->{upstream} && $call->{upstream} =~ /Relace/i) {
        $cst = ($in - $cache) * $prompt + $cache * $prompt + $out * $completion;
    } else {
        $cst = ($in - $cache) * $prompt + $cache * ($cache_read // $prompt) + $out * $completion;
    }
    return $cst;
}

# IO: fetch per-model endpoints pricing, cache all in shared json w/ per-model fetched_at
sub openrouter_endpoints {
    my ($s, $model) = @_;
    return undef unless defined $model && length $model;
    if (ref $s->{or_endpoints} eq 'HASH' && exists $s->{or_endpoints}{$model}) {
        return $s->{or_endpoints}{$model};
    }
    my $f = "$s->{hermes_home}/cache/overrun_guard_or_endpoints.json";
    my $c = eval { open my $fh, '<', $f or die; local $/; $J->decode(<$fh>) } || {};
    my $now = $s->_now;
    my $mrec = $c->{models}{$model} || {};
    my $age = $mrec->{fetched_at} ? $now - $mrec->{fetched_at} : 9e9;
    if ($age < $OR_CACHE_TTL && ref $mrec->{endpoints} eq 'HASH') {
        return $mrec->{endpoints};
    }
    my $menc = $model;
    $menc =~ s{([^A-Za-z0-9_.\-/:~])}{sprintf '%%%02X', ord($1)}ge;   # keep '/' (vendor/model path)
    my $url = "https://openrouter.ai/api/v1/models/$menc/endpoints";
    my $r = HTTP::Tiny->new(timeout => 15)->get($url);
    my $eps;
    if ($r->{success}) {
        my $d = eval { $J->decode($r->{content}) } || {};
        if (ref $d->{data} eq 'HASH' && ref $d->{data}{endpoints} eq 'ARRAY') {
            $eps = {};
            for my $e (@{ $d->{data}{endpoints} || [] }) {
                next unless ref $e eq 'HASH';
                my $pn = lc($e->{provider_name} // '');
                next unless length $pn;
                my $pr = $e->{pricing} || {};
                my $prompt = 0 + ($pr->{prompt} // 0);
                my $comp   = 0 + ($pr->{completion} // 0);
                my $cr     = defined($pr->{input_cache_read}) ? 0 + $pr->{input_cache_read} : undef;
                $eps->{$pn} = [ $prompt, $comp, $cr ];
            }
        }
    }
    if (ref $eps eq 'HASH' && %$eps) {
        if (!$s->{dry_run}) {
            (my $dir = $f) =~ s{/[^/]+$}{};
            mkdir $dir unless -d $dir;
            my $cd = $c || {}; $cd->{models} ||= {};
            $cd->{models}{$model} = { fetched_at => $now, fetched_at_pt => pt($now), endpoints => $eps, url => $url };
            eval { _atomic_write($f, $J->encode($cd)) };
        }
        return $eps;
    }
    # stale on failure
    if ($age < $OR_CACHE_STALE && ref $mrec->{endpoints} eq 'HASH') {
        return $mrec->{endpoints};
    }
    return {};
}

# IO
sub live_spend {
    my ($self, %a) = @_;
    my $after = $a{after};
    my $after_usd = 0;
    my $logf = $self->{agent_log};
    return { ok => 0 } unless $logf && -f $logf;
    open my $fh, '<', $logf or return { ok => 0 };
    local $/; my $text = <$fh>; close $fh;
    my $now = $self->_now;
    my ($sec,$min,$hr,$md,$mo,$yr) = gmtime($now);
    my $since = timegm(0,0,0, $md, $mo, $yr);
    my $calls = [ grep { $_->{t} <= $now } @{ parse_api_calls($text, $since, all => 1, anchor => ((stat $logf)[9] // $now)) } ];
    my %by;
    my (%chan, %recent);   # Oct 26: cash per billing system; sessions active in the last 10 min
    my $usd = 0;
    my $unp = 0;
    my ($last_v4, $last_watch);
    my %epc; # model -> eps
    for my $c (@$calls) {
        my $m = $c->{model} // '';
        next unless $m;
        next if $self->{trial_models} && $self->{trial_models}{$m};   # approved trial model: not part of the caps (see run)
        my $ch = billing_channel($c->{provider}, $m);
        if ($ch ne 'openrouter') {
            # not billed by OpenRouter: counted per channel (x.ai direct = flat unpriced estimate), never in the OpenRouter dollars
            my $est = $ch eq 'xai_direct' ? xai_price_call($c) : 0;
            $chan{$ch} ||= { calls => 0, usd => 0 }; $chan{$ch}{calls}++; $chan{$ch}{usd} += $est;
            if ($now - $c->{t} < 600) {
                my $k = join "\0", $c->{session} // '?', $c->{provider}, $m;
                my $r = $recent{$k} ||= { session => $c->{session}, provider => $c->{provider}, model => $m, calls => 0, usd => 0, last_t => 0 };
                $r->{calls}++; $r->{usd} += $est; $r->{last_t} = $c->{t} if $c->{t} > $r->{last_t};
            }
            next;
        }
        if (!exists $epc{$m}) {
            $epc{$m} = $self->openrouter_endpoints($m) || {};
        }
        my $cost = price_call($c, { $m => $epc{$m} });
        $by{$m} ||= { calls => 0, usd => 0 };
        $by{$m}{calls}++;
        if (!defined $cost) {
            # no endpoint pricing (network down, new model): conservative flat rate, never $0
            $unp++;
            $cost = ($c->{in} // 0) * $UNPRICED_IN + ($c->{out} // 0) * $UNPRICED_OUT;
        }
        $usd += $cost; $by{$m}{usd} += $cost;
        $chan{openrouter} ||= { calls => 0, usd => 0 }; $chan{openrouter}{calls}++; $chan{openrouter}{usd} += $cost;
        if ($now - $c->{t} < 600) {
            my $k = join "\0", $c->{session} // '?', $c->{provider}, $m;
            my $r = $recent{$k} ||= { session => $c->{session}, provider => $c->{provider}, model => $m, calls => 0, usd => 0, last_t => 0 };
            $r->{calls}++; $r->{usd} += $cost; $r->{last_t} = $c->{t} if $c->{t} > $r->{last_t};
        }
        $after_usd += $cost if defined $after && defined $c->{t} && $c->{t} > $after;
        if ($m =~ $PAID_WATCH_RE) {
            if (!defined $last_v4 || $c->{t} > $last_v4) { $last_v4 = $c->{t}; $last_watch = $m }
        }
    }
    return {
        ok => 1,
        day_usd => $usd,
        (defined $after ? (after_usd => $after_usd, after => $after) : ()),
        calls => ($chan{openrouter} ? $chan{openrouter}{calls} : 0),
        unpriced => $unp,
        by_model => \%by,
        last_v4pro_at => $last_v4,          # last call to any @PAID_WATCH model (name kept for compat)
        last_watch_model => $last_watch,
        by_channel => \%chan,            # { openrouter|xai_direct|supergrok|ollama => { calls, usd } } today (UTC day)
        recent     => \%recent,          # sessions with a call in the last 10 min: provider, model, calls, usd
    };
}

# pure: an OpenRouter reading older than $max (default 1h) is not trusted: its day/week
# are dropped so the guard runs on the live estimate only (no stale week + live double count).
our $SNAPSHOT_MAX_AGE = 3600;
sub stale_guard {
    my ($or, $now, $max) = @_;
    return $or unless ref $or eq 'HASH' && $or->{ok};
    $max //= $SNAPSHOT_MAX_AGE;
    my $age = $or->{fetched_at} ? $now - $or->{fetched_at} : undef;
    return $or if !defined $age || $age <= $max;   # no fetched_at: caller-supplied/unknown age, trust as before
    return { ok => 0, stale => 1, error => sprintf('openrouter reading stale (%dm old)', $age/60),
             (defined $or->{balance_usd} ? (balance_usd => $or->{balance_usd}) : ()) };
}

# pure: add x.ai direct cash (estimate) to an OpenRouter reading (shared cash budget).
sub add_shared_cash {
    my ($or, $usd) = @_;
    return $or unless ref $or eq 'HASH' && $usd && $usd > 0;
    my %o = %$or;
    for my $k (qw(day_usd week_usd month_usd)) { $o{$k} += $usd if defined $o{$k} }
    $o{xai_direct_usd} = $usd;
    return \%o;
}

# pure
sub merge_live {
    my ($or, $live) = @_;
    $or ||= {};
    my %out = %$or;
    if (ref $live eq 'HASH' && $live->{ok} && $or->{ok} && !$or->{stale}
        && defined $live->{after_usd} && defined $or->{fetched_at}
        && defined $live->{after} && $live->{after} == $or->{fetched_at}) {
        # Oct 22: fresh /auth/key reading already includes everything up to fetched_at;
        # add only the estimate for calls made after it (no double count).
        # Oct 23 (Shanta 6:57 AM PT): a fresh (<1 h) /auth/key reading is used as-is; the
        # agent.log estimate is only a fallback when the live reading is missing or stale.
        my $add = 0;
        $out{reported_day_usd} = $or->{day_usd};
        $out{day_usd} = ($or->{day_usd} // 0) + $add;
        $out{week_usd} += $add if defined $out{week_usd};
        $out{month_usd} += $add if defined $out{month_usd};
        $out{live_day_usd} = $live->{day_usd};
        $out{live_after_usd} = $live->{after_usd};
        $out{live_applied} = 1 if $add > 0;
        return \%out;
    }
    if (ref $live eq 'HASH' && $live->{ok}) {
        my $l_day = $live->{day_usd} // 0;
        my $r_day = $or->{day_usd};
        if (!defined $r_day || $l_day > $r_day) {
            my $delta = $l_day - ($r_day // 0);
            $out{day_usd} = $l_day;
            $out{week_usd} += $delta if defined $out{week_usd} && $delta > 0;
            $out{month_usd} += $delta if defined $out{month_usd} && $delta > 0;
            $out{live_day_usd} = $l_day;
            $out{live_applied} = 1;
        }
        if (!$or->{ok}) {
            return { ok => 1, day_usd => $l_day, live_only => 1, live_day_usd => $l_day };
        }
    }
    if (defined $or->{day_usd}) {
        $out{reported_day_usd} = $or->{day_usd};
    }
    return \%out;
}

# ---- inputs ----------------------------------------------------------------
# Super Grok (flat-rate) calls never count toward thrash (eval proposal 3, Oct 7 2026).
sub thrash_count {
    my ($self) = @_;
    return undef unless -f $self->{state_db};
    my $n = eval {
        require DBI;
        my $dbh = DBI->connect("dbi:SQLite:dbname=$self->{state_db}", '', '',
            { RaiseError => 1, PrintError => 0, sqlite_open_flags => 1 }); # SQLITE_OPEN_READONLY
        my $since = $self->_now - $THRASH_WINDOW;
        my @tm = sort keys %{ $self->{trial_models} || {} };   # Oct 26: active approved trial models are not thrash
        my $not_trial = @tm ? ' AND COALESCE(s.model, \'\') NOT IN (' . join(',', ('?') x @tm) . ')' : '';
        my ($c) = $dbh->selectrow_array(
            q{SELECT COUNT(*) FROM messages m LEFT JOIN sessions s ON s.id = m.session_id
              WHERE m.role = 'assistant' AND m.timestamp > ?
                AND COALESCE(s.billing_provider, '') NOT IN ('xai-oauth', 'xai', 'supergrok')
                AND COALESCE(s.model, '') NOT LIKE 'grok-%'} . $not_trial, undef, $since, @tm);
        $dbh->disconnect;
        $c;
    };
    return $n;
}

# IO: per-provider thrash counts from agent.log (actual API calls, not session.current model)
sub thrash_by_class {
    my ($self) = @_;
    my $logf = $self->{agent_log};
    return { ok => 0 } unless $logf && -f $logf;
    open my $fh, '<', $logf or return { ok => 0 };
    local $/; my $text = <$fh>; close $fh;
    my $now = $self->_now;
    my $since = $now - $THRASH_WINDOW;
    my $calls = parse_api_calls($text, $since, all => 1, anchor => ((stat $logf)[9] // $now));
    my %counts;
    my $total = 0;
    for my $c (@$calls) {
        next unless defined $c->{t} && $c->{t} > $since && $c->{t} <= $now;
        # Oct 26 2026: an ACTIVE approved trial model (see trial_exclusions; stopped trials count again) is not thrash
        next if $self->{trial_models} && $self->{trial_models}{ $c->{model} // '' };
        # Nov 3 2026 (Shanta, eval report 65 #2): a model with its own limit in ~/.comserv/ai_caps.json
        # thrash_per_15min_by_model (e.g. particle-ai/particle-1 => 60) is counted on its own, not in its class.
        my $bym = model_thrash_limits();
        my $mid = bare_model_id($c->{model} // '');
        my $cl = exists $bym->{$mid} ? "model:$mid" : classify_call($c);
        $counts{$cl}++;
        $total++;
    }
    return { ok => 1, counts => \%counts, total => $total };
}

# optional override: $hermes_home/overrun_guard_limits.json { "thrash_per_15min": { "supergrok":150, ... } }
# merges over defaults; bad json -> defaults + log_line
# pure-ish: per-model 15-min call limits from the shared caps file (thrash_per_15min_by_model). Keys are bare ids
# (no openrouter/ prefix); only numbers > 0 count. Missing file or key -> {} (every model uses its class limit).
sub model_thrash_limits {
    my ($caps) = @_;
    unless ($caps) { require Comserv::Util::AI::ModelChains; $caps = eval { Comserv::Util::AI::ModelChains->shared_caps } }
    my $h = ref $caps eq 'HASH' ? $caps->{thrash_per_15min_by_model} : undef;
    return {} unless ref $h eq 'HASH';
    my %o;
    for my $m (keys %$h) {
        next if $m =~ /^_/;
        my $v = $h->{$m};
        $o{ bare_model_id($m) } = $v + 0 if defined $v && !ref $v && $v =~ /^\d+(?:\.\d+)?$/ && $v > 0;
    }
    return \%o;
}

sub thrash_limits {
    my ($self) = @_;
    my %lims = %THRASH_LIMITS;
    my $bym = model_thrash_limits();
    $lims{"model:$_"} = $bym->{$_} for keys %$bym;
    my $f = "$self->{hermes_home}/overrun_guard_limits.json";
    if (-f $f) {
        my $ok = eval {
            open my $fh, '<', $f or die "open: $!";
            local $/; my $txt = <$fh>; close $fh;
            my $j = $J->decode($txt);
            if (ref $j eq 'HASH' && ref $j->{thrash_per_15min} eq 'HASH') {
                my $o = $j->{thrash_per_15min};
                $lims{$_} = $o->{$_} for keys %$o;
            }
            1;
        };
        if (!$ok || $@) {
            $self->log_line("overrun_guard_limits.json unreadable or bad JSON, using defaults: " . ($@ || ''));
        }
    }
    return \%lims;
}

sub openrouter_status {
    my ($self) = @_;
    my $http = HTTP::Tiny->new(timeout => 25);
    for my $b (@{ $self->{base_urls} }) {
        my $r = $http->get("$b/ai/usage_live");
        next unless $r->{success};
        my $d = eval { $J->decode($r->{content}) } or next;
        my $o = ($d->{org} || {})->{openrouter} || $d->{openrouter};
        return { %$o, via => $b } if ref $o eq 'HASH' && $o->{ok};
    }
    return { ok => 0, error => 'usage_live unreachable' };
}

sub model_health {
    my ($self) = @_;
    my $f = "$self->{app_root}/data/ai_model_health.json";
    open my $fh, '<', $f or return {};
    local $/; my $d = eval { $J->decode(<$fh>) } || {};
    return $d->{models} || {};
}

# { model => effective num_ctx } for installed Ollama models (via /api/show). undef if Ollama is down.
sub ollama_ctx_map {
    my ($self) = @_;
    return $self->{_ctx_map} if exists $self->{_ctx_map};
    my $models = $self->ollama_models;
    return $self->{_ctx_map} = undef unless ref $models eq 'ARRAY';
    my $http = HTTP::Tiny->new(timeout => 6);
    my %m;
    for my $name (@$models) {
        my $r = $http->post("$self->{ollama_url}/api/show",
            { headers => { 'Content-Type' => 'application/json' }, content => $J->encode({ model => $name }) });
        next unless $r->{success};
        my $d = eval { $J->decode($r->{content}) } or next;
        my ($n) = ($d->{parameters} // '') =~ /^\s*num_ctx\s+(\d+)/m;
        $m{$name} = $n // ($ENV{OLLAMA_CONTEXT_LENGTH} || 4096);
    }
    return $self->{_ctx_map} = \%m;
}

sub ollama_models {
    my ($self) = @_;
    my $r = HTTP::Tiny->new(timeout => 4)->get("$self->{ollama_url}/api/tags");
    return undef unless $r->{success};
    my $d = eval { $J->decode($r->{content}) } or return undef;
    return [ map { $_->{name} } @{ $d->{models} || [] } ];
}

sub current_model {
    my ($self) = @_;
    open my $fh, '<', $self->{config} or return {};
    my (%m, $in);
    while (my $l = <$fh>) {
        if ($l =~ /^model:\s*$/) { $in = 1; next }
        if ($in) {
            last if $l =~ /^\S/;
            $m{$1} = $2 if $l =~ /^  (provider|default|base_url|api_mode):\s*['"]?(.*?)['"]?\s*$/;
        }
    }
    return \%m;
}

# ---- io helpers ------------------------------------------------------------
sub read_state { my $s = shift; open my $fh, '<', $s->{state_file} or return {}; local $/; eval { $J->decode(<$fh>) } || {} }
sub write_state {
    my ($s, $st) = @_;
    # Oct 22: per-process tmp name so servers never clobber each other's half-written file; rename is atomic.
    my $tmp = "$s->{state_file}.tmp.$$";
    open my $fh, '>', $tmp or return; print $fh JSON::PP->new->canonical->pretty->encode($st); close $fh;
    rename $tmp, $s->{state_file};
}
sub _append { my ($f, $line) = @_; open my $fh, '>>', $f or return; print $fh $line, "\n"; close $fh }
sub log_line { my ($s, $msg) = @_; _append($s->{log_file}, strftime('%Y-%m-%dT%H:%M:%S', localtime $s->_now) . ' ' . $s->instance . " $msg") }

# Oct 29 2026 (fix B): where this copy runs. Port from the server's -p (COMSERV_GUARD_PORT, set by comserv_server.pl for its
# health evaluator) or new(port => ...); no port = the cron / CLI runner. Worktree from the app_root path (.../worktrees/<name>/...)
# or its git branch. Override with new(instance => '...') or new(worktree => '...').
sub worktree_name {
    my $s = shift;
    return $s->{worktree} if defined $s->{worktree};
    my $root = $s->{app_root} // '.';
    my $wt;
    if ($root =~ m{/worktrees/([^/]+)}) { $wt = $1 }
    elsif (-e "$root/.git" || -e "$root/../.git" || -e "$root/../../.git") {
        if (open my $ph, '-|', 'git', '-C', $root, 'rev-parse', '--abbrev-ref', 'HEAD') {
            my $b = <$ph>; close $ph;
            chomp $b if defined $b;
            $wt = $b if defined $b && length $b && $b ne 'HEAD';
        }
    }
    unless (defined $wt) { (my $r = $root) =~ s{/+\z}{}; ($wt) = $r =~ m{([^/]+)\z}; }
    return $s->{worktree} = ($wt // '?');
}
sub instance_name {
    my $s = shift;
    return $s->{instance} if defined $s->{instance};
    my $p = $s->{port};
    return $s->{instance} = (defined $p && length $p ? ":$p " : 'cron ') . $s->worktree_name;
}
sub instance { '[' . $_[0]->instance_name . ']' }

# :4006, or the aisystem cron that is that server's scheduled call. Any other port is a backup.
sub is_trip_master {
    my $s = shift;
    my $p = $s->{port};
    return 1 if defined $p && length $p && $p == $MASTER_PORT;
    return 1 if (!defined $p || !length $p) && $s->worktree_name eq 'aisystem';
    return 0;
}

sub backup_config {
    my ($s) = @_;
    my $dst = $s->{config} . '.bak-overrun-' . strftime('%Y%m%d-%H%M%S', localtime $s->_now);
    File::Copy::copy($s->{config}, $dst) or return undef;
    return $dst;
}


sub read_aliases {
    my ($self) = @_;
    open my $fh, '<', $self->{config} or return {};
    my (%a, $in_model, $in_al);
    while (my $l = <$fh>) {
        if ($l =~ /^model:\s*$/) { $in_model = 1; $in_al = 0; next }
        if ($in_model) {
            last if $l =~ /^\S/;
            if ($l =~ /^  aliases:\s*$/) { $in_al = 1; next }
            if ($in_al) {
                if ($l =~ /^  \S/) { $in_al = 0; next }
                $a{$1} = $2 if $l =~ /^    ([A-Za-z0-9_-]+):\s*['"]?(.*?)['"]?\s*$/;
            }
        }
    }
    return \%a;
}

sub set_aliases {
    my ($s, $map) = @_;
    return [] unless ref $map eq 'HASH' && %$map;
    my @done;
    for my $a (sort keys %$map) {
        my $v = fix_alias_value($map->{$a}, $s->supergrok_state);   # never write an OpenRouter grok
        die "refusing banned alias $a=$v\n" if $v =~ $BANNED_RE;
        $s->config_set("model.aliases.$a", $v);
        push @done, "$a=$v";
    }
    return \@done;
}


# Generic `hermes config set` (or the test callback).
sub config_set {
    my ($s, $k, $v) = @_;
    # set_cb replaces only the local hermes write (the tests). Peers still
    # get the key. _peer_config_set does nothing when the peer list is empty.
    if ($s->{set_cb}) { $s->{set_cb}->($k, $v); }
    else {
        system($s->{hermes_bin}, 'config', 'set', $k, $v) == 0 or die "hermes config set $k failed\n";
    }
    $s->_peer_config_set($k, $v);
    return 1;
}

# POSIX single quotes for the remote shell. ssh joins its remote argv into
# one string. String::ShellQuote is not a repo dependency; a compile-time
# use would stop this guard loading even when no peers are configured.
# Undef becomes an empty quoted word so a missing value does not warn.
sub _shq {
    my ($v) = @_;
    $v = '' unless defined $v;
    my $q = chr(39);
    my $bs = chr(92);
    $v =~ s/$q/$q$bs$q$q/g;
    return $q . $v . $q;
}

# Mirror one scalar key to every peer Hermes. Best-effort: the local write has
# already succeeded, so a dead peer must not unwind the trip. The peer keeps a
# timestamped copy of its config before the first key of a run, so a bad push is
# reversible with `cp`.
#
# ssh joins the remote command into one string and the remote shell parses it.
# Quote every remote argument. Capture $? before log_line, which can clear it.
sub _peer_backup_config {
    my ($s, $p) = @_;
    return 1 if $p->{_backed_up};
    return 0 if $p->{_backup_failed};
    my $ssh = $p->{ssh} or return 0;
    my $cfg = $p->{config} // '';
    unless ($cfg =~ m{^/\S+$}) {
        $p->{_backup_failed} = 1;
        $s->log_line("peer $ssh: skipped, config path is not absolute");
        return 0;
    }
    my $bak = $cfg . '.bak-overrun-' . POSIX::strftime('%Y%m%d-%H%M%S', localtime $s->_now);
    system(
        'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', $ssh,
        'cp', '-p', _shq($cfg), _shq($bak),
    );
    my $rc = $?;
    if ($rc == 0) {
        $p->{_backed_up} = 1;
        $s->log_line("peer $ssh: config backed up to $bak");
        return 1;
    }
    $s->log_line("peer $ssh: backup FAILED ($rc)");
    $p->{_backup_failed} = 1;
    return 0;
}

sub _peer_config_set {
    my ($s, $k, $v) = @_;
    return if $s->{dry_run};
    for my $p (@{ $s->{peers} || [] }) {
        my $ssh = $p->{ssh} or next;
        my $bin = $p->{hermes_bin} // '';
        next unless $bin =~ m{^/\S+$};
        next unless $s->_peer_backup_config($p);
        system(
            'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', $ssh,
            _shq($bin), 'config', 'set', _shq($k), _shq($v),
        );
        my $rc = $?;
        $s->log_line("peer $ssh: config set $k FAILED ($rc)") if $rc != 0;
    }
}

# Fallback is a YAML block rewrite, not a key set, so it does not go through
# config_set. Replay the same block onto each peer's config.
sub _peer_write_fallback {
    my ($s, $block) = @_;
    return if $s->{dry_run};
    for my $p (@{ $s->{peers} || [] }) {
        my $ssh = $p->{ssh} or next;
        my $cfg = $p->{config} // '';
        next unless $cfg =~ m{^/\S+$};
        next unless $s->_peer_backup_config($p);
        # The script goes on stdin; the config path and the base64 YAML block go
        # as argv after `--`. ssh still joins those words for the remote shell,
        # so each one is shell-quoted.
        my $py = <<'PY';
import sys, base64, os, stat
cfg = sys.argv[2]
block = base64.b64decode(sys.argv[3]).decode()
text = open(cfg).read()
lines = text.splitlines(True)
out, seen, skipping = [], False, False
for l in lines:
    if not seen and l.startswith('fallback_providers:'):
        out.append(block); seen = True; skipping = True; continue
    if skipping:
        if l[:1] not in (' ', '-', '\n', '\t'):
            skipping = False
        else:
            continue
    out.append(l)
if not seen:
    if out and not out[-1].endswith('\n'):
        out[-1] += '\n'
    out.append(block)
tmp = cfg + '.overrun-tmp'
mode = stat.S_IMODE(os.stat(cfg).st_mode)
with open(tmp, 'w') as fh:
    fh.write(''.join(out))
os.chmod(tmp, mode)
os.replace(tmp, cfg)
PY
        require MIME::Base64;
        my $enc_block = MIME::Base64::encode_base64($block, '');
        # `python3 -c CODE args...` puts CODE in argv[0] and shifts the rest, so
        # the script goes on stdin and the args follow `--`.
        open my $fh, '|-', 'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', $ssh,
            _shq('python3'), _shq('-'), _shq('--'),
            _shq($cfg), _shq($enc_block)
            or do { $s->log_line("peer $ssh: fallback pipe failed: $!"); next };
        # ssh can exit before the script is written. SIGPIPE would kill the
        # guard; a dead peer must not be fatal.
        my ($printed, $closed);
        {
            local $SIG{PIPE} = 'IGNORE';
            $printed = print $fh $py;
            $closed = close $fh;
        }
        my $rc = $?;
        $s->log_line("peer $ssh: fallback rewrite FAILED ($rc)") if !$printed || !$closed || $rc != 0;
    }
}

sub _atomic_write {
    my ($f, $content) = @_;
    my $mode = (stat $f)[2];
    my $tmp = "$f.overrun-tmp.$$";
    open my $fh, '>', $tmp or die "write $tmp: $!\n";
    print $fh $content; close $fh or die "close $tmp: $!\n";
    chmod($mode & 07777, $tmp) if defined $mode;
    rename $tmp, $f or die "rename $tmp: $!\n";
}

# OpenRouter model ids (hashref) from https://openrouter.ai/api/v1/models, cached
# $OR_CACHE_TTL in ~/.hermes/cache; stale cache (< 7 days) if the fetch fails; undef if none.
sub openrouter_model_ids {
    my ($s) = @_;
    return $s->{or_ids} if exists $s->{or_ids};   # tests / callers inject
    my $f = $s->{or_cache};
    my $c = eval { open my $fh, '<', $f or die; local $/; $J->decode(<$fh>) };
    my $age = $c && $c->{at} ? $s->_now - $c->{at} : 9e9;
    my $ids = sub { +{ map { ($_ => 1) } @{ $_[0] } } };
    return $ids->($c->{ids}) if $c && ref $c->{ids} eq 'ARRAY' && @{ $c->{ids} } && $age < $OR_CACHE_TTL;
    my $r = HTTP::Tiny->new(timeout => 20)->get($OR_MODELS_URL);
    if ($r->{success}) {
        my $d = eval { $J->decode($r->{content}) } || {};
        my @list = map { $_->{id} } grep { ref $_ eq 'HASH' && $_->{id} } @{ $d->{data} || [] };
        if (@list) {
            if (!$s->{dry_run}) {
                (my $dir = $f) =~ s{/[^/]+$}{};
                mkdir $dir unless -d $dir;
                eval { _atomic_write($f, $J->encode({ at => $s->_now, at_pt => pt($s->_now), url => $OR_MODELS_URL, ids => \@list })) };
            }
            return $ids->(\@list);
        }
    }
    return $ids->($c->{ids}) if $c && ref $c->{ids} eq 'ARRAY' && @{ $c->{ids} } && $age < $OR_CACHE_STALE;
    return undef;
}

sub supergrok_state {
    my ($s) = @_;
    return $s->{supergrok} if exists $s->{supergrok};
    open my $fh, '<', $s->{supergrok_state_file} or return {};
    local $/; return eval { $J->decode(<$fh>) } || {};
}

# Everything pick/plan functions need, gathered once per run.
sub context {
    my ($s) = @_;
    my $ctx = $s->ollama_ctx_map;
    return (health => $s->model_health, ollama_models => $s->ollama_models,
            (defined $ctx ? (ollama_ctx => $ctx) : ()),
            or_ids => $s->openrouter_model_ids, supergrok => $s->supergrok_state,
            $s->chain_context,
            aliases => $s->read_aliases, auxiliary => $s->read_auxiliary,
            current_model => $s->current_model, current_fallback => $s->read_fallback_providers,
            delegation => $s->read_delegation);
}

# Hermes chain + channel caps from data/ai_model_chains.json (one place); Perl defaults if missing/invalid.
sub chain_context {
    my ($s) = @_;
    my $path = $s->{chains_file} // "$s->{app_root}/data/ai_model_chains.json";
    my $ld = eval { Comserv::Util::AI::ModelChains->load(undef, path => $path, logger => sub { $s->log_line("ai_model_chains: $_[1]") }) };
    return () unless $ld;
    # Nov 5 2026: an invalid or missing chains file silently fell back to perl_default; log it as an error.
    if (($ld->{source} // "") ne "file") {
        eval { require Comserv::Util::Logging; Comserv::Util::Logging->instance->log_with_details(undef, "error", __FILE__, __LINE__, "chain_context", "ai_model_chains: $path not used (source=" . ($ld->{source} // "?") . "); Hermes chain is on Perl defaults") };
    }
    my @chain = Comserv::Util::AI::ModelChains->hermes_chain($ld);
    # Oct 28 2026: a PROBATION model (trials.*.probation) is a chain step only while its probation is begun and not stopped; once it
    # hits its limit (10 sessions / $5) it is out of the chain until Shanta approves the audit (script/ai_trial.pl approve).
    my $blocked = $s->probation_blocked($ld);
    my @gone = grep { $blocked->{ $_->{model} } } @chain;
    @chain = grep { !$blocked->{ $_->{model} } } @chain;
    my %allowed = map { ($_->{model} => 1) } grep { $_->{tier} eq 'paid' } @chain;
    # Nov 11 2026 (Shanta t393u): chain models whose trial says cap_exempt (and is not stopped / blocked)
    my %exempt;
    { my $dd = $ld->{data} || {};
      for my $tn (grep { !/^_/ } keys %{ ref $dd->{trials} eq 'HASH' ? $dd->{trials} : {} }) {
          my $tr = $dd->{trials}{$tn};
          next unless ref $tr eq 'HASH' && $tr->{model} && ($tr->{cap_exempt} // '') =~ /^(?:1|true)\z/;
          next if $blocked->{ $tr->{model} } || ($s->{trial_stopped} && $s->{trial_stopped}{ $tr->{model} });
          next unless $allowed{ $tr->{model} };
          $exempt{ $tr->{model} } = 1;
      } }
    return (chain => \@chain, cap_exempt => \%exempt, emergency => [ Comserv::Util::AI::ModelChains->hermes_chain($ld, emergency => 1) ],
            allowed_paid => \%allowed, probation_out => { map { ($_->{model} => $blocked->{ $_->{model} }) } @gone },
            channel_caps => { map { ($_ => Comserv::Util::AI::ModelChains->channel_caps($ld, $_, logger => sub { $s->log_line($_[1]) })) } qw(openrouter xai_direct) },
            chain_source => $ld->{source});
}

# { model => 'why' } for probation trials (data/ai_model_chains.json trials.*.probation) that must NOT act as a chain step right now:
# stopped (limit reached, audit due) or never begun (no baseline: unaudited). Fails closed. Only models named by a probation trial.
sub probation_blocked {
    my ($s, $ld) = @_;
    my %out;
    my $d = ref $ld eq 'HASH' && $ld->{data} ? $ld->{data} : $ld;
    return \%out unless ref $d eq 'HASH' && ref $d->{trials} eq 'HASH';
    for my $name (sort grep { !/^_/ } keys %{ $d->{trials} }) {
        my $t = Comserv::Util::AI::ModelChains->trial($d, $name) or next;
        next unless $t->{probation};
        my $f = "$s->{app_root}/data/ai_trials/$name.state.json";
        my $st; if (open my $fh, '<', $f) { $st = eval { local $/; $J->decode(<$fh>) }; close $fh }
        if (ref $st ne 'HASH' || !$st->{baseline_at}) { $out{ $t->{model} } = "probation $name not begun (no baseline): unaudited, so not a chain step"; next }
        $out{ $t->{model} } = "probation $name stopped: $st->{stopped}" if $st->{stopped};
    }
    return \%out;
}

# Models of probation trials (they are chain members, so unlike a plain trial their spend STAYS inside the OpenRouter caps).
sub probation_models {
    my ($s) = @_;
    my $ld = eval { Comserv::Util::AI::ModelChains->load(undef, path => "$s->{app_root}/data/ai_model_chains.json", logger => sub { }) } or return {};
    my $d = $ld->{data} || {};
    my %m;
    for my $name (grep { !/^_/ } keys %{ ref $d->{trials} eq 'HASH' ? $d->{trials} : {} }) {
        my $t = Comserv::Util::AI::ModelChains->trial($d, $name) or next;
        $m{ $t->{model} } = $name if $t->{probation};
    }
    return \%m;
}

sub read_delegation {
    my ($s) = @_;
    open my $fh, '<', $s->{config} or return {};
    my (%d, $in);
    while (my $l = <$fh>) {
        if ($l =~ /^delegation:\s*$/) { $in = 1; next }
        next unless $in;
        last if $l =~ /^\S/;
        $d{$1} = $2 if $l =~ /^  (provider|model):\s*['"]?(.*?)['"]?\s*$/;
    }
    return \%d;
}

sub read_fallback_providers {
    my ($s) = @_;
    open my $fh, '<', $s->{config} or return [];
    my (@l, $in, $cur);
    while (my $l = <$fh>) {
        if ($l =~ /^fallback_providers:\s*(?:\[\])?\s*$/) { $in = 1; next }
        next unless $in;
        last if $l =~ /^[^\s-]/;
        if ($l =~ /^\s*-\s+([A-Za-z_]+):\s*['"]?(.*?)['"]?\s*$/) { $cur = { $1 => $2 }; push @l, $cur; next }
        $cur->{$1} = $2 if $cur && $l =~ /^\s+([A-Za-z_]+):\s*['"]?(.*?)['"]?\s*$/;
    }
    return \@l;
}

# Replace the top-level fallback_providers block (text edit; rest of the file untouched).
sub write_fallback_providers {
    my ($s, $list) = @_;
    return [] unless ref $list eq 'ARRAY' && @$list;
    for (@$list) { die "refusing banned fallback $_->{model}\n" if ($_->{model} // '') =~ $BANNED_RE }
    $list = [ map { is_or_grok($_->{provider}, $_->{model})
        ? do { my $r = or_grok_replacement($_->{model}, $s->supergrok_state); +{ provider => $r->{provider}, model => $r->{default} } }
        : $_ } @$list ];
    # Hermes ~64K context floor for Ollama entries (Oct 10 2026); applies to every write,
    # including restores of saved_fallback.
    my ($kept, $dropped) = filter_ollama_ctx($list, $s->{ollama_ctx} // $s->ollama_ctx_map);
    warn 'fallback: dropped ' . join(', ', map { "$_->{provider}/$_->{model}" } @$dropped) . " (context < $HERMES_MIN_CTX)\n" if @$dropped;
    $list = $kept;
    return [] unless @$list;
    my $block = "fallback_providers:\n" . join '', map {
        "  - provider: $_->{provider}\n    model: $_->{model}\n" . ($_->{base_url} ? "    base_url: $_->{base_url}\n" : '')
    } @$list;
    open my $fh, '<', $s->{config} or die "read config: $!\n";
    my @l = <$fh>; close $fh;
    my (@out, $in, $done);
    for my $l (@l) {
        if (!$done && $l =~ /^fallback_providers:/) { push @out, $block; ($in, $done) = (1, 1); next }
        if ($in) { if ($l =~ /^[^\s-]/) { $in = 0 } else { next } }
        push @out, $l;
    }
    push @out, $block unless $done;
    _atomic_write($s->{config}, join '', @out);
    $s->_peer_write_fallback($block);
    return [ map { "$_->{provider}/$_->{model}" } @$list ];
}

sub read_auxiliary {
    my ($s) = @_;
    open my $fh, '<', $s->{config} or return {};
    my (%a, $in, $task);
    while (my $l = <$fh>) {
        if ($l =~ /^auxiliary:\s*$/) { $in = 1; next }
        next unless $in;
        last if $l =~ /^\S/;
        if ($l =~ /^  ([A-Za-z0-9_-]+):\s*$/) { $task = $1; next }
        $a{$task}{$1} = $2 if $task && $l =~ /^    (provider|model):\s*['"]?(.*?)['"]?\s*$/;
    }
    return \%a;
}

sub set_auxiliary {
    my ($s, $plan) = @_;
    my @done;
    for my $t (sort keys %{ $plan || {} }) {
        for my $k (qw(provider model)) {
            $s->config_set("auxiliary.$t.$k", $plan->{$t}{$k});
        }
        push @done, "$t=$plan->{$t}{provider}/$plan->{$t}{model}";
    }
    return \@done;
}

# Self-heal on every run: bad fallback_providers / paid aux / double-prefixed default.
sub sanitize_plan {
    my (%in) = @_;
    my %p;
    my $bad = fallback_bad(current => $in{current_fallback}, or_ids => $in{or_ids},
                           (exists $in{ollama_ctx} ? (ollama_ctx => $in{ollama_ctx}) : ()));
    if (@$bad) { $p{fallback} = fallback_chain(%in); $p{fallback_why} = $bad }
    my $aux = aux_plan(%in);
    $p{auxiliary} = $aux if %$aux;
    my $m = $in{current_model} || {};
    if (defined $m->{default} && defined $m->{provider}) {
        my $n = normalize_model_id($m->{provider}, $m->{default});
        $p{model_default} = $n if $n ne $m->{default};
    }
    return \%p;
}


# Nov 13 2026 (Shanta): open sessions adopt this model at their next prompt
# unless they already ran /model after this generation. Same file the Hermes
# session policy reads (~/.hermes/guard_model_switch.json).
sub write_guard_model_switch {
    my ($s, %in) = @_;
    my $home = $s->{hermes_home} || (($ENV{HOME} || '/home/shanta') . '/.hermes');
    my $path = "$home/guard_model_switch.json";
    my $model = $in{model} || {};
    return unless $model->{default};
    my $prev = {};
    if (open my $rh, '<', $path) {
        local $/;
        my $raw = <$rh>;
        close $rh;
        $prev = eval { $J->decode($raw) } || {};
        $prev = {} unless ref $prev eq 'HASH';
    }
    my $gen = 1;
    $gen = $prev->{generation} + 1 if defined $prev->{generation} && $prev->{generation} =~ /^\d+$/;
    my $default = $model->{default};
    (my $short = $default) =~ s{.*/}{};
    my $reason = $in{reason} || 'overrun_trip';
    my $notice;
    if ($reason eq 'overrun_trip' || $reason eq 'trip') {
        $notice = "Cash overrun guard switched this session to $short";
    } elsif ($reason eq 'overrun_restore' || $reason eq 'restore' || $reason eq 'clear') {
        $notice = "Cash overrun guard restored this session to $short";
    } else {
        $notice = $in{notice} || "Cash overrun guard switched this session to $short";
    }
    my $provider = $model->{provider} || '';
    my $t = $in{at} || time;
    local $ENV{TZ} = eval { Comserv::Util::AppTime->app_tz } || 'America/Dawson_Creek';
    POSIX::tzset();
    my $at_label = POSIX::strftime('%a %b %d %H:%M', localtime $t);
    POSIX::tzset();
    my $rec = {
        generation => $gen,
        at         => int($t),
        at_label   => $at_label,
        source     => 'overrun_guard',
        reason     => $reason,
        from       => $in{from} || '',
        to         => ($provider ? "$provider/$default" : $default),
        model      => { map { ($_ => $model->{$_}) } grep { defined $model->{$_} } qw(default provider base_url api_mode) },
        notice     => $notice,
    };
    my $tmp = "$path.tmp";
    open my $fh, '>', $tmp or return;
    print $fh $J->encode($rec); close $fh;
    rename $tmp, $path;
    return $rec;
}

sub write_session_notice {
    my ($s, $hash) = @_;
    my $tmp = "$s->{session_notice}.tmp";
    open my $fh, '>', $tmp or return;
    print $fh $J->encode($hash); close $fh;
    rename $tmp, $s->{session_notice};
}

sub desktop_notify {
    my ($s, $title, $body) = @_;
    return if $s->{dry_run} || $s->{no_notify};
    eval {
        system('notify-send', $title, $body, '--app-name', 'Hermes Overrun Guard',
               '--urgency', 'critical');
    };
}

# Oct 22 2026 (Shanta 7:33 AM PT) "shield": old-code servers (other branches) count all of today's
# agent.log spend and re-trip to north-mini every minute. They honor tripped=1 (hold; hold leaves a
# non-grok / xai-oauth model alone), so while the money caps are really clear but those servers would
# still trip, keep tripped=1 + hold_reason=shield and let THIS code own the model:
#   Super Grok has budget -> xai-oauth grok-4.7; otherwise the daily guard's paid step (openai/gpt-5.6-luna on probation since Oct 28 2026, none if it is stopped).
# saved_model = that model, so an old-code restore (after UTC midnight) writes the same thing.
# Cleared once Super Grok has budget AND the old-style all-day estimate is under the caps.
our $SHIELD = 'shield_old_servers';
sub shield_want {
    my ($sg, $now) = @_;
    return { map { ($_ => $SUPERGROK_CAPS{$_}) } @MODEL_KEYS } if supergrok_budget_left($sg);
    my $m = supergrok_daily_target($sg);
    return { map { ($_ => $m->{$_}) } @MODEL_KEYS };
}
sub old_code_would_trip {
    my ($s, $or, $live_all) = @_;
    my $m = merge_live({ %{ $or || {} } }, $live_all);
    return 0 unless $m->{ok};
    for my $w (qw(day week month)) {
        my $v = $m->{"${w}_usd"};
        return 1 if defined $v && defined $OLD_CODE_CAPS{$w} && $v >= $OLD_CODE_CAPS{$w};
    }
    return 0;
}
sub shield_step {
    my ($s, $st, $t, $or, %o) = @_;
    my $sg = $s->supergrok_state;
    # Oct 22 9:24 AM PT: hold_reason set but tripped=0 => an old-code server ran its restore, i.e. old
    # servers no longer see a cap breach. Re-raising tripped=1 only feeds their restore path, whose
    # notify-send ('cleared') is unconditional. Release the shield and stay down; re-enter only right
    # after restoring a real old-code trip.
    if (($st->{hold_reason} // '') eq $SHIELD && !$st->{tripped}) {
        delete @$st{qw(hold_reason hold_since hold_pt)};
        $st->{shield_released_at} = $t; $st->{shield_released_pt} = pt($t);
        $s->log_line('shield released ' . pt($t) . ': old servers restored (not over); not re-raising');
        $s->{shield_released} = 1;
    }
    my $grok_ok = supergrok_budget_left($sg);
    my $on = $st->{tripped} && ($st->{hold_reason} // '') eq $SHIELD;
    my $rep = exists $s->{reported_or} ? $s->{reported_or} : ($st->{last_openrouter} || {});
    my $live_all = exists $s->{live_all} ? $s->{live_all} : $s->live_spend;
    my $old_trip = $s->old_code_would_trip($rep, $live_all);
    if ($on && $grok_ok && !$old_trip) {
        delete @$st{qw(hold_reason hold_since hold_pt)};
        $st->{tripped} = 0;
        $st->{hand_off_supergrok} = 1;    # daily guard (no longer deferred) syncs aliases/fallback
        $s->log_line('shield cleared ' . pt($t) . ': Super Grok has budget and old servers would not trip');
        return { cleared => 1 };
    }
    # enter only when the daily guard has Hermes locked off grok (no daily-guard state = no shield)
    return undef unless $on || ($o{after_restore} && !$s->{shield_released} && !$grok_ok && ref $sg eq 'HASH' && %$sg);
    my $want = shield_want($sg, $t);
    my $cur  = $s->current_model || {};
    my @did;
    if (($cur->{default} // '') ne $want->{default} || ($cur->{provider} // '') ne $want->{provider}) {
        assert_safe_model($want);
        my $bak = $s->backup_config;
        $s->set_model($want);
        my %al = map { ($_ => alias_value($want)) } grep { exists(($s->read_aliases || {})->{$_}) } qw(code coder);
        $s->set_aliases(\%al) if %al;
        push @did, "model -> $want->{provider}/$want->{default} (backup " . ($bak // 'FAILED') . ')';
        _append($s->{events_file}, $J->encode({ at => $t, at_pt => pt($t), action => 'shield', instance => $s->instance_name, to => $want->{default}, backup => $bak }));
    }
    unless ($on) { $st->{hold_since} = $t; $st->{hold_pt} = pt($t) }
    %$st = (%$st, tripped => 1, paused => 0, hold_reason => $SHIELD,
            saved_model => { %$want }, target => alias_value($want), target_default => $want->{default});
    $s->log_line('shield ' . pt($t) . ': ' . (@did ? join('; ', @did) : "holding $want->{default}")) if @did || !$on;
    $s->notify_change($st, 'normal', $want->{default}, 'Hermes on ' . $want->{default},
        "Hermes default is $want->{default} (money caps clear; Super Grok " . ($grok_ok ? 'open' : 'locked') . ').') ;
    return { on => 1, model => $want->{default}, did => \@did };
}

# Oct 22 2026 (Shanta 7:14 AM PT): one alert per state. last_notified {mode, model} lives in the shared
# state file (written under the run() flock, atomic rename); alert only when that pair changes.
sub notify_change {
    my ($s, $st, $mode, $model, $title, $body, $extra) = @_;
    my $key = join '|', $mode // '', $model // '', (defined $extra && length $extra ? $extra : ());
    my $ln  = ref $st->{last_notified} eq 'HASH' ? $st->{last_notified} : {};
    if (defined $ln->{key} && $ln->{key} eq $key) {
        $s->log_line("alert suppressed (unchanged $key since " . ($ln->{at_pt} // '?') . "): $title");
        return 0;
    }
    my $t = $s->_now;
    $st->{last_notified} = { mode => $mode, model => $model, key => $key, at => $t, at_pt => pt($t), title => $title };
    push @{ $s->{notified} }, { mode => $mode, model => $model, title => $title };
    $s->desktop_notify($s->instance . " $title", $body);
    return 1;
}

sub set_model {
    my ($s, $m) = @_;
    if (ref $m eq 'HASH' && is_or_grok($m->{provider}, $m->{default})) {
        my $r = or_grok_replacement($m->{default}, $s->supergrok_state);
        $m = { map { ($_ => $r->{$_}) } @MODEL_KEYS };
    }
    assert_safe_model($m);
    my $cur = $s->current_model;
    my @done;
    for my $k (@MODEL_KEYS) {
        next unless defined $m->{$k};
        next if defined $cur->{$k} && $cur->{$k} eq $m->{$k};
        $s->config_set("model.$k", $m->{$k});
        push @done, "model.$k=$m->{$k}";
    }
    return \@done;
}

sub ledger {
    my ($s, $meta) = @_;
    return if $s->{no_ledger};
    my $http = HTTP::Tiny->new(timeout => 15);
    for my $b (@{ $s->{base_urls} }) {
        my $r = $http->post_form("$b/ai/usage_ingest", {
            source => 'hermes', request_type => 'overrun_guard',
            # Oct 26: record what is actually billing (provider/model of the top spender) when known
            provider => ($meta->{billing} && $meta->{billing}[0] ? $meta->{billing}[0]{provider} : 'hermes'),
            model => ($meta->{billing} && $meta->{billing}[0] ? $meta->{billing}[0]{model} : ($meta->{to} // '')),
            status => $meta->{action},
            metadata => $J->encode($meta),
        });
        return 1 if $r->{success};
    }
    return 0;
}

# ---- main ------------------------------------------------------------------
# Oct 22 2026: Hermes cron jobs that pin model 'grok-4.7' with no provider inherit the main
# provider (openrouter) and get billed as x-ai/grok-4.7 ($1.45 on Oct 22, 5:00-6:32 AM PT).
# pure: list of job ids whose model is a grok id and whose provider is not xai-oauth.
sub cron_grok_fix_plan {
    my ($jobs) = @_;
    return [] unless ref $jobs eq 'ARRAY';
    my @ids;
    for my $j (@$jobs) {
        next unless ref $j eq 'HASH';
        next unless Comserv::Util::AI::PaidBlock::is_grok_id($j->{model} // '');
        next if ($j->{provider} // '') eq 'xai-oauth';
        push @ids, $j->{id};
    }
    return \@ids;
}

# Pin every grok cron job to xai-oauth (Super Grok), never openrouter. Backs up jobs.json first.
sub fix_cron_grok_jobs {
    my $s = shift;
    my $f = $s->{cron_jobs} // "$s->{hermes_home}/cron/jobs.json";
    open my $fh, '<', $f or return [];
    my $raw = do { local $/; eval { $J->decode(<$fh>) } }; close $fh;
    return [] unless $raw;
    my $jobs = ref $raw eq 'HASH' ? $raw->{jobs} : $raw;
    my $ids = cron_grok_fix_plan($jobs);
    return $ids if !@$ids || $s->{dry_run};
    my %fix = map { ($_ // '') => 1 } @$ids;
    $_->{provider} = 'xai-oauth' for grep { ref $_ eq 'HASH' && $fix{$_->{id} // ''} } @$jobs;
    require File::Copy;
    File::Copy::copy($f, "$f.bak-overrun-" . strftime('%Y%m%d-%H%M%S', localtime $s->_now));
    eval { _atomic_write($f, $J->encode($raw)); 1 } or return [];
    $s->log_line("cron grok jobs pinned to xai-oauth (never openrouter): @$ids");
    return $ids;
}

# { models => {id=>1}, usd => N }: approved trials whose baseline is in the current month (PT). usd = spend recorded at their last check.
sub trial_exclusions {
    my ($s) = @_;
    my %out = (models => {}, usd => 0);
    my $dir = "$s->{app_root}/data/ai_trials";
    return \%out unless -d $dir;
    my $ym = strftime('%Y%m', localtime $s->_now);
    my $prob = $s->probation_models;
    for my $f (glob "$dir/*.state.json") {
        open my $fh, '<', $f or next;
        my $d = eval { local $/; $J->decode(<$fh>) }; close $fh;
        next unless ref $d eq 'HASH' && ref $d->{baseline} eq 'HASH' && $d->{model} && $d->{baseline_at};
        next if $prob->{ $d->{model} };   # Oct 28 2026: a probation model is a chain member: its spend counts toward the OpenRouter caps (no exclusion)
        next unless strftime('%Y%m', localtime $d->{baseline_at}) eq $ym;
        $out{models}{ $d->{model} } = 1 unless $d->{stopped};   # a stopped trial is a normal paid model again (its sessions become offenders)
        $out{usd} += $d->{exclude_usd} // 0;
        # Oct 28: this trial model's own spend inside each OpenRouter window (UTC day / Monday / 1st), up to the stop time
        my $now = $s->_now;
        my @u = gmtime $now;
        my $day0 = $now - ($u[2] * 3600 + $u[1] * 60 + $u[0]);
        my %start = (day => $day0, week => $day0 - ((($u[6] + 6) % 7) * 86400), month => $day0 - ($u[3] - 1) * 86400);
        my $until = $d->{stopped} ? ($d->{stopped_at} // $d->{last_checked_at}) : undef;
        for my $w (qw(day week month)) {
            my $since = $start{$w} > $d->{baseline_at} ? $start{$w} : $d->{baseline_at};
            my $c = Comserv::Util::AI::ModelTrial::model_cost($s->{state_db}, $d->{model}, $since, $until);
            if (defined $c) { $out{by_window}{$w} += $c } else { $out{by_window_unknown} = 1 }
        }
    }
    delete $out{by_window} if $out{by_window_unknown};
    return \%out;
}

# Oct 28 2026: which trial / probation models are ACTIVE (begun, not stopped) or STOPPED, from data/ai_trials/*.state.json alone. This
# must not depend on a fresh OpenRouter reading or a readable state.db: trial_tick only runs with an ok OpenRouter reading and returns
# early when state.db is unreadable, so on a stale/unreachable run the active probation model (luna) was missing from trial_active and
# became an ENFORCE offender (11:04 AM PT blip). Malformed state files are skipped (logged), never fatal.
sub trial_flags {
    my ($s) = @_;
    my $dir = "$s->{app_root}/data/ai_trials";
    return unless -d $dir;
    my $ld = eval { Comserv::Util::AI::ModelChains->load(undef, path => "$s->{app_root}/data/ai_model_chains.json", logger => sub { }) } or return;
    for my $f (glob "$dir/*.state.json") {
        my $d = eval { open my $fh, '<', $f or die "open: $!"; local $/; my $x = $J->decode(<$fh>); close $fh; $x };
        unless (ref $d eq 'HASH') {
            my $err = $@ || 'not a JSON object'; $err =~ s/\s+/ /g;
            eval { Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'trial_flags', "trial state $f unreadable: $err") };
            next;
        }
        next unless $d->{name} && $d->{baseline_at};
        my $trial = Comserv::Util::AI::ModelChains->trial($ld, $d->{name}) or next;
        if ($d->{stopped}) { $s->{trial_stopped}{ $trial->{model} } = $d->{stopped}; delete $s->{trial_active}{ $trial->{model} } }
        else               { $s->{trial_active}{ $trial->{model} } = $d->{name}; delete $s->{trial_stopped}{ $trial->{model} } }
    }
}

# Trial spend counter (Oct 26 2026, Shanta: the trial model is run by hand from Hermes, e.g. /model kimi). Every guard run, for each
# approved trial in data/ai_trials/*.state.json: spend = OpenRouter live figures vs the baseline taken at begin; tasks = Hermes
# sessions on the trial model since then. One-time alert at alert_at_usd; at the hard cap / task limit the trial is marked stopped,
# alerted once, and its sessions become offenders (gate file) until Shanta moves them with /model code.
sub trial_tick {
    my ($s, $or) = @_;
    return unless ref $or eq 'HASH' && $or->{ok};
    my $dir = "$s->{app_root}/data/ai_trials";
    return unless -d $dir;
    my $ld = eval { Comserv::Util::AI::ModelChains->load(undef, path => "$s->{app_root}/data/ai_model_chains.json", logger => sub { }) };
    for my $f (glob "$dir/*.state.json") {
        eval {
            open my $fh, '<', $f or die "open: $!";
            my $d = do { local $/; $J->decode(<$fh>) }; close $fh;
            return 1 unless ref $d eq 'HASH' && ref $d->{baseline} eq 'HASH' && $d->{name} && $d->{baseline_at};
            my $trial = Comserv::Util::AI::ModelChains->trial($ld, $d->{name}) or return 1;
            # Oct 28 2026: spend = this trial model's OWN cost since the baseline (state.db session_model_usage), not all OpenRouter
            # spend. A stopped trial is frozen (stops counting). States written by the old counter (no spend_basis) are
            # recomputed once on this basis, even downward (the Kimi trial said $10.15 for about $3.56 of its own spend).
            my $legacy = ($d->{spend_basis} // '') eq 'model_cost' ? 0 : 1;
            if ($d->{stopped} && !$legacy) { $s->{trial_stopped}{ $trial->{model} } = $d->{stopped}; return 1 }
            my $until = ($d->{stopped} && $legacy) ? ($d->{stopped_at} // ((ref $d->{last_notified} eq 'HASH' && $d->{last_notified}{at}) || $d->{last_checked_at})) : undef;
            my $spent = Comserv::Util::AI::ModelTrial::model_cost($s->{state_db}, $trial->{model}, $d->{baseline_at}, $until);
            return 1 unless defined $spent;   # state.db unreadable: leave the state alone this run
            if ($d->{stopped} && $legacy) { $d->{stopped_at} //= $until }
            my $tasks = $s->trial_sessions($trial->{model}, $d->{baseline_at});
            my $e = Comserv::Util::AI::ModelTrial::evaluate(trial => $trial, spent => $spent, tasks_done => (defined $tasks ? $tasks : $d->{tasks_done}),
                                                            alerted => $d->{alerted}, live_ok => 1);
            $d->{last_spent} = $spent; $d->{last_checked_at} = $s->_now;
            $d->{tasks_done} = $tasks if defined $tasks;
            $d->{exclude_usd} = ($legacy || $spent > ($d->{exclude_usd} // 0)) ? $spent : $d->{exclude_usd};
            $d->{spend_basis} = 'model_cost';
            if ($e->{alert}) {
                $d->{alerted} = 1;
                $s->notify_change($d, 'trial', $d->{name}, "Model trial $d->{name}: spend check",
                    sprintf('%s: $%.2f spent of $%s after %d tasks (OpenRouter live figures). Hard stop at $%s.', $trial->{model}, $spent, $trial->{hard_cap_usd}, $d->{tasks_done} // 0, $trial->{hard_cap_usd}), 'alert_at');
            }
            if ($e->{action} eq 'stop' && !$d->{stopped}) {
                $d->{stopped} = $e->{reason}; $d->{stopped_at} = $s->_now;
                if ($e->{probation}) {   # one alert, at the limit; luna leaves the chain until the audit is approved
                    $s->notify_change($d, 'trial_stop', $d->{name}, "Model probation $d->{name}: audit due, out of the chain",
                        "$trial->{model}: $e->{reason}. Spent \$" . sprintf('%.2f', $spent) . " over " . ($d->{tasks_done} // 0) . ' sessions. It is out of the Hermes chain and its sessions are blocked until Shanta approves the audit. Move open sessions with /model code.', 'stop');
                } else {
                $s->notify_change($d, 'trial_stop', $d->{name}, "Model trial $d->{name} STOPPED",
                    "$e->{reason}. Spent \$" . sprintf('%.2f', $spent) . " after " . ($d->{tasks_done} // 0) . ' tasks. Move open sessions with /model code.', 'stop');
                }
                $s->log_line("trial $d->{name} stopped: $e->{reason}");
            }
            if ($d->{stopped}) { $s->{trial_stopped}{ $trial->{model} } = $d->{stopped}; delete $s->{trial_active}{ $trial->{model} } }
            else               { $s->{trial_active}{ $trial->{model} } = $d->{name} }   # begun, not stopped: see offender_reason
            _atomic_write($f, $J->encode($d));
            1;
        } or do {
            my $err = $@ || 'unknown';
            eval { Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'trial_tick', "trial state $f: $err") };
        };
    }
}

# Hermes sessions on a model since $since (state.db, read-only; same access as thrash_count). undef when unreadable.
sub trial_sessions {
    my ($s, $model, $since) = @_;
    return undef unless -f $s->{state_db};
    return eval {
        require DBI;
        my $dbh = DBI->connect("dbi:SQLite:dbname=$s->{state_db}", '', '', { RaiseError => 1, PrintError => 0, sqlite_open_flags => 1 });
        my ($c) = $dbh->selectrow_array(q{SELECT COUNT(*) FROM sessions WHERE model = ? AND started_at >= ? AND COALESCE(api_call_count, 0) > 0}, undef, $model, $since);
        $dbh->disconnect;
        $c;
    };
}

sub run {
    my ($s, %o) = @_;
    open my $lk, '>', $s->{lock_file} or return { action => 'error', error => "lock: $!" };
    flock($lk, LOCK_EX | LOCK_NB) or return { action => 'skip', reason => 'locked' };
    my $st = $s->read_state;
    # Oct 29 2026 (fix B): an older copy of this guard (another worktree / port) skips itself: one log line, nothing written.
    my $newest = $st->{guard_version_max} // 0;
    my $now0   = $s->_now;
    if ($newest > $GUARD_VERSION) {
        my $seen = $st->{guard_version_seen_at} // 0;
        if ($now0 - $seen < $VERSION_STALE_S) {
            # skip: the state file and Hermes config are not written; only the per-instance skip record (separate file)
            my $sk = eval { open my $fh, '<', $s->{skip_file} or die; local $/; $J->decode(<$fh>) } || {};
            my $me = $s->instance_name;
            my $rec = ref $sk->{$me} eq 'HASH' ? $sk->{$me} : {};
            my $new_episode = !$rec->{last_skip_at} || $now0 - $rec->{last_skip_at} >= $VERSION_STALE_S;
            my $why = sprintf('guard version %s is older than the newest recorded %s (from %s)', $GUARD_VERSION, $newest, $st->{guard_version_by} // '?');
            if (!$rec->{logged_at} || $now0 - $rec->{logged_at} >= $SKIP_LOG_EVERY_S) {
                $s->log_line("SKIPPED: $why; no trip, restore or config write (logged at most hourly)");
                $rec->{logged_at} = $now0;
            }
            if ($new_episode) {
                _write_notice($s, "Hermes overrun guard copy SKIPPING: $why. Merge the newer guard into this worktree and restart its server.");
                $s->desktop_notify($s->instance . ' Hermes overrun guard copy skipping', "$why. Merge the newer guard here and restart this server.");
            }
            $rec->{last_skip_at} = $now0;
            $sk->{$me} = $rec;
            eval { _atomic_write($s->{skip_file}, $J->encode($sk)) };
            return { action => 'skip', reason => 'older_guard_version', guard_version => $GUARD_VERSION,
                     newest_version => $newest, instance => $me, ($new_episode ? (notified => 1) : ()) };
        }
        $s->log_line(sprintf('TOOK OVER: newest guard version %s (from %s) not seen since %s (over %d min); running as version %s',
            $newest, $st->{guard_version_by} // '?', ($seen ? pt($seen) : 'never'), $VERSION_STALE_S / 60, $GUARD_VERSION));
        $st->{guard_version_takeover_at} = $now0;
        $newest = 0;
    }
    # Nov 1 2026 (Shanta): only :4006 (and its aisystem cron) trips. Another server runs only
    # after the master has missed a call. A skip writes nothing — no trip, restore, or config change.
    my $now_m = $s->_now;
    if ($s->is_trip_master) {
        $st->{master_seen_at} = $now_m;
        $st->{master_instance} = $s->instance_name;
    } else {
        my $seen_m = $st->{master_seen_at} // 0;
        if ($seen_m && $now_m - $seen_m < $MASTER_MISS_S) {
            my $sk = eval { open my $fh, '<', $s->{skip_file} or die; local $/; $J->decode(<$fh>) } || {};
            my $me = $s->instance_name;
            my $rec = ref $sk->{$me} eq 'HASH' ? $sk->{$me} : {};
            my $why = sprintf('master %s last called %s; this copy trips only if that call is missed',
                $st->{master_instance} // ':4006', pt($seen_m));
            if (!$rec->{master_logged_at} || $now_m - $rec->{master_logged_at} >= $SKIP_LOG_EVERY_S) {
                $s->log_line("SKIPPED: $why");
                $rec->{master_logged_at} = $now_m;
                $sk->{$me} = $rec;
                eval { _atomic_write($s->{skip_file}, $J->encode($sk)) };
            }
            return { action => 'skip', reason => 'master_alive', instance => $me,
                     master => $st->{master_instance}, master_seen_at => $seen_m };
        }
        $s->log_line(sprintf('TOOK OVER: master %s missed a call (last %s, over %d min); running as %s',
            $st->{master_instance} // ':4006', ($seen_m ? pt($seen_m) : 'never'), int($MASTER_MISS_S / 60), $s->instance_name));
    }
    if ($GUARD_VERSION > $newest) { $st->{guard_version_max} = $GUARD_VERSION; $st->{guard_version_by} = $s->instance_name }
    $st->{guard_version_seen_at} = $now0;   # the newest version is alive
    $st->{guard_version} = $GUARD_VERSION;
    $st->{last_run_instance} = $s->instance_name;
    eval { $s->fix_cron_grok_jobs };
    my $t  = $s->_now;
    my $lite = 0;
    my $or;
    # Oct 22: reuse the saved OpenRouter reading only while it is itself fresh (fetched_at within
    # min_interval). Cron runs every minute, so keying this on last_check reused an Oct 16 snapshot forever.
    # Oct 28 2026: reuse the RAW (before trial exclusion) reading. Reusing the saved, already-reduced one took the trial's spend out
    # again on every lite run (month fell 45.8 -> 35.7 -> 25.6 -> 15.5 -> 5.3 -> 0 in six minutes), hiding real spend from the caps.
    my $snap_src = (ref $st->{last_openrouter_raw} eq 'HASH' && $st->{last_openrouter_raw}{ok}) ? $st->{last_openrouter_raw} : $st->{last_openrouter};
    my $snap = ref $snap_src eq 'HASH' ? $snap_src : {};
    my $snap_age = $snap->{fetched_at} ? $t - $snap->{fetched_at} : 9e9;
    if (!$o{force} && $st->{last_check} && $t - $st->{last_check} < $s->{min_interval}
        && $snap->{ok} && !$snap->{trial_excluded_usd} && $snap_age < $s->{min_interval}) {
        if (1) {
            $or = { %$snap };
            $lite = 1;
        }
    } else {
        $or = exists $o{openrouter} ? $o{openrouter} : $s->openrouter_status;
    }
    $or = stale_guard($or, $t, $SNAPSHOT_MAX_AGE);
    # Oct 26 2026: an approved model trial (data/ai_trials/*.state.json) is paid from reserve: its spend is taken out of the
    # OpenRouter caps and its model out of the live estimate, so it neither trips the guard nor counts as an offender.
    my $raw_or = { %$or };
    $s->trial_flags;   # active/stopped trial + probation models from the state files, whatever the OpenRouter reading is
    $s->trial_tick($or) unless $s->{dry_run};
    my $tx = $s->trial_exclusions;
    $s->{trial_models} = $tx->{models};
    $or = Comserv::Util::AI::ModelTrial::exclude_from_or($or, $tx->{by_window} || $tx->{usd}) if $tx->{usd} || $tx->{by_window};
    my $thrash = exists $o{thrash} ? $o{thrash} : $s->thrash_count;
    my $tbc = exists $o{thrash_by_class} ? $o{thrash_by_class} : $s->thrash_by_class;
    my $lims = $s->thrash_limits;
    my $reported_or = { %$or };
    $s->{reported_or} = $reported_or unless exists $s->{reported_or};
    my $live = exists $o{live} ? $o{live} : $s->live_spend(after => $or->{fetched_at});
    $or = merge_live($or, $live);
    my $v4pro_recent = (ref $live eq 'HASH' && $live->{ok} && $live->{last_v4pro_at} && $t - $live->{last_v4pro_at} < 600) ? 1 : 0;
    # Oct 22 (Shanta 7:33 AM PT): tripped=1 with hold_reason=shield is NOT a money-cap trip; decide as untripped.
    my $shielded = ($st->{tripped} && ($st->{hold_reason} // '') eq $SHIELD) ? 1 : 0;
    my $dst = $shielded ? { %$st, tripped => 0 } : $st;
    my %cc0 = $s->chain_context;
    my $xai_live = (ref $live eq 'HASH' && $live->{ok} && ref $live->{by_channel} eq 'HASH') ? ($live->{by_channel}{xai_direct} || {}) : {};
    # Oct 31 2026 (Shanta: x.ai and OpenRouter share one cash budget): today's x.ai direct estimate is added to the
    # OpenRouter day/week/month totals so the trip and paid-room checks use the shared caps.
    $or = add_shared_cash($or, $xai_live->{usd});
    # Oct 28 2026 (Shanta raised the OpenRouter caps to $3/day, $15/week, $65/month): the trip check reads the SAME caps as the
    # paid-room check, from channel_caps_usd.openrouter in data/ai_model_chains.json (one place). %CAPS is only the fallback.
    my $or_caps = (($cc0{channel_caps} || {})->{openrouter})
        || Comserv::Util::AI::ModelChains->channel_caps(undef, 'openrouter', logger => sub { $s->log_line($_[1]) });
    my $d = decide(thrash_by_class => $tbc, limits => $lims, thrash => $thrash, openrouter => $or, state => $dst, v4pro_recent => $v4pro_recent,
                   caps => $or_caps, cap_exempt => $cc0{cap_exempt},
                   xai_direct => { usd => ($xai_live->{usd} // 0), cap_day => ((($cc0{channel_caps} || {})->{xai_direct} || {})->{day}) },
                   watch_model => (ref $live eq 'HASH' ? $live->{last_watch_model} : undef));
    $d->{thrash} = $thrash;
    if (ref $tbc eq 'HASH' && $tbc->{ok}) {
        $d->{thrash_by_class} = $tbc->{counts};
    }
    $d->{openrouter} = { map { ($_ => $or->{$_}) } grep { exists $or->{$_} } qw(ok day_usd week_usd month_usd balance_usd error live_day_usd live_applied) };
    if ($lite) { $d->{lite} = 1; }
    $st->{last_check}    = $t;
    $st->{last_check_pt} = pt($t);
    $st->{last_reasons}  = $d->{reasons};
    $st->{last_thrash}   = $thrash;
    $st->{last_thrash_by_class} = (ref $tbc eq 'HASH' && $tbc->{ok}) ? $tbc->{counts} : undef;
    $st->{last_openrouter} = $reported_or;
    $st->{last_openrouter_raw} = $raw_or;
    if (ref $live eq 'HASH' && $live->{ok}) {
        $st->{last_live} = { day_usd => $live->{day_usd}, calls => $live->{calls}, at => $t };
    }
    $st->{caps} = { %{ (($cc0{channel_caps} || {})->{openrouter}) || shared_or_caps() } };
    $st->{caps}{thrash_per_15min} = $lims;

    my %ctx = $s->context;
    # context() does not carry trial flags. safe_trip_target treats a missing
    # hash as {}, which would let a stopped trial model stay the trip target.
    $ctx{trial_active}  = $s->{trial_active}  || {};
    $ctx{trial_stopped} = $s->{trial_stopped} || {};
    $ctx{paid_ok} = paid_room($or, ($ctx{channel_caps} && $ctx{channel_caps}{openrouter}) || shared_or_caps(), $d->{reasons}) ? 1 : 0;
    # Oct 26: sessions already running on a model that is not allowed right now. A guard trip only rewrites
    # config.yaml; a session pinned with /model keeps its model, so list them and gate them (see write_gate).
    my $recent = (ref $live eq 'HASH' && $live->{ok}) ? $live->{recent} : {};
    # supergrok_budget_left is defined in this package. A die must not abort run.
    my $sg_unavail = 1;
    my $sg_left = eval { supergrok_budget_left($ctx{supergrok}) };
    if ($@) {
        my $err = $@;
        $s->log_line("supergrok_budget_left failed: $err");
        eval { require Comserv::Util::Logging; Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'run', "supergrok_budget_left: $err") };
    }
    else {
        $sg_unavail = $sg_left ? 0 : 1;
    }
    my $offs = session_offenders($recent,
        tripped => (($st->{tripped} && !$shielded) || $d->{action} eq 'trip') ? 1 : 0,
        allowed_paid => $ctx{allowed_paid}, xai_direct_cap_day => (($ctx{channel_caps} || {})->{xai_direct} || {})->{day},
        or_over => (grep { /^OpenRouter .* over / } @{ $d->{reasons} }) ? 1 : 0,
        sg_unavailable => $sg_unavail,
        trial_stopped => $s->{trial_stopped} || {}, trial_active => $s->{trial_active} || {});
    $d->{offenders} = $offs if @$offs;
    $d->{by_channel} = $live->{by_channel} if ref $live eq 'HASH' && $live->{ok};
    if ($s->{dry_run}) {
        # Show exactly what a trip / restore / self-heal would write right now; write nothing.
        $d->{dry_run} = 1;
        my $tp = build_trip_plan(%ctx, reasons => (@{ $d->{reasons} } ? $d->{reasons} : ['thrash: simulated']));
        my $rp = build_restore_plan(%ctx, state => ($st->{tripped} ? $st
                  : { %$st, target => $tp->{target}{name}, target_default => $tp->{target}{default},
                      saved_model => $ctx{current_model}, saved_aliases => $tp->{aliases}{saved} }));
        $d->{would} = {
            or_models_known => (ref $ctx{or_ids} eq 'HASH' ? scalar(keys %{ $ctx{or_ids} }) : 0),
            supergrok_available => supergrok_available($ctx{supergrok}),
            trip => { kind => $tp->{kind}, paused => $tp->{paused}, model => $tp->{model},
                      aliases => $tp->{aliases}{set}, fallback_providers => $tp->{fallback}, auxiliary => $tp->{auxiliary} },
            restore => { decision => $rp->{decision}{reason}, model => $rp->{model}, aliases => $rp->{aliases},
                         fallback_providers => $rp->{fallback}, auxiliary => $rp->{auxiliary} },
            sanitize => sanitize_plan(%ctx),
            or_grok_block => or_grok_block_plan(%ctx),
        };
        $d->{state} = $st;
        return $d;
    }

    # Nov 4 2026: the Oct 28 streak block that stood here was removed; it duplicated the Oct 31 block below, which then
    # zeroed the streak on every run (action already "hold"), so a trip could never restore. One streak block remains.
    # Oct 23: 30-minute cool-down between a trip and a restore.
    if ($d->{action} eq 'restore' && $st->{since} && $t - $st->{since} < $COOLDOWN_S) {
        $d->{action} = 'hold';
        $d->{cooldown_left_s} = $COOLDOWN_S - ($t - $st->{since});
    }
    # Oct 31 2026 (Shanta): restore only after $CLEAR_RUNS consecutive authoritative clear runs. Any over / unknown /
    # estimate-only run while tripped resets the count. The count lives in the shared state file (clear_streak).
    if ($st->{tripped} && !$shielded) {
        if ($d->{action} eq 'restore') {
            my $streak = ($st->{clear_streak} // 0) + 1;
            if ($streak < ($CLEAR_RUNS // 1)) {
                $st->{clear_streak} = $streak;
                $d->{action} = 'hold';
                $d->{clear_streak} = $streak;
            }
        } elsif ($d->{action} eq 'hold' && !$d->{cooldown_left_s}) {
            $st->{clear_streak} = 0;
        }
    }
    # Nov 11 2026 (Shanta t393u): a trip made before particle-1 was cap-exempt (default/code/coder on north-mini) is moved
    # onto the exempt model while it holds. saved_model / saved_aliases from the original trip are kept for the restore.
    if ($d->{action} eq 'hold' && $st->{tripped} && !$shielded && !$st->{paid_block_only} && %{ $ctx{cap_exempt} || {} }) {
        my $plan = build_trip_plan(%ctx, reasons => (@{ $d->{reasons} } ? $d->{reasons} : $st->{reasons} || []));
        my $tg = $plan->{target} || {};
        my $want_alias = alias_value($tg);
        my %aset = map { ($_ => $want_alias) } grep { ($ctx{aliases}{$_} // '') =~ /:free\z/ } qw(code coder);   # handed-off coding aliases
        my $cur_d = bare_model_id((($ctx{current_model} || {})->{default}) // '');
        my $cur_free = $cur_d =~ /:free\z/ ? 1 : 0;   # only a free hand-off default is moved; a hand-set paid/local default is kept
        if (!$plan->{paused} && $ctx{cap_exempt}{ $tg->{default} // '' } && (%aset || ($cur_free && $cur_d ne $tg->{default}))) {
            my $bak = $s->backup_config;
            my @errs;
            my $done  = $cur_free ? (eval { $s->set_model($plan->{model}) } || []) : []; push @errs, $@ if $@;
            my $adone = eval { $s->set_aliases(\%aset) } || []; push @errs, $@ if $@;
            my $fdone = eval { $s->write_fallback_providers($plan->{fallback}) } || []; push @errs, $@ if $@;
            my $err = join ' ', @errs;
            my $msg = sprintf('Hermes overrun guard RETARGET %s: %s is cap-exempt (Shanta t393u); default %s -> %s, aliases %s, fallback %s. Backup: %s',
                pt($t), $tg->{default}, ($cur_free ? $cur_d : "$cur_d (kept)"), ($cur_free ? $tg->{default} : $cur_d), (@$adone ? join(', ', @$adone) : 'none'), join(' > ', @$fdone) || 'unchanged', $bak // 'FAILED');
            $s->log_line($msg . ($err ? " set_error=$err" : ''));
            _write_notice($s, $msg);
            _append($s->{events_file}, $J->encode({ at => $t, at_pt => pt($t), action => 'retarget', instance => $s->instance_name,
                from => $cur_d, to => $tg->{name}, aliases => $adone, fallback => $fdone, backup => $bak, ($err ? (error => $err) : ()) }));
            @$st{qw(target target_default)} = ($tg->{name}, $tg->{default});
            $st->{aliases_set} = $adone; $st->{fallback_set} = $fdone;
            $d->{retarget} = $tg->{name};
        }
    }
    if ($d->{action} eq 'trip') {
        my $plan   = build_trip_plan(%ctx, reasons => $d->{reasons});
        # Oct 23 (Shanta 6:57 AM PT): on Super Grok, an OpenRouter cap trip only blocks the paid
        # OpenRouter models (aliases/fallback/auxiliary); Hermes stays on xai-oauth.
        my $cm0 = $ctx{current_model} || {};
        if (paid_only_trip($plan->{kind}, $cm0)) {
            my $keep = { %$cm0, name => alias_value($cm0) };
            $plan = { %$plan, kind => 'caps_paid_only', target => $keep, paused => 0,
                      model => { map { ($_ => $cm0->{$_}) } grep { defined $cm0->{$_} } @MODEL_KEYS },
                      aliases => alias_rewrite_plan(aliases => $ctx{aliases}, safe => alias_value($cm0)) };
        }
        my $target = $plan->{target};
        my $paused = $plan->{paused};
        my $cur    = $ctx{current_model};
        my $bak    = $s->backup_config;
        my $aplan  = $plan->{aliases};
        my @errs;
        my $done  = eval { $s->set_model($plan->{model}) } || []; push @errs, $@ if $@;
        my $adone = eval { $s->set_aliases($aplan->{set}) } || []; push @errs, $@ if $@;
        my $fdone = eval { $s->write_fallback_providers($plan->{fallback}) } || []; push @errs, $@ if $@;
        my $xdone = eval { $s->set_auxiliary($plan->{auxiliary}) } || []; push @errs, $@ if $@;
        my $err = join ' ', @errs;
        my $billing = billing_summary($recent, 3);
        delete @$st{qw(hold_reason hold_since hold_pt)};
        if ($plan->{kind} eq 'caps_paid_only') { $st->{paid_block_only} = 1 } else { delete $st->{paid_block_only} }
        %$st = (%$st, tripped => 1, paused => $paused, since => $t, since_pt => pt($t),
                reasons => $d->{reasons}, kind => $plan->{kind}, saved_model => $cur, saved_aliases => $aplan->{saved},
                saved_fallback => $ctx{current_fallback}, saved_auxiliary => $ctx{auxiliary},
                target => $target->{name}, target_default => $target->{default}, backup => $bak,
                set => $done, aliases_set => $adone, fallback_set => $fdone, auxiliary_set => $xdone,
                instance => $s->instance_name, tripped_by => $s->instance_name,
                ($err ? (set_error => $err) : ()));
        delete $st->{set_error} unless $err;
        my $msg = sprintf("Hermes overrun guard TRIPPED %s (%s): %s. %s Backup: %s. Aliases blocked: %s. Fallback: %s. Open sessions adopt this at their next prompt, unless you already ran /model after this switch (then /model %s).",
            pt($t), $plan->{kind}, join('; ', @{ $d->{reasons} }),
            $paused ? "No working cheap model - Hermes PAUSED (local placeholder $target->{name})."
                    : "Hermes default switched to $target->{name}.", $bak // 'FAILED',
            (@$adone ? join(', ', @$adone) : 'none'), join(' > ', @$fdone) || 'unchanged', alias_value($target));
        # Oct 26: name what is actually billing (a session pinned with /model ignores the config default shown above)
        $msg .= ' Billing in the last 10 min: ' . join('; ', map { sprintf('%s $%.2f over %d calls', $_->{label}, $_->{usd}, $_->{calls}) } @$billing) . '.'
            if @$billing;
        _write_notice($s, $msg . "\nAuto-restores when per-provider thrash limits are clear and OpenRouter day/week/month are under \$$or_caps->{day}/\$$or_caps->{week}/\$$or_caps->{month}.");
        $s->write_session_notice({ at => $t, at_pt => pt($t), action => 'trip', reasons => $d->{reasons},
            target => $target->{name}, text => $msg });
        $s->write_guard_model_switch(reason => 'overrun_trip', at => $t, from => ($cur->{provider} ? "$cur->{provider}/$cur->{default}" : ($cur->{default} || '')),
            model => { map { ($_ => $target->{$_}) } grep { defined $target->{$_} } @MODEL_KEYS })
            unless ($plan->{kind} || '') eq 'caps_paid_only';
        $s->notify_change($st, ($paused ? 'paused' : 'tripped'), $target->{name}, 'Hermes overrun guard TRIPPED',
            (@$billing ? "Billing: $billing->[0]{label}. " : '')
            . ($paused ? 'Hermes PAUSED. ' : "New sessions use $target->{name}. ")
            . 'Open sessions adopt this at their next prompt, unless you already ran /model after this switch. /model code to switch by hand. Details: ~/.hermes/overrun_notice.txt',
            (@$billing ? "$billing->[0]{provider}/$billing->[0]{model}" : undef));
        $s->log_line($msg . ($err ? " set_error=$err" : ''));
        my $ev = { at => $t, at_pt => pt($t), action => 'trip', instance => $s->instance_name, kind => $plan->{kind}, reasons => $d->{reasons},
                   from => $cur->{default}, to => $target->{name}, to_default => $target->{default},
                   paused => $paused, backup => $bak, billing => $billing,
                   aliases_blocked => [ sort keys %{ $aplan->{set} } ], fallback => $fdone, auxiliary => $xdone,
                   ($err ? (error => $err) : ()) };
        _append($s->{events_file}, $J->encode($ev));
        $ev->{ledger} = $s->ledger($ev);
        $d->{target} = $target->{name}; $d->{target_default} = $target->{default};
        $d->{paused} = $paused; $d->{backup} = $bak; $d->{kind} = $plan->{kind};
        $d->{aliases_blocked} = [ sort keys %{ $aplan->{set} } ];
        $d->{fallback} = $fdone;
    }
    elsif ($d->{action} eq 'restore') {
        my $cur  = $ctx{current_model};
        my $plan = build_restore_plan(%ctx, state => $st);
        my $dec  = $plan->{decision};
        my $want = $plan->{model} || {};
        my $bak  = $s->backup_config;
        my @errs;
        my $done = [];
        if ($dec->{restore_default}) { $done = eval { $s->set_model($want) } || []; push @errs, $@ if $@ }
        # Super Grok has allotment and the pre-trip default was the free placeholder: hand off
        # (supergrok_daily_guard switches within 5 min); coding aliases go to grok-build, never v4-pro.
        my $sg = $ctx{supergrok} || {};
        my $aliases = $plan->{aliases};
        if ($dec->{restore_default} && supergrok_available($sg) && ($want->{default} // '') =~ /:free\z|north-mini/) {
            $st->{hand_off_supergrok} = 1;
            $aliases->{$_} = alias_value(\%SUPERGROK) for grep { exists $aliases->{$_} } qw(code coder);
        }
        my $aliases_restored = eval { $s->set_aliases($aliases) } || []; push @errs, $@ if $@;
        my $fdone = eval { $s->write_fallback_providers($plan->{fallback}) } || []; push @errs, $@ if $@;
        my $xdone = eval { $s->set_auxiliary($plan->{auxiliary}) } || []; push @errs, $@ if $@;
        my $err = join ' ', @errs;
        my $msg  = sprintf('Hermes overrun guard RESTORED %s: windows clear; %s (tripped since %s). Backup: %s. Aliases restored: %s. Fallback: %s',
            pt($t),
            ($dec->{restore_default}
                ? "model back to " . ($want->{default} // '?')
                : "kept hand-set default " . ($cur->{default} // '?') . " (guard had set " . ($st->{target} // '?') . ")"),
            $st->{since_pt} // '?', $bak // 'FAILED',
            (@$aliases_restored ? join(', ', @$aliases_restored) : 'none'), join(' > ', @$fdone) || 'unchanged');
        $s->log_line($msg . ($err ? " set_error=$err" : ''));
        _write_notice($s, $msg);
        $s->write_session_notice({ at => $t, at_pt => pt($t), action => 'clear', text => $msg });
        $s->write_guard_model_switch(reason => 'overrun_restore', at => $t, from => ($st->{target} || ''),
            model => { map { ($_ => $want->{$_}) } grep { defined $want->{$_} } @MODEL_KEYS })
            if $dec->{restore_default} && $want->{default};
        $s->notify_change($st, 'normal', ($dec->{restore_default} ? $want->{default} : $cur->{default}),
            'Hermes overrun guard cleared', $msg);
        my $ev = { at => $t, at_pt => pt($t), action => 'restore', instance => $s->instance_name,
                   to => ($dec->{restore_default} ? $want->{default} : $cur->{default}),
                   preserved_manual => $dec->{restore_default} ? 0 : 1,
                   backup => $bak, tripped_since => $st->{since}, fallback => $fdone, auxiliary => $xdone,
                   ($err ? (error => $err) : ()) };
        _append($s->{events_file}, $J->encode($ev));
        $ev->{ledger} = $s->ledger($ev);
        delete $st->{paid_block_only};
        delete $st->{clear_streak};
        %$st = (%$st, tripped => 0, paused => 0, restored_at => $t, restored_pt => pt($t),
                restore_backup => $bak, restore_decision => $dec->{reason},
                instance => $s->instance_name, restored_by => $s->instance_name);
        delete @$st{qw(reasons target target_default set set_error aliases_set fallback_set auxiliary_set kind)};
        $d->{restored_to} = $ev->{to};
        $d->{preserved_manual} = $ev->{preserved_manual};
        $d->{fallback} = $fdone;
    }
    else {
        # none / hold: self-heal invalid ids, banned or paid entries that would bill v4-pro.
        my $sp = sanitize_plan(%ctx);
        if (%$sp) {
            my $bak = $s->backup_config;
            my @errs; my @did;
            if ($sp->{fallback}) {
                my $f = eval { $s->write_fallback_providers($sp->{fallback}) }; push @errs, $@ if $@;
                push @did, 'fallback=' . join(' > ', @{ $f || [] });
            }
            if ($sp->{auxiliary}) {
                my $x = eval { $s->set_auxiliary($sp->{auxiliary}) }; push @errs, $@ if $@;
                push @did, 'auxiliary=' . join(',', @{ $x || [] });
            }
            if (defined $sp->{model_default}) {
                eval { $s->config_set('model.default', $sp->{model_default}) }; push @errs, $@ if $@;
                push @did, "model.default=$sp->{model_default}";
            }
            my $err = join ' ', @errs;
            my $msg = sprintf('Hermes overrun guard SANITIZED %s: %s%s. Backup: %s',
                pt($t), join('; ', @did), ($sp->{fallback_why} ? ' (' . join(', ', @{ $sp->{fallback_why} }) . ')' : ''), $bak // 'FAILED');
            $s->log_line($msg . ($err ? " set_error=$err" : ''));
            _append($s->{events_file}, $J->encode({ at => $t, at_pt => pt($t), action => 'sanitize', instance => $s->instance_name, did => \@did,
                why => $sp->{fallback_why} || [], backup => $bak, ($err ? (error => $err) : ()) }));
            $d->{sanitized} = \@did;
        }
    }
    if ($d->{action} eq 'hold') {
        $st->{reasons} = $d->{reasons} if @{ $d->{reasons} };
    }
    if ($d->{action} eq 'none' || $d->{action} eq 'restore') {
        my $sh = eval { $s->shield_step($st, $t, $or, after_restore => ($d->{action} eq 'restore' ? 1 : 0)) };
        $d->{shield} = $sh if $sh;
        $d->{shield_error} = $@ if $@;
    }
    # Oct 15 2026: block OpenRouter grok every run (re-read config: trip/restore may have written).
    {
        my %c2 = (current_model => $s->current_model, aliases => $s->read_aliases,
                  current_fallback => $s->read_fallback_providers, auxiliary => $s->read_auxiliary,
                  delegation => $s->read_delegation, supergrok => $s->supergrok_state);
        my $bp = or_grok_block_plan(%c2);
        if (@{ $bp->{why} }) {
            my $bak = $s->backup_config; my @errs;
            eval { $s->set_model($bp->{model}) } if $bp->{model}; push @errs, $@ if $@;
            eval { $s->set_aliases($bp->{aliases}) } if $bp->{aliases}; push @errs, $@ if $@;
            eval { $s->write_fallback_providers($bp->{fallback}) } if $bp->{fallback}; push @errs, $@ if $@;
            eval { $s->set_auxiliary($bp->{auxiliary}) } if $bp->{auxiliary}; push @errs, $@ if $@;
            if ($bp->{delegation}) { for my $k (qw(provider model)) { eval { $s->config_set("delegation.$k", $bp->{delegation}{$k}) }; push @errs, $@ if $@ } }
            my $msg = sprintf('Hermes overrun guard BLOCKED OpenRouter grok %s: %s. Backup: %s', pt($t), join('; ', @{ $bp->{why} }), $bak // 'FAILED');
            $s->log_line($msg . (@errs ? ' set_error=' . join(' ', @errs) : ''));
            _append($s->{events_file}, $J->encode({ at => $t, at_pt => pt($t), action => 'or_grok_block', instance => $s->instance_name, why => $bp->{why}, backup => $bak }));
            $d->{or_grok_blocked} = $bp->{why};
        }
        # saved_* (restored later) must not carry OpenRouter grok either
        for my $a (keys %{ $st->{saved_aliases} || {} }) { $st->{saved_aliases}{$a} = fix_alias_value($st->{saved_aliases}{$a}, $c2{supergrok}) }
        if (ref $st->{saved_model} eq 'HASH' && is_or_grok($st->{saved_model}{provider}, $st->{saved_model}{default})) {
            my $r = or_grok_replacement($st->{saved_model}{default}, $c2{supergrok});
            $st->{saved_model} = { map { ($_ => $r->{$_}) } @MODEL_KEYS };
        }
    }
    # Oct 26: sessions running on a model that is not allowed (see session_offenders) -> gate + one alert per change
    {
        my $chain_txt = join(' > ', map { $_->{slug} } @{ $ctx{chain} || [] });
        my $gate = $s->write_gate($offs, $t, $chain_txt);
        $d->{gate} = $gate;
        my $key = join ',', map { "$_->{session}:$_->{provider}/$_->{model}" } @$offs;
        if (@$offs) {
            my $top = $offs->[0];
            my $title = 'Hermes session on a model that is not allowed';
            my $body = sprintf('%s: %s. Session %s. Its tool calls are blocked by the overrun gate; run /model code (Super Grok / chain: %s).',
                $top->{label}, $top->{reason}, substr($top->{session} // '?', 0, 22), $chain_txt || 'default');
            if ($s->notify_change($st, 'enforce', $key, $title, $body)) {
                my $ev = { at => $t, at_pt => pt($t), action => 'enforce', instance => $s->instance_name, sessions => [ map { { %$_ } } @$offs ],
                           billing => billing_summary($recent, 3), chain => $chain_txt };
                _append($s->{events_file}, $J->encode($ev));
                $ev->{ledger} = $s->ledger($ev);
                $s->log_line("ENFORCE $body");
            }
            # Todo #2759: actually move the session, don't just alert and leave it blocked.
            # %pol uses the already-eval'd $sg_unavail. A die there must not abort run.
            my $have_move = eval { require Comserv::Util::AI::GuardAutoMove; 1 };
            if ($@ || !$have_move) {
                my $err = $@ || 'GuardAutoMove require returned false';
                $s->log_line("ENFORCE_MOVE require failed: $err");
                eval { require Comserv::Util::Logging; Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'run', "GuardAutoMove require failed: $err") };
            }
            else {
                my $mv = eval {
                    my %pol = (
                        tripped            => (($st->{tripped} && !$shielded) || ($d->{action} // '') eq 'trip') ? 1 : 0,
                        allowed_paid       => $ctx{allowed_paid} || {},
                        xai_direct_cap_day => (($ctx{channel_caps} || {})->{xai_direct} || {})->{day},
                        or_over            => (grep { /^OpenRouter .* over / } @{ $d->{reasons} || [] }) ? 1 : 0,
                        sg_unavailable     => $sg_unavail,
                        trial_stopped      => $s->{trial_stopped} || {},
                        trial_active       => $s->{trial_active} || {},
                    );
                    Comserv::Util::AI::GuardAutoMove->enforce_move(
                        $s,
                        state     => $st,
                        offenders => $offs,
                        ctx       => \%ctx,
                        pol       => \%pol,
                        now       => $t,
                    );
                };
                if ($@) {
                    my $err = $@;
                    $s->log_line("ENFORCE_MOVE failed: $err");
                    eval { require Comserv::Util::Logging; Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__, 'run', "ENFORCE_MOVE failed: $err") };
                }
                elsif ($mv) {
                    $d->{enforce_move} = $mv;
                }
            }
        } elsif (ref $st->{last_notified} eq 'HASH' && ($st->{last_notified}{mode} // '') eq 'enforce') {
            # offenders gone: re-arm so a new offender alerts again (no desktop popup for the all-clear)
            $st->{last_notified} = { mode => 'enforce_clear', model => '', key => 'enforce_clear', at => $t, at_pt => pt($t), title => 'enforce cleared' };
        }
    }
    # Oct 29 2026 (Shanta 10:51 AM PT): tell her when a session falls back mid-session (grok -> luna -> north), and which branch.
    { my $fb = eval { $s->fallback_notices }; $d->{fallback_notices} = $fb if $fb && @$fb; $d->{fallback_error} = $@ if $@; }
    # published for ~/.hermes/scripts/supergrok_daily_guard.py: may the chain's paid step be used right now?
    @$st{qw(paid_ok paid_ok_at)} = ($ctx{paid_ok} ? 1 : 0, $t);
    # cash snapshot for the Super Grok daily guard (numbers only): why the paid step has / has no room, and the
    # x.ai direct and OpenRouter spend against their channel caps
    {
        my $ccaps = $ctx{channel_caps} || {};
        my @why = paid_room_why($or, $ccaps->{openrouter} || shared_or_caps(), $d->{reasons});
        $st->{cash} = {
            at => $t,
            openrouter => { ok => ($or->{ok} ? 1 : 0), day_usd => $or->{day_usd}, week_usd => $or->{week_usd}, month_usd => $or->{month_usd},
                            caps => $ccaps->{openrouter} || shared_or_caps() },
            xai_direct => { usd => $xai_live->{usd} // 0, caps => $ccaps->{xai_direct} || { day => 0, week => 0, month => 0 } },
            paid_why   => \@why,
        };
    }
    $s->write_state($st);
    $d->{state} = $st;
    return $d;
}

# Gate file read by ~/.hermes/scripts/overrun_gate_hook.py (a Hermes pre_tool_call hook): tool calls from a
# listed session are blocked with a message until the session is moved with /model. Written only when it changes.
# ---------------------------------------------------------------------------------------------------------------------------
# Oct 29 2026 (Shanta 10:51 AM PT: "add the messages that also will tell us which branch is making the switch").
# Hermes falls back INSIDE a session when a provider refuses a call; agent.log (UTC) shows e.g.
#   2026-10-29 17:31:46,395 WARNING [local-c3dfb011...] agent.chat_completion_helpers: Profile default: grok-4.7 via xai-oauth
#   refused for billing/credits — using fallback openai/gpt-5.6-luna via openrouter. ...
# Each run reads agent.log from the last offset (overrun_fallback_seen.json), and for every session whose model changed by
# fallback raises ONE desktop notice + ONE overrun_guard.log line (instance-prefixed): PT time, short session id, from -> to,
# reason, and the session's branch/worktree + port. Repeats for the same session stay silent until its model changes again.
our $FALLBACK_MAX_AGE_S = 3600;   # ignore older events (first run, log rotation)
our $NORTH_RE = qr/north-mini/i;
our $FALLBACK_MAX_PER_RUN = 3;        # Code Guard: at most 3 notices per run, the rest rolled into one summary line
our $FALLBACK_SESSION_GAP_S = 600;    # Code Guard: at most one notice per session every 10 minutes
our $NORTH_WARNING = 'north took over mid-task; it may lose the thread, so consider /model luna or a handoff summary';

sub parse_fallback_line {
    my ($line) = @_;
    return unless defined $line && $line =~ /refused for .* using fallback /;
    my ($y, $mo, $dd, $hh, $mi, $ss) = $line =~ /^(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)/ or return;
    my ($sess) = $line =~ /\[([^\]\s]+)\]/;
    my ($from, $fprov, $reason, $to, $tprov) =
        $line =~ /(\S+) via (\S+) refused for (.+?)\s+(?:\x{2014}|\xe2\x80\x94|--?)\s+using fallback (\S+?) via ([\w-]+(?:\.[\w-]+)*)/ or return;
    $from =~ s/^Profile\s+\S+:\s*//;
    return { at => timegm($ss, $mi, $hh, $dd, $mo - 1, $y), session => $sess // '?', from => $from, from_provider => $fprov,
             reason => clean_reason($reason), to => $to, to_provider => $tprov };
}

# Code Guard: the reason is free text from a provider error; mask anything key/token-like and keep it to 120 characters.
sub clean_reason {
    my $r = shift // '';
    $r =~ s/\b(?:sk|pk|rk|xai|or)-[A-Za-z0-9_\-]{6,}/***/gi;
    $r =~ s/\b(Bearer|token|key|api[_-]?key|secret)(\s*[:=]?\s*)\S+/$1$2***/gi;
    $r =~ s/[A-Za-z0-9_\-+\/=]{24,}/***/g;
    $r = substr($r, 0, 117) . '...' if length $r > 120;
    return $r;
}

sub short_session { my $id = shift // '?'; $id =~ s/^local-//; return substr($id, 0, 8) }

# Where does the session live?  cwd from Hermes's state.db (sessions.cwd; git_branch when Hermes filled it), then git branch
# of that cwd; port = the comserv_server.pl whose working tree has the same git top-level.
sub session_cwd {
    my ($s, $sid) = @_;
    return $s->{session_cwd_cb}->($sid) if $s->{session_cwd_cb};
    return unless -f $s->{state_db};
    my $r = eval {
        require DBI;
        my $dbh = DBI->connect("dbi:SQLite:dbname=$s->{state_db}", '', '', { RaiseError => 1, PrintError => 0, sqlite_open_flags => 1 });
        $dbh->sqlite_busy_timeout(200);
        # exact id, or session_key ending in ':<id>' (no LIKE, so % and _ in ids are literal)
        my $row = $dbh->selectrow_hashref('SELECT cwd, git_branch FROM sessions WHERE id = ? OR substr(session_key, -length(?)) = ? LIMIT 1',
                                          undef, $sid, ":$sid", ":$sid");
        $dbh->disconnect; $row };
    return $r ? ($r->{cwd}, $r->{git_branch}) : ();
}
sub _git_out { my ($dir, @a) = @_; return unless defined $dir && -d $dir; open my $ph, '-|', 'git', '-c', 'core.fsmonitor=false', '-C', $dir, @a or return;
               my $o = <$ph>; close $ph; chomp $o if defined $o; return (defined $o && length $o) ? $o : undef }
sub server_ports {
    my $s = shift;
    return $s->{server_ports} if $s->{server_ports};
    my %top;
    for my $pd (glob '/proc/[0-9]*') {
        open my $fh, '<', "$pd/cmdline" or next; my $c = do { local $/; <$fh> }; close $fh;
        next unless defined $c && $c =~ /comserv_server\.pl/;
        my @a = split /\0/, $c; my ($port) = (join(' ', @a) =~ /(?:-p\s*|--port[= ])(\d+)/);
        my $cwd = readlink "$pd/cwd" or next;
        my $t = _git_out($cwd, 'rev-parse', '--show-toplevel') // $cwd;
        $top{$t} = $port // 3001;
    }
    return $s->{server_ports} = \%top;
}
sub session_location {
    my ($s, $sid) = @_;
    my ($cwd, $branch) = $s->session_cwd($sid);
    return { branch => 'branch unknown', port => undef, cwd => undef } unless defined $cwd && length $cwd;
    $branch = undef if defined $branch && !length $branch;
    $branch //= ($s->{branch_cb} ? $s->{branch_cb}->($cwd) : _git_out($cwd, 'branch', '--show-current'));
    my $top = $s->{toplevel_cb} ? $s->{toplevel_cb}->($cwd) : (_git_out($cwd, 'rev-parse', '--show-toplevel') // $cwd);
    my ($wt) = $cwd =~ m{/worktrees/([^/]+)};
    return { branch => $branch // 'branch unknown', worktree => $wt, port => $s->server_ports->{$top}, cwd => $cwd };
}

sub fallback_notices {
    my ($s) = @_;
    my $f = $s->{agent_log};
    my @st = stat $f or return [];
    my $seen = eval { open my $fh, '<', $s->{fallback_seen_file} or die; local $/; $J->decode(<$fh>) } || {};
    my $off = $seen->{offset} // 0;
    $off = 0 if ($seen->{inode} // -1) != $st[1] || $off > $st[7];   # rotated or truncated
    open my $lf, '<', $f or return [];
    seek $lf, $off, 0;
    my $now = $s->_now; my (@out, @rolled);
    my $sess = ref $seen->{sessions} eq 'HASH' ? $seen->{sessions} : {};
    my $end = $off;
    while (defined(my $line = <$lf>)) {
        last unless $line =~ /\n\z/;     # partial last line (Hermes still writing): leave it for the next run
        $end = tell $lf;
        my $e = parse_fallback_line($line) or next;
        next if $now - $e->{at} > $FALLBACK_MAX_AGE_S;
        my $prev = $sess->{ $e->{session} } || {};
        next if ($prev->{to} // '') eq $e->{to};               # same session, model unchanged: stay silent
        my $from = $e->{from};
        $from = $prev->{to} if $prev->{to} && $from ne $prev->{to};   # it was really on the earlier fallback (luna -> north)
        my $loc = $s->session_location($e->{session});
        my $where = ($loc->{branch} // 'branch unknown') . ($loc->{worktree} && $loc->{worktree} ne ($loc->{branch} // '') ? " (worktree $loc->{worktree})" : '')
                  . ' ' . (defined $loc->{port} ? ":$loc->{port}" : 'port unknown');
        my $warn = ($from =~ /grok/i && $e->{to} =~ $NORTH_RE) ? " WARNING: $NORTH_WARNING." : '';
        my $msg = sprintf('FALLBACK %s session %s: %s -> %s (%s), reason %s; session on %s.%s',
            pt($e->{at}), short_session($e->{session}), $from, $e->{to}, $e->{to_provider}, $e->{reason}, $where, $warn);
        my $rec = { %$e, from => $from, location => $loc, where => $where, text => $msg };
        my $recent = $prev->{notified_at} && $now - $prev->{notified_at} < $FALLBACK_SESSION_GAP_S;
        if ($recent || @out >= $FALLBACK_MAX_PER_RUN) {
            push @rolled, $rec;
            $sess->{ $e->{session} } = { %$prev, to => $e->{to}, at => $e->{at} };
            next;
        }
        unless ($s->{dry_run}) {
            $s->log_line($msg);
            $s->desktop_notify($s->instance . " Hermes fell back: $from -> $e->{to}",
                sprintf('%s session %s on %s: %s -> %s, reason %s.%s', pt($e->{at}), short_session($e->{session}), $where, $from, $e->{to}, $e->{reason}, $warn));
        }
        $sess->{ $e->{session} } = { to => $e->{to}, at => $e->{at}, notified_at => $now };
        push @out, $rec;
    }
    close $lf;
    if (@rolled) {
        my $sum = sprintf('FALLBACK summary %s: %d more fallback(s) not shown (limit %d per run, 1 per session per %d min): %s',
            pt($now), scalar @rolled, $FALLBACK_MAX_PER_RUN, $FALLBACK_SESSION_GAP_S / 60,
            join('; ', map { sprintf('%s %s -> %s on %s', short_session($_->{session}), $_->{from}, $_->{to}, $_->{where}) } @rolled));
        unless ($s->{dry_run}) {
            $s->log_line($sum);
            $s->desktop_notify($s->instance . ' Hermes fell back: ' . scalar(@rolled) . ' more', $sum);
        }
        push @out, { summary => 1, count => scalar @rolled, text => $sum, rolled => \@rolled };
    }
    for my $k (keys %$sess) { delete $sess->{$k} if $now - ($sess->{$k}{at} // 0) > 7 * 86400 }
    eval { _atomic_write($s->{fallback_seen_file}, $J->encode({ inode => $st[1], offset => $end, sessions => $sess })) } unless $s->{dry_run};
    push @{ $s->{fallback_notified} }, @out;
    return \@out;
}

sub write_gate {
    my ($s, $offs, $t, $chain_txt) = @_;
    my $f = "$s->{hermes_home}/overrun_gate.json";
    my $want = { active => (@$offs ? 1 : 0),
                 sessions => [ map { { session => $_->{session}, provider => $_->{provider}, model => $_->{model}, reason => $_->{reason}, label => $_->{label} } } @$offs ],
                 message => 'Overrun guard: this session is on ' . (@$offs ? $offs->[0]{label} . ' (' . $offs->[0]{reason} . ')' : 'a model that is not allowed')
                          . '. Run /model code to move it (chain: ' . ($chain_txt || 'default') . ').' };
    my $new = $J->encode($want);
    my $old = '';
    if (-f $f && open(my $oh, '<', $f)) { local $/; $old = <$oh> // ''; close $oh }
    my $old_at = eval { $J->decode($old)->{at} } // 0;
    my $old_cmp = eval { $J->encode(do { my $o = $J->decode($old); delete $o->{at}; delete $o->{at_pt}; $o }) } // '';
    # an active gate is re-stamped hourly so the hook (which ignores gates older than 6 h) keeps enforcing
    return 'unchanged' if $old_cmp eq $new && !(@$offs && $t - $old_at > 3600);
    return 'none' if !@$offs && (!-f $f);
    my $out = { %$want, at => $t, at_pt => pt($t) };
    my $tmp = "$f.tmp";
    open my $fh, '>', $tmp or return 'error';
    print $fh $J->encode($out); close $fh;
    rename $tmp, $f or return 'error';
    return @$offs ? 'written' : 'cleared';
}

sub _write_notice { my ($s, $m) = @_; open my $fh, '>', $s->{notice_file} or return; print $fh $s->instance . " $m\n"; close $fh }

# For banner: read-only status.

sub read_session_notice {
    my ($s) = @_;
    require JSON::PP;
    $s = $s->new unless ref $s;
    my $path = $s->{session_notice};
    return {} unless $path && -f $path;
    open my $fh, '<', $path or return {};
    local $/; my $raw = <$fh>; close $fh;
    my $j = eval { JSON::PP->new->utf8->decode($raw) };
    return ref $j eq 'HASH' ? $j : {};
}

sub status {
    my ($class_or_self, %a) = @_;
    my $s = ref $class_or_self ? $class_or_self : $class_or_self->new(%a);
    my $st = $s->read_state;
    return { tripped => 0, checked => 0 } unless %$st;
    my $stale = $st->{last_check} ? ($s->_now - $st->{last_check} > 1200 ? 1 : 0) : 1;
    my $sn = $s->read_session_notice;
    my $handoff_banner = '';
    if ($sn && ($sn->{action} || '') eq 'supergrok_handoff' && $sn->{at}
        && ($s->_now - $sn->{at}) < 6 * 3600) {
        $handoff_banner = $sn->{text} || sprintf(
            'Super Grok handoff (%s) — Hermes → %s. Open sessions switch at their next prompt, unless you already ran /model after this switch.',
            $sn->{reason} // 'handoff', $sn->{to} // 'grok-build-0.1');
    }
    return {
        tripped => $st->{tripped} ? 1 : 0, paused => $st->{paused} ? 1 : 0,
        since_pt => $st->{since_pt}, reasons => $st->{reasons} || [], target => $st->{target},
        backup => $st->{backup}, last_check_pt => $st->{last_check_pt}, stale => $stale,
        last_reasons => $st->{last_reasons} || [], last_thrash => $st->{last_thrash},
        openrouter => $st->{last_openrouter}, caps => $st->{caps}, restored_pt => $st->{restored_pt},
        checked => 1,
        session_notice => $sn,
        handoff_banner => $handoff_banner,
        hand_off_supergrok => $st->{hand_off_supergrok} ? 1 : 0,
    };
}

sub banner {
    my ($st) = @_;
    return '' unless $st && $st->{tripped};
    return sprintf('Hermes overrun guard %s since %s: %s -> %s. Open sessions adopt this at their next prompt, unless you already ran /model after this switch. /model code to switch by hand. Auto-restores when clear.',
        $st->{paused} ? 'PAUSED Hermes' : 'tripped', $st->{since_pt} // '?',
        join('; ', @{ $st->{reasons} || [] }), $st->{target} // '?');
}

1;
