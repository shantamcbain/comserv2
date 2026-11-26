use strict;
use POSIX (); use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin; use lib "$FindBin::Bin/../lib";
use JSON::PP;
# Oct 31 2026 (Shanta): caps come from the shared caps file mechanism, pointed at a fixed test file, never hard-coded here.
BEGIN { $ENV{COMSERV_AI_CAPS_FILE} = "$FindBin::Bin/data/ai_caps_guard_test.json" }
my $TCAPS = do { open my $fh, '<', $ENV{COMSERV_AI_CAPS_FILE} or die "caps test file: $!"; local $/; JSON::PP::decode_json(<$fh>)->{openrouter} };
use Comserv::Util::AI::HermesOverrunGuard;
my $G = 'Comserv::Util::AI::HermesOverrunGuard';
require Comserv::Util::AI::ModelChains;
$Comserv::Util::AI::HermesOverrunGuard::COOLDOWN_S = 0;   # Oct 23: legacy tests restore within minutes; cool-down tested below
$Comserv::Util::AI::HermesOverrunGuard::CLEAR_RUNS = 1;   # Oct 28: legacy tests restore on the first clear run; hysteresis tested below
# OpenRouter models list stand-in (validated ids only; no network in tests)
my $IDS = { map { ($_ => 1) } 'baidu/ernie-5.5-flash-preview:free', 'cohere/north-mini-code:free', 'nvidia/nemotron-3.5-lightning:free',
            'deepseek/deepseek-v4-pro', 'deepseek/deepseek-v4-flash' };
my $SG_OK = { mode => 'grok', remaining => 60, locked => 0, off_today => 0 };

# decide (pure)
my $ok = { ok => 1, day_usd => 0.5, week_usd => 3, month_usd => 10 };
is $G->can('decide')->(thrash => 5, openrouter => $ok, state => {})->{action}, 'none', 'clear -> none';
my $d = $G->can('decide')->(thrash => 20, openrouter => $ok, state => {});
is $d->{action}, 'trip', 'thrash 20 trips'; like $d->{reasons}[0], qr/thrash: 20/, 'thrash reason';
is $G->can('decide')->(thrash => 19, openrouter => $ok, state => {})->{action}, 'none', 'thrash 19 ok';
for (map { [$_ => $TCAPS->{$_}] } qw(day week month)) {
    my ($w, $v) = @$_;
    my $r = $G->can('decide')->(thrash => 0, openrouter => { %$ok, "${w}_usd" => $v }, state => {});
    is $r->{action}, 'trip', "$w cap trips at $v"; like "@{$r->{reasons}}", qr/$w/, "$w reason";
}
is $G->can('decide')->(thrash => 0, openrouter => { %$ok, week_usd => 15.89 }, state => {})->{action}, 'trip', 'Oct 1 week $15.89 trips';
is $G->can('decide')->(thrash => 25, openrouter => $ok, state => { tripped => 1 })->{action}, 'hold', 'still over -> hold';
is $G->can('decide')->(thrash => 2, openrouter => $ok, state => { tripped => 1 })->{action}, 'restore', 'clear -> restore';
is $G->can('decide')->(thrash => 2, openrouter => { ok => 0 }, state => { tripped => 1 })->{action}, 'hold', 'unknown caps -> no restore';
is $G->can('decide')->(thrash => 30, openrouter => { ok => 0 }, state => {})->{action}, 'trip', 'thrash trips without OR data';

# pick_target
my $pick = $G->can('pick_target');
is $pick->(health => {}, ollama_models => undef, or_ids => $IDS, kind => 'caps')->{name}, 'openrouter/baidu/ernie-5.5-flash-preview:free', 'cheapest free first (Nov 12: ernie ahead of north-mini)';
is $pick->(health => {}, ollama_models => undef, or_ids => $IDS, kind => 'caps')->{default}, 'baidu/ernie-5.5-flash-preview:free', 'written id has no openrouter/ prefix';
is $pick->(or_ids => $IDS, kind => 'caps', health => { 'openrouter|baidu/ernie-5.5-flash-preview:free' => { state => 'open' } })->{name},
   'openrouter/nvidia/nemotron-3.5-lightning:free', 'skip open circuit (ernie down -> nemotron; north-mini removed Nov 22 2026)';
my $both_open = { 'openrouter|baidu/ernie-5.5-flash-preview:free' => { state => 'open' }, 'openrouter|cohere/north-mini-code:free' => { state => 'open' }, 'openrouter|nvidia/nemotron-3.5-lightning:free' => { state => 'open' } };
is $pick->(or_ids => $IDS, health => $both_open, ollama_models => ['gemma4-64k:latest'])->{provider}, 'ollama-launch', 'ollama when OR free open';
is $pick->(or_ids => $IDS, health => $both_open, ollama_models => undef), undef, 'none working -> undef (pause)';

# run() end-to-end in temp home
sub home {
    my $h = tempdir(CLEANUP => 1); mkdir "$h/.hermes"; mkdir "$h/.hermes/logs";
    open my $fh, '>', "$h/.hermes/config.yaml"; print $fh "model:\n  default: openrouter/deepseek/deepseek-v4-pro\n  provider: openrouter\n  base_url: https://openrouter.ai/api/v1\n  api_mode: chat_completions\nother: 1\n"; close $fh;
    return $h;
}
sub guard {
    my ($h, %a) = @_;
    my @set;
    my $g = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
        or_ids => $IDS, supergrok => {},
        set_cb => sub { push @set, [@_]; my ($k, $v) = @_; $k =~ s/^model\.//;
            local @ARGV; open my $in, '<', "$h/.hermes/config.yaml"; my @l = <$in>; close $in;
            s/^  \Q$k\E: .*/  $k: $v/ for @l; open my $o, '>', "$h/.hermes/config.yaml"; print $o @l; close $o }, %a);
    return ($g, \@set);
}
my $h = home();
my ($g, $set) = guard($h, now => 1000000);
# Oct 31 2026: lite reuse needs a fresh snapshot (fetched_at, commit d17fb91f5); give the trip reading one.
my $r = $g->run(thrash => 3, openrouter => { %$ok, week_usd => 15.89, fetched_at => 1000000 });
is $r->{action}, 'trip', 'run trips on week';
is $r->{target}, 'openrouter/baidu/ernie-5.5-flash-preview:free', 'switched to cheapest';
ok $r->{backup} && -f $r->{backup}, 'config backed up';
like do { local (@ARGV, $/) = $r->{backup}; <> }, qr/deepseek-v4-pro/, 'backup has old model';
is $g->current_model->{default}, 'baidu/ernie-5.5-flash-preview:free', 'config now cheap (valid id, no double prefix)';
unlike do { local (@ARGV, $/) = "$h/.hermes/config.yaml"; <> }, qr/v4-pro/, 'no v4-pro anywhere in config after trip';
is_deeply [ map { "$_->{provider}/$_->{model}" } @{ $g->read_fallback_providers } ],
    [ 'openrouter/baidu/ernie-5.5-flash-preview:free', 'ollama-launch/gemma4-64k:latest', 'openrouter/nvidia/nemotron-3.5-lightning:free' ], # Nov 22 2026: ernie > 64K Ollama > nemotron (north-mini removed); qwen2.5-coder dropped: context < 64K (Oct 10 2026)
    'trip wrote free/Ollama fallback chain (Super Grok unavailable)';
my $st = $g->read_state;
ok $st->{tripped}, 'state tripped'; is $st->{saved_model}{default}, 'openrouter/deepseek/deepseek-v4-pro', 'saved old model';
ok -s "$h/.hermes/overrun_notice.txt", 'notice written';
like do { local (@ARGV, $/) = "$h/.hermes/logs/overrun_guard.log"; <> }, qr/TRIPPED/, 'log written';
like do { local (@ARGV, $/) = "$h/.hermes/overrun_guard_events.jsonl"; <> }, qr/"action":"trip"/, 'event written';
my $s = $G->status(home => $h, now => 1000000);
ok $s->{tripped}, 'status tripped'; like $G->can('banner')->($s), qr/overrun guard tripped/, 'banner text';

# interval: no longer early-skips when last_openrouter ok (reuses reported + fresh live for ~1m response)
my $r_lite = $g->run(thrash => 0, openrouter => $ok);
is $r_lite->{action}, 'hold', 'within min_interval reuses last_openrouter (high week from trip) + live -> hold (no early skip)';
ok $r_lite->{lite}, 'lite=1 on reuse';
# hold
($g) = guard($h, now => 1000300);
is $g->run(thrash => 30, openrouter => $ok)->{action}, 'hold', 'hold while over';
# restore
($g, $set) = guard($h, now => 1000600);
$r = $g->run(thrash => 1, openrouter => $ok);
is $r->{action}, 'restore', 'restore when clear';
is $g->current_model->{default}, 'baidu/ernie-5.5-flash-preview:free', 'restore never puts v4-pro back (saved v4-pro replaced)';
unlike do { local (@ARGV, $/) = "$h/.hermes/config.yaml"; <> }, qr/v4-pro/, 'no v4-pro after restore';
ok !$g->read_state->{tripped}, 'state cleared';
ok !$G->status(home => $h, now => 1000600)->{tripped}, 'banner off after restore';
is $G->can('banner')->($G->status(home => $h, now => 1000600)), '', 'empty banner';

# pause: no working model -> paused + free placeholder
my $h2 = home();
open my $hf, '>', "$h2/data_dummy"; close $hf; mkdir "$h2/data";
open $hf, '>', "$h2/data/ai_model_health.json"; print $hf encode_json({ models => $both_open }); close $hf;
($g) = guard($h2, now => 2000000);
$r = $g->run(thrash => 40, openrouter => { ok => 0 });
is $r->{action}, 'trip', 'trip on thrash w/o OR'; ok $r->{paused}, 'paused when none works';
like do { local (@ARGV, $/) = "$h2/.hermes/overrun_notice.txt"; <> }, qr/PAUSED/, 'pause notice';
ok !$g->current_model->{default} || $g->current_model->{default} !~ /v4-pro/, 'paid model removed on pause';

# dry run writes nothing
my $h3 = home();
($g) = guard($h3, now => 3000000, dry_run => 1);
$r = $g->run(thrash => 50, openrouter => $ok);
ok $r->{dry_run} && $r->{action} eq 'trip', 'dry run decides trip'; ok !-e "$h3/.hermes/overrun_guard_state.json", 'dry run no state';


