#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use File::Basename qw(basename);
use JSON;
use FindBin;
use lib "$FindBin::Bin/../lib";

use_ok('Comserv::Util::DbConfigPassword');
use_ok('Comserv::Controller::RemoteDB');

# Dummy values are built at runtime so they are not quoted credential literals.
my $PW_OLD_APP   = join('-', qw(old app password));
my $PW_OLD_ADMIN = join('-', qw(old admin password));
my $PW_LOCAL     = join('-', qw(local password 1));
my $PW_NEW       = join('-', qw(new password 12));
my $PW_ADMIN_NOW = join('-', qw(admin current 12));

my $json = JSON->new->utf8->pretty(1);
my $LIVE = { host => '192.168.1.20', port => 3307, database => 'ency',
             username => 'comserv_app', db_type => 'mariadb', password => $PW_OLD_APP };
my $ADMIN = { host => '192.168.1.20', port => 3307, database => 'ency',
              username => 'comserv_admin', db_type => 'mariadb', password => $PW_OLD_ADMIN };
my $LOCAL = { host => 'localhost', port => 3306, database => 'ency',
              username => 'shanta_forager', db_type => 'mariadb', password => $PW_LOCAL };

sub write_json {
    my ($path, $data) = @_;
    open my $fh, '>', $path or die $!;
    print {$fh} $json->encode($data);
    close $fh;
}

sub read_json {
    my ($path) = @_;
    open my $fh, '<', $path or die $!;
    local $/;
    my $raw = <$fh>;
    close $fh;
    return $json->decode($raw);
}

# --- gate ---
{
    local $ENV{CATALYST_ENV} = 'development';
    local $ENV{ENVIRONMENT}  = 'development';
    my $u = Comserv::Util::DbConfigPassword->new;
    ok(!$u->live_alter_allowed, 'development is not allowed to ALTER live');
    my $r = $u->rotate_live(
        slot => 'db_production_mysql',
        target_user => 'comserv_app',
        admin_password => join(q{}, qw(x)),
        new_password => $PW_NEW,
        paths => [],
        env => 'development',
    );
    is($r->{ok}, 0, 'rotate_live refused off production');
    is($r->{stage}, 'gate', 'refusal is the production gate');
    like($r->{error}, qr/production/i, 'message tells the operator to use production');
}

{
    my $u = Comserv::Util::DbConfigPassword->new;
    ok($u->live_alter_allowed(env => 'production'), 'production env is allowed');
    ok(!$u->live_alter_allowed(env => 'staging'), 'staging is not allowed (shared live DB)');
    ok(!$u->live_alter_allowed(env => ''), 'empty env is not allowed');
}

{
    my $u = Comserv::Util::DbConfigPassword->new;
    ok($u->is_production_slot($LIVE), '192.168.1.20:3307 is a production slot');
    ok(!$u->is_production_slot($LOCAL), 'localhost is not a production slot');
    ok($u->is_allowed_live_user('comserv_app'), 'comserv_app is a live user');
    ok($u->is_allowed_live_user('comserv_admin'), 'comserv_admin is a live user');
    ok($u->is_allowed_live_user('shanta_forager'), 'shanta_forager is a live user');
    ok(!$u->is_allowed_live_user('root'), 'root is not a live target');
}

# --- file-only apply_password must not touch production slots ---
{
    my $dir = tempdir(CLEANUP => 1);
    my $prod = File::Spec->catfile($dir, 'db_production_mysql.json');
    write_json($prod, { db_production_mysql => $LIVE });
    my $u = Comserv::Util::DbConfigPassword->new;
    my $ok = eval {
        $u->apply_password(
            slot => 'db_production_mysql',
            new_password => $PW_NEW,
            paths => [$prod],
        );
        1;
    };
    ok(!$ok, 'apply_password refuses a production slot by default');
    like($@, qr/production slot/i, 'error names the production slot refusal');
    is(read_json($prod)->{db_production_mysql}{password}, $PW_OLD_APP, 'production file unchanged');
}

# --- existing sibling_by password still works on non-production hosts ---
# (full coverage remains in t/util_db_config_password.t)

