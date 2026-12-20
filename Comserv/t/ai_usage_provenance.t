#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../local/lib/perl5";

use Comserv::Model::AI::Usage;

is(Comserv::Model::AI::Usage::_ledger_host('Work.Example:3001'), 'work.example',
   'host kept, port stripped, lowercased');
is(Comserv::Model::AI::Usage::_ledger_host('192.168.1.20:3001'), '192.168.1.20',
   'ipv4 kept');
ok(!defined Comserv::Model::AI::Usage::_ledger_host("bad\nhost"), 'newline rejected');
ok(!defined Comserv::Model::AI::Usage::_ledger_host('not a host'), 'space rejected');
ok(!defined Comserv::Model::AI::Usage::_ledger_host('999.1.1.1'), 'octet out of range rejected');
ok(!defined Comserv::Model::AI::Usage::_ledger_host('-bad.com'), 'leading dash rejected');

# No schema and no request. The caller sitename must still win, and a
# client-supplied host that is not a hostname must not land in the ledger.
package FakeUri;
sub host { return 'not a host' }
sub port { return 80 }
package FakeReq;
sub env  { return { HTTP_HOST => "evil\nhost", SERVER_PORT => '80' } }
sub uri  { return bless {}, 'FakeUri' }
package FakeC;
sub session { return {} }
sub stash   { return {} }
sub config  { return {} }
sub req     { return bless {}, 'FakeReq' }
package main;

my $p = Comserv::Model::AI::Usage::provenance(bless({}, 'FakeC'), undef, 'CSC');
is $p->{sitename}, 'CSC', 'caller sitename wins over an empty session';
ok !defined $p->{domain}, 'rejected host is not stored';
ok !defined $p->{site_id}, 'no schema means no site id, and no cached miss';
is $p->{port}, 80, 'port still recorded';

done_testing;
