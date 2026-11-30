#!/usr/bin/env perl
# Todo #2856: OPNsense config lives in app_secrets, not files. Uses a mocked
# DBI handle only; never touches a real database.
use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(decode_json);

{
    package FakeSth;
    sub new { my ($c, %a) = @_; bless {%a, rows => []}, $c }
    sub execute {
        my ($s, @b) = @_;
        my $db = $s->{db};
        if ($s->{sql} =~ /^\s*SELECT/i) {
            my %want = map { $_ => 1 } @b;
            $s->{rows} = [ map { [$_, $db->{store}{$_}] } grep { $want{$_} } sort keys %{ $db->{store} } ];
        } else {
            my ($k, $v, $d, $who) = @b;
            $db->{store}{$k} = $v;
            push @{ $db->{writes} }, [$k, $who];
        }
        1;
    }
    sub fetchrow_array { my $s = shift; my $r = shift @{ $s->{rows} } or return; @$r }
    package FakeDbh;
    sub new { bless { store => {}, writes => [] }, shift }
    sub prepare { my ($s, $sql) = @_; FakeSth->new(sql => $sql, db => $s) }
    sub do { 1 }
    package FakeModel;
    sub new { my ($c, $dbh) = @_; bless { dbh => $dbh }, $c }
    sub storage { $_[0] }
    sub dbh { $_[0]{dbh} }
    package FakeC;
    sub new { my ($c, $dbh) = @_; bless { m => FakeModel->new($dbh) }, $c }
    sub model { $_[1] eq 'DBEncy' ? $_[0]{m} : undef }
}

my $home = tempdir(CLEANUP => 1);
local $ENV{HOME} = $home;
local $ENV{COMSERV_SECRETS_DIR} = "$home/secrets";
mkdir "$home/secrets";
open my $fh, '>', "$home/secrets/opnsense.json" or die;
print {$fh} '{"host":"file-host","key":"FILEKEY","secret":"FILESECRET"}';
close $fh;

require_ok('Comserv::Util::Opnsense');
my $O = 'Comserv::Util::Opnsense';

is_deeply($O->can('load_config')->(undef), {}, 'no DB handle -> {} (no file fallback)');
ok(!eval { $O->can('save_config')->(undef, { host => 'x' }); 1 }, 'save without DB dies');

my $dbh = FakeDbh->new;
my $c   = FakeC->new($dbh);
is_deeply(Comserv::Util::Opnsense::load_config($c), {}, 'empty table -> {} (file ignored)');

Comserv::Util::Opnsense::save_config($c, {
    host => '10.0.0.1', port => 8443, verify_ssl => 0, key => 'TESTKEY', secret => 'TESTSECRET',
}, 'tester');
is_deeply([sort keys %{ $dbh->{store} }],
    [qw(opnsense_api_key opnsense_api_secret opnsense_host opnsense_port opnsense_verify_ssl)],
    'save upserts the app_secrets keys');
is($dbh->{writes}[0][1], 'tester', 'updated_by recorded');

my $cfg = Comserv::Util::Opnsense::load_config($c);
is($cfg->{host}, '10.0.0.1', 'host loads via $c');
is($cfg->{key}, 'TESTKEY', 'key loads');
is($cfg->{secret}, 'TESTSECRET', 'secret loads');
is(Comserv::Util::Opnsense::load_config($dbh)->{port}, 8443, 'loads from a plain dbh too');

Comserv::Util::Opnsense::save_config($c, { host => '10.0.0.2', port => 8443, verify_ssl => 1, key => '', secret => '' }, 'tester');
$cfg = Comserv::Util::Opnsense::load_config($c);
is($cfg->{key}, 'TESTKEY', 'blank key does not wipe');
is($cfg->{secret}, 'TESTSECRET', 'blank secret does not wipe');
is($cfg->{host}, '10.0.0.2', 'host updated');

open $fh, '<', "$home/secrets/opnsense.json" or die; my $after = do { local $/; <$fh> }; close $fh;
like($after, qr/file-host/, 'secrets-dir file not rewritten');
my $root = "$FindBin::Bin/..";
ok(!-e "$root/config/infrastructure/opnsense.json" || !`git -C $root ls-files config/infrastructure/opnsense.json`,
   'repo opnsense.json not tracked');

my $ex = decode_json(do { local $/; open my $e, '<', "$root/config/infrastructure/opnsense.json.example" or die; <$e> });
is($ex->{key} // '', '', 'example key empty');
is($ex->{secret} // '', '', 'example secret empty');

for my $f (qw(lib/Comserv/Util/Opnsense.pm lib/Comserv/Controller/Admin/Infrastructure.pm
              lib/Comserv/Controller/Proxmox.pm lib/Comserv/Util/GatewayOrchestrator.pm)) {
    my $src = do { local $/; open my $s, '<', "$root/$f" or die "$f: $!"; <$s> };
    unlike($src, qr{secrets/opnsense\.json|infrastructure/opnsense\.json(?!\.example)|secrets_path\(}, "$f has no file path for OPNsense config");
}
done_testing;
