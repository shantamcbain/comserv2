#!/usr/bin/env perl
# GET /api/todo/<id> returns comments and log rows; existing todo fields stay.
# In-memory SQLite + fake $c. No network, no real DB, no real tokens.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(encode_json decode_json);
use IO::File;

BEGIN {
    for my $m (qw(DBD::SQLite SQL::Translator)) {
        eval "require $m; 1" or plan skip_all => "$m not installed";
    }
}

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

{
    package T::Schema;       use base 'DBIx::Class::Schema';
    package T::Result::User; use base 'DBIx::Class::Core';
    __PACKAGE__->table('users');
    __PACKAGE__->add_columns(id => { data_type => 'integer', is_auto_increment => 1 }, username => { data_type => 'text' }, roles => { data_type => 'text' }, status => { data_type => 'text' });
    __PACKAGE__->set_primary_key('id');

    package T::Result::Todo; use base 'DBIx::Class::Core';
    __PACKAGE__->table('todo');
    __PACKAGE__->add_columns(
        record_id => { data_type => 'integer', is_auto_increment => 1 },
        map { $_ => { data_type => 'text', is_nullable => 1 } } qw(
            subject description project_id start_date due_date priority status
            developer sitename date_time_posted username_of_poster accumulative_time
            comments
        ),
    );
    __PACKAGE__->set_primary_key('record_id');
    sub id { $_[0]->get_column('record_id') }

    package T::Result::Log; use base 'DBIx::Class::Core';
    __PACKAGE__->table('log');
    __PACKAGE__->add_columns(
        record_id => { data_type => 'integer', is_auto_increment => 1 },
        todo_record_id => { data_type => 'integer' },
        username => { data_type => 'text', is_nullable => 1 },
        start_time => { data_type => 'text', is_nullable => 1 },
        end_time => { data_type => 'text', is_nullable => 1 },
        comments => { data_type => 'text', is_nullable => 1 },
    );
    __PACKAGE__->set_primary_key('record_id');
}
T::Schema->register_class(User => 'T::Result::User');
T::Schema->register_class(Todo => 'T::Result::Todo');
T::Schema->register_class(Log  => 'T::Result::Log');

my $schema = T::Schema->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, sqlite_unicode => 1 });
$schema->deploy;

$schema->resultset('User')->create({ id => 1, username => 'botdev', roles => 'developer', status => 'active' });
$schema->resultset('Todo')->create({
    record_id => 10, subject => 'Todo ten', description => 'A description',
    project_id => 1, start_date => '2026-11-27', due_date => '2026-11-28',
    priority => '3', status => '2', developer => 'botdev', sitename => 'CSC',
    date_time_posted => '2026-11-27 10:00:00', username_of_poster => 'botdev',
    accumulative_time => '01:00:00', comments => 'handoff: continue on aisystem',
});
$schema->resultset('Log')->create({
    record_id => 1, todo_record_id => 10, username => 'Grok Bot',
    start_time => '17:05:34', end_time => '17:10:00',
    comments => 'first session notes',
});
$schema->resultset('Log')->create({
    record_id => 2, todo_record_id => 10, username => 'Shanta',
    start_time => '18:00:00', end_time => '00:00:00',
    comments => 'later notes',
});
# A log for a different todo must not leak.
$schema->resultset('Log')->create({
    record_id => 99, todo_record_id => 99, username => 'other',
    start_time => '01:00:00', end_time => '02:00:00', comments => 'secret',
});

