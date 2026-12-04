package Comserv::Controller::RemoteDB;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use JSON;
use Try::Tiny;
use Data::Dumper;
use Comserv::Util::Logging;
use Comserv::Util::AdminAuth;
use Comserv::Util::DbConfigPassword;
use Catalyst::Utils;  # For path_to
use Digest::SHA qw(sha256_hex);

BEGIN { extends 'Catalyst::Controller'; }

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

has 'admin_auth' => (
    is => 'ro',
    default => sub { Comserv::Util::AdminAuth->new }
);

has 'db_pw' => (
    is => 'ro',
    default => sub { Comserv::Util::DbConfigPassword->new }
);

# Prefer the Catalyst-registered model (Model::RemoteDB now extends Catalyst::Model).
# from_context still handles bare class-name strings during mid-reload windows.
sub _remote_db {
    my ($self, $c) = @_;
    require Comserv::Model::RemoteDB;
    return Comserv::Model::RemoteDB->from_context($c);
}

# Main page for remote database management
sub index :Path :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', "Accessing remote database management page");
    
    my $remote_db = $self->_remote_db($c);
    my $connections = $remote_db->get_all_connections();
    
    $c->stash(
        template => 'remotedb/index.tt',
        connections => $connections,
    );
}

# Add a new remote database connection
sub add_connection :Path('add') :Args(0) {
    my ($self, $c) = @_;
    
    if ($c->req->method eq 'POST') {
        my $params = $c->req->params;
        
        # Validate required parameters
        my @required = qw(conn_name db_type host port database username password);
        my @missing;
        foreach my $field (@required) {
            push @missing, $field unless defined $params->{$field} && length $params->{$field};
        }
        
        if (@missing) {
            $c->stash(
                error_msg => 'Missing required fields: ' . join(', ', @missing),
                form_data => $params,
            );
        } else {
            # Create connection config
            my $conn_config = {
                db_type  => $params->{db_type},
                host     => $params->{host},
                port     => $params->{port},
                database => $params->{database},
                username => $params->{username},
                password => $params->{password},
            };
            
            # Test the connection
            my $remote_db = $self->_remote_db($c);
            $remote_db->add_connection($params->{conn_name}, $conn_config);
            
            my $dbh = $remote_db->get_connection($c, $params->{conn_name});
            
            if ($dbh) {
                # Connection successful, update the configuration file
                $self->update_config_file($c, $params->{conn_name}, $conn_config);
                
                $c->flash->{success_msg} = "Successfully added remote database connection: " . $params->{conn_name};
                $c->response->redirect($c->uri_for($self->action_for('index')));
                return;
            } else {
                $c->stash(
                    error_msg => "Failed to connect to the database. Please check your connection details.",
                    form_data => $params,
                );
            }
        }
    }
    
    $c->stash(
        template => 'remotedb/add.tt',
        db_types => ['mysql', 'Pg', 'SQLite', 'Oracle'],
    );
}

# View a remote database's tables and structure
sub view :Path('view') :Args(1) {
    my ($self, $c, $conn_name) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'view', "Viewing remote database: $conn_name");
    
    my $remote_db = $self->_remote_db($c);
    
    # Check if the connection exists
    unless (exists $remote_db->connections->{$conn_name}) {
        $c->flash->{error_msg} = "Remote connection '$conn_name' does not exist";
        $c->response->redirect($c->uri_for($self->action_for('index')));
        return;
    }
    
    # Get the list of tables
    my $tables = $remote_db->list_tables($c, $conn_name);
    
    unless (defined $tables) {
        $c->flash->{error_msg} = "Failed to connect to remote database '$conn_name'";
        $c->response->redirect($c->uri_for($self->action_for('index')));
        return;
    }
    
    $c->stash(
        template => 'remotedb/view.tt',
        conn_name => $conn_name,
        tables => $tables,
    );
}

# View a specific table in a remote database
sub table :Path('table') :Args(2) {
    my ($self, $c, $conn_name, $table_name) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'table', 
        "Viewing table '$table_name' in remote database: $conn_name");
    
    my $remote_db = $self->_remote_db($c);
    
    # Get the table schema
    my $schema = $remote_db->get_table_schema($c, $conn_name, $table_name);
    
    unless (defined $schema) {
        $c->flash->{error_msg} = "Failed to get schema for table '$table_name'";
        $c->response->redirect($c->uri_for($self->action_for('view'), [$conn_name]));
        return;
    }
    
    # Get sample data (first 10 rows)
    my $data = $remote_db->execute_query($c, $conn_name, "SELECT * FROM $table_name LIMIT 10", []);
    
    $c->stash(
        template => 'remotedb/table.tt',
        conn_name => $conn_name,
        table_name => $table_name,
        schema => $schema,
        data => $data,
    );
}

