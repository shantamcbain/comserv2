#!/usr/bin/env perl
# Todo #2856: OPNsense config lives in app_secrets, key/secret encrypted,
# never in files. Fake dbh and fake HTTP only; never touches a real
# database, key file, or firewall.
use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(decode_json encode_json);
use FakeAppSecretsDbh;

my $home = tempdir(CLEANUP => 1);
$ENV{HOME} = $home;
$ENV{COMSERV_SECRETS_DIR} = "$home/secrets";
$ENV{COMSERV_KEY_DIR} = "$home/keys";
delete $ENV{COMSERV_ALLOW_KEYGEN};
$ENV{PROXMOX_ENCRYPTION_KEY} = join '', map { sprintf '%02x', int rand 256 } 1 .. 32;
mkdir "$home/secrets";
my $file = "$home/secrets/opnsense.json";
open my $fh, '>', $file or die;
print {$fh} encode_json({ host => 'file-host', port => 8443, verify_ssl => 0, key => 'FILEKEY', secret => 'FILESECRET' });
close $fh;

require_ok('Comserv::Util::Opnsense');
require_ok('Comserv::Util::OpnsenseLegacyFile');
my $O = 'Comserv::Util::Opnsense';

is_deeply($O->can('load_config')->(undef), {}, 'no DB handle -> {} (no file fallback)');
ok(!eval { $O->can('save_config')->(undef, { host => 'x' }); 1 }, 'save without DB dies');

my $dbh = FakeAppSecretsDbh->new;
my $c   = FakeAppSecretsC->new($dbh);
is_deeply(Comserv::Util::Opnsense::load_config($c), {}, 'empty table -> {} (file ignored)');

Comserv::Util::Opnsense::save_config($c, {
    host => '10.0.0.1', port => 8443, verify_ssl => 0, key => 'TESTKEY', secret => 'TESTSECRET',
}, 'tester');
is_deeply([sort keys %{ $dbh->{store} }],
    [qw(opnsense_api_key opnsense_api_secret opnsense_host opnsense_port opnsense_verify_ssl)],
    'save upserts the app_secrets keys');
is($dbh->{writes}[0][1], 'tester', 'updated_by recorded');
like($dbh->{store}{opnsense_api_key},    qr/^ENC:/, 'key stored encrypted');
like($dbh->{store}{opnsense_api_secret}, qr/^ENC:/, 'secret stored encrypted');
is($dbh->{store}{opnsense_host}, '10.0.0.1', 'host stays plaintext');
is($dbh->{store}{opnsense_port}, '8443', 'port stays plaintext');
is($dbh->{store}{opnsense_verify_ssl}, '0', 'verify_ssl stays plaintext');

my $cfg = Comserv::Util::Opnsense::load_config($c);
is($cfg->{host}, '10.0.0.1', 'host loads via $c');
is($cfg->{key}, 'TESTKEY', 'key decrypts on load');
is($cfg->{secret}, 'TESTSECRET', 'secret decrypts on load');
is(Comserv::Util::Opnsense::load_config($dbh)->{port}, 8443, 'loads from a plain dbh too');

my $ss = Comserv::Util::Opnsense::secret_status($c);
ok($ss->{all_encrypted}, 'secret_status: all encrypted');
ok(!grep({ ref $_ eq 'HASH' && grep { /TEST/ } values %$_ } values %$ss), 'secret_status has no values');

Comserv::Util::Opnsense::save_config($c, { host => '10.0.0.2', port => 8443, verify_ssl => 1, key => '', secret => '' }, 'tester');
$cfg = Comserv::Util::Opnsense::load_config($c);
is($cfg->{key}, 'TESTKEY', 'blank key does not wipe');
is($cfg->{secret}, 'TESTSECRET', 'blank secret does not wipe');
is($cfg->{host}, '10.0.0.2', 'host updated');

# legacy plaintext rows (written before this change) still load
my $d2 = FakeAppSecretsDbh->new;
$d2->{store}{opnsense_host} = 'h'; $d2->{store}{opnsense_api_key} = 'PLAINK'; $d2->{store}{opnsense_api_secret} = 'PLAINS';
is(Comserv::Util::Opnsense::load_config($d2)->{key}, 'PLAINK', 'legacy plaintext key still loads');
ok(!Comserv::Util::Opnsense::secret_status($d2)->{all_encrypted}, 'legacy plaintext flagged not encrypted');

open $fh, '<', $file or die; my $after = do { local $/; <$fh> }; close $fh;
like($after, qr/file-host/, 'secrets-dir file not rewritten by save');

