package Comserv::Controller::Admin::SchemaComparison;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)

BEGIN { extends 'Catalyst::Controller'; }

use Try::Tiny;
use JSON qw(decode_json);
use Comserv::Util::Logging;
use Comserv::Util::AdminAuth;
use Comserv::Util::SqlIdent;
use Comserv::Util::DatabaseEnv;
use Data::Dumper;
use POSIX qw(WNOHANG);
use File::Slurp qw(read_file write_file);
use File::Basename qw(dirname basename);
use File::Path qw(make_path);
use File::Spec;
use File::Find;
use Comserv::Util::Schema::ResultParser;
use Comserv::Util::Schema::Equivalence;
use Comserv::Util::Schema::Inspector;
use Comserv::Util::DatabaseCompare;
use DBI;

sub begin :Private {
    my ($self, $c) = @_;

    my $username = $c->session->{username} // '';
    my $roles    = $c->session->{roles}    || [];
    my @role_list = ref($roles) eq 'ARRAY' ? @$roles : split /,/, $roles;
    my $has_admin = grep { lc($_) eq 'admin' } @role_list;

    return 1 if $has_admin;
    return 1 if $username && $username ne 'Guest';

    my $is_ajax = ($c->req->header('X-Requested-With') // '') eq 'XMLHttpRequest'
               || ($c->req->content_type // '') =~ m{application/json}i;

    if ($is_ajax || $c->req->method ne 'GET') {
        $c->response->status(401);
        $c->stash(json => { success => 0, error => 'Not authenticated. Please log in first.' });
        $c->forward('View::JSON');
        $c->detach;
        return;
    }

    $c->flash->{error_msg} = 'Please log in as an administrator to access schema comparison.';
    $c->res->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
    $c->detach;
}

sub admin_auth {
    my ($self) = @_;
    return Comserv::Util::AdminAuth->new();
}

sub logging {
    my ($self) = @_;
    return Comserv::Util::Logging->new();
}

sub database_env {
    my ($self) = @_;
    return Comserv::Util::DatabaseEnv->new();
}

# Map database name (e.g. 'ency_production', 'forager_staging', 'ency') to schema type
sub _resolve_schema_name {
    my ($self, $database) = @_;
    return 'forager' if lc($database // '') =~ /forager/;
    return 'ency';
}

# Map schema name to Catalyst model name
sub _schema_to_model_name {
    my ($self, $schema_name) = @_;
    return $schema_name eq 'forager' ? 'DBForager' : 'DBEncy';
}

# True when config (or bare type string) is PostgreSQL.
# Schema-compare must not run MySQL-only SQL (SELECT DATABASE(), SHOW TABLES, …)
# on a Pg handle — that is error-audit #2322 (function database() does not exist).
sub _is_postgresql {
    my ($self, $cfg_or_type) = @_;
    my $t = ref($cfg_or_type) eq 'HASH'
        ? ($cfg_or_type->{db_type} // $cfg_or_type->{type} // '')
        : ($cfg_or_type // '');
    return 1 if lc($t) =~ /^(postgresql|postgres|pg)$/;
    return 0;
}

# current catalog name — DATABASE() is MySQL-only; PG uses current_database().
sub _dbh_current_database {
    my ($self, $dbh, $is_pg) = @_;
    return undef unless $dbh;
    my $sql = $is_pg ? 'SELECT current_database()' : 'SELECT DATABASE()';
    my ($name) = eval { $dbh->selectrow_array($sql) };
    return $name;
}

# List base tables. MySQL: SHOW TABLES. PG: pg_tables (exclude system schemas).
sub _dbh_list_tables {
    my ($self, $dbh, $is_pg) = @_;
    return () unless $dbh;
    my @tables;
    if ($is_pg) {
        my $sth = $dbh->prepare(q{
            SELECT tablename
              FROM pg_catalog.pg_tables
             WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
             ORDER BY 1
        });
        $sth->execute();
        while (my ($n) = $sth->fetchrow_array) {
            push @tables, $n;
        }
        $sth->finish;
    }
    else {
        my $sth = $dbh->prepare('SHOW TABLES');
        $sth->execute();
        while (my ($n) = $sth->fetchrow_array) {
            push @tables, $n;
        }
        $sth->finish;
    }
    return @tables;
}

# Approximate row_count + size_kb for one table.
# MySQL: information_schema.tables (table_schema = catalog).
# PG: pg_class.reltuples + pg_total_relation_size (schemaname public preferred).
sub _dbh_table_stats {
    my ($self, $dbh, $db_name, $tname, $is_pg) = @_;
    my ($row_count, $size_kb) = (0, 0);
    return ($row_count, $size_kb) unless $dbh && defined $tname && length $tname;
    if ($is_pg) {
        eval {
            my $sth = $dbh->prepare(q{
                SELECT COALESCE(c.reltuples, 0)::bigint AS row_est,
                       ROUND(pg_total_relation_size(
                           quote_ident(n.nspname) || '.' || quote_ident(c.relname)
                       ) / 1024.0, 1) AS size_kb
                  FROM pg_catalog.pg_class c
                  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                 WHERE c.relkind = 'r'
                   AND c.relname = ?
                   AND n.nspname NOT IN ('pg_catalog', 'information_schema')
                 ORDER BY CASE WHEN n.nspname = 'public' THEN 0 ELSE 1 END
                 LIMIT 1
            });
            $sth->execute($tname);
            ($row_count, $size_kb) = $sth->fetchrow_array;
            $sth->finish;
        };
    }
    else {
        eval {
            my $sth = $dbh->prepare(q{
                SELECT table_rows,
                       ROUND((data_length + index_length) / 1024, 1) AS size_kb
                  FROM information_schema.tables
                 WHERE table_schema = ? AND table_name = ?
            });
            $sth->execute($db_name, $tname);
            ($row_count, $size_kb) = $sth->fetchrow_array;
            $sth->finish;
        };
    }
    return ($row_count || 0, $size_kb || 0);
}

# Catalog-wide table count + rough size (server card / db list).
sub _dbh_catalog_stats {
    my ($self, $dbh, $db_name, $is_pg) = @_;
    my ($table_count, $size_kb) = (0, 0);
    return ($table_count, $size_kb) unless $dbh;
    if ($is_pg) {
        eval {
            my $sth = $dbh->prepare(q{
                SELECT COUNT(*)
                  FROM pg_catalog.pg_tables
                 WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
            });
            $sth->execute();
            ($table_count) = $sth->fetchrow_array;
            $sth->finish;

            $sth = $dbh->prepare(q{
                SELECT ROUND(COALESCE(SUM(pg_total_relation_size(
                           quote_ident(n.nspname) || '.' || quote_ident(c.relname)
                       )), 0) / 1024.0, 1)
                  FROM pg_catalog.pg_class c
                  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                 WHERE c.relkind = 'r'
                   AND n.nspname NOT IN ('pg_catalog', 'information_schema')
            });
            $sth->execute();
            ($size_kb) = $sth->fetchrow_array;
            $sth->finish;
        };
    }
    else {
        eval {
            my $sth = $dbh->prepare(
                'SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = ?'
            );
            $sth->execute($db_name);
            ($table_count) = $sth->fetchrow_array;
            $sth->finish;

            $sth = $dbh->prepare(q{
                SELECT ROUND(SUM(data_length + index_length) / 1024, 1)
                  FROM information_schema.tables
                 WHERE table_schema = ?
            });
            $sth->execute($db_name);
            ($size_kb) = $sth->fetchrow_array;
            $sth->finish;
        };
    }
    return ($table_count || 0, $size_kb || 0);
}

# Column definitions for field compare. MySQL SHOW FULL COLUMNS;
# PG information_schema.columns (+ udt_name).
sub _dbh_list_columns {
    my ($self, $dbh, $table_name, $is_pg) = @_;
    my %db_columns;
    return %db_columns unless $dbh && defined $table_name && length $table_name;
    if ($is_pg) {
        eval {
            my $sth = $dbh->prepare(q{
                SELECT column_name,
                       udt_name,
                       character_maximum_length,
                       numeric_precision,
                       numeric_scale,
                       is_nullable,
                       column_default
                  FROM information_schema.columns
                 WHERE table_schema = 'public'
                   AND table_name = ?
                 ORDER BY ordinal_position
            });
            $sth->execute($table_name);
            while (my $row = $sth->fetchrow_hashref) {
                my $dt = $row->{udt_name} // '';
                my $size = '';
                if (defined $row->{character_maximum_length}) {
                    $size = '(' . $row->{character_maximum_length} . ')';
                }
                elsif (defined $row->{numeric_precision}) {
                    $size = defined $row->{numeric_scale}
                        ? '(' . $row->{numeric_precision} . ',' . $row->{numeric_scale} . ')'
                        : '(' . $row->{numeric_precision} . ')';
                }
                my $def = $row->{column_default};
                # strip PG cast suffix like 'foo'::character varying
                $def =~ s/::[\w\s]+$// if defined $def;
                $db_columns{ lc($row->{column_name}) } = {
                    name          => $row->{column_name},
                    data_type     => $dt,
                    size          => $size,
                    is_nullable   => ($row->{is_nullable} // 'YES') eq 'NO' ? 'NO' : 'YES',
                    default_value => $def,
                    extra         => '',
                    comment       => '',
                };
            }
            $sth->finish;
        };
    }
    else {
        eval {
            my $qt = $dbh->quote_identifier($table_name);
            my $sth = $dbh->prepare("SHOW FULL COLUMNS FROM $qt");
            $sth->execute();
            while (my $row = $sth->fetchrow_hashref) {
                my $type_raw = $row->{Type} // '';
                my ($data_type, $size) = $type_raw =~ /^(\w+)(\([^)]+\))?/;
                $size //= '';
                if ($data_type && $data_type =~ /^(enum|set)$/i) {
                    $data_type = $type_raw;
                    $size      = '';
                }
                $db_columns{ lc($row->{Field}) } = {
                    name          => $row->{Field},
                    data_type     => $data_type // $type_raw,
                    size          => $size,
                    is_nullable   => ($row->{Null} // 'YES') eq 'NO' ? 'NO' : 'YES',
                    default_value => $row->{Default},
                    extra         => $row->{Extra} // '',
                    comment       => $row->{Comment} // '',
                };
            }
            $sth->finish;
        };
    }
    return %db_columns;
}

# Get a fresh DB connection via RemoteDB — uses highest-priority connection for the selected database
# Audit #2378: never DBI-connect as username '' (DatabaseCredentials is often
# missing; the old die interpolated "admin user ''"). Prefer a named *_admin
# JSON slot / env admin user via a direct DBI connect so RemoteDB::_load_config
# cannot discard an in-memory username override.
sub _get_fresh_dbh {
    my ($self, $c, $database, $require_admin) = @_;
    require Comserv::Model::RemoteDB;
    my $remote_db = Comserv::Model::RemoteDB->new();
    $remote_db->config({});
    my $all_conns = $remote_db->get_all_connections();

    my @group_conns = grep {
        my $cfg = $all_conns->{$_}{config};
        (lc($cfg->{database} // '') eq lc($database))
    } keys %$all_conns;

    @group_conns = sort {
        ($all_conns->{$a}{priority} // 999) <=> ($all_conns->{$b}{priority} // 999)
        || $a cmp $b
    } @group_conns;

    unless (@group_conns) {
        die "No connection found for database '$database'";
    }

    my ($admin_user, $admin_pass, $admin_src) =
        $self->_resolve_admin_creds($all_conns, $database);

    my $last_admin_err = '';
    if ($admin_user && $admin_pass) {
        for my $conn_name (@group_conns) {
            my $cfg = $all_conns->{$conn_name}{config} || {};
            my $dbh = $self->_dbi_connect_as($cfg, $admin_user, $admin_pass);
            if ($dbh) {
                $c->stash->{schema_compare_ddl_user}   = $admin_user;
                $c->stash->{schema_compare_ddl_source} = $admin_src;
                $self->logging->log_with_details(
                    $c, 'info', __FILE__, __LINE__, '_get_fresh_dbh',
                    "DDL connect to '$database' as '$admin_user' via $admin_src ($conn_name)"
                );
                return $dbh;
            }
            $last_admin_err = $DBI::errstr // '';
        }
        if ($require_admin) {
            die "DDL refused to fall back from admin user '$admin_user' ($admin_src) "
              . "for '$database'. Last connect error: "
              . ($last_admin_err || 'none')
              . ". The application user is not used for CREATE/ALTER.";
        }
        $self->logging->log_with_details(
            $c, 'warn', __FILE__, __LINE__, '_get_fresh_dbh',
            "Admin login '$admin_user' ($admin_src) failed for '$database'; falling back to ordinary connections"
        );
    }
    else {
        if ($require_admin) {
            die "DDL refused: no admin DB user configured for '$database' "
              . "(DatabaseCredentials/env/JSON *_admin empty). "
              . "The application user is not used for CREATE/ALTER.";
        }
        $self->logging->log_with_details(
            $c, 'warn', __FILE__, __LINE__, '_get_fresh_dbh',
            "No admin DB user configured for '$database' (DatabaseCredentials/env/JSON *_admin empty); using ordinary connection"
        );
    }

    # Read paths (DESCRIBE / information_schema) and last-resort DDL: any live slot.
    my ($dbh, $used_conn) = $self->_pick_live_connection(
        $remote_db, $all_conns, \@group_conns, $database
    );

    unless ($dbh) {
        my $tried = join(', ', map {
            sprintf('%s(%s)', $_, ($all_conns->{$_}{config}{username} // '?'))
        } @group_conns);
        my $admin_note = ($admin_user && $admin_pass)
            ? "admin '$admin_user' via $admin_src also failed"
            : 'no non-empty admin user (do not connect as \'\')';
        die "Failed to connect to database '$database' for schema-compare. "
          . "$admin_note. Tried connections (priority order): $tried. "
          . "Last DBI error: " . ($remote_db->last_connection_error // 'none recorded');
    }

    $c->stash->{schema_compare_ddl_user} =
        $all_conns->{$used_conn}{config}{username} // '';
    $c->stash->{schema_compare_ddl_source} = "remotedb:$used_conn";

    return $dbh;
}

# Returns ($user, $pass, $source). Never returns a defined user with empty name.
sub _resolve_admin_creds {
    my ($self, $all_conns, $database) = @_;

    my $u = eval { Comserv::Util::DatabaseCredentials->admin_user };
    my $p = eval { Comserv::Util::DatabaseCredentials->admin_password };
    $u = defined $u ? $u : '';
    $p = defined $p ? $p : '';
    $u =~ s/^\s+|\s+$//g;
    if ($u ne '' && $p ne '') {
        return ($u, $p, 'DatabaseCredentials');
    }

    $u = $ENV{COMSERV_DB_ADMIN_USER} // '';
    $p = $ENV{COMSERV_DB_ADMIN_PASS} // $ENV{COMSERV_DB_ADMIN_PASSWORD} // '';
    $u =~ s/^\s+|\s+$//g;
    if ($u ne '' && $p ne '') {
        return ($u, $p, 'env');
    }

    my @admin_slots = grep {
        my $cfg = $all_conns->{$_}{config} || {};
        (lc($cfg->{database} // '') eq lc($database // ''))
        && (
            ($_ =~ /_admin$/i)
            || lc($cfg->{username} // '') eq 'comserv_admin'
        )
        && length($cfg->{username} // '')
        && length($cfg->{password} // '')
    } keys %$all_conns;

    @admin_slots = sort {
        ($all_conns->{$a}{priority} // 999) <=> ($all_conns->{$b}{priority} // 999)
        || $a cmp $b
    } @admin_slots;

    if (@admin_slots) {
        my $cfg = $all_conns->{ $admin_slots[0] }{config};
        return ($cfg->{username}, $cfg->{password}, "json:$admin_slots[0]");
    }

    return ('', '', 'none');
}

sub _dbi_connect_as {
    my ($self, $cfg, $user, $pass) = @_;
    return unless $cfg && $user && length $user;
    $pass = '' unless defined $pass;

    my $host = $cfg->{host} || '127.0.0.1';
    my $port = $cfg->{port} || ($self->_is_postgresql($cfg) ? 5432 : 3306);
    my $db   = $cfg->{database} || '';
    return unless $db;

    my $dsn;
    my %attr = (RaiseError => 0, PrintError => 0, AutoCommit => 1);
    if ($self->_is_postgresql($cfg)) {
        $dsn = "dbi:Pg:dbname=$db;host=$host;port=$port";
        $attr{pg_connect_timeout} = 5;
    }
    else {
        $dsn = "dbi:mysql:database=$db;host=$host;port=$port";
        $attr{mysql_connect_timeout} = 5;
    }

    return DBI->connect($dsn, $user, $pass, \%attr);
}

sub _write_result_file_safe {
    my ($self, $result_file_path, $content) = @_;
    my $tmpfile = $result_file_path . '.syntaxcheck.tmp';
    write_file($tmpfile, $content);

    # Run the syntax check under an alarm so a misbehaving `perl -c` can never
    # wedge the web worker (a hung worker is what surfaced to users as a bare
    # "NetworkError" on the schema-compare page).
    my $check = '';
    eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm(15);
        $check = `perl -c "$tmpfile" 2>&1`;
        alarm(0);
    };
    my $alarm_err = $@;
    alarm(0);
    unlink $tmpfile;

    if ($alarm_err && $alarm_err =~ /timeout/) {
        die "Generated code could not be syntax-checked in time (the check timed out). "
          . "The Result file was NOT modified. Please retry; if this persists, check the server.";
    }
    unless ($check =~ /syntax OK/) {
        die "Generated code failed Perl syntax check — file NOT written.\n"
          . "Error: $check";
    }
    write_file($result_file_path, $content);
    return 1;
}

sub validate_database_environment {
    my ($self, $c, $database_environment, $allow_production) = @_;
    
    $allow_production //= 0;
    
    unless ($database_environment) {
        return { valid => 1, environment => $self->database_env->get_active_environment($c) };
    }
    
    unless ($self->database_env->validate_environment($database_environment)) {
        return { valid => 0, error => "Invalid database environment: $database_environment" };
    }
    
    if ($database_environment eq 'production' && !$allow_production) {
        my $metadata = $self->database_env->get_environment_metadata('production');
        return { 
            valid => 0, 
            error => "Production database modifications require explicit confirmation",
            warning_level => $metadata->{warning_level}
        };
    }
    
    return { valid => 1, environment => $database_environment };
}

sub sync_table_to_result :Path('/schema-comparison/sync_table_to_result') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'sync_table_to_result',
        "Starting sync_table_to_result action");
    
    {
        my $ok    = $self->admin_auth->check_admin_access($c, 'sync_table_to_result');
        my $roles = $c->session->{roles} || [];
        $ok ||= (ref($roles) eq 'ARRAY' && grep { lc($_) eq 'admin' } @$roles);
        $ok ||= (!ref($roles) && $roles =~ /\badmin\b/i);
        $ok ||= $c->session->{is_admin};
        unless ($ok) {
            $c->response->status(403);
            $c->stash(json => { success => 0, error => 'Access denied' });
            $c->forward('View::JSON');
            return;
        }
    }
    
    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $field_name = $json_data->{field_name};
    my $database = $json_data->{database};
    my $database_environment = $json_data->{database_environment};
    
    unless ($table_name && $field_name && $database) {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Missing required parameters: table_name, field_name, database' });
        $c->forward('View::JSON');
        return;
    }
    
    my $env_validation = $self->validate_database_environment($c, $database_environment, 1);
    unless ($env_validation->{valid}) {
        $c->response->status(400);
        $c->stash(json => { 
            success => 0, 
            error => $env_validation->{error}
        });
        $c->forward('View::JSON');
        return;
    }
    
    my $active_env = $env_validation->{environment};
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'sync_table_to_result',
        "Syncing from database environment: $active_env");
    
    try {
        my $table_field_info = $self->get_table_field_info($c, $table_name, $field_name, $database);
        my $result = $self->update_result_field_from_table($c, $table_name, $field_name, $database, $table_field_info);
        
        $c->stash(json => {
            success => 1,
            message => "Successfully synced table field '$field_name' to result file (from environment: $active_env)",
            field_info => $table_field_info,
            database_environment => $active_env
        });
        
    } catch {
        my $error = "Error syncing table to result: $_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'sync_table_to_result', $error);
        
        $c->response->status(500);
        $c->stash(json => { success => 0, error => $error });
    };
    
    $c->forward('View::JSON');
}

sub sync_primary_key_to_result :Path('/schema-comparison/sync_primary_key_to_result') :Args(0) {
    my ($self, $c) = @_;
    
    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $database = $json_data->{database};
    
    try {
        my $table_schema;
        if ($database eq 'ency') {
            $table_schema = $self->get_ency_table_schema($c, $table_name);
        } elsif ($database eq 'forager') {
            $table_schema = $self->get_forager_table_schema($c, $table_name);
        }
        
        my $pks = $table_schema->{primary_keys} || [];
        my $pk_list = join(', ', map { "'$_'" } @$pks);
        
        my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
        my $table_key = lc($table_name);
        my $result_file_path = $result_table_mapping->{$table_key}->{result_path};
        
        my $content = read_file($result_file_path);
        
        if ($content =~ /__PACKAGE__->set_primary_key\s*\(.*?\)\s*;/s) {
            $content =~ s/__PACKAGE__->set_primary_key\s*\(.*?\)\s*;/__PACKAGE__->set_primary_key($pk_list);/s;
        } else {
            # Add after add_columns
            if ($content =~ /(__PACKAGE__->add_columns\s*\(.*?\)\s*;)/s) {
                my $match = $1;
                $content =~ s/\Q$match\E/$match\n\n__PACKAGE__->set_primary_key($pk_list);/s;
            } else {
                die "Could not find add_columns block to insert primary key";
            }
        }
        
        $self->_write_result_file_safe($result_file_path, $content);
        
        $c->stash(json => {
            success => 1,
            message => "Successfully synced primary key for table '$table_name' to result file"
        });
        
    } catch {
        $c->response->status(500);
        $c->stash(json => { success => 0, error => "Error syncing primary key: $_" });
    };
    
    $c->forward('View::JSON');
}

sub sync_primary_key_to_table :Path('/schema-comparison/sync_primary_key_to_table') :Args(0) {
    my ($self, $c) = @_;

    # begin() admits any logged-in account, but this rewrites a table's primary
    # key, so require admin the same way remove_field_from_table does.
    unless ($self->admin_auth->check_admin_access($c, 'sync_primary_key_to_table')) {
        $c->response->status(403);
        $c->stash(json => { success => 0, error => 'Access denied' });
        $c->forward('View::JSON');
        return;
    }

    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $database = $json_data->{database};
    
    my $safe_table = Comserv::Util::SqlIdent::check($table_name);
    unless (defined $safe_table) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sync_primary_key_to_table',
            "rejected identifier: " . ($table_name // 'undef'));
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Invalid identifier: table_name must be a plain SQL identifier' });
        $c->forward('View::JSON');
        return;
    }

    try {
        my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
        my $table_key = lc($table_name);
        my $result_file_path = $result_table_mapping->{$table_key}->{result_path};
        
        my $result_schema = Comserv::Util::Schema::ResultParser->new->get_result_file_schema($result_file_path);
        my $pks = $result_schema->{primary_keys} || [];
        
        die "No primary keys found in Result file" unless @$pks;
        
        my $pk_list = join(', ', @$pks);
        
        my $dbh = $self->_get_fresh_dbh($c, $database);
        
        # Try to drop existing PK first, ignore error if none exists
        eval { $dbh->do("ALTER TABLE $safe_table DROP PRIMARY KEY") };
        
        # Add new PK
        my $sql = "ALTER TABLE $safe_table ADD PRIMARY KEY ($pk_list)";
        $dbh->do($sql);
        
        $c->stash(json => {
            success => 1,
            message => "Successfully synced primary key from result to table '$table_name'",
            sql => $sql
        });
        
    } catch {
        $c->response->status(500);
        $c->stash(json => { success => 0, error => "Error syncing primary key to table: $_" });
    };
    
    $c->forward('View::JSON');
}

sub sync_unique_constraint_to_table :Path('/schema-comparison/sync_unique_constraint_to_table') :Args(0) {
    my ($self, $c) = @_;

    # begin() admits any logged-in account, but this adds or drops a unique
    # constraint, so require admin the same way remove_field_from_table does.
    unless ($self->admin_auth->check_admin_access($c, 'sync_unique_constraint_to_table')) {
        $c->response->status(403);
        $c->stash(json => { success => 0, error => 'Access denied' });
        $c->forward('View::JSON');
        return;
    }

    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $database = $json_data->{database};
    my $constraint_name = $json_data->{constraint_name};
    
    my $safe_table = Comserv::Util::SqlIdent::check($table_name);
    unless (defined $safe_table) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sync_unique_constraint_to_table',
            "rejected identifier: " . ($table_name // 'undef'));
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Invalid identifier: table_name must be a plain SQL identifier' });
        $c->forward('View::JSON');
        return;
    }

    try {
        my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
        my $table_key = lc($table_name);
        my $result_file_path = $result_table_mapping->{$table_key}->{result_path};
        
        my $result_schema = Comserv::Util::Schema::ResultParser->new->get_result_file_schema($result_file_path);
        my ($constraint) = grep { ($_->{name} || 'unnamed') eq $constraint_name } @{$result_schema->{unique_constraints} || []};
        
        die "Constraint '$constraint_name' not found in Result file" unless $constraint;
        
        my $cols_list = join(', ', @{$constraint->{columns}});
        
        my $dbh = $self->_get_fresh_dbh($c, $database);
        
        # Constraint name and columns come from Result files: validate before interpolating.
        my $safe_constraint = Comserv::Util::SqlIdent::check($constraint_name);
        my $safe_cols       = Comserv::Util::SqlIdent::check($cols_list);
        unless (defined $safe_constraint && defined $safe_cols) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'sync_unique_constraint_to_table',
                "rejected identifier: $table_name.$constraint_name ($cols_list)");
            die "Invalid identifier: constraint name/columns must be plain SQL identifiers\n";
        }

        # Try to drop existing index first, ignore error if none exists
        eval { $dbh->do("ALTER TABLE $safe_table DROP INDEX $safe_constraint") };
        
        # Add new constraint
        my $sql = "ALTER TABLE $safe_table ADD CONSTRAINT $safe_constraint UNIQUE ($safe_cols)";
        $dbh->do($sql);
        
        $c->stash(json => {
            success => 1,
            message => "Successfully synced unique constraint '$constraint_name' from result to table",
            sql => $sql
        });
        
    } catch {
        $c->response->status(500);
        $c->stash(json => { success => 0, error => "Error syncing unique constraint to table: $_" });
    };
    
    $c->forward('View::JSON');
}

sub sync_unique_constraint_to_result :Path('/schema-comparison/sync_unique_constraint_to_result') :Args(0) {
    my ($self, $c) = @_;
    
    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $database = $json_data->{database};
    my $constraint_name = $json_data->{constraint_name};
    
    try {
        my $table_schema;
        if ($database eq 'ency') {
            $table_schema = $self->get_ency_table_schema($c, $table_name);
        } elsif ($database eq 'forager') {
            $table_schema = $self->get_forager_table_schema($c, $table_name);
        }
        
        # Match by name first; for 'unnamed' also match by column set (MySQL auto-naming)
        my ($constraint) = grep { ($_->{name} || 'unnamed') eq $constraint_name } @{$table_schema->{unique_constraints} || []};
        unless ($constraint && $constraint_name eq 'unnamed') {
            # Also try column-based match when constraint_name is 'unnamed'
            if ($constraint_name eq 'unnamed') {
                ($constraint) = @{$table_schema->{unique_constraints} || []};
            }
        }
        die "Constraint '$constraint_name' not found in database" unless $constraint;
        
        my $cols_list = '[' . join(', ', map { "'$_'" } @{$constraint->{columns}}) . ']';
        # Use unnamed format (no name) when constraint_name is 'unnamed' or matches a column name
        my $is_unnamed = ($constraint_name eq 'unnamed')
            || (grep { $_ eq $constraint_name } @{$constraint->{columns}});
        my $new_call = $is_unnamed
            ? "__PACKAGE__->add_unique_constraint($cols_list);"
            : "__PACKAGE__->add_unique_constraint('$constraint_name' => $cols_list);";
        
        my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
        my $table_key = lc($table_name);
        my $result_file_path = $result_table_mapping->{$table_key}->{result_path};
        
        my $content = read_file($result_file_path);
        
        # Try to replace existing: named format
        if (!$is_unnamed && $content =~ /__PACKAGE__->add_unique_constraint\s*\(\s*['"]\Q$constraint_name\E['"]\s*=>\s*\[.*?\]\s*\)\s*;/s) {
            $content =~ s/__PACKAGE__->add_unique_constraint\s*\(\s*['"]\Q$constraint_name\E['"]\s*=>\s*\[.*?\]\s*\)\s*;/$new_call/s;
        # Try to replace existing: unnamed format (no name argument)
        } elsif ($is_unnamed && $content =~ /__PACKAGE__->add_unique_constraint\s*\(\s*\[.*?\]\s*\)\s*;/s) {
            $content =~ s/__PACKAGE__->add_unique_constraint\s*\(\s*\[.*?\]\s*\)\s*;/$new_call/s;
        } else {
            # Insert after set_primary_key or add_columns
            if ($content =~ /(__PACKAGE__->set_primary_key\s*\(.*?\)\s*;)/s) {
                my $match = $1;
                $content =~ s/\Q$match\E/$match\n$new_call/s;
            } elsif ($content =~ /(__PACKAGE__->add_columns\s*\(.*?\)\s*;)/s) {
                my $match = $1;
                $content =~ s/\Q$match\E/$match\n\n$new_call/s;
            } else {
                die "Could not find insertion point for unique constraint";
            }
        }
        
        $self->_write_result_file_safe($result_file_path, $content);
        
        $c->stash(json => {
            success => 1,
            message => "Successfully synced unique constraint '$constraint_name' to result file"
        });
        
    } catch {
        $c->response->status(500);
        $c->stash(json => { success => 0, error => "Error syncing unique constraint: $_" });
    };
    
    $c->forward('View::JSON');
}

sub sync_table_name_to_result :Path('/schema-comparison/sync_table_name_to_result') :Args(0) {
    my ($self, $c) = @_;
    
    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $database = $json_data->{database};
    
    try {
        my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
        my $table_key = lc($table_name);
        my $result_file_path = $result_table_mapping->{$table_key}->{result_path};
        
        my $content = read_file($result_file_path);
        
        if ($content =~ /__PACKAGE__->table\s*\(\s*['"]([^'"]+)['"]\s*\)\s*;/s) {
            $content =~ s/__PACKAGE__->table\s*\(\s*['"]([^'"]+)['"]\s*\)\s*;/ __PACKAGE__->table('$table_name');/s;
        } else {
            # Add before add_columns
            if ($content =~ /(__PACKAGE__->add_columns)/s) {
                $content =~ s/__PACKAGE__->add_columns/__PACKAGE__->table('$table_name');\n__PACKAGE__->add_columns/s;
            } else {
                die "Could not find add_columns block to insert table name";
            }
        }
        
        $self->_write_result_file_safe($result_file_path, $content);
        
        $c->stash(json => {
            success => 1,
            message => "Successfully synced table name for '$table_name' to result file"
        });
        
    } catch {
        $c->response->status(500);
        $c->stash(json => { success => 0, error => "Error syncing table name: $_" });
    };
    
    $c->forward('View::JSON');
}

sub sync_result_to_table :Path('/schema-comparison/sync_result_to_table') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'sync_result_to_table',
        "Starting sync_result_to_table action");
    
    {
        my $ok    = $self->admin_auth->check_admin_access($c, 'sync_result_to_table');
        my $roles = $c->session->{roles} || [];
        $ok ||= (ref($roles) eq 'ARRAY' && grep { lc($_) eq 'admin' } @$roles);
        $ok ||= (!ref($roles) && $roles =~ /\badmin\b/i);
        $ok ||= $c->session->{is_admin};
        unless ($ok) {
            $c->response->status(403);
            $c->stash(json => { success => 0, error => 'Access denied' });
            $c->forward('View::JSON');
            return;
        }
    }
    
    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $field_name = $json_data->{field_name};
    my $database = $json_data->{database};
    my $database_environment = $json_data->{database_environment};
    my $allow_production = $json_data->{allow_production} || 0;
    
    unless ($table_name && $field_name && $database) {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Missing required parameters: table_name, field_name, database' });
        $c->forward('View::JSON');
        return;
    }
    
    my $env_validation = $self->validate_database_environment($c, $database_environment, $allow_production);
    unless ($env_validation->{valid}) {
        $c->response->status(400);
        $c->stash(json => { 
            success => 0, 
            error => $env_validation->{error},
            warning_level => $env_validation->{warning_level}
        });
        $c->forward('View::JSON');
        return;
    }
    
    my $active_env = $env_validation->{environment};
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'sync_result_to_table',
        "Syncing to database environment: $active_env");
    
    try {
        my $result_field_info = $self->get_result_field_info($c, $table_name, $field_name, $database);
        my $sql = $self->update_table_field_from_result($c, $table_name, $field_name, $database, $result_field_info);
        
        $c->stash(json => {
            success => 1,
            message => "Successfully synced result field '$field_name' to table (environment: $active_env)",
            field_info => $result_field_info,
            sql => $sql,
            database_environment => $active_env
        });
        
    } catch {
        my $error = "Error syncing result to table: $_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'sync_result_to_table', $error);
        
        $c->response->status(500);
        $c->stash(json => { success => 0, error => $error });
    };
    
    $c->forward('View::JSON');
}

sub create_result_from_table :Path('/schema-comparison/create_result_from_table') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_result_from_table',
        "Starting create_result_from_table action");
    
    {
        my $ok    = $self->admin_auth->check_admin_access($c, 'create_result_from_table');
        my $roles = $c->session->{roles} || [];
        $ok ||= (ref($roles) eq 'ARRAY' && grep { lc($_) eq 'admin' } @$roles);
        $ok ||= (!ref($roles) && $roles =~ /\badmin\b/i);
        $ok ||= $c->session->{is_admin};
        unless ($ok) {
            $c->response->status(403);
            $c->stash(json => { success => 0, error => 'Access denied' });
            $c->forward('View::JSON');
            return;
        }
    }
    
    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $table_name = $json_data->{table_name};
    my $database = $json_data->{database};
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_result_from_table',
        "Received parameters - table_name: " . ($table_name || 'UNDEFINED') . 
        ", database: " . ($database || 'UNDEFINED'));
    
    unless ($table_name && $database) {
        my $error_msg = 'Missing required parameters: ';
        $error_msg .= 'table_name' unless $table_name;
        $error_msg .= ', database' unless $database;
        
        $c->response->status(400);
        $c->stash(json => { success => 0, error => $error_msg });
        $c->forward('View::JSON');
        return;
    }
    
    try {
        my $table_schema;
        if ($database eq 'ency') {
            $table_schema = $self->get_ency_table_schema($c, $table_name);
        } elsif ($database eq 'forager') {
            $table_schema = $self->get_forager_table_schema($c, $table_name);
        } else {
            die "Invalid database: $database";
        }
        
        unless ($table_schema && $table_schema->{columns}) {
            die "Could not retrieve schema for table '$table_name' from database '$database'";
        }
        
        my $result_content = $self->generate_result_file_content($table_name, $table_schema);
        my $result_file_path = $self->get_result_file_path($c, $table_name, $database);
        
        my $result_dir = dirname($result_file_path);
        unless (-d $result_dir) {
            make_path($result_dir) or die "Could not create directory '$result_dir': $!";
        }
        
        $self->_write_result_file_safe($result_file_path, $result_content);
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_result_from_table',
            "Successfully created Result file '$result_file_path' for table '$table_name'");
        
        $c->stash(json => {
            success => 1,
            message => "Successfully created Result file for table '$table_name'",
            result_file_path => $result_file_path
        });
        
    } catch {
        my $error = "Error creating Result file: $_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_result_from_table', $error);
        
        $c->response->status(500);
        $c->stash(json => { success => 0, error => $error });
    };
    
    $c->forward('View::JSON');
}

# Live schema objects freeze at process start. Nested Result classes
# (HealthKitchen::*, Accounting::*) can be require'd but still missing from
# $schema->source() until restart. Attach them on this instance so Create
# Table works without bouncing :4006.
sub _ensure_result_source {
    my ($self, $c, $schema, $result_path, $class_name) = @_;
    my @try = ($result_path);
    (my $short = $result_path) =~ s/.*:://;
    push @try, $short if length $short && $short ne $result_path;

    for my $name (@try) {
        my $src = eval { $schema->source($name) };
        return $src if $src;
    }

    die "$class_name has no result_source_instance"
        unless $class_name->can('result_source_instance');
    my $rsi = $class_name->result_source_instance;
    $schema->register_source($result_path, $rsi);
    if (length $short && $short ne $result_path) {
        eval { $schema->register_source($short, $rsi) };
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_ensure_result_source',
        "Registered missing source '$result_path' from $class_name on live schema");
    return eval { $schema->source($result_path) };
}

# A live schema freezes at process start. Create Table used to call
# $schema->deployment_statements, which walks every source, then fell through
# to $schema->deploy(), which deploys the whole schema. One unregistered
# relationship (Can't find source for AiModelPolicyHistory) aborted the
# request. Generate SQL for this source only. If source() names a missing
# class, register it on this instance and retry. Never deploy the schema.
sub _create_sql_for_source {
    my ($self, $c, $schema, $namespace, $result_path, $class_name, $table_name) = @_;

    my $source = $self->_ensure_result_source($c, $schema, $result_path, $class_name);
    die "Could not register source '$result_path' from $class_name" unless $source;
    $self->_ensure_related_sources($c, $schema, $namespace, $source);

    require SQL::Translator;
    my %tried;
    my $last_err = '';
    for my $attempt (1 .. 8) {
        my $moniker = eval { $source->source_name } || $result_path;
        my $tr = SQL::Translator->new(
            parser => 'SQL::Translator::Parser::DBIx::Class',
            parser_args => {
                dbic_schema => $schema,
                sources     => [$moniker],
            },
            producer => 'MySQL',
            producer_args => { no_comments => 1 },
        );
        my $sql = eval { $tr->translate };
        my $err = $@ || '';
        $err ||= $tr->error if !$sql;
        if ($sql && $sql =~ /CREATE TABLE\s+`?\Q$table_name\E`?/i) {
            return $sql;
        }
        $last_err = $err || "SQL::Translator produced no CREATE TABLE for '$table_name'";
        my ($missing) = $last_err =~ /Can't find source for (\S+)/;
        last unless $missing;
        $missing =~ s/['"]//g;
        $missing =~ s/\s+at\b.*//s;
        die "Could not register missing source '$missing': $last_err" if $tried{$missing}++;
        my $ok = $self->_register_result_class($c, $schema, $namespace, $missing);
        die "Could not register missing source '$missing': $last_err" unless $ok;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_create_sql_for_source',
            "Registered missing source '$missing' and retrying CREATE for '$table_name'");
        $source = eval { $schema->source($moniker) } || $source;
    }
    die $last_err;
}

# Load and attach a Result class the live schema does not know yet.
# $source_name may be a moniker (AiModelPolicy) or a full class name.
# Returns 1 on success. Does not die — the caller decides.
sub _register_result_class {
    my ($self, $c, $schema, $namespace, $source_name) = @_;
    return 1 if eval { $schema->source($source_name) };
    return 0 unless defined $source_name && $source_name =~ /\A[A-Za-z0-9:]+\z/;

    my $class = $source_name;
    unless ($class =~ /^Comserv::/) {
        $class = "Comserv::Model::Schema::${namespace}::Result::${class}";
    }
    my $load_err = do { local $@; eval "require $class"; $@ };
    if ($load_err) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_register_result_class',
            "Could not load Result class for source '$source_name': $load_err");
        return 0;
    }
    (my $path = $class) =~ s/^Comserv::Model::Schema::\Q$namespace\E::Result:://;
    my $src = eval { $self->_ensure_result_source($c, $schema, $path, $class) };
    if ($@ || !$src) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_register_result_class',
            "Could not register source '$source_name': " . ($@ || 'no source'));
        return 0;
    }
    # _ensure_result_source already attaches the moniker. DBIC also indexes the
    # class name. A second register_source replaces that and warns.
    return 1 if eval { $schema->source($source_name) };
    eval { $schema->register_source($source_name, $src) };
    return eval { $schema->source($source_name) } ? 1 : 0;
}

# Register belongs_to / has_many targets so a frozen schema can resolve them.
# A missing cousin class is a warning, not a failed CREATE — FKs are stripped.
sub _ensure_related_sources {
    my ($self, $c, $schema, $namespace, $source, $seen) = @_;
    $seen ||= {};
    return unless $source;
    my $name = eval { $source->source_name } || return;
    return if $seen->{$name}++;
    for my $rel (eval { $source->relationships }) {
        my $info = eval { $source->relationship_info($rel) } || next;
        my $rel_class = $info->{class} || next;
        next if $seen->{$rel_class};
        my $rel_src = eval { $source->related_source($rel) };
        if (!$rel_src) {
            $self->_register_result_class($c, $schema, $namespace, $rel_class);
            $rel_src = eval { $schema->source($rel_class) };
            (my $short = $rel_class) =~ s/.*:://;
            $rel_src ||= eval { $schema->source($short) };
        }
        $self->_ensure_related_sources($c, $schema, $namespace, $rel_src, $seen) if $rel_src;
    }
}

sub create_table_from_result :Path('/schema-comparison/create_table_from_result') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_table_from_result',
        "Starting create_table_from_result action");
    
    my $is_auth = $self->admin_auth->check_admin_access($c, 'create_table_from_result');
    if (!$is_auth) {
        my $roles = $c->session->{roles} || [];
        $is_auth = 1 if ref($roles) eq 'ARRAY' && grep { lc($_) eq 'admin' } @$roles;
        $is_auth = 1 if !ref($roles) && $roles =~ /\badmin\b/i;
        $is_auth = 1 if $c->session->{is_admin};
    }
    unless ($is_auth) {
        my $roles     = $c->session->{roles} || [];
        my $roles_str = ref($roles) eq 'ARRAY' ? join(',', @$roles) : ($roles // '');
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_table_from_result',
            "Access denied: username=" . ($c->session->{username} // 'UNSET')
            . " roles=$roles_str is_admin=" . ($c->session->{is_admin} // 'UNSET'));
        $c->response->status(403);
        $c->stash(json => {
            success  => 0,
            error    => 'Access denied - admin role required',
            debug    => {
                username  => $c->session->{username} // 'UNSET',
                roles     => $roles_str,
                is_admin  => $c->session->{is_admin} // 'UNSET',
                sitename  => $c->session->{SiteName} // 'UNSET',
            },
        });
        $c->forward('View::JSON');
        return;
    }
    
    my $json_data;
    try {
        my $body = $c->req->body;
        if ($body) {
            local $/;
            my $json_text = <$body>;
            $json_data = decode_json($json_text);
        } else {
            die "No request body provided";
        }
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON request: $_" });
        $c->forward('View::JSON');
        return;
    };
    
    my $result_name   = $json_data->{result_name};
    my $database      = $json_data->{database};
    my $force_recreate = $json_data->{force_recreate} ? 1 : 0;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_table_from_result',
        "Received parameters - result_name: " . ($result_name || 'UNDEFINED') .
        ", database: " . ($database || 'UNDEFINED') .
        ", force_recreate: $force_recreate");

    unless ($result_name && $database) {
        my $error_msg = 'Missing required parameters: ';
        $error_msg .= 'result_name' unless $result_name;
        $error_msg .= ', database' unless $database;

        $c->response->status(400);
        $c->stash(json => { success => 0, error => $error_msg });
        $c->forward('View::JSON');
        return;
    }

    try {
        # Load the Result class dynamically
        # result_name may contain '/' from scan_result_directory_recursive (subdir prefix);
        # convert to '::' so the class name is valid Perl.
        # Validate it first: components of [A-Za-z0-9_] joined by single '/', no empty
        # component, no leading/trailing slash, no '..'. (Comserv::Util::SqlIdent::check
        # is a plain/dotted SQL identifier validator, not this slashed class path — do
        # not "unify" them.)
        unless (defined $result_name && length($result_name) <= 200
                && $result_name =~ m{\A[A-Za-z0-9_]+(?:/[A-Za-z0-9_]+)*\z}) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_table_from_result',
                "rejected result_name: $result_name");
            die "Invalid result_name\n";
        }

        my $namespace  = $database eq 'ency' ? 'Ency' : 'Forager';
        (my $result_path = $result_name) =~ s{/}{::}g;
        my $class_name = "Comserv::Model::Schema::${namespace}::Result::${result_path}";

        # Require by file path (a lexical path require is not a string eval and cannot
        # execute code coming from the request data).
        (my $class_file = $class_name) =~ s{::}{/}g;
        $class_file .= '.pm';
        eval { require $class_file; 1 } or do {
            my $e = $@ || 'unknown error';
            die "Could not load Result class '$class_name': $e";
        };

        # Get the schema / DBH
        my $schema;
        if ($database eq 'ency') {
            $schema = $c->model('DBEncy')->schema;
        } elsif ($database eq 'forager') {
            $schema = $c->model('DBForager')->schema;
        } else {
            die "Invalid database: $database";
        }

        # App schema handle is comserv_app, which has no CREATE. DDL uses admin.
        my $dbh = $self->_get_fresh_dbh($c, $database, 1);

        # Get table name from the loaded Result class
        my $table_name = $class_name->table;
        unless ($table_name) {
            die "Could not retrieve table name from Result class '$class_name'";
        }
        # DROP TABLE / CREATE TABLE below are built from this name: validate it.
        my $safe_table = Comserv::Util::SqlIdent::check($table_name);
        unless (defined $safe_table) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_table_from_result',
                "rejected identifier: $table_name");
            die "Invalid identifier: table name must be a plain SQL identifier\n";
        }

        # Check if table exists
        my $sth = $dbh->prepare("SHOW TABLES LIKE ?");
        $sth->execute($table_name);
        my $table_exists = $sth->fetch;

        # Handle force_recreate: drop the table if it exists but is empty
        if ($table_exists && $force_recreate) {
            my ($row_count) = $dbh->selectrow_array("SELECT COUNT(*) FROM `$safe_table`");
            if ($row_count > 0) {
                die "Cannot force-recreate table '$table_name' — it contains $row_count rows. "
                  . "Delete all rows first, or use the per-field sync buttons instead.";
            }
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_table_from_result',
                "force_recreate: dropping empty table '$table_name'");
            $dbh->do("SET FOREIGN_KEY_CHECKS=0");
            $dbh->do("DROP TABLE `$safe_table`");
            $dbh->do("SET FOREIGN_KEY_CHECKS=1");
            $table_exists = undef;  # proceed to creation below
        }

        if (!$table_exists) {
            # SQL for this table only. Do not call deployment_statements or deploy.
            try {
                my $sql = $self->_create_sql_for_source(
                    $c, $schema, $namespace, $result_path, $class_name, $table_name);
                my ($statement) = ($sql =~ /(CREATE\s+TABLE\s+`?\Q$table_name\E`?\b.*?);/si);
                die "Could not isolate CREATE TABLE for '$table_name'" unless $statement;
                $dbh->do('SET FOREIGN_KEY_CHECKS=0');
                my $safe_statement = _strip_fk_constraints($statement);
                $dbh->do($safe_statement);
                $dbh->do('SET FOREIGN_KEY_CHECKS=1');
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_table_from_result',
                    "Successfully created table '$table_name' from Result class '$class_name'");
            } catch {
                my $deploy_error = $_;
                eval { $dbh->do('SET FOREIGN_KEY_CHECKS=1') };
                if ($deploy_error =~ /access denied|command denied|permission/i) {
                    my $ddl_user = $c->stash->{schema_compare_ddl_user} // '';
                    die "Database user '$ddl_user' lacks CREATE TABLE privilege for '$table_name': $deploy_error";
                } else {
                    die "Failed to deploy table '$table_name': $deploy_error";
                }
            };
        } else {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_table_from_result',
                "Table '$table_name' already exists — use force_recreate:true (only if empty) to replace it");
        }

        $c->stash(json => {
            success      => 1,
            message      => "Successfully created table '$table_name' from Result file",
            table_name   => $table_name,
            database     => $database,
            result_class => $class_name,
            already_existed => !!$table_exists
        });
        
    } catch {
        my $error = "Error creating table from Result: $_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_table_from_result', $error);
        
        $c->response->status(500);
        $c->stash(json => { success => 0, error => $error });
    };
    
    $c->forward('View::JSON');
}