{
    package FakeReq;
    sub new { my ($c, %a) = @_; bless { address => '203.0.113.9', method => 'GET', path => 'api/todo/10', headers => {}, %a }, $c }
    sub address { $_[0]{address} } sub method { $_[0]{method} } sub path { $_[0]{path} }
    sub header { my ($s, $n) = @_; $s->{headers}{lc $n} }
    sub query_parameters { {} } sub params { {} }
    sub body { undef }
    package FakeRes;
    sub new { bless { status => 200, headers => {} }, shift }
    sub status { $_[0]{status} = $_[1] if @_ > 1; $_[0]{status} }
    sub body { $_[0]{body} = $_[1] if @_ > 1; $_[0]{body} }
    sub content_type { 1 }
    sub header { $_[0]{headers}{$_[1]} = $_[2] if @_ > 2; $_[0]{headers}{$_[1]} }
    package FakeModel;
    sub new { bless { schema => $_[1] }, $_[0] }
    sub schema { $_[0]{schema} } sub resultset { $_[0]{schema}->resultset($_[1]) }
    package FakeC;
    sub new {
        my ($c, %a) = @_;
        my $self = bless { session => $a{session} || {}, stash => {}, schema => $a{schema} }, $c;
        $self->{req} = FakeReq->new(%{ $a{req} || {} });
        $self->{res} = FakeRes->new;
        return $self;
    }
    sub req { $_[0]{req} } sub request { $_[0]{req} } sub res { $_[0]{res} }
    sub session { $_[0]{session} } sub stash { $_[0]{stash} }
    sub sessionid { %{ $_[0]{session} } ? 'sid' : undef }
    sub model { FakeModel->new($_[0]{schema}) }
    sub detach { die { detach => 1 } }
}

require Comserv::Controller::Api;
require Comserv::Util::AccessCheck;
{
    no warnings 'redefine';
    *Comserv::Util::AccessCheck::check = sub { { ok => 1, mode => 'test' } };
}

my $ctrl = bless { logging => Comserv::Util::Logging->instance }, 'Comserv::Controller::Api';

# Helper-level: old fields intact + comments
my $todo = $schema->resultset('Todo')->find(10);
my $hash = Comserv::Controller::Api::_api_todo_legacy_hash($todo);
my @old = qw(id subject description project_id start_date due_date priority status developer sitename date_time_posted username_of_poster accumulative_time);
for my $f (@old) {
    ok(exists $hash->{$f}, "legacy field '$f' still present");
}
is($hash->{id}, 10, 'id unchanged');
is($hash->{subject}, 'Todo ten', 'subject unchanged');
is($hash->{description}, 'A description', 'description unchanged');
is($hash->{status}, '2', 'status unchanged');
is($hash->{comments}, 'handoff: continue on aisystem', 'comments included');

my $rows = Comserv::Controller::Api::_api_todo_log_rows($schema, 10);
is(scalar @$rows, 2, 'two log rows for todo 10');
is($rows->[0]{id}, 2, 'logs newest first');
is($rows->[0]{actor}, 'Shanta', 'actor is the log username');
is($rows->[0]{notes}, 'later notes', 'notes alias');
is($rows->[0]{comments}, 'later notes', 'comments field');
is($rows->[0]{start_time}, '18:00:00', 'start_time present');
is($rows->[0]{end_time}, '00:00:00', 'end_time present');
is($rows->[1]{id}, 1, 'older log second');
ok(!scalar(grep { $_->{id} == 99 } @$rows), 'other todo logs do not leak');

sub call_get {
    my (%a) = @_;
    my $c = FakeC->new(schema => $schema, session => $a{session} || {}, req => { method => 'GET', path => 'api/todo/10', %{ $a{req} || {} } });
    eval { $ctrl->api_todo_get($c, $a{id} // 10); 1 } or do { die $@ unless ref $@ eq 'HASH' && $@->{detach} };
    my $body = $c->res->body;
    my $j = defined $body && length $body ? eval { decode_json($body) } || {} : {};
    return ($c->res->status, $j);
}

my ($st, $j) = call_get(session => { username => 'botdev', user_id => 1, roles => ['developer'] });
is($st, 200, 'GET /api/todo/10 with developer session -> 200') or diag explain $j;
ok($j->{success}, 'success true');
is($j->{todo}{subject}, 'Todo ten', 'response keeps subject');
is($j->{todo}{comments}, 'handoff: continue on aisystem', 'response includes comments');
ok(exists $j->{logs}, 'logs is a sibling of todo');
is(scalar @{ $j->{logs} || [] }, 2, 'two logs in the response');
is($j->{logs}[0]{actor}, 'Shanta', 'response log actor');
is($j->{logs}[0]{notes}, 'later notes', 'response log notes');
for my $f (@old) {
    ok(exists $j->{todo}{$f}, "response todo still has '$f'");
}

($st, $j) = call_get(session => {}, id => 10);
is($st, 401, 'GET without session or token is refused (no LAN bypass)') or diag explain $j;

done_testing;