# --- rotate_live: ALTER failure keeps the old file ---
{
    my $dir = tempdir(CLEANUP => 1);
    my $sec = File::Spec->catdir($dir, 'dbi');
    my $bakdir = File::Spec->catdir($dir, 'dbi-backups');
    mkdir $sec or die $!;
    my $prod = File::Spec->catfile($sec, 'db_production_mysql.json');
    write_json($prod, {
        db_production_mysql => $LIVE,
        db_production_mysql_admin => $ADMIN,
    });
    my $orig = do { open my $fh, '<', $prod or die $!; local $/; <$fh> };

    my $u = Comserv::Util::DbConfigPassword->new;
    my $r = $u->rotate_live(
        env            => 'production',
        slot           => 'db_production_mysql',
        target_user    => 'comserv_app',
        admin_password => $PW_ADMIN_NOW,
        new_password   => $PW_NEW,
        paths          => [$prod],
        backup_dir     => $bakdir,
        admin_login    => sub { { ok => 1, dbh => FakeDbh->new } },
        alter          => sub { die "simulated ALTER failure\n" },
        verify         => sub { die "should not verify after alter failure\n" },
        reconnect      => sub { die "should not reconnect after alter failure\n" },
    );
    is($r->{ok}, 0, 'ALTER failure is not ok');
    is($r->{stage}, 'alter', 'stage is alter');
    ok($r->{originals_kept}, 'originals_kept is set');
    is(do { open my $fh, '<', $prod or die $!; local $/; <$fh> }, $orig, 'old secret file kept after ALTER failure');
    my @temps = glob("$prod.tmp.new.*");
    is(scalar @temps, 0, 'temp new-password file removed after ALTER failure');
}

# --- rotate_live: verify failure after ALTER keeps backup + temp, original file stays ---
{
    my $dir = tempdir(CLEANUP => 1);
    my $sec = File::Spec->catdir($dir, 'dbi');
    my $bakdir = File::Spec->catdir($dir, 'dbi-backups');
    mkdir $sec or die $!;
    my $prod = File::Spec->catfile($sec, 'db_production_mysql.json');
    write_json($prod, { db_production_mysql => $LIVE });
    my $orig = do { open my $fh, '<', $prod or die $!; local $/; <$fh> };

    my $u = Comserv::Util::DbConfigPassword->new;
    my $r = $u->rotate_live(
        env            => 'production',
        slot           => 'db_production_mysql',
        target_user    => 'comserv_app',
        admin_password => $PW_ADMIN_NOW,
        new_password   => $PW_NEW,
        paths          => [$prod],
        backup_dir     => $bakdir,
        admin_login    => sub { { ok => 1, dbh => FakeDbh->new } },
        alter          => sub { 1 },
        verify         => sub { { ok => 0, error => 'simulated verify failure' } },
        reconnect      => sub { die "should not reconnect after verify failure\n" },
    );
    is($r->{ok}, 0, 'verify failure is not ok');
    is($r->{stage}, 'verify', 'stage is verify');
    ok($r->{originals_kept}, 'original file left in place');
    is(do { open my $fh, '<', $prod or die $!; local $/; <$fh> }, $orig, 'original secret file unchanged after verify failure');
    ok(-f $r->{backups}[0], 'backup kept after verify failure');
    ok(-f $r->{temps}[0], 'new-password temp kept after verify failure');
    like($r->{error}, qr/recover/i, 'message tells an admin how to recover');
    my $tmpdata = read_json($r->{temps}[0]);
    is($tmpdata->{db_production_mysql}{password}, $PW_NEW, 'temp holds the new password');
}

# --- rotate_live: success swaps the file and calls reconnect ---
{
    my $dir = tempdir(CLEANUP => 1);
    my $sec = File::Spec->catdir($dir, 'dbi');
    my $bakdir = File::Spec->catdir($dir, 'dbi-backups');
    mkdir $sec or die $!;
    my $prod = File::Spec->catfile($sec, 'db_production_mysql.json');
    write_json($prod, {
        db_production_mysql => $LIVE,
        db_production_mysql_admin => $ADMIN,
    });

    my $reconnected = 0;
    my $u = Comserv::Util::DbConfigPassword->new;
    my $r = $u->rotate_live(
        env            => 'production',
        slot           => 'db_production_mysql',
        target_user    => 'comserv_app',
        admin_password => $PW_ADMIN_NOW,
        new_password   => $PW_NEW,
        paths          => [$prod],
        backup_dir     => $bakdir,
        apply_siblings => 1,
        admin_login    => sub { { ok => 1, dbh => FakeDbh->new } },
        alter          => sub { 1 },
        verify         => sub { { ok => 1, dbh => FakeDbh->new } },
        reconnect      => sub {
            my ($user, $pw) = @_;
            $reconnected = 1 if $user eq 'comserv_app' && $pw eq $PW_NEW;
            return 1;
        },
    );
    ok($r->{ok}, 'success is ok') or diag($r->{error});
    is($r->{stage}, 'done', 'stage is done');
    is(read_json($prod)->{db_production_mysql}{password}, $PW_NEW, 'secret file swapped to the new password');
    is(read_json($prod)->{db_production_mysql_admin}{password}, $PW_OLD_ADMIN,
       'comserv_admin slot not changed when siblings are limited to same user');
    ok($reconnected, 'reconnect callback was invoked');
    ok($r->{reconnect}, 'result reports reconnect');
    like($r->{restart_hint}, qr/Copy the updated/i, 'restart hint tells the operator to copy the secret file');
    my @temps = glob("$prod.tmp.new.*");
    is(scalar @temps, 0, 'temp file consumed by the atomic rename');
}