# Execute a custom SQL query
sub query :Path('query') :Args(1) {
    my ($self, $c, $conn_name) = @_;
    
    my $remote_db = $self->_remote_db($c);
    
    # Check if the connection exists
    unless (exists $remote_db->connections->{$conn_name}) {
        $c->flash->{error_msg} = "Remote connection '$conn_name' does not exist";
        $c->response->redirect($c->uri_for($self->action_for('index')));
        return;
    }
    
    if ($c->req->method eq 'POST') {
        my $query = $c->req->param('query');
        
        if (defined $query && length $query) {
            my $result = $remote_db->execute_query($c, $conn_name, $query, []);
            
            if (ref $result eq 'ARRAY') {
                $c->stash(
                    query_result => $result,
                    result_type => 'select',
                );
            } elsif (ref $result eq 'HASH' && $result->{success}) {
                $c->stash(
                    query_result => $result,
                    result_type => 'update',
                );
            } else {
                $c->stash(
                    error_msg => "Query execution failed: " . ($result->{error} || "Unknown error"),
                );
            }
        } else {
            $c->stash(error_msg => "Query cannot be empty");
        }
    }
    
    $c->stash(
        template => 'remotedb/query.tt',
        conn_name => $conn_name,
    );
}

# Connection details (no password value shown)
sub detail :Path('detail') :Args(1) {
    my ($self, $c, $conn_name) = @_;
    return unless $self->admin_auth->require_admin_access($c, 'remotedb_detail');

    unless ($conn_name && $conn_name =~ /\A[A-Za-z0-9_]+\z/) {
        $c->flash->{error_msg} = 'Invalid connection name';
        $c->response->redirect($c->uri_for($self->action_for('index')));
        return;
    }

    my $all = $self->_remote_db($c)->get_all_connections();
    unless ($all && $all->{$conn_name}) {
        $c->flash->{error_msg} = "Remote connection '$conn_name' does not exist";
        $c->response->redirect($c->uri_for($self->action_for('index')));
        return;
    }

    $c->stash(
        template  => 'remotedb/detail.tt',
        conn_name => $conn_name,
        conn      => $all->{$conn_name},
    );
}


# CSRF, same pattern as Admin::CloudflareCache. Tokens are compared in
# constant time and never logged.
sub _csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{remotedb_pw_csrf};
    unless ($t) {
        my $rand = '';
        if (open(my $fh, '<:raw', '/dev/urandom')) { read($fh, $rand, 32); close $fh }
        $t = sha256_hex($rand . time . $$ . rand());
        $c->session->{remotedb_pw_csrf} = $t;
    }
    return $t;
}

