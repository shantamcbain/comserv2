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
   'effectiveness_replace', 'other models with a replace verdict are still skipped');

# The candidate list the editor builds: Super Grok first, and it is not skipped.
my @c = $r->failover_candidates(undef, 'supergrok', 'grok-4.7',
    chains => { data => { chain_coding => ['openrouter|nvidia/nemotron-3.5-lightning:free'], removed => [] }, source => 'file' },
    purpose => 'coding', guard => { locked => 0 }, verdicts => { 'supergrok|grok-4.7' => { verdict => 'replace' } });
is($c[0]{slug}, 'supergrok|grok-4.7', 'candidate list starts with Super Grok');
$c[0]{verdict} = 'replace';
is($skip->($c[0], { locked => 0 }), undef, '... and the first candidate passes the skip check');

done_testing;
