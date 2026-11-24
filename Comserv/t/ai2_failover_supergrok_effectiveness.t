#!/usr/bin/env perl
# Nov 22 2026 (Shanta): the editor picked supergrok|grok-4.7 but chat_with_fallback
# skipped it as effectiveness_replace (7-day ok rate 75%: two quota 403s and a login
# expiry), so nemotron answered. While the Super Grok guard is unlocked that verdict
# must not drop it; the guard and circuit breaker handle quota/login failures.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

{ package T::Log; sub new { bless {}, shift } sub log_with_details { 1 } }
{ package T::Health; sub new { bless {}, shift } sub check { { allow => 1 } } }

use_ok('Comserv::Model::AI2::Router');
my $r = Comserv::Model::AI2::Router->new(logging => T::Log->new);
my %k = (exclude_replace_verdict => 1, supergrok_respect_guard => 1);
my $ld = { data => { removed => [] }, source => 'file' };
my $skip = sub {
    my ($cand, $guard) = @_;
    $cand->{slug} //= "$cand->{provider}|$cand->{model}";
    return $r->_skip_reason(undef, $cand, knobs => \%k, chains => $ld, health => T::Health->new,
        guard => $guard, attempt_no_ref => \0, spend => { ok => 1, day => 0, week => 0, month => 0 }, purpose => 'coding');
};
my $sg = sub { { provider => 'supergrok', model => 'grok-4.7', source => 'requested', verdict => $_[0] } };

is($skip->($sg->('replace'), { locked => 0 }), undef, 'Super Grok with a replace verdict is tried while its guard is unlocked');
is($skip->($sg->('replace'), { locked => 1 }), 'effectiveness_replace', 'guard locked: the verdict still applies');
is($skip->($sg->('keep'),    { locked => 1 }), 'supergrok_locked', 'guard locked, good verdict: supergrok_locked');
is($skip->($sg->('keep'),    { locked => 0 }), undef, 'guard unlocked, good verdict: tried');
is($skip->({ provider => 'openrouter', model => 'a/b:free', source => 'chain', verdict => 'replace' }, { locked => 0 }),
   undef, 'free OpenRouter models with a replace verdict are still tried');
is($skip->({ provider => 'openrouter', model => 'openai/gpt-5.6-luna', source => 'chain', verdict => 'replace' }, { locked => 0 }),
   'effectiveness_replace', 'paid models with a replace verdict are still skipped');
is($skip->({ provider => 'openrouter', model => 'nvidia/nemotron-3.5-lightning:free', source => 'requested', verdict => 'replace' }, { locked => 0 }),
   undef, 'a requested free model with a replace verdict is tried');
is($skip->({ provider => 'ollama', model => 'gemma4-64k:latest', source => 'live_tail', verdict => 'replace' }, { locked => 0 }),
   undef, 'Ollama with a replace verdict is tried as the local last resort');

# pick_free_fallback must request the live Ollama list (include_ollama),
# otherwise ollama|auto / live_tail expand to nothing mid-failover.
my $catalog_opts;
{
    no warnings 'redefine';
    *Comserv::Model::AI2::Router::get_available_models = sub {
        my ($self, $c, %opts) = @_;
        $catalog_opts = \%opts;
        return [
            { name => 'nvidia/nemotron-3.5-lightning:free', provider => 'openrouter', free => 1 },
            { name => 'ollama_unreachable', provider => 'ollama', local => 1, unreachable => 1 },
            { name => 'gemma4-64k:latest', provider => 'ollama', local => 1 },
        ];
    };
}
my ($free, $local) = $r->pick_free_fallback(undef);
ok($catalog_opts && $catalog_opts->{include_ollama},
   'pick_free_fallback asks get_available_models for the live Ollama list');
is($free->{model}, 'nvidia/nemotron-3.5-lightning:free', 'free hop is an OpenRouter :free model');
is($local->{model}, 'gemma4-64k:latest', 'local hop skips the unreachable sentinel and uses a chat model');

# The candidate list the editor builds: Super Grok first, and it is not skipped.
my @c = $r->failover_candidates(undef, 'supergrok', 'grok-4.7',
    chains => { data => { chain_coding => ['openrouter|nvidia/nemotron-3.5-lightning:free'], removed => [] }, source => 'file' },
    purpose => 'coding', guard => { locked => 0 }, verdicts => { 'supergrok|grok-4.7' => { verdict => 'replace' } });
is($c[0]{slug}, 'supergrok|grok-4.7', 'candidate list starts with Super Grok');
$c[0]{verdict} = 'replace';
is($skip->($c[0], { locked => 0 }), undef, '... and the first candidate passes the skip check');

done_testing;