sub csrf_tokens_match {
    my ($self, $want, $got) = @_;
    return 0 unless defined $want && length $want && defined $got && length($got) == length($want);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

sub _csrf_ok {
    my ($self, $c) = @_;
    return 0 unless $c->req->method eq 'POST';
    return $self->csrf_tokens_match($c->session->{remotedb_pw_csrf}, $c->req->params->{csrf});
}

sub post_csrf_error {
    my ($self, $c) = @_;
    return unless $c->req->method eq 'POST';
    return 'Invalid or missing form token. Please reload the page and try again.'
        unless $self->_csrf_ok($c);
    return;
}

# Change stored (and optionally live) password for one connection slot.
# Live ALTER USER runs only on a production install, only against
# 192.168.1.20:3307, and authenticates as comserv_admin.
sub change_password :Path('change_password') :Args(1) {
    my ($self, $c, $conn_name) = @_;
    return unless $self->admin_auth->require_admin_access($c, 'remotedb_change_password');

    unless ($conn_name && $conn_name =~ /\A[A-Za-z0-9_]+\z/) {
        $c->flash->{error_msg} = 'Invalid connection name';
        $c->response->redirect($c->uri_for($self->action_for('index')));
        return;
    }

    my $remote_db = $self->_remote_db($c);
    my $all = $remote_db->get_all_connections();
    unless ($all && $all->{$conn_name}) {
        $c->flash->{error_msg} = "Remote connection '$conn_name' does not exist";
        $c->response->redirect($c->uri_for($self->action_for('index')));
        return;
    }
    my $cfg = $all->{$conn_name}{config} || {};

    # Secret files only — never write repo-tree db_config.json.
    my $home = $ENV{HOME} || '/tmp';
    my $secrets_dir = "$home/.comserv/secrets/dbi";
    my @paths = $self->db_pw->collect_sources(secrets_dir => $secrets_dir);

    my $is_prod_slot   = $self->db_pw->is_production_slot($cfg);
    my $live_allowed   = $self->db_pw->live_alter_allowed;
    my $target_user    = $cfg->{username} // '';
    my $is_live_user   = $self->db_pw->is_allowed_live_user($target_user);
    my $can_live_change = $live_allowed && $is_prod_slot && $is_live_user;
    my $can_file_edit   = $is_prod_slot ? 0 : 1;

    my @siblings;
    for my $path (@paths) {
        try {
            push @siblings, $self->db_pw->same_target_slot_names(
                $self->db_pw->load_json_file($path), $conn_name
            );
        } catch {
            $self->logging->log_with_details($c, 'warning', __FILE__, __LINE__, 'change_password',
                "Could not inspect a secret file for sibling slots: $_");
        };
    }
    my %seen;
    @siblings = grep { !$seen{$_}++ } @siblings;

    if ($c->req->method eq 'POST') {
        my $form_error = $self->post_csrf_error($c);
        my $current = $c->req->param('current_password') // '';
        my $new     = $c->req->param('new_password') // '';
        my $confirm = $c->req->param('new_password_confirm') // '';
        my $rotate  = $c->req->param('rotate_server') ? 1 : 0;
        my $sibs    = $c->req->param('apply_siblings') ? 1 : 0;

        if (!$form_error) {
            if (!length $current) {
                $form_error = $rotate
                    ? 'Current comserv_admin password is required'
                    : 'Current password is required';
            } elsif (length $new < 12) {
                $form_error = 'New password must be at least 12 characters';
            } elsif ($new ne $confirm) {
                $form_error = 'New password and confirmation do not match';
            } elsif ($new eq $current) {
                $form_error = 'New password must be different from the current password';
            }
        }

        if (!$form_error && $rotate && !$can_live_change) {
            if (!$live_allowed) {
                $form_error = 'Live database password changes can only be done on the production server. This install is not marked production (CATALYST_ENV or ENVIRONMENT must be "production"). Do the live change there so a local or dev edit cannot lock out production.';
            } elsif (!$is_prod_slot) {
                $form_error = 'Live ALTER is only allowed for the production MariaDB at 192.168.1.20:3307.';
            } else {
                $form_error = 'Live ALTER is only allowed for comserv_app, comserv_admin, or shanta_forager.';
            }
        }

        if (!$form_error && !$rotate && $is_prod_slot) {
            $form_error = $live_allowed
                ? 'Production slots must be changed with a live ALTER USER so the database and the secret files stay in sync. Leave the live-change box checked, or cancel.'
                : 'This slot is the production database (192.168.1.20:3307). It cannot be changed from a non-production install. Sign in on production to rotate it.';
        }

        if ($form_error) {
            $c->stash(error_msg => $form_error);
        } else {
            try {
                if ($rotate) {
                    my $actor = $c->session->{username} || 'unknown';
                    my $result = $self->db_pw->rotate_live(
                        slot           => $conn_name,
                        target_user    => $target_user,
                        host           => $cfg->{host},
                        port           => $cfg->{port},
                        admin_password => $current,
                        new_password   => $new,
                        apply_siblings => $sibs,
                        paths          => \@paths,
                        reconnect      => sub {
                            my ($user, $pass) = @_;
                            return $self->_reconnect_if_current($c, $user, $pass);
                        },
                    );
                    unless ($result && $result->{ok}) {
                        die($result && $result->{error} ? $result->{error} : 'Password rotation failed');
                    }
                    $self->_refresh_memory($remote_db, $result->{updated}, $new);
                    my $nfiles = scalar @{ $result->{updated} || [] };
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'change_password',
                        "Live password rotation for user $target_user on 192.168.1.20:3307 by $actor (files=$nfiles reconnect=$result->{reconnect} siblings=$sibs) — value not logged");
                    $c->flash->{success_msg} = "Password changed on the production database for $target_user and stored in the secret files. "
                        . ($result->{restart_hint} || '');
                    $c->response->redirect($c->uri_for($self->action_for('detail'), [$conn_name]));
                    return;
                }

                my $updated = $self->db_pw->apply_password(
                    slot                   => $conn_name,
                    new_password           => $new,
                    apply_siblings         => $sibs,
                    sibling_by             => 'host_user',
                    allow_production_slots => 0,
                    paths                  => \@paths,
                );
                $self->_refresh_memory($remote_db, $updated, $new);
                my $nfiles = scalar @$updated;
                my $actor = $c->session->{username} || 'unknown';
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'change_password',
                    "Stored password updated for slot $conn_name by $actor (files=$nfiles siblings=$sibs) — value not logged");
                $c->flash->{success_msg} = "Stored password updated for $conn_name. The database server user was not changed.";
                $c->response->redirect($c->uri_for($self->action_for('detail'), [$conn_name]));
                return;
            } catch {
                my $err = $_;
                $err =~ s/\s+at \S+ line \d+.*//s;
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'change_password',
                    "Password change failed for $conn_name: $err");
                $c->stash(error_msg => "Password change failed: $err");
            };
        }
    }

    $c->stash(
        template        => 'remotedb/change_password.tt',
        conn_name       => $conn_name,
        conn            => $all->{$conn_name},
        sibling_slots   => \@siblings,
        csrf            => $self->_csrf_token($c),
        live_allowed    => $live_allowed,
        is_prod_slot    => $is_prod_slot,
        is_live_user    => $is_live_user,
        target_user     => $target_user,
        can_live_change => $can_live_change,
        can_file_edit   => $can_file_edit,
    );
}

