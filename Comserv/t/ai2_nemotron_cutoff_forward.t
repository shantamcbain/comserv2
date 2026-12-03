use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

# todo #2883 (2026-12-02): Nemotron cut-off on the Git commit-message suggest.
#   1. Router passes purpose + phase (+ reasoning cap) down to the provider call.
#   2. purpose => 'coding' is a coding call even with no phase.
#   3. OpenRouter request body carries the `reasoning` cap for thinking models.

BEGIN {
    use_ok('Comserv::Model::AI2::Router');
    use_ok('Comserv::Model::AI2::Provider::OpenRouter');
    use_ok('Comserv::Util::AI::ReplyBudget');
}
my $R = 'Comserv::Util::AI::ReplyBudget';

# --- 2. is_coding_call / reply_max_tokens ----------------------------------
is $R->is_coding_call(undef, purpose => 'coding'), 1,
    'purpose=coding with NO phase is a coding call (the Git suggest case)';
is $R->reply_max_tokens(undef, purpose => 'coding'), 16384,
    'purpose=coding with no phase gets the 16384 budget';
is $R->is_coding_call(undef, purpose => 'coding', phase => 'clarify'), 0,
    'clarify phase still excluded';
is $R->is_coding_call(undef, purpose => 'chat'), 0, 'chat purpose is not coding';
is $R->is_coding_call(undef, purpose => 'CODING', phase => ''), 1, 'case-insensitive, empty phase';
is $R->reply_max_tokens(undef, purpose => 'chat'), 4096, 'chat stays 4096';

# --- reasoning_param -------------------------------------------------------
my $nemo = 'nvidia/nemotron-3.5-lightning:free';
is_deeply $R->reasoning_param(undef, model => $nemo, reasoning_max_tokens => 2048, purpose => 'coding'),
    { max_tokens => 2048 }, 'explicit short-task cap 2048 is sent';
is_deeply $R->reasoning_param(undef, model => $nemo, purpose => 'coding'),
    { max_tokens => 8192 }, 'coding call without explicit cap: 8192 (half of 16384)';
is_deeply $R->reasoning_param(undef, model => $nemo),
    { max_tokens => 2048 }, 'plain 4096 chat: capped at half = 2048';
is_deeply $R->reasoning_param(undef, model => $nemo, reasoning_max_tokens => 9000, max_tokens => 4096),
    { max_tokens => 2048 }, 'cap never exceeds half of the reply budget';
is_deeply $R->reasoning_param(undef, model => $nemo, reasoning_max_tokens => 100, purpose => 'coding'),
    { max_tokens => 1024 }, 'cap floor is 1024';
is $R->reasoning_param(undef, model => $nemo, max_tokens => 1500), undef,
    'budget too small to cap safely: nothing sent';
is $R->reasoning_param(undef, model => 'anthropic/claude-sonnet-5.5', purpose => 'coding'), undef,
    'non-reasoning-by-default model (Claude) is never given a reasoning param';
is $R->reasoning_param(undef, model => 'qwen2.5-coder:14b'), undef, 'ollama model untouched';
is_deeply $R->reasoning_param(undef, model => "openrouter|$nemo", reasoning_max_tokens => 2048),
    { max_tokens => 2048 }, 'provider| prefix tolerated';

# --- 1. Router pass-through ------------------------------------------------
my $router = Comserv::Model::AI2::Router->new;
{
    no warnings 'redefine';
    my $seen;
    local *Comserv::Model::AI2::Router::_chat_one_with_retry = sub {
        my ($self, $c, $prov, $model, $messages, %opts) = @_;
        $seen = { %opts };
        return { success => 1, response => 'ok', provider => $prov, model => $model };
    };
    my $out = $router->chat_with_fallback(undef, 'openrouter', $nemo,
        [ { role => 'user', content => 'hi' } ],
        purpose => 'coding', phase => 'plan', reasoning_max_tokens => 2048, max_tokens => 900);
    ok $out && $out->{success}, 'chat_with_fallback answered';
    is $seen->{purpose}, 'coding', 'purpose reaches the per-hop call';
    is $seen->{phase}, 'plan', 'phase reaches the per-hop call';
    is $seen->{reasoning_max_tokens}, 2048, 'reasoning cap reaches the per-hop call';
    is $seen->{max_tokens}, 900, 'max_tokens still forwarded';

    $router->chat_with_fallback(undef, 'openrouter', $nemo, [ { role => 'user', content => 'hi' } ]);
    ok !exists $seen->{purpose} && !exists $seen->{phase},
        'no purpose given: nothing invented (default chat purpose is routing only)';
}

