#!/usr/bin/env perl
# Admin index: log referer/UA/purpose and answer browser prefetches with 204
# without building the dashboard.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../local/lib/perl5";
use Test::More;
use Comserv::Controller::Admin;

{ package FakeReq;  sub new { my ($c, %h) = @_; bless { h => { map { lc($_) => $h{$_} } keys %h } }, $c }
  sub header { $_[0]{h}{ lc $_[1] } } sub referer { $_[0]{h}{referer} } sub user_agent { $_[0]{h}{'user-agent'} } }
{ package FakeRes;  sub new { bless { status => 200 }, shift } sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
  sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} } }
{ package FakeC;    sub new { my ($c, %h) = @_; bless { req => FakeReq->new(%h), res => FakeRes->new, stash => {} }, $c }
  sub req { $_[0]{req} } sub request { $_[0]{req} } sub response { $_[0]{res} } sub res { $_[0]{res} }
  sub stash { $_[0]{stash} } sub session { {} } }
{ package FakeLog;  our @lines; sub new { bless {}, shift } sub log_with_details { push @lines, $_[6] } }
{ package FakeAdmin; our @ISA = ('Comserv::Controller::Admin');
  sub new { bless {}, shift } sub logging { FakeLog->new } }

my $self = FakeAdmin->new;
is $self->_request_purpose(FakeC->new), '', 'no prefetch headers -> empty purpose';
is $self->_request_purpose(FakeC->new('Sec-Purpose' => 'prefetch;prerender')), 'prefetch;prerender', 'Sec-Purpose read';
is $self->_request_purpose(FakeC->new('Purpose' => 'prefetch')), 'prefetch', 'Purpose read';
is $self->_request_purpose(FakeC->new('X-Moz' => 'prefetch')), 'prefetch', 'X-Moz read';

for my $h (['Sec-Purpose' => 'prefetch'], ['Sec-Purpose' => 'prefetch;prerender'], ['Purpose' => 'prefetch'], ['X-Moz' => 'prefetch']) {
    @FakeLog::lines = ();
    my $c = FakeC->new(@$h, Referer => 'http://workstation.local:3001/admin/git', 'User-Agent' => 'Mozilla/5.0 Test');
    Comserv::Controller::Admin::index($self, $c);
    is $c->res->status, 204, "$h->[0]: $h->[1] -> 204";
    is $c->res->body, '', 'empty body';
    ok !exists $c->stash->{template}, 'dashboard not built';
    like $FakeLog::lines[0] // '', qr{^Admin index request: referer=http://workstation\.local:3001/admin/git ua=Mozilla/5\.0 Test purpose=\Q$h->[1]\E$}, 'request logged with referer, UA, purpose';
    is scalar(grep { /index_timing|Completed Admin index/ } @FakeLog::lines), 0, 'no dashboard steps ran';
}

done_testing;
