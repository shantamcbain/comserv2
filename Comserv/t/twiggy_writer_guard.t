#!/usr/bin/env perl
# /admin hang (Nov 25 2026): a client that goes away while Twiggy is still
# sending a big page must not kill the server's event loop.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../local/lib/perl5";
use Test::More;
use Socket;
use File::Temp qw(tempfile);
plan skip_all => 'Twiggy not installed' unless eval { require Twiggy::Server; require AnyEvent; 1 };
$SIG{PIPE} = 'IGNORE';

# Same steps as Catalyst under Twiggy: write the whole page, close the writer,
# then the browser (a cancelled prefetch) disconnects before reading it.
my $scenario = <<'PL';
use strict; use warnings; use Socket; use AnyEvent; use Twiggy::Server;
$SIG{PIPE} = 'IGNORE';
my @log;
if ($ARGV[0]) { require Comserv::Util::TwiggyWriterGuard; Comserv::Util::TwiggyWriterGuard->install(logger => sub { push @log, @_ }) }
socketpair(my $srv, my $cli, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die $!;
my $w = Twiggy::Writer->new($srv, undef);
$w->write("HTTP/1.1 200 OK\r\n\r\n" . ("x" x 2_000_000));
$w->close;
close $cli;
my $cv = AE::cv; my $t = AE::timer 0.5, 0, sub { $cv->send('survived') };
my $r = eval { $cv->recv };
print defined $r ? "LOOP:$r\n" : "LOOP:died:$@";
print "LOG:$_\n" for @log;
PL

my @inc = map { "-I$_" } "$FindBin::Bin/../lib", "$FindBin::Bin/../local/lib/perl5";
my ($sfh, $sfile) = tempfile(SUFFIX => ".pl", UNLINK => 1);
print {$sfh} $scenario; close $sfh;
my $before = qx{$^X @inc $sfile 0 2>&1};
like $before, qr/LOOP:died:AnyEvent::Handle uncaught error/, 'without the guard the aborted client kills the event loop (the bug)';

my $after = qx{$^X @inc $sfile 1 2>&1};
like $after, qr/LOOP:survived/, 'with the guard the event loop keeps running';
like $after, qr/LOG:Client closed the connection before the response was fully sent: (Broken pipe|Connection reset)/, 'the dropped connection is logged';

# A normal client still gets the whole response and an orderly end.
require Comserv::Util::TwiggyWriterGuard;
ok(Comserv::Util::TwiggyWriterGuard->install, 'install ok');
ok(Comserv::Util::TwiggyWriterGuard->install, 'install is idempotent');
socketpair(my $srv, my $cli, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die $!;
my $body = "HTTP/1.1 200 OK\r\n\r\n" . ("y" x 500_000);
my $w = Twiggy::Writer->new($srv, undef);
$w->write($body);
$w->close;
my $got = '';
my $done = AE::cv();
my $rw = AE::io($cli, 0, sub {
    my $n = sysread($cli, my $buf, 65536);
    if ($n) { $got .= $buf } else { $done->send }
});
my $to = AE::timer(5, 0, sub { $done->send });
$done->recv;
is length($got), length($body), 'full body delivered to a client that stays';

done_testing;
