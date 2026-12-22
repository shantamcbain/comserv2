#!/usr/bin/env perl
# Strict-Transport-Security coverage - todo #2854 (Aikido P2-6 "HSTS header is
# missing"). The commit reviewer refused the first version of this change
# because the "every response" claim was unverified and the forwarded-scheme
# headers were trusted from any peer. This test pins down exactly those points:
#
#   1. the header really is on every response shape - page, login redirect
#      (the path that leaves the controller chain early), 404, static asset,
#      streamed/SSE body - not just "the code runs at the top of end()";
#   2. X-Forwarded-Proto / X-Forwarded-Ssl are honoured ONLY from a peer we run
#      ourselves, so a client hitting the port directly cannot spoof HSTS onto
#      a plain-HTTP response;
#   3. max-age is configurable (COMSERV_HSTS_MAX_AGE) and matching is strict
#      ('https', not /https/).
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

# ClientIP treats 127.0.0.0/8 as trusted only when COMSERV_TRUSTED_PROXIES is
# unset (Comserv::Util::ClientIP::_psgi_list). A developer shell that sets the
# var would replace that default and flip the proxy assertions below.
BEGIN { delete $ENV{COMSERV_TRUSTED_PROXIES}; }

use HTTP::Headers;
use HTTP::Request;
use HTTP::Response;
use HTTP::Message::PSGI qw(req_to_psgi);
use Plack::Util;

use Comserv::Util::SecurityHeaders;

my $SH      = 'Comserv::Util::SecurityHeaders';
my $KEY     = 'Strict-Transport-Security';
my $DEFAULT = $Comserv::Util::SecurityHeaders::DEFAULT_MAX_AGE;

# --- helpers ----------------------------------------------------------------
sub header_from_probe {
    my (%a) = @_;
    my $headers = HTTP::Headers->new;
    my $mw = $SH->new();
    local $ENV{COMSERV_HSTS_MAX_AGE} = $a{env_max_age} if exists $a{env_max_age};
    delete local $ENV{COMSERV_HSTS_MAX_AGE} if !exists $a{env_max_age} && exists $a{clear_env};
    $mw->apply($headers, { secure => $a{secure} || 0, proto => $a{proto}, ssl => $a{ssl}, peer => $a{peer} });
    return $headers->header($KEY);
}

# --- 1. transport detection -------------------------------------------------
ok !defined header_from_probe(), 'plain HTTP, no proxy headers: no HSTS';
is header_from_probe(secure => 1), "max-age=$DEFAULT", 'direct TLS (psgi.url_scheme https): default one day';
# 127.0.0.1 is inside ClientIP's default 127.0.0.0/8. 192.168.1.20 is inside
# the hardcoded LAN gateway 192.168.0.0/16. Both are in ClientIP.pm, not a
# config file this test cannot see. COMSERV_TRUSTED_PROXIES is cleared above.
is header_from_probe(proto => 'https', peer => '127.0.0.1'), "max-age=$DEFAULT",
   'https from a loopback proxy: HSTS';
is header_from_probe(proto => 'https', peer => '192.168.1.20'), "max-age=$DEFAULT",
   'https from the LAN gateway in front of Cloudflare: HSTS';
ok !defined header_from_probe(proto => 'https', peer => '8.8.8.8'),
   'X-Forwarded-Proto from an untrusted peer is ignored (no spoofing)';
ok !defined header_from_probe(ssl => 'on', peer => '8.8.8.8'),
   'X-Forwarded-Ssl from an untrusted peer is ignored';
ok !defined header_from_probe(proto => 'http', peer => '127.0.0.1'),
   'trusted proxy says http: no HSTS';
ok !defined header_from_probe(proto => 'https'),
   'no peer address at all: header not trusted';

# --- 3. strict matching, not /https/ ----------------------------------------
ok !defined header_from_probe(proto => 'nothttps', peer => '127.0.0.1'), '"nothttps" does not match';
ok !defined header_from_probe(proto => 'http, https', peer => '127.0.0.1'),
   'trailing list element https does not match (first element wins)';
is header_from_probe(proto => 'HTTPS', peer => '127.0.0.1'), "max-age=$DEFAULT", 'case insensitive';
is header_from_probe(proto => ' https ', peer => '127.0.0.1'), "max-age=$DEFAULT", 'whitespace tolerated';
is header_from_probe(ssl => 'on', peer => '127.0.0.1'), "max-age=$DEFAULT", 'X-Forwarded-Ssl: on from a trusted proxy';

# --- 4. configurable max-age ------------------------------------------------
{
    my $mw = $SH->new(max_age => 300);
    is $mw->header_value, 'max-age=300', 'max_age constructor argument drives max-age';
}
{
    local $ENV{COMSERV_HSTS_MAX_AGE} = 600;
    is $SH->new->header_value, 'max-age=600', 'COMSERV_HSTS_MAX_AGE drives max-age';
}
{
    local $ENV{COMSERV_HSTS_MAX_AGE} = 'not-a-number';
    is $SH->new->header_value, "max-age=$DEFAULT", 'invalid COMSERV_HSTS_MAX_AGE falls back to the default';
}
{
    local $ENV{COMSERV_HSTS_MAX_AGE} = 0;
    is $SH->new->header_value, "max-age=$DEFAULT",
       'zero COMSERV_HSTS_MAX_AGE falls back to the default (never emit max-age=0 by accident)';
}
{
    local $ENV{COMSERV_HSTS_MAX_AGE} = 100;
    is $SH->new(max_age => 7)->header_value, 'max-age=7', 'explicit argument beats the environment';
}

