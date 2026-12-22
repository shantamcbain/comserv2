#!/usr/bin/env perl
# Hermes overrun guard runner (cron */5). See lib/Comserv/Util/AI/HermesOverrunGuard.pm
use strict; use warnings;
use FindBin; use lib "$FindBin::Bin/../lib";
use Comserv::Util::AI::HermesOverrunGuard;
use JSON::PP;
my %o = (dry_run => (grep { $_ eq '--dry-run' } @ARGV) ? 1 : 0);
# Dec 17 2026: mirror every model/alias/fallback/auxiliary write to peer Hermes
# installs. HERMES_GUARD_PEERS is a comma list of ssh host aliases; empty means
# local only. A peer that is down is logged and skipped, never fatal.
if (my $peers = $ENV{HERMES_GUARD_PEERS}) {
    my $home = $ENV{HOME} || '';
    my $cfg = $ENV{HERMES_GUARD_PEER_CONFIG}
        || ($home =~ m{^/\S+$} ? "$home/.hermes/config.yaml" : '');
    my $bin = $ENV{HERMES_GUARD_PEER_BIN}
        || ($home =~ m{^/\S+$} ? "$home/.local/bin/hermes" : '');
    $o{peers} = [ map { { ssh => $_, config => $cfg, hermes_bin => $bin } }
                  grep { length } split /\s*,\s*/, $peers ];
}
my $g = Comserv::Util::AI::HermesOverrunGuard->new(app_root => "$FindBin::Bin/..", %o);
my $r = $g->run(force => (grep { $_ eq '--force' } @ARGV) ? 1 : 0);
delete $r->{state} unless grep { $_ eq '--verbose' } @ARGV;
print scalar(localtime), ' ', JSON::PP->new->canonical->encode($r), "\n";
