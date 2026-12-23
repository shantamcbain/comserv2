package Comserv::Model::AI2::Router;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)

use Try::Tiny;
use JSON qw(encode_json decode_json);

use Comserv::Util::Logging;
use Comserv::Util::ModelCatalog;
use Comserv::Util::AI::ModelChains;
use Comserv::Util::AI::ModelHealth;
use Time::HiRes ();

extends 'Catalyst::Model';

has 'logging' => (
    is      => 'ro',
    lazy    => 1,
    default => sub { Comserv::Util::Logging->instance },
);

# ============================================================# AI2::Router — OpenRouter-style automatic model/provider switching.
#
# Single brain that decides, for a given request, which provider + model
# to use. Logic ported from v1 (Model::AI::Chat::_select_provider_and_model,
# Controller::AI::_select_model_for_context, Controller::AI::_get_current_ollama_config)
# and consolidated here so the controller stays thin.
#
# Fallback chain (like OpenRouter): try the user's explicit selection, then
# a context-appropriate default, then a generic fallback — preferring local
# Ollama when available to keep cost at zero, escalating to x.ai/OpenRouter
# for capability gaps.
# ============================================================
# -------------------------------------------------------------------
# Provider detection from a requested model name
# -------------------------------------------------------------------
sub _detect_provider {
    my ($self, $requested_model) = @_;
    return ('ollama', $requested_model) unless $requested_model;

    my $bare = $requested_model;
    my $prefix = '';
    # Wire format is normally "provider|model". Also accept "provider/model"
    # for first-party provider names — OpenRouter-style slash otherwise leaks
    # "supergrok/grok-4.6" into the external hop as a literal model id
    # (CSC-20260914-4380 → OpenRouter 400 invalid model).
    if ($bare =~ s/^(supergrok|grok-oauth|grok|ollama|openrouter|external)[|\/]//i) {
        $prefix = lc($1);
    }
    elsif ($bare =~ s/^([^|]+)\|//) {
        $prefix = lc($1);
    }
    # 2026-10-15: deepseek-v4-pro is never used; map to the coding chain's first free step.
    return ('openrouter', Comserv::Util::AI::ModelChains->first_free_model(undef, 'coding')) if $bare =~ /deepseek-v4-pro/i;
    if ($prefix eq 'supergrok' || $prefix eq 'grok-oauth') {
        $bare =~ s/^x-ai\///i;
        return ('supergrok', $bare);
    }
    # Grok-named models NEVER go through OpenRouter (that bills OpenRouter).
    # SuperGrok (prepaid weekly) is the grok hop. xAI pay-per-token is only
    # the explicit "grok|" prefix when SuperGrok is unavailable (select_model).
    if ($bare =~ /^(?:x-ai\/)?grok/i) {
        $bare =~ s/^x-ai\///i;
        if ($prefix eq 'openrouter' || $prefix eq 'external') {
            return ('supergrok', $bare);
        }
        if ($prefix eq 'grok') {
            return ('grok', $bare);
        }
        return ('supergrok', $bare);
    }
    if ($prefix eq 'grok') {
        return ('grok', $bare);
    }
    if ($prefix eq 'openrouter' || $prefix eq 'external' || $bare =~ m{/}) {
        # AIMPS #2036: report the concrete provider, not the generic bucket
        # "external". Legacy wire prefix "external|" still means OpenRouter.
        return ('openrouter', $bare);
    }
    if ($requested_model =~ m{/}) {
        return ('openrouter', $requested_model);
    }
    # Ollama tags are name:tag (llama3.1:8b, phi4:14b). OpenRouter ids use
    # org/model. The old /^(llama3|...)/i match sent local llama3* tags to
    # OpenRouter → 400 "is not a valid model ID" (audit todo 2308).
    if ($prefix eq 'ollama' || ($bare =~ /:/ && $bare !~ m{/})) {
        return ('ollama', $bare);
    }
    if ($requested_model =~ /^(gpt|claude|mixtral|groq|openrouter|or-|tencent)/i) {
        return ('openrouter', $requested_model);
    }
    return ('ollama', $requested_model);
}

# -------------------------------------------------------------------
# Context-preference table — first installed match wins (OpenRouter-style).
# Ported from Controller::AI::_select_model_for_context.
# -------------------------------------------------------------------
my %CONTEXT_PREFS = (
    # Chat-capable installs only (gemma4-64k, qwen2.5-coder). Decision-only
    # tags (tev1/nimble/clef-flash) go through DecisionRank / Provider::decide,
    # never chat prefs — they reject /api/chat.
    chat        => ['gemma4-64k', 'gemma4', 'qwen2.5-coder', 'qwen2.5'],
    helpdesk    => ['gemma4-64k', 'gemma4', 'qwen2.5-coder', 'qwen2.5'],
    ency        => ['gemma4-64k', 'qwen2.5-coder', 'gemma4', 'qwen2.5'],
    bmaster     => ['gemma4-64k', 'qwen2.5-coder', 'gemma4', 'qwen2.5'],
    csc         => ['gemma4-64k', 'gemma4', 'qwen2.5-coder', 'qwen2.5'],
    general     => ['gemma4-64k', 'gemma4', 'qwen2.5-coder'],
    navigation  => ['gemma4-64k', 'gemma4', 'qwen2.5-coder'],
    simple      => ['gemma4-64k', 'gemma4', 'qwen2.5-coder'],
    code        => ['qwen2.5-coder', 'gemma4-64k', 'gemma4'],
    developer   => ['qwen2.5-coder', 'gemma4-64k'],
    docker      => ['gemma4-64k', 'qwen2.5-coder', 'gemma4'],
    # Editor agents (from ai2/editor dropdown): analyze = root cause/short plan (can be lighter),
    # programming = code work (prefer coder models or higher tier), documentation = plans/docs.
    analyze     => ['gemma4-64k', 'gemma4', 'qwen2.5-coder'],
    programming => ['qwen2.5-coder', 'gemma4-64k', 'gemma4'],
    documentation => ['gemma4-64k', 'qwen2.5-coder', 'gemma4', 'qwen2.5'],
);

my %ROLE_TO_CONTEXT = (
    helpdesk => 'helpdesk',
    ency     => 'ency',
    encycl   => 'ency',
    bmaster  => 'bmaster',
    beekeep  => 'bmaster',
    apiary   => 'bmaster',
    csc      => 'csc',
    code     => 'code',
    developer=> 'developer',
    docker   => 'docker',
    nav      => 'navigation',
    navagent => 'navigation',
);

# Read-only accessor for the context-preference table (used by the
# /ai2/diagnostics snapshot so the routing brain's choices are visible).
sub context_prefs {
    my ($self) = @_;
    return { %CONTEXT_PREFS };
}

sub _context_for {
    my ($self, $agent_id) = @_;
    $agent_id //= 'general';
    my $ctx = lc($agent_id);
    $ctx = 'helpdesk' if $ctx =~ /helpdesk/;
    $ctx = 'code'     if $ctx =~ /code|developer|starcoder|programming/;
    $ctx = 'bmaster'  if $ctx =~ /bmast|beekeep|apiar/;
    $ctx = 'csc'      if $ctx =~ /^csc$/;
    $ctx = 'ency'     if $ctx =~ /^ency$/;
    $ctx = 'docker'   if $ctx =~ /docker/;
    $ctx = 'navigation' if $ctx =~ /nav/;
    $ctx = 'analyze' if $ctx =~ /analyze/;
    $ctx = 'documentation' if $ctx =~ /documentation|doc/;
    $ctx = 'general'  unless exists $CONTEXT_PREFS{$ctx};
    return $ctx;
}

# classify_prompt_for_routing($c, $prompt, %ctx) -> { tier => 'supergrok'|'paid'|'free',
#   complexity => 'low|med|high', domain => '...', use_supergrok => 0|1, notes => '...' }
# Uses agent/phase from ctx + prompt keywords (rule based). If a cheap local Ollama
# "evaluation" model is available (newly installed small/fast one), it will call it
# with a classification prompt for structured mapping. This lets the router decide
# initial model instead of client forcing the weakest free for "analyze"/evaluation.
# Respects agent selection (analyze/programming/documentation from editor dropdown).
# In-process LLM-classify cache (per Starman worker). Advisory only.
my %_LLM_CL_CACHE;
my $_LLM_CL_TTL = 600;

# Short, clearly general questions do not need a blocking Ollama generate
# to pick a routing tier. Intent intercepts (ticket / todo / page / nav)
# are rule-based in ChatIntent and Controller::AI2 and run before model
# select — this skip must not swallow those prompts. Callers that already
# know the route (Git suggest_message, editor coding agents, a user-picked
# model) also skip via no_llm_classify / coding_ctx / user_picked.
sub _plain_general_skip_llm {
    my ($self, $prompt, $ctx) = @_;
    $ctx ||= {};
    return 1 if $ctx->{user_picked};
    my $p = defined $prompt ? $prompt : '';
    $p =~ s/^\s+|\s+$//g;
    return 0 unless length $p;
    return 0 if length $p > 160;
    require Comserv::Model::AI2::ChatIntent;
    return 0 if Comserv::Model::AI2::ChatIntent::looks_like_todo_create($p);
    return 0 if Comserv::Model::AI2::ChatIntent::looks_like_todo_open($p);
    return 0 if Comserv::Model::AI2::ChatIntent::looks_like_helpdesk_ticket_create($p);
    return 0 if Comserv::Model::AI2::ChatIntent::looks_like_page_create($p);
    return 0 if $p =~ /\b(take me to|go to|navigate to|open the|show me the page|where is the)\b/i;
    return 0 if $p =~ /\b(implement|refactor|patch|stack trace|traceback|pull request)\b/i;
    return 1 if length $p <= 120 && $p =~ /\?/;
    return 1 if length $p <= 80;
    return 0;
}

