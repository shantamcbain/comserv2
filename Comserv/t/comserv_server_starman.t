#!/usr/bin/env perl
# Unit tests for script/comserv_server.pl Starman mode helpers. Does not start a server.
use strict;
use warnings;
use FindBin;
use Test::More;

my $script = "$FindBin::Bin/../script/comserv_server.pl";
ok -f $script, 'comserv_server.pl exists';

my $src = do {
    open my $fh, '<', $script or die "read $script: $!";
    local $/;
    <$fh>
};

sub extract_sub {
    my ($name) = @_;
    my $pos = index($src, "sub $name");
    die "could not find sub $name" if $pos < 0;
    my $rest = substr($src, $pos);
    my $depth = 0;
    my $out = '';
    my $started = 0;
    for my $ch (split //, $rest) {
        $out .= $ch;
        if ($ch eq '{') { $depth++; $started = 1 }
        elsif ($ch eq '}') {
            $depth--;
            return $out if $started && $depth == 0;
        }
    }
    die "unbalanced braces in $name";
}

for my $name (qw(_strip_server_flags _select_server_mode _starman_workers _starman_max_requests _starman_command)) {
    eval extract_sub($name) . '; 1' or die "eval $name: $@";
}

is _starman_workers(),      2,   '2 workers';
is _starman_max_requests(), 500, 'recycle after 500 requests';

{
    my ($s, $t, @rest) = _strip_server_flags('--starman', '-p', '3001', '-r', '--twiggy');
    is $s, 1, '--starman detected';
    is $t, 1, '--twiggy also detected when both given';
    is_deeply \@rest, ['-p', '3001', '-r'], 'server flags stripped from argv';
}

is _select_server_mode(1, 1, 1, 1, 1), 'starman', 'CLI --starman selects Starman; Twiggy inputs ignored';
is _select_server_mode(0, 1, 1, 0, 0), 'starman', '--twiggy does not override starman.enabled';
is _select_server_mode(0, 0, 1, 1, 1), 'starman', 'starman.enabled selects Starman';
is _select_server_mode(0, 0, 0, 1, 0), 'catalyst', 'twiggy.enabled does not select Twiggy';
is _select_server_mode(0, 0, 0, 0, 1), 'catalyst', 'COMSERV_TWIGGY does not select Twiggy';
is _select_server_mode(0, 1, 0, 1, 1), 'catalyst', 'explicit --twiggy is ignored';
is _select_server_mode(0, 0, 0, 0, 0), 'catalyst', 'default is Catalyst test server';

{
    my @cmd = _starman_command(3001, 1, { plackup => 'plackup' });
    is $cmd[0], 'plackup', 'uses plackup';
    is_deeply [ @cmd[1,2] ], ['-s', 'Starman'], 'server is Starman';
    ok +(grep { $cmd[$_] eq '-p' && $cmd[$_+1] eq '3001' } 0..$#cmd-1), 'port 3001';
    ok +(grep { $cmd[$_] eq '--workers' && $cmd[$_+1] eq '2' } 0..$#cmd-1), 'workers 2';
    ok +(grep { $cmd[$_] eq '--max-requests' && $cmd[$_+1] eq '500' } 0..$#cmd-1), 'max-requests 500';
    ok +(grep { $cmd[$_] eq '-R' && $cmd[$_+1] eq 'lib' } 0..$#cmd-1), '-R lib when reload requested';
    ok !(grep { $_ eq '--preload-app' } @cmd), 'no --preload-app when reloading';
    ok !(grep { $_ eq '--timeout' || /^--timeout=/ } @cmd), 'reload command has no unsupported --timeout';
}

{
    my @cmd = _starman_command(3001, 0, { plackup => 'plackup' });
    ok +(grep { $_ eq '--preload-app' } @cmd), '--preload-app when not reloading';
    ok !(grep { $_ eq '-R' } @cmd), 'no -R when reload is off';
    ok !(grep { $_ eq '--timeout' || /^--timeout=/ } @cmd), 'non-reload command has no unsupported --timeout';
}

done_testing;