# --- leftover file: import, then delete only after rotation -------------
my $d3 = FakeAppSecretsDbh->new; my $c3 = FakeAppSecretsC->new($d3);
my $L = 'Comserv::Util::OpnsenseLegacyFile';
my $s3 = $L->can('status')->($c3);
ok($s3->{exists} && $s3->{can_import} && !$s3->{can_delete}, 'fresh DB: can import, cannot delete');
ok(!$L->can('delete_file')->($c3)->{ok}, 'delete refused before import');
ok(-e $file, 'file still there');
ok($L->can('import_to_db')->($c3, 'tester')->{ok}, 'import ok');
like($d3->{store}{opnsense_api_key}, qr/^ENC:/, 'imported key encrypted');
is(Comserv::Util::Opnsense::load_config($c3)->{key}, 'FILEKEY', 'imported key decrypts');
ok(!$L->can('import_to_db')->($c3, 'tester')->{ok}, 'second import refused (no overwrite)');
$s3 = $L->can('status')->($c3);
ok($s3->{same_as_db} && !$s3->{can_delete}, 'same key as DB: delete still refused');
ok(!$L->can('delete_file')->($c3)->{ok} && -e $file, 'delete refused until rotated');
Comserv::Util::Opnsense::save_config($c3, { key => 'ROTATEDKEY', secret => 'ROTATEDSECRET' }, 'tester');
$s3 = $L->can('status')->($c3);
ok($s3->{can_delete}, 'after rotation: delete allowed');
my $other = "$home/secrets/keep_me.json"; open my $k, '>', $other or die; print {$k} '{}'; close $k;
ok($L->can('delete_file')->($c3)->{ok}, 'delete ok');
ok(!-e $file, 'opnsense.json deleted');
ok(-e $other, 'other files in the secrets dir untouched');

# --- rotation via the OPNsense API (fake HTTP) ---------------------------
{
    package FakeUA;
    sub new { my ($c, %a) = @_; bless { %a, calls => [] }, $c }
    sub request {
        my ($s, $req) = @_;
        my $auth = $req->header('Authorization');
        my $url  = $req->uri->as_string;
        push @{ $s->{calls} }, [$req->method, $url];
        my $who = $s->{auth_to_key}->($auth);
        my ($code, $body) = (401, {});
        if (defined $who && $s->{keys}{$who}) {
            if ($url =~ m{/auth/user/search_api_key$}) {
                ($code, $body) = (200, { rows => [ map { { username => 'apiuser', key => $_, id => MIME::Base64::encode_base64($_, '') } } sort keys %{ $s->{keys} } ] });
            } elsif ($url =~ m{/auth/user/add_api_key/apiuser$}) {
                $s->{keys}{NEWKEY} = 1;
                ($code, $body) = (200, { result => 'ok', hostname => 'fw', key => 'NEWKEY', secret => 'NEWSECRET' });
                ($code, $body) = (200, { result => 'failed' }) if $s->{fail_add};
                delete $s->{keys}{NEWKEY} if $s->{fail_add};
            } elsif ($url =~ m{/auth/user/del_api_key/(.+)$}) {
                require URI::Escape;
                my $key = MIME::Base64::decode_base64(URI::Escape::uri_unescape($1));
                ($code, $body) = delete $s->{keys}{$key} ? (200, { result => 'deleted' }) : (200, { result => 'not found' });
            } else { ($code, $body) = (200, {}) }
        }
        return HTTP::Response->new($code, 'X', [], JSON::MaybeXS::encode_json($body));
    }
}
require HTTP::Response; require MIME::Base64;
my %auth = map { ('Basic ' . MIME::Base64::encode_base64("$_->[0]:$_->[1]", '')) => $_->[0] }
           (['OLDKEY','OLDSECRET'], ['NEWKEY','NEWSECRET']);
my $mk = sub {
    my %o = @_;
    my $ua = FakeUA->new(keys => { OLDKEY => 1 }, auth_to_key => sub { $auth{ $_[0] } }, %o);
    my $api = Comserv::Util::Opnsense->new({ host => 'fw', port => 8443, key => 'OLDKEY', secret => 'OLDSECRET' });
    $api->{ua} = $ua; $api->{base_verified} = 1;
    return ($api, $ua);
};

my ($api, $ua) = $mk->();
ok(!$api->rotate_api_key->{ok}, 'rotate without a save step is refused');
is(scalar(grep { $_->[0] eq 'POST' } @{ $ua->{calls} }), 0, 'and makes no POST');

