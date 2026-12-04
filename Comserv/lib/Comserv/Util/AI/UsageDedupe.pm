package Comserv::Util::AI::UsageDedupe;

# ==========================================================================
# Comserv::Util::AI::UsageDedupe  (2026-12-02, todo #2883)
#
# WHAT
#   Pure function used by GET /api/ai_usage (the feed the daily AI eval reads).
#   collapse(\@rows) returns the rows with every "paired" audit row folded into
#   its feature row, so one request is counted once.
#
# WHY
#   Provider::OpenRouter writes an audit row (request_type 'openrouter_call')
#   for EVERY OpenRouter call, and the caller / Router::_ledger_failover writes
#   its own feature row for the same call. The raw feed therefore listed one
#   failed Nemotron call twice (Dec 1 9:25 AM PT) and the daily eval reported
#   "2 failures". Model::AI::Usage and UsageMonitor already drop audit rows from
#   their totals; this gives the raw API feed the same one-request answer
#   WITHOUT dropping an audit row that has no feature row (that row is then the
#   only record of the call and still counts).
#
# PAIRING RULE (1 audit row : 1 feature row, greedy by closest time)
#   same user_id, same provider, same model, same status, and the audit row
#   within WINDOW_S seconds of the feature row. The feature row is written
#   after failover finishes, so it can trail the call by minutes (observed 4m15s).
#   Failed calls must also carry the same error_message.
#   The merged row keeps the feature row's identity and takes tokens/cost/duration
#   from the audit row when that row has tokens (it holds OpenRouter's billed
#   cost), so nothing is added twice.
#
# Rows are plain hashes: id, created_epoch, user_id, provider, model, status,
# request_type, error_message, tokens, prompt_tokens, completion_tokens, cost,
# duration_ms. No Catalyst, no DB.
# ==========================================================================

use strict;
use warnings;
use Time::Local qw(timegm);

use constant AUDIT_TYPE => 'openrouter_call';
use constant WINDOW_S   => 900;

# to_epoch($value) -> epoch seconds | undef. Accepts a DateTime-like object,
# an epoch number or 'YYYY-MM-DD HH:MM:SS' / ISO 'T' text (treated as UTC; only
# differences between rows matter here).
sub to_epoch {
    my ($class, $v) = @_;
    return undef unless defined $v;
    return $v->epoch if ref $v && eval { $v->can('epoch') };
    return undef if ref $v;
    return 0 + $v if $v =~ /^\d{9,11}$/;
    if ($v =~ /^(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)/) {
        my $e = eval { timegm($6, $5, $4, $3, $2 - 1, $1) };
        return $e;
    }
    return undef;
}

sub _norm_err {
    my ($e) = @_;
    $e = '' unless defined $e;
    $e =~ s/\s+/ /g;
    $e =~ s/^\s+|\s+$//g;
    return lc substr($e, 0, 120);
}

# collapse(\@rows, %opt) -> (\@collapsed, $pairs)
#   Order of @rows is kept (the feature row's position). %opt: window => secs.
sub collapse {
    my ($class, $rows, %opt) = @_;
    return ([], 0) unless ref $rows eq 'ARRAY';
    my $window = defined $opt{window} ? $opt{window} : WINDOW_S;

    my (@audit, @feature);
    for my $i (0 .. $#$rows) {
        my $r = $rows->[$i];
        next unless ref $r eq 'HASH';
        if (($r->{request_type} // '') eq AUDIT_TYPE) { push @audit, $i }
        else                                          { push @feature, $i }
    }

    my %merged_into;       # audit index -> feature index
    my %used;
    for my $fi (@feature) {
        my $f = $rows->[$fi];
        next unless ($f->{provider} // '') eq 'openrouter';
        my $ft = $f->{created_epoch};
        next unless defined $ft;
        my ($best, $best_gap);
        for my $ai (@audit) {
            next if $used{$ai};
            my $a = $rows->[$ai];
            next unless defined $a->{created_epoch};
            next unless ($a->{user_id} // '') eq ($f->{user_id} // '');
            next unless ($a->{model} // '') eq ($f->{model} // '');
            next unless ($a->{status} // '') eq ($f->{status} // '');
            if (($f->{status} // '') ne 'success') {
                next unless _norm_err($a->{error_message}) eq _norm_err($f->{error_message});
            }
            my $gap = abs($a->{created_epoch} - $ft);
            next if $gap > $window;
            ($best, $best_gap) = ($ai, $gap) if !defined $best_gap || $gap < $best_gap;
        }
        if (defined $best) {
            $used{$best} = 1;
            $merged_into{$best} = $fi;
        }
    }

    my %audit_for_feature = reverse %merged_into;
    my @out;
    for my $i (0 .. $#$rows) {
        my $r = $rows->[$i];
        next unless ref $r eq 'HASH';
        next if exists $merged_into{$i};          # folded into its feature row
        if (defined(my $ai = $audit_for_feature{$i})) {
            my $a = $rows->[$ai];
            my %m = %$r;
            if (($a->{tokens} // 0) > 0) {
                $m{$_} = $a->{$_} for grep { defined $a->{$_} } qw(tokens prompt_tokens completion_tokens cost duration_ms);
            }
            $m{paired_audit} = 1;
            push @out, \%m;
        } else {
            push @out, $r;
        }
    }
    return (\@out, scalar keys %merged_into);
}

1;

__END__

=head1 NAME

Comserv::Util::AI::UsageDedupe - count an openrouter_call audit row and its
feature row as one request (todo #2883).

=head1 SYNOPSIS

    my ($rows, $pairs) = Comserv::Util::AI::UsageDedupe->collapse(\@rows);

=cut