sub _refresh_memory {
    my ($self, $remote_db, $updated, $new) = @_;
    return unless $remote_db && $updated;
    try {
        my $live = $remote_db->config;
        return unless ref $live eq 'HASH';
        for my $item (@$updated) {
            for my $s (@{ $item->{slots} || [] }) {
                $live->{$s}{password} = $new if ref $live->{$s} eq 'HASH';
            }
        }
    } catch {
        $self->logging->log_with_details(undef, 'warning', __FILE__, __LINE__, 'change_password',
            "Secret files written but in-memory cache refresh failed: $_");
    };
}

# Reconnect this process only when it is already using the target user.
# Never auto-restart other servers.
sub _reconnect_if_current {
    my ($self, $c, $user, $pass) = @_;
    return 0 unless $c && $user && $pass;
    my $ency = eval { $c->model('DBEncy') };
    return 0 unless $ency && $ency->can('reconnect_as');
    my $current = '';
    if ($ency->can('get_startup_connection_info')) {
        my $info = eval { $ency->get_startup_connection_info } || {};
        $current = $info->{username} // '';
    }
    if (!$current && $ency->can('get_connection_info')) {
        my $info = eval { $ency->get_connection_info } || {};
        $current = $info->{username} // '';
    }
    return 0 unless $current && $current eq $user;
    return $ency->reconnect_as($c, $user, $pass) ? 1 : 0;
}

# Remove a remote database connection
sub remove :Path('remove') :Args(1) {
    my ($self, $c, $conn_name) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'remove', 
        "Removing remote database connection: $conn_name");
    
    # Remove from configuration file
    $self->remove_from_config($c, $conn_name);
    
    $c->flash->{success_msg} = "Successfully removed remote database connection: $conn_name";
    $c->response->redirect($c->uri_for($self->action_for('index')));
}

# Helper method to update the configuration file
sub update_config_file {
    my ($self, $c, $conn_name, $conn_config) = @_;
    
    try {
        # Get the path to the config file
        my $config_file = $c->path_to('db_config.json');
        
        # Read the current configuration
        local $/;
        open my $fh, "<", $config_file or die "Could not open $config_file: $!";
        my $json_text = <$fh>;
        close $fh;
        
        my $config = decode_json($json_text);
        
        # Initialize remote_connections if it doesn't exist
        $config->{remote_connections} ||= {};
        
        # Add or update the connection
        $config->{remote_connections}{$conn_name} = $conn_config;
        
        # Write the updated configuration back to the file
        open $fh, ">", $config_file or die "Could not open $config_file for writing: $!";
        print $fh encode_json($config);
        close $fh;
        
        return 1;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'update_config_file', 
            "Failed to update configuration file: $_");
        return 0;
    };
}

# Helper method to remove a connection from the configuration file
sub remove_from_config {
    my ($self, $c, $conn_name) = @_;
    
    try {
        # Get the path to the config file
        my $config_file = $c->path_to('db_config.json');
        
        # Read the current configuration
        local $/;
        open my $fh, "<", $config_file or die "Could not open $config_file: $!";
        my $json_text = <$fh>;
        close $fh;
        
        my $config = decode_json($json_text);
        
        # Remove the connection if it exists
        if ($config->{remote_connections} && exists $config->{remote_connections}{$conn_name}) {
            delete $config->{remote_connections}{$conn_name};
        }
        
        # Write the updated configuration back to the file
        open $fh, ">", $config_file or die "Could not open $config_file for writing: $!";
        print $fh encode_json($config);
        close $fh;
        
        return 1;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'remove_from_config', 
            "Failed to update configuration file: $_");
        return 0;
    };
}

__PACKAGE__->meta->make_immutable;
1;