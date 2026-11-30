#!/usr/bin/env perl
# Todo #2856: OPNsense API key/secret must load from and save to the shared
# secrets dir ($COMSERV_SECRETS_DIR or ~/.comserv/secrets), never the repo tree.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::MaybeXS qw(encode_json decode_json);

use_ok('Comserv::Util::Opnsense');

my $app_root = File::Spec->catdir($FindBin::Bin, '..');
my $repo_cfg = File::Spec->catfile($app_root, 'config', 'infrastructure', 'opnsense.json');
my $example  = "$repo_cfg.example";

sub slurp { my ($p) = @_; open my $fh, '<', $p or die "$p: $!"; local $/; <$fh> }
sub spit  { my ($p, $s) = @_; open my $fh, '>', $p or die "$p: $!"; print {$fh} $s; close $fh }

# --- secrets dir resolution (mirrors CloudflareManager) ---
{
    my $home = tempdir(CLEANUP => 1);
    local $ENV{HOME} = $home;
    local $ENV{COMSERV_SECRETS_DIR};
    delete $ENV{COMSERV_SECRETS_DIR};
    is(Comserv::Util::Opnsense::secrets_path(),
       File::Spec->catfile($home, '.comserv', 'secrets', 'opnsense.json'),
       'defaults to ~/.comserv/secrets/opnsense.json');
    my $sd = tempdir(CLEANUP => 1);
    $ENV{COMSERV_SECRETS_DIR} = $sd;
    is(Comserv::Util::Opnsense::secrets_path(), File::Spec->catfile($sd, 'opnsense.json'),
       'COMSERV_SECRETS_DIR wins over HOME');
}

# --- load prefers secrets file; ignores a repo-tree file with a fake key ---
{
    my $sd   = tempdir(CLEANUP => 1);
    my $fake = tempdir(CLEANUP => 1);   # stand-in for a repo tree
    local $ENV{COMSERV_SECRETS_DIR} = $sd;
    spit(File::Spec->catfile($fake, 'opnsense.json'),
         encode_json({ host => 'repo.example', key => 'REPO_FAKE_KEY', secret => 'REPO_FAKE_SECRET' }));
    spit(File::Spec->catfile($sd, 'opnsense.json'),
         encode_json({ host => 'fw.test', port => 8443, key => 'test-key', secret => 'test-secret' }));
    my $cfg = Comserv::Util::Opnsense::load_config();
    is($cfg->{host}, 'fw.test', 'host from secrets file');
    is($cfg->{key},  'test-key', 'key from secrets file, not repo tree');

    unlink File::Spec->catfile($sd, 'opnsense.json');
    is_deeply(Comserv::Util::Opnsense::load_config(), {}, 'no secrets file -> {} (no repo fallback)');
}

# --- save writes secrets path, mode 600, never the repo path ---
{
    my $base = tempdir(CLEANUP => 1);
    my $sd   = File::Spec->catdir($base, 'secrets');   # does not exist yet
    local $ENV{COMSERV_SECRETS_DIR} = $sd;
    my $repo_before = -e $repo_cfg ? slurp($repo_cfg) : undef;
    my $path = Comserv::Util::Opnsense::save_config({ host => 'fw.test', key => 'k-test', secret => 's-test' });
    is($path, File::Spec->catfile($sd, 'opnsense.json'), 'save returns secrets path');
    ok(-f $path, 'secrets file written');
    is(sprintf('%04o', (stat $path)[2] & 07777), '0600', 'secrets file is mode 600');
    is(sprintf('%04o', (stat $sd)[2] & 07777),   '0700', 'secrets dir created 700');
    is(decode_json(slurp($path))->{key}, 'k-test', 'round-trips');
    my $repo_after = -e $repo_cfg ? slurp($repo_cfg) : undef;
    is($repo_after, $repo_before, 'repo config/infrastructure/opnsense.json untouched');
}

# --- callers no longer read/write the repo path ---
for my $rel (qw(lib/Comserv/Controller/Admin/Infrastructure.pm
                lib/Comserv/Controller/Proxmox.pm
                lib/Comserv/Util/GatewayOrchestrator.pm)) {
    my $src = slurp(File::Spec->catfile($app_root, $rel));
    unlike($src, qr{config/infrastructure/opnsense\.json}, "$rel does not reference repo opnsense.json");
    like($src, qr{Opnsense::(load|save)_config|Opnsense::secrets_path}, "$rel uses the secrets helper");
}
like(slurp(File::Spec->catfile($app_root, 'lib/Comserv/Controller/Admin/Infrastructure.pm')),
     qr{sub _save_opnsense_config.*?Opnsense::save_config}s, 'admin Save uses save_config');

# --- example carries placeholders only ---
ok(-f $example, 'opnsense.json.example exists');
my $ex = decode_json(slurp($example));
for my $f (qw(key secret)) {
    ok(length($ex->{$f} // '') < 20, "example $f is blank/placeholder, not a real-length literal");
}
ok(!-e $repo_cfg || !(decode_json(slurp($repo_cfg))->{key} // '') =~ /^.{40,}$/,
   'no real-length key in a repo-tree opnsense.json');

done_testing;