sub remove_field_from_result :Path('/schema-comparison/remove_field_from_result') :Args(0) {
    my ($self, $c) = @_;

    my $json_data;
    try {
        local $/;
        my $body = $c->req->body;
        $json_data = decode_json(<$body>) if $body;
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON: $_" });
        $c->forward('View::JSON');
        return;
    };

    my $table_name = $json_data->{table_name};
    my $field_name  = $json_data->{field_name};
    my $database    = $json_data->{database};

    unless ($table_name && $field_name && $database) {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Missing required parameters: table_name, field_name, database' });
        $c->forward('View::JSON');
        return;
    }

    try {
        my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
        my $result_file_path = $result_table_mapping->{lc($table_name)}->{result_path};

        die "Result file not found for table '$table_name'" unless $result_file_path && -f $result_file_path;

        my $content = read_file($result_file_path);

        # Make a backup first
        write_file("$result_file_path.bak", $content);

        # Remove the field from add_columns block using balanced-brace extraction
        if ($content =~ /(__PACKAGE__->add_columns\s*\()(.*?)(\s*\)\s*;)/s) {
            my ($prefix, $cols, $suffix) = ($1, $2, $3);
            my $original_cols = $cols;

            # Find and remove: optional comma before, fieldname => { ... }, trailing comma/whitespace
            # Pattern: optional leading comma+whitespace, fieldname => {balanced}, optional trailing comma
            my $found = 0;
            my $new_cols = '';
            my $pos = 0;
            while ($cols =~ /\b(\w+)\s*=>\s*\{/g) {
                my $fname = $1;
                my $fstart = pos($cols) - length($fname) - length(' => {') + 1;
                my $brace_start = pos($cols);
                my $depth = 1;
                my $i = $brace_start;
                while ($i < length($cols) && $depth > 0) {
                    my $ch = substr($cols, $i, 1);
                    $depth++ if $ch eq '{';
                    $depth-- if $ch eq '}';
                    $i++;
                }
                # $i is now one past the closing '}'
                if ($fname eq $field_name) {
                    # Remove this field: capture text before and after
                    my $before = substr($cols, 0, $fstart);
                    my $after  = substr($cols, $i);
                    # Strip trailing comma from $before or leading comma from $after
                    $before =~ s/,\s*$//s;
                    $after  =~ s/^\s*,//s;
                    $cols = $before . $after;
                    $found = 1;
                    last;
                }
                pos($cols) = $i;
            }

            die "Field '$field_name' not found in Result file add_columns" unless $found;

            my $new_content = $prefix . $cols . $suffix;
            $content =~ s/__PACKAGE__->add_columns\s*\(.*?\)\s*;/$new_content/s;
            $self->_write_result_file_safe($result_file_path, $content);

            $c->stash(json => {
                success => 1,
                message => "Field '$field_name' removed from Result file (backup at $result_file_path.bak)"
            });
        } else {
            die "Could not parse add_columns block in Result file";
        }
    } catch {
        $c->response->status(500);
        $c->stash(json => { success => 0, error => "Error removing field from Result: $_" });
    };

    $c->forward('View::JSON');
}

sub remove_field_from_table :Path('/schema-comparison/remove_field_from_table') :Args(0) {
    my ($self, $c) = @_;

    my $json_data;
    try {
        local $/;
        my $body = $c->req->body;
        $json_data = decode_json(<$body>) if $body;
    } catch {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => "Invalid JSON: $_" });
        $c->forward('View::JSON');
        return;
    };

    my $table_name  = $json_data->{table_name};
    my $field_name  = $json_data->{field_name};
    my $database    = $json_data->{database};
    my $confirmed   = $json_data->{confirmed};

    # P1 hardening: begin() only requires a logged-in account, but this action drops a
    # column, so require a real admin on top of it (same helper as ::Admin::NetworkMap).
    unless ($self->admin_auth->check_admin_access($c, 'remove_field_from_table')) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'remove_field_from_table',
            "Access denied: user does not have admin access to drop column '$field_name' from '$table_name'");
        $c->response->status(403);
        $c->stash(json => { success => 0, error => 'Access denied' });
        $c->forward('View::JSON');
        return;
    }

    unless ($table_name && $field_name && $database) {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Missing required parameters: table_name, field_name, database' });
        $c->forward('View::JSON');
        return;
    }

    unless ($confirmed) {
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Confirmation required to drop a column' });
        $c->forward('View::JSON');
        return;
    }

    my $safe_table = Comserv::Util::SqlIdent::check($table_name);
    my $safe_field = Comserv::Util::SqlIdent::check($field_name);
    unless (defined $safe_table && defined $safe_field) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'remove_field_from_table',
            "rejected identifier: $table_name.$field_name");
        $c->response->status(400);
        $c->stash(json => { success => 0, error => 'Invalid identifier: table_name/field_name must be a plain SQL identifier' });
        $c->forward('View::JSON');
        return;
    }

    try {
        # Same rule as Create Table: DROP COLUMN must not use comserv_app.
        my $dbh = $self->_get_fresh_dbh($c, $database, 1);

        my $sql = "ALTER TABLE `$safe_table` DROP COLUMN `$safe_field`";
        $dbh->do($sql);

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'remove_field_from_table',
            "Dropped column '$field_name' from table '$table_name' in $database: $sql");

        $c->stash(json => {
            success => 1,
            message => "Column '$field_name' dropped from table '$table_name'",
            sql => $sql
        });
    } catch {
        $c->response->status(500);
        $c->stash(json => { success => 0, error => "Error dropping column: $_" });
    };

    $c->forward('View::JSON');
}