my $d4 = FakeAppSecretsDbh->new; my $c4 = FakeAppSecretsC->new($d4);
Comserv::Util::Opnsense::save_config($c4, { host => 'fw', key => 'OLDKEY', secret => 'OLDSECRET' }, 't');
($api, $ua) = $mk->();
my $r = $api->rotate_api_key(save => sub { Comserv::Util::Opnsense::save_config($c4, $_[0], 't') });
ok($r->{ok} && $r->{old_deleted}, 'rotate ok and old key deleted');
is_deeply([sort keys %{ $ua->{keys} }], ['NEWKEY'], 'only the new key remains in OPNsense');
is(Comserv::Util::Opnsense::load_config($c4)->{key}, 'NEWKEY', 'new key saved');
like($d4->{store}{opnsense_api_key}, qr/^ENC:/, 'new key encrypted in DB');
unlike(encode_json($r), qr/NEWKEY|NEWSECRET|OLDSECRET/, 'result carries no key or secret');
my @order = map { $_->[1] =~ m{/auth/user/(\w+)} ? $1 : () } @{ $ua->{calls} };
is_deeply(\@order, [qw(search_api_key add_api_key search_api_key del_api_key)], 'create, verify, then delete old');

($api, $ua) = $mk->();
$r = $api->rotate_api_key(save => sub { die "db down\n" });
ok(!$r->{ok} && $r->{stage} eq 'save', 'save failure stops rotation');
ok($r->{new_key_removed}, 'new key deleted again on save failure');
is_deeply([sort keys %{ $ua->{keys} }], ['OLDKEY'], 'old key untouched on save failure');

($api, $ua) = $mk->(fail_add => 1);
my $saved = 0;
$r = $api->rotate_api_key(save => sub { $saved++ });
ok(!$r->{ok} && $r->{stage} eq 'create' && !$saved, 'create failure: nothing saved');

($api, $ua) = $mk->();
$api->{key} = 'UNKNOWNKEY'; $api->{auth} = 'Basic ' . MIME::Base64::encode_base64('OLDKEY:OLDSECRET', '');
$r = $api->rotate_api_key(save => sub { $saved++ });
ok(!$r->{ok} && $r->{stage} eq 'find', 'stored key not found in OPNsense: no change');

# --- repo hygiene --------------------------------------------------------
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
my $tt = do { local $/; open my $s, '<', "$root/root/admin/infrastructure/opnsense.tt" or die; <$s> };
unlike($tt, qr/opnsense_config\.(key|secret)/, 'template never renders the key or secret');

# --- host change must not keep a stored key (todo #2934) -------------
my $H = \&Comserv::Util::Opnsense::host_change_needs_reentry;
ok(!$H->({ host => '10.0.0.1' }, { host => '10.0.0.1', key => '', secret => '' }),
   'same host, blank key: keeping the stored key is allowed');
ok($H->({ host => '10.0.0.1' }, { host => '10.0.0.2', key => '', secret => '' }),
   'host change, blank key and secret: refuse');
ok($H->({ host => '10.0.0.1' }, { host => '10.0.0.2', key => 'NEWKEY', secret => '' }),
   'host change, blank secret: refuse');
ok($H->({ host => '10.0.0.1' }, { host => '10.0.0.2', key => '', secret => 'NEWSECRET' }),
   'host change, blank key: refuse');
ok(!$H->({ host => '10.0.0.1' }, { host => '10.0.0.2', key => 'NEWKEY', secret => 'NEWSECRET' }),
   'host change with key and secret re-entered: allowed');
ok(!$H->({ host => '' }, { host => '10.0.0.2', key => '', secret => '' }),
   'first save, no stored host: not a host change');
ok(!$H->({ host => ' 10.0.0.1 ' }, { host => '10.0.0.1', key => '', secret => '' }),
   'trimmed same host is not a change');

my $infra = do { local $/; open my $ih, '<', "$root/lib/Comserv/Controller/Admin/Infrastructure.pm" or die; <$ih> };
ok($infra =~ /sub opnsense_save_config.*?return unless \$self->_opn_key_post_ok\(\$c\)/s,
   'save uses the same CSRF/admin POST check as rotate');
ok($infra =~ /host_change_needs_reentry/, 'save refuses a host change with a blank key');
my ($save_form) = $tt =~ m{<form method="POST" action="\[% c\.uri_for\('/admin/infrastructure/opnsense/save'\) %\]"[^>]*>(.*?)</form>}s;
ok($save_form && $save_form =~ /name="csrf"/, 'save form includes the csrf token');
ok($save_form && $save_form =~ /opnsense_is_admin/, 'save button is admin-only');

done_testing;