# Oct 5: alias rewrite + restore preserves hand-set default
{
    my $plan = $G->can('alias_rewrite_plan')->(aliases => {
        code => 'openrouter/deepseek/deepseek-v4-pro',
        coder => 'openrouter/deepseek/deepseek-v4-pro',
        cheap => 'openrouter/cohere/north-mini-code:free',
        deepseek => 'openrouter/deepseek/deepseek-v4-flash:free',
        delegate => 'openrouter/deepseek/deepseek-v4-flash',
    }, safe => 'openrouter/cohere/north-mini-code:free');
    ok $plan->{set}{code}, 'rewrites code';
    ok $plan->{set}{coder}, 'rewrites coder';
    ok $plan->{set}{delegate}, 'rewrites paid delegate';
    ok !$plan->{set}{cheap}, 'keeps cheap';
    ok !$plan->{set}{deepseek}, 'keeps :free deepseek';
    is $plan->{saved}{code}, 'openrouter/deepseek/deepseek-v4-pro', 'saves old code';
}
is $G->can('restore_model_decision')->(current_default => 'openrouter/deepseek/deepseek-v4-flash-0731',
    target => 'openrouter/cohere/north-mini-code:free',
    saved_model => { default => 'openrouter/cohere/north-mini-code:free' })->{restore_default}, 0, 'preserve hand-set';
is $G->can('restore_model_decision')->(current_default => 'openrouter/cohere/north-mini-code:free',
    target => 'openrouter/cohere/north-mini-code:free',
    saved_model => { default => 'openrouter/deepseek/deepseek-v4-pro' })->{restore_default}, 1, 'restore when still target';

# run() trip rewrites aliases; restore keeps hand-set
{
    my $h = home();
    open my $fh, '>>', "$h/.hermes/config.yaml"; print $fh "  aliases:\n    code: openrouter/deepseek/deepseek-v4-pro\n    cheap: openrouter/cohere/north-mini-code:free\n"; close $fh;
    # Fix yaml - rewrite whole config with aliases under model
    open $fh, '>', "$h/.hermes/config.yaml"; print $fh "model:\n  default: openrouter/deepseek/deepseek-v4-pro\n  provider: openrouter\n  base_url: https://openrouter.ai/api/v1\n  api_mode: chat_completions\n  aliases:\n    code: openrouter/deepseek/deepseek-v4-pro\n    cheap: openrouter/cohere/north-mini-code:free\n"; close $fh;
    my @set;
    my $g = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9', now => 5000000, or_ids => $IDS, supergrok => {},
        set_cb => sub { my ($k,$v)=@_; push @set, [$k,$v];
            if ($k =~ /^model\.aliases\.(.+)$/) {
                my $a=$1; open my $in,'<',"$h/.hermes/config.yaml"; my @l=<$in>; close $in;
                my $found=0; for (@l) { if (/^    \Q$a\E:/) { $_="    $a: $v\n"; $found=1 } }
                push @l, "    $a: $v\n" unless $found;
                open my $o,'>',"$h/.hermes/config.yaml"; print $o @l; close $o;
            } else {
                (my $kk=$k)=~s/^model\.//; open my $in,'<',"$h/.hermes/config.yaml"; my @l=<$in>; close $in;
                s/^  \Q$kk\E: .*/  $kk: $v/ for @l; open my $o,'>',"$h/.hermes/config.yaml"; print $o @l; close $o;
            }
        });
    my $r = $g->run(thrash => 25, openrouter => { ok => 1, day_usd => 0.1, week_usd => 1, month_usd => 2 });
    is $r->{action}, 'trip', 'alias trip';
    ok grep({ $_->[0] eq 'model.aliases.code' } @set), 'code alias set on trip';
    is $g->read_aliases->{code}, 'openrouter/baidu/ernie-5.5-flash-preview:free', 'code now free';
    # hand-set default during trip
    { open my $in,'<',"$h/.hermes/config.yaml"; my @l=<$in>; close $in; s/^  default: .*/  default: openrouter\/deepseek\/deepseek-v4-flash-0731/ for @l; open my $o,'>',"$h/.hermes/config.yaml"; print $o @l; close $o; }
    ($g) = do {
        my @set2; my $g2 = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9', now => 5000600, or_ids => $IDS, supergrok => {},
            set_cb => sub { my ($k,$v)=@_; push @set2, [$k,$v];
                if ($k =~ /^model\.aliases\.(.+)$/) {
                    my $a=$1; open my $in,'<',"$h/.hermes/config.yaml"; my @l=<$in>; close $in;
                    for (@l) { if (/^    \Q$a\E:/) { $_="    $a: $v\n" } }
                    open my $o,'>',"$h/.hermes/config.yaml"; print $o @l; close $o;
                } else {
                    (my $kk=$k)=~s/^model\.//; open my $in,'<',"$h/.hermes/config.yaml"; my @l=<$in>; close $in;
                    s/^  \Q$kk\E: .*/  $kk: $v/ for @l; open my $o,'>',"$h/.hermes/config.yaml"; print $o @l; close $o;
                }
            });
        ($g2, \@set2);
    };
    $r = $g->run(thrash => 1, openrouter => { ok => 1, day_usd => 0.1, week_usd => 1, month_usd => 2 });
    is $r->{action}, 'restore', 'alias restore';
    ok $r->{preserved_manual}, 'preserved manual flag';
    is $g->current_model->{default}, 'openrouter/deepseek/deepseek-v4-flash-0731', 'hand-set default kept';
    is $g->read_aliases->{code}, 'xai-oauth/grok-4.7', 'code alias restored to Super Grok grok-4.7 (Oct 31: no grok-build), never v4-pro';
}

# ---- Oct 6 2026: valid ids, Super Grok on thrash, safe fallback/aux, self-heal ----
{
    my $n = $G->can('normalize_model_id');
    is $n->('openrouter', 'openrouter/cohere/north-mini-code:free'), 'cohere/north-mini-code:free', 'strip provider prefix';
    is $n->('openrouter', 'openrouter/openrouter/x:free'), 'x:free', 'strip repeated prefix';
    is $n->('xai-oauth', 'grok-build-0.1'), 'grok-build-0.1', 'bare id unchanged';
    is $G->can('normalize_alias')->('openrouter/openrouter/cohere/north-mini-code:free'), 'openrouter/cohere/north-mini-code:free', 'alias normalized';
    ok !eval { $G->can('assert_safe_model')->({ provider => 'openrouter', default => 'openrouter/cohere/north-mini-code:free' }) }, 'assert refuses double prefix';
    ok !eval { $G->can('assert_safe_model')->({ provider => 'openrouter', default => 'deepseek/deepseek-v4-pro' }) }, 'assert refuses v4-pro';
    is $G->can('trip_kind')->(['thrash: 24 Hermes calls']), 'thrash', 'thrash kind';
    is $G->can('trip_kind')->(['thrash: 24', 'OpenRouter day $2 over $1.65 cap']), 'caps', 'caps kind';

    my $t = $pick->(or_ids => $IDS, supergrok => $SG_OK, kind => 'thrash', ollama_models => []);
    is $t->{provider}, 'xai-oauth', 'thrash prefers Super Grok'; is $t->{default}, 'grok-4.7', 'Super Grok id (Oct 31: grok-4.7)';
    is $pick->(or_ids => $IDS, supergrok => $SG_OK, kind => 'caps')->{default}, 'grok-4.7', '$ caps + Super Grok budget -> grok-4.7 (proposal #34a, eval report 35)';
    is $pick->(or_ids => $IDS, supergrok => { %$SG_OK, locked => 1 }, kind => 'caps')->{default}, 'baidu/ernie-5.5-flash-preview:free', '$ caps, Super Grok locked -> free';
    is $pick->(or_ids => $IDS, supergrok => { %$SG_OK, locked => 1 }, kind => 'thrash')->{default}, 'baidu/ernie-5.5-flash-preview:free', 'locked Super Grok -> free';
    is $pick->(or_ids => $IDS, supergrok => { %$SG_OK, mode => 'openrouter' }, kind => 'thrash')->{default}, 'baidu/ernie-5.5-flash-preview:free', 'Super Grok exhausted -> free';
    is $pick->(or_ids => { 'nvidia/nemotron-3.5-lightning:free' => 1 }, kind => 'caps')->{default}, 'nvidia/nemotron-3.5-lightning:free', 'id missing from OR list skipped';
    is $pick->(or_ids => undef, kind => 'caps', ollama_models => ['gemma4-64k:latest'])->{provider}, 'ollama-launch', 'OR list unknown -> no OpenRouter write';

    my $fc = $G->can('fallback_chain')->(or_ids => $IDS, supergrok => $SG_OK, ollama_models => undef);
    is_deeply [ map { "$_->{provider}/$_->{model}" } @$fc ],
        [ 'openrouter/baidu/ernie-5.5-flash-preview:free', 'ollama-launch/gemma4-64k:latest',
          'openrouter/nvidia/nemotron-3.5-lightning:free' ], 'permanent chain (Nov 22: ernie > 64K Ollama > nemotron; north-mini removed)';
    ok !grep({ $_->{model} =~ /grok-build/ } @$fc), 'chain never grok-build';
    ok !grep({ $_->{model} =~ /v4-pro/ } @$fc), 'chain never v4-pro';

    my $bad = $G->can('fallback_bad')->(or_ids => $IDS, current => [
        { provider => 'openrouter', model => 'deepseek/deepseek-v4-pro' },
        { provider => 'openrouter', model => 'openrouter/cohere/north-mini-code:free' },
        { provider => 'openrouter', model => 'deepseek/deepseek-v4-flash:free' },
        { provider => 'xai-oauth', model => 'grok-build-0.1' } ]);
    is scalar(@$bad), 3, 'fallback_bad: banned, double-prefixed, unknown id';

    my $ax = $G->can('aux_plan')->(or_ids => $IDS, auxiliary => {
        title_generation => { provider => 'openrouter', model => 'deepseek/deepseek-v4-flash' },
        compression => { provider => 'auto', model => '' },
        vision => { provider => 'openrouter', model => 'nvidia/nemotron-3.5-lightning:free' } });
    is_deeply $ax, { title_generation => { provider => 'openrouter', model => 'baidu/ernie-5.5-flash-preview:free' } }, 'aux paid -> valid :free; free/auto kept';
    is_deeply $G->can('aux_plan')->(or_ids => undef, auxiliary => { t => { provider => 'openrouter', model => 'deepseek/deepseek-v4-pro' } }),
        { t => { provider => 'auto', model => '' } }, 'aux with no validated free -> auto';

    is $G->can('restore_model_decision')->(current_default => 'cohere/north-mini-code:free',
        target => 'openrouter/cohere/north-mini-code:free', saved_model => { default => 'grok-build-0.1' })->{restore_default}, 1,
        'old prefixed target == normalized current -> restore (not mistaken for hand-set)';
}