sub get_table_field_info {
    my ($self, $c, $table_name, $field_name, $database) = @_;

    my $safe_table = Comserv::Util::SqlIdent::check($table_name);
    my $safe_field = Comserv::Util::SqlIdent::check($field_name);
    unless (defined $safe_table && defined $safe_field) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'get_table_field_info',
            "rejected identifier: $table_name.$field_name");
        die "Invalid identifier: table_name/field_name must be a plain SQL identifier";
    }

    # Use RemoteDB for fresh connection — avoids stale cached model handles
    my $dbh = $self->_get_fresh_dbh($c, $database);
    
    my $sth = $dbh->prepare("DESCRIBE $safe_table $safe_field");
    $sth->execute();
    my $row = $sth->fetchrow_hashref;
    
    if (!$row) {
        die "Field '$field_name' not found in table '$table_name'";
    }
    
    my $type = $row->{Type};
    my $data_type = $type;
    my $size;
    my $enum_list;
    
    if ($type =~ /^(\w+)\((.+)\)$/) {
        $data_type = $1;
        my $params = $2;
        if ($data_type eq 'enum' || $data_type eq 'set') {
            my @list = $params =~ /'([^']*)'/g;
            $enum_list = \@list;
        } else {
            $size = $params;
        }
    }
    
    return {
        data_type => $data_type,
        size => $size,
        is_nullable => ($row->{Null} eq 'YES' ? 1 : 0),
        is_auto_increment => ($row->{Extra} =~ /auto_increment/i ? 1 : 0),
        default_value => $row->{Default},
        enum_list => $enum_list
    };
}

