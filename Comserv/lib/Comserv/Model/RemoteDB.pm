package Comserv::Model::RemoteDB;

use strict;
use warnings;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use List::Util qw(any);
use DBI;
use Try::Tiny;
use Data::Dumper;
use JSON;
use IO::Socket::INET;
use POSIX qw(WNOHANG);
use Comserv::Util::Logging;

# Plain Moose class (NOT Catalyst::Model). Catalyst::Model already owns a class-level
# `config` method; a Moose `has config` + `extends Catalyst::Model` collides and
# makes even ->new() die with "Can't use string as a HASH ref".
#
# Consequence: $c->model('RemoteDB') returns the bare class-name string
# "Comserv::Model::RemoteDB" (does NOT throw). Callers MUST use from_context()
# (or Controller::RemoteDB::_remote_db) so Moose accessors run on a real object.
# Error todo #2343 / RemoteDB::index was exactly that class-name-as-object bug.
# Standalone callers may still use Comserv::Model::RemoteDB->new() (DBEncy::COMPONENT).

has 'logging' => (
    is      => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

has 'connections' => (
    is      => 'rw',
    isa     => 'HashRef',
    default => sub { {} },
);

has 'config' => (
    is      => 'rw',
    isa     => 'HashRef',
    default => sub { {} },
    lazy    => 1,
);

has 'selected_connection' => (
    is      => 'rw',
    isa     => 'HashRef',
    default => sub { {} },
);

# Resolve a usable instance from a Catalyst context. Prefer this over bare
# $c->model('RemoteDB') everywhere — model() may return the class-name string.
sub from_context {
    my ($class, $c) = @_;
    my $m = eval { $c && $c->model('RemoteDB') };
    return $m if ref $m;
    return $class->new();
}

use FindBin;
use File::Spec;

sub _load_config {
    my ($self) = @_;
    
    return if keys %{$self->config};
    
    my $config;
    try {
        $config = $self->_load_from_k8s_secrets();
        if ($config && keys %$config) {
            warn "[RemoteDB] Successfully loaded configuration from K8s Secrets\n";
            $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'RemoteDB::_load_config',
                "Configuration loaded from K8s Secrets mount point");
            $self->config($config);
            return;
        }
        
        $config = $self->_load_from_env_variables();
        if ($config && keys %$config) {
            warn "[RemoteDB] Successfully loaded configuration from environment variables\n";
            $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'RemoteDB::_load_config',
                "Configuration loaded from environment variables (COMSERV_DB_*)");
            $self->config($config);
            return;
        }
        
        my $config_file = $self->_find_db_config_file();
        if ($config_file) {
            warn "[RemoteDB] Loading config from db_config.json (DEPRECATED - migrate to K8s Secrets)\n";
            $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, 'RemoteDB::_load_config',
                "Using db_config.json fallback - MIGRATE TO K8S SECRETS for production security");

            local $/;
            open my $fh, "<", $config_file or die "Could not open $config_file: $!";
            my $json_text = <$fh>;
            close $fh;
            $config = decode_json($json_text);

            $self->config($config);

            if (!$self->{k8s_secrets_found}) {
                $self->{configuration_status} = 'FALLBACK';
                $self->{configuration_error} = 'Using db_config.json fallback - K8s Secrets not found. Please migrate to K8s Secrets for production security.';
                $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, 'RemoteDB::_load_config',
                    "Configuration status set to FALLBACK - K8s Secrets not found, using db_config.json");
            }

            return;
        }
        
        warn "[RemoteDB] CONFIGURATION NOT FOUND - Admin setup required\n";
        $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, 'RemoteDB::_load_config',
            "No configuration found in K8s Secrets, environment variables, or db_config.json");
        
        $self->{configuration_status} = 'MISSING';
        $self->{configuration_error} = "Could not locate configuration in any source (K8s Secrets, env vars, or db_config.json)";
        $self->config({});
        return;
        
    } catch {
        warn "[RemoteDB] Configuration load exception: $_\n";
        $self->logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'RemoteDB::_load_config',
            "Failed to load database configuration: $_");
        
        $self->{configuration_status} = 'ERROR';
        $self->{configuration_error} = "Exception during configuration load: $_";
        $self->config({});
        return;
    };
}

sub _load_from_k8s_secrets {
    my ($self) = @_;
    
    my %k8s_config = ();
    my $k8s_secrets_found = 0;
    
    my $home = $ENV{HOME} || '/tmp';
    my @secret_paths = (
        '/home/comserv/.comserv/secrets',  # Docker mount point (comserv user home)
        "$home/.comserv/secrets",
        "$FindBin::Bin/../secrets",
        '/var/run/secrets/comserv/',
        '/opt/secrets/',
        '/var/run/secrets/default/',
    );
    
    foreach my $base_path (@secret_paths) {
        next unless -d $base_path;
        
        $self->logging->log_with_details(undef, 'debug', __FILE__, __LINE__, '_load_from_k8s_secrets',
            "Checking K8s Secret mount point: $base_path");
        
        my $dbi_path = "$base_path/dbi";
        
        if (-d $dbi_path) {
            opendir(my $dh, $dbi_path) or next;
            my @secret_files = readdir($dh);
            closedir($dh);
            
            foreach my $file (@secret_files) {
                next if $file =~ /^\./;
                
                my $secret_file = "$dbi_path/$file";
                next unless -f $secret_file;
                
                eval {
                    local $/;
                    open my $fh, "<", $secret_file or die "Cannot read $secret_file: $!";
                    my $json_text = <$fh>;
                    close $fh;
                    
                    my $loaded = decode_json($json_text);
                    if (ref $loaded eq 'HASH') {
                        foreach my $conn_name (keys %$loaded) {
                            my $conn = $loaded->{$conn_name};
                            next unless ref $conn eq 'HASH';
                            next unless ($conn->{db_type} // '') =~ /^sqlite$/i;
                            delete $loaded->{$conn_name};
                            $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, '_load_from_k8s_secrets',
                                "Ignored SQLite connection '$conn_name' in $secret_file; application database is MariaDB only");
                        }
                        next unless keys %$loaded;
                        %k8s_config = (%k8s_config, %$loaded);
                        $k8s_secrets_found = 1;
                        $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, '_load_from_k8s_secrets',
                            "Loaded K8s Secret from: $secret_file (found " . scalar(keys %$loaded) . " connections)");
                    }
                };
                if ($@) {
                    $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, '_load_from_k8s_secrets',
                        "Could not parse secret file $secret_file as JSON: $@");
                }
            }
        }
        
        if (keys %k8s_config) {
            $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, '_load_from_k8s_secrets',
                "Successfully loaded " . scalar(keys %k8s_config) . " database connections from K8s Secrets");
            $self->{k8s_secrets_found} = 1;
            return \%k8s_config;
        }
    }
    
    $self->{k8s_secrets_found} = $k8s_secrets_found;
    $self->logging->log_with_details(undef, 'debug', __FILE__, __LINE__, '_load_from_k8s_secrets',
        "No K8s Secrets found in standard mount points");
    return undef;
}