sub _apply_llm_classify_data {
    my ($self, $tier_r, $complexity_r, $domain_r, $use_sg_r, $notes_r, $data) = @_;
    return unless $data && ref $data eq 'HASH';
    if (($data->{tier} // '') =~ /^(supergrok|paid|free)$/) {
        $$tier_r = $data->{tier};
    }
    my %rank = (low => 1, med => 2, high => 3);
    my $want = lc($data->{complexity} // '');
    if ($rank{$want} && $rank{$want} > $rank{$$complexity_r // 'med'}) {
        $$complexity_r = $want;
    }
    $$domain_r = $data->{domain} if $data->{domain};
    $$use_sg_r = $data->{use_sg} ? 1 : 0 if exists $data->{use_sg};
    return;
}

sub classify_prompt_for_routing {
    my ($self, $c, $prompt, %ctx) = @_;
    my $p = lc($prompt // '');
    my $agent = lc($ctx{agent_id} // $ctx{agent} // '');
    my $phase = lc($ctx{phase} // '');
    my $notes = '';

    # Per-stage timing (todo #2739). The popup took 154s on 2026-11-15 and the
    # log showed ollama_resolve_host then 152s of silence before select_model
    # logged anything — this classifier was the black hole. Record every stage
    # so the slow one is named instead of guessed.
    my $t_cls_start = Time::HiRes::time();
    my $t_mark      = $t_cls_start;
    my @cls_stages;
    my $mark = sub {
        my ($name) = @_;
        my $now = Time::HiRes::time();
        push @cls_stages, sprintf('%s=%.0fms', $name, ($now - $t_mark) * 1000);
        $t_mark = $now;
        return $now - $t_cls_start;
    };

    # Rule-based from agent + phase + keywords (fast, no tokens).
    my $tier = 'free';
    my $complexity = 'med';
    my $domain = 'general';
    my $use_sg = 0;

    if ($agent =~ /analyze/) {
        $domain = 'analysis';
        $tier = 'free';  # default cheap for root-cause
        $notes .= 'analyze agent favors sufficient free; ';
    } elsif ($agent =~ /programming|code/) {
        $domain = 'code';
        $complexity = 'high' if $p =~ /implement|fix|write|complex|bug|refactor/;
        $tier = 'paid' if $complexity eq 'high';
        $notes .= 'programming agent; ';
    } elsif ($agent =~ /documentation|doc/) {
        $domain = 'docs';
        $tier = 'free';
        $notes .= 'documentation agent; ';
    } elsif ($agent =~ /investigat|research|find.*(log|git|code)|cheap.*(find|search)|investigator/) {
        $tier = 'free';
        $notes .= 'investigator mode: forcing cheap/free model for cost-effective search; ';
        $complexity = 'low';  # keep it cheap
    }

    if ($phase =~ /implement|plan/) {
        $complexity = 'high' if $complexity ne 'high';
        $tier = 'paid' if $tier eq 'free' && $p =~ /\b(code|fix|implement|patch)\b/;
    }
    if ($phase =~ /analyze|clarify/) {
        $tier = 'free' unless $complexity eq 'high';
    }

    if ($p =~ /\b(root cause|deep analysis|evaluate|review|why|how does|how do (?:we|i)|change|update|add|make|complex)\b/) {
        $complexity = 'high';
        $notes .= 'high complexity keywords; ';
    }
    if ($p =~ /\b(simple|quick|list|explain briefly)\b/) {
        $complexity = 'low';
    }

    # Check SuperGrok guard early for allotment.
    # For editor agents (programming/analyze/documentation), mark supergrok available
    # and prefer it when the guard says daily allotment remains and key resolves.
    my $guard = $self->supergrok_guard($c);
    $mark->('sg_guard');
    my $sg_available = !$guard->{locked} && $self->_external_default_available($c, 'supergrok|grok-4.7');
    $mark->('ext_avail');
    if ($sg_available) {
        # Nov 8 2026: SuperGrok is its own prepaid allowance; OpenRouter spend no
        # longer decides it (its guard + pacing do). Real questions (TaskTier) and
        # page questions qualify alongside high complexity. Who may USE it is
        # still the roles-only route_override_allowed check in select_model.
        require Comserv::Util::AI::TaskTier;
        my $substantive = $ctx{page_question} || Comserv::Util::AI::TaskTier->is_substantive($prompt);
        if ($complexity eq 'high' || $substantive || $agent =~ /programming|code/ || $phase =~ /implement/ || $agent =~ /analyze|documentation/) {
            $use_sg = 1;
            $tier = 'supergrok';
            $notes .= 'supergrok available (guard ok) and suitable; ';
        } else {
            $notes .= "skipping supergrok: complexity=$complexity, not a substantive question; ";
        }
    } else {
        $notes .= 'skipping supergrok: ' . ($guard->{locked} ? 'guard locked (' . ($guard->{reason} // 'allowance') . ')' : 'credential or model not available') . '; ';
    }

    # Early OpenRouter / daily quota check (symmetric to supergrok guard).
    # If over soft daily cap (or credits low), force free tier and record warning.
    # This makes the aisystem switch and can surface a system warning to the user.
    my $or_spend = eval { $self->openrouter_spend($c) } || {};
    $mark->('or_spend');
    my $or_over = 0;
    # Shared cap file (~/.comserv/ai_caps.json) via ModelChains. The old
    # hardcoded $1.65 marked OpenRouter exhausted while the live day cap is $3.
    my $chains_ld = eval { Comserv::Util::AI::ModelChains->load($c) };
    $mark->('chains');
    my $day_cap = ($chains_ld && Comserv::Util::AI::ModelChains->knob($chains_ld, 'openrouter_soft_cap_day_usd')) || 3;
    if ($or_spend->{ok}) {
        if (($or_spend->{day} || 0) >= $day_cap) {
            $or_over = 1;
            # OpenRouter cap limits OpenRouter paid use only, not SuperGrok.
            $tier = 'free' unless $use_sg;
            $notes .= 'openrouter daily cap reached — no paid OpenRouter; ';
        }
    }
    if ($guard->{locked}) {
        $tier = 'free' if $tier ne 'free';
        $use_sg = 0;
        $notes .= 'supergrok guard locked — forcing free; ';
    } else {
        # Reserve for critical calls: if close to daily cap, force free except high priority
        my $used = $guard->{used_today} // 0;
        my $cap  = $guard->{daily_cap} // 100;
        if ($used >= ($cap - 3)) {  # keep ~3% reserve
            if ($agent !~ /critical|admin|helpdesk|urgent/) {
                $tier = 'free';
                $use_sg = 0;
                $notes .= 'near daily cap (reserve for critical) — forcing free; ';
            } else {
                $notes .= 'near cap but critical agent allowed; ';
            }
        }
    }

    # 2026-11-16 (Shanta: "the first obvious problem route is using north instead
    # of grok"): the rules above decide SuperGrok for every editor agent
    # (programming/analyze/documentation). A small local classifier
    # (qwen2.5vl:3b) must NOT be able to undo that — it was returning
    # use_supergrok=false and pushing the editor to cohere/north-mini-code:free.
    # It may still set complexity/domain and choose between paid and free inside
    # OpenRouter, but only the guard/credential check below may refuse SuperGrok.
    my $sg_ruled = $use_sg;

    # Optional: use a new local Ollama eval/classifier model if reachable (cheap, no $).
    # Looks for a small/fast one (e.g. user-installed eval-tuned qwen/phi/gemma variant).
    # Falls back to rules if not.
    #
    # WARNING (todo #2739): this is a blocking /api/chat generate. Ollama::chat uses
    # a 120s (warm) / 480s (cold) UA timeout and there is no per-call budget, so on a
    # busy workstation one classification can hold the caller for minutes. Callers
    # that must not block (e.g. rendering a page) pass no_llm_classify => 1.
    my $used_llm_classify = 0;
    # A coding/editor request never needs the LLM classifier: the agent already
    # names the domain and ModelPick walks the Hermes chain anyway (todo #2564).
    # 125s of Ollama generate used to be spent here on an editor Send.
    require Comserv::Model::AI2::ModelPick;
    my $coding_ctx = Comserv::Model::AI2::ModelPick->is_coding_agent($agent) ? 1 : 0;
    my $plain_general = (!$ctx{force_llm_classify} && $self->_plain_general_skip_llm($prompt, \%ctx)) ? 1 : 0;
    if ($ctx{no_llm_classify} || $coding_ctx || $plain_general) {
        $notes .= $coding_ctx
            ? 'llm-classify skipped (coding agent ' . $agent . '); '
            : $ctx{no_llm_classify}
                ? 'llm-classify skipped (no_llm_classify); '
                : 'llm-classify skipped (short general prompt); ';
    } else {
    # In-process cache: identical prompt+agent+phase should not pay another
    # Ollama generate in the same worker (Chat.pm used to call this twice).
    my $ckey = join("\x1f", $agent, $phase, substr($prompt || '', 0, 400));
    my $cached = (!$ctx{force_llm_classify} && $_LLM_CL_CACHE{$ckey} && (time - $_LLM_CL_CACHE{$ckey}{at}) < $_LLM_CL_TTL)
        ? $_LLM_CL_CACHE{$ckey} : undef;
    if ($cached) {
        $self->_apply_llm_classify_data(\$tier, \$complexity, \$domain, \$use_sg, \$notes, $cached);
        $notes .= 'llm-classify cache hit; ';
    } else {
    eval {
        # Hard 2s ceiling: the classifier is advisory. The old 5s alarm still
        # let a successful local generate cost ~5s (Nov 24 suggest_message
        # ollama_classify_chat=4981ms). Safe default is the rule-based verdict.
        local $SIG{ALRM} = sub { die "classify timeout after 2s\n" };
        alarm 2;
        my $ollama = $c->model('AI2::Provider::Ollama');
        my ($host, $port) = $ollama->resolve_host($c) if $ollama && $ollama->can('resolve_host');
        $mark->('ollama_resolve');
        if ($ollama && $ollama->check_connection($c, $host, $port)) {
            # Pick a small local model for classification (prefer any :small or known fast).
            my $models = $ollama->list_models($c, $host, $port) || [];
            $mark->('ollama_list');
            my $clf_model;
            for my $m (@$models) {
                my $name = ref($m) ? ($m->{name}||'') : $m;
                next unless $name && $self->_is_chat_model($name);
                if ($name =~ /eval|classifier|small|mini|3b|1b|qwen2\.5:3|phi4:mini|gemma.*2b/i) {
                    $clf_model = $name; last;
                }
            }
            $clf_model ||= 'phi4:mini' if grep { /phi4/i } map { ref($_)?($_->{name}||'') : $_ } @$models;
            $clf_model ||= ($models->[0] ? (ref($models->[0]) ? $models->[0]->{name} : $models->[0]) : undef);

            if ($clf_model) {
                my $classify_prompt = "Classify this AI request for routing tier.\n" .
                    "Agent: $agent Phase: $phase\n" .
                    "Request: " . substr($prompt||'',0,400) . "\n\n" .
                    "Return ONLY compact JSON: {\"tier\":\"supergrok|paid|free\",\"complexity\":\"low|med|high\",\"domain\":\"code|analysis|docs|general\",\"use_supergrok\":true|false,\"notes\":\"short reason\"}";
                my $resp = $ollama->chat($c, messages => [
                    {role=>'system', content=>'You are a fast request classifier. Output only JSON.'},
                    {role=>'user', content=>$classify_prompt}
                ], model => $clf_model, host=>$host, port=>$port, timeout => 2);
                alarm 0;   # classifier answered (or died) — never let the alarm fire later
                $mark->('ollama_classify_chat');
                if ($resp && $resp->{success} && $resp->{response}) {
                    my $json = $resp->{response};
                    $json =~ s/.*?(\{.*\}).*/$1/s;  # crude extract
                    my $data = eval { JSON->new->decode($json) } || {};
                    if ($data->{tier}) {
                        $tier = $data->{tier} if $data->{tier} =~ /^(supergrok|paid|free)$/;
                        # Complexity is a property of the TASK, not of the budget.
                        # The eval model is small and tends to answer "low"; it may
                        # raise the rule-based value but must never lower it
                        # (todo #2564: a guard-locked day reported complexity=low
                        # for a coding task with high-complexity keywords).
                        my %rank = (low => 1, med => 2, high => 3);
                        my $want = lc($data->{complexity} // '');
                        if ($rank{$want} && $rank{$want} > $rank{$complexity}) {
                            $complexity = $want;
                        }
                        elsif ($rank{$want} && $rank{$want} < $rank{$complexity}) {
                            $notes .= "llm said complexity=$want, kept $complexity (task, not budget); ";
                        }
                        $domain = $data->{domain} if $data->{domain};
                        $use_sg = $data->{use_supergrok} ? 1 : 0;
                        $notes .= 'llm-classified(' . ($clf_model||'local') . '); ';
                        $used_llm_classify = 1;
                        $_LLM_CL_CACHE{$ckey} = {
                            at => time, tier => $tier, complexity => $complexity,
                            domain => $domain, use_sg => $use_sg,
                        };
                    }
                }
            }
        }
    };
    alarm 0;   # belt-and-braces: a died classify must not leave SIGALRM pending
    if ($@) {
        $notes .= 'llm-classify skipped (' . substr($@,0,60) . '); ';
    }
    }   # end cache miss
    }   # end else: LLM-classifier branch (skipped for coding / no_llm / short general)

    # Keep the rule-based SuperGrok decision for editor/code work: the local
    # classifier is a routing hint for paid-vs-free, not permission to drop Grok.
    if ($sg_ruled && ($agent =~ /programming|coding|code|analyze|documentation/)) {
        $use_sg  = 1;
        $tier    = 'supergrok';
        $notes  .= 'llm classifier cannot downgrade grok for editor agents; ';
    }

    # One timing line per classification: names the stage that actually cost time
    # (todo #2739 — the popup stall was invisible because nothing logged between
    # ollama_resolve_host and select_model).
    my $cls_total_ms = (Time::HiRes::time() - $t_cls_start) * 1000;
    if ($c && ref $c) {
        $self->logging->log_with_details($c,
            ($cls_total_ms >= 3000 ? 'warn' : 'info'), __FILE__, __LINE__,
            'ai2_classify_timing',
            sprintf('total=%.0fms agent=%s phase=%s llm_classify=%s stages=[%s]',
                $cls_total_ms, $agent, $phase, $used_llm_classify ? 1 : 0,
                join(' ', @cls_stages)));
    }

    return {
        tier => $tier,
        complexity => $complexity,
        domain => $domain,
        use_supergrok => $use_sg,
        agent => $agent,
        phase => $phase,
        notes => $notes,
        used_llm => $used_llm_classify,
        openrouter_over_daily => $or_over,
        supergrok_locked => $guard->{locked} ? 1 : 0,
        quota_warning => ($or_over || $guard->{locked}) ? 'Daily quota reached — switched to free/cheap tier' : '',
        suggested_next_model => ($or_over || $guard->{locked}) ? ('openrouter/' . Comserv::Util::AI::ModelChains->first_free_model($c, 'coding')) : '',
    };
}

# Strip embeddings/rerankers/tts/decision-only tags to avoid 400s from
# non-chat models. tev1/nimble/clef-flash are Ollama 0.35+ systemone
# decision models (Today's Focus / ticket sort) — they reject /api/chat.
sub _is_chat_model {
    my ($self, $name) = @_;
    return 0 unless defined $name && length $name;
    return 0 if $name =~ /embed|rerank|bge|nomic|clip|whisper|tts/i;
    return 0 if $name =~ /^(?:tev1|nimble|clef-flash)(?::|$)/i;
    return 1;
}

# The Router identifies external models as "provider|slug" (e.g.
# "openrouter|tencent/hy3"). Providers want the BARE slug ("tencent/hy3"),
# not the prefixed form — sending "openrouter|tencent/hy3" to OpenRouter's API
# returns HTTP 400 "not a valid model ID". Strip the prefix once, here, so
# every caller (dispatch_chat, Chat::process) hands the provider a clean id.
sub _bare_model {
    my ($self, $model) = @_;
    return $model unless defined $model;
    # Drop leading "provider|" or accidental "provider/" for first-party names
    # (CSC-20260914-4380: "supergrok/grok-4.6" must become bare "grok-4.6").
    $model =~ s/^(?:supergrok|grok-oauth|grok|ollama|openrouter|external)[|\/]//i;
    $model =~ s/^[^|]+\|//;   # drop any other leading "provider|"
    return $model;
}

# True when the given "provider|model" external default can actually be served:
# an API key/secret resolves for that provider AND the model appears in its live
# catalog. Avoids silently defaulting to a model that will 401/404 — in which
# case we fall through to the local Ollama preference below.
sub _external_default_available {
    my ($self, $c, $external) = @_;
    return 0 unless $external && $external =~ /^([^|]+)\|(.+)$/;
    my ($svc, $model) = ($1, $2);

    my $cls = { grok => 'AI2::Provider::Grok', supergrok => 'AI2::Provider::Grok',
                openrouter => 'AI2::Provider::OpenRouter' }->{$svc};
    return 0 unless $cls;
    my $prov = try { $c->model($cls) } catch { undef };
    return 0 unless $prov && $prov->can('_resolve_api_key');

    # Key must resolve (k8s secret / env / DBEncy UserApiKeys).
    my $key = try { $prov->_resolve_api_key($c, undef, ($svc eq 'openrouter' ? (guest => 1) : ())) } catch { undef };
    return 0 unless $key;

    # Model must exist in the live catalog (skip the network check if the
    # provider lacks list_models, e.g. some thin wrappers — then trust the key).
    return 1 unless $prov->can('list_models');
    my $listed = try { $prov->list_models($c) } catch { undef };
    return 1 unless $listed && $listed->{success} && $listed->{models};
    my %ids = map { ($_->{id} // '') => 1 } @{$listed->{models}};
    return $ids{$model} ? 1 : 0;
}

# -------------------------------------------------------------------
# select_model — the core routing decision.
#
#   $ctx keys: agent_id, page_context, requested_model, can_select,
#              installed_models (array of names/hashes), default_model
#
# Returns ($provider, $model) — provider is one of
# ollama|grok|supergrok|openrouter (never the generic bucket "external").
# -------------------------------------------------------------------
# route_override_allowed($c): admin/developer/editor roles only. Fails closed.
# TODO: paid-member entitlement deferred pending Shanta's policy on what counts
# as paid (plan models, grace, expiry). Do not infer it from ai_models_allowed.
sub route_override_allowed {
    my ($self, $c) = @_;
    my $ok = eval {
        my $s = $c->session || {};
        my $roles = $s->{roles} // [];
        $roles = [ split /\s*,\s*/, $roles ] unless ref $roles;
        (grep { defined && /^(admin|developer|editor)$/i } @$roles) ? 1 : 0;
    };
    return $ok ? 1 : 0;
}

# Task tier + weak-model list live in Util::AI::TaskTier (kept out of this large file).
require Comserv::Util::AI::TaskTier;
our $WEAK_MODEL_RE = $Comserv::Util::AI::TaskTier::WEAK_MODEL_RE;
sub is_substantive_prompt { return Comserv::Util::AI::TaskTier->is_substantive($_[0]) }

# _ollama_has($c, $model): reachable Ollama host lists this tag.
sub _ollama_has {
    my ($self, $c, $model) = @_;
    my $ol = eval { $c->model('AI2::Provider::Ollama') } or return 0;
    my ($h, $p) = eval { $ol->resolve_host($c) };
    return 0 unless $h && eval { $ol->check_connection($c, $h, $p) };
    my $list = eval { $ol->list_models($c, $h, $p) } || [];
    return (grep { (ref $_ ? ($_->{name} // '') : $_) eq $model } @$list) ? 1 : 0;
}

# capable_chain_pick($c) -> [provider, model] or undef. First chain_coding step
# that is not weak, not removed, circuit not open, and actually servable.
sub capable_chain_pick {
    my ($self, $c, %o) = @_;
    require Comserv::Util::AI::ModelChains;
    require Comserv::Util::AI::ModelHealth;
    my $ld = $o{chains} || Comserv::Util::AI::ModelChains->load($c);
    my $health = $o{health} || eval { Comserv::Util::AI::ModelHealth->new(path => Comserv::Util::AI::ModelHealth->default_path($c)) };
    my $states = $health ? (eval { $health->state_all->{models} } || {}) : {};
    require Comserv::Util::AI::FreeModel;
    my $paid_ok = exists $o{paid_ok} ? ($o{paid_ok} ? 1 : 0) : $self->route_override_allowed($c);
    for my $slug (Comserv::Util::AI::ModelChains->chain($ld, 'coding')) {
        my ($prov, $model) = split /\|/, $slug, 2;
        next unless $prov && $model;
        next if $model =~ $WEAK_MODEL_RE;
        next if (($states->{$slug} || {})->{state} // 'closed') eq 'open';
        # Code Guard: paid steps only for roles allowed by route_override_allowed
        # (availability / an API key is not permission). Others: free/local only.
        unless (Comserv::Util::AI::FreeModel->is_free_step($prov, $model)) {
            next unless $paid_ok;
        }
        if ($prov eq 'ollama') {
            next if $model eq 'auto';
            my $up = $o{ollama_up} // eval { $self->_ollama_has($c, $model) };
            next unless $up;
            return [ 'ollama', $model ];
        }
        next unless $prov eq 'openrouter';
        next unless $o{available} ? $o{available}->($slug) : $self->_external_default_available($c, $slug);
        return [ 'openrouter', $model ];
    }
    return undef;
}

sub select_model {
    my ($self, $c, %ctx) = @_;

    # Every hop must carry the request's agent+phase (todo #2564). Helpers that
    # re-select — Router::dispatch_chat, GitFix, focus-tune — used to arrive with
    # neither, so the pick logged agent=(none) and the coding guard was lost.
    # The controller stashes the request context once; inherit it here.
    if ($c && ref $c && $c->can('stash')) {
        my $req_ctx = eval { $c->stash->{ai2_agent_ctx} } || {};
        if (ref $req_ctx eq 'HASH') {
            if ((!defined $ctx{agent_id} || $ctx{agent_id} eq '') && $req_ctx->{agent_id}) {
                $ctx{agent_id} = $req_ctx->{agent_id};
            }
            if ((!defined $ctx{phase} || $ctx{phase} eq '') && $req_ctx->{phase}) {
                $ctx{phase} = $req_ctx->{phase};
            }
        }
    }

    my $requested   = $ctx{requested_model};
    my $installed   = $ctx{installed_models} // [];
    my $default     = $ctx{default_model};
    my $agent_id    = $ctx{agent_id} // $ctx{page_context} // 'general';
    my $context_key = $self->_context_for($agent_id);
    my $phase       = $ctx{phase} // '';
    my $prompt      = $ctx{prompt} // '';  # for classification if passed

    # Run question mapping / classification (agent selection + prompt + phase).
    # This is the core of the upgrade: map to Supergrok (daily OK?), paid available,
    # or free if it will do the job without spending.
    my $cl = $self->classify_prompt_for_routing($c, $prompt, agent_id => $agent_id, phase => $phase, %ctx);
    eval { $c->stash->{ai2_route_cl} = $cl } if ref $c;   # Chat.pm reads fallback_reason
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'select_model',
        sprintf("classify tier=%s use_sg=%s agent=%s phase=%s complexity=%s sg_available=%s or_over=%s sg_locked=%s quota_note=%s notes=%s",
            $cl->{tier} // '', $cl->{use_supergrok} // 0, $agent_id, $phase, $cl->{complexity} // '', 
            ($self->_external_default_available($c, 'supergrok|grok-4.7') ? 1 : 0),
            $cl->{openrouter_over_daily} // 0, $cl->{supergrok_locked} // 0,
            ($cl->{quota_warning} || ''), substr($cl->{notes} // '', 0, 100)));

    # 1) A real user pick wins unless we are being asked to route.
    #    Grok-named models use SuperGrok (weekly prepaid) when that
    #    credential exists — never OpenRouter Grok, never xAI pay-per-token first.
    #    The editor cheap-pin is not a user pick. route=auto|escalate means
    #    choose from the live SuperGrok / OpenRouter / Ollama lists.
    #    Editor analyze/plan/clarify still honours an explicit cheap retry
    #    (gemma-4-31b:free is sent by chat.js). Implement ignores cheap pins
    #    so the SuperGrok guard below can run.
    my $route_auto = ($ctx{route} || '') =~ /^(auto|escalate)$/;
    my $auto_pin = 0;
    if ($requested) {
        require Comserv::Model::AI2::ModelPick;
        $auto_pin = Comserv::Model::AI2::ModelPick->is_auto_pin($requested);
    }
    # ONE definition of "editor agent" (ChatIntent::is_editor_agent). Router had
    # its own copy of this regex and the two drifted (skill: keep one definition).
    # Nov 21 2026: load it here; without this the Router died in tests (no plan).
    require Comserv::Model::AI2::ChatIntent;
    my $is_editor_agent = Comserv::Model::AI2::ChatIntent::is_editor_agent($agent_id) ? 1 : 0;
    my $is_cheap_default = ($requested // '') =~ /cohere\/north-mini|gemma-4-31b-it:free|nemotron-3\.5-lightning:free|north-mini-code:free/i;
    my $editor_read_phase = ($is_editor_agent && lc($phase // '') =~ /^(analyze|plan|clarify)$/) ? 1 : 0;
    my $ignore_cheap = ($auto_pin && !$ctx{user_picked})
        || ($is_editor_agent && $is_cheap_default && !$editor_read_phase);
    # Nov 8 2026: the classifier verdict must reach the call. When it chose
    # SuperGrok and the guard + credential allow it, a widget default (not a
    # real user pick) no longer overrides it, and ModelPick does not run.
    my $sg_guard = $self->supergrok_guard($c) || {};
    my $sg_avail = $self->_external_default_available($c, 'supergrok|grok-4.7') ? 1 : 0;
    my $sg_want  = ($cl->{use_supergrok} || ($cl->{tier} // '') eq 'supergrok') ? 1 : 0;
    # Nov 8 2026 (Shanta): override only for admin/developer/editor
    # (paid-member entitlement deferred, see route_override_allowed). Everyone else keeps the
    # previous routing (widget default / ModelPick).
    $sg_want = 0 if $sg_want && !$self->route_override_allowed($c);
    my $sg_ok    = $sg_want && !$sg_guard->{locked} && !$cl->{supergrok_locked} && $sg_avail;
    if ($sg_want && !$sg_ok) {
        $cl->{fallback_reason} = $sg_guard->{locked} || $cl->{supergrok_locked}
            ? 'SuperGrok allowance is used up' : 'SuperGrok is not available right now';
    }
    if ($requested && $requested !~ /^(auto|router|let.?router|'')$/i
        && !$route_auto && !$ignore_cheap
        && !($sg_ok && !$ctx{user_picked})
        # a weak widget default (not a real pick) does not answer substantive work
        && !(!$ctx{user_picked} && $requested =~ $WEAK_MODEL_RE && is_substantive_prompt($prompt))) {
        my ($prov, $model) = $self->_detect_provider($requested);
        ($prov, $model) = $self->_prefer_supergrok($c, $prov, $model);
        return ($prov, $model);
    }

    # Hermes coding chain FIRST (todo #2564). A code-editing request takes the
    # first chain hop that is live and guard-allowed — particle-1 when SuperGrok
    # is locked — instead of a fixed free phase pin or a small local model.
    # Falls through to the phase pins below only if no chain hop is live.
    if ($is_editor_agent && !$ctx{user_picked}) {
        my $cp = eval {
            Comserv::Model::AI2::ModelPick->new
                ->coding_pick($c, %ctx, agent_id => $agent_id, phase => $phase);
        };
        if (!$@ && $cp && $cp->{ok} && $cp->{provider} && $cp->{model}) {
            $cl->{selected} = "$cp->{provider}/$cp->{model}";
            $cl->{fallback_reason} = $cp->{notice} if $cp->{notice};
            eval { $c->stash->{ai2_model_notice} = $cp->{notice} } if $cp->{notice};
            return ($cp->{provider}, $cp->{model});
        }
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'select_model',
            'coding chain yielded nothing: agent=' . $agent_id . ' phase=' . $phase
            . ($@ ? " died=$@" : ''));
    }

    # 2026-10-15 editor chain before ModelPick, so a phase pin is not
    # replaced by a live-list pick.
    # 2026-11-16 (Shanta: "the first obvious problem route is using north instead
    # of grok"): analyze/plan/clarify used to be HARD-PINNED to
    # cohere/north-mini-code:free for every editor agent, so the editor never
    # reached Grok even with SuperGrok allowance left. A read phase is
    # substantive work: Grok first, north-mini only when there is no allowance
    # (guard locked) or the caller may not use the override.
    if ($editor_read_phase) {
        if ($sg_ok) {
            my $sg_model = 'grok-4.7';   # Nov 22 2026 (Shanta): 4.7 only; grok-build is never used
            $cl->{selected} = "supergrok/$sg_model";
            return ('supergrok', $sg_model);
        }
        return ('openrouter', Comserv::Util::AI::ModelChains->first_free_model($c, 'coding'));
    }
    if ($is_editor_agent && lc($phase // '') eq 'implement') {
        my $g = $self->supergrok_guard($c);
        if (!$g->{locked} && $self->_external_default_available($c, 'supergrok|grok-4.7')) {
            return ('supergrok', 'grok-4.7');
        }
        return ('openrouter', Comserv::Util::AI::ModelChains->first_free_model($c, 'coding'));
    }

    if ($sg_ok && !$is_editor_agent) {
        $cl->{selected} = 'supergrok/grok-4.7';
        return ('supergrok', 'grok-4.7');
    }
    # Encyclopedia is not a coding job. When SuperGrok allowance is gone, start
    # at the Hermes chain (particle-1, then luna inside the OpenRouter caps,
    # then free) instead of chain_coding. x.ai cash stays off (channel cap 0).
    if (($agent_id // '') eq 'ency') {
        my $ld = Comserv::Util::AI::ModelChains->load($c);
        for my $s (Comserv::Util::AI::ModelChains->chain($ld, 'ency')) {
            my ($p, $m) = split /\|/, $s, 2;
            next unless $p && $m;
            next if $p eq 'supergrok';
            $cl->{selected} = "$p/$m";
            return ($p, $m);
        }
    }
    # Nov 8 2026 (Shanta: "good answers done by the most cost effective model
    # for the job"): substantive / page / code questions take the cheapest
    # capable step of the curated chain_coding (ordered cheapest-first in
    # data/ai_model_chains.json), skipping known-weak small models and open
    # circuits. Trivial chit-chat still goes to ModelPick (free is fine).
    if (!$ctx{user_picked} && is_substantive_prompt($prompt)) {
        my $cap = $self->capable_chain_pick($c);
        if ($cap) {
            $cl->{selected} = join('/', @$cap);
            return @$cap;
        }
    }
    # No explicit pick: choose from models that are actually up.
    # Do not hardcode a Grok slug — prepaid budget and the live lists decide.
    my $pick = eval {
        require Comserv::Model::AI2::ModelPick;
        Comserv::Model::AI2::ModelPick->new->pick($c, %ctx);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'select_model',
            "ModelPick failed: $@");
    }
    elsif ($pick && $pick->{ok} && $pick->{provider} && $pick->{model}) {
        # A weak last-resort pick (all chain entries unavailable) must be told,
        # not silent — Chat.pm renders fallback_reason as a user-visible note.
        if ($pick->{notice}) {
            $cl->{fallback_reason} = $pick->{notice};
            eval { $c->stash->{ai2_model_notice} = $pick->{notice} };
        }
        $cl->{selected} = "$pick->{provider}/$pick->{model}";
        return ($pick->{provider}, $pick->{model});
    }

    # 1.5) SuperGrok weekly/daily credits (per guard from 15min eval) BEFORE paid.
    # Respect classification + agent (programming/analyze) + allotment.
    my $guard = $self->supergrok_guard($c);
    my $sg_key_available = $self->_external_default_available($c, 'supergrok|grok-4.7');
    if (!$guard->{locked} && $sg_key_available) {
        if ($cl->{use_supergrok} || $is_editor_agent || $cl->{complexity} eq 'high' || $agent_id =~ /programming|code/) {
            # SuperGrok head is the allotment model from the Hermes chain
            # (xai-oauth grok-4.7). Never grok-build / glm / Relace (todo #2564).
            $cl->{selected} = 'supergrok/grok-4.7';
            return ('supergrok', 'grok-4.7');
        }
    }

    # If we have a strong classification preferring supergrok but locked, note it.
    # Continue to paid or free.

    # 2) Build a lookup of installed chat models (short name -> full name).
    my %installed;
    for my $m (@$installed) {
        my $name = ref($m) ? ($m->{name} || '') : ($m || '');
        next unless $name && $self->_is_chat_model($name);
        $installed{$name} = $name;
        (my $short = $name) =~ s/:.*$//;
        $installed{$short} = $name;
    }

    # 3) Context preference (first installed match wins). Now aware of editor agents.
    my $prefs = $CONTEXT_PREFS{$context_key} || $CONTEXT_PREFS{general};
    for my $pref (@$prefs) {
        for my $key (keys %installed) {
            if ($key =~ /\Q$pref\E/i) {
                # If classification says paid/supergrok needed but we are here (locked),
                # still return the local pref but caller can escalate.
                return ('ollama', $installed{$key});
            }
        }
    }

    # 4) Use classification to pick a better initial (respect agent dropdown).
    # For analyze: prefer a sufficient free (or paid if high).
    # For programming: coder or escalate.
    if ($cl->{tier} eq 'supergrok' && !$guard->{locked} && !$cl->{openrouter_over_daily} && !$cl->{supergrok_locked}) {
        return ('supergrok', 'grok-build-0.1');
    }
    if ($cl->{quota_warning} || $cl->{openrouter_over_daily} || $cl->{supergrok_locked}) {
        # Force free path with concrete model so aisystem auto-switches and warning can name it.
        my $next = $cl->{suggested_next_model} || Comserv::Util::AI::ModelChains->first_free_model($c, 'coding');
        return ('openrouter', $next);
    }
    if ($cl->{tier} eq 'paid') {
        # Try to find a suitable paid from installed or let fallback handle.
        # For now fall to prefs; chat_with_fallback will use chains for paid.
    }

    # 5) Default model if installed + chat-capable.
    if ($default && $self->_is_chat_model($default)) {
        return ('ollama', $default)
            if $installed{$default} || grep { $_ eq $default } values %installed;
    }

    # 6) Any installed chat model (context aware).
    my @chat = grep { $self->_is_chat_model($_) } values %installed;
    return ('ollama', $chat[0]) if @chat;

    # 7) Hardcoded safe fallback — only return a model that is actually
    # installed. phi4:14b used to be hardcoded here after it was uninstalled,
    # which made every Chat turn burn a failed Ollama hop before OpenRouter.
    for my $cand (qw(gemma4-64k:latest qwen2.5-coder:14b gemma4-64k qwen2.5-coder)) {
        return ('ollama', $installed{$cand}) if $installed{$cand};
        return ('ollama', $cand) if grep { $_ eq $cand } values %installed;
    }
    return ('openrouter', Comserv::Util::AI::ModelChains->first_free_model($c, 'coding'));
}

# If SuperGrok OAuth is present, every grok-* hop uses it (weekly credits)
# instead of xAI pay-per-token or OpenRouter x-ai/grok.
sub _prefer_supergrok {
    my ($self, $c, $prov, $model) = @_;
    return ($prov, $model) unless $c && $model;
    my $bare = $self->_bare_model($model);
    $bare =~ s/^x-ai\///i;
    return ($prov, $model) unless $prov eq 'supergrok' || $prov eq 'grok' || $bare =~ /^grok/i;
    my $g = try { $c->model('AI2::Provider::Grok') } catch { undef };
    my $prepaid = ($g && $g->can('resolve_prepaid_key'))
        ? (try { $g->resolve_prepaid_key($c) } catch { undef })
        : undef;
    if ($prepaid) {
        return ('supergrok', $bare);
    }
    return ($prov eq 'grok' ? 'grok' : 'supergrok', $bare);
}

# -------------------------------------------------------------------
# select_best_model — controller convenience wrapper returning a list.
# -------------------------------------------------------------------
sub select_best_model {
    my ($self, $c, %opts) = @_;
    my ($prov, $model) = $self->select_model($c, %opts);
    return [$model, $prov];
}

# xAI (provider 'grok') auto-fills prepaid credits. SuperGrok (OAuth
# subscription) and OpenRouter do NOT. Credit-exhaustion on SuperGrok or
# OpenRouter must fall back to a free OpenRouter :free model, then Ollama.
# Never treat grok and supergrok as the same provider.
sub _credits_exhausted {
    my ($self, $error) = @_;
    return 0 unless defined $error && length $error;
    # 429 / rate-limit counts too: a throttled :free model is just as
    # unavailable as an empty balance — fall through to the next hop
    # (todo #2233: gemma-4-31b-it:free 429'd and the chain never engaged).
    return 1 if $error =~ /\b429\b|too many requests|rate.?limit/i;
    # Connection failures / DNS / timeouts are also "this hop is down"
    # (todo #2244: 500 Can't connect to openrouter.ai:443 — Name or service
    # not known) — fall through rather than surfacing a dead provider.
    return 1 if $error =~ /can'?t connect|connection (refused|reset|timed? ?out)|name or service not known|temporary failure in name resolution|\b500 can't connect|\btimed? ?out\b/i;
    return 1 if $error =~ /402\b|payment.?required|insufficient credit|out of credit|credit.?balance|can only afford|prepaid credit|usage limit|quota|weekly usage|limit_remaining|no auto-fill/i;
    # x.AI returns 403 (not 402) for a spent SuperGrok subscription/quota —
    # "personal-team-blocked:spending-limit". Router must read that as "this
    # hop is down" and fall through, not dead-end (todo #2374).
    return 1 if $error =~ /spending.?limit|personal-team-blocked|out of credits|add credits|upgrade at/i;
    # Auth expiry / rejected OAuth: fall through to free/local instead of
    # dead-ending the turn (CSC-20260914-4380). Do not force a re-login UI —
    # Provider::Grok already includes the hermes re-auth hint in the error.
    return 1 if $error =~ /login expired|auth_failed|unauthenticated|bad-credentials|invalid.?token|token could not be validated/i;
    return 1 if $self->_transient_outage($error);
    return 0;
}

# 502/503/504 / "Service Unavailable" — retry same hop, then fall through
# (todo #2292: OpenRouter 503 killed the turn instead of retrying).
sub _transient_outage {
    my ($self, $error) = @_;
    return 0 unless defined $error && length $error;
    return 1 if $error =~ /\b50[234]\b/;
    return 1 if $error =~ /service unavailable|bad gateway|gateway time-?out/i;
    return 0;
}

sub _user_facing_error {
    my ($self, $error) = @_;
    $error = '' unless defined $error;
    # Honest message when every chain step failed or was blocked (§5e).
    return $Comserv::Model::AI2::Router::ALL_EXHAUSTED_MSG
        if $error eq ($Comserv::Model::AI2::Router::ALL_EXHAUSTED_MSG // "\0");
    if ($self->_transient_outage($error) || $error =~ /can'?t connect|\btimed? ?out\b/i) {
        return 'The selected model is temporarily unavailable. Retrying another model if possible — try Send again if this persists.';
    }
    if ($error =~ /402\b|insufficient credit|out of credit|quota|usage limit/i) {
        return 'That paid model is out of credit. Falling back to a free or local model.';
    }
    if ($error =~ /login expired|unauthenticated|bad-credentials|invalid.?token/i) {
        return 'SuperGrok/xAI login expired or invalid. Falling back to a free or local model when possible.';
    }
    return 'The AI provider did not complete this turn. Try again or pick another model.';
}

sub _provider_needs_credit_fallback {
    my ($self, $provider_name) = @_;
    return ($provider_name // '') =~ /^(supergrok|openrouter|external)$/ ? 1 : 0;
}

# Vendor prefix of an OpenRouter slug (google/gemma-… → google). Used to
# avoid spending the first fallback hop on a sibling in the same upstream
# rate-limit pool (both Gemma :free models 429 together).
sub _vendor_family {
    my ($self, $name) = @_;
    return '' unless defined $name && $name =~ m{^([^/]+)/};
    return lc $1;
}

# Different-family free models first, same-family free models next, Ollama
# last. Cap free hops so a shared-pool 429 cannot walk the whole catalog.
sub _order_fallback_hops {
    my ($self, $failed_model, $hops) = @_;
    my $fam = $self->_vendor_family($failed_model);
    my (@diff, @same, @local, %seen);
    for my $h (@{ $hops || [] }) {
        next unless $h && ref $h eq 'HASH' && ($h->{model} // '') ne '';
        my $key = ($h->{provider} // '') . '|' . $h->{model};
        next if $seen{$key}++;
        if (($h->{provider} // '') eq 'ollama') {
            push @local, $h;
            next;
        }
        my $hf = $self->_vendor_family($h->{model});
        if ($fam ne '' && $hf eq $fam) {
            push @same, $h;
        }
        else {
            push @diff, $h;
        }
    }
    my @free = (@diff, @same);
    splice(@free, 4) if @free > 4;
    return (@free, @local);
}

# Live catalog for a failed turn. include_ollama is required: the cheap
# catalog used by page render (and by pick_free_fallback) omits Ollama, so
# a 429 used to die after one other :free sibling and never reach a local
# model. Caller logs; this returns () on failure.
sub _catalog_fallback_hops {
    my ($self, $c, $skip_provider, $skip_model) = @_;
    return () unless $c;
    my $catalog = try {
        $self->get_available_models($c, include_ollama => 1);
    } catch {
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            'fallback_hops', "Catalog for fallback hops failed: $_");
        [];
    };
    $catalog = [] unless $catalog && ref($catalog) eq 'ARRAY';
    my (@hops, $local);
    for my $m (@$catalog) {
        next unless ref $m eq 'HASH';
        next if $m->{disabled} || $m->{needs_key} || $m->{unreachable};
        my $name = $m->{name} // '';
        my $svc  = $m->{provider} || '';
        next unless length $name;
        next if $name =~ /^(?:ollama_unreachable|ollama_empty)$/;
        next if $name =~ /grok/i || $name =~ /^x-ai\//i;
        next if $svc eq ($skip_provider // '') && $name eq ($skip_model // '');
        next if $self->_model_is_killed($c, $svc, $name);
        my $is_free  = $m->{free} || ($name =~ /:free$/);
        my $is_local = $m->{local} || ($svc eq 'ollama');
        if ($is_free && $svc =~ /^(openrouter|external)$/) {
            push @hops, { provider => 'openrouter', model => $name };
        }
        if (!$local && $is_local && $svc eq 'ollama' && $self->_is_chat_model($name)
            && ($skip_provider // '') ne 'ollama') {
            $local = { provider => 'ollama', model => $name };
        }
    }
    push @hops, $local if $local;
    return @hops;
}

# Ordered hops for chat_with_fallback. With a request context, walk the
# live catalog (other free families, then same-family, then Ollama).
# Without one (unit tests), honor pick_free_fallback including stubs.
sub fallback_hops {
    my ($self, $c, $skip_provider, $skip_model) = @_;
    if ($c) {
        my @from_cat = $self->_catalog_fallback_hops($c, $skip_provider, $skip_model);
        return $self->_order_fallback_hops($skip_model, \@from_cat) if @from_cat;
    }
    my ($free, $local) = $self->pick_free_fallback($c, $skip_provider, $skip_model);
    $local = undef if ($skip_provider // '') eq 'ollama';
    return $self->_order_fallback_hops($skip_model, [ grep { $_ } ($free, $local) ]);
}

# First live OpenRouter :free model, then first chat-capable Ollama tag.
# Snapshot/diagnostics only — chat failover uses fallback_hops, which also
# tries later free models and requests include_ollama.
# No hardcoded model slugs — catalog is the source of truth.
sub pick_free_fallback {
    my ($self, $c, $skip_provider, $skip_model) = @_;
    # include_ollama: get_available_models skips the local probe on ordinary
    # page renders (Ollama can block a worker when the host is down). This
    # path only runs mid-failover, when we need a real local last resort.
    # Without the flag, ollama|auto and live_tail expanded to nothing and
    # Suggest message with AI reported all_exhausted (Nov 23 2026).
    my $catalog = try { $self->get_available_models($c, include_ollama => 1) } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'pick_free_fallback',
            "Catalog for fallback failed: $_");
        [];
    };
    $catalog = [] unless $catalog && ref($catalog) eq 'ARRAY';
    my ($free, $local);
    for my $m (@$catalog) {
        next unless ref $m eq 'HASH';
        next if $m->{disabled} || $m->{needs_key} || $m->{unreachable};
        my $name = $m->{name} // '';
        my $svc  = $m->{provider} || '';
        next unless length $name;
        next if $name =~ /^(?:ollama_empty|ollama_unreachable)$/;
        next if $name =~ /grok/i || $name =~ /^x-ai\//i;
        next if $svc eq ($skip_provider // '') && $name eq ($skip_model // '');
        next if $self->_model_is_killed($c, $svc, $name);
        my $is_free  = $m->{free} || ($name =~ /:free$/);
        my $is_local = $m->{local} || ($svc eq 'ollama');
        if (!$free && $is_free && $svc =~ /^(openrouter|external)$/) {
            $free = { provider => 'openrouter', model => $name };
        }
        if (!$local && $is_local && $svc eq 'ollama' && $self->_is_chat_model($name)) {
            $local = { provider => 'ollama', model => $name };
        }
        last if $free && $local;
    }
    return ($free, $local);
}

sub _chat_one {
    my ($self, $c, $provider_name, $use_model, $messages, %opts) = @_;

    my $dispatch = {
        ollama     => 'AI2::Provider::Ollama',
        grok       => 'AI2::Provider::Grok',
        supergrok  => 'AI2::Provider::Grok',
        openrouter => 'AI2::Provider::OpenRouter',
        external   => 'AI2::Provider::OpenRouter',
    };
    my $prov_class = $dispatch->{$provider_name} || 'AI2::Provider::Ollama';
    my $provider = try { $c->model($prov_class) } catch { undef };
    unless ($provider && $provider->can('chat')) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_chat_one',
            "No client available for provider=$provider_name class=" . ($prov_class // 'undef'));
        return { success => 0, error => "No client available for provider $provider_name", provider => $provider_name };
    }

    my ($host, $port);
    if ($provider->can('resolve_host')) {
        ($host, $port) = $provider->resolve_host($c);
    }

    my $resp = try {
        $provider->chat($c,
            messages => $messages,
            model    => $self->_bare_model($use_model),
            host     => $host,
            port     => $port,
            # Threaded from Chat.pm: the web-search toggle was set by the
            # widget but dropped here, so Grok's search_parameters never fired.
            ($opts{use_search} ? (use_search => 1) : ()),
            ($opts{max_tokens} ? (max_tokens => 0 + $opts{max_tokens}) : ()),
            # purpose + phase decide the reply budget (ReplyBudget::is_coding_call)
            # and the OpenRouter reasoning cap. They were dropped here, so a Git
            # suggest call (purpose coding) stayed at 4096 tokens (todo #2883).
            # via_router tells the OpenRouter ledger this purpose is a routing
            # class, not an audit tag.
            (defined $opts{purpose} && !ref $opts{purpose} && length $opts{purpose}
                ? (purpose => $opts{purpose}, via_router => 1) : ()),
            (defined $opts{phase} && !ref $opts{phase} && length $opts{phase}
                ? (phase => $opts{phase}) : ()),
            ($opts{reasoning_max_tokens} ? (reasoning_max_tokens => 0 + $opts{reasoning_max_tokens}) : ()),
        );
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_chat_one',
            "Provider $provider_name threw: $_");
        undef;
    };

    unless ($resp && ref($resp) eq 'HASH') {
        return { success => 0, error => "Provider $provider_name returned nothing", provider => $provider_name };
    }
    $resp->{provider} ||= $provider_name;
    return $resp;
}

# Same hop, up to 3 tries, on 502/503/504 only. Sleep 1s then 2s.
# Does not retry 401/400 (bad key / bad model).
sub _chat_one_with_retry {
    my ($self, $c, $provider_name, $use_model, $messages, %opts) = @_;
    my $resp;
    for my $attempt (1 .. 3) {
        $resp = $self->_chat_one($c, $provider_name, $use_model, $messages, %opts);
        $resp->{retries} = $attempt - 1 if ref $resp eq 'HASH';
        return $resp if $resp && $resp->{success};
        my $err = ($resp && $resp->{error}) || '';
        last unless $self->_transient_outage($err);
        last if $attempt == 3;
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__,
            '_chat_one_with_retry',
            "Transient $provider_name/$use_model ($err); retry $attempt/2 after ${attempt}s");
        sleep $attempt;
    }
    return $resp;
}

# Paid OpenRouter (no auto-fill) and SuperGrok (prepaid, no remaining-quota
# API) fall back to free OpenRouter then Ollama. xAI grok auto-fills — do
# not steal the turn away from grok on a credit error.
sub _model_is_killed {
    my ($self, $c, $provider, $model) = @_;
    my $hit = try {
        require Comserv::Model::AI2::KillSwitch;
        Comserv::Model::AI2::KillSwitch->new->is_killed($c, $provider, $model);
    } catch { 0 };
    return $hit;
}

# ============================================================# Model failover (AISYSTEM plan §5e). chat_with_fallback walks:
#   requested model -> data/ai_model_chains.json chain for the purpose
#   (watch-verdict models demoted, replace-verdict models excluded)
#   -> live tail (first live :free + first Ollama chat tag).
# Each candidate is skipped when: operator kill switch, chain `removed`,
# effectiveness verdict "replace", Super Grok guard lock, OpenRouter soft
# caps / per-model / per-chain caps (paid failover only), OpenRouter credits
# at 0, or its circuit is open (Util::AI::ModelHealth). A call fails over on
# 404/410/429/402/5xx/timeout/unreachable/auth, empty output, explicit
# 0-token output, or a grounding post-check strip that leaves nothing.
# Every failed attempt is written to the Ledger with metadata.fallover;
# when nothing answers the caller gets $ALL_EXHAUSTED_MSG (no invented
# content) and a router/all_exhausted Ledger row.
# ============================================================
our $ALL_EXHAUSTED_MSG = 'No AI model is available right now (all options failed or are over budget). Please try again later.';
our $SIGNALS_TTL_S = 120;
our $SPEND_TTL_S   = 60;
my (%SIGNALS_CACHE, %SPEND_CACHE);

# failure_reason($error_text, $resp) -> reason code
sub failure_reason {
    my ($self, $error, $resp) = @_;
    my $e = defined $error ? "$error" : '';
    return 'unreachable' if $resp && ref $resp eq 'HASH' && $resp->{unreachable};
    return 'timeout'     if $e =~ /timed?[ -]?out|timeout/i;
    return 'unreachable' if $e =~ /can'?t connect|connection (?:refused|reset)|name or service not known|temporary failure in name resolution|no client available|returned nothing/i;
    return 'http_404'    if $e =~ /\b404\b|no endpoints found|not a valid model|model[_ ]not[_ ]found|model .*does not exist/i;
    return 'http_410'    if $e =~ /\b410\b|\bgone\b/i;
    return 'http_429'    if $e =~ /\b429\b|too many requests|rate.?limit/i;
    return 'http_402'    if $e =~ /\b402\b|payment.?required|insufficient credit|out of credits?|credit.?balance|can only afford|prepaid credit|spending.?limit|personal-team-blocked|quota|usage limit|limit_remaining|no auto-fill|add credits|remaining credits are 0/i;
    return 'http_5xx'    if $e =~ /\b5\d\d\b|service unavailable|bad gateway|internal server error/i;
    return 'auth'        if $e =~ /\b40[13]\b|login expired|auth_failed|unauthenticated|bad-credentials|invalid.?token|token could not be validated|no active \S+ (?:api key|credential)|api key found/i;
    return 'empty_output' if $e =~ /empty (?:content|response)/i;
    return 'bad_request' if $e =~ /\b400\b/;
    return 'provider_error';
}

# classify_result($resp, $provider, \%knobs) -> ($ok, $reason, \%flags)
# Success needs non-empty text. Explicit 0 completion tokens = failure
# (zero_tokens). A provider that does not report tokens (config
# tokens_unreported_providers, default ollama — Provider::Ollama returns
# usage {}), or a response with no token counts at all, is a success when
# the text is non-empty and is flagged tokens_unreported for the Ledger.
sub classify_result {
    my ($self, $resp, $provider, $k) = @_;
    my %f;
    return (0, 'provider_error', \%f) unless $resp && ref $resp eq 'HASH';
    unless ($resp->{success}) {
        return (0, $self->failure_reason($resp->{error}, $resp), \%f);
    }
    my $text = $resp->{response} // '';
    (my $t = $text) =~ s/^\s+|\s+$//g;
    my $u = ref $resp->{usage} eq 'HASH' ? $resp->{usage} : {};
    my $has = (defined $u->{completion_tokens} || defined $u->{total_tokens}) ? 1 : 0;
    my $zero = $has && (defined $u->{completion_tokens} ? ($u->{completion_tokens} || 0) == 0
                                                         : ($u->{total_tokens} || 0) == 0);
    unless (length $t) {
        return (0, ($zero ? 'zero_tokens_empty' : 'empty_output'), \%f);
    }
    my @unrep = @{ ($k && $k->{tokens_unreported_providers}) || ['ollama'] };
    if (!$has || grep { $_ eq ($provider // '') } @unrep) {
        $f{tokens_unreported} = 1;
        return (1, undef, \%f);
    }
    return (0, 'zero_tokens', \%f) if $zero;
    return (1, undef, \%f);
}

sub _is_paid_candidate {
    my ($self, $cand) = @_;
    return 0 unless ($cand->{provider} // '') =~ /^(openrouter|external)$/;
    return (($cand->{model} // '') =~ /:free$/) ? 0 : 1;
}

sub _failover_knobs {
    my ($self, $ld) = @_;
    my %k = map { $_ => Comserv::Util::AI::ModelChains->knob($ld, $_) }
            keys %Comserv::Util::AI::ModelChains::KNOB_DEFAULTS;
    my $d = $ld->{data} || {};
    $k{tokens_unreported_providers} = $d->{tokens_unreported_providers} || ['ollama'];
    $k{model_caps_usd_per_day} = $d->{model_caps_usd_per_day} || {};
    $k{chain_caps_usd_per_day} = $d->{chain_caps_usd_per_day} || {};
    return \%k;
}

# health_signals($c, \%knobs, $health) -> { verdicts => {slug => {verdict, why}}, anomalies => [] }
# Reuses UsageMonitor (effectiveness verdicts + _anomalies); cached briefly;
# anomalies are applied to the circuit breaker on refresh.
sub health_signals {
    my ($self, $c, $k, $health) = @_;
    return { verdicts => {}, anomalies => [] } unless $c && ref $c && $c->can('model');
    my $now = time;
    if ($SIGNALS_CACHE{at} && $now - $SIGNALS_CACHE{at} < $SIGNALS_TTL_S) {
        return $SIGNALS_CACHE{data};
    }
    my $sig = try {
        require Comserv::Model::AI2::UsageMonitor;
        Comserv::Model::AI2::UsageMonitor->new->model_health_signals($c);
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'health_signals', "signals failed: $_");
        undef;
    };
    $sig ||= { verdicts => {}, anomalies => [] };
    if ($health && @{ $sig->{anomalies} || [] }) {
        my $opened = try { $health->apply_anomalies($sig->{anomalies}, %$k) } catch { [] };
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'health_signals',
            'Circuit opened from usage anomaly: ' . join(', ', @$opened)) if $opened && @$opened;
    }
    %SIGNALS_CACHE = (at => $now, data => $sig);
    return $sig;
}

sub clear_failover_caches { %SIGNALS_CACHE = (); %SPEND_CACHE = (); return 1 }

# openrouter_spend($c, \%knobs) -> { ok, day, week, month, by_model_day => {slug => usd} }
# Paid OpenRouter spend from ai_usage_logs via DBIx::Class. :free models are
# excluded (the rough estimator prices them at the OpenRouter default rate).
sub openrouter_spend {
    my ($self, $c) = @_;
    my $now = time;
    return $SPEND_CACHE{data} if $SPEND_CACHE{at} && $now - $SPEND_CACHE{at} < $SPEND_TTL_S;
    my $out = { ok => 0, day => 0, week => 0, month => 0, by_model_day => {},
                ledger => {}, key_snapshot => {}, basis => 'max(ledger, key_snapshot_delta)' };
    try {
        my $schema = $c->model('DBEncy')->schema or die "no schema\n";
        require DateTime;
        require Comserv::Util::AppTime;
        # Windows are the app-zone calendar day / week / month. created_at is
        # stored UTC, so the boundaries are converted to UTC.
        my $dt = DateTime->now(time_zone => Comserv::Util::AppTime->app_tz_object);
        my %start = (
            day   => $dt->clone->truncate(to => 'day'),
            week  => $dt->clone->truncate(to => 'week'),
            month => $dt->clone->truncate(to => 'month'),
        );
        my %utc = map { $_ => $start{$_}->clone->set_time_zone('UTC')->strftime('%Y-%m-%d %H:%M:%S') } keys %start;
        my $rs = $schema->resultset('AiUsageLog');
        my %paid = (
            'me.provider' => { -in => [qw(openrouter external)] },
            # Oct 30 2026: rows paid by a user's OWN key do not count against the owner's shared caps.
            'me.billing_status' => [ { '!=' => 'user_key' }, undef ],
            -and => [
                { 'me.model' => { -not_like => '%:free' } },
                { 'me.model' => { -not_in => [qw(_api_snapshot xai-usage-check)] } },
                { 'me.model' => { -not_like => '\_alert\_%' } },
            ],
        );
        for my $w (qw(day week month)) {
            my $sum = $rs->search({ %paid, 'me.created_at' => { '>=' => $utc{$w} } },
                { select => [ { sum => 'me.estimated_cost_usd' } ], as => ['usd'] })->get_column('usd')->next;
            $out->{ledger}{$w} = 0 + ($sum || 0);
        }
        my $bym = $rs->search({ %paid, 'me.created_at' => { '>=' => $utc{day} } },
            { select => [ 'me.model', { sum => 'me.estimated_cost_usd', -as => 'usd' } ],
              as => [qw(model usd)], group_by => ['me.model'] });
        while (my $r = $bym->next) {
            $out->{by_model_day}{ 'openrouter|' . ($r->get_column('model') // '') } += 0 + ($r->get_column('usd') || 0);
        }
        # Account-wide: _api_snapshot rows hold the key's cumulative usage (USD),
        # which also covers Hermes / workstation calls that never hit the Ledger.
        my $snap = $rs->search({ 'me.provider' => 'openrouter', 'me.model' => '_api_snapshot' });
        my $latest = $snap->search({}, { order_by => { -desc => 'me.created_at' }, rows => 1 })->single;
        if ($latest) {
            my $cur = 0 + ($latest->estimated_cost_usd || 0);
            for my $w (qw(day week month)) {
                my $base = $snap->search({ 'me.created_at' => { '<' => $utc{$w} } },
                    { order_by => { -desc => 'me.created_at' }, rows => 1 })->single;
                my $partial = 0;
                unless ($base) {
                    $base = $snap->search({ 'me.created_at' => { '>=' => $utc{$w} } },
                        { order_by => { -asc => 'me.created_at' }, rows => 1 })->single;
                    $partial = 1;
                }
                next unless $base;
                my $d = $cur - (0 + ($base->estimated_cost_usd || 0));
                $d = 0 if $d < 0;
                $out->{key_snapshot}{$w} = 0 + sprintf('%.4f', $d);
                $out->{key_snapshot}{"${w}_partial"} = 1 if $partial;
            }
        }
        for my $w (qw(day week month)) {
            my $l = $out->{ledger}{$w} || 0;
            my $k = $out->{key_snapshot}{$w} || 0;
            $out->{$w} = $l > $k ? $l : $k;
            $out->{ledger}{$w} = 0 + sprintf('%.4f', $l);
        }
        $out->{window_start_utc} = \%utc;
        $out->{ok} = 1;
    } catch {
        $out->{error} = "$_";
    };
    $out->{$_} = 0 + sprintf('%.4f', $out->{$_}) for qw(day week month);
    %SPEND_CACHE = (at => $now, data => $out) if $out->{ok};
    return $out;
}

# supergrok_guard($c) -> { locked, reason, checked, stale }
# The workstation guard (~/.hermes/scripts/supergrok_daily_guard.py) writes
# root/static/ai/supergrok_guard.json: off_today / mode=free / used_today >=
# daily_cap = locked. Readings older than 36h are treated as unknown (not locked).
sub supergrok_guard {
    my ($self, $c) = @_;
    my $path = $ENV{COMSERV_SUPERGROK_GUARD_FILE}
        || (try { $c && ref $c && $c->can('path_to') ? $c->path_to('root', 'static', 'ai', 'supergrok_guard.json') . '' : undef } catch { undef });
    my $out = { locked => 0, reason => '', path => $path };
    return $out unless $path && -f $path;
    my $g = try {
        open my $fh, '<:raw', $path or die "$!\n";
        my $raw = do { local $/; <$fh> };
        close $fh;
        decode_json($raw);
    } catch { undef };
    return { %$out, error => 'unreadable' } unless ref $g eq 'HASH';
    $out->{checked} = $g->{checked};
    if ($g->{checked} && $g->{checked} =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d)/) {
        my $age = try {
            require Time::Local;
            time - Time::Local::timelocal(0, $5, $4, $3, $2 - 1, $1);
        } catch { 0 };
        if ($age > 36 * 3600) { $out->{stale} = 1; return $out }
    }
    my @why;
    $out->{$_} = $g->{$_} for grep { exists $g->{$_} }
        qw(mode reset_at daily_cap used_today remaining switch_provider switch_model meter_stale meter_age_h estimate);
    push @why, ($g->{lock_reason} || 'off today') if $g->{off_today};
    push @why, "mode=$g->{mode}" if ($g->{mode} // 'grok') ne 'grok' && !$g->{off_today};
    push @why, "used_today $g->{used_today}% >= daily_cap $g->{daily_cap}%"
        if defined $g->{daily_cap} && defined $g->{used_today} && $g->{daily_cap} > 0 && $g->{used_today} >= $g->{daily_cap};
    if (@why) { $out->{locked} = 1; $out->{reason} = join('; ', @why) }
    return $out;
}

# failover_candidates($c, $provider, $model, %o) -> ordered candidate list
# o: chains (loaded), purpose, verdicts, failover (0 = requested only)
sub failover_candidates {
    my ($self, $c, $provider, $model, %o) = @_;
    my $ld = $o{chains} || Comserv::Util::AI::ModelChains->load($c);
    my $purpose = $o{purpose} || 'chat';
    my $verdicts = $o{verdicts} || {};
    my $k = $o{knobs} || $self->_failover_knobs($ld);
    my (@main, @watch, %seen);
    my $mk = sub {
        my ($prov, $mod, $step, $src) = @_;
        return undef unless defined $prov && length $prov && defined $mod && length $mod;
        $prov = 'openrouter' if $prov eq 'external';
        my $bare = $self->_bare_model($mod);
        my $slug = Comserv::Util::AI::ModelHealth->normalize_slug($prov, $bare);
        return undef if $seen{$slug}++;
        return { provider => $prov, model => $bare, slug => $slug, step => $step, source => $src,
                 verdict => ($verdicts->{$slug} ? $verdicts->{$slug}{verdict} : undef) };
    };
    my $req = $mk->($provider, $model, 0, 'requested');
    return ($req ? ($req) : ()) if defined $o{failover} && !$o{failover};
    # Super Grok daily cap reached: coding turns (and turns that asked for Super
    # Grok) go to the configured paid coder before the free chain.
    my $sw = $k->{supergrok_locked_coding_model} // '';
    if ($sw =~ /\|/ && $o{guard} && $o{guard}{locked}
        && ($purpose eq 'coding' || ($provider // '') =~ /^(?:supergrok|grok)$/)) {
        my ($sp, $sm) = split /\|/, $sw, 2;
        my $g = $mk->($sp, $sm, 0, 'guard_switch');
        push @main, $g if $g;
    }
    my $i = 0;
    for my $s (Comserv::Util::AI::ModelChains->chain($ld, $purpose)) {
        $i++;
        if ($s eq $Comserv::Util::AI::ModelChains::OLLAMA_AUTO) {
            push @main, { placeholder => 'ollama_auto', step => $i, source => 'chain', slug => $s };
            next;
        }
        my ($p, $m) = split /\|/, $s, 2;
        my $cand = $mk->($p, $m, $i, 'chain') or next;
        if ($k->{demote_watch_verdict} && ($cand->{verdict} // '') eq 'watch') { push @watch, $cand }
        else { push @main, $cand }
    }
    return (($req ? ($req) : ()), @main, @watch,
            { placeholder => 'live_tail', step => $i + 1, source => 'live_tail', slug => 'live_tail' });
}

sub _expand_placeholder {
    my ($self, $c, $ph, $seen) = @_;
    my ($free, $local) = $self->pick_free_fallback($c, undef, undef, 1);
    my @out;
    for my $hop ($ph->{placeholder} eq 'ollama_auto' ? ($local) : ($free, $local)) {
        next unless $hop && ref $hop eq 'HASH';
        my $prov = $hop->{provider} eq 'external' ? 'openrouter' : $hop->{provider};
        my $bare = $self->_bare_model($hop->{model});
        my $slug = Comserv::Util::AI::ModelHealth->normalize_slug($prov, $bare);
        next if $seen->{$slug}++;
        push @out, { provider => $prov, model => $bare, slug => $slug,
                     step => $ph->{step}, source => $ph->{placeholder} };
    }
    return @out;
}

# _skip_reason(...) -> undef (try it) or a reason string. Circuit check is
# last: it may claim the single half-open probe.
sub _skip_reason {
    my ($self, $c, $cand, %a) = @_;
    my ($k, $ld, $health) = @a{qw(knobs chains health)};
    my $slug = $cand->{slug};
    if ($cand->{source} ne 'requested' && $self->_model_is_killed($c, $cand->{provider}, $cand->{model})) {
        return 'kill_switch';
    }
    return 'removed' if Comserv::Util::AI::ModelChains->is_removed($ld, $slug);
    # Nov 22 2026 (Shanta): Super Grok's 7-day failures were quota 403s and a login expiry,
    # which the guard and the circuit breaker already handle. While its guard is unlocked a
    # "replace" verdict must not drop it (a skipped model never gets new calls to recover).
    my $sg_unlocked = ($cand->{provider} // '') eq 'supergrok'
        && !(($a{guard} || $self->supergrok_guard($c) || {})->{locked});
    # A "replace" verdict means prefer another hop, not "refuse to call".
    # Skipping the only remaining :free model produced a false all_exhausted
    # ("over budget") on Suggest message with AI (Nov 23 2026) with no HTTP
    # call — Ollama also never appeared because pick_free_fallback omitted it.
    # Paid chain models stay skipped so failover can reach a cheaper hop.
    # :free OpenRouter models and Ollama are tried (Ollama is the local last
    # resort). A requested *paid* model with this verdict is still skipped,
    # so Super Grok stays under the unlocked-guard exception above and the
    # locked-guard path can still drop it.
    if ($k->{exclude_replace_verdict} && ($cand->{verdict} // '') eq 'replace' && !$sg_unlocked) {
        my $prov = $cand->{provider} // '';
        my $mod  = $cand->{model} // '';
        my $free_or_local = ($prov eq 'ollama') || ($mod =~ /:free$/i);
        return 'effectiveness_replace' unless $free_or_local;
    }
    if ($cand->{provider} eq 'supergrok' && $k->{supergrok_respect_guard}) {
        my $g = $a{guard} || $self->supergrok_guard($c);
        return 'supergrok_locked' if $g->{locked};
    }
    if ($self->_is_paid_candidate($cand)) {
        my $ex = $ld ? Comserv::Util::AI::ModelChains->cap_exempt_models($ld) : {};
        my $exempt = $ex->{ $cand->{model} } ? 1 : 0;
        my $is_failover = ${ $a{attempt_no_ref} } > 0 || $cand->{source} ne 'requested';
        # Same rule as Hermes: a trials.*.cap_exempt step (particle-1) stays
        # usable when the shared OpenRouter caps have no room. A zero balance
        # still skips it. Luna and other paid steps stay inside the caps.
        if ($is_failover && !$exempt) {
            my $sp = $a{spend} || ($c && ref $c && $c->can('model') ? $self->openrouter_spend($c) : { ok => 0 });
            return 'budget_unknown' unless $sp->{ok};
            return 'budget_cap_day'   if $sp->{day}   >= ($k->{openrouter_soft_cap_day_usd}   // 0);   # 0 = fail-safe; caps from ~/.comserv/ai_caps.json via ModelChains->knob
            return 'budget_cap_week'  if $sp->{week}  >= ($k->{openrouter_soft_cap_week_usd}  // 0);
            return 'budget_cap_month' if $sp->{month} >= ($k->{openrouter_soft_cap_month_usd} // 0);
            my $mcap = $k->{model_caps_usd_per_day}{$slug};
            return 'model_cap' if defined $mcap && ($sp->{by_model_day}{$slug} || 0) >= $mcap;
            my $ccap = $k->{chain_caps_usd_per_day}{ $a{purpose} // 'chat' };
            if (defined $ccap) {
                my %in = map { $_ => 1 } Comserv::Util::AI::ModelChains->chain($ld, $a{purpose});
                my $used = 0;
                $used += $sp->{by_model_day}{$_} || 0 for grep { $in{$_} } keys %{ $sp->{by_model_day} || {} };
                return 'chain_cap' if $used >= $ccap;
            }
        }
        unless ($a{spend}) {   # tests inject spend and skip the live credit probe
            my $st = try { $c && ref $c && $c->can('model') ? $c->model('AI')->usage->fetch_openrouter_status($c) : undef } catch { undef };
            return 'credits_exhausted' if $st && $st->{ok}
                && ((defined $st->{remaining} && $st->{remaining} <= 0) || (defined $st->{balance_usd} && $st->{balance_usd} <= 0));
        }
    }
    my $chk = $health->check($slug);
    unless ($chk->{allow}) {
        return ($chk->{reason} // '') eq 'probe_in_flight' ? 'circuit_probe_in_flight' : 'circuit_open';
    }
    $cand->{probe} = $chk->{probe} ? 1 : 0;
    return undef;
}

# Ledger rows for failed attempts, written after the walk so each row
# carries the final model. Needs $c (skipped in unit tests without one).
sub _ledger_failover {
    my ($self, $c, $failed, $final, %o) = @_;
    return unless $c && ref $c && $c->can('model');
    return if defined $o{ledger} && !$o{ledger};
    my $final_slug = $final ? $final->{slug} : 'none';
    my $prev;
    for my $att (@$failed) {
        my $fo = {
            attempt_no      => $att->{attempt_no},
            fallback_reason => $att->{reason},
            ($prev ? (fallback_from => $prev->{slug}) : ()),
            chain_step      => $att->{step},
            chain_source    => $att->{source},
            purpose         => $o{purpose},
            final_model     => $final_slug,
            outcome         => 'failed',
            retries         => $att->{retries} || 0,
            ($att->{probe} ? (probe => 1) : ()),
        };
        try {
            $c->model('AI')->log_usage($c,
                provider      => $att->{provider},
                model         => $att->{model},
                status        => 'error',
                error_message => substr(($att->{error} // $att->{reason} // 'failed'), 0, 1000),
                request_type  => $o{request_type} || 'chat',
                duration_ms   => $att->{duration_ms},
                metadata      => { %{ $o{ledger_meta} || {} }, fallover => $fo },
            );
        } catch {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_ledger_failover', "ledger write failed: $_");
        };
        $prev = $att;
    }
    if (!$final && $o{all_exhausted}) {
        try {
            $c->model('AI')->log_usage($c,
                provider      => 'router',
                model         => 'all_exhausted',
                status        => 'all_exhausted',
                error_message => $ALL_EXHAUSTED_MSG,
                request_type  => $o{request_type} || 'chat',
                metadata      => { %{ $o{ledger_meta} || {} }, fallover => {
                    fallback_reason => 'all_exhausted', reason => 'all_exhausted',
                    attempt_no => scalar(@$failed), purpose => $o{purpose},
                    requested => $o{requested}, final_model => 'none',
                    ($prev ? (fallback_from => $prev->{slug}) : ()),
                    attempts => [ map { "$_->{slug}:$_->{reason}" } @$failed ],
                    skipped  => [ map { "$_->{slug}:$_->{reason}" } @{ $o{skipped} || [] } ],
                } },
            );
        } catch {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_ledger_failover', "all_exhausted ledger write failed: $_");
        };
    }
}

sub chat_with_fallback {
    my ($self, $c, $provider_name, $use_model, $messages, %opts) = @_;

    # Refuse before any hop, including the free/Ollama fallback. A miss here
    # would send the same prompt to the next provider.
    my $harm = eval {
        require Comserv::Util::AI::HarmRefusal;
        Comserv::Util::AI::HarmRefusal::scan_messages($messages);
    };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'chat_with_fallback',
            "HarmRefusal failed closed: $@");
        return {
            success => 0,
            refused => 1,
            error   => 'Chat safety check failed. The question was not sent.',
        };
    }
    if ($harm) {
        my $uid = eval { $c->session->{user_id} };
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'chat_with_fallback',
            Comserv::Util::AI::HarmRefusal::log_line($harm, $uid));
        return Comserv::Util::AI::HarmRefusal::reply_hash($harm);
    }

    if (my $killed = $self->_model_is_killed($c, $provider_name, $use_model)) {
        my $why = (ref $killed eq 'HASH' && $killed->{reason}) ? $killed->{reason} : 'operator';
        $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'chat_with_fallback',
            "Kill switch blocked $provider_name/$use_model ($why)");
        return {
            success  => 0,
            killed   => 1,
            error    => "Model $provider_name/$use_model is stopped ($why). Unkill it on /ai/usage.",
            provider => $provider_name,
            model    => $use_model,
        };
    }

    my $ld      = $opts{chains} || Comserv::Util::AI::ModelChains->load($c);
    my $k       = $self->_failover_knobs($ld);
    my $health  = $opts{health} || Comserv::Util::AI::ModelHealth->new(
                      path => Comserv::Util::AI::ModelHealth->default_path($c));
    my $signals = $opts{signals} || $self->health_signals($c, $k, $health);
    my $purpose = $opts{purpose} || 'chat';
    my %pass    = (
        ($opts{use_search} ? (use_search => 1) : ()),
        ($opts{max_tokens} ? (max_tokens => $opts{max_tokens}) : ()),
        # Forwarded to the provider call (todo #2883): purpose/phase pick the
        # reply budget, reasoning_max_tokens caps a thinking model's thinking.
        ($opts{purpose} ? (purpose => $opts{purpose}) : ()),
        ($opts{phase}   ? (phase   => $opts{phase})   : ()),
        ($opts{reasoning_max_tokens} ? (reasoning_max_tokens => $opts{reasoning_max_tokens}) : ()),
    );

    my $guard   = $opts{guard} || $self->supergrok_guard($c);
    my %seen;
    my @queue = $self->failover_candidates($c, $provider_name, $use_model,
        chains => $ld, purpose => $purpose, verdicts => $signals->{verdicts}, knobs => $k,
        guard => $guard,
        (exists $opts{failover} ? (failover => $opts{failover}) : ()));
    $seen{ $_->{slug} } = 1 for grep { !$_->{placeholder} } @queue;

    my (@attempts, @failed, @skipped, $postcheck_keep, %down);
    my $attempt_no = 0;
    # Last resort (once): queue ran dry with no answer -> try Super Grok
    # (xai-oauth, still subject to the guard via _skip_reason) and local Ollama
    # before reporting all_exhausted. Never paid OpenRouter.
    # A skip-only drain (effectiveness_replace, budget, empty ollama|auto)
    # must enqueue this too. The old site only ran after a failed HTTP attempt,
    # so a replace-verdict default with no other live hop died as all_exhausted
    # without calling anything (git suggest, 2026-11-24).
    my $enqueue_tail = sub {
        return if $opts{_tail_added};
        return if defined $opts{failover} && !$opts{failover};
        return if @queue;
        $opts{_tail_added} = 1;
        for my $t (['supergrok', 'grok-4.7', 'last_resort'], [undef, undef, 'ollama_auto']) {
            if (!defined $t->[0]) {
                push @queue, { placeholder => 'ollama_auto', step => 99, source => 'last_resort', slug => 'ollama_auto' };
                next;
            }
            my $slug = Comserv::Util::AI::ModelHealth->normalize_slug($t->[0], $t->[1]);
            next if $seen{$slug}++ || $down{ $t->[0] };
            push @queue, { provider => $t->[0], model => $t->[1], slug => $slug, step => 99, source => $t->[2] };
        }
    };
    while (1) {
        $enqueue_tail->() unless @queue;
        last unless @queue;
        my $cand = shift @queue;
        if ($cand->{placeholder}) {
            my @exp = $self->_expand_placeholder($c, $cand, \%seen);
            unless (@exp) {
                push @skipped, { slug => $cand->{slug}, step => $cand->{step}, reason => 'no_fallback' };
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'chat_with_fallback',
                    "failover skip $cand->{slug} (step $cand->{step}): no_fallback");
            }
            unshift @queue, @exp;
            next;
        }
        # A provider that just proved unreachable (e.g. Ollama host down) is
        # not retried with another of its models in the same turn.
        if ($down{ $cand->{provider} }) {
            push @skipped, { slug => $cand->{slug}, step => $cand->{step}, reason => 'provider_unreachable' };
            next;
        }
        my $skip = $self->_skip_reason($c, $cand, knobs => $k, chains => $ld, health => $health,
            purpose => $purpose, attempt_no_ref => \$attempt_no,
            ($opts{spend} ? (spend => $opts{spend}) : ()), guard => $guard);
        if ($skip) {
            push @skipped, { slug => $cand->{slug}, step => $cand->{step}, reason => $skip };
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'chat_with_fallback',
                "failover skip $cand->{slug} (step $cand->{step}): $skip");
            next;
        }
        $attempt_no++;
        my $t0 = Time::HiRes::time();
        my $resp = $self->_chat_one_with_retry($c, $cand->{provider}, $cand->{model}, $messages, %pass);
        my ($ok, $reason, $flags) = $self->classify_result($resp, $cand->{provider}, $k);
        if ($ok && $opts{postcheck} && ref $opts{postcheck} eq 'CODE') {
            my ($text, $emptied) = $opts{postcheck}->($resp->{response});
            if ($emptied) {
                $ok = 0;
                $reason = 'postcheck_empty';
                $postcheck_keep ||= { %$resp, response => $text, postchecked => 1,
                                      provider => $cand->{provider}, _cand => $cand };
            } else {
                $resp->{response} = $text;
                $resp->{postchecked} = 1;
            }
        }
        my $att = {
            attempt_no => $attempt_no, provider => $cand->{provider}, model => $cand->{model},
            slug => $cand->{slug}, step => $cand->{step}, source => $cand->{source},
            ok => $ok ? 1 : 0, reason => $reason, probe => $cand->{probe},
            error => ($ok ? undef : (($resp && $resp->{error}) || $reason)),
            duration_ms => int((Time::HiRes::time() - $t0) * 1000),
            retries => (ref $resp eq 'HASH' ? ($resp->{retries} || 0) : 0),
            ($flags->{tokens_unreported} ? (tokens_unreported => 1) : ()),
        };
        push @attempts, $att;

        if ($ok) {
            $health->record_success($cand->{slug});
            my $prev = $failed[-1];
            $resp->{provider} = $cand->{provider};
            $resp->{model}  ||= $cand->{model};
            $resp->{attempts} = \@attempts;
            $resp->{fallover} = {
                attempt_no   => $attempt_no,
                chain_step   => $cand->{step},
                chain_source => $cand->{source},
                purpose      => $purpose,
                final_model  => $cand->{slug},
                ($prev ? (fallback_from => $prev->{slug}, fallback_reason => $prev->{reason}) : ()),
                (@skipped ? (skipped => [ map { "$_->{slug}:$_->{reason}" } @skipped ]) : ()),
                ($cand->{probe} ? (probe => 1) : ()),
                ($flags->{tokens_unreported} ? (tokens_unreported => 1) : ()),
                ($cand->{source} eq 'guard_switch' ? (guard_switch => 'supergrok_daily_cap') : ()),
            };
            if ($cand->{source} ne 'requested') {
                # Legacy fields read by Chat.pm / FocusTune / TodoRank.
                $resp->{fallback}       = 1;
                $resp->{fallback_from}  = $provider_name;
                $resp->{original_error} = @failed ? $failed[0]{error} : 'skipped: ' . join(', ', map { $_->{reason} } @skipped);
                $resp->{original_model} = $use_model;
                $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'chat_with_fallback',
                    "failover answered by $cand->{slug} (attempt $attempt_no, step $cand->{step}) after "
                    . join(', ', map { "$_->{slug}:$_->{reason}" } @failed, @skipped));
            }
            $self->_ledger_failover($c, \@failed, $cand, purpose => $purpose, %opts);
            $resp->{attempts_logged} = 1;
            return $resp;
        }

        unless ($reason eq 'postcheck_empty') {
            my $hr = $health->record_failure($cand->{slug}, $reason, %$k);
            $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'chat_with_fallback',
                "attempt $attempt_no $cand->{slug} failed ($reason)"
                . ($hr && $hr->{opened} ? '; circuit OPEN' : '') . ': ' . ($att->{error} // ''));
        }
        $down{ $cand->{provider} } = 1 if $reason eq 'unreachable' && $cand->{provider} eq 'ollama';
        # 2026-10-16: a missing/invalid key fails every model of that provider;
        # don't burn attempts on its other models this turn.
        $down{ $cand->{provider} } = 1 if $reason eq 'auth';
        push @failed, $att;
    }

    # Grounded turn where every answer was stripped to nothing: the post-check
    # already produced the honest Golden Data fallback text — return that.
    if ($postcheck_keep) {
        my $cand = delete $postcheck_keep->{_cand};
        $postcheck_keep->{success}  = 1;
        $postcheck_keep->{attempts} = \@attempts;
        $postcheck_keep->{fallover} = {
            attempt_no => $attempt_no, chain_step => $cand->{step}, purpose => $purpose,
            final_model => $cand->{slug}, outcome => 'postcheck_empty_all',
            fallback_reason => 'postcheck_empty',
        };
        my @others = grep { $_->{slug} ne $cand->{slug} || $_->{reason} ne 'postcheck_empty' } @failed;
        $self->_ledger_failover($c, \@others, $cand, purpose => $purpose, %opts);
        $postcheck_keep->{attempts_logged} = 1;
        return $postcheck_keep;
    }

    # Single-model callers (Focus-Tune, failover => 0) whose model was skipped
    # before any call (open circuit, guard, budget): no all_exhausted row - it
    # is a skip, not an outage, and must not drag the Chat ok rate down.
    if (defined $opts{failover} && !$opts{failover} && !@failed && @skipped) {
        my $why = join(', ', map { $_->{reason} } @skipped);
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'chat_with_fallback',
            "single-model call skipped $provider_name/" . ($use_model // '?') . " ($why)");
        return {
            success => 0, skipped_only => 1,
            error   => "Skipped $provider_name/" . ($use_model // '?') . ": $why",
            provider => $provider_name, model => $use_model, skipped => \@skipped, attempts_logged => 1,
            fallover => { reason => 'skipped', purpose => $purpose, final_model => 'none',
                          skipped => [ map { "$_->{slug}:$_->{reason}" } @skipped ] },
        };
    }

    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'chat_with_fallback',
        "all_exhausted for $provider_name/" . ($use_model // '?') . " purpose=$purpose: "
        . join(', ', map { "$_->{slug}:$_->{reason}" } @failed, @skipped));
    $self->_ledger_failover($c, \@failed, undef, purpose => $purpose, all_exhausted => 1,
        skipped => \@skipped, requested => "$provider_name|" . ($use_model // ''), %opts);
    eval { Comserv::Util::ModelCatalog->invalidate };
    return {
        success         => 0,
        all_exhausted   => 1,
        error           => (!@failed && @skipped)
            ? ('No AI model was called (' . join(', ', map { "$_->{slug}: $_->{reason}" } @skipped) . ').')
            : $ALL_EXHAUSTED_MSG,
        detail          => join('; ', map { "$_->{slug}: " . ($_->{error} // $_->{reason}) } @failed),
        provider        => $provider_name,
        model           => $use_model,
        attempts        => \@attempts,
        skipped         => \@skipped,
        attempts_logged => 1,
        fallover        => {
            reason => 'all_exhausted', fallback_reason => 'all_exhausted', purpose => $purpose,
            attempt_no => $attempt_no, final_model => 'none',
            attempts => [ map { "$_->{slug}:$_->{reason}" } @failed ],
            skipped  => [ map { "$_->{slug}:$_->{reason}" } @skipped ],
        },
    };
}

# -------------------------------------------------------------------
# dispatch_chat — SINGLE place that turns (model name + messages) into a
# provider response for the v2 AI system. Used by BOTH the chat widget
# (Model::AI2::Chat::process) AND the AI Focus-Tune (Controller::Api
# api_focus_top5), so Ollama / Grok / OpenRouter all route through one
# code path and never bypass the provider layer (which is what made the
# tune silently fail on non-Ollama models).
# -------------------------------------------------------------------
sub dispatch_chat {
    my ($self, $c, $requested_model, $messages, %opts) = @_;

    my $can_select = delete $opts{can_select} // 1;
    # Agent/phase are routing inputs, not provider options: forward them into the
    # selection and keep them out of chat_with_fallback (todo #2564).
    my $sel_agent  = delete $opts{agent_id};
    my $sel_phase  = delete $opts{phase};
    my $sel_nollm  = delete $opts{no_llm_classify};
    # The phase is ALSO a reply-budget input (implement => coding budget), so it
    # goes back into %opts for chat_with_fallback after selection (todo #2883).
    $opts{phase} = $sel_phase if defined $sel_phase && !ref $sel_phase && length $sel_phase;
    # log_usage => 'purpose': write the success row to the one ledger
    # (Model::AI::Usage::log -> /ai/usage, tagged branch/sitename/username) for
    # callers that do not log themselves (git commit message, GitFix, TodoRank,
    # CoA generate). Failures are already ledgered by chat_with_fallback.
    my $log_purpose = delete $opts{log_usage};
    my ($provider_name, $use_model) = $self->select_model($c,
        requested_model => $requested_model, can_select => $can_select,
        (defined $sel_agent ? (agent_id => $sel_agent) : ()),
        (defined $sel_phase ? (phase    => $sel_phase) : ()),
        (defined $sel_nollm ? (no_llm_classify => $sel_nollm) : ()));

    # Remaining opts (purpose, failover => 0, request_type, ...) go to the
    # failover walk (AISYSTEM plan §5e).
    my $t0   = Time::HiRes::time();
    my $resp = $self->chat_with_fallback($c, $provider_name, $use_model, $messages, %opts);
    $self->log_dispatch_usage($c, $resp, $log_purpose, int((Time::HiRes::time() - $t0) * 1000))
        if $log_purpose;
    return $resp;
}

# Oct 30 2026: call a USER key that has a base_url as an OpenAI-compatible endpoint with any model id the user picks.
# chat_user_endpoint($c, service => 'my-vllm', model => '...', messages => [...], key_type => 'chat', max_tokens => n)
# Only the caller's own key (or a site/owner key with a base_url for a logged-in user). Guests: refused.
# Every call is ledgered (branch/sitename/user tags + key_owner); a user's own key bills to them, not the shared caps.
sub chat_user_endpoint {
    my ($self, $c, %a) = @_;
    require Comserv::Util::AI::UserKeys;
    require Comserv::Model::AI2::Provider::OpenAICompatible;
    my $uid = eval { $c->session->{user_id} };
    return { success => 0, error => 'Please log in to use your own AI keys.' } unless defined $uid;
    my $r = Comserv::Util::AI::UserKeys->get_user_key($c, $a{service}, key_type => ($a{key_type} // 'chat'),
                                                       allow_owner => 0, ($a{schema} ? (schema => $a{schema}) : ()));
    return { success => 0, error => 'No active key with a base URL for that provider.' } unless $r->{key} && $r->{base_url};
    my $t0 = Time::HiRes::time();
    my $resp = ($a{client} || Comserv::Model::AI2::Provider::OpenAICompatible->new)->chat(
        base_url => $r->{base_url}, api_key => $r->{key}, model => $a{model}, messages => $a{messages},
        max_tokens => $a{max_tokens}, ($a{ua} ? (ua => $a{ua}) : ()), ($a{no_dns} ? (no_dns => 1) : ()));
    delete $r->{key};
    my $u = ref $resp->{usage} eq 'HASH' ? $resp->{usage} : {};
    my %row = (provider => "user:$r->{service}", model => ($a{model} // 'unknown'),
               prompt_tokens => $u->{prompt_tokens} // 0, completion_tokens => $u->{completion_tokens} // 0,
               duration_ms => int((Time::HiRes::time() - $t0) * 1000), request_type => 'chat_user_endpoint',
               status => ($resp->{success} ? 'success' : 'error'), error_message => ($resp->{success} ? undef : $resp->{error}),
               estimated_cost_usd => 0,   # billed by the user's own provider; we do not know their price
               key_tags => Comserv::Util::AI::UserKeys->usage_tags({ %$r, key => 1 }),
               metadata => { via => 'AI2::Router::chat_user_endpoint', base_url_host => ($r->{base_url} =~ m{^https?://([^/:]+)})[0] });
    $row{response_text} = $resp->{response} if $resp->{success};
    unless ($a{no_log}) {
        eval { require Comserv::Model::AI::Usage; Comserv::Model::AI::Usage->new->log($c, %row); 1 };
    }
    $resp->{ledger_row} = \%row if $a{return_row};
    return $resp;
}

# One success row per dispatch for callers without their own usage logging.
# OpenRouter answers are skipped: Provider::OpenRouter already writes an audit
# row for every call (would double count). Returns 1 when a row was written.
sub log_dispatch_usage {
    my ($self, $c, $resp, $purpose, $duration_ms) = @_;
    return 0 unless ref $c && ref $resp eq 'HASH' && $resp->{success};
    my $provider = $resp->{provider} // 'unknown';
    return 0 if lc $provider eq 'openrouter';
    my $u  = ref $resp->{usage} eq 'HASH' ? $resp->{usage} : {};
    my $pt = $u->{prompt_tokens}     // $u->{prompt_eval_count} // $u->{input_tokens}  // 0;
    my $ct = $u->{completion_tokens} // $u->{eval_count}        // $u->{output_tokens} // 0;
    my %row = (
        provider          => $provider,
        model             => $resp->{model} // 'unknown',
        prompt_tokens     => $pt,
        completion_tokens => $ct,
        duration_ms       => $duration_ms,
        request_type      => substr($purpose, 0, 50),
        status            => 'success',
        response_text     => $resp->{response},
        (ref $resp->{fallover} eq 'HASH' ? (fallover => $resp->{fallover}) : ()),
        metadata          => { purpose => $purpose, surface => $purpose, via => 'AI2::Router::dispatch_chat' },
    );
    my $ok = eval {
        my $ai = eval { $c->model('AI') };
        if ($ai && $ai->can('log_usage')) { $ai->log_usage($c, %row) }
        else { require Comserv::Model::AI::Usage; Comserv::Model::AI::Usage->new->log($c, %row) }
        1;
    };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'log_dispatch_usage',
        "usage log failed for $purpose: $@") unless $ok;
    return $ok ? 1 : 0;
}

# #2380 — live failover list for diagnostics / auto-sync (no hardcoded slugs).
sub failover_snapshot {
    my ($self, $c) = @_;
    my ($free, $local) = $self->pick_free_fallback($c);
    return {
        free_openrouter => $free,
        ollama          => $local,
        cache_gen       => $Comserv::Util::ModelCatalog::CACHE_GEN,
        cache_age_s     => time() - ($Comserv::Util::ModelCatalog::CACHE_AT || 0),
    };
}

# -------------------------------------------------------------------
# get_available_models — merged view across all providers.
#
# Local Ollama tags + external (x.ai / OpenRouter) catalog. External models
# come from the user's configured API keys; if none, only local is returned.
# Avoids raw SQL — reads keys via DBIx::Class resultset like v1 does.
# -------------------------------------------------------------------
sub get_available_models {
    my ($self, $c, %opts) = @_;

    my @all;

    # Baseline: a small static list of confirmed-free OpenRouter models. This
    # guarantees the catalog is never empty on hosts with no API keys or where
    # Ollama / external provider probes fail. Live provider lists overlay below.
    push @all, $self->_default_free_catalog($c);

    # --- Local Ollama ---
    # Ollama is slow and can block Starman workers for tens of seconds when the
    # host is down. It must NOT be probed during ordinary page rendering. Only
    # refresh when an AI surface explicitly asks for the live list.
    # Production1 is image-only and cannot reach the workstation Ollama host.
    my $system_identifier = $ENV{SYSTEM_IDENTIFIER} // '';
    my $skip_ollama = $system_identifier =~ /^(?:production1|comservproduction1)$/i
                   || !$opts{include_ollama};

    unless ($skip_ollama) {
    # v2 parity with v1 get_user_providers: emit Ollama entries on hosts where
    # local AI is configured and reachable.
    try {
        my $ollama = $c->model('AI2::Provider::Ollama');
        my ($host, $port) = $ollama->resolve_host($c);
        my $reachable = $ollama && $ollama->check_connection($c, $host, $port);
        if ($reachable) {
            my $models = $ollama->list_models($c, $host, $port) || [];
            my $added = 0;
            for my $m (@$models) {
                my $name = ref($m) ? ($m->{name} || '') : $m;
                next unless $name;
                push @all, {
                    id       => $name,
                    name     => $name,
                    provider => 'ollama',
                    label    => "Ollama: $name",
                    local    => 1,
                };
                $added++;
            }
            unless ($added) {
                # Reachable but no models installed — still surface the group.
                push @all, {
                    id       => 'ollama_empty',
                    name     => 'ollama_empty',
                    provider => 'ollama',
                    label    => 'Ollama (no models installed)',
                    local    => 1,
                    unreachable => 0,
                };
            }
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'get_available_models', "Ollama unreachable at $host:$port — emitting sentinel");
            push @all, {
                id          => 'ollama_unreachable',
                name        => 'ollama_unreachable',
                provider    => 'ollama',
                label       => "Ollama ($host:$port unreachable)",
                local       => 1,
                unreachable => 1,
            };
        }
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
            'get_available_models', "Ollama discovery failed: $_");
        push @all, {
            id          => 'ollama_unreachable',
            name        => 'ollama_unreachable',
            provider    => 'ollama',
            label       => 'Ollama (unreachable)',
            local       => 1,
            unreachable => 1,
        };
    };
    }

# Minimal static list used as the cheap default catalog, built on app startup
# and ordinary page requests without probing Ollama or any external provider.
# It covers the common free/cheap defaults so chat has something usable until
# an explicit refresh pulls the live list.
sub _default_free_catalog {
    my ($self, $c) = @_;
    # §5e: free OpenRouter slugs come from data/ai_model_chains.json (all
    # purposes, removals applied). The hard-coded trio below is only the
    # last-resort default when the chains yield nothing.
    my @slugs = eval {
        my $ld = Comserv::Util::AI::ModelChains->load($c);
        my %s;
        grep { !$s{$_}++ }
        map  { my ($p, $m) = split /\|/, $_, 2; $m }
        grep { /^(?:openrouter|external)\|.+:free$/ }
        map  { Comserv::Util::AI::ModelChains->chain($ld, $_) } @Comserv::Util::AI::ModelChains::PURPOSES;
    };
    @slugs = ('nvidia/nemotron-3.5-lightning:free',
              'nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free') unless @slugs;
    return (
        (map { { name => $_, provider => 'openrouter', label => "OpenRouter: $_", local => 0, free => 1,
                 price_prompt => 0, price_completion => 0 } } @slugs),
        { name => 'ollama_unreachable', provider => 'ollama',
          label => 'Ollama (refresh to see local models)', local => 1,
          unreachable => 1, disabled => 1 },
    );
}

    # --- External (x.AI / OpenRouter) ---
    # Driven by key *resolution*, not by the presence of a UserApiKeys row.
    # A provider is shown (with its live model catalog) when a key can be
    # resolved (k8s secret / env var / DBEncy); otherwise it appears as a
    # non-selectable "configure key" note so the user knows why it's empty.
    # We never emit a bare service-name id (e.g. "grok") as a selectable
    # model — that would be sent to chat and fail with "model not found".
    my %external = (
        supergrok  => 'AI2::Provider::Grok',
        grok       => 'AI2::Provider::Grok',
        openrouter => 'AI2::Provider::OpenRouter',
    );
    for my $svc (qw(supergrok grok openrouter)) {
        my $cls  = $external{$svc};
        my $prov = try { $c->model($cls) } catch { undef };
        unless ($prov && $prov->can('list_models') && $prov->can('_resolve_api_key')) {
            push @all, { name => $svc . '_unconfigured', provider => $svc,
                         label => ucfirst($svc) . ' (unavailable)', local => 0,
                         needs_key => 1, disabled => 1 };
            next;
        }

        my $has_key;
        my $listed;
        if ($svc eq 'supergrok' && $prov->can('resolve_prepaid_key')) {
            $has_key = try { $prov->resolve_prepaid_key($c) } catch { undef };
            $listed  = try { $prov->list_models($c, undef, mode => 'prepaid') } catch { undef }
                if $has_key;
        }
        elsif ($svc eq 'grok' && $prov->can('resolve_paid_key')) {
            $has_key = try { $prov->resolve_paid_key($c) } catch { undef };
            $listed  = try { $prov->list_models($c, undef, mode => 'paid') } catch { undef }
                if $has_key;
        }
        else {
            # guest => 1 only takes effect on the guest-chat path (stash flag).
            $has_key = try { $prov->_resolve_api_key($c, undef, ($svc eq 'openrouter' ? (guest => 1) : ())) } catch { undef };
            $listed  = try { $prov->list_models($c, ($c->session->{user_id} ? undef : $has_key)) } catch { undef } if $has_key;
        }

        if ($has_key) {
            if ($listed && $listed->{success} && $listed->{models} && @{$listed->{models}}) {
                for my $m (@{$listed->{models}}) {
                    # price_known distinguishes "this costs $0" (a genuinely
                    # free model) from "the provider published no price"
                    # (x.AI /v1/models returns no pricing at all). Defaulting
                    # the latter to 0 made every Grok model look free and
                    # leaked the paid x.AI catalog to guest-tier users.
                    my $known = exists $m->{price_known}
                        ? ($m->{price_known} ? 1 : 0)
                        : ( (defined $m->{price_prompt} || defined $m->{price_completion}
                             || ($m->{pricing} && %{$m->{pricing}}) ) ? 1 : 0 );
                    push @all, {
                        name     => $m->{id},
                        provider => $svc,
                        label    => ($m->{label} || $m->{id}) . " ($svc)",
                        local    => 0,
                        prepaid  => ($svc eq 'supergrok' || $m->{prepaid}) ? 1 : 0,
                        pricing          => $m->{pricing}        || {},
                        # Keep undef when unknown — consumers must NOT read
                        # undef as zero/free.
                        price_prompt     => $m->{price_prompt},
                        price_completion => $m->{price_completion},
                        price_known      => $known,
                    };
                }
                next;
            }
            push @all, { name => $svc . '_error', provider => $svc,
                         label => ucfirst($svc) . ' (key set, list failed: '
                                 . ($listed->{error} // 'unknown') . ')',
                         local => 0, needs_key => 1, disabled => 1 };
        } else {
            push @all, { name => $svc . '_needs_key', provider => $svc,
                         label => ucfirst($svc) . ' (configure API key to list models)',
                         local => 0, needs_key => 1, disabled => 1 };
        }
    }

    # Sanitize: upstream provider JSON (Ollama /api/tags, OpenRouter /v1/models)
    # can occasionally return a malformed entry (a bare string or array instead
    # of a model object). Drop anything that isn't a hashref so the downstream
    # grouping in /ai2/providers and ModelCatalog never hits "Not a HASH
    # reference". Log the offending element tagged by provider so the source
    # (and the exact bad payload) is visible in the error audit.
    my @clean;
    for my $m (@all) {
        if (ref $m eq 'HASH') {
            push @clean, $m;
        } else {
            # We can't read a provider off a non-hash element; infer a hint from
            # the element shape so the log points at the likely culprit.
            my $hint = defined $m
                ? (ref $m ? ref($m) : "scalar '$m'")
                : 'undef';
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'get_available_models',
                "Dropping non-hash catalog element: $hint");
        }
    }
    @all = @clean;

    # ROLE FILTER — applied ONCE here, at the single source of truth, so every
    # consumer (ModelCatalog, /ai2/providers, the widget, /ai, git dashboard)
    # is role-filtered without each list re-implementing it. Tiers:
    #   guest  : free OpenRouter + Ollama local only (no paid, no Grok)
    #   member : free + cheap + mid (premium > $5 / 1M excluded, no Grok)
    #   priv   : everything (admin / developer)
    @all = $self->_role_filter_models($c, \@all);

    return \@all;
}

# Keep only the models a role tier may see. Mirrors ModelCatalog's tiers so the
# two paths (direct Router use and ModelCatalog caching) agree.
sub _role_filter_models {
    my ($self, $c, $all) = @_;
    my $tier = $self->_role_tier($c);
    return @$all if $tier eq 'priv';
    my @out;
    for my $m (@$all) {
        next if $m->{disabled} || $m->{needs_key} || $m->{unreachable};
        my $svc  = $m->{provider} || '';
        my $free = $m->{free} || ( ($m->{name} // '') =~ /:free$/ ? 1 : 0 );
        # Zero-priced external entries (e.g. stealth/ox-alpha, openrouter/auto)
        # cost nothing — treat them as free so the guest/member tiers keep them
        # (mirrors the JS cost logic in daily-plan-utils.js / model-select.js).
        #
        # CRITICAL: only trust a zero price when the price is actually KNOWN.
        # x.AI's /v1/models returns no pricing field, so every Grok model used
        # to arrive with price_prompt/price_completion == 0 and was classified
        # "free" — labelling paid Grok models free and leaking the whole paid
        # x.AI catalog to guest-tier users. price_known gates that inference.
        unless ($free) {
            my $known = $m->{price_known};
            $known = ( defined $m->{price_prompt} || defined $m->{price_completion}
                       || ($m->{pricing} && %{$m->{pricing}}) ) ? 1 : 0
                unless defined $known;
            if ($known && !$m->{local}) {
                my $pp = ($m->{price_prompt}     // 0) + 0;
                my $pc = ($m->{price_completion} // 0) + 0;
                my $pricing_prompt = ($m->{pricing} && %{$m->{pricing}})
                    ? (($m->{pricing}{prompt} // 0) + 0) : 0;
                $free = 1 if $pp == 0 && $pc == 0 && $pricing_prompt == 0;
            }
        }
        my $local = $m->{local} || ( $svc eq 'ollama' ? 1 : 0 );
        if ($tier eq 'guest') {
            push @out, $m if $free || $local;
        } else { # member
            next if $svc eq 'grok' || $svc eq 'supergrok';
            my $pp = ($m->{price_prompt}     // 0) + 0;
            my $pc = ($m->{price_completion} // 0) + 0;
            my $max = ( $pp > $pc ) ? $pp : $pc;
            next if $max > 5;   # premium excluded for members
            push @out, $m;
        }
    }
    return \@out;
}

sub _role_tier {
    my ($self, $c) = @_;
    return Comserv::Util::ModelCatalog->_role_tier($c);
}

# -------------------------------------------------------------------
# get_recommended_models — role/context-aware recommendations for the UI.
# -------------------------------------------------------------------
sub get_recommended_models {
    my ($self, $c, %opts) = @_;
    my $context_key = $self->_context_for($opts{agent_id} // $opts{page_context} // 'general');
    my $prefs = $CONTEXT_PREFS{$context_key} || $CONTEXT_PREFS{general};

    my @rec;
    for my $p (@$prefs) {
        push @rec, { name => "$p:latest", label => ucfirst($p) . ' (recommended)', context => $context_key };
        last if @rec >= 3;
    }
    return \@rec;
}

# -------------------------------------------------------------------
# Branch list for the editor popup (git plumbing, safe fallback).
# -------------------------------------------------------------------
sub get_available_branches {
    my ($self, $c) = @_;

    try {
        my $project_root = $c->path_to('')->stringify;
        # git -C, never chdir: a request handler must not move the process cwd
        # (see Admin/Git.pm). The old chdir/`chdir $ENV{PWD}` pair "restored" the
        # cwd to $PWD, but under a systemd unit PWD is inherited from the user
        # manager and equals $HOME - so the first branch-list call parked the
        # whole server in /home/shanta. commit-gate verifies a Git-page server by
        # its cwd, so every merge then failed with "ancestor 'perl' is not a
        # Comserv server" (2026-12-14). List-form open: no shell, no quoting.
        my @branches;
        if (open(my $bf, '-|', 'git', '-C', $project_root, 'branch',
                 '--format=%(refname:short)')) {
            local $/;
            my $out = <$bf>;
            close $bf;
            @branches = grep { length } split /\n/, ($out // '');
        }
        if ($? != 0) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__,
                'get_available_branches', "Git failed for $project_root");
            return ['main'];
        }
        return \@branches || ['main'];
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__,
            'get_available_branches', "Exception: $_");
        return ['main'];
    };
}

# Placeholder routing stub retained for API compatibility.
sub route_request {
    my ($self, $c, %args) = @_;
    my ($prov, $model) = $self->select_model($c, %args);
    return { success => 1, provider => $prov, model => $model };
}

# -------------------------------------------------------------------
# AIMPS W1.1 (#2026/#2028/#2029) — page-class shortlists.
# One brain: every picker asks the Router. No per-page model arrays.
# Classes are capability patterns, never a hardcoded slug list.
# -------------------------------------------------------------------
sub infer_page {
    my ($self, $path) = @_;
    $path = lc($path // '');
    $path =~ s{^https?://[^/]+}{};
    return 'editor'   if $path =~ /editor|ai2editor|\/ai2\/edit/;
    return 'git'      if $path =~ /\/git(\/|$)|admin\/git/;
    return 'planning' if $path =~ /planning|\/todo/;
    return 'herb'     if $path =~ /herb|ency|content|documentation/;
    return 'chat';
}

sub page_class_for {
    my ($self, $page) = @_;
    $page = lc($page // '');
    $page =~ s{^/+}{};
    return 'coding'  if $page =~ /^(editor|git|code|ai2editor)\b/;
    return 'coding'  if $page =~ /editor|ai2editor/;
    return 'general';
}

# Slug ("provider|model") of a catalog row in either shape (raw Router or flat).
sub _model_slug {
    my ($self, $m) = @_;
    return '' unless $m && ref($m) eq 'HASH';
    my $v = $m->{value} // '';
    return $v if $v =~ /\|/;
    my $prov = $m->{provider} // '';
    my $name = $m->{name} // $m->{id} // $v;
    $name =~ s/^[^|]+\|// if $name =~ /\|/;
    return length $prov && length $name ? "$prov|$name" : $name;
}

# classify_model($m, \%coding_slugs): the second argument (optional) is the set
# of "provider|model" slugs in the coding chain of data/ai_model_chains.json
# (todo #2924 E9). Chain members are coding models whatever their name is.
sub classify_model {
    my ($self, $m, $coding_set) = @_;
    return 'unknown' unless $m && ref($m) eq 'HASH';
    my $svc  = lc($m->{provider} // '');
    my $name = $m->{name} // $m->{id} // $m->{value} // '';
    $name =~ s/^[^|]+\|//;
    # SuperGrok is the prepaid coding stack (AISYSTEM W1.0). Never treat it as
    # "general" or the editor shortlist hides every grok-* option.
    return 'coding' if $svc eq 'supergrok' || $m->{prepaid};
    if ($coding_set && ref $coding_set eq 'HASH') {
        my $slug = $self->_model_slug($m);
        return 'coding' if length $slug && $coding_set->{$slug};
    }
    # nemotron: the pinned coding default (nemotron-3.5-lightning) matched no
    # other name, so the editor list used to hide it (E9). Regex is the fallback
    # when the chain file cannot be read.
    return 'coding' if $name =~ /coder|code|hy3|north-mini|starcoder|deepseek-v|qwen3-coder|qwen2\.5-coder|grok-build|grok-code|nemotron/i;
    return 'general';
}

# coding_chain_slugs($c) -> { "provider|model" => 1 } for chain_coding.
sub coding_chain_slugs {
    my ($self, $c) = @_;
    my %set;
    eval {
        require Comserv::Util::AI::ModelChains;
        my $ld = Comserv::Util::AI::ModelChains->load($c);
        $set{$_} = 1 for Comserv::Util::AI::ModelChains->chain($ld, 'coding');
        1;
    };
    return \%set;
}

# Filter an already-built catalog (raw Router or flattened ModelCatalog shape).
# coding  → coding-class models (fallback to general if none matched)
# general → non-coding chat models, capped so herb/planning are not 397 long
sub shortlist_models {
    my ($self, $models, %opts) = @_;
    return [] unless $models && ref($models) eq 'ARRAY';
    my $page  = $opts{page} || 'chat';
    return [ grep { $_ && ref($_) eq 'HASH' } @$models ] if $page eq 'all';
    my $class = $opts{class} || $self->page_class_for($page);
    my $max   = $opts{max};
    $max = ($class eq 'coding' ? 40 : 24) unless defined $max;
    # Coding-chain membership (data/ai_model_chains.json chain_coding).
    my %cset;
    if ($opts{coding_slugs}) {
        %cset = ref $opts{coding_slugs} eq 'HASH' ? %{ $opts{coding_slugs} } : map { $_ => 1 } @{ $opts{coding_slugs} };
    }

    my @kept;
    for my $m (@$models) {
        next unless $m && ref($m) eq 'HASH';
        next if $m->{disabled} || $m->{needs_key} || $m->{unreachable};
        my $mc = $self->classify_model($m, \%cset);
        if ($class eq 'coding') {
            push @kept, $m if $mc eq 'coding';
        }
        else {
            push @kept, $m if $mc eq 'general';
        }
    }
    if ($class eq 'coding' && !@kept) {
        @kept = grep {
            $_ && ref($_) eq 'HASH'
            && !$_->{disabled} && !$_->{needs_key} && !$_->{unreachable}
        } @$models;
    }

    my $is_sg = sub {
        my ($m) = @_;
        return 1 if lc($m->{provider} // '') eq 'supergrok';
        return 1 if $m->{prepaid};
        my $id = $m->{value} // $m->{name} // '';
        return $id =~ /^supergrok\|/i ? 1 : 0;
    };
    my $cost_of = sub {
        my ($m) = @_;
        my $pp = ($m->{price_prompt}     // 0) + 0;
        my $pc = ($m->{price_completion} // 0) + 0;
        return ($pp > $pc) ? $pp : $pc;
    };
    my $is_free = sub {
        my ($m) = @_;
        my $n = $m->{name} // $m->{value} // $m->{id} // '';
        return 1 if $m->{free} || $n =~ /:free$/i;
        return 1 if !$m->{local} && $cost_of->($m) == 0 && !($m->{price_tier} // '');
        return 0;
    };
    # Chain members are flagged for the client and are never cut by the cap:
    # the pinned default must always stay in the list.
    my $in_chain = sub { my ($m) = @_; my $sl = $self->_model_slug($m); return (length $sl && $cset{$sl}) ? 1 : 0 };
    @kept = map { $in_chain->($_) ? { %$_, in_coding_chain => 1 } : $_ } @kept;
    my @sg   = grep { $is_sg->($_) } @kept;
    my @rest = grep { !$is_sg->($_) } @kept;
    my @sorted_rest = sort {
        my $af = $is_free->($a) ? 0 : 1;
        my $bf = $is_free->($b) ? 0 : 1;
        return $af <=> $bf if $af != $bf;
        my $ca = $cost_of->($a);
        my $cb = $cost_of->($b);
        return $ca <=> $cb if $ca != $cb;
        my $ac = ($self->classify_model($a) eq 'coding') ? 0 : 1;
        my $bc = ($self->classify_model($b) eq 'coding') ? 0 : 1;
        return $ac <=> $bc if $ac != $bc;
        my $an = lc($a->{name} // $a->{value} // '');
        my $bn = lc($b->{name} // $b->{value} // '');
        return $an cmp $bn;
    } @rest;
    my $rest_max = $max - scalar(@sg);
    $rest_max = 0 if $rest_max < 0;
    if (@sorted_rest > $rest_max) {
        my @must = grep { $_->{in_coding_chain} } @sorted_rest;
        my @cut  = @sorted_rest[ 0 .. $rest_max - 1 ];
        my %have = map { $self->_model_slug($_) => 1 } @cut;
        push @cut, grep { !$have{ $self->_model_slug($_) } } @must;
        @sorted_rest = @cut;
    }
    return [ @sg, @sorted_rest ];
}

__PACKAGE__->meta->make_immutable;

1;
