package Comserv::Util::AppSecret;

# One read/write path for the ency app_secrets table (todo #2856).
#
# Credentials are stored as ENC:... using Comserv::Util::Encryption with the
# existing 'proxmox' key (~/.comserv/keys/.proxmox_encryption_key or
# $COMSERV_KEY_DIR), the same ciphertext ZeroTierCredentials and
# ProxmoxCredentials already write. No new namespace, no key generation.
# Rows that are not secrets (host names, ports, flags, ids, the ZeroTier undo
# snapshot, Proxmox server records without the token) stay plaintext.
# Any row name not on the non-secret list is treated as a credential.
#
# Reads accept legacy plaintext credentials and return them as-is so nothing
# breaks before re-encryption; those rows show up in reencrypt_plaintext().
# Never log or return secret values from the metadata functions.

use strict;
use warnings;
use Comserv::Util::Encryption;
use Comserv::Util::Logging;

my $NS = 'proxmox';

my %PLAIN = map { $_ => 1 } qw(
    opnsense_host opnsense_port opnsense_verify_ssl
    zerotier_network_id zerotier_undo
    cloudflare_email
);
my @PLAIN_PREFIX = ('proxmox_server:');

sub namespace { $NS }

sub is_credential {
    my ($key) = @_;
    return 1 unless defined $key && length $key;
    return 0 if $PLAIN{$key};
    for my $p (@PLAIN_PREFIX) { return 0 if index($key, $p) == 0 }
    return 1;
}

sub is_encrypted { my ($v) = @_; return (defined $v && $v =~ /^ENC:/) ? 1 : 0 }

sub encrypt_value {
    my ($plain) = @_;
    die "Refusing to encrypt an empty value\n" unless defined $plain && length $plain;
    my $enc = Comserv::Util::Encryption->encrypt("$plain", $NS);
    die "Encryption failed; value not stored\n" unless defined $enc && $enc =~ /^ENC:/;
    return $enc;
}

# ENC: -> plaintext (undef if it will not decrypt). Legacy plaintext -> as-is.
sub decrypt_value {
    my ($stored) = @_;
    return undef unless defined $stored && length $stored;
    return $stored unless $stored =~ /^ENC:/;
    my $plain = eval { Comserv::Util::Encryption->decrypt($stored, $NS) };
    return (defined $plain && length $plain) ? $plain : undef;
}

# Accepts a DBI handle or a Catalyst $c (model DBEncy). undef when unavailable.
sub dbh_from {
    my ($h) = @_;
    return undef unless $h;
    require Scalar::Util;
    return undef unless Scalar::Util::blessed($h);
    return $h if $h->can('prepare') && $h->can('do');
    if ($h->can('model')) {
        my $m = eval { $h->model('DBEncy') } or return undef;
        my $dbh = eval { $m->storage->dbh } || eval { $m->schema->storage->dbh };
        return $dbh;
    }
    return undef;
}

# Returns { key => plaintext } for the rows that exist. Dies on DB errors.
sub get_many {
    my ($h, @keys) = @_;
    my $dbh = dbh_from($h) or die "No database handle for app_secrets\n";
    return {} unless @keys;
    my $ph  = join ',', ('?') x @keys;
    my $sth = $dbh->prepare("SELECT secret_key, secret_value FROM app_secrets WHERE secret_key IN ($ph)");
    $sth->execute(@keys);
    my %out;
    while (my ($k, $v) = $sth->fetchrow_array) {
        next unless defined $k;
        if (is_credential($k)) {
            my $p = decrypt_value($v);
            if (!defined $p && defined $v && length $v) {
                Comserv::Util::Logging->instance->log_with_details(undef, 'error', __FILE__, __LINE__,
                    'get_many', "app_secrets row $k is encrypted but did not decrypt");
                next;
            }
            $out{$k} = $p if defined $p;
        } else {
            $out{$k} = $v;
        }
    }
    return \%out;
}

sub get {
    my ($h, $key) = @_;
    return get_many($h, $key)->{$key};
}