sub _load_from_env_variables {
    my ($self) = @_;
    
    my %env_config = ();
    
    foreach my $env_var (sort keys %ENV) {
        next unless $env_var =~ /^COMSERV_DB_(.+?)_([A-Z_]+)$/;
        
        my $conn_name_upper = $1;
        my $field_upper = $2;
        my $conn_name = lc($conn_name_upper);
        my $field = lc($field_upper);
        my $value = $ENV{$env_var};
        
        $env_config{$conn_name} ||= {};
        
        if ($field eq 'host') {
            $env_config{$conn_name}->{host} = $value;
        } elsif ($field eq 'port') {
            $env_config{$conn_name}->{port} = $value;
        } elsif ($field eq 'username') {
            $env_config{$conn_name}->{username} = $value;
        } elsif ($field eq 'password') {
            $env_config{$conn_name}->{password} = $value;
        } elsif ($field eq 'database') {
            $env_config{$conn_name}->{database} = $value;
        } elsif ($field eq 'db_type') {
            $env_config{$conn_name}->{db_type} = $value;
        } elsif ($field eq 'priority') {
            $env_config{$conn_name}->{priority} = $value;
        } elsif ($field eq 'environment') {
            $env_config{$conn_name}->{environment} = $value;
        }
    }
    
    if (keys %env_config) {
        $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, '_load_from_env_variables',
            "Loaded " . scalar(keys %env_config) . " database connections from environment variables");
        return \%env_config;
    }
    
    return undef;
}

sub _find_db_config_file {
    my ($self) = @_;
    
    my @search_paths = (
        "$FindBin::Bin/db_config.json",
        "$FindBin::Bin/../db_config.json",
        "$FindBin::Bin/../../db_config.json",
        "/opt/comserv/db_config.json",
        "/opt/comserv/Comserv/db_config.json",
        "$ENV{HOME}/db_config.json",
    );
    
    foreach my $path (@search_paths) {
        if (-f $path && -r $path) {
            $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, '_find_db_config_file',
                "Found db_config.json at: $path");
            return $path;
        }
    }
    
    $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, '_find_db_config_file',
        "db_config.json not found in any search location");
    return undef;
}

sub _apply_env_overrides {
    my ($self, $config) = @_;
    
    return $config;
}

sub get_all_connections {
    my ($self) = @_;
    
    $self->_load_config();
    my $config = $self->config;
    
    my %connections = ();
    
    foreach my $conn_name (keys %$config) {
        next if $conn_name =~ /^_/;
        my $conn_config = $config->{$conn_name};
        next unless ref $conn_config eq 'HASH';
        
        my $priority = $conn_config->{priority} // 999;
        my $db_type = $conn_config->{db_type} // 'mysql';
        my $description = $conn_config->{description} // '';
        my $environment = $conn_config->{environment} // 'unknown';
        
        $connections{$conn_name} = {
            config => $conn_config,
            priority => $priority,
            db_type => $db_type,
            description => $description,
            environment => $environment,
            connection_name => $conn_name,
        };
    }
    
    return \%connections;
}