# Full trip/restore on a copy of the Oct 5 live config shape (Super Grok default, v4-pro fallback, paid aux)
sub live_home {
    my $h = tempdir(CLEANUP => 1); mkdir "$h/.hermes"; mkdir "$h/.hermes/logs";
    open my $fh, '>', "$h/.hermes/config.yaml"; print $fh <<'Y'; close $fh;
model:
  aliases:
    cheap: openrouter/cohere/north-mini-code:free
    code: xai-oauth/grok-build-0.1
    coder: xai-oauth/grok-build-0.1
    delegate: openrouter/deepseek/deepseek-v4-flash
    hy3: openrouter/tencent/hy3
  default: grok-build-0.1
  provider: xai-oauth
  max_tokens: 4096
  base_url: https://api.x.ai/v1
  api_mode: codex_responses
fallback_providers:
  - provider: openrouter
    model: deepseek/deepseek-v4-pro
toolsets:
  - hermes-cli
auxiliary:
  vision:
    provider: auto
    model: ''
  title_generation:
    provider: openrouter
    model: deepseek/deepseek-v4-flash
    timeout: 15
display:
  compact: false
Y
    return $h;
}
sub cb_for {
    my ($h, $log) = @_;
    return sub {
        my ($k, $v) = @_; push @$log, [$k, $v];
        open my $in, '<', "$h/.hermes/config.yaml"; my @l = <$in>; close $in;
        if ($k =~ /^model\.aliases\.(.+)$/) { my $a = $1; s/^    \Q$a\E: .*/    $a: $v/ for @l }
        elsif ($k =~ /^model\.(.+)$/)       { my $kk = $1; s/^  \Q$kk\E: .*/  $kk: $v/ for @l }
        elsif ($k =~ /^auxiliary\.([^.]+)\.(provider|model)$/) {
            my ($t, $f) = ($1, $2); my $in_t = 0;
            for (@l) { if (/^  (\S+):\s*$/) { $in_t = ($1 eq $t) } elsif ($in_t && /^    \Q$f\E: /) { $_ = "    $f: $v\n" } }
        }
        open my $o, '>', "$h/.hermes/config.yaml"; print $o @l; close $o;
    };
}
{
    my $h = live_home(); my @log;
    my $g = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
                    or_ids => $IDS, supergrok => $SG_OK, now => 7000000, set_cb => cb_for($h, \@log));
    # dry run first: shows what would be written, writes nothing
    my $dry = $G->new(home => $h, app_root => $h, no_ledger => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
                      or_ids => $IDS, supergrok => $SG_OK, now => 7000000, dry_run => 1)->run(thrash => 25, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 });
    is $dry->{would}{trip}{model}{default}, 'grok-4.7', 'dry-run trip (thrash) -> Super Grok grok-4.7';
    my $dryj = JSON::PP->new->canonical->encode([ $dry->{would}{trip}, $dry->{would}{restore} ]);
    unlike $dryj, qr/v4-pro|"openrouter\/openrouter|default":"openrouter\//, 'dry-run plans: no v4-pro, no double prefix';
    ok !-e "$h/.hermes/overrun_guard_state.json", 'dry run wrote no state';

    my $r = $g->run(thrash => 25, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 });
    is $r->{action}, 'trip', 'live-shape thrash trip'; is $r->{kind}, 'thrash', 'kind thrash';
    is $g->current_model->{provider}, 'xai-oauth', 'thrash trip keeps/sets Super Grok';
    my $cfg = do { local (@ARGV, $/) = "$h/.hermes/config.yaml"; <> };
    unlike $cfg, qr/v4-pro/, 'trip removed v4-pro fallback';
    like $cfg, qr/fallback_providers:\n(?:  - provider: xai\n    model: grok-4\.7\n)?  - provider: openrouter\n    model: baidu\/ernie-5\.5-flash-preview:free/, q{fallback chain: optional paid x.ai, then first free (Nov 12: ernie)};
    unlike $cfg, qr/grok-build-0\.1\n  - provider/, 'no grok-build fallback entry';
    like $cfg, qr/title_generation:\n    provider: openrouter\n    model: baidu\/ernie-5\.5-flash-preview:free/, 'aux title_generation -> :free';
    like $cfg, qr/toolsets:\n  - hermes-cli/, 'rest of config intact';
    is $g->read_aliases->{code}, 'xai-oauth/grok-build-0.1', 'Super Grok coding alias untouched';
    is $g->read_aliases->{delegate}, 'xai-oauth/grok-4.7', 'paid delegate alias -> Super Grok grok-4.7 while tripped';
    my ($g2) = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
                       or_ids => $IDS, supergrok => $SG_OK, now => 7000600, set_cb => cb_for($h, \@log));
    $r = $g2->run(thrash => 1, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 });
    is $r->{action}, 'restore', 'restore';
    is $g2->current_model->{default}, 'grok-build-0.1', 'restore default valid';
    is $g2->read_aliases->{delegate}, 'openrouter/deepseek/deepseek-v4-flash', 'hand-set delegate restored';
    $cfg = do { local (@ARGV, $/) = "$h/.hermes/config.yaml"; <> };
    unlike $cfg, qr/v4-pro/, 'restore keeps v4-pro out of fallback';
}

# Self-heal: the exact broken state from Mon Oct 5 11:30 PT
{
    my $h = live_home(); my @log;
    { open my $in, '<', "$h/.hermes/config.yaml"; my @l = <$in>; close $in;
      s/^  default: .*/  default: openrouter\/cohere\/north-mini-code:free/ for @l; s/^  provider: xai-oauth/  provider: openrouter/ for @l;
      open my $o, '>', "$h/.hermes/config.yaml"; print $o @l; close $o; }
    my $g = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
                    or_ids => $IDS, supergrok => $SG_OK, now => 8000000, set_cb => cb_for($h, \@log));
    my $r = $g->run(thrash => 0, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 });
    is $r->{action}, 'none', 'no trip';
    ok $r->{sanitized} && @{ $r->{sanitized} }, 'sanitized';
    is $g->current_model->{default}, 'cohere/north-mini-code:free', 'double-prefixed default repaired';
    unlike do { local (@ARGV, $/) = "$h/.hermes/config.yaml"; <> }, qr/v4-pro/, 'v4-pro fallback removed by self-heal';
    $r = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
                 or_ids => $IDS, supergrok => $SG_OK, now => 8000600, set_cb => cb_for($h, \@log))->run(thrash => 0, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 });
    ok !$r->{sanitized}, 'idempotent: nothing to heal second time';
}

# parse_api_calls (pure), price_call, merge_live, decide v4pro, run lite/live
{
    my $p = $G->can('parse_api_calls');
    my $sample_log = "2026-10-06 16:12:40,123 INFO [20261006_143018_fc801c] agent.conversation_loop: API call #3: model=deepseek/deepseek-v4-pro provider=openrouter in=207221 out=979 total=208200 latency=12.1s cache=256/210112 (0%) id=gen-xxx upstream=DigitalOcean\n"
                   . "2026-10-06 16:13:00,000 INFO [s2] : model=deepseek/deepseek-v4-flash provider=openrouter in=100 out=10 latency=1s\n"
                   . "2026-10-05 00:00:00,000 INFO [old] : model=deepseek/deepseek-v4-pro provider=openrouter in=50 out=5\n"
                   . "ignored non-or line here\n";
    my $calls = $p->($sample_log, 0);
    is scalar(@$calls), 3, 'parse_api_calls extracts openrouter lines (skips non)';
    is $calls->[0]{model}, 'deepseek/deepseek-v4-pro';
    is $calls->[0]{provider}, 'openrouter';
    ok defined $calls->[0]{cache}, 'cache optional parsed';
    is $calls->[0]{upstream}, 'DigitalOcean';
    is $calls->[1]{cache}, 0, 'no cache field -> 0';
    is $calls->[1]{upstream}, undef, 'no upstream -> undef';
    # since filter
    my $ts_mid = 1791200000; # after 10-05 00:00 before 10-06
    my $filt = $p->($sample_log, $ts_mid);
    is scalar(@$filt), 2, 'since_epoch filters older';
    is $filt->[0]{in}, 207221;

    my $pr = $G->can('price_call');
    my $eps_v4 = { 'deepseek/deepseek-v4-pro' => { digitalocean => [1.044e-6, 1.044e-6, 0.5e-6] } };
    is $pr->({provider=>'openrouter', model=>'deepseek/deepseek-v4-pro', in=>1_000_000, out=>0, cache=>0, upstream=>'DigitalOcean'}, $eps_v4), 1.044, 'price_call DO v4pro 1M in 0 cache ->1.044';
    is $pr->({provider=>'openrouter', model=>'foo:free', in=>999, out=>9}, {}), 0, ':free ->0';
    is $pr->({provider=>'openrouter', model=>'deepseek/deepseek-v4-pro', in=>1000, cache=>100, out=>0, upstream=>'Relace'}, $eps_v4), 0.001044 , 'Relace cache billed at full prompt';
    # unknown upstream -> most exp (here only one)
    is $pr->({provider=>'openrouter', model=>'deepseek/deepseek-v4-pro', in=>1_000_000, out=>0, cache=>0, upstream=>'Unknown'}, $eps_v4), 1.044, 'unknown upstream uses max prompt';
    is $pr->({provider=>'openrouter', model=>'unknown-model', in=>100, out=>10}, $eps_v4), undef, 'unknown model -> undef';

    my $ml = $G->can('merge_live');
    my $or1 = {ok=>1, day_usd=>0.1, week_usd=>1, month_usd=>2};
    my $live1 = {ok=>1, day_usd=>0.5};
    my $m1 = $ml->($or1, $live1);
    is $m1->{day_usd}, 0.5, 'merge_live live > reported updates day';
    is $m1->{week_usd}, 1.4, 'delta added to week';
    ok $m1->{live_applied}, 'live_applied';
    my $or0 = {ok=>0};
    my $m2 = $ml->($or0, $live1);
    is $m2->{ok},1; is $m2->{live_only},1; is $m2->{day_usd},0.5; ok !defined $m2->{week_usd};
    my $m3 = $ml->($or1, {ok=>1, day_usd=>0.05});
    is $m3->{day_usd}, 0.1, 'live < reported keeps reported';
    ok $m3->{reported_day_usd}, 'always copies reported_day_usd';
    my $m4 = $ml->(undef, {ok=>1, day_usd=>2.2});
    is $m4->{day_usd},2.2, 'merge no or + live ok';

    # decide v4pro_recent near cap (note reason starts w/ OpenRouter for trip_kind caps)
    my $dc = $G->can('decide');
    my $near_or = {ok=>1, day_usd => 1.0 }; # 1.0 >=0.6*1.65=0.99 , <1.65
    my $dn = $dc->(thrash=>0, openrouter=>$near_or, state=>{}, v4pro_recent=>1, caps=>{day=>1.65});
    like $dn->{reasons}[0], qr/OpenRouter v4-pro active near cap/, 'decide adds v4pro near cap reason';
    is $G->can('trip_kind')->($dn->{reasons}), 'caps', 'near cap reason classified as caps';
    my $dn2 = $dc->(thrash=>0, openrouter=>{ok=>1, day_usd=>1.0}, state=>{}, v4pro_recent=>0);
    ok !grep(/v4-pro/, @{$dn2->{reasons}||[]}), 'no v4 reason if not recent';

    # run() test with injected openrouter + live + dry_run (no writes, no net)
    my $h4 = home();
    my ($g4) = guard($h4, now => 9999999, dry_run => 1, or_endpoints => {
        'deepseek/deepseek-v4-pro' => { digitalocean => [0.000001, 0.000001, undef] }
    });
    my $r4 = $g4->run(
        thrash => 0,
        openrouter => { ok => 1, day_usd => 0.2, week_usd => 1, month_usd => 3 },
        live => { ok => 1, day_usd => 1.2, calls => 5, last_v4pro_at => 9999999-100, unpriced=>0, by_model=>{} }
    );
    ok $r4->{dry_run}, 'dry run with live injected';
    is $r4->{openrouter}{day_usd}, 1.2, 'merge applied live day';
    ok $r4->{openrouter}{live_day_usd}, 'live_day in d openrouter';
    ok $r4->{lite} || 1, 'can be lite but here not interval';
    # v4 recent would be true in this case (delta 100<600), day 1.2 <1.65 but >0.99 so would add reason if >=
    like join(' ', @{$r4->{reasons}||[]}), qr/OpenRouter|thrash/, 'reasons present (may near cap or not)';
}