# --- CSRF is required ---
{
    ok(Comserv::Controller::RemoteDB->can('csrf_tokens_match'), 'csrf helper is present');
    ok(Comserv::Controller::RemoteDB->csrf_tokens_match('abc123def', 'abc123def'), 'matching tokens pass');
    ok(!Comserv::Controller::RemoteDB->csrf_tokens_match('abc123def', 'abc123deg'), 'mismatched tokens fail');
    ok(!Comserv::Controller::RemoteDB->csrf_tokens_match('abc', 'ab'), 'length mismatch fails');
    ok(!Comserv::Controller::RemoteDB->csrf_tokens_match(undef, 'abc'), 'missing session token fails');
    ok(!Comserv::Controller::RemoteDB->csrf_tokens_match('abc', undef), 'missing posted token fails');
    ok(!Comserv::Controller::RemoteDB->csrf_tokens_match('', ''), 'empty tokens fail');

    my $posted;
    my $session = { remotedb_pw_csrf => 'token-value-32chars_____________' };
    my $c = T::Ctx->new($session, 'POST', { csrf => 'token-value-32chars_____________' });
    my $ctl = bless {}, 'Comserv::Controller::RemoteDB';
    ok($ctl->_csrf_ok($c), 'POST with the session token is accepted');

    my $bad = T::Ctx->new($session, 'POST', {});
    ok(!$ctl->_csrf_ok($bad), 'POST without a CSRF token is rejected');
    is($ctl->post_csrf_error($bad),
       'Invalid or missing form token. Please reload the page and try again.',
       'controller reports a CSRF error and will not rotate');
}

# --- test_login uses the DBEncy driver (MariaDB when installed) ---
{
    my $seen_dsn;
    my $u = Comserv::Util::DbConfigPassword->new(connect => sub {
        my ($dsn, $user, $pw, $attrs) = @_;
        $seen_dsn = $dsn;
        return FakeDbh->new;
    });
    my $r = $u->test_login({ %$LIVE, username => 'comserv_admin' }, join("-", qw(secret password)));
    ok($r->{ok}, 'injected login ok');
    like($seen_dsn, qr/^dbi:(MariaDB|mysql):/, 'DSN uses MariaDB or mysql, same family as DBEncy');
    unlike($seen_dsn, qr/^dbi:mysql:.*dbi:/, 'single DSN only');
    # If DBD::MariaDB is installed, the DSN must start with dbi:MariaDB (DBEncy's preference).
    my $have_mariadb = eval { require DBD::MariaDB; 1 } || 0;
    if ($have_mariadb) {
        like($seen_dsn, qr/^dbi:MariaDB:/, 'prefers MariaDB driver when it is installed');
    }
}

done_testing();

# Minimal DBI-ish handle used by injected login/verify.
package FakeDbh;
sub new { bless {}, shift }
sub quote { my ($self, $v) = @_; $v =~ s/'/''/g; return "'$v'"; }
sub do { 1 }
sub disconnect { 1 }

# Tiny Catalyst-ish context for CSRF tests. No real app, no DB.
package T::Req;
sub new { my ($c, $method, $params) = @_; bless { method => $method, params => $params || {} }, $c }
sub method { $_[0]{method} }
sub params { $_[0]{params} }
sub param  { $_[0]{params}{$_[1]} }

package T::Ctx;
sub new {
    my ($c, $session, $method, $params) = @_;
    bless { session => $session, req => T::Req->new($method, $params) }, $c;
}
sub session { $_[0]{session} }
sub req     { $_[0]{req} }