sub test_connection {
    my ($self, $conn_name) = @_;
    
    $self->_load_config();
    my $config = $self->config;
    
    unless (exists $config->{$conn_name}) {
        $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, 'test_connection',
            "Connection '$conn_name' not found in configuration");
        return 0;
    }
    
    my $conn_config = $config->{$conn_name};
    my $db_type = $conn_config->{db_type} // 'mysql';
    
    my $dsn;
    my $username = $conn_config->{username} // '';
    my $password = $conn_config->{password} // '';
    
    my $is_pg = ($db_type =~ /^(postgresql|postgres|pg)$/i) ? 1 : 0;
    if ($db_type eq 'sqlite') {
        $dsn = "dbi:SQLite:dbname=" . $conn_config->{database_path};
    } elsif ($is_pg) {
        my $host = $conn_config->{host} // 'localhost';
        my $port = $conn_config->{port} // 5432;
        my $database = $conn_config->{database} // '';
        my $connect_host = ($host eq 'localhost') ? '127.0.0.1' : $host;
        $dsn = "dbi:Pg:dbname=$database;host=$connect_host;port=$port";
    } else {
        my $host = $conn_config->{host} // 'localhost';
        my $port = $conn_config->{port} // 3306;
        my $database = $conn_config->{database} // '';
        my $connect_host = ($host eq 'localhost') ? '127.0.0.1' : $host;

        $dsn = "dbi:MariaDB:database=$database;host=$connect_host;port=$port;mariadb_connect_timeout=2";
    }
    
    # Fork a child to test the DBI connection so we can SIGKILL it after a timeout.
    # alarm() cannot interrupt C-level DBI blocking calls; fork+kill can.
    my $timeout = 3;
    my $pid = fork();
    unless (defined $pid) {
        $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, 'test_connection',
            "fork() failed for '$conn_name': $! — skipping connection test");
        return 0;
    }

    if ($pid == 0) {
        # Child process: attempt DBI connect, exit 0 on success, exit 1 on failure.
        require Comserv::Util::ForkSafe;
        Comserv::Util::ForkSafe::child_prepare();
        eval {
            my %connect_attrs = (
                RaiseError => 1,
                PrintError => 0,
                AutoCommit => 1,
            );
            if ($is_pg) {
                $connect_attrs{pg_connect_timeout} = 2;
            } elsif ($db_type ne 'sqlite') {
                $connect_attrs{mariadb_connect_timeout} = 2;
            }
            my $dbh = DBI->connect($dsn, $username, $password, \%connect_attrs);
            $dbh->disconnect() if $dbh;
        };
        Comserv::Util::ForkSafe::child_exit($@ ? 1 : 0);
    }

    # Parent: wait up to $timeout seconds, then kill the child.
    my $start = time();
    my $result = 0;
    while (1) {
        my $kid = waitpid($pid, POSIX::WNOHANG());
        if ($kid == $pid) {
            $result = ($? == 0) ? 1 : 0;
            last;
        }
        if (time() - $start >= $timeout) {
            kill 'KILL', $pid;
            waitpid($pid, POSIX::WNOHANG());
            $self->logging->log_with_details(undef, 'debug', __FILE__, __LINE__, 'test_connection',
                "Connection test timed out after ${timeout}s for '$conn_name'");
            last;
        }
        select(undef, undef, undef, 0.1);
    }

    if ($result) {
        $self->logging->log_with_details(undef, 'debug', __FILE__, __LINE__, 'test_connection',
            "Connection test successful for '$conn_name'");
    } else {
        $self->logging->log_with_details(undef, 'debug', __FILE__, __LINE__, 'test_connection',
            "Connection test failed for '$conn_name'");
    }
    return $result;
}

# ---------------------------------------------------------------------------
# Same-server-only fallback (todo 2836, 2026-11-26)
#
# 2026-11-25: prod 192.168.1.20:3307 was slow at startup, so selection fell
# through to zerotier_ency (172.30.161.222 = legacy 192.168.1.198, stale schema)
# and every project API call 500'd ("Unknown column me.priority").
#
# Rules now:
#   * a connection with "disabled": true (or 1/"true") is never selected;
#   * the PRIMARY is the highest-priority eligible connection for the database;
#   * a fallback is only eligible when it is the SAME SERVER as the primary
#     reached another way: same host:port, same server_group, or an explicit
#     "same_server_as": "<connection name>" (e.g. .20's ZeroTier address);
#   * anything else is rejected, logged, and if nothing eligible answers we
#     die loudly instead of attaching to a different database.
# ---------------------------------------------------------------------------
our %SELECTION;   # per-process: database_name => info about the connection chosen

sub _is_disabled {
    my ($self, $conn) = @_;
    my $d = ref $conn eq 'HASH' ? $conn->{disabled} : undef;
    return 0 unless defined $d;
    return ($d =~ /^(?:1|true|yes|on)$/i) ? 1 : 0;
}

# Resolve the "same_server_as" chain to a root connection name (cycle-safe).
sub _server_root {
    my ($self, $config, $name) = @_;
    my %seen;
    while (ref $config->{$name} eq 'HASH' && defined $config->{$name}{same_server_as}
           && length $config->{$name}{same_server_as} && !$seen{$name}++) {
        my $next = $config->{$name}{same_server_as};
        last unless ref $config->{$next} eq 'HASH';
        $name = $next;
    }
    return $name;
}

