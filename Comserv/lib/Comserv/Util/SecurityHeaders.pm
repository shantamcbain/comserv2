package Comserv::Util::SecurityHeaders;

use strict;
use warnings;

use Plack::Util ();

# ---------------------------------------------------------------------------
# SecurityHeaders - Strict-Transport-Security on every response (todo #2854,
# Aikido P2-6 "HSTS header is missing").
#
# Why a PSGI middleware and not a controller action: the controller chain does
# not cover every response this app produces. Root::end (the RenderView action)
# is skipped for requests whose auto/begin aborts early - an expired admin
# session bouncing /admin/git to /user/login is answered before end() runs - and
# static assets are served by Plugin::Static::Simple without entering an action
# at all. Registering this in Comserv.pm's setup_middleware() puts it around the
# whole application (script/comserv_server.psgi via Comserv->psgi_app, and the
# built-in dev server via the same psgi_app), so a 200, a 302, a 404, a 500, an
# SSE/streamed body and a /static/* file all carry the header.
#
# WHEN the header is emitted: only when the request really arrived over TLS.
# Browsers ignore HSTS on a plain-HTTP response, and this app normally sees
# plain HTTP because Cloudflare (and nginx on the docker targets) terminates
# TLS in front of it.
#   * psgi.url_scheme eq 'https' is trusted: Plack::Middleware::ReverseProxy
#     rewrites it from X-Forwarded-Proto, and comserv_server.psgi installs that
#     middleware ONLY for a peer it already trusts.
#   * The raw X-Forwarded-Proto / X-Forwarded-Ssl headers are read only when the
#     TCP peer is one of our own proxies (ClientIP's trusted list, or the LAN NAT
#     gateway Cloudflare forwards through), because several front ends reach the
#     app as a plain-HTTP peer. A client hitting the port directly cannot spoof
#     HSTS onto a plain-HTTP response.
#   * Only the FIRST element of a comma separated list counts and it must match
#     exactly: "nothttps" and "http, https" do not enable HSTS.
#
# max-age: COMSERV_HSTS_MAX_AGE (seconds) or DEFAULT_MAX_AGE below. Todo #2854
# says start short: the default is one day, not one year, so a bad first
# deploy ages out of browsers overnight. Raise it with the env var once the
# apex has served HTTPS cleanly. includeSubDomains stays off (below).
#
# includeSubDomains is deliberately NOT set yet. Dev/test vhosts under this
# domain (localdev.*, LAN-only hosts) are still served over HTTP, and with
# includeSubDomains any browser that has seen this header would force-upgrade
# those subdomain visits and stop on an untrusted certificate. Add it once every
# subdomain serves valid TLS.
# ---------------------------------------------------------------------------

our $DEFAULT_MAX_AGE = 86400;    # one day (todo #2854: start short)
our $HEADER          = 'Strict-Transport-Security';

sub new {
    my ($class, %args) = @_;

    my $max_age = _positive_int($args{max_age});
    return bless { max_age => $max_age }, $class;
}

sub _positive_int {
    my ($value) = @_;
    return undef unless defined $value && $value =~ /^\d+$/ && $value > 0;
    return $value + 0;
}

sub max_age {
    my ($self) = @_;

    # A class call has no hash. $self->{max_age} would die under strict refs.
    if (ref $self && defined $self->{max_age}) {
        return $self->{max_age};
    }
    return _positive_int($ENV{COMSERV_HSTS_MAX_AGE}) || $DEFAULT_MAX_AGE;
}

sub header_value {
    my ($self) = @_;
    return 'max-age=' . $self->max_age;
}

# First element of a comma separated header value, lowercased and trimmed.
sub _first_value {
    my ($raw) = @_;
    return undef unless defined $raw && length $raw;
    my ($first) = split /,/, $raw;
    return undef unless defined $first;
    $first =~ s/^\s+|\s+$//g;
    return lc $first;
}

# Normalised view of the request, so the Catalyst and PSGI callers share one
# decision function: { secure, proto, ssl, peer }.
sub probe_from_env {
    my ($class, $env) = @_;
    $env ||= {};

    my $secure = (($env->{'psgi.url_scheme'} // '') eq 'https') ? 1 : 0;
    $secure = 1 if !$secure && (($env->{HTTPS} // '') =~ /^(?:on|1|true)$/i);

    return {
        secure => $secure,
        proto  => $env->{HTTP_X_FORWARDED_PROTO},
        ssl    => $env->{HTTP_X_FORWARDED_SSL},
        peer   => $env->{REMOTE_ADDR},
    };
}

sub probe_from_context {
    my ($class, $c) = @_;
    my $req = $c->req;

    return {
        secure => ($req->secure ? 1 : 0),
        proto  => scalar $req->header('X-Forwarded-Proto'),
        ssl    => scalar $req->header('X-Forwarded-Ssl'),
        peer   => scalar $req->address,
    };
}

sub is_https {
    my ($class, $probe) = @_;

    return 0 unless $probe && ref $probe eq 'HASH';
    return 1 if $probe->{secure};

    my $proto = _first_value($probe->{proto});
    my $ssl   = _first_value($probe->{ssl});
    return 0 unless defined $proto || defined $ssl;

    my $peer = $probe->{peer};
    return 0 unless defined $peer && length $peer;
    require Comserv::Util::ClientIP;
    return 0 unless Comserv::Util::ClientIP->is_trusted_proxy($peer)
                 || Comserv::Util::ClientIP->is_lan_gateway($peer);

    return 1 if defined $proto && $proto eq 'https';
    return 1 if defined $ssl   && $ssl   eq 'on';
    return 0;
}

# Set the header on an HTTP::Headers object (the Catalyst path, used by tests).
sub apply {
    my ($self, $headers, $probe) = @_;

    return 0 unless $headers && $headers->can('header');
    return 0 unless $self->is_https($probe);
    $headers->header($HEADER => $self->header_value);
    return 1;
}

# PSGI middleware. Handles the three PSGI response shapes: a plain
# [status, headers, body] array, a streaming writer callback, and a delayed
# response callback (which may return either of the first two).
sub wrap {
    my $self = shift;
    my $app  = shift;

    # Plack::Util::load_class(...)->wrap($app, %args) calls this on the class.
    # Catalyst::Utils::build_middleware already does ->new, then instance->wrap,
    # but a class call must construct too or $self->{max_age} dies under strict.
    $self = $self->new(@_) unless ref $self;

    return sub {
        my $env   = shift;
        my $probe = $self->probe_from_env($env);
        my $res   = $app->($env);

        return $res unless $self->is_https($probe);

        if (ref $res eq 'ARRAY') {
            # copy the header list: never mutate a shared/frozen array in place
            my @headers = @{ $res->[1] || [] };
            my $h = Plack::Util::headers(\@headers);
            $h->set($HEADER, $self->header_value);
            return [ $res->[0], \@headers, $res->[2] ];
        }

        if (ref $res eq 'CODE') {
            # streaming (SSE / chunked) or delayed response: inject into the
            # header array the app hands to the responder
            return sub {
                my $respond = shift;
                return $res->(sub {
                    my $r = shift;
                    my $h = Plack::Util::headers($r->[1]);
                    $h->set($HEADER, $self->header_value);
                    return $respond->($r);
                });
            };
        }

        return $res;
    };
}

1;