sub get_result_field_info {
    my ($self, $c, $table_name, $field_name, $database) = @_;

    # Use the ResultParser (file-based) instead of DBIx::Class schema,
    # so we see the latest .pm file contents even if the server hasn't
    # reloaded the class after recent edits.
    my $parser = Comserv::Util::Schema::ResultParser->new;
    my $result_table_mapping = $parser->build_result_table_mapping($database, $c);
    my $table_key = lc($table_name);
    my $result_file_path;
    if (exists $result_table_mapping->{$table_key}) {
        $result_file_path = $result_table_mapping->{$table_key}->{result_path};
    }

    unless ($result_file_path && -f $result_file_path) {
        die "Result file not found for table '$table_name' in database '$database'";
    }

    my $schema_info = $parser->get_result_file_schema($result_file_path);
    my $col_info = $schema_info->{columns}->{$field_name};

    unless ($col_info) {
        die "Field '$field_name' not found in Result file '$result_file_path'";
    }

    # Normalize ResultParser output to match the expected return format.
    # size arrives as an array ref for decimal([p, s]) / enum lists; the callers
    # below build "TYPE(size)", so flatten it to the DB parser's "p,s" string form.
    my $size = $col_info->{size};
    $size = join(',', @$size) if ref $size eq 'ARRAY';
    return {
        data_type => $col_info->{data_type} || $col_info->{type} || '',
        size      => $size // '',
        is_nullable => ($col_info->{is_nullable} // '') eq 'YES' ? 1
                     : ($col_info->{is_nullable} // '') eq 'NO'  ? 0
                     : ($col_info->{is_nullable} ? 1 : 0),
        is_auto_increment => $col_info->{is_auto_increment} ? 1 : 0,
        default_value => $col_info->{default_value},
        enum_list => ($col_info->{extra} && ref($col_info->{extra}) eq 'HASH' && $col_info->{extra}->{list})
                     ? $col_info->{extra}->{list} : undef,
    };
}

sub update_result_field_from_table {
    my ($self, $c, $table_name, $field_name, $database, $table_field_info) = @_;

    my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
    my $result_file_path;

    my $table_key = lc($table_name);
    if (exists $result_table_mapping->{$table_key}) {
        $result_file_path = $result_table_mapping->{$table_key}->{result_path};
    }

    unless ($result_file_path && -f $result_file_path) {
        die "Result file not found for table '$table_name'";
    }

    my $content = read_file($result_file_path);

    # Build the new field definition block from the table info.
    my $new_field_def = "{\n        data_type => '$table_field_info->{data_type}',";
    if ($table_field_info->{enum_list} && @{$table_field_info->{enum_list}}) {
        my $list_str = join("', '", @{$table_field_info->{enum_list}});
        $new_field_def .= "\n        extra => { list => ['$list_str'] },";
    }
    # Size may be a scalar (e.g. 255), an array ref (e.g. [10, 0]), or — for
    # DECIMAL/NUMERIC columns — the string "10,2" as returned by the DB parser
    # from a "decimal(10,2)" Type. The string form used to fall through to the
    # plain-scalar branch and emit "size => 10,2", which is a bare list: it
    # parses (so perl -c passes) but silently sets size to 10 with a stray 2,
    # losing the scale. Normalize the "p,q" form into an array ref.
    if (my $sz = $table_field_info->{size}) {
        if (ref($sz) eq 'ARRAY') {
            $new_field_def .= "\n        size => [" . join(', ', @$sz) . "],";
        }
        elsif (!ref($sz) && $sz =~ /^\s*(\d+)\s*,\s*(\d+)\s*$/) {
            $new_field_def .= "\n        size => [$1, $2],";
        }
        elsif (!ref($sz) && $sz =~ /^\s*\d+\s*$/) {
            $new_field_def .= "\n        size => $sz,";
        }
        else {
            # Unrecognized shape — quote it so it can never emit bare-list syntax.
            my $safe = $sz;
            $safe =~ s/'/\\'/g;
            $new_field_def .= "\n        size => '$safe',";
        }
    }
    $new_field_def .= "\n        is_nullable => " . ($table_field_info->{is_nullable} ? 1 : 0) . ",";
    $new_field_def .= "\n        is_auto_increment => 1," if $table_field_info->{is_auto_increment};
    if (defined $table_field_info->{default_value}) {
        my $def = $table_field_info->{default_value};
        $def =~ s/'/\\'/g;
        $new_field_def .= "\n        default_value => '$def',";
    }
    $new_field_def .= "\n    }";

    # --- Safe, bracket-aware field replacement / insertion ---------------------
    # Two cases:
    #   * field already present  -> rebuild ONLY that block (see below).
    #   * field NOT present      -> INSERT it into the add_columns block.
    # The second case is the "Add to Result" flow; previously it fell through to
    # the replace-only path, which returned undef for a missing field and died
    # with "Could not locate field ... in result file" — nonsense for an ADD.
    my $new_content = $self->_replace_result_field_block($content, $field_name, $new_field_def);

    unless (defined $new_content) {
        $new_content = $self->_insert_result_field_block($content, $field_name, $new_field_def);
    }

    unless (defined $new_content) {
        die "Could not update field '$field_name' in result file '$result_file_path': "
          . "the add_columns(...) block could not be located";
    }

    $self->_write_result_file_safe($result_file_path, $new_content);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_result_field_from_table',
        "Updated/Added field '$field_name' in result file '$result_file_path'");

    return 1;
}

# Replace a single "field_name => { ... }" definition inside an add_columns block
# using brace counting (not a cross-block regex). Returns the new full file content,
# or undef if the field could not be found. NEVER mutates other fields.
sub _replace_result_field_block {
    my ($self, $content, $field_name, $new_field_def) = @_;

    # Only operate inside the __PACKAGE__->add_columns( ... ); region.
    return undef unless $content =~ /__PACKAGE__->add_columns\s*\(/;

    # Find the start of the target field definition: "field_name => {"
    # anchored to a comma or the open-paren, with optional whitespace.
    # We scan character by character from the first candidate position.
    my $pattern = qr/(?:^|,|\()\s*(['"]?)\Q$field_name\E\1\s*=>\s*\{/;
    my $search_from = 0;
    my $match_start;
    while ($content =~ /$pattern/gc) {
        $match_start = pos($content) - length($&);
        last;
    }
    return undef unless defined $match_start;

    # The "{" we want is the last "{" in the matched portion.
    my $brace_pos = index($content, '{', $match_start);
    # Count braces from there to find the matching close.
    my $depth = 0;
    my $i = $brace_pos;
    my $len = length($content);
    my $block_end;
    while ($i < $len) {
        my $ch = substr($content, $i, 1);
        if ($ch eq '{') { $depth++; }
        elsif ($ch eq '}') {
            $depth--;
            if ($depth == 0) { $block_end = $i; last; }
        }
        $i++;
    }
    return undef unless defined $block_end;

    # Reconstruct: everything before the "{" + new block + everything after "}".
    my $prefix  = substr($content, 0, $brace_pos);
    my $suffix  = substr($content, $block_end + 1);
    return $prefix . $new_field_def . $suffix;
}

# Insert a NEW field definition into the add_columns( ... ) block.
# Used by the "Add to Result" flow when the field does not yet exist in the
# Result file. Finds the add_columns block by brace/paren counting and appends
# the new "field_name => { ... }," entry just before its closing paren,
# preserving each existing field untouched.
# Returns the new full file content, or undef if the block cannot be located.
sub _insert_result_field_block {
    my ($self, $content, $field_name, $new_field_def) = @_;

    return undef unless $content =~ /__PACKAGE__->add_columns\s*\(/;

    # Locate the opening paren of add_columns( ... )
    my $open_pos;
    if ($content =~ /__PACKAGE__->add_columns\s*\(/g) {
        $open_pos = pos($content) - 1;   # position of '('
    }
    return undef unless defined $open_pos;

    # Walk forward counting parens/braces to find the matching close paren.
    my $depth  = 0;
    my $i      = $open_pos;
    my $len    = length($content);
    my $close_pos;
    while ($i < $len) {
        my $ch = substr($content, $i, 1);
        if    ($ch eq '(') { $depth++; }
        elsif ($ch eq ')') {
            $depth--;
            if ($depth == 0) { $close_pos = $i; last; }
        }
        $i++;
    }
    return undef unless defined $close_pos;

    my $block = substr($content, $open_pos + 1, $close_pos - $open_pos - 1);

    # Ensure the previous entry ends with a comma so we don't glue entries together.
    my $trimmed = $block;
    $trimmed =~ s/\s+$//;
    my $needs_comma = ($trimmed ne '' && $trimmed !~ /,\s*$/) ? 1 : 0;

    my $insertion = ($needs_comma ? ",\n" : "\n")
                  . "    $field_name => " . $new_field_def;

    my $new_block = $block . $insertion;

    return substr($content, 0, $open_pos + 1)
         . $new_block
         . substr($content, $close_pos);
}

sub update_table_field_from_result {
    my ($self, $c, $table_name, $field_name, $database, $result_field_info) = @_;

    # table/column names reach this DDL unquoted and unparameterised: validate first.
    my $safe_table = Comserv::Util::SqlIdent::check($table_name);
    my $safe_field = Comserv::Util::SqlIdent::check_column_def($field_name);
    unless (defined $safe_table && defined $safe_field) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_table_field_from_result',
            "rejected identifier: " . ($table_name // 'undef') . "." . ($field_name // 'undef'));
        die "Invalid identifier: table_name/field_name must be a plain SQL identifier\n";
    }

    my $data_type = $result_field_info->{data_type};
    
    # Map DBIx::Class types to MariaDB types
    if ($data_type eq 'integer') {
        $data_type = 'int';
    } elsif ($data_type eq 'text') {
        $data_type = 'longtext' if $table_name eq 'ai_messages' && ($field_name eq 'content' || $field_name eq 'metadata');
    } elsif ($data_type eq 'json') {
        $data_type = 'JSON';
    } elsif ($data_type eq 'boolean') {
        $data_type = 'tinyint(1)';
    }
    
    if ($data_type =~ /^enum$/i && $result_field_info->{enum_list}) {
        my $list_str = join("','", @{$result_field_info->{enum_list}});
        $data_type = "ENUM('$list_str')";
    } elsif (my $sz = $result_field_info->{size}) {
        $sz = join(',', @$sz) if ref $sz eq 'ARRAY';
        $data_type .= "($sz)" if $data_type !~ /\(/;
    }
    
    my $nullable = $result_field_info->{is_nullable} ? "NULL" : "NOT NULL";

    my $dbh = $self->_get_fresh_dbh($c, $database);

    my $default = "";
    if (defined $result_field_info->{default_value}) {
        my $def_val = $result_field_info->{default_value};
        # If it's a scalar reference (like \'CURRENT_TIMESTAMP'), dereference it
        if (ref($def_val) eq 'SCALAR') {
            $def_val = $$def_val;
        }
        # SQL literals (CURRENT_TIMESTAMP, NOW(), ...) are whitelisted unquoted by
        # sql_literal(); everything else is quoted through the handle so a default
        # value can never terminate the SQL string.
        $default = "DEFAULT " . Comserv::Util::SqlIdent::sql_literal($dbh, $def_val);
    }
    
    my $extra = "";
    $extra = "AUTO_INCREMENT" if $result_field_info->{is_auto_increment};
    
    # Check if column exists to determine if we should use ADD or MODIFY
    my $column_exists = 0;
    try {
        my $sth = $dbh->prepare("SHOW COLUMNS FROM $safe_table LIKE ?");
        $sth->execute($field_name);
        $column_exists = 1 if $sth->fetchrow_hashref;
    } catch {
        warn "Error checking column existence: $_";
    };

    my $action = $column_exists ? "MODIFY COLUMN" : "ADD COLUMN";
    my $sql = "ALTER TABLE $safe_table $action $safe_field $data_type $nullable $default $extra";
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'update_table_field_from_result',
        "Executing SQL ($action): $sql");
    
    # Execute with reconnect-on-lost-connection and corrupt-index repair support
    my $sql_ok = 0;
    my $original_err = '';
    my $db_retries = 3;
    my $attempt = 0;
    my $index_repaired = 0;
    while ($attempt < $db_retries && !$sql_ok) {
        eval {
            $dbh->do($sql);
        };
        if ($@) {
            $original_err = $@ unless $original_err;
            my $err_msg = $@;
            
            # Check for corrupt index — try rebuilding table and retry
            if ($err_msg =~ /Index for table.*is corrupt/i || $err_msg =~ /MYI.*corrupt/i) {
                unless ($index_repaired) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_table_field_from_result',
                        "Corrupt index detected on '$table_name', attempting table rebuild...");
                    # Check if table is InnoDB (doesn't support REPAIR TABLE)
                    my $engine_check = $dbh->selectrow_hashref("SELECT ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='$table_name'");
                    if ($engine_check && $engine_check->{ENGINE} =~ /innodb/i) {
                        # InnoDB: rebuild with ALTER TABLE ... FORCE
                        $dbh->do("ALTER TABLE `$safe_table` FORCE");
                    } else {
                        # MyISAM: use REPAIR TABLE
                        $dbh->do("REPAIR TABLE `$safe_table`");
                    }
                    $index_repaired = 1;
                    $attempt++;
                    next;
                }
            }
            # Check for "Lost connection to MySQL server during query"
            if ($err_msg =~ /Lost connection/i) {
                $attempt++;
                if ($attempt < $db_retries) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_table_field_from_result',
                        "Lost connection during ALTER (attempt $attempt/$db_retries), reconnecting...");
                    # Get a fresh connection
                    my $new_dbh;
                    eval { $new_dbh = $self->_get_fresh_dbh($c, $database) };
                    if ($@) {
                        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_table_field_from_result',
                            "Failed to get fresh connection on attempt $attempt: $@");
                        # Don't die yet — if this is the last attempt, report the original ALTER error
                        next;
                    }
                    # Set connection timeout parameters for this connection
                    eval {
                        $new_dbh->do("SET SESSION wait_timeout = 600");
                        $new_dbh->do("SET SESSION max_allowed_packet = 1073741824");  # 1GB
                    };
                    $dbh = $new_dbh;
                    next;  # retry with fresh connection
                }
            }
            die "Error executing SQL: $err_msg";
        }
        $sql_ok = 1;
    }
    
    unless ($sql_ok) {
        # All retries exhausted — report original ALTER error, not the connection error
        die "ALTER TABLE failed after $db_retries retries (original error: $original_err). "
          . "The ALTER may have partially succeeded. Check the table manually.";
    }
    
    # Verify the column now matches the expected definition
    my $verify_sth = $dbh->prepare("DESCRIBE $safe_table $safe_field");
    $verify_sth->execute();
    my $row = $verify_sth->fetchrow_hashref;
    if (!$row) {
        die "Could not verify column '$field_name' in table '$table_name' after ALTER";
    }
    my $current_type = $row->{Type};
    my $expected_type = $data_type;
    # Extract type size from expected for comparison (e.g. "varchar(512)" -> "varchar(512)")
    if ($current_type ne $expected_type) {
        # Allow some flexibility for ENUM/SET types with different option ordering
        unless ($expected_type =~ /^enum/i && $current_type =~ /^enum/i) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'update_table_field_from_result',
                "Column type mismatch after ALTER: expected '$expected_type', got '$current_type'");
        }
    }
    
    return $sql;
}