sub _same_server {
    my ($self, $config, $a, $b) = @_;
    return 1 if $a eq $b;
    return 1 if $self->_server_root($config, $a) eq $self->_server_root($config, $b);
    my ($ca, $cb) = @{$config}{$a, $b};
    # compare against each side's root server too, so an alias inherits identity
    my ($ra, $rb) = map { $config->{ $self->_server_root($config, $_) } } ($a, $b);
    for my $x ($ca, $ra) {
        for my $y ($cb, $rb) {
            next unless ref $x eq 'HASH' && ref $y eq 'HASH';
            return 1 if defined $x->{server_group} && length $x->{server_group}
                     && defined $y->{server_group} && ($x->{server_group} eq $y->{server_group});
            return 1 if defined $x->{host} && defined $y->{host} && lc $x->{host} eq lc $y->{host}
                     && ($x->{port} // '') eq ($y->{port} // '');
        }
    }
    return 0;
}

# An alias ("same_server_as") with no credentials of its own uses its target's.
sub _inherit_same_server_settings {
    my ($self, $config) = @_;
    for my $name (keys %$config) {
        my $c = $config->{$name};
        next unless ref $c eq 'HASH' && defined $c->{same_server_as} && length $c->{same_server_as};
        my $t = $config->{ $self->_server_root($config, $name) };
        next unless ref $t eq 'HASH' && $t != $c;
        for my $k (qw(username password database db_type port)) {
            $c->{$k} = $t->{$k} if (!defined $c->{$k} || $c->{$k} eq '') && defined $t->{$k};
        }
    }
    return $config;
}

# Pure planning step (no network): which connections may be tried, in order.
# Returns { primary => name|undef, eligible => [names], rejected => [{name,reason}] }
sub plan_candidates {
    my ($self, $config, $database_name) = @_;
    my (@valid, @rejected);
    my @matching = sort {
        ($config->{$a}{priority} // 999) <=> ($config->{$b}{priority} // 999) || $a cmp $b
    } grep {
        my $c = $config->{$_};
        !/^_/ && ref $c eq 'HASH' && defined $c->{database} && $c->{database} eq $database_name
            && ($c->{db_type} // '') !~ /^sqlite$/i
    } keys %$config;

    for my $name (@matching) {
        my $c = $config->{$name};
        my $reason;
        if    ($self->_is_disabled($c))                                   { $reason = 'disabled (discontinued or switched off in config)' }
        elsif (!$c->{db_type} || $c->{db_type} !~ /^(mysql|mariadb|postgresql|postgres|pg)$/i) { $reason = 'Invalid db_type' }
        elsif (!$c->{host} || $c->{host} =~ /^(YOUR_|PLACEHOLDER|EXAMPLE)/i) { $reason = 'Host is placeholder or missing' }
        elsif ($c->{database} =~ /^(YOUR_|PLACEHOLDER|EXAMPLE)/i)         { $reason = 'Database name is placeholder or missing' }
        if (defined $reason) { push @rejected, { name => $name, reason => $reason }; next }
        push @valid, $name;
    }

    my $primary = $valid[0];
    my @eligible;
    for my $name (@valid) {
        if (!defined $primary || $self->_same_server($config, $primary, $name)) {
            push @eligible, $name;
        } else {
            my $c = $config->{$name};
            my $p = $config->{$primary};
            push @rejected, { name => $name, reason => sprintf(
                'different server (%s:%s) than primary %s (%s:%s); fallback only allowed to the same server (set same_server_as to override)',
                $c->{host} // '?', $c->{port} // '?', $primary, $p->{host} // '?', $p->{port} // '?') };
        }
    }
    return { primary => $primary, eligible => \@eligible, rejected => \@rejected };
}

# Text for an admin banner when the connection in use is not the primary; undef when all is normal.
sub selection_warning {
    my ($class, $database_name) = @_;
    my $s = $SELECTION{$database_name} or return undef;
    return undef if $s->{is_primary};
    return sprintf("Database '%s' is NOT on its primary connection. In use: %s (%s:%s%s). Primary: %s (%s:%s) did not answer at startup.",
        $database_name, $s->{name}, $s->{host}, $s->{port}, ($s->{network} ? ", $s->{network}" : ''),
        $s->{primary}, $s->{primary_host}, $s->{primary_port});
}

sub select_connection {
    my ($self, $database_name) = @_;

    $self->_load_config();
    my $config = $self->config;
    $self->_inherit_same_server_settings($config);

    my $plan = $self->plan_candidates($config, $database_name);
    my @failed_attempts;

    $self->logging->log_with_details(undef, 'debug', __FILE__, __LINE__, 'select_connection',
        "RemoteDB Connection Selection for '$database_name' - primary: " . ($plan->{primary} // 'none') .
        "; eligible: " . join(', ', map { "$_ (p" . ($config->{$_}{priority}//999) . ")" } @{$plan->{eligible}}));
    for my $r (@{$plan->{rejected}}) {
        $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, 'select_connection',
            "Not eligible for '$database_name': $r->{name}: $r->{reason}");
    }

    foreach my $conn_name (@{$plan->{eligible}}) {
        my $conn = $config->{$conn_name};
        my $host = $conn->{host} || 'N/A';
        my $port = $conn->{port} || 'N/A';

        $self->logging->log_with_details(undef, 'debug', __FILE__, __LINE__, 'select_connection',
            "Attempting Priority " . ($conn->{priority} // 999) . " ($conn_name): $host:$port");

        if ($self->test_connection($conn_name)) {
            my $connection_info = {
                connection_name => $conn_name,
                config => $conn,
                database_name => $database_name,
            };
            $self->selected_connection->{$database_name} = $connection_info;

            my $is_primary = ($conn_name eq $plan->{primary}) ? 1 : 0;
            my $pc = $config->{ $plan->{primary} };
            $SELECTION{$database_name} = {
                name => $conn_name, host => $host, port => $port, network => $conn->{network},
                is_primary => $is_primary, primary => $plan->{primary},
                primary_host => $pc->{host}, primary_port => $pc->{port}, selected_at => time(),
            };
            if ($is_primary) {
                $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'select_connection',
                    "SUCCESS: Selected connection '$conn_name' (Priority " . ($conn->{priority} // 999) . ") for database '$database_name'");
            } else {
                $self->logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'select_connection',
                    "FALLBACK ACTIVE for '$database_name': primary '$plan->{primary}' ($pc->{host}:$pc->{port}) did not answer; "
                  . "using '$conn_name' ($host:$port), the same server reached another way.");
            }
            return $connection_info;
        }
        push @failed_attempts, {
            connection_name => $conn_name,
            priority => $conn->{priority} // 999,
            reason => "Connection test failed ($host:$port)",
        };
    }

    my $error_msg = "Failed to find working connection for database '$database_name'. Attempted:\n";
    foreach my $attempt (@failed_attempts) {
        $error_msg .= "  Priority " . $attempt->{priority} . " ($attempt->{connection_name}): $attempt->{reason}\n";
    }
    $error_msg .= "Refused (not the same server as primary '" . ($plan->{primary} // 'none') . "'): "
        . join(', ', map { $_->{name} } grep { $_->{reason} =~ /^different server/ } @{$plan->{rejected}}) . "\n"
        if grep { $_->{reason} =~ /^different server/ } @{$plan->{rejected}};
    $error_msg .= "No valid connections available for '$database_name'";

    $self->logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'select_connection', $error_msg);
    die $error_msg;
}

sub get_connection_info {
    my ($self, $database_name) = @_;
    
    if (exists $self->selected_connection->{$database_name}) {
        return $self->selected_connection->{$database_name};
    }
    
    return $self->select_connection($database_name);
}

sub get_user_preferred_connection {
    my ($self, $c, $database_name) = @_;
    
    return undef;
}

sub set_user_preferred_connection {
    my ($self, $c, $database_name, $connection_name) = @_;
    
    $self->_load_config();
    my $config = $self->config;
    
    unless (exists $config->{$connection_name}) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'set_user_preferred_connection',
            "Attempted to set invalid connection preference: $connection_name");
        return 0;
    }
    
    $c->session->{preferred_connection} ||= {};
    $c->session->{preferred_connection}->{$database_name} = $connection_name;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'set_user_preferred_connection',
        "Set user preference for $database_name to $connection_name");
    
    return 1;
}

sub clear_user_preferred_connection {
    my ($self, $c, $database_name) = @_;
    
    if ($c->session->{preferred_connection} && 
        exists $c->session->{preferred_connection}->{$database_name}) {
        delete $c->session->{preferred_connection}->{$database_name};
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'clear_user_preferred_connection',
            "Cleared user preference for $database_name - will use automatic selection");
        return 1;
    }
    
    return 0;
}

sub select_connection_with_preference {
    my ($self, $c, $database_name) = @_;
    
    my $preferred = $self->get_user_preferred_connection($c, $database_name);
    
    if ($preferred) {
        $self->_load_config();
        my $config = $self->config;
        
        if (exists $config->{$preferred} && !$self->_is_disabled($config->{$preferred})) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'select_connection_with_preference',
                "Using user preferred connection '$preferred' for database '$database_name'");
            
            return {
                connection_name => $preferred,
                config => $config->{$preferred},
                database_name => $database_name,
                using_preference => 1,
            };
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'select_connection_with_preference',
                "User preferred connection '$preferred' not found, falling back to automatic selection");
            $self->clear_user_preferred_connection($c, $database_name);
        }
    }
    
    return $self->get_connection_info($database_name);
}

sub get_available_connections_for_database {
    my ($self, $database_name) = @_;
    
    $self->_load_config();
    my $config = $self->config;
    
    my @available = ();
    
    foreach my $conn_name (keys %$config) {
        next if $conn_name =~ /^_/;
        my $conn = $config->{$conn_name};
        next unless ref $conn eq 'HASH';
        
        my $db_field = $conn->{database} || $conn->{database_path};
        if ($db_field && ($db_field eq $database_name || (defined $conn->{db_type} && $conn->{db_type} eq 'sqlite' && $conn_name =~ /\Q$database_name\E/))) {
            push @available, {
                connection_name => $conn_name,
                priority => $conn->{priority} // 999,
                db_type => $conn->{db_type} // 'mysql',
                description => $conn->{description} // '',
                host => $conn->{host} || 'N/A',
                port => $conn->{port} || 'N/A',
            };
        }
    }
    
    @available = sort { $a->{priority} <=> $b->{priority} } @available;
    
    return \@available;
}

sub _secrets_dir {
    my ($self) = @_;
    my $home = $ENV{HOME} || '/home/shanta';
    return "$home/.comserv/secrets/dbi";
}

sub save_connection {
    my ($self, $conn_name, $conn_config) = @_;

    my $dir = $self->_secrets_dir();
    unless (-d $dir) {
        require File::Path;
        File::Path::make_path($dir, { mode => 0700 });
    }

    my $file = "$dir/${conn_name}.json";
    my $data = { $conn_name => $conn_config };

    try {
        open my $fh, '>', $file or die "Cannot write $file: $!";
        print $fh JSON::encode_json($data);
        close $fh;
        chmod 0600, $file;
        $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'save_connection',
            "Saved connection '$conn_name' to $file");
    } catch {
        $self->logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'save_connection',
            "Failed to save connection '$conn_name': $_");
        die $_;
    };

    $self->_load_config();
    my $config = $self->config;
    $config->{$conn_name} = $conn_config;
    $self->config($config);

    return 1;
}

sub remove_connection {
    my ($self, $conn_name) = @_;

    my $file = $self->_secrets_dir() . "/${conn_name}.json";
    if (-f $file) {
        unlink $file or die "Cannot delete $file: $!";
        $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, 'remove_connection',
            "Deleted secrets file for '$conn_name'");
    }

    $self->_load_config();
    my $config = $self->config;
    delete $config->{$conn_name};
    $self->config($config);

    return 1;
}

sub add_connection {
    my ($self, $conn_name, $conn_config) = @_;

    return $self->save_connection($conn_name, $conn_config);
}

sub get_connection {
    my ($self, $c, $conn_name) = @_;
    
    $self->_load_config();
    my $config = $self->config;
    
    unless (exists $config->{$conn_name}) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_connection',
            "Connection '$conn_name' does not exist");
        return;
    }
    
    my $conn_config = $config->{$conn_name};
    my $db_type = $conn_config->{db_type} // 'mysql';
    
    my $dsn;
    my $username = $conn_config->{username} // '';
    my $password = $conn_config->{password} // '';
    
    if ($db_type eq 'sqlite') {
        $dsn = "dbi:SQLite:dbname=" . $conn_config->{database_path};
    } else {
        my $host = $conn_config->{host} // 'localhost';
        my $port = $conn_config->{port} // 3306;
        my $database = $conn_config->{database} // '';

        # The MariaDB driver rejects an explicit port when host is
        # 'localhost' ("port cannot be specified when host is localhost or
        # embedded") and falls back to the unix socket, which then fails
        # because we also passed a port. Route 'localhost' through the TCP
        # loopback address so the port is honoured and the check is honest.
        my $connect_host = ($host eq 'localhost') ? '127.0.0.1' : $host;

        if ($db_type eq 'postgresql') {
            $dsn = "dbi:Pg:dbname=$database;host=$connect_host;port=$port";
        } else {
            # Use MariaDB driver (compatible with MySQL)
            $dsn = "dbi:MariaDB:database=$database;host=$connect_host;port=$port";
        }
    }
    
    try {
        my %connect_attrs = (
            RaiseError => 1,
            PrintError => 0,
            AutoCommit => 1,
        );
        # Add connect timeout to prevent DBI from hanging on unreachable hosts
        if ($db_type eq 'postgresql') {
            $connect_attrs{pg_connect_timeout} = 3;
        } elsif ($db_type ne 'sqlite') {
            $connect_attrs{mariadb_connect_timeout} = 3;
        }
        my $dbh = DBI->connect($dsn, $username, $password, \%connect_attrs);

        $self->{_last_connection_error} = undef;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_connection',
            "Successfully connected to database connection '$conn_name'");
        
        return $dbh;
    } catch {
        $self->{_last_connection_error} = "$_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_connection',
            "Failed to connect to database connection '$conn_name': $_");
        return;
    };
}

