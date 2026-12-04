#!/usr/bin/env perl
# Group allow-list for Nextcloud user creation: never assign the admin group.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../local/lib/perl5";

use Comserv::Util::Logging;
{
    no warnings 'redefine';
    *Comserv::Util::Logging::log_with_details = sub { 1 };
}

eval { require Comserv::Util::NextcloudAdmin; 1 }
    or plan skip_all => "Comserv::Util::NextcloudAdmin failed to load: $@";

my ($names, $err) = Comserv::Util::NextcloudAdmin::parse_group_list('');
is($err, undef, 'empty groups parse ok');
is_deeply($names, [], 'empty groups is empty list');

($names, $err) = Comserv::Util::NextcloudAdmin::parse_group_list(' users, users, CSC-admin ');
is($err, undef, 'valid groups parse ok');
is_deeply($names, [ 'users', 'CSC-admin' ], 'trims, keeps CSC-admin, drops duplicates');

($names, $err) = Comserv::Util::NextcloudAdmin::parse_group_list('admin');
ok($err, 'plain admin group is rejected at parse');
like($err, qr/admin group cannot be assigned/, 'admin reject message');
is($names, undef, 'no names when admin is requested');

($names, $err) = Comserv::Util::NextcloudAdmin::parse_group_list('Admin');
ok($err, 'Admin (any case) is rejected at parse');

($names, $err) = Comserv::Util::NextcloudAdmin::parse_group_list('users, admin');
ok($err, 'admin mixed with allowed groups is rejected');

($names, $err) = Comserv::Util::NextcloudAdmin::parse_group_list('bad/group');
ok($err, 'invalid group characters are rejected');
like($err, qr/not valid/, 'invalid name message');

my $allowed = Comserv::Util::NextcloudAdmin::assignable_group_names(
    [ 'admin', 'Admin', 'users', 'CSC-admin', 'users', '', undef ]
);
is_deeply($allowed, [ 'users', 'CSC-admin' ], 'allow-list is existing groups minus admin');

is(Comserv::Util::NextcloudAdmin::reject_unassignable_groups([], [ 'users', 'admin' ]),
    undef, 'no requested groups is ok');
is(Comserv::Util::NextcloudAdmin::reject_unassignable_groups([ 'users', 'CSC-admin' ], [ 'users', 'admin', 'CSC-admin' ]),
    undef, 'allow-listed groups are accepted');

my $denied = Comserv::Util::NextcloudAdmin::reject_unassignable_groups([ 'admin' ], [ 'admin', 'users' ]);
ok($denied, 'admin rejected even if present on the server');
like($denied, qr/admin group cannot be assigned/, 'admin deny message');

$denied = Comserv::Util::NextcloudAdmin::reject_unassignable_groups([ 'secret' ], [ 'users', 'admin' ]);
ok($denied, 'unknown group is not on the allow-list');
like($denied, qr/cannot be assigned/, 'unknown group message');

done_testing;
