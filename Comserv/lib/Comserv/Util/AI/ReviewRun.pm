package Comserv::Util::AI::ReviewRun;

# ============================================================================
# Comserv::Util::AI::ReviewRun - the actual commit-review run for CodeReviewer.
#
# WHAT: review() walks an ordered list of reviewer attempts, records every
#       attempt and returns the same result hash CodeReviewer::review used to
#       build. should_block()/gate_view() are the fail-closed policy helpers.
#
# WHY:  a commit went in with "Not reviewed: review call failed: OpenRouter
#       reply cut off ... finish_reason=length. Commit is allowed." A single
#       truncated reply must not mean "not reviewed".
#
# FAIL CLOSED: a review that does not happen is a block. Only an empty diff
#       passes without review (nothing to review). A disabled reviewer, a
#       missing provider, or a chunk no model could parse also blocks. Silence
#       is not approval. Files past max_review_chunks are the size exception:
#       they are named and the verdict is warn. Size alone does not block
#       (t/ai_review_chunks.t). They are not dropped.
#
# MODEL ORDER: primary at max_tokens 8000, primary again at 12000 (room to
#       finish), the alternate, then free coding models from
#       data/ai_model_chains.json chain_coding via ReviewGate. Vendor
#       independence is enforced at every step (never review your own vendor).
#
# NO CAP: a paid reviewer is never skipped for spend. Today's cost is recorded
#       only. The result records which model actually produced the review.
#
# 2026-11-18  todo #2761
# 2026-12-16  Code Guard: large diffs are reviewed in per-file chunks (no silent 60k cut).
# ============================================================================

use strict;
use warnings;

use Comserv::Util::AI::ReviewGate ();

# Parse helper: CodeReviewer is required lazily (it delegates back to us).
sub _parse_reply {
    my ($text) = @_;
    my $ok = eval { require Comserv::Util::AI::CodeReviewer; 1 };
    return undef unless $ok;
    return Comserv::Util::AI::CodeReviewer::parse_reply($text);
}