sub last_connection_error {
    my ($self) = @_;
    return $self->{_last_connection_error};
}

sub execute_query {
    my ($self, $c, $conn_name, $query, $params) = @_;
    
    my $dbh = $self->get_connection($c, $conn_name);
    unless ($dbh) {
        return;
    }
    
    try {
        my $sth = $dbh->prepare($query);
        $sth->execute(@$params);
        
        if ($query =~ /^\s*SELECT/i) {
            my @results;
            while (my $row = $sth->fetchrow_hashref) {
                push @results, $row;
            }
            return \@results;
        }
        
        return { success => 1, rows_affected => $sth->rows };
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'execute_query',
            "Query execution failed on '$conn_name': $_");
        return { error => $_ };
    };
}

sub list_tables {
    my ($self, $c, $conn_name) = @_;
    
    my $dbh = $self->get_connection($c, $conn_name);
    unless ($dbh) {
        return;
    }
    
    try {
        my @tables = $dbh->tables(undef, undef, '%', 'TABLE');
        return [map { (my $t = $_) =~ s/^.*\.//; $t } @tables];
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'list_tables',
            "Failed to list tables for '$conn_name': $_");
        return;
    };
}

sub get_table_schema {
    my ($self, $c, $conn_name, $table_name) = @_;
    
    my $dbh = $self->get_connection($c, $conn_name);
    unless ($dbh) {
        return;
    }
    
    try {
        my $sth = $dbh->column_info(undef, undef, $table_name, '%');
        my @columns;
        while (my $info = $sth->fetchrow_hashref) {
            push @columns, {
                name     => $info->{COLUMN_NAME},
                type     => $info->{TYPE_NAME},
                nullable => $info->{NULLABLE},
                size     => $info->{COLUMN_SIZE},
            };
        }
        return \@columns;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_table_schema',
            "Failed to get schema for table '$table_name' in '$conn_name': $_");
        return;
    };
}

