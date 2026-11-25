#!/usr/bin/env perl
# Request watchdog (HelpDesk CSC-20260914-7464): CPU-time limit per request,
# full Perl stack logged, request aborted; never fires on waiting requests.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use Time::HiRes ();
use Comserv::Util::RequestWatchdog;

my $W = 'Comserv::Util::RequestWatchdog';
plan skip_all => 'setitimer(ITIMER_PROF) not available' unless $W->supported;

sub spin_forever { my $x = 0; while (1) { $x++ } }

# defaults and config parsing
my $d = $W->settings(undef);
is $d->{cpu_seconds}, 120, 'default limit is 120s CPU';
is $d->{enabled}, 1, 'enabled by default';
is $W->settings({ cpu_seconds => 'abc' })->{cpu_seconds}, 120, 'bad value -> default';
is $W->settings({ cpu_seconds => 0 })->{enabled}, 0, 'cpu_seconds 0 disables';
is $W->settings({ enabled => 0 })->{enabled}, 0, 'enabled 0 disables';
my $ex = $W->settings({ exclude_path => '^admin/heavy' });
ok $W->excluded('/admin/heavy/report', $ex), 'exclude_path matches with leading slash';
ok !$W->excluded('/admin', $ex), 'other paths not excluded';

# 1. a CPU spin is interrupted, logged with a stack, and dies
my @log;
my $logger = sub { push @log, $_[0] };
my $t0 = time;
my $r = eval {
    $W->guard(code => \&spin_forever, conf => { cpu_seconds => 1 }, logger => $logger,
              method => 'GET', path => '/admin', referer => 'http://x/admin/git',
              user_agent => 'TestUA', purpose => 'prefetch');
    1;
};
my $err = $@;
ok !$r, 'spinning request was aborted';
like $err, qr/Request watchdog: CPU limit \(1s\) exceeded for GET \/admin/, 'dies with a clear message';
ok time - $t0 < 30, 'aborted promptly';
is scalar(@log), 1, 'one ERROR entry logged';
like $log[0], qr/REQUEST WATCHDOG: GET \/admin used more than 1s CPU/, 'log names method and path';
like $log[0], qr/Referer: http:\/\/x\/admin\/git UA: TestUA Purpose: prefetch/, 'log has referer, UA, purpose';
like $log[0], qr/main::spin_forever/, 'log has the Perl stack of the loop';
my @it = Time::HiRes::getitimer(Time::HiRes::ITIMER_PROF());
is $it[0], 0, 'timer disarmed after the request';
isnt $SIG{PROF} // 'DEFAULT', 'DEFAULT', 'SIGPROF never left on the process-killing default';

# 2. an eval inside the loop swallows the die: it keeps firing until the request ends
@log = ();
{
    local $Comserv::Util::RequestWatchdog::REPEAT_SECONDS = 0.3;
    my $n = 0;
    my $out = $W->guard(
        code => sub { for (1 .. 3) { eval { spin_forever() }; $n++ } return 'finished' },
        conf => { cpu_seconds => 0.5 }, logger => $logger, method => 'GET', path => '/loop');
    is $out, 'finished', 'request finished after the loop was broken';
    is $n, 3, 'fired once per swallowed abort';
    like $log[1] // '', qr/still running; previous abort was caught/, 'repeat fires are logged';
}

# 3. a slow request that only waits (no CPU) is never aborted
@log = ();
my $slow = $W->guard(code => sub { select(undef, undef, undef, 1.6); 'ok' },
                     conf => { cpu_seconds => 1 }, logger => $logger, path => '/ai/slow');
is $slow, 'ok', 'waiting request longer than the limit is not aborted';
is scalar(@log), 0, 'nothing logged for it';

# 4. app code using alarm() does not disturb the watchdog, and vice versa
my $al = eval {
    $W->guard(code => sub {
        local $SIG{ALRM} = sub { die "app alarm\n" };
        alarm 5; alarm 0;          # what Root.pm / Model::Site do on every request
        spin_forever();
    }, conf => { cpu_seconds => 1 }, logger => $logger, path => '/x');
    1;
};
like $@, qr/Request watchdog/, 'alarm(0) in app code does not cancel the watchdog';

# 5. excluded and disabled paths run unguarded
my $plain = $W->guard(code => sub { my @i = Time::HiRes::getitimer(Time::HiRes::ITIMER_PROF()); $i[0] },
                      conf => { exclude_path => '^stream' }, path => '/stream/x');
is $plain, 0, 'excluded path: no timer armed';

# 6. context is preserved
my @list = $W->guard(code => sub { (1, 2, 3) }, conf => {}, path => '/');
is_deeply \@list, [1, 2, 3], 'list context return';
my $sc = $W->guard(code => sub { 'one' }, conf => {}, path => '/');
is $sc, 'one', 'scalar context return';

# 7. normal exceptions pass through unchanged
eval { $W->guard(code => sub { die "boom\n" }, conf => {}, path => '/') };
is $@, "boom\n", 'ordinary die propagates';

# 8. the app wires it into every request
open my $fh, '<', "$FindBin::Bin/../lib/Comserv.pm" or die $!;
my $src = do { local $/; <$fh> };
like $src, qr/around 'handle_request' => sub \{.*?Comserv::Util::RequestWatchdog->guard\(/s,
    'Comserv.pm wraps handle_request with the watchdog';

done_testing;
