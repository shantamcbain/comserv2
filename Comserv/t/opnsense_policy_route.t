#!/usr/bin/env perl
# Policy-route matching must not use client address, string sort, or a
# description that can hit the default LAN allow rule.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

use Comserv::Util::Opnsense;

ok(!Comserv::Util::Opnsense::_sort_strictly_before('100', '20'),
    'string-looking 100 is not before 20');
ok(Comserv::Util::Opnsense::_sort_strictly_before('5', '20'),
    '5 is numerically before 20');
ok(!Comserv::Util::Opnsense::_sort_strictly_before('', '20'),
    'empty sort is not before');
ok(!Comserv::Util::Opnsense::_sort_strictly_before('1a', '2'),
    'non-numeric sort is not before');

ok(!Comserv::Util::Opnsense::_policy_descr_ok('Default allow LAN to any rule'),
    'default allow description is reserved');
ok(Comserv::Util::Opnsense::_policy_descr_ok('nextcloud VM 100 via cable modem'),
    'ordinary description is accepted');
ok(!Comserv::Util::Opnsense::_policy_descr_ok("has\nnewline"),
    'control characters are rejected');
ok(!Comserv::Util::Opnsense::_policy_iface_ok('wan'),
    'wan is not a policy-route interface');
ok(Comserv::Util::Opnsense::_policy_iface_ok('opt1'),
    'optN is accepted');
ok(Comserv::Util::Opnsense::_ipv4_ok('192.168.1.16'), 'ordinary IPv4');
ok(!Comserv::Util::Opnsense::_ipv4_ok('192.168.1.999'), 'octet over 255 rejected');

my $row = {
    uuid => 'mine',
    description => 'nextcloud VM 100 via cable modem',
    source_net => 'NEXTCLOUD_VM',
};
ok(Comserv::Util::Opnsense::_our_policy_rule(
    $row, 'nextcloud VM 100 via cable modem', 'NEXTCLOUD_VM', 'default-uuid'),
    'alias plus description selects our rule');
ok(!Comserv::Util::Opnsense::_our_policy_rule(
    { %$row, source_net => 'any' },
    'nextcloud VM 100 via cable modem', 'NEXTCLOUD_VM', 'default-uuid'),
    'same description with a different source is not our rule');
ok(!Comserv::Util::Opnsense::_our_policy_rule(
    { %$row, uuid => 'default-uuid', description => 'Default allow LAN to any rule' },
    'Default allow LAN to any rule', 'NEXTCLOUD_VM', 'default-uuid'),
    'default allow rule is not selectable');

{
    package LiveC;
    sub new { bless { session => $_[1] }, $_[0] }
    sub session { $_[0]{session} }
}
use Comserv::Model::AI2::LiveFacts;
my $facts = Comserv::Model::AI2::LiveFacts->new;
is($facts->context_block(LiveC->new({}), 'gateway GW_CABLE #2910 192.168.1.16'),
    '', 'facts stay empty without a staff session');
is($facts->context_block(LiveC->new({ username => 'bob', roles => ['user'] }),
    'what is gateway GW_CABLE'),
    '', 'a member prompt does not receive gateway facts');

done_testing;
