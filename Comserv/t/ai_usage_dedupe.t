use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

# todo #2883: one OpenRouter request logs an openrouter_call audit row AND a
# feature/failover row. /api/ai_usage must count that request once.
use_ok('Comserv::Util::AI::UsageDedupe');
my $D = 'Comserv::Util::AI::UsageDedupe';

my $ERR = 'OpenRouter reply cut off: model used its whole token budget thinking (finish_reason=length)';
my $nemo = 'nvidia/nemotron-3.5-lightning:free';

sub row {
    my (%o) = @_;
    return { user_id => 178, provider => 'openrouter', model => $nemo, status => 'error',
             request_type => 'chat', error_message => $ERR, tokens => 0, prompt_tokens => 0,
             completion_tokens => 0, cost => 0, duration_ms => undef, created_epoch => 1000, %o };
}

# 1. The real Dec 1 shape: audit row at 9:25:57, feature row at 9:30:12 (4m15s later).
{
    my $t = $D->to_epoch('2026-12-01 09:25:57');
    my @rows = (
        row(request_type => 'chat',            created_epoch => $t + 255),
        row(request_type => 'openrouter_call', created_epoch => $t, tokens => 4120, completion_tokens => 4096, prompt_tokens => 24, cost => 0, duration_ms => 41000),
    );
    my ($out, $pairs) = $D->collapse(\@rows);
    is scalar(@$out), 1, 'one failed request is counted once (was 2)';
    is $pairs, 1, 'one pair reported';
    is $out->[0]{request_type}, 'chat', 'the feature row is kept';
    is $out->[0]{tokens}, 4120, 'tokens come from the audit row (it has the real usage)';
    ok $out->[0]{paired_audit}, 'merged row is flagged';
}

# 2. An audit row with no feature row is the only record: it still counts.
{
    my ($out, $pairs) = $D->collapse([ row(request_type => 'openrouter_call', tokens => 50) ]);
    is scalar(@$out), 1, 'unpaired audit row still counts';
    is $pairs, 0, 'no pair';
}

# 3. Different model / user / status / error never pair.
{
    for my $case (
        [ model => 'other/model' ], [ user_id => 999 ], [ status => 'success' ],
        [ error_message => 'HTTP 429 rate limit' ],
    ) {
        my @r = (row(request_type => 'chat'), row(request_type => 'openrouter_call', tokens => 10, @$case));
        my ($out) = $D->collapse(\@r);
        is scalar(@$out), 2, "not paired when $case->[0] differs";
    }
}

# 4. Too far apart in time: not the same request.
{
    my @r = (row(request_type => 'chat', created_epoch => 1000),
             row(request_type => 'openrouter_call', tokens => 10, created_epoch => 1000 + 3600));
    my ($out) = $D->collapse(\@r);
    is scalar(@$out), 2, 'rows an hour apart are two requests';
}

# 5. Two real requests stay two: each audit row pairs with its own feature row.
{
    my @r = (
        row(request_type => 'chat', created_epoch => 5000),
        row(request_type => 'openrouter_call', tokens => 11, created_epoch => 4990),
        row(request_type => 'chat', created_epoch => 2000),
        row(request_type => 'openrouter_call', tokens => 22, created_epoch => 1995),
    );
    my ($out, $pairs) = $D->collapse(\@r);
    is scalar(@$out), 2, 'two requests -> two rows';
    is $pairs, 2, 'both paired';
    is_deeply [ map { $_->{tokens} } @$out ], [ 11, 22 ], 'each feature row got its own audit tokens';
}

# 6. Successful call: success rows pair on model + user (no error text to match).
{
    my @r = (
        row(status => 'success', error_message => undef, request_type => 'code_review', model => 'anthropic/claude-sonnet-5.5', tokens => 0, cost => 0.05, created_epoch => 3000),
        row(status => 'success', error_message => undef, request_type => 'openrouter_call', model => 'anthropic/claude-sonnet-5.5', tokens => 900, cost => 0.04, created_epoch => 2990),
    );
    my ($out) = $D->collapse(\@r);
    is scalar(@$out), 1, 'success pair counted once';
    is $out->[0]{cost}, 0.04, 'billed cost from the audit row, not summed with the estimate';
}

# 7. Non-OpenRouter feature rows are never touched.
{
    my @r = (row(provider => 'ollama', request_type => 'chat'), row(request_type => 'openrouter_call', tokens => 5));
    my ($out) = $D->collapse(\@r);
    is scalar(@$out), 2, 'ollama row does not absorb an OpenRouter audit row';
}

# 8. Order is kept and bad input is safe.
{
    my @r = (row(request_type => 'chat', model => 'a/b', created_epoch => 9), row(request_type => 'chat', model => 'c/d', created_epoch => 8));
    my ($out) = $D->collapse(\@r);
    is_deeply [ map { $_->{model} } @$out ], [ 'a/b', 'c/d' ], 'input order kept';
    my ($e, $p) = $D->collapse(undef);
    is_deeply [ $e, $p ], [ [], 0 ], 'undef input -> empty';
}

# to_epoch
is $D->to_epoch('2026-12-01 09:25:57') - $D->to_epoch('2026-12-01T09:20:57'), 300, 'to_epoch parses both text forms';
is $D->to_epoch(undef), undef, 'to_epoch undef';

done_testing();