# Upsert one row. Credentials are always written as ENC:. Blank credentials
# are refused (callers skip them so a blank form field never wipes a secret).
sub set {
    my ($h, $key, $value, %o) = @_;
    my $dbh = dbh_from($h) or die "No database handle for app_secrets; $key not saved\n";
    die "No secret_key given\n" unless defined $key && $key =~ /^[A-Za-z0-9_.:-]{1,100}$/;
    $value = '' unless defined $value;
    my $stored;
    if (is_credential($key)) {
        die "Blank credential for $key not saved\n" unless length $value;
        $stored = encrypt_value($value);
    } else {
        $stored = "$value";
    }
    my $who = (defined $o{by} && $o{by} =~ /^[A-Za-z0-9_.@-]{1,80}$/) ? $o{by} : 'admin';
    my $sth = $dbh->prepare(
        'INSERT INTO app_secrets (secret_key, secret_value, description, updated_by)
         VALUES (?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE secret_value = VALUES(secret_value),
                                 description = VALUES(description),
                                 updated_by = VALUES(updated_by)'
    );
    $sth->execute($key, $stored, (defined $o{description} ? $o{description} : ''), $who);
    return 1;
}

# Metadata only: never selects secret_value itself.
sub status {
    my ($h, @keys) = @_;
    my $dbh = dbh_from($h) or die "No database handle for app_secrets\n";
    my $sql = "SELECT secret_key, (secret_value LIKE 'ENC:%') AS is_enc, LENGTH(secret_value) AS len, updated_at, updated_by FROM app_secrets";
    my @bind;
    if (@keys) {
        $sql .= ' WHERE secret_key IN (' . join(',', ('?') x @keys) . ')';
        @bind = @keys;
    }
    $sql .= ' ORDER BY secret_key';
    my $sth = $dbh->prepare($sql);
    $sth->execute(@bind);
    my @rows;
    while (my ($k, $enc, $len, $at, $by) = $sth->fetchrow_array) {
        my $cred = is_credential($k);
        push @rows, {
            key        => $k,
            credential => $cred,
            encrypted  => $enc ? 1 : 0,
            length     => $len || 0,
            updated_at => $at,
            updated_by => $by,
            needs_reencrypt => ($cred && !$enc && $len) ? 1 : 0,
        };
    }
    return \@rows;
}

# Same rule as Comserv::Util::DbConfigPassword::live_alter_allowed: only an
# install marked production may rewrite live rows. Dev/staging share the
# production database, so they must never rewrite it.
sub production_allowed {
    my (%o) = @_;
    my $e = exists $o{env} ? $o{env} : ($ENV{CATALYST_ENV} // $ENV{ENVIRONMENT} // '');
    return (defined $e && $e =~ /^production$/i) ? 1 : 0;
}

# Re-encrypt plaintext credential rows in place. Dry-run by default.
#   reencrypt_plaintext($dbh)                 -> report only
#   reencrypt_plaintext($dbh, apply => 1)     -> production only
# The UPDATE is compare-and-swap on the old value so a concurrent save wins.
# Each new ciphertext is decrypted and compared before it is written.
# Report rows carry names, flags and lengths; never values.
sub reencrypt_plaintext {
    my ($h, %o) = @_;
    my $dbh   = dbh_from($h) or die "No database handle for app_secrets\n";
    my $apply = $o{apply} ? 1 : 0;
    my $rows  = status($dbh);
    my @todo  = grep { $_->{needs_reencrypt} } @$rows;
    my %report = (
        apply   => $apply,
        rows    => $rows,
        pending => [ map { $_->{key} } @todo ],
        changed => [],
        skipped => [],
        errors  => [],
    );
    return \%report unless $apply;
    unless (production_allowed(exists $o{env} ? (env => $o{env}) : ())) {
        $report{refused} = 'Not a production install (CATALYST_ENV or ENVIRONMENT must be "production"). Dry-run only.';
        return \%report;
    }
    my $who = (defined $o{by} && $o{by} =~ /^[A-Za-z0-9_.@-]{1,80}$/) ? $o{by} : 'app_secrets_reencrypt';
    my $sel = $dbh->prepare('SELECT secret_value FROM app_secrets WHERE secret_key = ?');
    my $upd = $dbh->prepare('UPDATE app_secrets SET secret_value = ?, updated_by = ? WHERE secret_key = ? AND secret_value = ?');
    for my $r (@todo) {
        my $k = $r->{key};
        my $ok = eval {
            $sel->execute($k);
            my ($v) = $sel->fetchrow_array;
            $sel->finish if $sel->can('finish');
            if (!defined $v || !length $v || $v =~ /^ENC:/) {
                push @{ $report{skipped} }, $k;
                return 1;
            }
            my $enc = encrypt_value($v);
            my $back = decrypt_value($enc);
            die "round-trip check failed\n" unless defined $back && $back eq $v;
            my $n = $upd->execute($enc, $who, $k, $v);
            if ($n && $n > 0) { push @{ $report{changed} }, $k }
            else              { push @{ $report{skipped} }, $k }
            1;
        };
        unless ($ok) {
            # DBI errors can echo bound values; report only our own messages.
            my $err = "$@";
            $err = ($err =~ /^(round-trip check failed|Encryption failed[^\n]*|Refusing[^\n]*)/) ? $1 : 'database error';
            push @{ $report{errors} }, "$k: $err";
        }
    }
    return \%report;
}

1;