# --- 2. middleware response shapes ------------------------------------------
ok $SH->new->can('wrap'), 'registers as PSGI middleware (wrap)';
is $DEFAULT, 86400, 'staged default is one day, not one year (todo 2854)';
is $SH->header_value, "max-age=$DEFAULT", 'class->header_value does not deref an unblessed self';
{
    my $mw = $SH->wrap(sub { [ 200, [], [ 'ok' ] ] });
    my $res = $mw->({ 'psgi.url_scheme' => 'https', REMOTE_ADDR => '127.0.0.1' });
    is Plack::Util::headers($res->[1])->get($KEY), "max-age=$DEFAULT",
       'class->wrap constructs an instance before reading max-age';
}

sub via_middleware {
    my ($app, %env) = @_;
    my $mw = $SH->new->wrap($app);
    my $env = { 'psgi.url_scheme' => 'https', REMOTE_ADDR => '127.0.0.1', %env };
    return $mw->($env);
}
{
    my $res = via_middleware(sub { [ 200, [ 'Content-Type' => 'text/plain' ], [ 'ok' ] ] });
    my $h = Plack::Util::headers($res->[1]);
    is $h->get($KEY), "max-age=$DEFAULT", 'array response gets the header';
    is $h->get('Content-Type'), 'text/plain', 'other headers preserved';
    is $res->[0], 200, 'status preserved';
}
{
    my $res = via_middleware(sub { [ 302, [ 'Location' => '/user/login' ], [ '' ] ] });
    is Plack::Util::headers($res->[1])->get($KEY), "max-age=$DEFAULT", '302 response gets the header';
}
{
    my $res = via_middleware(sub { [ 200, [], [ 'ok' ] ] }, 'psgi.url_scheme' => 'http');
    ok !Plack::Util::headers($res->[1])->get($KEY), 'plain HTTP response gets no header';
}
{
    my $res = via_middleware(sub { [ 200, [], [ 'ok' ] ] }, REMOTE_ADDR => '8.8.8.8',
                                                       'psgi.url_scheme' => 'http',
                                                       HTTP_X_FORWARDED_PROTO => 'https');
    ok !Plack::Util::headers($res->[1])->get($KEY), 'spoofed forward from an untrusted peer: no header';
}
{
    # streaming (SSE): the header must land on the header array handed to $respond
    my $stream = sub {
        my $env = shift;
        return sub {
            my $respond = shift;
            return $respond->([ 200, [ 'Content-Type' => 'text/event-stream' ] ]);
        };
    };
    my $res = via_middleware($stream);
    is ref $res, 'CODE', 'streaming response stays a code ref';
    my ($sent, $writer);
    $res->(sub { $sent = shift; $writer = bless {}, 'FakeWriter'; return $writer });
    is Plack::Util::headers($sent->[1])->get($KEY), "max-age=$DEFAULT", 'streamed response gets the header';
    is $sent->[0], 200, 'streamed status preserved';
}

# --- 5. real requests through the app ---------------------------------------
# Same PSGI app the dev server and Starman use. Skip when the app cannot boot
# (no DB, no config) so the unit checks above still pass outside a full env.
# 13 assertions. 127.0.0.1 / 192.168.1.20 come from ClientIP.pm (see section 1).
SKIP: {
    my $app = eval {
        require Comserv;
        Comserv->_finalized_psgi_app;
    };
    skip "Comserv did not boot, live PSGI checks not run: $@", 13
        unless $app && ref $app eq 'CODE';

    my $hit = sub {
        my ($url, %override) = @_;
        my $env = req_to_psgi(HTTP::Request->new(GET => $url));
        $env->{$_} = $override{$_} for keys %override;
        return HTTP::Response->from_psgi($app->($env));
    };

{
    my $res = $hit->('http://localhost/');
    ok $res->is_success, 'plain HTTP GET / succeeds';
    ok !defined $res->header($KEY), 'plain HTTP page carries no HSTS';
}

{
    my $res = $hit->('https://localhost/');
    ok $res->is_success, 'HTTPS GET / succeeds';
    is $res->header($KEY), "max-age=$DEFAULT", 'HTTPS page carries HSTS';
}

{
    my $res = $hit->('https://localhost/this-route-does-not-exist-2854');
    is $res->code, 404, 'unknown route answers 404';
    is $res->header($KEY), "max-age=$DEFAULT", '404 page carries HSTS';
}

{
    # The path that leaves the controller chain early: Root::auto rejects the
    # guest, Root::end never runs. This is the case the reviewer asked about.
    my $res = $hit->('https://localhost/admin/git');
    cmp_ok $res->code, '>=', 300, 'admin page without a session redirects';
    cmp_ok $res->code, '<', 400, 'redirect (not an error page)';
    is $res->header($KEY), "max-age=$DEFAULT", 'admin login redirect carries HSTS';
}

{
    # Served by Plugin::Static::Simple, i.e. never enters a controller action.
    my $res = $hit->('https://localhost/static/js/admin-dashboard.js');
    is $res->code, 200, 'static asset served';
    is $res->header($KEY), "max-age=$DEFAULT", 'static asset carries HSTS';
}

{
    # Cloudflare -> gateway -> app: the app sees plain HTTP plus the header.
    my $res = $hit->('http://localhost/', REMOTE_ADDR => '192.168.1.20', HTTP_X_FORWARDED_PROTO => 'https');
    is $res->header($KEY), "max-age=$DEFAULT", 'forwarded https from the LAN gateway: HSTS on a proxied page';
}

{
    my $res = $hit->('http://localhost/', REMOTE_ADDR => '8.8.8.8', HTTP_X_FORWARDED_PROTO => 'https');
    ok !defined $res->header($KEY), 'forwarded https from an untrusted peer: no HSTS';
}

} # end SKIP: live app

done_testing;