sub generate_result_file {
    my ($self, $c) = @_;
    
    my $table_name = $c->req->param('table_name');
    
    if (!$table_name) {
        $c->flash->{error_msg} = "No table name specified for Result file generation.";
        return;
    }
    
    try {
        my $db_schema = $self->get_ency_table_schema($c, $table_name);
        my $result_file_content = $self->generate_result_file_content($table_name, $db_schema);
        
        my $result_file_path = $c->path_to('lib', 'Comserv', 'Model', 'Schema', 'Ency', 'Result', ucfirst($table_name) . '.pm');
        $self->_write_result_file_safe($result_file_path, $result_file_content);
        
        $c->flash->{success_msg} = "Result file generated successfully for table '$table_name'.";
        
    } catch {
        my $error = "Error generating Result file: $_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'generate_result_file', $error);
        $c->flash->{error_msg} = $error;
    };
}

sub generate_result_file_content {
    my ($self, $table_name, $db_schema) = @_;
    
    my $class_name = _table_to_class_name($table_name);
    my $content = "package Comserv::Model::Schema::Ency::Result::$class_name;\n";
    $content .= "use base 'DBIx::Class::Core';\n\n";
    $content .= "__PACKAGE__->table('$table_name');\n";
    $content .= "__PACKAGE__->add_columns(\n";
    
    foreach my $column_name (sort keys %{$db_schema->{columns}}) {
        my $col = $db_schema->{columns}->{$column_name};
        my $data_type = $col->{data_type};
        my $extra_content = "";
        
        if ($data_type =~ /^enum\((.+)\)$/i) {
            my $list = $1;
            $data_type = 'enum';
            $extra_content = "        extra => { list => [$list] },\n";
        } elsif ($data_type =~ /^(\w+)\((.+)\)$/) {
            $data_type = $1;
            my $size = $2;
            $extra_content = "        size => $size,\n" unless $data_type eq 'set';
        }
        
        $content .= "    $column_name => {\n";
        $content .= "        data_type => '$data_type',\n";
        $content .= $extra_content;
        
        if ($col->{is_nullable}) {
            $content .= "        is_nullable => 1,\n";
        }
        
        if ($col->{is_auto_increment}) {
            $content .= "        is_auto_increment => 1,\n";
        }
        
        if (defined $col->{default_value}) {
            my $def = $col->{default_value};
            $def =~ s/'/\\'/g;
            $content .= "        default_value => '$def',\n";
        }
        
        $content .= "    },\n";
    }
    
    $content .= ");\n";
    
    if (@{$db_schema->{primary_keys}}) {
        my $pk_list = join(', ', map { "'$_'" } @{$db_schema->{primary_keys}});
        $content .= "__PACKAGE__->set_primary_key($pk_list);\n";
    }
    
    foreach my $constraint (@{$db_schema->{unique_constraints}}) {
        my $col_list = join(', ', map { "'$_'" } @{$constraint->{columns}});
        # If the index name matches a column name, MySQL auto-named it - use unnamed format
        my $is_auto_named = grep { $_ eq $constraint->{name} } @{$constraint->{columns}};
        if ($is_auto_named || !$constraint->{name} || $constraint->{name} eq 'unnamed') {
            $content .= "__PACKAGE__->add_unique_constraint([$col_list]);\n";
        } else {
            $content .= "__PACKAGE__->add_unique_constraint('$constraint->{name}' => [$col_list]);\n";
        }
    }
    
    $content .= "\n1;\n";
    
    return $content;
}

sub scan_result_directory_recursive {
    my ($self, $dir_path, $prefix) = @_;
    
    my @files = ();
    
    if (opendir(my $dh, $dir_path)) {
        while (my $file = readdir($dh)) {
            next if $file =~ /^\.\.?$/;
            
            my $full_path = "$dir_path/$file";
            
            if (-d $full_path) {
                push @files, $self->scan_result_directory_recursive($full_path, $prefix . $file . '/');
            } elsif ($file =~ /\.pm$/) {
                my $name = $file;
                $name =~ s/\.pm$//;
                
                push @files, {
                    name => $prefix . $name,
                    path => $full_path,
                    last_modified => (stat($full_path))[9]
                };
            }
        }
        closedir($dh);
    }
    
    return @files;
}

sub get_ency_table_schema {
    my ($self, $c, $table_name) = @_;

    my $safe_table = Comserv::Util::SqlIdent::check($table_name);
    unless (defined $safe_table) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'get_ency_table_schema',
            "rejected identifier: " . ($table_name // 'undef'));
        die "Invalid identifier: table_name must be a plain SQL identifier\n";
    }

    my $schema_info = {
        columns => {},
        primary_keys => [],
        unique_constraints => [],
        foreign_keys => [],
        indexes => []
    };

    try {
        my $dbh = $self->_get_fresh_dbh($c, 'ency');
        
        my $sth = $dbh->prepare("DESCRIBE $safe_table");
        $sth->execute();
        
        while (my $row = $sth->fetchrow_hashref()) {
            my $column_name = $row->{Field};
            
            $schema_info->{columns}->{$column_name} = {
                data_type => $row->{Type},
                is_nullable => ($row->{Null} eq 'YES' ? 1 : 0),
                default_value => $row->{Default},
                is_auto_increment => ($row->{Extra} =~ /auto_increment/i ? 1 : 0),
                extra => $row->{Extra},
                size => undef
            };
            
            if ($row->{Key} eq 'PRI') {
                push @{$schema_info->{primary_keys}}, $column_name;
            }
        }
        
        $sth = $dbh->prepare("
            SELECT 
                COLUMN_NAME,
                REFERENCED_TABLE_NAME,
                REFERENCED_COLUMN_NAME,
                CONSTRAINT_NAME
            FROM INFORMATION_SCHEMA.KEY_COLUMN_USAGE 
            WHERE TABLE_SCHEMA = DATABASE() 
            AND TABLE_NAME = ? 
            AND REFERENCED_TABLE_NAME IS NOT NULL
        ");
        $sth->execute($table_name);
        
        while (my $row = $sth->fetchrow_hashref()) {
            push @{$schema_info->{foreign_keys}}, {
                column => $row->{COLUMN_NAME},
                referenced_table => $row->{REFERENCED_TABLE_NAME},
                referenced_column => $row->{REFERENCED_COLUMN_NAME},
                constraint_name => $row->{CONSTRAINT_NAME}
            };
        }

        my $idx_sth = $dbh->prepare("SHOW INDEX FROM `$table_name` WHERE Non_unique = 0 AND Key_name != 'PRIMARY'");
        $idx_sth->execute();
        my %unique_idx_seq;
        while (my $row = $idx_sth->fetchrow_hashref()) {
            $unique_idx_seq{$row->{Key_name}}{$row->{Seq_in_index}} = $row->{Column_name};
        }
        foreach my $idx_name (sort keys %unique_idx_seq) {
            my @cols = map { $unique_idx_seq{$idx_name}{$_} } sort { $a <=> $b } keys %{$unique_idx_seq{$idx_name}};
            push @{$schema_info->{unique_constraints}}, {
                name => $idx_name,
                columns => \@cols
            };
        }

    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_ency_table_schema', 
            "Error getting ency table schema for $table_name: $_");
        die $_;
    };
    
    return $schema_info;
}

sub get_forager_table_schema {
    my ($self, $c, $table_name) = @_;

    my $safe_table = Comserv::Util::SqlIdent::check($table_name);
    unless (defined $safe_table) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'get_forager_table_schema',
            "rejected identifier: " . ($table_name // 'undef'));
        die "Invalid identifier: table_name must be a plain SQL identifier\n";
    }
    
    my $schema_info = {
        columns => {},
        primary_keys => [],
        unique_constraints => [],
        foreign_keys => [],
        indexes => []
    };
    
    try {
        my $dbh = $c->model('DBForager')->schema->storage->dbh;
        
        my $sth = $dbh->prepare("DESCRIBE $safe_table");
        $sth->execute();
        
        while (my $row = $sth->fetchrow_hashref()) {
            my $column_name = $row->{Field};
            
            $schema_info->{columns}->{$column_name} = {
                data_type => $row->{Type},
                is_nullable => ($row->{Null} eq 'YES' ? 1 : 0),
                default_value => $row->{Default},
                is_auto_increment => ($row->{Extra} =~ /auto_increment/i ? 1 : 0),
                extra => $row->{Extra},
                size => undef
            };
            
            if ($row->{Key} eq 'PRI') {
                push @{$schema_info->{primary_keys}}, $column_name;
            }
        }
        
        $sth = $dbh->prepare("
            SELECT 
                COLUMN_NAME,
                REFERENCED_TABLE_NAME,
                REFERENCED_COLUMN_NAME,
                CONSTRAINT_NAME
            FROM INFORMATION_SCHEMA.KEY_COLUMN_USAGE 
            WHERE TABLE_SCHEMA = DATABASE() 
            AND TABLE_NAME = ? 
            AND REFERENCED_TABLE_NAME IS NOT NULL
        ");
        $sth->execute($table_name);
        
        while (my $row = $sth->fetchrow_hashref()) {
            push @{$schema_info->{foreign_keys}}, {
                column => $row->{COLUMN_NAME},
                referenced_table => $row->{REFERENCED_TABLE_NAME},
                referenced_column => $row->{REFERENCED_COLUMN_NAME},
                constraint_name => $row->{CONSTRAINT_NAME}
            };
        }

        my $idx_sth = $dbh->prepare("SHOW INDEX FROM `$table_name` WHERE Non_unique = 0 AND Key_name != 'PRIMARY'");
        $idx_sth->execute();
        my %unique_idx_seq;
        while (my $row = $idx_sth->fetchrow_hashref()) {
            $unique_idx_seq{$row->{Key_name}}{$row->{Seq_in_index}} = $row->{Column_name};
        }
        foreach my $idx_name (sort keys %unique_idx_seq) {
            my @cols = map { $unique_idx_seq{$idx_name}{$_} } sort { $a <=> $b } keys %{$unique_idx_seq{$idx_name}};
            push @{$schema_info->{unique_constraints}}, {
                name => $idx_name,
                columns => \@cols
            };
        }

    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_forager_table_schema', 
            "Error getting forager table schema for $table_name: $_");
        die $_;
    };
    
    return $schema_info;
}

sub get_field_comparison :Path('/schema-comparison/get_field_comparison') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_field_comparison',
        "Starting get_field_comparison action");
    
    my $table_name = $c->request->param('table_name');
    my $database = $c->request->param('database');
    
    unless ($table_name && $database) {
        $c->response->status(400);
        $c->stash(json => {
            success => 0,
            error => 'Missing table_name or database parameter'
        });
        $c->forward('View::JSON');
        return;
    }
    
    try {
        # Build comprehensive mapping for this database
        my $result_table_mapping = Comserv::Util::Schema::ResultParser->new->build_result_table_mapping($database, $c);
        
        my $comparison = $self->get_table_result_comparison_v2($c, $table_name, $database, $result_table_mapping);
        
        $c->stash(json => {
            success => 1,
            comparison => $comparison,
            debug_mode => $c->session->{debug_mode} ? 1 : 0
        });
        
    } catch {
        my $error = "Error getting field comparison for $table_name ($database): $_";
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_field_comparison', $error);
        
        $c->response->status(500);
        $c->stash(json => {
            success => 0,
            error => $error
        });
    };
    
    $c->forward('View::JSON');
}