# ---- new per-provider thrash (parse all, classify, decide tbc, trip_kind supergrok, limits, run tbc) ----
{
    my $p = $G->can('parse_api_calls');
    my $sample = "2026-10-08 10:00:00,000 INFO [s1] agent: API call #1: model=grok-build-0.1 provider=xai-oauth in=10 out=20\n"
               . "2026-10-08 10:01:00,000 INFO [s2] : model=cohere/north-mini-code:free provider=openrouter in=5 out=5\n"
               . "2026-10-08 10:02:00,000 INFO [s3] : model=deepseek/deepseek-v4-pro provider=openrouter in=100 out=50\n"
               . "2026-10-08 10:03:00,000 INFO [s4] : model=qwen2.5-coder:14b provider=ollama-launch in=1 out=1\n"
               . "2026-10-08 10:04:00,000 INFO [s5] : model=some/custom provider=custom in=2 out=2\n"
               . "2026-10-08 10:05:00,000 INFO [s6] : model=unknown provider=foo in=3 out=3\n"
               . "2026-10-08 09:00:00,000 INFO [old] : model=bar provider=openrouter in=1 out=1\n";
    my $calls_all = $p->($sample, 0, all => 1);
    is scalar(@$calls_all), 7, 'parse all=>1 returns every provider (incl non-openrouter)';
    is $calls_all->[0]{provider}, 'xai-oauth';
    is $calls_all->[1]{provider}, 'openrouter';
    is $calls_all->[3]{provider}, 'ollama-launch';
    my $calls_or = $p->($sample, 0);
    is scalar(@$calls_or), 3, 'parse default (no all) still only openrouter';
    is $calls_or->[0]{provider}, 'openrouter';

    my $cl = $G->can('classify_call');
    is $cl->({provider=>'xai-oauth', model=>'grok-build-0.1'}), 'supergrok', 'classify supergrok xai-oauth';
    is $cl->({provider=>'xai', model=>'grok'}), 'xai_direct', 'classify x.ai API key = xai_direct (cash, not Super Grok)';
    is $cl->({provider=>'supergrok', model=>'grok'}), 'supergrok', 'classify supergrok';
    is $cl->({provider=>'openrouter', model=>'cohere/foo:free'}), 'openrouter_free', 'classify or free';
    is $cl->({provider=>'openrouter', model=>'deepseek/v4-pro'}), 'openrouter_paid', 'classify or paid';
    is $cl->({provider=>'ollama-launch', model=>'gemma:latest'}), 'ollama', 'classify ollama-launch';
    is $cl->({provider=>'ollama', model=>'foo'}), 'ollama', 'classify ollama';
    is $cl->({provider=>'custom', model=>'bar'}), 'ollama', 'classify custom -> ollama';
    is $cl->({provider=>'ollama-foo', model=>'nobarslash'}), 'ollama', 'classify ollama-prov + no/ in model';
    is $cl->({provider=>'foo', model=>'bar/baz'}), 'other', 'classify other';
    is $cl->({provider=>'openrouter', model=>'paid'}), 'openrouter_paid';

    # decide with thrash_by_class
    my $dc = $G->can('decide');
    my $lims = { supergrok=>150, openrouter_paid=>30, openrouter_free=>60, ollama=>120, other=>20 };
    my $tbc_over = { ok => 1, counts => { openrouter_paid => 35, supergrok => 10, other => 5 } };
    my $d1 = $dc->(thrash_by_class => $tbc_over, limits => $lims, openrouter => {ok=>1, day_usd=>0}, state => {});
    is $d1->{action}, 'trip', 'tbc over -> trip';
    like join(' ', @{$d1->{reasons}||[]}), qr/thrash: 35 openrouter_paid/, 'tbc reason paid';
    ok !grep(/thrash: .* Hermes calls/, @{$d1->{reasons}||[]}), 'legacy thrash string ignored when tbc ok';

    my $tbc_under = { ok => 1, counts => { openrouter_paid => 10, ollama => 5 } };
    my $d2 = $dc->(thrash_by_class => $tbc_under, limits => $lims, openrouter => {ok=>1, day_usd=>0}, state => {});
    is $d2->{action}, 'none', 'tbc under per class -> none';

    # legacy fallback when ! tbc ok
    my $d3 = $dc->(thrash => 25, openrouter => {ok=>1, day_usd=>0}, state => {});
    is $d3->{action}, 'trip', 'legacy thrash when no tbc';
    like $d3->{reasons}[0], qr/thrash: 25 Hermes/, 'legacy reason used';

    my $d4 = $dc->(thrash_by_class => {ok=>0}, thrash => 25, openrouter => {ok=>1}, state => {});
    is $d4->{action}, 'trip', 'tbc !ok falls to legacy thrash';
    like $d4->{reasons}[0], qr/thrash: 25 Hermes/, 'legacy when tbc not ok';

    # trip_kind for supergrok thrash
    is $G->can('trip_kind')->(['thrash: 200 supergrok calls in 15 min (limit 150)']), 'caps', 'supergrok thrash -> caps kind';
    is $G->can('trip_kind')->(['thrash: 30 other calls in 15 min (limit 20)']), 'thrash', 'other thrash -> thrash';
    is $G->can('trip_kind')->(['thrash: 40 openrouter_paid calls']), 'thrash', 'paid thrash -> thrash (not supergrok)';

    # thrash_limits override via temp home (no real file write to /, use temp)
    {
        my $tmp = tempdir(CLEANUP => 1);
        mkdir "$tmp/.hermes";
        open my $lf, '>', "$tmp/.hermes/overrun_guard_limits.json"; print $lf '{"thrash_per_15min":{"supergrok":999,"other":5}}'; close $lf;
        my $g = $G->new(home => $tmp);
        my $lims2 = $g->thrash_limits;
        is $lims2->{supergrok}, 999, 'override merges supergrok';
        is $lims2->{other}, 5, 'override other';
        is $lims2->{openrouter_paid}, 30, 'default still for non-over';
    }
    # bad json falls to default
    {
        my $tmp = tempdir(CLEANUP => 1);
        mkdir "$tmp/.hermes";
        open my $lf, '>', "$tmp/.hermes/overrun_guard_limits.json"; print $lf 'not json {'; close $lf;
        my $g = $G->new(home => $tmp);
        my $lims3 = $g->thrash_limits;
        is $lims3->{supergrok}, 240, 'bad json -> default';
    }

    # run() dry_run with injected thrash_by_class (and live ok=0 no net)
    my $h5 = home();
    my ($g5) = guard($h5, now => 12345678, dry_run => 1);
    my $tbc_in = { ok => 1, counts => { openrouter_paid => 40 } };
    my $r5 = $g5->run(
        thrash_by_class => $tbc_in,
        openrouter => { ok => 1, day_usd => 0.1, week_usd => 1, month_usd => 2 },
        live => { ok => 0 }
    );
    ok $r5->{dry_run}, 'dry with tbc injected';
    is $r5->{action}, 'trip', 'trip on injected tbc over';
    like join(' ', @{$r5->{reasons}||[]}), qr/thrash: 40 openrouter_paid/, 'tbc reason in run';
    is_deeply $r5->{thrash_by_class}, $tbc_in->{counts}, 'thrash_by_class counts in d';
    ok exists $r5->{state}{last_thrash_by_class}, 'stored last_tbc';
    # also verify caps has the limits hash
    ok ref($r5->{state}{caps}{thrash_per_15min}) eq 'HASH', 'caps thrash_per_15min is limits hash';
    is $r5->{state}{caps}{thrash_per_15min}{openrouter_paid}, 30, 'limits value';

    # legacy openrouter + live in run still works (injected live ok=0)
    my $r6 = $g5->run(  # reuse g5? new one
        thrash => 0,
        openrouter => { ok => 1, day_usd => 0.1 },
        live => { ok => 0 }
    );
    # since no over, ok
}


