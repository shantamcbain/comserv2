#!/usr/bin/env perl
# Todo #2856: every credential in app_secrets is encrypted. Fake dbh only;
# a throwaway test key in env; never touches a real database or key file.
use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use FakeAppSecretsDbh;

my $home = tempdir(CLEANUP => 1);
$ENV{HOME} = $home;
$ENV{COMSERV_KEY_DIR} = "$home/keys";      # empty: the env key below is used
delete $ENV{COMSERV_ALLOW_KEYGEN};
$ENV{PROXMOX_ENCRYPTION_KEY} = join '', map { sprintf '%02x', int rand 256 } 1 .. 32;
delete @ENV{qw(CATALYST_ENV ENVIRONMENT)};

use_ok('Comserv::Util::AppSecret');
my $A = 'Comserv::Util::AppSecret';

# classification
ok( $A->can('is_credential')->($_), "$_ is a credential")
    for qw(cloudflare_api_token cloudflare_api_key opnsense_api_key opnsense_api_secret
           zerotier_api_token proxmox_token:X inventory_apk_keystore_password something_new);
ok(!$A->can('is_credential')->($_), "$_ is not a secret")
    for qw(opnsense_host opnsense_port opnsense_verify_ssl zerotier_network_id zerotier_undo
           cloudflare_email proxmox_server:Proxmox710);
is($A->can('namespace')->(), 'proxmox', 'reuses the proxmox key namespace');

my $dbh = FakeAppSecretsDbh->new;
my $c   = FakeAppSecretsC->new($dbh);

# encrypt on save, decrypt on load
Comserv::Util::AppSecret::set($c, 'cloudflare_api_token', 'fake value one', by => 'tester');
like($dbh->{store}{cloudflare_api_token}, qr/^ENC:/, 'credential save produces ENC:');
unlike($dbh->{store}{cloudflare_api_token}, qr/fake value one/, 'plaintext not stored');
is(Comserv::Util::AppSecret::get($c, 'cloudflare_api_token'), 'fake value one', 'load decrypts');

# non-secrets stay plaintext
Comserv::Util::AppSecret::set($dbh, 'cloudflare_email', 'a@example.com');
is($dbh->{store}{cloudflare_email}, 'a@example.com', 'non-secret stored plaintext');
is(Comserv::Util::AppSecret::get($dbh, 'cloudflare_email'), 'a@example.com', 'non-secret loads');

# blank credential refused
ok(!eval { Comserv::Util::AppSecret::set($dbh, 'cloudflare_api_token', ''); 1 }, 'blank credential refused');
is(Comserv::Util::AppSecret::get($dbh, 'cloudflare_api_token'), 'fake value one', 'blank did not wipe');

# legacy plaintext still loads
$dbh->{store}{legacy_token} = 'old-plain';
is(Comserv::Util::AppSecret::get($dbh, 'legacy_token'), 'old-plain', 'legacy plaintext credential still loads');

# undecryptable ENC returns nothing (not the ciphertext)
$dbh->{store}{broken_token} = 'ENC:bm90LXJlYWwtY2lwaGVydGV4dA==';
ok(!defined Comserv::Util::AppSecret::get($dbh, 'broken_token'), 'undecryptable ENC row is not returned');
delete $dbh->{store}{broken_token};

# status is metadata only
my $st = Comserv::Util::AppSecret::status($dbh);
my %by = map { $_->{key} => $_ } @$st;
ok($by{legacy_token}{needs_reencrypt}, 'status flags legacy plaintext credential');
ok(!$by{cloudflare_email}{needs_reencrypt}, 'status does not flag non-secret');
ok(!grep({ exists $_->{value} || exists $_->{secret_value} } @$st), 'status rows carry no values');
my @st_sql = grep { /LIKE 'ENC:%'/ } @{ $dbh->{sql} };
ok(@st_sql && !grep({ /,\s*secret_value\s*(,|FROM)/i } @st_sql), 'status SQL selects flags/lengths only');

# re-encrypt: dry run
my $before = $dbh->{store}{legacy_token};
my $r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh);
is_deeply($r->{pending}, ['legacy_token'], 'dry run lists the plaintext credential');
is($dbh->{store}{legacy_token}, $before, 'dry run changes nothing');

# re-encrypt: apply refused outside production
$r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh, apply => 1, env => 'development');
ok($r->{refused}, 'apply refused on development');
is($dbh->{store}{legacy_token}, $before, 'refused apply changes nothing');
$r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh, apply => 1, env => 'staging');
ok($r->{refused}, 'apply refused on staging');
{
    local $ENV{CATALYST_ENV} = 'development';
    $r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh, apply => 1);
    ok($r->{refused}, 'apply refused when CATALYST_ENV=development');
}

# re-encrypt: production
$r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh, apply => 1, env => 'production', by => 'tester');
is_deeply($r->{changed}, ['legacy_token'], 'production apply re-encrypts the plaintext row');
like($dbh->{store}{legacy_token}, qr/^ENC:/, 'row is now ENC:');
is(Comserv::Util::AppSecret::get($dbh, 'legacy_token'), 'old-plain', 'and still decrypts to the same value');
is($dbh->{store}{cloudflare_email}, 'a@example.com', 'non-secret untouched');
ok(!@{ $r->{errors} }, 'no errors');
my $enc_tok = $dbh->{store}{cloudflare_api_token};
$r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh, apply => 1, env => 'production');
is_deeply($r->{changed}, [], 'second run is a no-op (idempotent)');
is($dbh->{store}{cloudflare_api_token}, $enc_tok, 'already-encrypted row not rewritten');

# compare-and-swap: a concurrent change wins
$dbh->{store}{race_token} = 'v1';
{
    no warnings 'redefine';
    my $orig = \&Comserv::Util::AppSecret::encrypt_value;
    local *Comserv::Util::AppSecret::encrypt_value = sub { $dbh->{store}{race_token} = 'v2-new'; $orig->(@_) };
    $r = Comserv::Util::AppSecret::reencrypt_plaintext($dbh, apply => 1, env => 'production');
}
is($dbh->{store}{race_token}, 'v2-new', 'concurrent save is not overwritten');

# no key -> refuses (does not invent one)
{
    local $ENV{PROXMOX_ENCRYPTION_KEY};
    delete $ENV{PROXMOX_ENCRYPTION_KEY};
    ok(!eval { Comserv::Util::AppSecret::set($dbh, 'nokey_token', 'x'); 1 }, 'no key: save refused');
    ok(!exists $dbh->{store}{nokey_token}, 'no key: nothing written');
    ok(!-e "$home/keys/.proxmox_encryption_key", 'no key file generated');
}

# callers use the helper
my $root = "$FindBin::Bin/..";
for my $f (qw(lib/Comserv/Util/CloudflareManager.pm lib/Comserv/Controller/Admin/SiteProvisioning.pm
              lib/Comserv/Util/Opnsense.pm)) {
    my $src = do { local $/; open my $s, '<', "$root/$f" or die "$f: $!"; <$s> };
    like($src, qr/Comserv::Util::AppSecret::/, "$f reads/writes via AppSecret");
}
my $sp = do { local $/; open my $s, '<', "$root/lib/Comserv/Controller/Admin/SiteProvisioning.pm" or die; <$s> };
unlike($sp, qr/resultset\('AppSecret'\)/, 'SiteProvisioning no longer writes raw rows via DBIC');

done_testing;