sub get_schema_comparison_status {
    my ($self, $c) = @_;
    
    my $comparison_status = {
        ency_connection => undef,
        forager_connection => undef,
        status => 'UNKNOWN',
    };
    
    try {
        my $ency_conn = $self->find_database_connection($c, 'ency');
        if ($ency_conn) {
            $comparison_status->{ency_connection} = $ency_conn;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_schema_comparison_status',
                "Found Ency connection: $ency_conn->{connection_name}");
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'get_schema_comparison_status',
                "Could not find Ency database connection");
        }
        
        my $forager_conn = $self->find_database_connection($c, 'shanta_forager');
        if ($forager_conn) {
            $comparison_status->{forager_connection} = $forager_conn;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_schema_comparison_status',
                "Found Forager connection: $forager_conn->{connection_name}");
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'get_schema_comparison_status',
                "Could not find Forager database connection");
        }
        
        if ($ency_conn && $forager_conn) {
            $comparison_status->{status} = 'READY';
        } elsif ($ency_conn || $forager_conn) {
            $comparison_status->{status} = 'PARTIAL';
        } else {
            $comparison_status->{status} = 'UNAVAILABLE';
        }
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_schema_comparison_status',
            "Error during schema comparison status check: $_");
        $comparison_status->{status} = 'ERROR';
        $comparison_status->{error} = $_;
    };
    
    return $comparison_status;
}

sub find_database_connection {
    my ($self, $c, $database_name) = @_;
    
    try {
        return $self->get_connection_info($database_name);
    } catch {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'find_database_connection',
            "Could not find connection for database '$database_name': $_");
        return undef;
    };
}

sub get_schema_comparison_connections {
    my ($self, $c) = @_;
    
    my $comparison_status = $self->get_schema_comparison_status($c);
    
    my $connections = {};
    
    if ($comparison_status->{ency_connection}) {
        my $conn = $comparison_status->{ency_connection};
        
        my ($tables, $table_count) = $self->_get_table_list($conn);
        
        $connections->{$conn->{connection_name}} = {
            connected => 1,
            display_name => "Ency Database",
            database_name => 'ency',
            config_key => $conn->{connection_name},
            host => $conn->{config}->{host} || 'localhost',
            port => $conn->{config}->{port} || 3306,
            tables => $tables,
            table_count => $table_count,
            table_comparisons => $self->_build_table_comparisons($tables, 'ency'),
            connection_info => {
                host => $conn->{config}->{host} || 'localhost',
                port => $conn->{config}->{port} || 3306,
                database => 'ency',
                username => $conn->{config}->{username} || '',
                priority => $conn->{config}->{priority} || 999,
                db_type => $conn->{config}->{db_type} || 'mysql'
            }
        };
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_schema_comparison_connections',
            "Ency database: found $table_count tables");
    }
    
    if ($comparison_status->{forager_connection}) {
        my $conn = $comparison_status->{forager_connection};
        
        my ($tables, $table_count) = $self->_get_table_list($conn);
        
        $connections->{$conn->{connection_name}} = {
            connected => 1,
            display_name => "Forager Database",
            database_name => 'shanta_forager',
            config_key => $conn->{connection_name},
            host => $conn->{config}->{host} || 'localhost',
            port => $conn->{config}->{port} || 3306,
            tables => $tables,
            table_count => $table_count,
            table_comparisons => $self->_build_table_comparisons($tables, 'shanta_forager'),
            connection_info => {
                host => $conn->{config}->{host} || 'localhost',
                port => $conn->{config}->{port} || 3306,
                database => 'shanta_forager',
                username => $conn->{config}->{username} || '',
                priority => $conn->{config}->{priority} || 999,
                db_type => $conn->{config}->{db_type} || 'mysql'
            }
        };
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_schema_comparison_connections',
            "Forager database: found $table_count tables");
    }
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_schema_comparison_connections',
        "Schema comparison connections built: " . scalar(keys %$connections) . " databases available");
    
    return {
        connections => $connections,
        status => $comparison_status
    };
}