# review($c, diff => ..., author_models => [..], task => '', source => ...)
sub review {
    my ($class, $s, $c, %a) = @_;

    my $cfg = $s->config;
    my ($spent) = $s->spent_today;
    my $base = { spent_today => $spent, mode => ($cfg->{mode} // 'warn') };

    return { %$base, ok => 0, skipped => 1, disabled => 1,
             reason => 'reviewer disabled (data/ai_reviewer.json enabled=0)' }
        unless $cfg->{enabled};

    return { %$base, ok => 0, skipped => 1, empty_diff => 1, reason => 'empty diff' }
        unless defined $a{diff} && $a{diff} =~ /\S/;

    my @free = Comserv::Util::AI::ReviewGate->free_models(
        root  => $s->root,
        extra => $cfg->{free_models} || [],
    );
    my @steps = Comserv::Util::AI::ReviewGate->steps(
        cfg           => $cfg,
        author_models => $a{author_models},
        free_models   => \@free,
    );
    return { %$base, ok => 0, skipped => 1,
             reason => 'no independent reviewer: author vendor matches every reviewer model' }
        unless @steps;

    # Dec 16 2026 (Code Guard): review every changed file. A diff over
    # max_diff_chars is split into per-file chunks (CodeReviewer::diff_chunks)
    # and each chunk is reviewed; results are merged (lowest score wins,
    # findings concatenated). Files past max_review_chunks are listed as not
    # reviewed instead of being dropped silently. Any chunk that no model can
    # review fails the whole review (fail closed).
    my $plan = $s->can('diff_chunks') ? $s->diff_chunks($a{diff}) : undef;
    my @chunks = ($plan && @{ $plan->{chunks} || [] }) ? @{ $plan->{chunks} } : ({ text => $a{diff}, files => [] });
    my $parts  = scalar @chunks;
    my @not_reviewed = $plan ? @{ $plan->{not_reviewed} || [] } : ();
    my @partial      = $plan ? @{ $plan->{partial} || [] } : ();

    my $prov = $a{provider} || eval { $c->model('AI2::Provider::OpenRouter') };
    return { %$base, ok => 0, skipped => 1, reason => 'OpenRouter provider unavailable' }
        unless $prov;

    my @attempts;
    my $total_usd = 0;
    my $calls = 0;
    my $last_raw;
    my $any_cut = (@not_reviewed || @partial) ? 1 : 0;
    my (@revs, %models, @picks);

    for my $i (0 .. $#chunks) {
        my ($msgs, $cut) = $s->build_messages(
            diff => $chunks[$i]{text}, task => $a{task}, repo_note => $a{repo_note},
            ($parts > 1 ? (part => $i + 1, parts => $parts, all_files => ($plan->{files} || [])) : ()));
        $any_cut ||= $cut ? 1 : 0;
        my $label = $parts > 1 ? 'part ' . ($i + 1) . " of $parts" : '';
        # Usage metadata records whether THIS chunk was cut, not the running OR
        # of earlier chunks. The result's diff_cut below still uses $any_cut.
        my $one = $class->_run_steps($s, $c, $prov, \@steps, $msgs, $cfg, \%a,
                                     cut => ($cut ? 1 : 0), part => $i + 1, parts => $parts);
        $calls     += $one->{calls};
        $total_usd += $one->{usd};
        $last_raw   = $one->{raw} if defined $one->{raw};
        push @attempts, map { $label ? { %$_, part => $label } : $_ } @{ $one->{attempts} };
        unless ($one->{rev}) {
            my ($now) = $s->spent_today;
            my $reason = ($label ? "$label: " : '') . 'all reviewer models failed: '
                       . join('; ', map { "$_->{model} ($_->{why}): $_->{result}" } @{ $one->{attempts} });
            my $last_model = @attempts ? $attempts[-1]{model} : undef;
            return { %$base, ok => 0, skipped => ($calls ? 0 : 1), failed => 1,
                     model => $last_model, usd => sprintf('%.5f', $total_usd) + 0, spent_today => $now,
                     attempts => \@attempts, raw => $last_raw, reason => $reason, parts => $parts };
        }
        push @revs, $one->{rev};
        $models{ $one->{model} } = 1;
        push @picks, $one->{why};
    }

    my $rev = @revs == 1 ? $revs[0] : _merge_reviews(@revs);
    if (@not_reviewed || @partial) {
        my @n = @not_reviewed > 15 ? (@not_reviewed[0 .. 14], '... and ' . (@not_reviewed - 15) . ' more') : @not_reviewed;
        my $why = "commit is larger than the review limit ($parts part(s) of up to "
                . ($plan->{max} // '?') . ' chars)';
        push @{ $rev->{findings} }, { file => join(', ', @n), line => 0, severity => 'medium',
            reason => "NOT REVIEWED: $why. Review these files by hand or commit them separately." } if @not_reviewed;
        push @{ $rev->{findings} }, { file => join(', ', @partial), line => 0, severity => 'medium',
            reason => 'PARTLY REVIEWED: a single change in these files was too long and was cut.' } if @partial;
        # Size cap: the files are named and the verdict is warn. That does not
        # block. A chunk no model could parse already returned above, and that
        # one does block. t/ai_review_chunks.t case 3 requires this.
        $rev->{verdict} = 'warn';
    }

    my $model = join(' + ', sort keys %models);
    my $high = grep { ($_->{severity} // '') =~ /high/i } @{ $rev->{findings} || [] };
    $s->append_score({
        at             => time,
        author_models  => [ grep { defined && length } @{ $a{author_models} || [] } ],
        reviewer_model => $model,
        source         => ($a{source} // 'manual'),
        files          => $a{files} || [],
        correctness    => $rev->{correctness},
        security       => $rev->{security},
        quality        => $rev->{quality},
        verdict        => $rev->{verdict},
        high_findings  => $high,
        diff_sha       => $a{diff_sha},
        override       => 0,
    });

    my ($now) = $s->spent_today;
    return { %$base, ok => 1, model => $model, pick => join(', ', @picks),
             usd => sprintf('%.5f', $total_usd) + 0, spent_today => $now,
             diff_cut => $any_cut, review => $rev, raw => undef,
             attempts => \@attempts, parts => $parts,
             files_not_reviewed => \@not_reviewed, files_partly_reviewed => \@partial };
}

# Merge per-part reviews: lowest score wins, warn if any part warns,
# findings and summaries concatenated.
sub _merge_reviews {
    my @r = @_;
    my %m = (findings => [], verdict => 'pass');
    for my $k (qw(correctness security quality)) {
        my ($min) = sort { $a <=> $b } map { 0 + ($_->{$k} // 0) } @r;
        $m{$k} = $min;
    }
    my $i = 0;
    my @sum;
    for my $r (@r) {
        $i++;
        $m{verdict} = 'warn' if ($r->{verdict} // '') ne 'pass';
        push @{ $m{findings} }, grep { ref $_ eq 'HASH' } @{ $r->{findings} || [] };
        push @sum, "Part $i: " . ($r->{summary} // '') if defined $r->{summary} && length $r->{summary};
    }
    $m{summary} = join("\n", @sum);
    return \%m;
}

# One reviewer pass over one message set: walk @steps until a model returns
# a parseable review. Records spend and usage for every attempt.
# -> { rev, model, why, usd, calls, attempts => [...], raw }
sub _run_steps {
    my ($class, $s, $c, $prov, $steps, $msgs, $cfg, $a, %o) = @_;
    # $a is the review() argument hash, passed in. This chunk's cut flag is
    # $o{cut}. @attempts is lexical here; review() has its own. $cut and $base
    # are not closed over from review().
    my (@attempts, $last_raw);
    my $total_usd = 0;
    my $calls = 0;

    for my $step (@$steps) {
        my $model = $step->{model};
        my $max   = $step->{max_tokens};
        my $why   = $step->{why};
        my $free  = Comserv::Util::AI::ReviewGate->is_free($model);

        my $t0 = time;
        my $r  = $prov->chat($c, model => $model, messages => $msgs, max_tokens => $max, purpose => 'code_review');
        $r = {} unless ref $r eq 'HASH';
        $calls++;

        my $u  = ref $r->{usage} eq 'HASH' ? $r->{usage} : {};
        my $pt = 0 + ($u->{prompt_tokens} // 0);
        my $ct = 0 + ($u->{completion_tokens} // 0);
        my $p  = $cfg->{prices}{$model}
              || ($free ? { in => 0, out => 0 } : { in => 15, out => 75 });
        my $usd = defined $u->{cost} ? 0 + $u->{cost} : ($pt * $p->{in} + $ct * $p->{out}) / 1e6;
        $s->_add_spend($usd) if $pt || $ct || $usd;
        $total_usd += $usd;

        # A local harm refusal is success=>1 with the canned sentence, not a
        # model reply. Parsing it fails, and every later model hits the same
        # filter, so the gate used to report "all models unparseable".
        my $refused = $r->{refused} ? 1 : 0;
        my $failed  = $refused || !$r->{success};
        my $rev = $failed ? undef : _parse_reply($r->{response});
        my $err = $refused ? ('refused: ' . ($r->{category} // 'harm'))
                : $failed  ? ($r->{error} // '?')
                :            ($rev ? undef : 'unparseable review reply');

        eval {
            my $usage = $a->{usage_model} || $c->model('AI::Usage');
            $usage->log($c,
                provider            => 'openrouter',
                model               => $model,
                prompt_tokens       => $pt,
                completion_tokens   => $ct,
                estimated_cost_usd  => $usd,
                duration_ms         => (time - $t0) * 1000,
                request_type        => 'code_review',
                status              => ($err ? 'error' : 'success'),
                error_message       => $err,
                metadata            => {
                    feature          => 'code_reviewer',
                    source           => ($a->{source} // 'manual'),
                    author_models    => $a->{author_models} || [],
                    reviewer_pick    => $why,
                    diff_chars       => length($a->{diff}),
                    diff_cut         => ($o{cut} ? 1 : 0),
                    review_part      => $o{part},
                    review_parts     => $o{parts},
                    reviewer_step    => $why,
                    max_tokens       => $max,
                    attempt          => $calls,
                });
            1;
        };

        if ($refused) {
            # No model reviewed this diff. ok stays 0, so gate_view stays
            # fail-closed: not_reviewed and the commit is blocked.
            push @attempts, { model => $model, why => $why, max_tokens => $max, result => $err };
            last;
        }
        if ($failed) {
            push @attempts, { model => $model, why => $why, max_tokens => $max,
                              result => 'error: ' . ($r->{error} // '?') };
            next;
        }
        if (!$rev) {
            push @attempts, { model => $model, why => $why, max_tokens => $max, result => 'unparseable' };
            $last_raw = substr($r->{response} // '', 0, 3000);
            next;
        }
        push @attempts, { model => $model, why => $why, max_tokens => $max, result => 'ok' };
        return { rev => $rev, model => $model, why => $why, usd => $total_usd, calls => $calls,
                 attempts => \@attempts, raw => undef };
    }
    return { rev => undef, usd => $total_usd, calls => $calls, attempts => \@attempts, raw => $last_raw };
}

# Fail closed in ANY mode: only an empty diff (or an actual parsed review that
# the block-mode rules reject) may pass. A missing/failed/skipped review blocks.
sub should_block {
    my ($class, $s, $res) = @_;

    return 0 if ref $res eq 'HASH'
             && ($res->{empty_diff} || (($res->{reason} // '') eq 'empty diff'));

    return 1 unless ref $res eq 'HASH' && $res->{ok} && ref $res->{review} eq 'HASH';

    return 0 unless ($s->config->{mode} // '') eq 'block';

    my $rev = $res->{review};
    return 1 if ($rev->{security} // 5) < 4;
    return 1 if ($rev->{correctness} // 5) < 3;
    for my $f (@{ $rev->{findings} || [] }) {
        return 1 if ref $f eq 'HASH' && ($f->{severity} // '') =~ /high/i;
    }
    return 0;
}

# 2026-10-15: what the AI Editor commit form shows. Pure, testable.
# Fail closed: an unreviewed commit is blocked (even if the caller passed
# blocking => 0) and offers Retry review. Only an empty diff is a non-blocking
# "not reviewed". A parsed review in block mode with a high finding / low
# security / low correctness is blocked, commit only with "commit anyway".
sub gate_view {
    my ($class, $s, $res) = @_;
    $res = {} unless ref $res eq 'HASH';

    my $empty = ($res->{empty_diff} || (($res->{reason} // '') eq 'empty diff')) ? 1 : 0;
    my $rev   = ref $res->{review} eq 'HASH' ? $res->{review} : {};
    my $not_reviewed = (!$empty && !($res->{ok} && ref $res->{review} eq 'HASH')) ? 1 : 0;

    my @f = map { { severity => $_->{severity} // '', file => $_->{file} // '', line => $_->{line} // '',
                    issue => $_->{issue} // $_->{message} // $_->{text} // $_->{reason} // '' } }
            grep { ref $_ eq 'HASH' } @{ $rev->{findings} || [] };

    my $blocking = $not_reviewed ? 1
                 : $empty        ? 0
                 : (($res->{blocking} // $s->should_block($res)) ? 1 : 0);

    my @skipped = @{ $res->{files_not_reviewed} || [] };
    my @partly  = @{ $res->{files_partly_reviewed} || [] };
    my $warning = $not_reviewed
        ? 'Not reviewed, commit blocked: ' . ($res->{reason} // 'no review') . '. Click Retry review.'
        : $empty
        ? 'Not reviewed: empty diff (nothing to review).'
        : (@skipped || @partly)
        ? 'Large commit reviewed in ' . ($res->{parts} // 1) . ' part(s).'
          . (@skipped ? ' NOT reviewed (over the size limit): ' . join(', ', @skipped) . '.' : '')
          . (@partly  ? ' Partly reviewed (a change was cut): ' . join(', ', @partly) . '.' : '')
        : '';

    return {
        reviewed    => ($not_reviewed || $empty) ? 0 : 1,
        blocking    => $blocking,
        allow       => $blocking ? 0 : 1,
        warning     => $warning,
        verdict     => $rev->{verdict} // '',
        scores      => { correctness => $rev->{correctness}, security => $rev->{security}, quality => $rev->{quality} },
        findings    => \@f,
        model       => $res->{model} // '',
        usd         => $res->{usd} // 0,
        spent_today => $res->{spent_today},
        cap         => $res->{cap},
        not_reviewed => $not_reviewed,
        retry       => $not_reviewed,
        empty_diff  => $empty,
        pick        => $res->{pick} // '',
        attempts    => $res->{attempts} || [],
        parts       => $res->{parts} // 1,
        files_not_reviewed    => \@skipped,
        files_partly_reviewed => \@partly,
    };
}

1;

__END__

=head1 NAME

Comserv::Util::AI::ReviewRun - fail-closed commit review run for CodeReviewer.

=head1 SYNOPSIS

    my $res = Comserv::Util::AI::ReviewRun->review($reviewer, $c,
        diff => $diff, author_models => \@authors, task => $task);

    my $blocked = Comserv::Util::AI::ReviewRun->should_block($reviewer, $res);
    my $view    = Comserv::Util::AI::ReviewRun->gate_view($reviewer, $res);

=head1 DESCRIPTION

Walks the ordered reviewer attempts from L<Comserv::Util::AI::ReviewGate>
(primary, primary retry with a larger budget, alternate, then free coding
models) and returns the first parsed review. Every commit is either reviewed
or blocked; only an empty diff passes without review, and a disabled reviewer
also blocks. Spend is recorded and never skips a paid reviewer.

=cut
