package Comserv::Util::DbConfigPassword;
use strict;
use warnings;
use File::Basename qw(dirname basename);
use File::Path qw(make_path);
use File::Copy qw(copy);
use File::Spec;
use POSIX qw(strftime);
use JSON;
use DBI;
use Try::Tiny;
use Comserv::Util::Logging;

# Rewrite DB passwords in ~/.comserv/secrets/dbi/*.json.
# Live ALTER USER is production-only and targets 192.168.1.20:3307.
# Backups go to ~/.comserv/secrets/dbi-backups/ (outside the repo), never
# to db_config.json.backup.* inside the tree.

use constant LIVE_HOST  => '192.168.1.20';
use constant LIVE_PORT  => 3307;
use constant ADMIN_USER => 'comserv_admin';
use constant LIVE_USERS => qw(comserv_app comserv_admin shanta_forager);

sub new {
    my ($class, %args) = @_;
    return bless {
        logging => $args{logging} || Comserv::Util::Logging->instance,
        json    => JSON->new->utf8->canonical(0)->pretty(1),
        connect => $args{connect},
    }, $class;
}

sub _log {
    my ($self, $c, $level, $line, $msg) = @_;
    $self->{logging}->log_with_details($c, $level, __FILE__, $line, 'DbConfigPassword', $msg);
}