sub _get_table_list {
    my ($self, $conn) = @_;
    
    my $tables = [];
    my $table_count = 0;
    
    try {
        my $dbh = $self->_connect_to_database($conn);
        if ($dbh) {
            my $sth = $dbh->prepare("SHOW TABLES");
            $sth->execute();
            
            while (my ($table_name) = $sth->fetchrow_array()) {
                push @$tables, $table_name;
                $table_count++;
            }
            
            $sth->finish();
            $dbh->disconnect();
            
            $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, '_get_table_list',
                "Successfully retrieved $table_count tables from database " . ($conn->{database_name} || $conn->{connection_name}));
        } else {
            $self->logging->log_with_details(undef, 'warn', __FILE__, __LINE__, '_get_table_list',
                "Failed to connect to database " . ($conn->{database_name} || $conn->{connection_name}));
        }
    } catch {
        $self->logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_get_table_list',
            "Error getting table list from " . ($conn->{database_name} || $conn->{connection_name}) . ": $_");
    };
    
    return ($tables, $table_count);
}

sub _build_table_comparisons {
    my ($self, $tables, $database_name) = @_;
    
    my @table_comparisons = ();
    
    foreach my $table_name (@$tables) {
        my $result_file_exists = $self->_check_result_file_exists($table_name, $database_name);
        
        push @table_comparisons, {
            name => $table_name,
            has_result_file => $result_file_exists,
            daname => $database_name,
            differences_count => 0,
            sync_status => $result_file_exists ? 'unknown' : 'missing_result'
        };
    }
    
    $self->logging->log_with_details(undef, 'info', __FILE__, __LINE__, '_build_table_comparisons',
        "Built " . scalar(@table_comparisons) . " table comparisons for $database_name");
    
    return \@table_comparisons;
}

sub _check_result_file_exists {
    my ($self, $table_name, $database_name) = @_;
    
    my $db_dir;
    if ($database_name eq 'ency') {
        $db_dir = 'Ency';
    } elsif ($database_name eq 'shanta_forager') {
        $db_dir = 'Forager';
    } else {
        $db_dir = 'Ency';
    }
    
    my $result_dir = "/home/shanta/PycharmProjects/comserv2/Comserv/lib/Comserv/Model/Schema/$db_dir/Result/";
    
    opendir(my $dh, $result_dir) or return 0;
    my @result_files = grep { /\.pm$/ && -f "$result_dir$_" } readdir($dh);
    closedir($dh);
    
    my %table_mappings = ();
    foreach my $file (@result_files) {
        my $class_name = $file;
        $class_name =~ s/\.pm$//;
        
        $table_mappings{lc($class_name)} = 1;
        
        my $snake_case = $class_name;
        $snake_case =~ s/([A-Z])/_$1/g;
        $snake_case =~ s/^_//;
        $snake_case = lc($snake_case);
        $table_mappings{$snake_case} = 1;
        
        my $plural = lc($class_name) . 's';
        $table_mappings{$plural} = 1;
        
        my $singular = lc($class_name);
        $singular =~ s/s$// if $singular =~ /[^s]s$/;
        $table_mappings{$singular} = 1;
    }
    
    return exists $table_mappings{$table_name} ? 1 : 0;
}

sub _table_name_to_result_class {
    my ($self, $table_name) = @_;
    
    my @words = split /_/, $table_name;
    my $class_name = join('', map { ucfirst(lc($_)) } @words);
    
    return $class_name;
}

sub _connect_to_database {
    my ($self, $conn) = @_;
    
    my $config = $conn->{config};
    my $host = $config->{host};
    my $port = $config->{port} || 3306;
    my $database = $config->{database};
    my $username = $config->{username};
    my $password = $config->{password};
    my $db_type = $config->{db_type} || 'mysql';
    
    my $dsn;
    if ($db_type eq 'sqlite') {
        $dsn = "dbi:SQLite:dbname=$database";
    } elsif ($db_type eq 'postgresql') {
        $dsn = "dbi:Pg:dbname=$database;host=$host;port=$port";
    } else {
        $dsn = "dbi:mysql:database=$database;host=$host;port=$port";
    }
    
    try {
        my $dbh = DBI->connect($dsn, $username, $password, {
            RaiseError => 1,
            PrintError => 0,
            AutoCommit => 1,
        });
        
        return $dbh;
    } catch {
        $self->logging->log_with_details(undef, 'error', __FILE__, __LINE__, '_connect_to_database',
            "Failed to connect to database $database: $_");
        return undef;
    };
}