sub get_table_result_comparison_v2 {
    my ($self, $c, $table_name, $database, $result_table_mapping) = @_;
    
    # Get table schema
    my $table_schema;
    eval {
        if ($database eq 'ency') {
            $table_schema = $self->get_ency_table_schema($c, $table_name);
        } elsif ($database eq 'forager') {
            $table_schema = $self->get_forager_table_schema($c, $table_name);
        } else {
            die "Invalid database: $database";
        }
    };
    if ($@) {
        warn "Failed to get table schema for $table_name ($database): $@";
        $table_schema = { columns => {} };
    }
    
    # Check if this table has a corresponding result file using the mapping
    my $table_key = lc($table_name);
    my $result_info = $result_table_mapping->{$table_key};
    my $result_schema = { columns => {} };
    
    if ($result_info && -f $result_info->{result_path}) {
        eval {
            $result_schema = Comserv::Util::Schema::ResultParser->new->get_result_file_schema($result_info->{result_path});
        };
        if ($@) {
            warn "Failed to parse Result file $result_info->{result_path}: $@";
            $result_schema = { columns => {} };
        }
    }
    
    # Create field comparison
    my $comparison = {
        table_name => $table_name,
        database => $database,
        has_result_file => $result_info ? 1 : 0,
        result_name => $result_info ? $result_info->{result_name} : undef,
        result_file_path => $result_info ? $result_info->{result_path} : undef,
        package_table => $result_schema->{table_name},
        fields => {},
        primary_keys => {
            table => $table_schema->{primary_keys} || [],
            result => $result_schema->{primary_keys} || []
        },
        unique_constraints => {
            table => $table_schema->{unique_constraints} || [],
            result => $result_schema->{unique_constraints} || []
        },
        relationships => $result_schema->{relationships} || {},
        raw_package_calls => $result_schema->{raw_package_calls} || []
    };
    
    # Get all unique field names from both sources
    my %all_fields = ();
    if ($table_schema && $table_schema->{columns}) {
        %all_fields = (%all_fields, map { $_ => 1 } keys %{$table_schema->{columns}});
    }
    if ($result_schema && $result_schema->{columns}) {
        %all_fields = (%all_fields, map { $_ => 1 } keys %{$result_schema->{columns}});
    }
    
    # Compare each field
    foreach my $field_name (sort keys %all_fields) {
        my $table_field = $table_schema->{columns}->{$field_name};
        my $result_field = $result_schema->{columns}->{$field_name};
        
        # Add primary key and foreign key status to field data
        if ($table_field) {
            $table_field->{is_primary_key} = (grep { $_ eq $field_name } @{$table_schema->{primary_keys} || []}) ? 1 : 0;
            $table_field->{is_foreign_key} = (grep { $_->{column} eq $field_name } @{$table_schema->{foreign_keys} || []}) ? 1 : 0;
        }
        if ($result_field) {
            $result_field->{is_primary_key} = (grep { $_ eq $field_name } @{$result_schema->{primary_keys} || []}) ? 1 : 0;
            unless ($result_field->{is_foreign_key}) {
                $result_field->{is_foreign_key} = (grep { ($_->{column} || '') eq $field_name } values %{$result_schema->{relationships} || {}}) ? 1 : 0;
            }
            # Default common omitted attributes in Result definitions so UI display
            # and diff detection are consistent with DB side and our normalize rules.
            # (Result files conventionally omit is_nullable etc for non-null columns.)
            $result_field->{is_nullable} //= 0;
            $result_field->{is_auto_increment} //= 0;
            $result_field->{default_value} //= undef;
            $result_field->{extra} = defined $result_field->{extra} ? "$result_field->{extra}" : '';
            if (ref $result_field->{size} eq 'ARRAY') {
                # decimal/varchar precision arrives as [10, 4]; render it the way
                # the DB side reports it ("p,s") so the two columns compare and
                # display alike.
                $result_field->{size} = join(',', @{ $result_field->{size} });
            } elsif (defined $result_field->{size}) {
                $result_field->{size} = 0 + $result_field->{size};
            }
        }
        
        # Also ensure table side has clean values (DB always populates, but be defensive)
        if ($table_field) {
            $table_field->{is_nullable} //= 0;
            $table_field->{is_auto_increment} //= 0;
            $table_field->{default_value} //= undef;
            $table_field->{extra} = defined $table_field->{extra} ? "$table_field->{extra}" : '';
        }
        
        # Clean scalar references from result field for JSON serialization
        my $cleaned_result_field = $result_field ? $self->clean_scalar_refs($result_field) : undef;
        
        $comparison->{fields}->{$field_name} = {
            table => $table_field,
            result => $cleaned_result_field,
            differences => $self->compare_field_attributes($table_field, $result_field, $c, $field_name)
        };
    }
    
    # Add high-level differences for __PACKAGE__ attributes
    $comparison->{differences} = $self->find_schema_differences($table_schema, $result_schema, $table_name);
    
    # Ensure column presence missing_in_database are in differences (for client JS merge from differences, and summary)
    # (find_schema_differences doesn't add per-column presence, only PK/uniques)
    my %db_cols  = map { $_ => 1 } keys %{ $table_schema->{columns} || {} };
    my %res_cols = %{ $result_schema->{columns} || {} };
    foreach my $col (keys %res_cols) {
        unless (exists $db_cols{$col}) {
            push @{ $comparison->{differences} }, {
                type             => 'missing_in_database',
                column           => $col,
                description      => "Column '$col' exists in Result file but not in database",
                result_definition => $res_cols{$col},
            };
        }
    }
    
    # Safety net: guarantee that every Result-only field appears in fields (so admin UI can offer "add to table")
    # Explicitly merge any result columns not in table (defensive after refactor)
    if ($result_schema && $result_schema->{columns}) {
        foreach my $fn (keys %{$result_schema->{columns}}) {
            if (!exists $comparison->{fields}{$fn} || !$comparison->{fields}{$fn}{result}) {
                my $rf = $result_schema->{columns}{$fn};
                $comparison->{fields}{$fn} ||= { table => undef, result => undef, differences => [] };
                $comparison->{fields}{$fn}{result} = $self->clean_scalar_refs($rf);
                # mark as needs add
                $comparison->{fields}{$fn}{table} = undef;
            }
        }
    }
    if ($comparison->{differences}) {
        foreach my $d (@{ $comparison->{differences} }) {
            next unless ($d->{type} || '') eq 'missing_in_database';
            my $fn = $d->{column};
            next unless $fn;
            $comparison->{fields}{$fn} ||= {
                table => undef,
                result => undef,
                differences => []
            };
            if ($d->{result_definition} && !$comparison->{fields}{$fn}{result}) {
                $comparison->{fields}{$fn}{result} = $self->clean_scalar_refs($d->{result_definition});
            }
            if (!@{ $comparison->{fields}{$fn}{differences} || [] }) {
                push @{ $comparison->{fields}{$fn}{differences} }, {
                    type => 'missing_in_table',
                    attribute => 'existence',
                    table_value => undef,
                    result_value => 'present'
                };
            }
        }
    }
    
    # Provide result_file_schema for client-side safety merge in JS (displayFields from result_file_schema.columns)
    $comparison->{result_file_schema} = $result_schema;
    
    return $comparison;
}

sub find_schema_differences {
    my ($self, $db_schema, $result_schema, $actual_table_name) = @_;
    
    my @differences = ();
    
    # Compare __PACKAGE__->table
    if ($result_schema->{table_name} && $actual_table_name && $result_schema->{table_name} ne $actual_table_name) {
        push @differences, {
            type => 'table_name_mismatch',
            attribute => 'table',
            table_value => $actual_table_name,
            result_value => $result_schema->{table_name},
            description => "Table name mismatch in __PACKAGE__->table"
        };
    }
    
    # Column presence/absence differences are already handled by get_table_result_comparison_v2
    # but we can add them here for a summary
    
    # Compare Primary Keys
    my @db_pks = sort @{$db_schema->{primary_keys} || []};
    my @result_pks = sort @{$result_schema->{primary_keys} || []};
    
    if (join(',', @db_pks) ne join(',', @result_pks)) {
        push @differences, {
            type => 'primary_key_mismatch',
            attribute => 'set_primary_key',
            table_value => join(', ', @db_pks) || 'None',
            result_value => join(', ', @result_pks) || 'None',
            description => "Primary key mismatch"
        };
    }
    
    # Compare Unique Constraints
    # DB constraints use MySQL index names; Result file unnamed constraints use 'unnamed' key.
    # We match by name first, then fall back to column-set matching for 'unnamed' Result constraints.
    my %db_uniques     = map { ($_->{name} || 'unnamed') => join(',', sort @{$_->{columns}}) } @{$db_schema->{unique_constraints}   || []};
    my %result_uniques = map { ($_->{name} || 'unnamed') => join(',', sort @{$_->{columns}}) } @{$result_schema->{unique_constraints} || []};

    # Build reverse lookup: column-set => db constraint name (for unnamed matching)
    my %db_cols_to_name = reverse %db_uniques;

    my %matched_db;    # db names that have been matched
    my %matched_result; # result names that have been matched

    # First pass: exact name matches
    foreach my $name (keys %db_uniques) {
        if (exists $result_uniques{$name}) {
            $matched_db{$name} = 1;
            $matched_result{$name} = 1;
            if ($db_uniques{$name} ne $result_uniques{$name}) {
                push @differences, {
                    type => 'unique_constraint_mismatch',
                    attribute => "add_unique_constraint ($name)",
                    table_value => $db_uniques{$name},
                    result_value => $result_uniques{$name},
                    description => "Unique constraint '$name' column mismatch"
                };
            }
        }
    }

    # Second pass: match 'unnamed' Result constraints to DB constraints by column set
    foreach my $rname (keys %result_uniques) {
        next if $matched_result{$rname};
        my $rcols = $result_uniques{$rname};
        if (exists $db_cols_to_name{$rcols}) {
            my $db_name = $db_cols_to_name{$rcols};
            $matched_db{$db_name} = 1;
            $matched_result{$rname} = 1;
            # Columns match - constraint exists in both, just named differently (OK)
        }
    }

    # Report DB constraints not matched
    foreach my $name (keys %db_uniques) {
        next if $matched_db{$name};
        push @differences, {
            type => 'unique_constraint_missing_in_result',
            attribute => "add_unique_constraint ($name)",
            table_value => $db_uniques{$name},
            result_value => undef,
            description => "Unique constraint '$name' missing in Result file"
        };
    }

    # Report Result constraints not matched
    foreach my $name (keys %result_uniques) {
        next if $matched_result{$name};
        push @differences, {
            type => 'unique_constraint_missing_in_table',
            attribute => "add_unique_constraint ($name)",
            table_value => undef,
            result_value => $result_uniques{$name},
            description => "Unique constraint '$name' exists in Result file but not in database"
        };
    }
    
    return \@differences;
}

sub compare_field_attributes {
    my ($self, $table_field, $result_field, $c, $field_name) = @_;
    
    my @differences = ();
    my @attributes = qw(data_type size is_nullable is_auto_increment is_primary_key is_foreign_key default_value extra);
    
    foreach my $attr (@attributes) {
        my $table_value = $table_field ? $table_field->{$attr} : undef;
        my $result_value = $result_field ? $result_field->{$attr} : undef;
        
        my $orig_table = $table_value;
        my $orig_result = $result_value;
        
        $table_value = $self->normalize_field_value($attr, $table_value);
        $result_value = $self->normalize_field_value($attr, $result_value);
        
        if (defined $table_value && defined $result_value) {
            if ($table_value ne $result_value) {
                push @differences, {
                    attribute => $attr,
                    table_value => $table_value,
                    result_value => $result_value,
                    original_table_value => $orig_table,
                    original_result_value => $orig_result,
                    type => 'different'
                };
            }
        } elsif (defined $table_value && !defined $result_value) {
            push @differences, {
                attribute => $attr,
                table_value => $table_value,
                result_value => undef,
                type => 'missing_in_result'
            };
        } elsif (!defined $table_value && defined $result_value) {
            push @differences, {
                attribute => $attr,
                table_value => undef,
                result_value => $result_value,
                type => 'missing_in_table'
            };
        }
    }
    
    return \@differences;
}

sub normalize_field_value {
    my ($self, $attribute, $value) = @_;

    # is_* booleans: undef means "not set" = false = 0, so normalise BEFORE the undef-guard
    if ($attribute =~ /^is_/) {
        return (defined $value && $value) ? 1 : 0;
    }

    # extra: undef and '' are both "nothing extra" — treat as equal
    if ($attribute eq 'extra') {
        return '' unless defined $value;
        return ref($value) ? '' : "$value";
    }

    return undef unless defined $value;

    if ($attribute eq 'data_type') {
        return $self->normalize_data_type($value);
    }
    if ($attribute eq 'size') {
        return "$value" if $value =~ /^[\d,]+$/;
    }
    return "$value";
}

sub normalize_data_type {
    my ($self, $data_type) = @_;
    return Comserv::Util::Schema::Equivalence->normalize_data_type($data_type);
}

sub _is_width_only_type {
    my ($self, $normalized_type) = @_;
    return Comserv::Util::Schema::Equivalence->is_width_only_type($normalized_type);
}

=head2 _is_numeric_type

True for column types whose DEFAULT is a NUMBER. Thin delegate to
C<Comserv::Util::Schema::Equivalence>; kept because tests and older callers
use the controller's historical name.

=cut

sub _is_numeric_type {
    my ($self, $normalized_type) = @_;
    return Comserv::Util::Schema::Equivalence->is_numeric_type($normalized_type);
}

=head2 _numeric_default

A plain decimal literal -> its numeric value, else undef. Thin delegate to
C<Comserv::Util::Schema::Equivalence>.

=cut

sub _numeric_default {
    my ($self, $def) = @_;
    return Comserv::Util::Schema::Equivalence->numeric_default($def);
}

sub _fields_equivalent {
    my ($self, $d, $r) = @_;
    return Comserv::Util::Schema::Equivalence->fields_equivalent($d, $r);
}

sub clean_scalar_refs {
    my ($self, $data) = @_;
    
    return undef unless defined $data;
    
    # If it's a scalar reference, dereference it
    if (ref($data) eq 'SCALAR') {
        return $$data;
    }
    
    # If it's a hash, recursively clean all values
    if (ref($data) eq 'HASH') {
        my $cleaned = {};
        foreach my $key (keys %$data) {
            $cleaned->{$key} = $self->clean_scalar_refs($data->{$key});
        }
        return $cleaned;
    }
    
    # If it's an array, recursively clean all elements
    if (ref($data) eq 'ARRAY') {
        return [ map { $self->clean_scalar_refs($_) } @$data ];
    }
    
    # Otherwise return as-is
    return $data;
}

sub _table_to_class_name {
    my ($table_name) = @_;
    return join('', map { ucfirst(lc($_)) } split(/_/, $table_name));
}

sub get_result_file_path {
    my ($self, $c, $table_name, $database) = @_;

    my $class_name = _table_to_class_name($table_name);
    my $ns = ($database && lc($database) eq 'forager') ? 'Forager' : 'Ency';

    my $base_path = $c->path_to('lib', 'Comserv', 'Model', 'Schema', $ns, 'Result');
    return File::Spec->catfile($base_path, "$class_name.pm");
}

sub determine_result_file_path {
    my ($self, $c, $table_name, $database) = @_;
    return $self->get_result_file_path($c, $table_name, $database);
}

sub _strip_fk_constraints {
    my ($sql) = @_;
    my @lines = split /\n/, $sql;
    my @kept;
    for my $line (@lines) {
        next if $line =~ /^\s*CONSTRAINT\s+/i;
        next if $line =~ /^\s*INDEX\s+.*_idx_/i && $line =~ /REFERENCES/i;
        push @kept, $line;
    }
    my $result = join "\n", @kept;
    $result =~ s/,(\s*\n\s*\))/\n)/g;
    return $result;
}

# ============================================================
# DRILL-DOWN CHAINED ACTIONS (Server → Database → Table → Field)
# Reuses the existing .tt files in admin/schema_compare/
# ============================================================

