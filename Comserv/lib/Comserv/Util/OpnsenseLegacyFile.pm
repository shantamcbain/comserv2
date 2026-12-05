package Comserv::Util::OpnsenseLegacyFile;

# The one leftover OPNsense credential file from before todo #2856
# (~/.comserv/secrets/opnsense.json, or $COMSERV_SECRETS_DIR/opnsense.json).
# The app never loads its config from this file. It exists only so an admin
# can (1) import it once into app_secrets, encrypted, and (3) delete it after
# the key has been rotated. Each step is an explicit admin action; nothing
# here runs on page load or as a side effect of Save. Only this one file is
# ever deleted. Nothing returned here contains a key or secret.

use strict;
use warnings;
use File::Spec;
use JSON::MaybeXS qw(decode_json);
use Comserv::Util::Opnsense;
use Comserv::Util::AppSecret;

sub path {
    my $dir = $ENV{COMSERV_SECRETS_DIR}
           || File::Spec->catdir($ENV{HOME} || '/root', '.comserv', 'secrets');
    return File::Spec->catfile($dir, 'opnsense.json');
}

sub _read {
    my $p = path();
    return undef unless -f $p && !-l $p;
    open my $fh, '<', $p or return undef;
    my $raw = do { local $/; <$fh> };
    close $fh;
    my $j = eval { decode_json($raw) };
    return ref $j eq 'HASH' ? $j : undef;
}

# { exists, readable_json, has_key, db_encrypted, same_as_db, can_import, can_delete, reason }
sub status {
    my ($h) = @_;
    my $p = path();
    my %s = (path => $p, exists => (-e $p ? 1 : 0));
    my $sec = Comserv::Util::Opnsense::secret_status($h);
    $s{db_encrypted} = $sec->{all_encrypted} ? 1 : 0;
    $s{db_has_key}   = ($sec->{key} && $sec->{key}{present}) ? 1 : 0;
    return \%s unless $s{exists};
    $s{mode} = sprintf('%04o', (stat $p)[2] & 07777);
    my $f = _read();
    $s{readable_json} = $f ? 1 : 0;
    $s{has_key} = ($f && defined $f->{key} && length $f->{key} && defined $f->{secret} && length $f->{secret}) ? 1 : 0;
    my $db = Comserv::Util::Opnsense::load_config($h);
    $s{same_as_db} = ($s{has_key} && defined $db->{key} && $db->{key} eq $f->{key}) ? 1 : 0;
    $s{can_import} = ($s{has_key} && !$s{db_has_key}) ? 1 : 0;
    # Delete only once the DB holds an encrypted key that is NOT the one in
    # the file, i.e. the leaked key was rotated and the new one is stored.
    $s{can_delete} = ($s{db_encrypted} && defined $db->{key} && length $db->{key}
                      && defined $db->{secret} && length $db->{secret} && !$s{same_as_db}) ? 1 : 0;
    $s{reason} = $s{can_delete} ? 'The database holds a different, encrypted key. The file is no longer needed.'
               : !$s{db_has_key} ? 'Import the file into the database first.'
               : $s{same_as_db}  ? 'The database still holds the same key as this file. Rotate the key first.'
               :                   'The database key is not encrypted yet. Save it again first.';
    return \%s;
}

# Copy host/port/verify_ssl/key/secret from the file into app_secrets
# (key and secret encrypted). Refuses to overwrite a key already in the DB.
sub import_to_db {
    my ($h, $who) = @_;
    my $f = _read() or return { ok => 0, error => 'No readable leftover opnsense.json file.' };
    my $db = Comserv::Util::Opnsense::load_config($h);
    return { ok => 0, error => 'The database already holds an OPNsense key. Nothing was imported.' }
        if defined $db->{key} && length $db->{key};
    return { ok => 0, error => 'The file has no key or secret.' }
        unless defined $f->{key} && length $f->{key} && defined $f->{secret} && length $f->{secret};
    my %cfg = map { ($_ => $f->{$_}) } grep { defined $f->{$_} } qw(host port verify_ssl key secret);
    $cfg{verify_ssl} = $cfg{verify_ssl} ? 1 : 0 if exists $cfg{verify_ssl};
    my $ok = eval { Comserv::Util::Opnsense::save_config($h, \%cfg, $who); 1 };
    return { ok => 0, error => 'Import failed (database or encryption error). Nothing was deleted.' } unless $ok;
    my $sec = Comserv::Util::Opnsense::secret_status($h);
    return { ok => 0, error => 'Import wrote rows but they are not encrypted.' } unless $sec->{all_encrypted};
    return { ok => 1 };
}

sub delete_file {
    my ($h) = @_;
    my $s = status($h);
    return { ok => 0, error => 'There is no leftover file.' } unless $s->{exists};
    return { ok => 0, error => "Not deleted: $s->{reason}" } unless $s->{can_delete};
    my $p = path();
    return { ok => 0, error => 'Not deleted: the path is a symlink.' } if -l $p;
    unlink $p or return { ok => 0, error => 'Delete failed: ' . ($! || 'unknown error') };
    return { ok => 1, path => $p };
}

1;
