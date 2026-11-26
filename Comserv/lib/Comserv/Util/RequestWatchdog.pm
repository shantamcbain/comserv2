package Comserv::Util::RequestWatchdog;

# Request watchdog (HelpDesk CSC-20260914-7464, :3001 hangs at 100% CPU).
#
# Arms a CPU-time timer (setitimer ITIMER_PROF -> SIGPROF) for the life of one
# request. If the request burns more than cpu_seconds of CPU (default 120), the
# handler logs the full Perl stack (Carp::longmess) at ERROR to application.log
# with the request method/path/referer/user agent, then dies so Catalyst ends
# the request with a 500. If something swallows that die (an eval inside the
# loop), it fires again every $REPEAT_SECONDS of CPU until the request ends.
#
# Why CPU time and not alarm():
#   * App code already uses alarm()/alarm(0) on every request (Root.pm theme
#     and navigation timeouts, Model::Site), which would silently cancel a
#     wall-clock alarm watchdog. ITIMER_PROF is a separate timer.
#   * Long but legitimate requests (AI calls, git, backups) mostly WAIT on the
#     network or a child process and use almost no CPU, so they never trip it.
#     Streaming/delayed responses (Twiggy, WebSocket, ttyd proxy) return from
#     handle_request at once; the timer is cleared there.
#
# Limits: Perl delivers the signal between ops ("safe signals"), so a loop in
# Perl code is always interrupted. One single op that never returns (a regex
# with catastrophic backtracking, or a loop inside XS/C code) cannot be
# interrupted until that op finishes.
#
# Config (comserv.conf, optional; no env keys):
#   <RequestWatchdog>
#       enabled       1
#       cpu_seconds   120
#       exclude_path  ^admin/some_heavy_report   # regex on the path, repeatable
#   </RequestWatchdog>

use strict;
use warnings;
use Carp ();
use Time::HiRes ();

our $DEFAULT_CPU_SECONDS = 120;
our $REPEAT_SECONDS      = 10;
our $MAX_TRACE_CHARS     = 30_000;

sub supported {
    return eval { Time::HiRes::d_setitimer() && defined Time::HiRes::ITIMER_PROF() } ? 1 : 0;
}

sub settings {
    my ($class, $conf) = @_;
    $conf = {} unless ref $conf eq 'HASH';
    my $secs = $conf->{cpu_seconds} // $conf->{timeout};
    $secs = $DEFAULT_CPU_SECONDS
        unless defined $secs && !ref $secs && $secs =~ /^\s*\d+(?:\.\d+)?\s*$/;
    $secs += 0;
    my $enabled = exists $conf->{enabled} ? ($conf->{enabled} ? 1 : 0) : 1;
    $enabled = 0 if $secs <= 0;
    my $ex = $conf->{exclude_path};
    my @ex = ref $ex eq 'ARRAY' ? @$ex : defined $ex ? ($ex) : ();
    return {
        enabled     => $enabled,
        cpu_seconds => $secs,
        exclude     => [ grep { defined && !ref && length } @ex ],
    };
}

sub excluded {
    my ($class, $path, $s) = @_;
    $path //= '';
    $path =~ s{^/}{};
    for my $re (@{ $s->{exclude} || [] }) {
        my $hit = eval { $path =~ /$re/ };
        return 1 if $hit;
    }
    return 0;
}

sub _disarm {
    eval { Time::HiRes::setitimer(Time::HiRes::ITIMER_PROF(), 0, 0) };
}

# guard(code => sub {...}, conf => {...}, logger => sub { my ($msg) = @_ },
#       method => 'GET', path => '/x', referer => '', user_agent => '')
# Runs code and returns what it returns (list or scalar context).
sub guard {
    my ($class, %a) = @_;
    my $code = $a{code} or return;
    my $s    = $class->settings($a{conf});
    my $path = $a{path} // '';

    if (!$s->{enabled} || !$class->supported || $class->excluded($path, $s)) {
        return $code->();
    }

    my $logger = ref $a{logger} eq 'CODE' ? $a{logger} : sub { print STDERR "$_[0]\n" };
    my $method = $a{method} // '-';
    my $fired  = 0;
    my $t0     = time;
    my $prev   = $SIG{PROF};

    $SIG{PROF} = sub {
        $fired++;
        my $head = sprintf(
            'REQUEST WATCHDOG: %s %s used more than %ss CPU (wall %ds, fire %d) - aborting request. Referer: %s UA: %s Purpose: %s',
            $method, $path, $s->{cpu_seconds}, time - $t0, $fired,
            ($a{referer} // '-'), substr($a{user_agent} // '-', 0, 120), ($a{purpose} // '-'));
        if ($fired == 1) {
            my $trace = Carp::longmess($head);
            $trace = substr($trace, 0, $MAX_TRACE_CHARS) . "\n...(trace truncated)"
                if length $trace > $MAX_TRACE_CHARS;
            eval { $logger->($trace) };
        } elsif ($fired <= 5) {
            eval { $logger->("$head (still running; previous abort was caught)") };
        }
        die "Request watchdog: CPU limit ($s->{cpu_seconds}s) exceeded for $method $path\n";
    };

    Time::HiRes::setitimer(Time::HiRes::ITIMER_PROF(), $s->{cpu_seconds}, $REPEAT_SECONDS);

    my $want = wantarray;
    my (@ret, $ret);
    my $ok = eval {
        if ($want) { @ret = $code->() } else { $ret = $code->() }
        1;
    };
    my $err = $@;
    _disarm();
    # Never fall back to the default SIGPROF action (it terminates the process).
    $SIG{PROF} = (defined $prev && $prev ne 'DEFAULT') ? $prev : 'IGNORE';
    die $err unless $ok;
    return $want ? @ret : $ret;
}

1;