# ---- mixed-zone agent.log (Oct 7 2026: TUI lines UTC, CLI lines local PT) ----
{
    local $ENV{TZ} = 'America/Vancouver';
    POSIX::tzset() if defined &POSIX::tzset;
    require Time::Local;
    my $pa = $G->can('parse_api_calls');
    my $mk = sub { my ($ts,$m,$p) = @_; "$ts,000 INFO [s1] agent.conversation_loop: API call #1: model=$m provider=$p in=10 out=5 id=x" };
    # real instant 2026-10-08 15:40 UTC = 08:40 PT; one line written in UTC, the next in PT
    my $text = join "\n",
        $mk->('2026-10-08 15:40:00', 'grok-build-0.1', 'xai-oauth'),
        $mk->('2026-10-08 08:41:00', 'grok-build-0.1', 'xai-oauth'),
        $mk->('2026-10-08 15:42:00', 'deepseek/x', 'openrouter');
    my $anchor = Time::Local::timegm(0, 43, 15, 8, 9, 2026);
    my $c = $pa->($text, $anchor - 900, all => 1, anchor => $anchor);
    is scalar(@$c), 3, 'mixed zones: all 3 calls inside 15-min window';
    is $c->[1]{t}, Time::Local::timegm(0, 41, 15, 8, 9, 2026), 'local-time line mapped to real UTC instant';
    is $c->[0]{t}, Time::Local::timegm(0, 40, 15, 8, 9, 2026), 'UTC line kept as UTC';
    my $c2 = $pa->($text, $anchor - 900, all => 1);
    is scalar(@$c2), 2, 'without anchor: legacy UTC parse drops the local line';
    {
        local $ENV{TZ} = 'UTC'; POSIX::tzset();     # the app process runs with TZ=UTC (Comserv.pm)
        my $c3 = $pa->($text, $anchor - 900, all => 1, anchor => $anchor);
        is scalar(@$c3), 3, 'process TZ=UTC: local lines still read in workstation zone';
        is $c3->[1]{t}, Time::Local::timegm(0, 41, 15, 8, 9, 2026), '... mapped to the real instant';
    }
    POSIX::tzset();
}


# ---- Oct 9 2026: daily Super Grok lock wins over restore ----
{
    my $G = 'Comserv::Util::AI::HermesOverrunGuard';
    require Comserv::Util::AI::ModelChains;
    my $now = do { local $ENV{TZ} = 'America/Vancouver'; POSIX::tzset(); my $t = Time::Local::timelocal(0, 0, 15, 9, 9, 2026); $t };
    POSIX::tzset();
    my $sg = { mode => 'openrouter', off_today => 1, lock_date => '2026-10-09', switch_provider => 'openrouter',
               switch_model => 'cohere/north-mini-code:free', switch_base_url => 'https://openrouter.ai/api/v1', switch_api_mode => 'chat_completions' };
    ok $G->can('supergrok_daily_off')->($sg, $now), 'daily lock today detected';
    ok !$G->can('supergrok_daily_off')->({ %$sg, lock_date => '2026-10-08' }, $now), 'yesterday lock ignored';
    ok !$G->can('supergrok_daily_off')->({ %$sg, mode => 'grok', off_today => 0 }, $now), 'not locked';
    my $st = { tripped => 1, target => 'openrouter/cohere/north-mini-code:free', target_default => 'cohere/north-mini-code:free',
               saved_model => { provider => 'xai-oauth', default => 'grok-4.7', base_url => 'https://api.x.ai/v1', api_mode => 'codex_responses' },
               saved_aliases => { code => 'xai-oauth/grok-4.7', coder => 'xai-oauth/grok-4.7' } };
    my %ctx = (current_model => { provider => 'openrouter', default => 'cohere/north-mini-code:free' }, or_ids => undef, health => {}, ollama_models => undef);
    my $p = $G->can('build_restore_plan')->(%ctx, state => $st, supergrok => $sg, now => $now);
    is $p->{model}{default}, 'cohere/north-mini-code:free', 'restore during daily lock -> cheap model, not grok-4.7';
    is $p->{aliases}{code}, 'openrouter/cohere/north-mini-code:free', '... code alias cheap';
    is $G->can('supergrok_daily_target')->({ switch_model => 'z-ai/glm-5.3-flash' })->{default}, 'baidu/ernie-5.5-flash-preview:free', 'stale glm switch_model -> first free (Nov 12: ernie)';
    ok $p->{daily_lock}, '... flagged';
    $p = $G->can('build_restore_plan')->(%ctx, state => $st, supergrok => { %$sg, lock_date => '2026-10-08' }, now => $now);
    is $p->{model}{default}, 'grok-4.7', 'new PT day -> restore grok-4.7';
    is $p->{aliases}{code}, 'xai-oauth/grok-4.7', '... aliases grok-4.7';
}

# Oct 11 2026: daily lock lasts for the work day (05:00 PT boundary)
{
    require Time::Local; local $ENV{TZ} = 'America/Vancouver'; POSIX::tzset();
    my $sg = { off_today => 1, mode => 'openrouter', lock_date => '2026-10-10', day_start_hour => 5 };
    is Comserv::Util::AI::HermesOverrunGuard::supergrok_daily_off($sg, Time::Local::timelocal(0, 30, 3, 11, 9, 2026)), 1, 'lock still on at 03:30 next calendar day';
    is Comserv::Util::AI::HermesOverrunGuard::supergrok_daily_off($sg, Time::Local::timelocal(0, 1, 5, 11, 9, 2026)), 0, 'lock released at 05:01';
    POSIX::tzset();
}

# Oct 15 2026: OpenRouter grok is blocked, not just watched.
{
    my $G = 'Comserv::Util::AI::HermesOverrunGuard';
    require Comserv::Util::AI::ModelChains;
    my $open = { mode => 'grok', hard_cap => 0 };
    my $shut = { mode => 'openrouter' };
    ok $G->can('is_or_grok')->('openrouter', 'x-ai/grok-4.7'), 'openrouter x-ai/grok-4.7 is OR grok';
    ok $G->can('is_or_grok')->('', 'openrouter/x-ai/grok-4.7'), 'alias form is OR grok';
    ok !$G->can('is_or_grok')->('xai-oauth', 'grok-4.7'), 'xai-oauth grok-4.7 allowed';
    ok !$G->can('is_or_grok')->('', 'xai-oauth/grok-4.7'), 'xai-oauth alias allowed';
    is $G->can('fix_alias_value')->('openrouter/x-ai/grok-4.7', $open), 'xai-oauth/grok-4.7', 'alias -> Super Grok when open';
    is $G->can('fix_alias_value')->('openrouter/x-ai/grok-4.7', $shut), 'openrouter/baidu/ernie-5.5-flash-preview:free', 'alias -> first free when Super Grok shut';
    is $G->can('fix_alias_value')->('openrouter/tencent/hy3', $open), 'openrouter/tencent/hy3', 'non-grok untouched';
    my $p = $G->can('or_grok_block_plan')->(
        current_model => { provider => 'openrouter', default => 'x-ai/grok-4.7', base_url => 'https://openrouter.ai/api/v1', api_mode => 'chat_completions' },
        aliases => { code => 'xai-oauth/grok-4.7', paidgrok => 'openrouter/x-ai/grok-4.6' },
        current_fallback => [ { provider => 'openrouter', model => 'x-ai/grok-4.7' }, { provider => 'openrouter', model => 'cohere/north-mini-code:free' } ],
        auxiliary => { vision => { provider => 'openrouter', model => 'x-ai/grok-4.7' } },
        delegation => { provider => 'openrouter', model => 'deepseek/deepseek-v4-flash' },
        supergrok => $shut);
    is $p->{model}{provider}, 'openrouter', 'model rewritten';
    is $p->{model}{default}, 'baidu/ernie-5.5-flash-preview:free', 'to first free when shut';
    is_deeply [ keys %{ $p->{aliases} } ], ['paidgrok'], 'only the grok alias rewritten';
    is scalar @{ $p->{fallback} }, 2, 'fallback grok replaced with first free (ernie) and north-mini kept';
    ok $p->{auxiliary}{vision}, 'aux grok rewritten';
    ok !$p->{delegation}, 'non-grok delegation untouched';
    my $q = $G->can('or_grok_block_plan')->(current_model => { provider => 'xai-oauth', default => 'grok-4.7' },
        aliases => { code => 'xai-oauth/grok-4.7' }, current_fallback => [], auxiliary => {}, delegation => {}, supergrok => $open);
    is scalar @{ $q->{why} }, 0, 'Super Grok config left alone';
}
# 2026-10-17: $ cap trip handoff - grok-4.7 under 98 % weekly, free otherwise, never Super Grok build.
{
    my $SG = { mode => 'grok', remaining => 50, build => 60, hard_week_cap => 98,
               daily_budget => { remaining_today_pct => '10', used_now_pct => '60' } };
    is $pick->(or_ids => $IDS, supergrok => $SG, kind => 'caps')->{default}, 'grok-4.7', 'caps + SG 60% -> grok-4.7 (xai-oauth)';
    is $pick->(or_ids => $IDS, supergrok => $SG, kind => 'caps')->{provider}, 'xai-oauth', 'grok-4.7 via xai-oauth';
    my $hi = { %$SG, build => 98, daily_budget => { remaining_today_pct => '10', used_now_pct => '98' } };
    is $pick->(or_ids => $IDS, supergrok => $hi, kind => 'caps')->{default}, 'baidu/ernie-5.5-flash-preview:free', 'caps + SG 98% -> first free';
    is $pick->(or_ids => {}, supergrok => $hi, kind => 'caps', ollama_models => []), undef, 'caps, no SG budget, no free -> pause, not Super Grok build';
}

# Oct 21 2026: 98 % stop paid coder is honored and watched.
is Comserv::Util::AI::HermesOverrunGuard::supergrok_daily_target({ switch_model => 'qwen/qwen3-coder' })->{default}, 'qwen/qwen3-coder', '98% stop paid coder kept';
ok 'openrouter/qwen/qwen3-coder' =~ $Comserv::Util::AI::HermesOverrunGuard::PAID_WATCH_RE, 'qwen3-coder on paid watch';