sub check_database_status {
    my ($self, $conn_name) = @_;

    $self->_load_config();
    my $all = $self->get_all_connections();

    unless (exists $all->{$conn_name}) {
        return { ok => 0, error => "Connection '$conn_name' not found" };
    }

    my $cfg = $all->{$conn_name}{config};
    my $dbh;
    eval { $dbh = $self->_connect_to_database($all->{$conn_name}) };
    if ($@ || !$dbh) {
        return {
            ok      => 0,
            error   => $@ || 'Connection failed',
            host    => $cfg->{host},
            port    => $cfg->{port},
            database => $cfg->{database},
        };
    }

    my ($table_count, $view_count, $db_exists) = (0, 0, 0);
    eval {
        my $row = $dbh->selectrow_arrayref(
            "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = ? AND table_type = 'BASE TABLE'",
            undef, $cfg->{database}
        );
        $table_count = $row ? ($row->[0] // 0) : 0;

        my $vrow = $dbh->selectrow_arrayref(
            "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = ? AND table_type = 'VIEW'",
            undef, $cfg->{database}
        );
        $view_count = $vrow ? ($vrow->[0] // 0) : 0;
        $db_exists  = 1;
    };
    $dbh->disconnect();

    return {
        ok          => 1,
        database    => $cfg->{database},
        host        => $cfg->{host},
        port        => $cfg->{port},
        table_count => $table_count,
        view_count  => $view_count,
        db_exists   => $db_exists,
        empty       => ($table_count == 0),
    };
}

sub migrate_database {
    my ($self, $source_name, $target_name, $opts) = @_;
    $opts //= {};
    my $schema_only = $opts->{schema_only} // 0;
    my $truncate    = $opts->{truncate}     // 0;

    $self->_load_config();
    my $all = $self->get_all_connections();

    return (0, [], "Source connection '$source_name' not found")
        unless exists $all->{$source_name};
    return (0, [], "Target connection '$target_name' not found")
        unless exists $all->{$target_name};

    my $src_dbh = $self->_connect_to_database($all->{$source_name});
    return (0, [], "Cannot connect to source '$source_name'") unless $src_dbh;

    my $tgt_db   = $all->{$target_name}{config}{database} // '';
    my $src_type = lc($all->{$source_name}{config}{db_type} // 'mysql');
    my $tgt_type = lc($all->{$target_name}{config}{db_type} // 'mysql');

    my $tgt_dbh;
    unless ($tgt_type eq 'postgresql') {
        my $no_db_conn = { %{$all->{$target_name}} };
        $no_db_conn->{config} = { %{$all->{$target_name}{config}}, database => '' };
        $tgt_dbh = $self->_connect_to_database($no_db_conn);
        if ($tgt_dbh) {
            eval { $tgt_dbh->do("CREATE DATABASE IF NOT EXISTS `$tgt_db` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci") };
            eval { $tgt_dbh->do("USE `$tgt_db`") };
        }
    }
    $tgt_dbh //= $self->_connect_to_database($all->{$target_name});
    unless ($tgt_dbh) {
        $src_dbh->disconnect();
        return (0, [], "Cannot connect to target '$target_name'");
    }

    my @tables;
    my @views;
    eval {
        my $sth = $src_dbh->prepare("SHOW FULL TABLES WHERE Table_type = 'BASE TABLE'");
        $sth->execute();
        while (my ($t) = $sth->fetchrow_array()) {
            push @tables, $t;
        }
        my $vsth = $src_dbh->prepare("SHOW FULL TABLES WHERE Table_type = 'VIEW'");
        $vsth->execute();
        while (my ($v) = $vsth->fetchrow_array()) {
            push @views, $v;
        }
    };
    if ($@) {
        $src_dbh->disconnect();
        $tgt_dbh->disconnect();
        return (0, [], "Failed to list source tables: $@");
    }
    unless (@tables || @views) {
        $src_dbh->disconnect();
        $tgt_dbh->disconnect();
        return (0, [], "No tables or views found in source database");
    }

    my @results;
    my $overall_ok = 1;

    foreach my $table (@tables) {
        my $result = { table => $table, schema_ok => 0, rows => 0, error => '' };

        eval {
            my $row = $src_dbh->selectrow_arrayref("SHOW CREATE TABLE `$table`");
            my $create = $row->[1];
            $create =~ s/^CREATE TABLE /CREATE TABLE IF NOT EXISTS /;
            $tgt_dbh->do($create);
            $result->{schema_ok} = 1;
        };
        if ($@) {
            $result->{error} = "Schema: $@";
            $overall_ok = 0;
            push @results, $result;
            next;
        }

        unless ($schema_only) {
            eval {
                $tgt_dbh->do("TRUNCATE TABLE `$table`") if $truncate;
                my $sth = $src_dbh->prepare("SELECT * FROM `$table`");
                $sth->execute();
                my $count = 0;
                $tgt_dbh->begin_work();
                while (my $row = $sth->fetchrow_hashref()) {
                    my @cols = keys %$row;
                    my $col_list    = join(',', map { "`$_`" } @cols);
                    my $placeholders = join(',', ('?') x scalar @cols);
                    $tgt_dbh->do(
                        "INSERT IGNORE INTO `$table` ($col_list) VALUES ($placeholders)",
                        undef, @{$row}{@cols}
                    );
                    $count++;
                    if ($count % 500 == 0) {
                        $tgt_dbh->commit();
                        $tgt_dbh->begin_work();
                    }
                }
                $tgt_dbh->commit();
                $result->{rows} = $count;
            };
            if ($@) {
                eval { $tgt_dbh->rollback() };
                $result->{error} .= "Data: $@";
                $overall_ok = 0;
            }
        }

        push @results, $result;
    }

    foreach my $view (@views) {
        my $result = { table => "$view (view)", schema_ok => 0, rows => 0, error => '' };
        eval {
            my $row = $src_dbh->selectrow_arrayref("SHOW CREATE VIEW `$view`");
            my $create = $row->[1];
            $tgt_dbh->do("DROP VIEW IF EXISTS `$view`");
            $tgt_dbh->do($create);
            $result->{schema_ok} = 1;
        };
        if ($@) {
            $result->{error} = "View: $@";
            $overall_ok = 0;
        }
        push @results, $result;
    }

    $src_dbh->disconnect();
    $tgt_dbh->disconnect();

    return ($overall_ok, \@results, '');
}

__PACKAGE__->meta->make_immutable;
1;