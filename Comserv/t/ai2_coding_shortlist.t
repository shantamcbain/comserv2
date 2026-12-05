#!/usr/bin/env perl
# todo #2924 (E9): the editor/code model list must keep models in the coding
# chain of data/ai_model_chains.json (and nemotron by regex fallback), including
# the pinned default openrouter|nvidia/nemotron-3.5-lightning:free.
use strict; use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Comserv::Model::AI2::Router;

my $r = Comserv::Model::AI2::Router->new;
my $NEMO = 'openrouter|nvidia/nemotron-3.5-lightning:free';
sub row { my ($slug, %x) = @_; my ($p, $n) = split /\|/, $slug, 2;
    return { value => $slug, name => $n, provider => $p, label => $n, %x } }
my @all = (
    row($NEMO, free => 1),
    row('openrouter|acme/plain-chat:free', free => 1),
    row('openrouter|acme/special-model:free', free => 1),        # in chain only
    row('ollama|qwen2.5-coder:14b', local => 1),
    row('ollama|llama3:8b', local => 1),
    row('supergrok|grok-4.7', prepaid => 1),
);

# --- classify_model
is($r->classify_model(row($NEMO)), 'coding', 'nemotron is coding by the regex fallback (no chain info)');
is($r->classify_model(row('openrouter|acme/special-model:free')), 'general', 'unknown model is general without chain info');
is($r->classify_model(row('openrouter|acme/special-model:free'), { 'openrouter|acme/special-model:free' => 1 }),
   'coding', 'a chain_coding member is coding whatever its name');
is($r->classify_model(row('ollama|llama3:8b'), { 'openrouter|acme/special-model:free' => 1 }), 'general', 'non-members stay general');
# flat shape (value only) and raw shape (provider + name) both match
is($r->classify_model({ value => 'openrouter|acme/special-model:free' }, { 'openrouter|acme/special-model:free' => 1 }), 'coding', 'flat shape matches by value');
is($r->classify_model({ provider => 'openrouter', name => 'acme/special-model:free' }, { 'openrouter|acme/special-model:free' => 1 }), 'coding', 'raw shape matches by provider+name');

# --- shortlist_models for the editor
my $list = $r->shortlist_models([@all], page => 'editor', coding_slugs => { 'openrouter|acme/special-model:free' => 1, $NEMO => 1 });
my %got = map { $_->{value} => $_ } @$list;
ok($got{$NEMO}, 'editor list keeps the pinned default nemotron-3.5-lightning:free');
ok($got{'openrouter|acme/special-model:free'}, 'editor list keeps a chain_coding member with a non-coding name');
ok($got{'ollama|qwen2.5-coder:14b'}, 'coder model kept');
ok($got{'supergrok|grok-4.7'}, 'supergrok kept');
ok(!$got{'openrouter|acme/plain-chat:free'}, 'a plain chat model is still hidden');
ok(!$got{'ollama|llama3:8b'}, 'a non-coding local model is still hidden');
ok($got{$NEMO}{in_coding_chain}, 'chain members are flagged for the client');
ok(!exists $got{'ollama|qwen2.5-coder:14b'}{in_coding_chain}, 'non-members are not flagged');

# --- regex fallback only (chain file unreadable -> no coding_slugs)
my $fb = $r->shortlist_models([@all], page => 'editor');
ok((grep { $_->{value} eq $NEMO } @$fb), 'nemotron survives with no chain info (regex fallback)');

# --- the cap never cuts a chain member
my @many = map { row("openrouter|vendor/code-model-$_:free", free => 1) } 1 .. 60;
push @many, row('openrouter|zzz/zzz-last:free', price_prompt => 9, price_completion => 9);
my $cap = $r->shortlist_models([@many], page => 'editor', coding_slugs => { 'openrouter|zzz/zzz-last:free' => 1 });
ok((grep { $_->{value} eq 'openrouter|zzz/zzz-last:free' } @$cap), 'a chain member sorted last is kept past the 40-model cap');

# --- chat page is unchanged (general class)
my $chat = $r->shortlist_models([@all], page => 'chat', coding_slugs => { $NEMO => 1 });
ok(!(grep { $_->{value} eq $NEMO } @$chat), 'general page list is still non-coding only');

# --- coding_chain_slugs reads the real chain file shape
{
    no warnings 'redefine';
    require Comserv::Util::AI::ModelChains;
    local *Comserv::Util::AI::ModelChains::load = sub { { data => { chain_coding => [ $NEMO, 'ollama|qwen2.5-coder:14b' ], removed => [] } } };
    my $set = $r->coding_chain_slugs(undef);
    ok($set->{$NEMO} && $set->{'ollama|qwen2.5-coder:14b'}, 'coding_chain_slugs returns chain_coding steps');
}
done_testing;
