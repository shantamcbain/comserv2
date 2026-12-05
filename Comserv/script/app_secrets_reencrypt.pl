#!/usr/bin/env perl
# Re-encrypt plaintext credential rows in ency.app_secrets (todo #2856).
#
#   perl script/app_secrets_reencrypt.pl            # dry run: names, ENC or not, lengths
#   perl script/app_secrets_reencrypt.pl --apply    # production install only
#
# --apply is refused unless CATALYST_ENV or ENVIRONMENT is "production"
# (same rule as Comserv::Util::DbConfigPassword). Dev and staging share the
# production database and must not rewrite it. Uses the existing proxmox
# encryption key; never generates one. Never prints secret values.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long;
use Comserv::Util::AppSecret;

my $apply = 0;
GetOptions('apply' => \$apply) or die "usage: $0 [--apply]\n";
delete $ENV{COMSERV_ALLOW_KEYGEN};

require Comserv::Model::RemoteDB;
my $info = Comserv::Model::RemoteDB->new->get_connection_info('ency');
my $conn = ($info && $info->{config}) or die "No ency database connection available\n";
my $driver = eval { require DBD::MariaDB; 1 } ? 'MariaDB' : 'mysql';
my $host = $conn->{host} || '127.0.0.1';
$host = '127.0.0.1' if $host eq 'localhost';
require DBI;
my $dbh = DBI->connect("dbi:$driver:database=$conn->{database};host=$host;port=" . ($conn->{port} || 3306),
    $conn->{username}, $conn->{password}, { RaiseError => 1, PrintError => 0, AutoCommit => 1 })
    or die "Cannot connect to ency\n";

my $r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh, apply => $apply);
printf "%-40s %-10s %-9s %5s  %s\n", 'secret_key', 'type', 'stored', 'len', 'action';
my %changed = map { $_ => 1 } @{ $r->{changed} };
for my $row (@{ $r->{rows} }) {
    printf "%-40s %-10s %-9s %5d  %s\n", $row->{key},
        ($row->{credential} ? 'credential' : 'not secret'),
        ($row->{encrypted} ? 'ENC' : 'plaintext'), $row->{length},
        ($changed{ $row->{key} } ? 'RE-ENCRYPTED'
         : $row->{needs_reencrypt} ? ($apply ? 'pending' : 'would re-encrypt') : '-');
}
print "\nRefused: $r->{refused}\n" if $r->{refused};
print "Errors:\n  " . join("\n  ", @{ $r->{errors} }) . "\n" if @{ $r->{errors} };
print "\n", ($apply ? 'Re-encrypted ' . scalar(@{ $r->{changed} }) : 'Would re-encrypt ' . scalar(@{ $r->{pending} })),
      " row(s).\n";
exit(@{ $r->{errors} } || $r->{refused} ? 1 : 0);