# _chat_one hands purpose/phase to the provider's chat()
{
    my %got;
    {
        package FakeProv;
        sub new { bless {}, shift }
        sub chat { my ($s, $c, %a) = @_; %got = %a; return { success => 1, response => 'x' } }
        package FakeC;
        sub new { bless {}, shift }
        sub model { FakeProv->new }
    }
    my $resp = $router->_chat_one(FakeC->new, 'openrouter', $nemo, [ { role => 'user', content => 'hi' } ],
        purpose => 'coding', phase => 'implement', reasoning_max_tokens => 2048);
    ok $resp->{success}, '_chat_one reached the fake provider';
    is $got{purpose}, 'coding', 'provider chat() receives purpose';
    is $got{phase}, 'implement', 'provider chat() receives phase';
    is $got{reasoning_max_tokens}, 2048, 'provider chat() receives reasoning cap';
    ok $got{via_router}, 'provider told the purpose is a routing class (ledger keeps its own tag)';

    %got = ();
    $router->_chat_one(FakeC->new, 'openrouter', $nemo, [ { role => 'user', content => 'hi' } ]);
    ok !exists $got{purpose} && !exists $got{phase} && !exists $got{via_router},
        'plain call: provider args unchanged from before';
}

# dispatch_chat: phase is both a routing input and a budget input
{
    no warnings 'redefine';
    my ($sel, $cwf);
    local *Comserv::Model::AI2::Router::select_model = sub { my ($s, $c, %a) = @_; $sel = {%a}; return ('openrouter', $nemo) };
    local *Comserv::Model::AI2::Router::chat_with_fallback = sub { my ($s, $c, $p, $m, $msgs, %o) = @_; $cwf = {%o}; return { success => 1, response => 'ok' } };
    $router->dispatch_chat(undef, '', [ { role => 'user', content => 'hi' } ],
        can_select => 1, phase => 'implement', purpose => 'coding', agent_id => 'programming');
    is $sel->{phase}, 'implement', 'dispatch_chat still passes phase into model selection';
    is $cwf->{phase}, 'implement', 'dispatch_chat forwards phase to chat_with_fallback too';
    is $cwf->{purpose}, 'coding', 'dispatch_chat forwards purpose';
    ok !exists $cwf->{agent_id}, 'agent_id stays a routing-only input';
}

# --- 3. OpenRouter request body -------------------------------------------
{
    require LWP::UserAgent;
    require HTTP::Response;
    require JSON;
    my @bodies;
    no warnings 'redefine';
    local *LWP::UserAgent::request = sub {
        my ($ua, $req) = @_;
        push @bodies, JSON::decode_json($req->content);
        my $res = HTTP::Response->new(200, 'OK');
        $res->content(JSON::encode_json({ id => 'g1', choices => [ { message => { content => 'feat: x' }, finish_reason => 'stop' } ], usage => {} }));
        return $res;
    };
    local *Comserv::Model::AI2::Provider::OpenRouter::_resolve_api_key = sub { 'test-key-not-real' };
    local *Comserv::Model::AI2::Provider::OpenRouter::_audit_ledger = sub { 1 };
    my $prov = Comserv::Model::AI2::Provider::OpenRouter->new;
    my $c = bless {}, 'FakeCtx';
    {
        package FakeCtx;
        sub session { +{} } sub stash { +{} } sub model { undef }
    }
    my @m = ({ role => 'user', content => 'write a commit message' });
    my $r1 = eval { $prov->_chat_http($c, model => $nemo, messages => \@m, purpose => 'coding', reasoning_max_tokens => 2048) };
    ok $r1 && $r1->{success}, 'fake OpenRouter call succeeded' or diag $@;
    is $bodies[0]{max_tokens}, 16384, 'purpose=coding with no phase: request max_tokens is 16384';
    is_deeply $bodies[0]{reasoning}, { max_tokens => 2048 }, 'request body carries reasoning {max_tokens:2048}';

    $prov->_chat_http($c, model => 'anthropic/claude-sonnet-5.5', messages => \@m, purpose => 'coding');
    ok !exists $bodies[1]{reasoning}, 'Claude request has no reasoning param';

    $prov->_chat_http($c, model => $nemo, messages => \@m);
    is $bodies[2]{max_tokens}, 4096, 'plain chat request stays at 4096';
    is_deeply $bodies[2]{reasoning}, { max_tokens => 2048 }, 'plain chat on a thinking model is capped at half';
}

done_testing();