sub schema_compare :Private {
    my ($self, $c) = @_;

    require Comserv::Model::RemoteDB;
    my $remote_db = Comserv::Model::RemoteDB->new();
    $remote_db->config({});
    my $all_conns = $remote_db->get_all_connections();

    # Collect real connections — skip SQLite offline fallbacks and placeholder credentials (YOUR_*)
    my @primary_conns;
    foreach my $name (keys %$all_conns) {
        my $cfg = $all_conns->{$name}{config};
        next if ($cfg->{db_type} // 'mysql') eq 'sqlite';
        my $host = $cfg->{host} // '';
        next if $host =~ /^YOUR_/i;
        push @primary_conns, $name;
    }

    # Group connections so each distinct DB server process gets its own card.
    # Two connections are the SAME server if they share server_group AND port
    # (even across different IPs — e.g. .222:3306 + .198:3306 on db-server-2).
    # They are DIFFERENT servers if they are on different ports (e.g.
    # MySQL:3307 vs PostgreSQL:5433 on db-server-1) — those each get their own card.
    my %grouped;
    foreach my $name (@primary_conns) {
        my $cfg = $all_conns->{$name}{config};
        my $port = $cfg->{port} // ($cfg->{db_type} && lc($cfg->{db_type}) eq 'postgresql' ? 5432 : 3306);
        # Include port in the group key even when server_group is set so that
        # different service ports stay separate.
        my $group = $cfg->{server_group}
            ? $cfg->{server_group} . ':' . $port
            : sprintf('%s:%s:%s', $cfg->{host} // 'unknown', $port, lc($cfg->{db_type} // 'mysql'));
        $grouped{$group} //= { conns => [], ips => {}, types => {}, dbs => {} };
        push @{ $grouped{$group}{conns} }, $name;
        $grouped{$group}{ips}{ $cfg->{host} } = 1;
        my $t = $cfg->{db_type} // 'mysql';
        $grouped{$group}{types}{$t}++;
        $grouped{$group}{dbs}{ $cfg->{database} } = 1;
    }

    my @servers;
    foreach my $group (sort keys %grouped) {
        my $g = $grouped{$group};
        my @group_ips = sort keys %{ $g->{ips} };
        # Display name = canonical server_group (e.g. "db-server-1:3307"),
        # NOT the raw IPs. The group key already encodes host+port and matches
        # the /admin/schema_compare/server/<group_key> route. Using the raw IP
        # string here broke drill-down navigation (route matches server_group).
        my $display_name = $group;
        my $type_display = join(', ', map { ucfirst($_) } sort keys %{ $g->{types} });
        my $db_count = scalar keys %{ $g->{dbs} };

        # Live-check using the first connection in the group
        my $status = $self->_check_server_live($c, $remote_db, $group, $g->{conns});
        my $live_databases = $self->_live_database_cards(
            $c, $remote_db, $all_conns, $group, $g, $status
        );

        push @servers, {
            name            => $display_name,
            server_group    => $group,
            ips             => \@group_ips,
            db_count        => $db_count,
            type_display    => $type_display,
            running         => $status->{running},
            status          => $status->{status},
            db_ok           => $status->{db_ok},
            db_error        => $status->{db_error} || '',
            routes          => $status->{routes} || [],
            live_databases  => $live_databases,
        };
    }

    # Environment context for the template dropdown
    my $active_env = 'production';
    my @available_envs;
    eval {
        require Comserv::Util::DatabaseEnv;
        my $db_env = Comserv::Util::DatabaseEnv->new();
        $active_env = $db_env->get_active_environment($c);
        @available_envs = @{ $db_env->get_available_environments($c, 'ency') };
    };

    $c->stash(
        template              => 'admin/schema_compare/schema_compare.tt',
        servers               => \@servers,
        server_count          => scalar(@servers),
        active_environment    => $active_env,
        available_environments => \@available_envs,
    );
}

# ---------------------------------------------------------------
# Two-tier live check for a server group.
#
# ---------------------------------------------------------------
# Two-tier live check for a server group.
#
# A group may have several routes to the SAME physical server (e.g.
# db-server-dev is reached both via LAN 192.168.1.198 and via ZeroTier
# 172.30.161.222). We therefore probe EVERY connection in the group and
# report the best outcome: reachable if ANY route's TCP connect() succeeds,
# login-OK if ANY route authenticates. This way a card stays "Active" when
# at least one route works, even if another route (e.g. a LAN interface with
# a stalled reverse-DNS handshake) is currently dead.
#
# Tier 1 — reachability: TCP connect() to host:port confirms the server
#   process is listening. Drives `status` (active/offline).
# Tier 2 — login: a real authenticated DBI connect + SELECT 1, surfaced as
#   `db_error` so config problems are visible separately from liveness.
#
# Returns { running, status, db_ok, db_error, routes }
#   status  => 'active' | 'offline'
#   db_ok   => 0|1
#   db_error=> '' | '<message>'   (last failing route's error, if any)
#   routes  => [ { host, port, reachable, db_ok, error } ]  (per-route detail)
# ---------------------------------------------------------------
sub _check_server_live {
    my ($self, $c, $remote_db, $group_name, $conns_for_group) = @_;

    return { running => 0, status => 'offline', db_ok => 0, db_error => '', routes => [] }
        unless $conns_for_group && @$conns_for_group;

    my $all = $remote_db->get_all_connections();
    require IO::Socket::INET;

    my $any_reachable = 0;
    my $any_db_ok     = 0;
    my $last_error    = '';
    my @routes;

    # Collapse credential slots that share host:port. db-server-1:3307 has
    # app/admin/fallback/production_server — four logins, ONE Maria listener.
    # Listing each slot as a Host line made it look like four databases.
    my %by_endpoint;
    for my $conn_name (@$conns_for_group) {
        my $cfg = $all->{$conn_name}{config}
            or next;
        my $host = $cfg->{host} || 'localhost';
        my $port = $cfg->{port} || 3306;
        my $key  = lc("$host:$port");
        $by_endpoint{$key} ||= { host => $host, port => $port, conns => [] };
        push @{ $by_endpoint{$key}{conns} }, $conn_name;
    }

    for my $key ( sort keys %by_endpoint ) {
        my $ep   = $by_endpoint{$key};
        my $host = $ep->{host};
        my $port = $ep->{port};

        # Tier 1: one TCP probe per unique host:port.
        my $sock = IO::Socket::INET->new(
            PeerHost => $host,
            PeerPort => $port,
            Proto    => 'tcp',
            Timeout  => 3,
        );
        my $reachable = $sock ? 1 : 0;
        close($sock) if $sock;
        $any_reachable ||= $reachable;

        my ( $db_ok, $err ) = ( 0, '' );
        if ($reachable) {
            for my $conn_name ( @{ $ep->{conns} } ) {
                my $dbh = eval { $remote_db->get_connection( undef, $conn_name ) };
                if ($dbh) {
                    $db_ok = eval {
                        my $sth = $dbh->prepare('SELECT 1');
                        $sth->execute();
                        $sth->finish;
                        1;
                    } ? 1 : 0;
                    $dbh->disconnect;
                    last if $db_ok;
                }
                else {
                    $err = $remote_db->last_connection_error || 'login failed';
                    $err =~ s/\s+/ /g;
                    $err = substr( $err, 0, 160 );
                }
            }
            $any_db_ok ||= $db_ok;
            $last_error = $err if $err && !$db_ok;
        }
        else {
            $err        = "no service on $host:$port (TCP)";
            $last_error ||= $err;
        }

        push @routes, {
            host       => $host,
            port       => $port,
            reachable  => $reachable,
            db_ok      => $db_ok,
            error      => $err,
            slot_count => scalar @{ $ep->{conns} },
        };
    }

    return {
        running   => $any_reachable,
        status    => $any_reachable ? 'active' : 'offline',
        db_ok     => $any_db_ok,
        db_error  => $any_db_ok ? '' : $last_error,
        routes    => \@routes,
    };
}

# ==================================================================
# Helper: match connections by group key
# Group key format is "server_group:port" (e.g. "db-server-1:3307")
# or "host:port:dbtype" (e.g. "192.168.1.20:3307:mysql").
# ==================================================================
sub _match_group_connections {
    my ($self, $all_conns, $group_key) = @_;

    my ($name_part, $port_str, $type_part) = split(/:/, $group_key, 3);
    defined $name_part or return ();

    my @matches;
    foreach my $name (keys %$all_conns) {
        my $cfg = $all_conns->{$name}{config};
        next if ($cfg->{db_type} // 'mysql') eq 'sqlite';
        next if ($cfg->{host} // '') =~ /^YOUR_/i;

        my $p = $cfg->{port} // ($cfg->{db_type} && lc($cfg->{db_type}) eq 'postgresql' ? 5432 : 3306);
        next unless $p eq $port_str;

        if (defined $cfg->{server_group}) {
            # Has explicit server_group — must match name AND port
            next unless $cfg->{server_group} eq $name_part;
        } else {
            # No server_group — must match host AND port AND db_type
            next unless $cfg->{host} eq $name_part;
            next unless (lc($cfg->{db_type} // 'mysql')) eq ($type_part // 'mysql');
        }
        push @matches, $name;
    }
    return @matches;
}

# Pick a live connection for a database within a group.
#
# The group's connections are NOT all reachable: a group can contain dead rows
# (placeholder credentials, offline hosts, wrong-port fallbacks). Previously a
# caller did a single `grep` and used whichever connection happened to be first
# in hash order, so the schema-compare display nondeterministically bound itself
# to a dead connection: get_connection() returned undef, the DB column list came
# back empty, and the page silently rendered with the table side missing (only
# Result rows shown). That made the page appear to "break" on reload even though
# nothing had changed.
#
# Fix: walk the matching connections in priority order and return a handle from
# the first one that actually connects, together with its name.
# Returns ($dbh, $conn_name); both undef if nothing connects.
sub _safe_ident {
    my ($self, $name) = @_;
    return undef unless defined $name && $name =~ /\A[A-Za-z0-9_]+\z/;
    return $name;
}

sub _endpoint_key {
    my ($self, $cfg) = @_;
    return '' unless $cfg && $cfg->{host};
    my $port = $cfg->{port} // ($self->_is_postgresql($cfg) ? 5432 : 3306);
    return lc($cfg->{host}) . ':' . $port;
}

# Other secret slots on the same host:port. db-server-1:3307 and
# db-server-2:3307 are one Maria listener; only one of those logins
# (shanta_forager in production_forager) is granted from this workstation.
sub _same_endpoint_names {
    my ($self, $all_conns, $conn_names) = @_;
    my %have = map { $_ => 1 } @$conn_names;
    my $endpoint = '';
    for my $n (@$conn_names) {
        $endpoint = $self->_endpoint_key($all_conns->{$n}{config});
        last if $endpoint;
    }
    return () unless $endpoint;
    my @extra;
    for my $name (sort keys %$all_conns) {
        next if $have{$name};
        my $cfg = $all_conns->{$name}{config} or next;
        next if ($cfg->{db_type} // 'mysql') eq 'sqlite';
        push @extra, $name if $self->_endpoint_key($cfg) eq $endpoint;
    }
    return @extra;
}

sub _use_database {
    my ($self, $dbh, $db_name, $is_pg) = @_;
    return 1 if $is_pg;
    my $ident = $self->_safe_ident($db_name) or return 0;
    my $current = eval { $dbh->selectrow_array('SELECT DATABASE()') };
    return 1 if defined $current && lc($current) eq lc($ident);
    eval { $dbh->do("USE `$ident`") };
    return $@ ? 0 : 1;
}

# Last resort: the Maria user that is actually granted. Passwords stay in
# the secret files; this only retries shanta_forager passwords already stored
# for other slots, against the host:port of the card the admin opened.
sub _try_forager_login {
    my ($self, $all_conns, $host, $port) = @_;
    return (undef, undef) unless $host && $port;
    my %seen;
    for my $name (sort keys %$all_conns) {
        my $cfg = $all_conns->{$name}{config} or next;
        next unless ($cfg->{username} // '') eq 'shanta_forager';
        next unless defined $cfg->{password} && $cfg->{password} ne '';
        next if $seen{$cfg->{password}}++;
        my $dsn = "DBI:MariaDB:host=$host;port=$port";
        my $dbh = eval {
            DBI->connect($dsn, 'shanta_forager', $cfg->{password}, {
                RaiseError => 0, PrintError => 0, mariadb_connect_timeout => 8,
            });
        };
        return ($dbh, $name) if $dbh;
    }
    return (undef, undef);
}

sub _group_host_port {
    my ($self, $all_conns, $conn_names) = @_;
    for my $n (@$conn_names) {
        my $cfg = $all_conns->{$n}{config} or next;
        next unless $cfg->{host};
        my $port = $cfg->{port} // ($self->_is_postgresql($cfg) ? 5432 : 3306);
        return ($cfg->{host}, $port, $self->_is_postgresql($cfg));
    }
    return ();
}

sub _pick_live_connection {
    my ($self, $remote_db, $all_conns, $conn_names, $db_name) = @_;

    my @pool = (@$conn_names, $self->_same_endpoint_names($all_conns, $conn_names));
    my @matching = grep {
        my $cfg = $all_conns->{$_}{config} || {};
        lc($cfg->{database} // $_) eq lc($db_name // '')
    } @pool;
    my @rest = grep {
        my $cfg = $all_conns->{$_}{config} || {};
        lc($cfg->{database} // $_) ne lc($db_name // '')
    } @pool;
    my @ordered = (@matching, @rest);
    @ordered = sort {
        ($all_conns->{$a}{priority} // 999) <=> ($all_conns->{$b}{priority} // 999)
        || $a cmp $b
    } @ordered;

    for my $conn_name (@ordered) {
        my $dbh = eval { $remote_db->get_connection(undef, $conn_name) };
        next unless $dbh;
        my $cfg = $all_conns->{$conn_name}{config} || {};
        my $is_pg = $self->_is_postgresql($cfg);
        unless ($self->_use_database($dbh, $db_name, $is_pg)) {
            $dbh->disconnect;
            next;
        }
        return ($dbh, $conn_name);
    }

    my ($host, $port, $is_pg) = $self->_group_host_port($all_conns, $conn_names);
    return (undef, undef) if $is_pg;
    my ($dbh, $via) = $self->_try_forager_login($all_conns, $host, $port);
    if ($dbh) {
        unless ($self->_use_database($dbh, $db_name, 0)) {
            $dbh->disconnect;
            return (undef, undef);
        }
        return ($dbh, $via);
    }
    return (undef, undef);
}

# One card per host:port:database. A failed login must still show that host
# (192.168.1.198 must not disappear behind the ZeroTier address in the same group).
sub _live_database_cards {
    my ($self, $c, $remote_db, $all_conns, $group, $g, $status) = @_;

    my %route;
    for my $r (@{ $status->{routes} || [] }) {
        $route{ lc(($r->{host} // '') . ':' . ($r->{port} // '')) } = $r;
    }

    my %by_ep;
    for my $conn_name (@{ $g->{conns} || [] }) {
        my $cfg = $all_conns->{$conn_name}{config} or next;
        my $host = $cfg->{host} // '';
        next unless length $host;
        my $port = $cfg->{port} // ($self->_is_postgresql($cfg) ? 5432 : 3306);
        my $ek = lc("$host:$port");
        $by_ep{$ek} ||= {
            host => $host, port => $port, conns => [], dbs => {},
            engine => $self->_is_postgresql($cfg) ? 'postgresql' : 'mysql',
        };
        push @{ $by_ep{$ek}{conns} }, $conn_name;
        $by_ep{$ek}{dbs}{ $cfg->{database} } = 1 if $cfg->{database};
    }

    my @cards;
    for my $ek (sort keys %by_ep) {
        my $ep = $by_ep{$ek};
        my $rt = $route{$ek} || {};
        my $err = $rt->{error} || '';
        $err =~ s/\s+/ /g;
        $err = substr($err, 0, 180);

        if ($rt->{db_ok}) {
            my ($conn_name, $rows, $cfg) = $self->_catalog_for_group(
                $remote_db, $all_conns, $ep->{conns}
            );
            if ($conn_name && $rows) {
                my $is_pg = $self->_is_postgresql($cfg);
                for my $row (@$rows) {
                    next unless $row->{name} && $row->{name} =~ /\A[A-Za-z0-9_]+\z/;
                    push @cards, {
                        key          => $conn_name . '|' . $row->{name},
                        name         => $row->{name},
                        host         => $ep->{host},
                        port         => $ep->{port},
                        server_group => $group,
                        conn_name    => $conn_name,
                        table_count  => $row->{table_count},
                        row_count    => $row->{row_count},
                        has_counts   => defined $row->{table_count} ? 1 : 0,
                        comparable   => 1,
                        engine       => $is_pg ? 'postgresql' : 'mysql',
                        error        => '',
                    };
                }
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_live_database_cards',
                    "$group $ep->{host}:$ep->{port} via $conn_name: " . scalar(@$rows) . ' databases');
                next;
            }
            $err ||= $remote_db->last_connection_error || 'catalog query failed';
        }

        $err ||= $rt->{reachable} ? 'TCP open, MariaDB sent no greeting' : 'no TCP listener';
        for my $db_name (sort keys %{ $ep->{dbs} }) {
            push @cards, {
                key          => '',
                name         => $db_name,
                host         => $ep->{host},
                port         => $ep->{port},
                server_group => $group,
                comparable   => 0,
                has_counts   => 0,
                engine       => $ep->{engine},
                error        => $err,
            };
        }
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_live_database_cards',
            "$group $ep->{host}:$ep->{port} not usable: $err");
    }

    @cards = sort {
        $a->{host} cmp $b->{host} || $a->{port} <=> $b->{port} || $a->{name} cmp $b->{name}
    } @cards;
    return \@cards;
}

sub _catalog_for_group {
    my ($self, $remote_db, $all_conns, $conn_names) = @_;
    for my $conn_name (@$conn_names) {
        my $cfg = $all_conns->{$conn_name}{config} or next;
        my $dbh = eval { $remote_db->get_connection(undef, $conn_name) };
        next unless $dbh;
        my $is_pg = $self->_is_postgresql($cfg);
        my $rows = eval { Comserv::Util::DatabaseCompare->catalog_counts($dbh, $is_pg) };
        my $err = $@;
        $dbh->disconnect;
        next if $err || !$rows || !@$rows;
        return ($conn_name, $rows, $cfg);
    }
    return;
}

sub schema_compare_server :Path('/admin/schema_compare/server') :Args(1) {
    my ($self, $c, $group_key) = @_;

    require Comserv::Model::RemoteDB;
    my $remote_db = Comserv::Model::RemoteDB->new();
    $remote_db->config({});
    my $all_conns = $remote_db->get_all_connections();

    my @conns_for_group = $self->_match_group_connections($all_conns, $group_key);

    my @databases;
    my %seen_db;
    foreach my $conn_name (@conns_for_group) {
        my $cfg = $all_conns->{$conn_name}{config};
        my $db_name = $cfg->{database} // $conn_name;
        my $db_type = $cfg->{db_type} // 'mysql';

        # Deduplicate — same database name across multiple IPs (e.g. ency on
        # both .222 and .198) is one database, not two.
        next if $seen_db{$db_name}++;

        my $dbh = eval { $remote_db->get_connection(undef, $conn_name) };

        my $table_count = 0;
        my $size_kb     = 0;
        my $status      = 'unreachable';
        if ($dbh) {
            $status = 'active';
            my $is_pg = $self->_is_postgresql($cfg);
            ($table_count, $size_kb) = $self->_dbh_catalog_stats($dbh, $db_name, $is_pg);
            $dbh->disconnect;
        }

        my $size_display = $size_kb ? "$size_kb KB" : '—';

        push @databases, {
            name        => $db_name,
            type        => $db_type,
            table_count => $table_count,
            size        => $size_display,
            size_kb     => $size_kb || 0,
            status      => $status,
        };
    }

    $c->stash(
        template  => 'admin/schema_compare/databases.tt',
        server    => { name => $group_key, ip => $group_key, container_count => 0 },
        databases => \@databases,
    );
}

sub schema_compare_database :Path('/admin/schema_compare/server') :Args(3) {
    my ($self, $c, $group_key, undef, $db_name) = @_;

    require Comserv::Model::RemoteDB;
    my $remote_db = Comserv::Model::RemoteDB->new();
    $remote_db->config({});
    my $all_conns = $remote_db->get_all_connections();

    # Find a connection that matches this group key + database
    my @group_conns = $self->_match_group_connections($all_conns, $group_key);

    # Get live tables from the database.
    # Use a LIVE connection (priority order + fallback) — a single first-match
    # grep can bind to a dead connection in the group and silently report the
    # database as empty.
    my %db_tables;  # name => { row_count, size_kb, size }
    my $is_pg = 0;
    my $live_columns = {};  # lc(table) => { lc(col) => col hash }
    my $live_keys    = {};  # lc(table) => { primary_keys, uniques }
    my ($dbh, $conn_name) = $self->_pick_live_connection(
        $remote_db, $all_conns, \@group_conns, $db_name
    );
    if ($dbh) {
        my $cfg = $all_conns->{$conn_name}{config} // {};
        $is_pg = $self->_is_postgresql($cfg);
        if ($dbh) {
            # Verify which database we are actually connected to.
            # MySQL: DATABASE(); PostgreSQL: current_database() — never SELECT DATABASE() on Pg (#2322).
            my $actual_db = $self->_dbh_current_database($dbh, $is_pg);
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'schema_compare_database',
                "Connected via $conn_name to database: "
                . ($actual_db // '(unknown)')
                . " (requested: $db_name, engine="
                . ($is_pg ? 'postgresql' : 'mysql')
                . ")");

            eval {
                my @all_tables = $self->_dbh_list_tables($dbh, $is_pg);

                foreach my $tname (@all_tables) {
                    my ($row_count, $size_kb) = $self->_dbh_table_stats($dbh, $db_name, $tname, $is_pg);

                    $db_tables{ lc($tname) } = {
                        name        => $tname,
                        row_count   => $row_count || 0,
                        size_kb     => $size_kb || 0,
                        size        => ($size_kb ? "$size_kb KB" : '—'),
                        status      => 'active',
                        in_table    => 1,
                    };
                }
            };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'schema_compare_database',
                    "Table list failed for $db_name via $conn_name: $@");
            }
            # Bulk column + key catalog for tables-list drift flags (todo #2731).
            # One information_schema pass, then the dbh is closed — comparison
            # itself is pure Equivalence, no further live queries.
            eval {
                my $insp = Comserv::Util::Schema::Inspector->new();
                my $cat  = $actual_db // $db_name;
                $live_columns = $insp->list_all_columns($dbh, $cat, $is_pg) || {};
                $live_keys    = $insp->list_all_keys($dbh, $cat, $is_pg) || {};
            };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'schema_compare_database',
                    "Bulk catalog failed for $db_name via $conn_name: $@");
            }
            $dbh->disconnect;
        }
    }

    # === Determine which Result schema to use based on database name / engine ===
    # PG catalog (csc / accounting) maps to Schema::Accounting::Result, not Ency.
    my $result_schema = $is_pg
        ? 'accounting'
        : (lc($db_name) =~ /forager/ ? 'forager' : 'ency');

    # Determine project root for relative path calculation
    my $app_root = $c->path_to('.')->stringify;
    $app_root =~ s{/+$}{};

    # Discover Result files for the relevant schema
    my $result_mapping = {};
    my $result_count   = 0;
    my @result_files   = ();
    my @result_extract_failures = ();
    eval {
        my $parser = Comserv::Util::Schema::ResultParser->new();
        @result_files = $parser->get_all_result_files($result_schema, $c);
        $result_count = scalar(@result_files);

        # Build mapping with failure tracking
        foreach my $rf (@result_files) {
            my $table_name = $parser->extract_table_name_from_result_file($rf->{path});
            if ($table_name) {
                $result_mapping->{lc($table_name)} = {
                    result_name => $rf->{name},
                    result_path => $rf->{path},
                };
            } else {
                # Fallback: use the filename (without .pm) so the file still
                # appears in "Result files without tables" and can be added.
                ($table_name = $rf->{name}) =~ s/\.pm$//;
                $result_mapping->{lc($table_name)} = {
                    result_name => $rf->{name},
                    result_path => $rf->{path},
                };
                push @result_extract_failures, {
                    name => $rf->{name},
                    path => $rf->{path},
                };
            }
        }
    };

    # Also keep ENCY total for the verification header (always shown)
    my $ency_result_count = 0;
    my @ency_result_files = ();
    eval {
        my $parser = Comserv::Util::Schema::ResultParser->new();
        @ency_result_files = $parser->get_all_result_files('ency', $c);
        $ency_result_count = scalar(@ency_result_files);
    };

    # === Build three-way split using actual Result file mapping ===
    my (@both, @table_only, @result_only);

    # Track which result table names were matched (for debugging)
    my %matched_result_names;

    my $preview_parser = Comserv::Util::Schema::ResultParser->new();
    foreach my $tname (sort keys %db_tables) {
        my $tinfo = $db_tables{$tname};
        if (exists $result_mapping->{lc($tname)}) {
            $matched_result_names{lc($tname)} = 1;
            my $rpath = $result_mapping->{lc($tname)}{result_path};
            my $preview = $preview_parser->preview_fields($rpath);
            my $keys = $live_keys->{lc($tname)} || {};
            my $cmp  = Comserv::Util::Schema::Equivalence->compare_table(
                table_name          => $tinfo->{name},
                has_table           => 1,
                has_result          => 1,
                db_columns          => $live_columns->{lc($tname)} || {},
                result_columns      => $preview->{fields} || $preview->{columns} || {},
                db_primary_keys     => $keys->{primary_keys} || [],
                result_primary_keys => $preview->{primary_keys} || [],
                db_uniques          => $keys->{uniques} || [],
                result_uniques      => $preview->{unique_constraints} || [],
            );
            push @both, {
                %$tinfo,
                has_result   => 1,
                result_name  => $result_mapping->{lc($tname)}{result_name},
                result_path  => $rpath,
                result_rel_path => ($rpath // '') =~ s{^\Q$app_root\E/?}{}r,
                fields       => $preview->{fields} || [],
                field_count  => $preview->{field_count} || 0,
                primary_keys => $preview->{primary_keys} || [],
                has_problem  => $cmp->{has_problem} ? 1 : 0,
                issue_count  => $cmp->{issue_count} || 0,
                issues       => $cmp->{issues} || [],
            };
        } else {
            my $cmp = Comserv::Util::Schema::Equivalence->compare_table(
                table_name => $tinfo->{name},
                has_table  => 1,
                has_result => 0,
                db_columns => $live_columns->{lc($tname)} || {},
            );
            push @table_only, {
                %$tinfo,
                has_result  => 0,
                result_name => undef,
                has_problem => $cmp->{has_problem} ? 1 : 0,
                issue_count => $cmp->{issue_count} || 0,
                issues      => $cmp->{issues} || [],
            };
        }
    }

    # Explicitly find result files whose table name is NOT in the live DB.
    # Attach parsed columns so tables.tt can preview fields before Create Table.
    my @orphaned_result_files = ();
    my $orphan_parser = Comserv::Util::Schema::ResultParser->new();
    foreach my $tname (sort keys %$result_mapping) {
        if (!exists $db_tables{lc($tname)}) {
            my $rpath = $result_mapping->{$tname}{result_path};
            my $rname = $result_mapping->{$tname}{result_name};
            my $rel   = $rpath =~ s{^\Q$app_root\E/?}{}r;

            my $preview = $orphan_parser->preview_fields($rpath);
            my $columns = $preview->{columns} || {};
            my @fields  = @{ $preview->{fields} || [] };
            my @pks     = @{ $preview->{primary_keys} || [] };

            push @orphaned_result_files, {
                result_name => $rname,
                result_path => $rpath,
                result_rel_path => $rel,
                extracted_table_name => $tname,
                columns     => $columns,
                fields      => [ @fields ],
                primary_keys => [ @pks ],
                field_count => scalar(@fields),
            };
            my $cmp = Comserv::Util::Schema::Equivalence->compare_table(
                table_name     => $tname,
                has_table      => 0,
                has_result     => 1,
                result_columns => $preview->{fields} || $columns,
            );
            push @result_only, {
                name        => $tname,
                row_count   => 0,
                size_kb     => 0,
                size        => '—',
                status      => 'result-only',
                in_table    => 0,
                has_result  => 1,
                result_name => $rname,
                result_path => $rpath,
                result_rel_path => $rel,
                columns     => $columns,
                fields      => [ @fields ],
                primary_keys => [ @pks ],
                field_count => scalar(@fields),
                has_problem => $cmp->{has_problem} ? 1 : 0,
                issue_count => $cmp->{issue_count} || 0,
                issues      => $cmp->{issues} || [],
            };
        }
    }

    # Extra diagnostic stash
    my $db_table_count = scalar(keys %db_tables);
    my $matched_count = scalar(keys %matched_result_names);
    my $orphaned_count = scalar(@orphaned_result_files);
    my $both_problem_count = scalar(grep { $_->{has_problem} } @both);
    my $problem_table_count = $both_problem_count
        + scalar(grep { $_->{has_problem} } @table_only)
        + scalar(grep { $_->{has_problem} } @result_only);
    my $listed_table_count = @both + @table_only + @result_only;

    $c->stash(
        template => 'admin/schema_compare/tables.tt',
        server   => { name => $group_key, ip => $group_key },
        db       => { name => $db_name },
        both       => \@both,
        table_only => \@table_only,
        result_only=> \@result_only,
        ency_result_count => $ency_result_count,
        result_schema     => $result_schema,
        result_count      => $result_count,
        result_files      => \@result_files,
        result_extract_failures => \@result_extract_failures,
        db_table_count    => $db_table_count,
        matched_count     => $matched_count,
        orphaned_result_files => \@orphaned_result_files,
        orphaned_count      => $orphaned_count,
        both_problem_count  => $both_problem_count,
        problem_table_count => $problem_table_count,
        listed_table_count  => $listed_table_count,
    );
}

sub schema_compare_table :Path('/admin/schema_compare/server') :Args(5) {
    my ($self, $c, $group_key, undef, $db_name, undef, $table_name) = @_;

    require Comserv::Model::RemoteDB;
    my $remote_db = Comserv::Model::RemoteDB->new();
    $remote_db->config({});
    my $all_conns = $remote_db->get_all_connections();

    my @group_conns = $self->_match_group_connections($all_conns, $group_key);

    # --- Get DB column definitions ---
    # Pick a LIVE connection (priority order + fallback). A single first-match
    # grep used to bind to a dead connection in the group, leaving %db_columns
    # empty so the page rendered with the table side missing.
    my %db_columns;  # lc(name) => { name, data_type, size, is_nullable, default_value, extra, comment }
    my $is_pg = 0;
    {
        my ($dbh, $live_conn) = $self->_pick_live_connection(
            $remote_db, $all_conns, \@group_conns, $db_name
        );
        if ($dbh) {
            my $cfg = $all_conns->{$live_conn}{config} // {};
            $is_pg = $self->_is_postgresql($cfg);
            %db_columns = $self->_dbh_list_columns($dbh, $table_name, $is_pg);
            $dbh->disconnect;
        }
    }

    # --- Get Result file column definitions ---
    my %result_columns;  # lc(name) => { name, data_type, size, is_nullable, default_value }
    {
        my $result_schema = $is_pg
            ? 'accounting'
            : (lc($db_name) =~ /forager/ ? 'forager' : 'ency');
        my $parser = Comserv::Util::Schema::ResultParser->new();
        my @result_files = $parser->get_all_result_files($result_schema, $c);

        my $result_file_path;
        foreach my $rf (@result_files) {
            my $rf_table = $parser->extract_table_name_from_result_file($rf->{path});
            $rf_table ||= $rf->{name};
            $rf_table =~ s/\.pm$//;
            if (lc($rf_table) eq lc($table_name)) {
                $result_file_path = $rf->{path};
                last;
            }
        }

        if ($result_file_path) {
            # preview_fields flattens ARRAY/HASH attrs to scalars so TT can
            # print them, and fills extra/comment (previously hard-coded '').
            my $preview = $parser->preview_fields($result_file_path);
            foreach my $disp (@{ $preview->{fields} }) {
                $result_columns{ lc($disp->{name}) } = $disp;
            }
        }
    }

    # --- Build rows: two per field (Table + Result) ---
    my %all_seen;
    $all_seen{$_} = 1 for (keys %db_columns, keys %result_columns);

    my @field_rows;
    foreach my $fname (sort keys %all_seen) {
        my $d     = $db_columns{$fname};
        my $r     = $result_columns{$fname};
        my $in_table  = $d ? 1 : 0;
        my $in_result = $r ? 1 : 0;

        # --- Table row (always shown if field exists in DB) ---
        if ($d) {
            my $match = $self->_fields_equivalent($d, $r);
            my $row_class = 'table-row';
            $row_class .= ' all-match' if $match;
            $row_class .= ' has-diff'   if !$match;
            push @field_rows, {
                row_class    => $row_class,
                source       => 'Table',
                name         => $d->{name},
                data_type    => $d->{data_type},
                size         => $d->{size},
                nullable     => $d->{is_nullable},
                default_val  => (defined $d->{default_value} ? $d->{default_value} : 'NULL'),
                extra        => $d->{extra} // '',
                comment      => $d->{comment} // '',
                status       => $match ? 'Match' : 'Table',
                has_result   => $r ? 1 : 0,
                has_diff     => $match ? 0 : 1,
                show_update  => $r && !$match ? 1 : 0,
                show_drop    => 1,
                show_add_result => $r ? 0 : 1,
            };
        }

        # --- Result row (only shown if field exists in Result file) ---
        if ($r) {
            my $match = $self->_fields_equivalent($d, $r);
            my $row_class = 'result-row';
            $row_class .= ' all-match' if $match;
            $row_class .= ' has-diff'   if !$match;
            push @field_rows, {
                row_class    => $row_class,
                source       => 'Result',
                name         => $r->{name},
                data_type    => $r->{data_type},
                size         => (($r->{size} // '') ne '' ? $r->{size} : "\x{2014}"),
                nullable     => $r->{nullable} // "\x{2014}",
                default_val  => $r->{default_val} // (defined $r->{default_value} ? $r->{default_value} : 'NULL'),
                extra        => $r->{extra} // '',
                comment      => $r->{comment} // '',
                status       => $match ? 'Match' : 'Result',
                has_result   => $d ? 1 : 0,
                has_diff     => $match ? 0 : 1,
                show_update  => (!$match) ? 1 : 0,
                show_drop    => 0,
                show_add_result => 0,
                show_update_result => ($d && !$match) ? 1 : 0,
            };
        }
    }

    $c->stash(
        template => 'admin/schema_compare/fields.tt',
        server   => { name => $group_key },
        db       => { name => $db_name },
        table    => { name => $table_name },
        fields   => \@field_rows,
        table_name => $table_name,
    );
}

# AJAX endpoint: refresh status for one server (live connect test)
sub refresh_server_status :Path('/admin/schema_compare/refresh_server') :Args(1) {
    my ($self, $c, $group_key) = @_;

    require Comserv::Model::RemoteDB;
    my $remote_db = Comserv::Model::RemoteDB->new();
    $remote_db->config({});
    my $all_conns = $remote_db->get_all_connections();

    my @conns_for_group = $self->_match_group_connections($all_conns, $group_key);

    my $running = 0;
    my $table_count = 0;
    my $db_error = '';
    foreach my $c (@conns_for_group) {
        my $dbh = eval { $remote_db->get_connection(undef, $c) };
        if ($dbh) {
            eval {
                my $sth = $dbh->prepare("SELECT 1");
                $sth->execute();
                $sth->finish;
                $running = 1;

                # Sum tables from EVERY reachable database on this IP
                $sth = $dbh->prepare("SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = ?");
                $sth->execute($all_conns->{$c}{config}{database} // $c);
                my ($cnt) = $sth->fetchrow_array;
                $table_count += $cnt || 0;
                $sth->finish;
            };
            $dbh->disconnect;
            # do NOT break – we want the sum from all databases
        } else {
            $db_error = $remote_db->last_connection_error || 'login failed';
            $db_error =~ s/\s+/ /g;
            $db_error = substr($db_error, 0, 160);
        }
    }

    our %SERVER_STATUS_CACHE;
    $SERVER_STATUS_CACHE{$group_key} = {
        running     => $running,
        table_count => $table_count,
        status      => $running ? 'active' : 'offline',
        db_error    => $db_error,
    };

    $c->stash(json => {
        success     => 1,
        ip          => $group_key,
        running     => $running,
        table_count => $table_count,
        status      => $running ? 'active' : 'offline',
        db_error    => $db_error,
    });
    $c->forward('View::JSON');
}

__PACKAGE__->meta->make_immutable;

1;