# Same env vars as Comserv::Util::DbReadiness, but only "production"
# (not staging) may ALTER the live MariaDB. Staging/dev often share
# 192.168.1.20:3307, and a non-production ALTER would lock production out.
sub live_alter_allowed {
    my ($self, %opts) = @_;
    my $e = exists $opts{env} ? $opts{env}
          : ($ENV{CATALYST_ENV} // $ENV{ENVIRONMENT} // '');
    return (defined $e && $e =~ /^production$/i) ? 1 : 0;
}

sub is_live_host {
    my ($self, $host, $port) = @_;
    return 0 unless defined $host && defined $port && length $host;
    return ($host eq LIVE_HOST && int($port) == LIVE_PORT) ? 1 : 0;
}

sub is_production_slot {
    my ($self, $cfg) = @_;
    return 0 unless ref $cfg eq 'HASH';
    return $self->is_live_host($cfg->{host}, $cfg->{port} // 3306);
}

sub is_allowed_live_user {
    my ($self, $user) = @_;
    return 0 unless defined $user && length $user;
    return scalar(grep { $_ eq $user } LIVE_USERS) ? 1 : 0;
}

sub same_target {
    my ($self, $a, $b) = @_;
    return 0 unless ref $a eq 'HASH' && ref $b eq 'HASH';
    my $ah = $a->{host} // '';
    my $bh = $b->{host} // '';
    my $ap = int($a->{port} // 3306);
    my $bp = int($b->{port} // 3306);
    my $au = $a->{username} // '';
    my $bu = $b->{username} // '';
    return ($ah eq $bh && $ap == $bp && $au eq $bu && length $au) ? 1 : 0;
}

sub restart_hint {
    my ($self, $reconnected) = @_;
    my $others = 'Other Comserv servers (for example the workstation :3001, :4006, and Docker workers) still have the old password in their own secret files. Copy the updated ~/.comserv/secrets/dbi file to those hosts, then restart them. They were not updated or restarted automatically.';
    if ($reconnected) {
        return "This process has been reconnected. $others";
    }
    return "This process could not be reconnected automatically — restart it too after the secret file is in place. $others";
}

sub load_json_file {
    my ($self, $path) = @_;
    open my $fh, '<', $path or die "read $path: $!";
    local $/;
    my $raw = <$fh>;
    close $fh;
    return $self->{json}->decode($raw);
}

sub _write_json_file {
    my ($self, $path, $data) = @_;
    my $dir = dirname($path);
    make_path($dir) unless -d $dir;
    open my $fh, '>', $path or die "write $path: $!";
    print {$fh} $self->{json}->encode($data);
    close $fh or die "close $path: $!";
    chmod 0600, $path;
    return 1;
}

sub atomic_write_json {
    my ($self, $path, $data) = @_;
    my $tmp = "$path.tmp.$$";
    $self->_write_json_file($tmp, $data);
    rename $tmp, $path or die "rename $tmp -> $path: $!";
    chmod 0600, $path;
    return 1;
}

sub collect_sources {
    my ($self, %opts) = @_;
    my @paths;
    # db_config.json in the repo tree is no longer written by the rotation
    # form. The option remains so older callers and tests can still read it.
    my $cfg = $opts{db_config_path};
    push @paths, $cfg if $cfg && -f $cfg;
    my $sec = $opts{secrets_dir};
    if ($sec && -d $sec) {
        opendir my $dh, $sec or die "opendir $sec: $!";
        while (my $f = readdir $dh) {
            next if $f =~ /^\./;
            next unless $f =~ /\.json$/;
            next if $f =~ /backup/i;
            my $p = "$sec/$f";
            push @paths, $p if -f $p;
        }
        closedir $dh;
    }
    return @paths;
}

# Walk top-level connection hashes. Returns list of [parent_hashref, key].
sub _connection_slots {
    my ($self, $data) = @_;
    return () unless ref $data eq 'HASH';
    my @out;
    for my $k (keys %$data) {
        next if $k =~ /^_/;
        my $v = $data->{$k};
        next unless ref $v eq 'HASH';
        if (exists $v->{password} || exists $v->{username} || exists $v->{host}) {
            push @out, [ $data, $k ];
        }
    }
    return @out;
}

# Legacy: siblings that store the exact same password string.
sub sibling_slot_names {
    my ($self, $data, $slot) = @_;
    my @slots = $self->_connection_slots($data);
    my ($target) = grep { $_->[1] eq $slot } @slots;
    return () unless $target;
    my $old = $target->[0]{$slot}{password};
    return () unless defined $old && length $old;
    my @names;
    for my $pair (@slots) {
        my ($h, $k) = @$pair;
        next if $k eq $slot;
        my $pw = $h->{$k}{password};
        next unless defined $pw && $pw eq $old;
        push @names, $k;
    }
    return @names;
}

# Preferred sibling rule: same host, port, and username.
sub same_target_slot_names {
    my ($self, $data, $slot) = @_;
    my @slots = $self->_connection_slots($data);
    my ($target) = grep { $_->[1] eq $slot } @slots;
    return () unless $target;
    my $cfg = $target->[0]{$slot};
    my @names;
    for my $pair (@slots) {
        my ($h, $k) = @$pair;
        next if $k eq $slot;
        push @names, $k if $self->same_target($cfg, $h->{$k});
    }
    return @names;
}

sub _slot_keys_for_path {
    my ($self, $data, $slot, $apply_sib, $sib_mode, $primary_cfg) = @_;
    my @slots = $self->_connection_slots($data);
    my @keys;
    my $found = 0;
    for my $pair (@slots) {
        my ($h, $k) = @$pair;
        if ($k eq $slot) {
            $found = 1;
            push @keys, $k;
            next;
        }
        next unless $apply_sib && $primary_cfg;
        if (($sib_mode || 'password') eq 'host_user') {
            push @keys, $k if $self->same_target($primary_cfg, $h->{$k});
        }
        else {
            my $old = $primary_cfg->{password};
            my $pw  = $h->{$k}{password};
            push @keys, $k if defined $old && length $old && defined $pw && $pw eq $old;
        }
    }
    return ($found, \@keys);
}

sub apply_password {
    my ($self, %opts) = @_;
    my $slot     = $opts{slot} or die "slot required";
    my $new      = $opts{new_password};
    die "new_password required" unless defined $new && length $new;
    my $apply_sib = $opts{apply_siblings} ? 1 : 0;
    my $sib_mode  = $opts{sibling_by} || 'password';
    my $allow_prod = $opts{allow_production_slots} ? 1 : 0;
    my @paths      = @{ $opts{paths} || [] };

    my $primary_cfg;
    for my $path (@paths) {
        my $data = eval { $self->load_json_file($path) } or next;
        my @slots = $self->_connection_slots($data);
        my ($pair) = grep { $_->[1] eq $slot } @slots;
        if ($pair) {
            $primary_cfg = $pair->[0]{$slot};
            last;
        }
    }

    if ($primary_cfg && $self->is_production_slot($primary_cfg) && !$allow_prod) {
        die "Refusing to write a production slot (192.168.1.20:3307) from a non-production install";
    }

    my @updated;
    my $found = 0;
    for my $path (@paths) {
        my $data = $self->load_json_file($path);
        my ($path_found, $keys) = $self->_slot_keys_for_path(
            $data, $slot, $apply_sib, $sib_mode, $primary_cfg
        );
        $found = 1 if $path_found;
        next unless @$keys;
        unless ($allow_prod) {
            for my $k (@$keys) {
                if (ref $data->{$k} eq 'HASH' && $self->is_production_slot($data->{$k})) {
                    die "Refusing to write a production slot (192.168.1.20:3307) from a non-production install";
                }
            }
        }
        for my $k (@$keys) {
            $data->{$k}{password} = $new if ref $data->{$k} eq 'HASH';
        }
        $self->atomic_write_json($path, $data);
        push @updated, { path => $path, slots => $keys };
    }
    die "connection '$slot' not found in any writable config" unless $found;
    return \@updated;
}

sub stored_password_for {
    my ($self, $path, $slot) = @_;
    my $data = $self->load_json_file($path);
    my @slots = $self->_connection_slots($data);
    my ($target) = grep { $_->[1] eq $slot } @slots;
    return unless $target;
    return $target->[0]{$slot}{password};
}

# Same driver selection as Comserv::Model::DBEncy: MariaDB first, then mysql.
sub _driver_and_dsn {
    my ($self, $cfg) = @_;
    die "config hash required" unless ref $cfg eq 'HASH';
    my $type = lc($cfg->{db_type} || 'mysql');
    if ($type eq 'sqlite') {
        return ('SQLite', undef, undef);
    }

    my $driver = 'MariaDB';
    my $available = 0;
    eval { require DBD::MariaDB; $available = 1; };
    if (!$available) {
        require DBD::mysql;
        $driver = 'mysql';
    }

    my $host = $cfg->{host} || 'localhost';
    my $port = $cfg->{port} || 3306;
    my $db   = $cfg->{database} || 'ency';
    my $connect_host = ($host eq 'localhost') ? '127.0.0.1' : $host;
    my $dsn = "dbi:$driver:database=$db;host=$connect_host;port=$port";
    $dsn .= ";mysql_connect_timeout=10;mysql_read_timeout=30;mysql_write_timeout=30"
        if $driver eq 'mysql';
    my %attrs = (RaiseError => 1, PrintError => 0, AutoCommit => 1);
    $attrs{mariadb_connect_timeout} = 10 if $driver eq 'MariaDB';
    return ($driver, $dsn, \%attrs);
}

sub test_login {
    my ($self, $cfg, $password) = @_;
    die "config hash required" unless ref $cfg eq 'HASH';
    my ($driver, $dsn, $attrs) = $self->_driver_and_dsn($cfg);
    return { ok => 0, error => 'sqlite has no server password' }
        if $driver eq 'SQLite' || !$dsn;
    my $user = $cfg->{username} or die "username missing";

    my $dbh;
    if ($self->{connect}) {
        $dbh = $self->{connect}->($dsn, $user, $password, $attrs);
    }
    else {
        $dbh = DBI->connect($dsn, $user, $password, $attrs);
    }
    die "login failed" unless $dbh;
    $dbh->do('SELECT 1');
    return { ok => 1, dbh => $dbh, driver => $driver, dsn => $dsn };
}

# Kept for compatibility. New live rotations use alter_named_user.
sub alter_current_user_password {
    my ($self, $dbh, $new_password) = @_;
    die "dbh required" unless $dbh;
    my $quoted = $dbh->quote($new_password);
    $dbh->do("ALTER USER USER() IDENTIFIED BY $quoted");
    return 1;
}

sub alter_named_user {
    my ($self, $dbh, $username, $new_password) = @_;
    die "dbh required" unless $dbh;
    die "invalid target user" unless $self->is_allowed_live_user($username);
    die "new_password required" unless defined $new_password && length $new_password;
    my $u = $dbh->quote($username);
    my $h = $dbh->quote('%');
    my $p = $dbh->quote($new_password);
    $dbh->do("ALTER USER $u\@$h IDENTIFIED BY $p");
    return 1;
}

sub find_admin_config {
    my ($self, $paths) = @_;
    $paths ||= [];
    for my $path (@$paths) {
        my $data = eval { $self->load_json_file($path) } or next;
        for my $pair ($self->_connection_slots($data)) {
            my $cfg = $pair->[0]{ $pair->[1] };
            next unless ref $cfg eq 'HASH';
            next unless ($cfg->{username} // '') eq ADMIN_USER;
            next unless $self->is_production_slot($cfg);
            return { %$cfg };
        }
    }
    return {
        host     => LIVE_HOST,
        port     => LIVE_PORT,
        database => 'ency',
        username => ADMIN_USER,
        db_type  => 'mariadb',
    };
}

# Safe live rotation. Injectable login/alter/verify/reconnect for tests.
# Never writes repo-tree db_config.json. Callers must pass secrets-dir paths only.
sub rotate_live {
    my ($self, %opts) = @_;

    unless ($self->live_alter_allowed(%opts)) {
        return {
            ok    => 0,
            stage => 'gate',
            error => 'Live database password changes can only be done on the production server. This install is not marked production (CATALYST_ENV or ENVIRONMENT must be "production"). Do the live change there so a local or dev edit cannot lock out production.',
        };
    }

    my $slot = $opts{slot} or return { ok => 0, stage => 'args', error => 'slot required' };
    my $new  = $opts{new_password};
    return { ok => 0, stage => 'args', error => 'new_password required' }
        unless defined $new && length $new;
    my $admin_pw = $opts{admin_password};
    return { ok => 0, stage => 'args', error => 'comserv_admin password required' }
        unless defined $admin_pw && length $admin_pw;

    my $target_user = $opts{target_user};
    return { ok => 0, stage => 'args', error => 'Live ALTER is only allowed for comserv_app, comserv_admin, or shanta_forager.' }
        unless $self->is_allowed_live_user($target_user);

    my $host = $opts{host} // LIVE_HOST;
    my $port = $opts{port} // LIVE_PORT;
    return { ok => 0, stage => 'args', error => 'Live ALTER is only allowed on 192.168.1.20:3307.' }
        unless $self->is_live_host($host, $port);

    my @paths = @{ $opts{paths} || [] };
    my $apply_sib = $opts{apply_siblings} ? 1 : 0;
    my $backup_dir = $opts{backup_dir};
    my $ts = $opts{timestamp} || strftime('%Y%m%d%H%M%S', localtime);

    my $primary_cfg;
    for my $path (@paths) {
        my $data = eval { $self->load_json_file($path) } or next;
        my ($pair) = grep { $_->[1] eq $slot } $self->_connection_slots($data);
        if ($pair) {
            $primary_cfg = $pair->[0]{$slot};
            last;
        }
    }
    return { ok => 0, stage => 'args', error => "connection '$slot' not found in any writable secret file" }
        unless $primary_cfg;
    return { ok => 0, stage => 'args', error => 'Refusing to rotate a slot that is not the production MariaDB at 192.168.1.20:3307.' }
        unless $self->is_production_slot($primary_cfg);

    my @plan;
    my $found = 0;
    for my $path (@paths) {
        my $data = $self->load_json_file($path);
        my ($path_found, $keys) = $self->_slot_keys_for_path(
            $data, $slot, $apply_sib, 'host_user', $primary_cfg
        );
        $found = 1 if $path_found;
        next unless @$keys;

        my $bdir = $backup_dir || File::Spec->catdir(dirname($path), '..', 'dbi-backups');
        make_path($bdir, { mode => 0700 }) unless -d $bdir;
        my $bak = File::Spec->catfile($bdir, basename($path) . ".bak-$ts");
        copy($path, $bak) or return {
            ok => 0, stage => 'backup', error => "Could not back up $path: $!",
            originals_kept => 1,
        };
        chmod 0600, $bak;

        my %copy = %$data;
        for my $k (@$keys) {
            next unless ref $copy{$k} eq 'HASH';
            $copy{$k} = { %{ $copy{$k} }, password => $new };
        }
        my $tmp = "$path.tmp.new.$$";
        $self->_write_json_file($tmp, \%copy);
        push @plan, { path => $path, tmp => $tmp, bak => $bak, slots => [ @$keys ] };
    }
    return { ok => 0, stage => 'args', error => "connection '$slot' not found in any writable secret file", originals_kept => 1 }
        unless $found && @plan;

    my $admin_cfg = $opts{admin_config} || $self->find_admin_config(\@paths);
    $admin_cfg = { %$admin_cfg, username => ADMIN_USER, host => $host, port => $port };

    my $target_cfg = {
        host     => $host,
        port     => $port,
        database => $primary_cfg->{database} || $admin_cfg->{database} || 'ency',
        username => $target_user,
        db_type  => $primary_cfg->{db_type} || 'mariadb',
    };

    my $login  = $opts{admin_login} || sub { $self->test_login($_[0], $_[1]) };
    my $alter  = $opts{alter}       || sub { $self->alter_named_user($_[0], $_[1], $_[2]) };
    my $verify = $opts{verify}      || sub { $self->test_login($_[0], $_[1]) };

    my $admin_dbh;
    my $probe = eval { $login->($admin_cfg, $admin_pw) };
    if (!$probe || !$probe->{ok}) {
        my $err = $@ || ($probe && $probe->{error}) || 'login failed';
        unlink $_->{tmp} for @plan;
        $err =~ s/\s+at \S+ line \d+.*//s;
        return {
            ok => 0, stage => 'admin_login', originals_kept => 1,
            backups => [ map { $_->{bak} } @plan ],
            error => "Could not log in as comserv_admin to 192.168.1.20:3307 ($err). The live server was not changed.",
        };
    }
    $admin_dbh = $probe->{dbh};

    my $alter_ok = eval { $alter->($admin_dbh, $target_user, $new); 1 };
    my $alter_err = $@;
    eval { $admin_dbh->disconnect if $admin_dbh };
    if (!$alter_ok) {
        unlink $_->{tmp} for @plan;
        $alter_err =~ s/\s+at \S+ line \d+.*//s;
        return {
            ok => 0, stage => 'alter', originals_kept => 1,
            backups => [ map { $_->{bak} } @plan ],
            error => "ALTER USER failed for $target_user; the secret files were left unchanged ($alter_err).",
        };
    }

    my $v = eval { $verify->($target_cfg, $new) };
    if (!$v || !$v->{ok}) {
        my $err = $@ || ($v && $v->{error}) || 'login failed';
        $err =~ s/\s+at \S+ line \d+.*//s;
        eval { $v->{dbh}->disconnect if $v && $v->{dbh} };
        return {
            ok => 0, stage => 'verify', originals_kept => 1,
            backups => [ map { $_->{bak} } @plan ],
            temps   => [ map { $_->{tmp} } @plan ],
            error => "The database password for $target_user was changed, but a login with the new password failed ($err). The original secret files were left in place. The backups and the new-password temp files were kept so an admin can recover. Do not restart servers until this is resolved.",
        };
    }
    eval { $v->{dbh}->disconnect if $v->{dbh} };

    my @updated;
    for my $item (@plan) {
        rename $item->{tmp}, $item->{path}
            or return {
                ok => 0, stage => 'install', originals_maybe_mixed => 1,
                backups => [ map { $_->{bak} } @plan ],
                temps   => [ grep { -f $_ } map { $_->{tmp} } @plan ],
                error => "New password verified, but installing $item->{path} failed: $!. Backups and remaining temp files were kept. Value not logged.",
            };
        chmod 0600, $item->{path};
        push @updated, { path => $item->{path}, slots => $item->{slots} };
    }

    my $reconnected = 0;
    if ($opts{reconnect}) {
        $reconnected = $opts{reconnect}->($target_user, $new) ? 1 : 0;
    }

    return {
        ok          => 1,
        stage       => 'done',
        target_user => $target_user,
        updated     => \@updated,
        backups     => [ map { $_->{bak} } @plan ],
        reconnect   => $reconnected,
        restart_hint => $self->restart_hint($reconnected),
    };
}

1;
