#!/usr/bin/env perl
# GET /ai/transcribe_status (todo #2899): login + owner/admin only.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Spec;
use JSON qw(encode_json decode_json);

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

eval { require Comserv::Controller::AI; 1 }
    or plan skip_all => "Comserv::Controller::AI failed to load: $@";

{
    package FakeReq;
    sub new {
        my ($c, %a) = @_;
        bless { method => $a{method} || 'GET', params => $a{params} || {} }, $c;
    }
    sub method { $_[0]{method} }
    sub param  { $_[0]{params}{$_[1]} }
    sub params { $_[0]{params} }
    sub header { }
    package FakeRes;
    sub new { bless { status => 200, headers => {}, body => '' }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { $_[0]{headers}{$_[1]} = $_[2] if @_ > 2; $_[0]{headers}{$_[1]} }
    package FakeC;
    sub new {
        my ($c, %a) = @_;
        bless {
            session => $a{session} || {},
            req     => FakeReq->new(%{ $a{req} || {} }),
            res     => FakeRes->new,
        }, $c;
    }
    sub req      { $_[0]{req} }
    sub request  { $_[0]{req} }
    sub res      { $_[0]{res} }
    sub response { $_[0]{res} }
    sub session  { $_[0]{session} }
    sub path_to  { '.' }
    sub model    { undef }
    sub stash    { {} }
}

my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::AI';

# Unique job ids for this process; cleaned up at END.
my $owner_job   = sprintf('9910000001_%s', $$);
my $noowner_job = sprintf('9910000002_%s', $$);
my $done_job    = sprintf('9910000003_%s', $$);
my @cleanup;
sub write_job {
    my ($job, $status, $result) = @_;
    my $sf = "/tmp/whisper_job_${job}.status";
    my $rf = "/tmp/whisper_job_${job}_result.json";
    open my $fh, '>', $sf or die $!;
    print $fh encode_json($status);
    close $fh;
    push @cleanup, $sf;
    if ($result) {
        open my $rh, '>', $rf or die $!;
        print $rh encode_json($result);
        close $rh;
        push @cleanup, $rf;
    }
    return ($sf, $rf);
}
END { unlink @cleanup if @cleanup; }

write_job($owner_job, { status => 'processing', started => time(), username => 'bob', user_id => 50 });
write_job($noowner_job, { status => 'processing', started => time() });
write_job($done_job,
    { status => 'done', username => 'bob', user_id => 50 },
    { success => JSON::true(), transcript => 'private-transcript-text', username => 'bob', user_id => 50 },
);

sub call {
    my (%a) = @_;
    my $c = FakeC->new(session => $a{session} || {}, req => { params => $a{params} || {} });
    eval { $ctrl->transcribe_status($c); 1 } or die $@;
    my $body = $c->res->body;
    my $j = defined $body && length $body ? eval { decode_json($body) } || {} : {};
    return ($c->res->status, $j);
}

my $bob   = { username => 'bob',   user_id => 50,  roles => ['user'] };
my $alice = { username => 'alice', user_id => 77,  roles => ['user'] };
my $admin = { username => 'shanta', user_id => 178, roles => ['admin'] };

my ($st, $j) = call(session => {}, params => { job_id => $owner_job });
is($st, 401, 'anonymous request is denied') or diag explain $j;
ok(!$j->{success}, 'anonymous: success false');
unlike($j->{transcript} || $j->{status} || '', qr/private-transcript/, 'anonymous: no transcript');

($st, $j) = call(session => $alice, params => { job_id => $owner_job });
is($st, 403, 'non-owner is denied') or diag explain $j;
ok(!$j->{success}, 'non-owner: success false');
is($j->{error}, 'Forbidden', 'non-owner: Forbidden');

($st, $j) = call(session => $bob, params => { job_id => $owner_job });
is($st, 200, 'owner is allowed') or diag explain $j;
ok($j->{success}, 'owner: success');
is($j->{status}, 'processing', 'owner sees processing status');

($st, $j) = call(session => $admin, params => { job_id => $owner_job });
is($st, 200, 'admin is allowed on another user job') or diag explain $j;
ok($j->{success}, 'admin: success');

($st, $j) = call(session => $alice, params => { job_id => $noowner_job });
is($st, 403, 'job with no owner: non-admin is denied (fail closed)') or diag explain $j;

($st, $j) = call(session => $admin, params => { job_id => $noowner_job });
is($st, 200, 'job with no owner: admin is allowed') or diag explain $j;

($st, $j) = call(session => $alice, params => { job_id => $done_job });
is($st, 403, 'non-owner is denied a finished transcript') or diag explain $j;
unlike($j->{transcript} || '', qr/private-transcript-text/, 'non-owner does not receive transcript');
ok(-f "/tmp/whisper_job_${done_job}.status", 'deny does not delete the job status file');

($st, $j) = call(session => $bob, params => { job_id => $done_job });
is($st, 200, 'owner is allowed a finished transcript') or diag explain $j;
ok($j->{success}, 'owner done: success');
is($j->{transcript}, 'private-transcript-text', 'owner receives transcript');

($st, $j) = call(session => { username => 'Bob', user_id => 51, roles => ['user'] },
    params => { job_id => $owner_job });
is($st, 403, 'username case mismatch is not the owner');

done_testing;