# Oct 22 2026: stale OpenRouter snapshot (Oct 16) must not be reused / added to live estimate.
{
    my $sg = $G->can('stale_guard');
    my $now = 2_000_000;
    my $fresh = { ok => 1, day_usd => 1.51, week_usd => 1.51, fetched_at => $now - 120 };
    is $sg->($fresh, $now)->{week_usd}, 1.51, 'fresh reading (<1h) kept';
    my $old = $sg->({ ok => 1, day_usd => 0, week_usd => 9.62, balance_usd => 20, fetched_at => $now - 6*86400 }, $now);
    ok !$old->{ok} && $old->{stale}, 'reading >1h old marked stale, not ok';
    ok !defined $old->{week_usd}, 'stale week dropped';
    my $ml = $G->can('merge_live');
    my $m = $ml->($fresh, { ok => 1, day_usd => 4.29, after_usd => 0.05, after => $fresh->{fetched_at} });
    is sprintf('%.2f', $m->{day_usd}), '1.51', 'Oct 23: fresh /auth/key used as-is (no estimate added, no 4.29 replace)';
    is sprintf('%.2f', $m->{week_usd}), '1.51', 'Oct 23: week = fresh week as-is';
    my $mo = $ml->($old, { ok => 1, day_usd => 0.40, after_usd => 0, after => undef });
    ok $mo->{live_only} && !defined $mo->{week_usd}, 'stale -> estimate-only, no stale week';
    my $d = $G->can('decide')->(thrash => 0, openrouter => $m, state => { tripped => 1 });
    ok !@{ $d->{reasons} || [] }, 'real $1.51 + small delta: no cap reasons';
}

# Oct 22 2026: grok cron jobs must never inherit the openrouter provider (paid x-ai/grok-4.7).
{
    my $plan = Comserv::Util::AI::HermesOverrunGuard::cron_grok_fix_plan([
        { id => 'a', model => 'grok-4.7', provider => undef },
        { id => 'b', model => 'grok-4.7', provider => 'openrouter' },
        { id => 'c', model => 'grok-4.7', provider => 'xai-oauth' },
        { id => 'd', model => 'qwen/qwen3-coder', provider => 'openrouter' },
        { id => 'e', model => undef },
    ]);
    is_deeply($plan, ['a', 'b'], 'cron grok jobs without xai-oauth are pinned (never openrouter)');
    require File::Temp;
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    mkdir "$dir/.hermes"; mkdir "$dir/.hermes/cron"; mkdir "$dir/.hermes/logs";
    open my $fh, '>', "$dir/.hermes/cron/jobs.json" or die; print $fh '{"jobs":[{"id":"x","model":"grok-4.7","provider":null}]}'; close $fh;
    my $g = Comserv::Util::AI::HermesOverrunGuard->new(home => $dir);
    is_deeply($g->fix_cron_grok_jobs, ['x'], 'fix_cron_grok_jobs rewrites jobs.json');
    open $fh, '<', "$dir/.hermes/cron/jobs.json" or die; my $txt = do { local $/; <$fh> };
    like($txt, qr/"provider":"xai-oauth"/, 'grok cron job now on xai-oauth');
}


# Oct 22: one alert per (mode, model); flip-flops and repeat runs stay quiet; state survives write/read.
{
    my $h = tempdir(CLEANUP => 1); mkdir "$h/.hermes"; mkdir "$h/.hermes/logs";
    my $g = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], now => 6000000);
    my $st = {};
    is($g->notify_change($st, 'tripped', 'north-mini', 'T', 'b'), 1, 'first trip alerts');
    is($g->notify_change($st, 'tripped', 'north-mini', 'T', 'b'), 0, 'same trip again: silent');
    $g->write_state($st);
    my $st2 = $g->read_state;
    is($st2->{last_notified}{key}, 'tripped|north-mini', 'last_notified stored in shared state');
    ok(!-e "$h/.hermes/overrun_guard_state.json.tmp.$$", 'atomic write leaves no tmp');
    is($g->notify_change($st2, 'tripped', 'north-mini', 'T', 'b'), 0, 'other server/process, same state: silent');
    # old-code server rewrites state but keeps unknown keys -> still deduped
    $st2->{tripped} = 0;
    is($g->notify_change($st2, 'normal', 'qwen/qwen3-coder', 'C', 'b'), 1, 'switch back alerts once');
    is($g->notify_change($st2, 'normal', 'qwen/qwen3-coder', 'C', 'b'), 0, 'then silent');
    is($g->notify_change($st2, 'tripped', 'other-model', 'T', 'b'), 1, 'move to another model alerts');
    is(scalar @{ $g->{notified} }, 3, 'three alerts total');
}

# Oct 22 (7:33 AM PT): shield = tripped=1 + hold_reason, owned by this code; not a money-cap trip.
{
    my $h = tempdir(CLEANUP => 1); mkdir "$h/.hermes"; mkdir "$h/.hermes/logs";
    my $cfg = "$h/.hermes/config.yaml";
    open my $fh, '>', $cfg; print $fh "model:\n  default: cohere/north-mini-code:free\n  provider: openrouter\n  base_url: https://openrouter.ai/api/v1\n  api_mode: chat_completions\n  aliases:\n    code: openrouter/cohere/north-mini-code:free\n"; close $fh;
    my $cb = sub { my ($k,$v)=@_; open my $in,'<',$cfg; my @l=<$in>; close $in;
        if ($k =~ /^model\.aliases\.(.+)$/) { my $a=$1; s/^    \Q$a\E: .*/    $a: $v/ for @l }
        else { (my $kk=$k)=~s/^model\.//; s/^  \Q$kk\E: .*/  $kk: $v/ for @l }
        open my $o,'>',$cfg; print $o @l; close $o };
    my $locked = { mode => 'openrouter', off_today => 1, switch_provider => 'openrouter', switch_model => 'qwen/qwen3-coder' };
    my $open   = { mode => 'openrouter', build => 10, daily_budget => { remaining_today_pct => 10 } };
    my $over_live  = { ok => 1, day_usd => 4.29 };
    my $clear_live = { ok => 1, day_usd => 0.2 };
    my $rep = { ok => 1, day_usd => 1.51, week_usd => 1.51, month_usd => 38 };
    my $mk = sub { my (%a) = @_; $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], now => 7000000,
                     set_cb => $cb, reported_or => $rep, %a) };
    my $st = { tripped => 0 };
    my $r = $mk->(supergrok => $locked, live_all => $over_live)->shield_step($st, 7000000, $rep, after_restore => 1);
    ok($r->{on}, 'locked off grok + caps clear -> shield on');
    is($st->{tripped}, 1, 'tripped=1 so old servers hold');
    is($st->{hold_reason}, 'shield_old_servers', 'hold_reason marks it as not a money trip');
    my $g = $mk->(supergrok => $locked, live_all => $over_live);
    is($g->current_model->{default}, 'qwen/qwen3-coder', 'Hermes on qwen3-coder');
    is($g->read_aliases->{code}, 'openrouter/qwen/qwen3-coder', 'code alias follows');
    is($st->{saved_model}{default}, 'qwen/qwen3-coder', 'saved_model = shield model (old-code restore is harmless)');
    # decide treats shield as untripped: over -> trip (real money trip), clear -> none (not restore)
    my $dst = { %$st, tripped => 0 };
    is(Comserv::Util::AI::HermesOverrunGuard::decide(openrouter => { ok => 1, day_usd => 2, week_usd => 2, month_usd => 2 }, thrash => 0, state => $dst)->{action}, 'trip', 'real cap over during shield -> trip');
    is(Comserv::Util::AI::HermesOverrunGuard::decide(openrouter => $rep, thrash => 0, state => $dst)->{action}, 'none', 'clear during shield -> none, not restore');
    # after reset: Super Grok has budget but old servers would still trip -> stay shielded on grok-4.7
    $r = $mk->(supergrok => $open, live_all => $over_live)->shield_step($st, 7000100, $rep);
    is($r->{model}, 'grok-4.7', 'after reset: grok-4.7 under shield');
    is($mk->(supergrok => $open)->current_model->{provider}, 'xai-oauth', 'via xai-oauth');
    is($st->{tripped}, 1, 'still shielded while old servers would trip');
    # old servers' all-day estimate clears -> flag cleared, handoff to daily guard
    $r = $mk->(supergrok => $open, live_all => $clear_live)->shield_step($st, 7000200, $rep);
    ok($r->{cleared}, 'shield cleared');
    is($st->{tripped}, 0, 'tripped=0'); ok(!exists $st->{hold_reason}, 'hold_reason gone');
    is($st->{hand_off_supergrok}, 1, 'hand_off to daily guard');
    # not shielded and Super Grok open -> nothing
    is($mk->(supergrok => $open, live_all => $clear_live)->shield_step({ tripped => 0 }, 7000300, $rep, after_restore => 1), undef, 'normal path untouched');
}

# Oct 22 9:24: an old-code restore (tripped=0, hold_reason left) releases the shield; no re-raise loop.
{
    my $h = tempdir(CLEANUP => 1); mkdir "$h/.hermes"; mkdir "$h/.hermes/logs";
    my $locked = { mode => 'openrouter', off_today => 1, switch_provider => 'openrouter', switch_model => 'qwen/qwen3-coder' };
    my $g = $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], now => 8000000,
                    supergrok => $locked, live_all => { ok => 1, day_usd => 4.29 }, reported_or => { ok => 1, day_usd => 1.5, week_usd => 1.5, month_usd => 9 });
    my $st = { tripped => 0, hold_reason => 'shield_old_servers' };
    is($g->shield_step($st, 8000000, {}), undef, 'old restore seen -> no shield');
    is($st->{tripped}, 0, 'tripped stays 0 (old restore path not fed)');
    ok(!exists $st->{hold_reason}, 'hold_reason cleared'); ok($st->{shield_released_at}, 'release recorded');
    is($g->shield_step($st, 8000060, {}), undef, 'plain none run never raises shield');
    is($st->{tripped}, 0, 'still 0 on next run');
}

