#!/usr/bin/env perl
# Todo login redirect (#3075 "Todo details link loses return_to"):
#   * return path is the app path + query, with no mount prefix
#   * do_login joins the app base and that path without uri_for(),
#     which would turn "?" into %3F
# No Catalyst::Test: this does not boot the app or need a database.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use Comserv::Controller::Todo;
use Comserv::Controller::User;

is(Comserv::Controller::Todo::login_return_path_from('todo/details', 'record_id=2992'),
   '/todo/details?record_id=2992',
   'details query is kept and the mount prefix is not added');
is(Comserv::Controller::Todo::login_return_path_from('todo', undef),
   '/todo', 'list path has no query');
is(Comserv::Controller::Todo::login_return_path_from('/todo/details', '?record_id=1'),
   '/todo/details?record_id=1', 'one leading slash and one leading ?');

my $rt = Comserv::Controller::Todo::login_return_path_from('todo/details', 'record_id=2992');
my $target = Comserv::Controller::User->login_redirect_target('https://example.test/app/', $rt);
is($target, 'https://example.test/app/todo/details?record_id=2992',
   'mounted base is prefixed once and ? stays a query separator');
unlike($target, qr/%3F/, 'question mark is not percent-encoded');

{
    my $safe = Comserv::Controller::User->_safe_return_path(undef, '/todo/details?record_id=2992');
    is($safe, '/todo/details?record_id=2992', 'sanitiser keeps the query on a relative path');
}

done_testing;
