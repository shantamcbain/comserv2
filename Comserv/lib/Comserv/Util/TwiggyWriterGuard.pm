package Comserv::Util::TwiggyWriterGuard;

# Keeps one aborted client connection from killing the Twiggy server (:3001).
#
# Root cause of the /admin hang (Nov 25 2026, HelpDesk CSC-20260914-7464):
# Twiggy::Writer (Twiggy 0.1026) wraps the client socket in an
# AnyEvent::Handle with NO on_error, and Twiggy::Writer::close clears
# on_error again. Catalyst writes the whole page and closes the writer at
# once; a big page (/admin is ~120 KB) does not fit the socket buffer, so the
# rest is written later by the event loop. If the browser has gone away by
# then (a cancelled prefetch/prerender, a closed tab, a click elsewhere),
# the write fails with EPIPE/ECONNRESET and AnyEvent::Handle croaks
# "AnyEvent::Handle uncaught error: Broken pipe". That exception escapes the
# event loop and ends Twiggy's run(): the process stops accepting
# connections (the port still LISTENs, requests queue) and spins at 100% CPU
# on the way out, which is the hang seen at 8:20, 11:27 and 12:36 PT.
#
# install() gives every writer handle an on_error that logs at INFO and drops
# that one connection, before and after close(). Nothing else in Twiggy changes.

use strict;
use warnings;

our $INSTALLED = 0;

sub install {
    my ($class, %a) = @_;
    return 1 if $INSTALLED;
    return 0 unless eval { require Twiggy::Server; 1 };
    return 0 unless Twiggy::Writer->can('new') && Twiggy::Writer->can('close');

    my $logger   = ref $a{logger} eq 'CODE' ? $a{logger} : sub { };
    my $on_error = sub {
        my ($hdl, $fatal, $msg) = @_;
        eval { $logger->('Client closed the connection before the response was fully sent: ' . ($msg // 'unknown')) };
        eval { $hdl->destroy };
    };

    no strict 'refs';
    no warnings 'redefine';
    my $orig_new   = \&Twiggy::Writer::new;
    my $orig_close = \&Twiggy::Writer::close;

    *Twiggy::Writer::new = sub {
        my $self = $orig_new->(@_);
        eval { $self->{handle}->on_error($on_error) if ref $self && $self->{handle} };
        return $self;
    };
    *Twiggy::Writer::close = sub {
        my $h = ref $_[0] ? $_[0]{handle} : undef;
        my @r = $orig_close->(@_);
        # original close() resets on_error to none; put ours back while the
        # buffered body drains.
        eval { $h->on_error($on_error) if $h && !$h->destroyed };
        return wantarray ? @r : $r[0];
    };

    $INSTALLED = 1;
    return 1;
}

1;