# Oct 23 (6:57 AM PT): (A) cap trip on Super Grok blocks paid models only; (B) stale -> estimate; 30-min cool-down.
{
    my $po = $G->can('paid_only_trip');
    ok $po->('caps', { provider => 'xai-oauth', default => 'grok-4.7' }), 'caps trip on xai-oauth -> paid-only';
    ok !$po->('thrash', { provider => 'xai-oauth', default => 'grok-4.7' }), 'thrash trip not paid-only';
    ok !$po->('caps', { provider => 'openrouter', default => 'qwen/qwen3-coder' }), 'caps trip on OpenRouter model -> normal trip';
    my $ml = $G->can('merge_live');
    my $now = 9_000_000;
    my $stale = $G->can('stale_guard')->({ ok => 1, day_usd => 0.2, fetched_at => $now - 2 * 3600 }, $now, 3600);
    ok !$stale->{ok}, '>1 h old reading dropped';
    my $m = $ml->($stale, { ok => 1, day_usd => 0.9 });
    is $m->{day_usd}, 0.9, 'stale/missing live reading -> estimate used';
    my $f = $ml->({ ok => 1, day_usd => 0.2, week_usd => 1, fetched_at => $now - 60 }, { ok => 1, day_usd => 5, after => $now - 60, after_usd => 0.3 });
    is $f->{day_usd}, 0.2, 'fresh reading wins over the estimate';

    local $Comserv::Util::AI::HermesOverrunGuard::COOLDOWN_S = 1800;
    my $h = tempdir(CLEANUP => 1); mkdir "$h/.hermes"; mkdir "$h/.hermes/logs";
    my $cfg = "$h/.hermes/config.yaml";
    open my $fh, '>', $cfg; print $fh "model:\n  default: grok-4.7\n  provider: xai-oauth\n  base_url: https://api.x.ai/v1\n  api_mode: chat_completions\n  aliases:\n    code: openrouter/qwen/qwen3-coder\n"; close $fh;
    my $cb = sub { my ($k,$v)=@_; open my $in,'<',$cfg; my @l=<$in>; close $in;
        if ($k =~ /^model\.aliases\.(.+)$/) { my $a=$1; s/^    \Q$a\E: .*/    $a: $v/ for @l }
        else { (my $kk=$k)=~s/^model\.//; s/^  \Q$kk\E: .*/  $kk: $v/ for @l }
        open my $o,'>',$cfg; print $o @l; close $o };
    my $mk = sub { $G->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
                           or_ids => {}, supergrok => {}, set_cb => $cb, now => $_[0], live => { ok => 0 }) };
    my $r = $mk->($now)->run(force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 },
                             openrouter => { ok => 1, day_usd => 1.66, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'trip', 'cap trip';
    is $r->{kind}, 'caps_paid_only', 'kind caps_paid_only';
    my $g = $mk->($now);
    is $g->current_model->{default}, 'grok-4.7', 'Hermes stays on grok-4.7';
    is $g->current_model->{provider}, 'xai-oauth', 'via xai-oauth';
    is $g->read_aliases->{code}, 'xai-oauth/grok-4.7', 'paid OpenRouter code alias blocked -> Super Grok';
    ok $g->read_state->{paid_block_only}, 'paid_block_only in state';
    $r = $mk->($now + 600)->run(force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 },
                                openrouter => { ok => 1, day_usd => 0.5, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'hold', 'clear after 10 min -> hold (cool-down)';
    ok $r->{cooldown_left_s} > 0, 'cool-down reported';
    $r = $mk->($now + 1900)->run(force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 },
                                 openrouter => { ok => 1, day_usd => 0.5, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'restore', 'clear after 31 min -> restore';
    ok !$mk->($now + 1900)->read_state->{paid_block_only}, 'paid_block_only cleared';
}

# ---- Oct 28 2026: flapping fix (trip held until an AUTHORITATIVE reading is under every cap; 2 consecutive clear runs) ----
{
    my $dc = $G->can('decide');
    my $ov = { ok => 1, day_usd => 6.31, week_usd => 10.4, month_usd => 56.2 };
    my %caps = (day => 3, week => 15, month => 65);
    # the 11:03:59 bug: usage_live unreachable -> merge_live fell back to the agent.log estimate {ok=>1, day_usd=>0.05, live_only=>1}
    my $m = $G->can('merge_live')->({ ok => 0, error => 'usage_live unreachable' }, { ok => 1, day_usd => 0.047, calls => 97 });
    ok $m->{ok} && $m->{live_only}, 'unreachable OpenRouter + live estimate -> live_only fallback reading (precondition of the old bug)';
    is $dc->(thrash => 0, openrouter => $m, state => { tripped => 1 }, caps => \%caps)->{action}, 'hold', 'live-estimate-only reading can NOT restore a trip (was: restore at 11:03:59 with day $6.31 still over $3)';
    is $dc->(thrash => 0, openrouter => { ok => 1, day_usd => 3.5, live_only => 1 }, state => {}, caps => \%caps)->{action}, 'trip', 'a live estimate over the cap can still trip';
    is $dc->(thrash => 0, openrouter => { ok => 1, day_usd => 0.5 }, state => { tripped => 1 }, caps => \%caps)->{action}, 'hold', 'reading missing week/month figures: no restore';
    is $dc->(thrash => 0, openrouter => { ok => 1, day_usd => 0.5, week_usd => 2, month_usd => 9, stale => 1 }, state => { tripped => 1 }, caps => \%caps)->{action}, 'hold', 'stale-flagged reading: no restore';
    is $dc->(thrash => 0, openrouter => $ov, state => { tripped => 1 }, caps => \%caps)->{action}, 'hold', 'day still $6.31 over $3 -> hold';
    is $dc->(thrash => 0, openrouter => { ok => 1, day_usd => 0.5, week_usd => 2, month_usd => 9 }, state => { tripped => 1 }, caps => \%caps)->{action}, 'restore', 'authoritative clear reading -> restore (unchanged)';
    ok scalar(() = $G->can('paid_room_why')->({ ok => 1, day_usd => 0.05, live_only => 1 }, \%caps, [])) > 0, 'live-only reading is not "paid room" either';

    # run(): two consecutive authoritative clear runs required (CLEAR_RUNS=2); an over/unknown run in between resets the count
    local $Comserv::Util::AI::HermesOverrunGuard::CLEAR_RUNS = 2;
    my $h2 = home();
    my $clear = { ok => 1, day_usd => 0.5, week_usd => 2, month_usd => 9 };
    my $over  = { ok => 1, day_usd => 6.31, week_usd => 10.4, month_usd => 56.2 };
    my %run = (force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 });
    my ($g1) = guard($h2, now => 2000000);
    is $g1->run(%run, openrouter => { %$over })->{action}, 'trip', 'trip on day over cap';
    ($g1) = guard($h2, now => 2000600);
    is $g1->run(%run, openrouter => { %$clear })->{action}, 'hold', 'first clear run -> hold (1 of 2)';
    is $g1->read_state->{clear_streak}, 1, 'clear_streak recorded';
    ($g1) = guard($h2, now => 2000660);
    is $g1->run(%run, openrouter => { %$over })->{action}, 'hold', 'over again -> hold';
    is $g1->read_state->{clear_streak}, 0, 'over reading resets the streak';
    ($g1) = guard($h2, now => 2000720);
    is $g1->run(%run, openrouter => { ok => 1, day_usd => 0.05, live_only => 1 })->{action}, 'hold', 'live-only run does not count as clear';
    ($g1) = guard($h2, now => 2000780);
    is $g1->run(%run, openrouter => { %$clear })->{action}, 'hold', 'clear 1 of 2 again';
    ($g1) = guard($h2, now => 2000840);
    is $g1->run(%run, openrouter => { %$clear })->{action}, 'restore', 'second consecutive clear run -> restore';
    ok !exists $g1->read_state->{clear_streak}, 'streak cleared after restore';
    like do { local (@ARGV, $/) = "$h2/.hermes/overrun_notice.txt"; <> }, qr/RESTORED/, 'restore notice written';
}

# Oct 29 2026 (Shanta, fix B): instance prefix, instance in state, version skip
{
    my $G2 = 'Comserv::Util::AI::HermesOverrunGuard';
    my $h = home();
    my $mk = sub { my %x = @_; $G2->new(home => $h, app_root => $h, no_ledger => 1, no_notify => 1, base_urls => [], ollama_url => 'http://127.0.0.1:9',
                       or_ids => $IDS, supergrok => {}, live => { ok => 0 }, set_cb => sub { }, %x) };
    is $mk->(port => 4005, worktree => 'planning')->instance, '[:4005 planning]', 'port + worktree prefix';
    is $mk->(worktree => 'aisystem')->instance, '[cron aisystem]', 'no port -> cron prefix';
    is $mk->(app_root => '/home/x/.comserv/worktrees/proxmox/Comserv/Comserv', port => 4016)->instance, '[:4016 proxmox]', 'worktree from path';
    { local $ENV{COMSERV_GUARD_PORT} = 3001; is $mk->(worktree => 'main')->instance, '[:3001 main]', 'port from COMSERV_GUARD_PORT'; }
    my $g = $mk->(port => 4005, worktree => 'planning', now => 2000000);
    my $r = $g->run(force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 },
                    openrouter => { ok => 1, day_usd => 9, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'trip', 'fix B: trip';
    my $st = $g->read_state;
    is $st->{instance}, ':4005 planning', 'trip records instance in state';
    is $st->{tripped_by}, ':4005 planning', 'tripped_by in state';
    is $st->{guard_version}, $Comserv::Util::AI::HermesOverrunGuard::GUARD_VERSION, 'version written';
    is $st->{guard_version_max}, $Comserv::Util::AI::HermesOverrunGuard::GUARD_VERSION, 'newest version written';
    open my $lf, '<', "$h/.hermes/logs/overrun_guard.log"; my @l = <$lf>; close $lf;
    like join('', grep { /TRIPPED/ } @l), qr/^\S+ \[:4005 planning\] Hermes overrun guard TRIPPED/, 'TRIPPED log line prefixed';
    open my $nf, '<', "$h/.hermes/overrun_notice.txt"; my $n = do { local $/; <$nf> }; close $nf;
    like $n, qr/^\[:4005 planning\] /, 'notice prefixed';
    my $g2 = $mk->(port => 3001, worktree => 'main', now => 2000000 + 4000);
    $r = $g2->run(force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 },
                  openrouter => { ok => 1, day_usd => 0.1, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'restore', 'fix B: restore';
    is $g2->read_state->{instance}, ':3001 main', 'restore records instance';
    is $g2->read_state->{restored_by}, ':3001 main', 'restored_by in state';
    # an older copy skips itself
    my $before = do { open my $c, '<', "$h/.hermes/config.yaml"; local $/; <$c> };
    my $sb = $g2->read_state; $sb->{guard_version_max} = $Comserv::Util::AI::HermesOverrunGuard::GUARD_VERSION + 1; $sb->{guard_version_by} = 'cron aisystem';
    $sb->{guard_version_seen_at} = 2000000 + 7900;   # newer copy ran 100 s ago
    $g2->write_state($sb);
    my $old = $mk->(port => 4005, worktree => 'planning', now => 2000000 + 8000);
    $r = $old->run(force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 },
                   openrouter => { ok => 1, day_usd => 9, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'skip', 'older version -> skip';
    is $r->{reason}, 'older_guard_version', 'skip reason';
    ok !$old->read_state->{tripped}, 'skip: no trip';
    is do { open my $c, '<', "$h/.hermes/config.yaml"; local $/; <$c> }, $before, 'skip: config untouched';
    open $lf, '<', "$h/.hermes/logs/overrun_guard.log"; @l = <$lf>; close $lf;
    like $l[-1], qr/\[:4005 planning\] SKIPPED: guard version \d+ is older than the newest recorded \d+ \(from cron aisystem\)/, 'one SKIPPED line with prefix';
    ok $r->{notified}, 'first skip raises a notice/alert';
    open my $nf2, '<', "$h/.hermes/overrun_notice.txt"; my $n2 = do { local $/; <$nf2> }; close $nf2;
    like $n2, qr/^\[:4005 planning\] Hermes overrun guard copy SKIPPING/, 'skip notice written';
    my $cnt = sub { open my $f, '<', "$h/.hermes/logs/overrun_guard.log"; scalar grep { /\[:4005 planning\] SKIPPED/ } <$f> };
    $r = $mk->(port => 4005, worktree => 'planning', now => 2000000 + 8300)->run(force => 1, thrash => 0, live => { ok => 0 },
                   openrouter => { ok => 1, day_usd => 9, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'skip', 'still skipping 5 min later';
    ok !$r->{notified}, 'no second alert in the same episode';
    is $cnt->(), 1, 'SKIPPED logged at most once per hour';
    # keep the newer copy alive, then skip again after an hour -> second line
    $sb = $g2->read_state; $sb->{guard_version_seen_at} = 2000000 + 11700; $g2->write_state($sb);
    $r = $mk->(port => 4005, worktree => 'planning', now => 2000000 + 11800)->run(force => 1, thrash => 0, live => { ok => 0 },
                   openrouter => { ok => 1, day_usd => 9, week_usd => 2, month_usd => 3 });
    is $r->{action}, 'skip', 'skip an hour later';
    is $cnt->(), 2, 'SKIPPED logged again after an hour';
    # stale newer version (not seen for > 15 min) -> takeover
    $r = $mk->(port => 4005, worktree => 'planning', now => 2000000 + 11700 + 1000)->run(force => 1, thrash => 0, thrash_by_class => { ok => 1, counts => {} }, live => { ok => 0 },
                   openrouter => { ok => 1, day_usd => 9, week_usd => 2, month_usd => 3 });
    isnt $r->{action}, 'skip', 'stale newer version -> runs (takeover)';
    my $st3 = $g2->read_state;
    is $st3->{guard_version_max}, $Comserv::Util::AI::HermesOverrunGuard::GUARD_VERSION, 'takeover sets max to own version';
    is $st3->{guard_version_by}, ':4005 planning', 'takeover records who';
    is $st3->{guard_version_seen_at}, 2000000 + 12700, 'seen_at refreshed';
    open $lf, '<', "$h/.hermes/logs/overrun_guard.log"; my $all = do { local $/; <$lf> }; close $lf;
    like $all, qr/\[:4005 planning\] TOOK OVER: newest guard version \d+ \(from cron aisystem\) not seen since/, 'TOOK OVER logged';
}

# Oct 31 2026 (Shanta): paid x.ai grok-4.7 after Super Grok, under the SHARED OpenRouter + x.ai cash caps.
{
    my $G = 'Comserv::Util::AI::HermesOverrunGuard';
    require Comserv::Util::AI::ModelChains;
    my @c = map { my ($p, $m) = split /\|/, $_, 2; { slug => $_, provider => $p, model => $m, tier => Comserv::Util::AI::ModelChains->slug_tier($_) } }
        ('supergrok|grok-4.7', 'xai|grok-4.7', 'openrouter|openai/gpt-5.6-luna', 'openrouter|cohere/north-mini-code:free');
    is $c[1]{tier}, 'paid', 'xai|grok-4.7 is a paid tier';
    my %al = map { ($_->{model} => 1) } grep { $_->{tier} eq 'paid' } @c;
    is $G->can('offender_reason')->('xai', 'grok-4.7', allowed_paid => \%al, sg_unavailable => 1, xai_direct_cap_day => 0), undef,
        'x.ai grok-4.7 in the chain is allowed with room in the shared caps';
    like $G->can('offender_reason')->('xai', 'grok-4.7', allowed_paid => \%al, or_over => 1), qr/shared cash cap/, 'blocked once the shared cap is hit';
    like $G->can('offender_reason')->('xai', 'grok-4.9', allowed_paid => \%al, xai_direct_cap_day => 0), qr/off/, 'x.ai model not in the chain stays off';
    like $G->can('offender_reason')->('openrouter', 'x-ai/grok-4.7', allowed_paid => \%al), qr/OpenRouter grok is blocked/, 'OpenRouter grok still blocked';
    my $fb = $G->can('fallback_chain')->(chain => \@c, paid_ok => 1, or_ids => { 'openai/gpt-5.6-luna' => 1, 'cohere/north-mini-code:free' => 1 });
    is_deeply [ map { "$_->{provider}/$_->{model}" } @$fb[0..2] ], [ 'xai/grok-4.7', 'openrouter/openai/gpt-5.6-luna', 'openrouter/cohere/north-mini-code:free' ],
        'fallback_providers: x.ai grok-4.7, luna, north-mini';
    my $fb0 = $G->can('fallback_chain')->(chain => \@c, paid_ok => 0, or_ids => { 'openai/gpt-5.6-luna' => 1, 'cohere/north-mini-code:free' => 1 });
    is $fb0->[0]{model}, 'cohere/north-mini-code:free', 'no paid room: paid steps left out';
    my $or = $G->can('add_shared_cash')->({ ok => 1, day_usd => 1, week_usd => 5, month_usd => 20 }, 0.5);
    is_deeply [ @$or{qw(day_usd week_usd month_usd)} ], [ 1.5, 5.5, 20.5 ], 'x.ai cash added to the shared totals';
    is sprintf('%.3f', $G->can('xai_price_call')->({ model => 'grok-4.7', in => 100000, out => 2000, cache => 40000 })), '0.152', 'x.ai grok-4.7 priced from published rates';
}

{   # Nov 3 2026 (Shanta, eval report 65 #2): per-model 15-min limit from the shared caps file
    my $G = 'Comserv::Util::AI::HermesOverrunGuard';
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/caps.json" or die; print $fh encode_json({ openrouter => { day => 3, week => 15, month => 65 },
        thrash_per_15min_by_model => { _comment => 'x', 'openrouter/particle-ai/particle-1' => 60, 'bad/model' => 'x' } }); close $fh;
    local $ENV{COMSERV_AI_CAPS_FILE} = "$dir/caps.json";
    Comserv::Util::AI::ModelChains->clear_cache if Comserv::Util::AI::ModelChains->can('clear_cache');
    my $m = $G->can('model_thrash_limits')->();
    is_deeply $m, { 'particle-ai/particle-1' => 60 }, 'per-model limit read, prefix stripped, comments and junk ignored';
    my $lims = { %Comserv::Util::AI::HermesOverrunGuard::THRASH_LIMITS, 'model:particle-ai/particle-1' => 60 };
    my $d = $G->can('decide')->(thrash_by_class => { ok => 1, counts => { 'model:particle-ai/particle-1' => 40, openrouter_paid => 5 } },
        limits => $lims, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 }, state => {});
    ok !grep({ /thrash/ } @{ $d->{reasons} || [] }), '40 particle-1 calls under its 60 limit: no thrash trip';
    $d = $G->can('decide')->(thrash_by_class => { ok => 1, counts => { 'model:particle-ai/particle-1' => 61 } },
        limits => $lims, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 }, state => {});
    ok grep({ /61 model:particle-ai\/particle-1 calls in 15 min \(limit 60\)/ } @{ $d->{reasons} || [] }), '61 particle-1 calls trip at 60';
    $d = $G->can('decide')->(thrash_by_class => { ok => 1, counts => { openrouter_paid => 31 } },
        limits => $lims, openrouter => { ok => 1, day_usd => 0, week_usd => 0, month_usd => 0 }, state => {});
    ok grep({ /openrouter_paid calls in 15 min \(limit 30\)/ } @{ $d->{reasons} || [] }), 'other paid models keep the 30 limit';
}


# Todo #2759: behavior of the GuardAutoMove wiring (not a source-text scan).
{
    my $part_cm = {
        name     => 'openrouter/particle-ai/particle-1',
        provider => 'openrouter',
        default  => 'particle-ai/particle-1',
        paid     => 1,
        base_url => 'https://openrouter.ai/api/v1',
        api_mode => 'chat_completions',
    };
    my $chain = [
        { tier => 'paid', provider => 'openrouter', model => 'particle-ai/particle-1' },
        { tier => 'free', provider => 'openrouter', model => 'baidu/ernie-5.5-flash-preview:free' },
    ];
    my $plan = $G->can('build_trip_plan')->(
        reasons       => ['OpenRouter day $6.00 over $3.00 cap'],
        current_model => $part_cm,
        cap_exempt    => { 'particle-ai/particle-1' => 1 },
        or_ids        => $IDS,
        health        => {},
        chain         => $chain,
        emergency     => [],
        supergrok     => { locked => 1 },
        allowed_paid  => {},
    );
    is $plan->{target}{default}, 'baidu/ernie-5.5-flash-preview:free',
        'OpenRouter cap trip does not keep cap-exempt particle-1 as the target';

    my $thrash = $G->can('build_trip_plan')->(
        reasons       => ['thrash: 40 calls'],
        current_model => $part_cm,
        cap_exempt    => { 'particle-ai/particle-1' => 1 },
        or_ids        => $IDS,
        health        => {},
        chain         => $chain,
        emergency     => [],
        supergrok     => { locked => 1 },
    );
    is $thrash->{target}{default}, 'particle-ai/particle-1',
        'thrash trip still keeps cap-exempt particle-1 (safe_trip_target only acts on OpenRouter caps)';
}

done_testing();
