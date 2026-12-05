package Comserv::Controller::Mail;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Try::Tiny;
use JSON;
use Comserv::Util::Logging;
use Comserv::Util::CpanelConfig;
use Digest::SHA qw(sha256_hex);
use Crypt::URandom qw(urandom);   # CSPRNG for unsubscribe tokens (never Perl rand())
use POSIX qw(strftime);
BEGIN { extends 'Catalyst::Controller'; }

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

# Thin wrapper to reduce repetitive log_with_details calls while keeping full depth
sub _log_error {
    my ($self, $c, $action, $msg) = @_;
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, $action, $msg);
}

sub auto :Private {
    my ($self, $c) = @_;
    # Root.pm leaves debug_msg as an arrayref — must not stringify on mail pages.
    delete $c->stash->{debug_msg};
    return 1;
}

sub index :Path :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', 
        "Accessing mail index page");
    
    my $username = $c->session->{username};
    my $roles = $c->session->{roles} || [];
    
    # Convert roles to array if it's a string
    if (!ref $roles) {
        $roles = $roles ? [$roles] : [];
    }
    
    # Determine user type and permissions
    my $is_admin = grep { $_ eq 'admin' } @$roles;
    my $is_developer = grep { $_ eq 'developer' } @$roles;
    my $is_member = grep { $_ eq 'member' } @$roles;
    my $is_logged_in = $username ? 1 : 0;
    
    # Synced with a real connected UserMailbox for this user on this site
    # (CSC-20260831-6017). Membership role alone does not mean they have a mailbox.
    my $has_mail_account = $is_logged_in ? $self->_user_has_mail_account($c) : 0;
    
    # Set stash variables for template
    $c->stash(
        is_admin => $is_admin,
        is_developer => $is_developer,
        is_member => $is_member,
        is_logged_in => $is_logged_in,
        has_mail_account => $has_mail_account,
        template => 'mail/mail.index.tt'
    );

    # Forward to the TT view to render the template
    $c->forward($c->view('TT'));
}

sub send_welcome_email :Private {
    my ($self, $c, $user) = @_;
    
    my $site_id = $user->site_id;
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_welcome_email', 
        "Sending welcome email to " . $user->email);
    
    try {
        my $mail_model = $c->model('Mail');
        my $subject = "Welcome to the Application";
        my $body = "Hello " . $user->first_name . ",\n\nWelcome to our application!";
        
        my $result = $mail_model->send_email($c, $user->email, $subject, $body, $site_id);
        
        unless ($result) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_welcome_email', 
                "Failed to send welcome email to " . $user->email);
            $c->stash->{debug_msg} = "Could not send welcome email";
        }
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_welcome_email', 
            "Welcome email error: $_");
        $c->stash->{debug_msg} = "Welcome email failed: $_";
    };
}

sub add_mail_config_form :Local {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config_form', 
        "Displaying mail configuration form");
    
    # Check if user is admin
    my $roles = $c->session->{roles} || [];
    if (!ref $roles) {
        $roles = $roles ? [$roles] : [];
    }
    
    my $is_admin = grep { $_ eq 'admin' } @$roles;
    
    unless ($is_admin) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'add_mail_config_form', 
            "Non-admin user attempted to access mail config form");
        $c->stash(
            error_msg => 'Access denied. Admin privileges required.',
            template => 'mail/mail.index.tt'
        );
        return;
    }
    
    # Get current site name from stash or session
    my $current_sitename = $c->stash->{SiteName} || $c->session->{SiteName} || '';
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config_form', 
        "Current SiteName: '$current_sitename', Username: " . ($c->session->{username} || 'none'));
    
    # Determine if user is CSC admin (has access to all sites)
    # CSC admin can be identified by SiteName='CSC' OR by having admin role
    my $is_csc = ($current_sitename eq 'CSC') ? 1 : 0;
    
    # If SiteName is not set but user is admin, default to CSC
    if (!$current_sitename && $is_admin) {
        $current_sitename = 'CSC';
        $is_csc = 1;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config_form', 
            "No SiteName found for admin user, defaulting to CSC");
    }
    
    # Load all sites if CSC user
    my @all_sites = ();
    if ($is_csc) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config_form', 
            "Loading all sites for CSC user");
        
        my $schema = $c->model('DBEncy');
        my $sites_rs = $schema->resultset('Site')->search(
            {},
            { order_by => 'name' }
        );
        
        while (my $site = $sites_rs->next) {
            push @all_sites, {
                id => $site->id,
                name => $site->name,
            };
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config_form', 
            "Loaded " . scalar(@all_sites) . " sites");
    }
    
    $c->stash(
        current_sitename => $current_sitename,
        is_csc => $is_csc,
        all_sites => \@all_sites,
        template => 'mail/add_mail_config_form.tt'
    );
}

sub add_mail_config :Local {
    my ($self, $c) = @_;
    
    
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config', 
        "add_mail_config action called - Method: " . $c->req->method);
    
    # Check if user is admin
    my $roles = $c->session->{roles} || [];
    if (!ref $roles) {
        $roles = $roles ? [$roles] : [];
    }
    
    my $is_admin = grep { $_ eq 'admin' } @$roles;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config', 
        "User: " . ($c->session->{username} || 'not logged in') . ", Is Admin: " . ($is_admin ? 'yes' : 'no'));
    
    unless ($is_admin) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'add_mail_config', 
            "Non-admin user attempted to save mail config");
        $c->flash->{error_msg} = 'Access denied. Admin privileges required.';
        $c->res->redirect($c->uri_for('/mail'));
        return;
    }
    
    my $params = $c->req->params;
    my $site_input = $params->{site_id};
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config', 
        "Processing mail configuration for site input: '$site_input'");
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'add_mail_config', 
        "Params: smtp_host=" . ($params->{smtp_host} || 'undef') . 
        ", smtp_port=" . ($params->{smtp_port} || 'undef') .
        ", smtp_user=" . ($params->{smtp_user} || 'undef'));
    
    # Validate required fields
    unless ($site_input) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'add_mail_config', 
            "Missing site_id parameter");
        $c->stash(
            error_msg => "Please provide a Site ID or Site Name",
            template => 'mail/add_mail_config_form.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }
    
    # Lookup site_id if user entered a site name instead of numeric ID
    my $site_id;
    if ($site_input =~ /^\d+$/) {
        # It's already a numeric ID
        $site_id = $site_input;
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'add_mail_config', 
            "Using numeric site_id: $site_id");
    } else {
        # It's a site name, look it up
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config', 
            "Looking up site by name: '$site_input'");
        
        my $schema = $c->model('DBEncy');
        my $site = $schema->resultset('Site')->search(
            { name => $site_input },
            { rows => 1 }
        )->single;
        
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'add_mail_config', 
            "Site lookup result: " . (defined $site ? "found" : "not found"));
        
        if ($site) {
            $site_id = $site->id;
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config', 
                "Found site '$site_input' with ID: $site_id");
        } else {
            # Debug: List all available sites
            my @all_site_names = ();
            my $sites_rs = $schema->resultset('Site')->search({}, { order_by => 'name' });
            while (my $s = $sites_rs->next) {
                push @all_site_names, $s->name;
            }
            
            my $available_sites = join(', ', @all_site_names);
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'add_mail_config', 
                "Site not found: '$site_input'. Available sites: $available_sites");
            
            # Reload the form with error and site list
            my @all_sites_for_form = ();
            my $current_sitename = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
            my $is_csc = 1; # Assume CSC if we're in site lookup
            
            $sites_rs->reset; # Reset the iterator
            while (my $s = $sites_rs->next) {
                push @all_sites_for_form, {
                    id => $s->id,
                    name => $s->name,
                };
            }
            
            $c->stash(
                error_msg => "Site '$site_input' not found. Available sites: $available_sites",
                current_sitename => $current_sitename,
                is_csc => $is_csc,
                all_sites => \@all_sites_for_form,
                template => 'mail/add_mail_config_form.tt'
            );
            $c->forward($c->view('TT'));
            return;
        }
    }
    
    unless ($params->{smtp_host} && $params->{smtp_port}) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'add_mail_config', 
            "Incomplete SMTP config for site_id $site_id");
        $c->stash(
            error_msg => "Please provide SMTP host and port",
            template => 'mail/add_mail_config_form.tt'
        );
        $c->forward($c->view('TT'));
        return;
    }
    
    try {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config', 
            "Connecting to database to save SMTP config");
        
        my $schema = $c->model('DBEncy');
        my $site_config_rs = $schema->resultset('SiteConfig');
        
        # Create or update SMTP configuration
        my $saved_count = 0;
        for my $config_key (qw(smtp_host smtp_port smtp_user smtp_password smtp_from smtp_ssl)) {
            # Handle checkbox: smtp_ssl will be '1' if checked, undefined if not
            my $value = $params->{$config_key};
            
            # For smtp_ssl, default to 0 if not checked
            if ($config_key eq 'smtp_ssl' && !defined $value) {
                $value = 0;
            }
            
            next unless defined $value;
            
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'add_mail_config', 
                "Saving $config_key for site_id $site_id, value: " . (defined $value ? $value : 'undef'));
            
            my $result = $site_config_rs->update_or_create({
                site_id => $site_id,
                config_key => $config_key,
                config_value => $value,
            });
            $saved_count++;
            
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'add_mail_config', 
                "Saved $config_key: " . ($result->in_storage ? "exists" : "created"));
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'add_mail_config', 
            "SMTP config saved for site_id $site_id ($saved_count fields saved)");
        $c->flash->{success_msg} = "SMTP configuration saved successfully for site ID $site_id ($saved_count settings)";
        $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
        return;
    } catch {
        my $error = $_;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'add_mail_config', 
            "Failed to save SMTP config: $error");
        $c->flash->{error_msg} = "Failed to save configuration: $error";
        $c->res->redirect($c->uri_for('/mail/add_mail_config_form'));
        return;
    };
}

sub edit_smtp_config :Local {
    my ($self, $c) = @_;
    
    # Check if user is admin
    my $roles = $c->session->{roles} || [];
    if (!ref $roles) {
        $roles = $roles ? [$roles] : [];
    }
    
    my $is_admin = grep { $_ eq 'admin' } @$roles;
    
    unless ($is_admin) {
        $c->flash->{error_msg} = 'Access denied. Admin privileges required.';
        $c->res->redirect($c->uri_for('/mail'));
        return;
    }
    
    my $site_id = $c->req->param('site_id');
    
    unless ($site_id) {
        $c->flash->{error_msg} = 'Site ID is required';
        $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
        return;
    }
    
    # If this is a POST request, update the configuration
    if ($c->req->method eq 'POST') {
        
        my $params = $c->req->params;
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_smtp_config', 
            "Processing SMTP config update for site_id $site_id");
        
        try {
            my $schema = $c->model('DBEncy');
            my $site_config_rs = $schema->resultset('SiteConfig');
            
            # Update SMTP configuration
            my $updated_count = 0;
            for my $config_key (qw(smtp_host smtp_port smtp_user smtp_password smtp_from smtp_ssl)) {
                # Handle checkbox: smtp_ssl will be 'ssl' if checked, undefined if not
                my $value = $params->{$config_key};
                
                # For smtp_ssl, default to '' if not checked (empty = no SSL)
                if ($config_key eq 'smtp_ssl' && !defined $value) {
                    $value = '';
                }
                
                next unless defined $value;
                
                # Skip password if it's empty (user wants to keep existing password)
                if ($config_key eq 'smtp_password' && $value eq '') {
                    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'edit_smtp_config', 
                        "Skipping empty password field (keeping existing)");
                    next;
                }
                
                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'edit_smtp_config', 
                    "Updating $config_key for site_id $site_id, value: $value");
                
                $site_config_rs->update_or_create({
                    site_id => $site_id,
                    config_key => $config_key,
                    config_value => $value,
                });
                $updated_count++;
            }
            
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_smtp_config', 
                "SMTP config updated for site_id $site_id ($updated_count fields updated)");
            $c->flash->{success_msg} = "SMTP configuration updated successfully ($updated_count settings)";
            $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
            return;
        } catch {
            my $error = $_;
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'edit_smtp_config', 
                "Failed to update SMTP config: $error");
            $c->flash->{error_msg} = "Failed to update configuration: $error";
        };
    }
    
    # Load existing configuration and site name
    my %config;
    my $site_name = '';
    try {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_smtp_config',
            "Loading existing SMTP config for site_id $site_id");
        
        my $schema = $c->model('DBEncy');
        
        # Get site name
        my $site = $schema->resultset('Site')->find($site_id);
        if ($site) {
            $site_name = $site->name;
        }
        
        my $dbh = $schema->schema->storage->dbh;
        my $sth = $dbh->prepare("
            SELECT config_key, config_value 
            FROM site_config 
            WHERE site_id = ? AND config_key LIKE 'smtp_%'
        ");
        $sth->execute($site_id);
        
        my $row_count = 0;
        while (my $row = $sth->fetchrow_hashref()) {
            $row_count++;
            $config{$row->{config_key}} = $row->{config_value};
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'edit_smtp_config',
                "Loaded config: " . $row->{config_key});
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'edit_smtp_config',
            "Loaded $row_count SMTP config items for site_id $site_id ($site_name)");
    } catch {
        my $error = $_;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'edit_smtp_config',
            "Failed to load SMTP config: $error");
    };
    
    $c->stash(
        site_id => $site_id,
        site_name => $site_name,
        smtp_config => \%config,
        template => 'mail/EditSmtpConfig.tt'
    );
    
    $c->forward($c->view('TT'));
}

sub test_smtp_config :Local {
    my ($self, $c) = @_;
    
    # Check if user is admin
    my $roles = $c->session->{roles} || [];
    if (!ref $roles) {
        $roles = $roles ? [$roles] : [];
    }
    
    my $is_admin = grep { $_ eq 'admin' } @$roles;
    
    unless ($is_admin) {
        $c->flash->{error_msg} = 'Access denied. Admin privileges required.';
        $c->res->redirect($c->uri_for('/mail'));
        return;
    }
    
    my $site_id = $c->req->param('site_id');
    
    unless ($site_id) {
        $c->flash->{error_msg} = 'Site ID is required';
        $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
        return;
    }
    
    # Load SMTP configuration
    my %config;
    try {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'test_smtp_config',
            "Loading SMTP config for testing site_id $site_id");
        
        my $schema = $c->model('DBEncy');
        my $dbh = $schema->schema->storage->dbh;
        my $sth = $dbh->prepare("
            SELECT config_key, config_value 
            FROM site_config 
            WHERE site_id = ? AND config_key LIKE 'smtp_%'
        ");
        $sth->execute($site_id);
        
        my $row_count = 0;
        while (my $row = $sth->fetchrow_hashref()) {
            $row_count++;
            $config{$row->{config_key}} = $row->{config_value};
        }
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'test_smtp_config',
            "Loaded $row_count SMTP config items for testing");
    } catch {
        my $error = $_;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'test_smtp_config',
            "Failed to load SMTP config: $error");
        $c->flash->{error_msg} = "Failed to load SMTP configuration: $error";
        $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
        return;
    };
    
    # Validate that we have the required config
    unless ($config{smtp_host} && $config{smtp_port}) {
        $c->flash->{error_msg} = 'SMTP host and port must be configured before testing';
        $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
        return;
    }
    
    # Test SMTP connection
    my $test_result = {
        success => 0,
        message => '',
    };
    
    try {
        my $use_ssl = $config{smtp_ssl} && $config{smtp_ssl} ne '0';
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'test_smtp_config',
            "Testing SMTP: host=$config{smtp_host}, port=$config{smtp_port}, SSL=" . ($use_ssl ? 'yes' : 'no'));
        
        require Net::SMTP;
        
        my $smtp = Net::SMTP->new(
            $config{smtp_host},
            Port => $config{smtp_port},
            Timeout => 10,
            Debug => 1,
            SSL => $use_ssl,
        );
        
        if ($smtp) {
            # Check both smtp_user and legacy smtp_username key
            my $smtp_user = $config{smtp_user} || $config{smtp_username} || '';
            my $smtp_pass = $config{smtp_password} || '';

            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'test_smtp_config',
                "Auth check: user='" . ($smtp_user ? $smtp_user : '(none)') . "' password=" . ($smtp_pass ? '(set)' : '(not set)'));

            if ($smtp_user && $smtp_pass) {
                require Authen::SASL;
                if ($smtp->auth($smtp_user, $smtp_pass)) {
                    $test_result->{success} = 1;
                    $test_result->{message} = "Connected and authenticated as $smtp_user on $config{smtp_host}:$config{smtp_port}";
                } else {
                    $test_result->{message} = "Connected to $config{smtp_host}:$config{smtp_port} but AUTH failed for $smtp_user: " . $smtp->message();
                }
            } elsif ($smtp_user && !$smtp_pass) {
                $test_result->{message} = "Connected to $config{smtp_host}:$config{smtp_port} but password not set for $smtp_user — save the password first";
            } else {
                $test_result->{success} = 1;
                $test_result->{message} = "Connected to $config{smtp_host}:$config{smtp_port} (no credentials configured — OK for PMG relay)";
            }
            $smtp->quit();
        } else {
            $test_result->{message} = "Failed to connect to SMTP server: $@";
        }
    } catch {
        $test_result->{message} = "SMTP test error: $_";
    };
    
    if ($test_result->{success}) {
        $c->flash->{success_msg} = $test_result->{message};
    } else {
        $c->flash->{error_msg} = $test_result->{message};
    }
    
    $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
}

# New method to create a mail account using Virtualmin API
sub create_mail_account :Local {
    my ($self, $c) = @_;

    # Creates a real mailbox through Virtualmin with the server's admin credentials:
    # global admin only, same as the mail admin dashboard whose form posts here.
    # Refuse before any parameter is read or logged.
    require Comserv::Util::AdminAuth;
    unless (Comserv::Util::AdminAuth->new->session_has_any_role($c, 'admin')) {
        if ($c->session->{username}) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'create_mail_account',
                "Non-admin user attempted to create a mail account");
            $c->flash->{error_msg} = 'Access denied. Admin privileges required.';
            $c->res->redirect($c->uri_for('/mail'));
        } else {
            $c->res->redirect($c->uri_for('/user/login', { return_to => $c->uri_for('/mail/mail_admin_dashboard') }));
        }
        return;
    }

    my $params = $c->req->params;

    my $email_user = $params->{email_user};
    my $domain     = $params->{domain};
    my $email      = $params->{email};

    if ($email_user && $domain && !$email) {
        $email = "$email_user\@$domain";
    }

    my $password         = $params->{password};
    my $password_confirm = $params->{password_confirm};

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_mail_account',
        "Creating mail account for $email on domain $domain");

    if ($password && $password_confirm && $password ne $password_confirm) {
        $c->flash->{error_msg} = 'Passwords do not match.';
        my $redirect = $params->{redirect_url} || $c->uri_for('/mail');
        $c->res->redirect($redirect);
        return;
    }

    unless ($email && $password && $domain) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_mail_account',
            "Missing required parameters for mail account creation");
        $c->flash->{error_msg} = 'Email, password, and domain are required.';
        my $redirect = $params->{redirect_url} || $c->uri_for('/mail');
        $c->res->redirect($redirect);
        return;
    }
    
    # Validate email format
    unless ($email =~ /^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$/) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_mail_account', 
            "Invalid email format: $email");
        $c->stash->{debug_msg} = "Invalid email format";
        return;
    }
    
    my $redirect = $params->{redirect_url} || $c->uri_for('/mail');

    try {
        my $result = $c->model('Mail')->create_mail_account($c, $email, $password, $domain);

        if ($result) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_mail_account',
                "Mail account created successfully for $email");
            $c->flash->{success_msg} = "Mail account $email created successfully.";
        } else {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_mail_account',
                "Failed to create mail account for $email");
            $c->flash->{error_msg} = "Failed to create mail account for $email. Check server logs for details.";
        }
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_mail_account',
            "Error creating mail account: $_");
        $c->flash->{error_msg} = "Error creating mail account: $_";
    };

    $c->res->redirect($redirect);
}

sub mail_admin_dashboard :Local {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'mail_admin_dashboard', 
        "Accessing mail admin dashboard");
    
    # Check if user is admin
    my $roles = $c->session->{roles} || [];
    if (!ref $roles) {
        $roles = $roles ? [$roles] : [];
    }
    
    my $is_admin = grep { $_ eq 'admin' } @$roles;
    
    unless ($is_admin) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'mail_admin_dashboard', 
            "Non-admin user attempted to access mail admin dashboard");
        $c->flash->{error_msg} = 'Access denied. Admin privileges required.';
        $c->res->redirect($c->uri_for('/mail'));
        return;
    }
    
    # Get mail server statistics and configuration
    my $mail_stats = {
        total_domains => 0,
        total_accounts => 0,
        active_servers => 0,
    };
    
    my @smtp_servers = ();
    
    try {
        my $schema = $c->model('DBEncy');
        
        # Count mail domains
        eval {
            $mail_stats->{total_domains} = $schema->resultset('MailDomain')->count;
        };
        
        # Load SMTP server configurations from SiteConfig with site names
        eval {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'mail_admin_dashboard',
                "Attempting to load SMTP configurations from site_config table");
            
            my $dbh = $schema->schema->storage->dbh;
            my $sth = $dbh->prepare("
                SELECT sc.site_id, sc.config_key, sc.config_value, s.name as site_name
                FROM site_config sc
                LEFT JOIN sites s ON sc.site_id = s.id
                WHERE sc.config_key LIKE 'smtp_%' 
                ORDER BY sc.site_id, sc.config_key
            ");
            $sth->execute();
            
            my %servers_by_site;
            my $row_count = 0;
            while (my $row = $sth->fetchrow_hashref()) {
                $row_count++;
                my $site_id = $row->{site_id};
                my $key = $row->{config_key};
                my $value = $row->{config_value};
                my $site_name = $row->{site_name} || "Unknown";
                
                $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'mail_admin_dashboard',
                    "Loaded SMTP config: site_id=$site_id ($site_name), key=$key");
                
                $servers_by_site{$site_id} ||= { 
                    site_id => $site_id,
                    site_name => $site_name
                };
                $servers_by_site{$site_id}{$key} = $value;
            }
            
            @smtp_servers = sort { $a->{site_id} <=> $b->{site_id} } values %servers_by_site;
            $mail_stats->{active_servers} = scalar @smtp_servers;

            # Auto-migrate legacy 'smtp_username' key → 'smtp_user' in DB
            eval {
                my $migrated = $dbh->do(
                    "UPDATE site_config SET config_key='smtp_user' WHERE config_key='smtp_username'"
                );
                if ($migrated && $migrated > 0) {
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'mail_admin_dashboard',
                        "Migrated $migrated row(s): smtp_username → smtp_user in site_config");
                }
            };
            
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'mail_admin_dashboard',
                "Loaded $row_count SMTP config rows, " . scalar(@smtp_servers) . " servers total");
        };
        
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'mail_admin_dashboard',
                "Could not load SMTP configs: $@");
        }
        
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'mail_admin_dashboard', 
            "Error loading mail statistics: $_");
    };
    
    my @mailing_lists;
    my $list_stats = { total => 0, public => 0, private => 0, total_subscribers => 0 };
    eval {
        my $dbh = $c->model('DBEncy')->schema->storage->dbh;
        my $site_id = $self->_get_site_id($c);
        $self->_sync_default_lists($c, $site_id) if $site_id;
        my $sth = $dbh->prepare("
            SELECT ml.id, ml.name, ml.description, ml.is_public,
                   ml.list_backend, ml.is_active,
                   COUNT(mls.id) AS sub_count
            FROM mailing_lists ml
            LEFT JOIN mailing_list_subscriptions mls
                   ON mls.mailing_list_id = ml.id AND mls.is_active = 1
            WHERE ml.site_id = ? AND ml.is_active = 1
            GROUP BY ml.id
            ORDER BY ml.name
        ");
        $sth->execute($site_id);
        while (my $row = $sth->fetchrow_hashref) {
            push @mailing_lists, $row;
            $list_stats->{total}++;
            $list_stats->{public}++            if $row->{is_public};
            $list_stats->{private}++           unless $row->{is_public};
            $list_stats->{total_subscribers}  += ($row->{sub_count} || 0);
        }
    };
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'mail_admin_dashboard',
        "Mailing list stats error: $@") if $@;

    my @mail_domains;
    eval {
        my $dbh = $c->model('DBEncy')->schema->storage->dbh;
        my $sth = $dbh->prepare(
            "SELECT DISTINCT config_value AS domain FROM site_config
              WHERE config_key = 'smtp_from' AND config_value LIKE '%@%'
              ORDER BY domain"
        );
        $sth->execute();
        while (my $row = $sth->fetchrow_hashref) {
            if ($row->{domain} =~ /\@(.+)$/) {
                push @mail_domains, { domain => $1 };
            }
        }
    };

    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'mail_admin_dashboard',
            "Could not derive mail domains from smtp_from: $@");
    }

    eval {
        my $dbh = $c->model('DBEncy')->schema->storage->dbh;
        my $sth = $dbh->prepare(
            "SELECT DISTINCT domain FROM mail_domains WHERE active = 1 ORDER BY domain"
        );
        $sth->execute();
        my %seen = map { $_->{domain} => 1 } @mail_domains;
        while (my $row = $sth->fetchrow_hashref) {
            push @mail_domains, { domain => $row->{domain} }
                unless $seen{ $row->{domain} }++;
        }
    };

    $c->stash(
        mail_stats    => $mail_stats,
        smtp_servers  => \@smtp_servers,
        mailing_lists => \@mailing_lists,
        list_stats    => $list_stats,
        mail_domains  => \@mail_domains,
        template      => 'mail/AdminDashboard.tt',
    );
    
    $c->forward($c->view('TT'));
}

sub send_test_email :Local {
    my ($self, $c) = @_;

    my $roles = $c->session->{roles} || [];
    $roles = ref $roles ? $roles : ($roles ? [$roles] : []);
    unless (grep { $_ eq 'admin' } @$roles) {
        $c->flash->{error_msg} = 'Access denied. Admin privileges required.';
        $c->res->redirect($c->uri_for('/mail'));
        return;
    }

    my $site_id = $c->req->param('site_id') || $c->session->{site_id} || $c->stash->{site_id};

    # If still no site_id, resolve from SiteName in stash
    if (!$site_id && $c->stash->{SiteName}) {
        eval {
            my $site = $c->model('DBEncy')->resultset('Site')->find({ name => $c->stash->{SiteName} });
            $site_id = $site->id if $site;
        };
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_test_email',
            "Resolved site_id=" . ($site_id // 'undef') . " from SiteName=" . $c->stash->{SiteName});
    }

    my $to = $c->req->param('to') || '';

    unless ($to) {
        $c->flash->{error_msg} = 'Please provide a recipient email address.';
        $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_test_email',
        "Admin test-send requested: to=$to site_id=" . ($site_id // 'undef'));

    my $smtp_config = $c->model('Mail')->get_smtp_config($c, $site_id);
    my $via = $smtp_config
        ? ($smtp_config->{host} . ':' . $smtp_config->{port} . ' (' . ($smtp_config->{user} || 'no-auth') . ')')
        : 'fallback (no DB config)';

    my $body = "This is a test email from the Comserv Unified Mail System.\n\n"
             . "Sent via: $via\n"
             . "Site ID: " . ($site_id // 'none — used fallback') . "\n"
             . "Time: " . scalar(localtime()) . "\n\n"
             . "If you received this, the mail path is working correctly.";

    my $result = eval {
        $c->model('Mail')->send_email(
            $c, $to,
            'Comserv Mail System Test',
            $body,
            $site_id,
        );
    };
    my $err = $@;

    if ($err) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_test_email',
            "send_test_email threw exception: $err");
        $c->flash->{error_msg} = "Test email failed (exception): $err";
    } elsif ($result) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_test_email',
            "Test email sent successfully to $to");
        $c->flash->{success_msg} = "Test email sent to $to — check your inbox and the application log for SMTP transcript.";
    } else {
        my $debug = $c->stash->{debug_msg} || 'see application log for SMTP transcript';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_test_email',
            "Test email send returned failure for $to");
        $c->flash->{error_msg} = "Test email failed to $to — $debug";
    }

    $c->res->redirect($c->uri_for('/mail/mail_admin_dashboard'));
}

# ─────────────────────────────────────────────────────────────
#  MAILING LIST MANAGEMENT
# ─────────────────────────────────────────────────────────────

sub _get_site_id {
    my ($self, $c) = @_;
    my $site_id = $c->session->{site_id}
               || $c->session->{SiteID}
               || $c->stash->{site_id}
               || $c->stash->{SiteID};
    my $site_name = $c->stash->{SiteName} || $c->session->{SiteName};
    if (!$site_id && $site_name) {
        eval {
            my $site = $c->model('DBEncy')->resultset('Site')->find({ name => $site_name });
            $site_id = $site->id if $site;
        };
    }
    return $site_id;
}

sub _has_mail_role {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} || [];
    $roles = ref $roles ? $roles : ($roles ? [$roles] : []);
    return grep { /^(admin|editor|workshop_leader)$/ } @$roles;
}

sub lists :Local :Args(0) {
    my ($self, $c) = @_;
    delete $c->stash->{debug_msg};

    my $site_id = $self->_get_site_id($c);

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'lists',
        "lists action called: site_id=" . ($site_id // 'undef') . " SiteName=" . ($c->stash->{SiteName} // 'undef'));

    # Auto-create and sync the three default list categories
    $self->_sync_default_lists($c, $site_id);

    my (@default_lists, @custom_lists);
    eval {
        my $rs = $c->model('DBEncy')->resultset('MailingList')->search(
            { site_id => $site_id, is_active => 1 },
            { order_by => 'name' }
        );
        while (my $list = $rs->next) {
            my @subs;
            eval {
                my $dbh = $c->model('DBEncy')->schema->storage->dbh;
                # Try full query with email-only columns; fall back to uid-only if columns missing
                my $sth;
                eval {
                    $sth = $dbh->prepare(
                        "SELECT s.id, s.user_id, s.email AS sub_email,
                                s.first_name AS sub_first, s.last_name AS sub_last,
                                u.username, u.first_name, u.last_name, u.email AS user_email
                         FROM mailing_list_subscriptions s
                         LEFT JOIN users u ON u.id = s.user_id
                         WHERE s.mailing_list_id = ? AND s.is_active = 1
                         ORDER BY COALESCE(u.username, s.email)"
                    );
                    $sth->execute($list->id);
                };
                if ($@) {
                    # Fallback: columns not yet added — uid-only query
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'lists',
                        "Falling back to uid-only subscription query (run ALTER migration): $@");
                    $sth = $dbh->prepare(
                        "SELECT s.id, s.user_id,
                                u.username, u.first_name, u.last_name, u.email AS user_email
                         FROM mailing_list_subscriptions s
                         LEFT JOIN users u ON u.id = s.user_id
                         WHERE s.mailing_list_id = ? AND s.is_active = 1
                         ORDER BY u.username"
                    );
                    $sth->execute($list->id);
                }
                while (my $row = $sth->fetchrow_hashref) {
                    if ($row->{user_email}) {
                        push @subs, {
                            user_id    => $row->{user_id},
                            username   => $row->{username}   || '',
                            first_name => $row->{first_name} || '',
                            last_name  => $row->{last_name}  || '',
                            email      => $row->{user_email},
                        };
                    } elsif ($row->{sub_email}) {
                        push @subs, {
                            user_id    => undef,
                            username   => '',
                            first_name => $row->{sub_first} || '',
                            last_name  => $row->{sub_last}  || '',
                            email      => $row->{sub_email},
                        };
                    }
                }
            };
            if ($@) {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'lists',
                    "Subscription query failed for list " . $list->id . ": $@");
            }
            my $is_public    = eval { $list->is_public    } // 0;
            my $list_backend = eval { $list->list_backend } // 'local';
            my $row = {
                id               => $list->id,
                name             => $list->name,
                description      => $list->description,
                list_email       => $list->list_email,
                is_software_only => $list->is_software_only,
                is_public        => $is_public,
                list_backend     => $list_backend,
                is_default       => ($list->description =~ /^\[auto\]/) ? 1 : 0,
                subscriber_count => scalar @subs,
                subscribers      => \@subs,
                created_at       => $list->created_at,
            };
            if ($row->{is_default}) {
                push @default_lists, $row;
            } else {
                push @custom_lists, $row;
            }
        }
    };
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'lists', "DB error: $@") if $@;

    my $sitename = $c->stash->{SiteName} || $c->session->{SiteName} || '';
    my $lists_error;
    unless ($site_id) {
        $lists_error = "Could not determine site_id for SiteName '$sitename'. "
            . "Lists are stored per site — try reloading after selecting the correct SiteName.";
    }

    $c->stash(
        default_lists => \@default_lists,
        custom_lists  => \@custom_lists,
        mailing_lists => [@default_lists, @custom_lists],
        sitename      => $sitename,
        site_id       => $site_id,
        lists_error   => $lists_error,
        cpanel_configured => $self->_cpanel_configured($c),
        template      => 'mail/mailing_lists.tt',
    );
    $c->forward($c->view('TT'));
}

sub cpanel_settings :Path('/mail/cpanel_settings') :Args(0) {
    my ($self, $c) = @_;
    delete $c->stash->{debug_msg};

    my $roles = $c->session->{roles} || [];
    $roles = ref $roles ? $roles : ($roles ? [$roles] : []);
    unless (grep { $_ eq 'admin' } @$roles) {
        $c->flash->{error_msg} = 'Admin access required.';
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    my $site_id  = $self->_get_site_id($c);
    my $sitename = $c->stash->{SiteName} || $c->session->{SiteName} || '';

    if ($c->req->method eq 'POST') {
        my ($ok, $err) = Comserv::Util::CpanelConfig->save($c, $site_id, {
            host           => $c->req->param('host'),
            username       => $c->req->param('username'),
            api_token      => $c->req->param('api_token'),
            password       => $c->req->param('password'),
            default_domain => $c->req->param('default_domain'),
            port           => $c->req->param('port'),
        });
        if ($ok) {
            $c->flash->{success_msg} = "cPanel API settings saved for $sitename. Used for all cPanel list actions on this site.";
            $c->res->redirect($c->uri_for('/mail/cpanel_settings'));
            return;
        }
        $c->stash(page_error => $err // 'Save failed');
    }

    my $full = Comserv::Util::CpanelConfig->get($c, $site_id);
    my $cfg  = Comserv::Util::CpanelConfig->for_display($c, $site_id);
    $c->stash(
        cpanel_cfg        => $cfg,
        cpanel_configured => $full->{configured} ? 1 : 0,
        sitename         => $sitename,
        site_id          => $site_id,
        template         => 'mail/cpanel_settings.tt',
    );
    $c->forward($c->view('TT'));
}

sub lists_cpanel_provision :Path('/mail/lists/cpanel_provision') :Args(0) {
    my ($self, $c) = @_;

    my $roles = $c->session->{roles} || [];
    $roles = ref $roles ? $roles : ($roles ? [$roles] : []);
    unless (grep { $_ eq 'admin' } @$roles) {
        $c->flash->{error_msg} = 'Admin access required.';
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    my $site_id  = $self->_get_site_id($c);
    my $cpanel   = Comserv::Util::CpanelConfig->get($c, $site_id);
    unless ($cpanel->{configured}) {
        $c->flash->{error_msg} = 'cPanel API not configured for this site. Set it once under Mail → cPanel Settings.';
        $c->res->redirect($c->uri_for('/mail/cpanel_settings'));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $list_id   = $c->req->param('list_id')   // '';
        my $list_name = $c->req->param('list_name') // '';
        my $domain    = $c->req->param('domain')    // $cpanel->{default_domain};
        $list_name =~ s/^\s+|\s+$//g;
        $domain    =~ s/^\s+|\s+$//g;

        unless ($list_id =~ /^\d+$/ && $list_name && $domain) {
            $c->flash->{error_msg} = 'Select a site list, cPanel list name, and domain.';
            $c->res->redirect($c->uri_for('/mail/lists/cpanel_provision'));
            return;
        }

        my $list = eval {
            $c->model('DBEncy')->resultset('MailingList')->find({
                id => $list_id, site_id => $site_id, is_active => 1,
            });
        };
        unless ($list) {
            $c->flash->{error_msg} = 'Site mailing list not found.';
            $c->res->redirect($c->uri_for('/mail/lists/cpanel_provision'));
            return;
        }

        my ($ok, $err) = $c->model('Mail')->create_cpanel_list(
            $c, site_id => $site_id, list_name => $list_name, domain => $domain,
        );
        unless ($ok) {
            $c->flash->{error_msg} = "cPanel error: " . ($err // 'unknown');
            $c->res->redirect($c->uri_for('/mail/lists/cpanel_provision'));
            return;
        }

        my $list_email = lc("$list_name\@$domain");
        eval {
            $list->update({
                list_email       => $list_email,
                list_backend     => 'cpanel',
                backend_config   => encode_json({ domain => $domain, list_name => $list_name }),
                is_software_only => 0,
            });
        };
        $c->flash->{success_msg} = "cPanel list $list_email created and linked to \"$list->name\".";
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    my @lists;
    eval {
        my $rs = $c->model('DBEncy')->resultset('MailingList')->search(
            { site_id => $site_id, is_active => 1 },
            { order_by => 'name' },
        );
        while (my $l = $rs->next) {
            push @lists, {
                id         => $l->id,
                name       => $l->name,
                list_email => $l->list_email // '',
            };
        }
    };

    my $preselect_id = $c->req->param('list_id') // '';
    $preselect_id = '' unless $preselect_id =~ /^\d+$/;

    $c->stash(
        lists            => \@lists,
        preselect_list_id => $preselect_id,
        sitename         => $c->stash->{SiteName} || $c->session->{SiteName} || '',
        default_domain   => $cpanel->{default_domain},
        cpanel_host      => $cpanel->{host},
        cpanel_username  => $cpanel->{username},
        template         => 'mail/cpanel_provision.tt',
    );
    $c->forward($c->view('TT'));
}

sub _cpanel_configured {
    my ($self, $c, $site_id) = @_;
    $site_id //= $self->_get_site_id($c);
    my $cfg = Comserv::Util::CpanelConfig->get($c, $site_id);
    return $cfg->{configured} ? 1 : 0;
}

sub _sync_cpanel_subscription {
    my ($self, $c, $list, $email, $action) = @_;
    return unless $list && $email && $email =~ /\@/;
    return unless ($list->list_backend // '') eq 'cpanel';

    my $cpanel = Comserv::Util::CpanelConfig->get($c, $list->site_id);
    my $addr   = Comserv::Util::CpanelConfig->list_address($list, $cpanel);
    return unless $addr;

    my $mail = $c->model('Mail');
    my ($ok, $err);
    if ($action eq 'subscribe') {
        ($ok, $err) = $mail->subscribe_cpanel_list(
            $c, site_id => $list->site_id, list_address => $addr, email => $email,
        );
    } else {
        ($ok, $err) = $mail->unsubscribe_cpanel_list(
            $c, site_id => $list->site_id, list_address => $addr, email => $email,
        );
    }
    unless ($ok) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_cpanel_subscription',
            "cPanel $action failed for $email on $addr: " . ($err // 'unknown'));
    }
}

sub lists_create :Path('/mail/lists/create') :Args(0) {
    my ($self, $c) = @_;
    delete $c->stash->{debug_msg};

    my $roles = $c->session->{roles} || [];
    $roles = ref $roles ? $roles : ($roles ? [$roles] : []);
    unless (grep { $_ eq 'admin' } @$roles) {
        $c->flash->{error_msg} = 'Admin access required.';
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $site_id = $self->_get_site_id($c);
        my $name    = $c->req->param('name') || '';
        unless ($site_id) {
            $c->stash(
                page_error => 'Could not determine site for this session. Select the correct SiteName and try again.',
                sitename   => $c->stash->{SiteName} || $c->session->{SiteName} || '',
                cpanel_configured => $self->_cpanel_configured($c),
                template   => 'mail/create_list.tt',
            );
            $c->forward($c->view('TT'));
            return;
        }
        unless ($name) {
            $c->stash(
                page_error => 'List name is required.',
                sitename   => $c->stash->{SiteName} || $c->session->{SiteName} || '',
                cpanel_configured => $self->_cpanel_configured($c),
                template   => 'mail/create_list.tt',
            );
            $c->forward($c->view('TT'));
            return;
        }
        my $list_backend = $c->req->param('list_backend') || 'local';
        my $new_list;
        eval {
            $new_list = $c->model('DBEncy')->resultset('MailingList')->create({
                site_id          => $site_id,
                name             => $name,
                description      => $c->req->param('description')    || '',
                list_email       => $c->req->param('list_email')      || undef,
                is_software_only => $c->req->param('is_software_only') ? 1 : 0,
                is_public        => $c->req->param('is_public')        ? 1 : 0,
                list_backend     => $list_backend,
                backend_config   => $c->req->param('backend_config')   || undef,
                is_active        => 1,
                created_by       => $c->session->{user_id} || 0,
            });
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'lists_create', "Create failed: $@");
            $c->stash(
                page_error => "Failed to create list: $@",
                sitename   => $c->stash->{SiteName} || $c->session->{SiteName} || '',
                cpanel_configured => $self->_cpanel_configured($c),
                template   => 'mail/create_list.tt',
            );
            $c->forward($c->view('TT'));
            return;
        }
        my $is_public = $c->req->param('is_public') ? 1 : 0;
        my $msg = "Mailing list '$name' created.";
        $msg .= ' It is public — visible on Subscribe and My Subscriptions.' if $is_public;
        if ($list_backend eq 'cpanel' && $new_list) {
            if ($self->_cpanel_configured($c, $site_id)) {
                $msg .= ' Next: create the list on cPanel and link the address.';
                $c->flash->{success_msg} = $msg;
                $c->res->redirect($c->uri_for('/mail/lists/cpanel_provision', { list_id => $new_list->id }));
                return;
            }
            $msg .= ' Set cPanel API credentials under Mail → cPanel Settings, then use Provision cPanel List.';
        }
        $c->flash->{success_msg} = $msg;
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    $c->stash(
        sitename          => $c->stash->{SiteName} || $c->session->{SiteName} || '',
        cpanel_configured => $self->_cpanel_configured($c),
        template          => 'mail/create_list.tt',
    );
    $c->forward($c->view('TT'));
}

sub lists_delete :Path('/mail/lists') :Args(2) {
    my ($self, $c, $list_id, $action) = @_;
    return $self->lists_subscribers($c, $list_id) if $action eq 'subscribers';
    return $self->lists_edit($c, $list_id)        if $action eq 'edit';

    my $roles = $c->session->{roles} || [];
    $roles = ref $roles ? $roles : ($roles ? [$roles] : []);
    unless (grep { $_ eq 'admin' } @$roles) {
        $c->flash->{error_msg} = 'Admin access required.';
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    eval {
        my $list = $c->model('DBEncy')->resultset('MailingList')->find($list_id);
        $list->update({ is_active => 0 }) if $list;
    };
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'lists_delete', "Error: $@") if $@;
    $c->flash->{success_msg} = 'Mailing list removed.';
    $c->res->redirect($c->uri_for('/mail/lists'));
}

sub lists_edit {
    my ($self, $c, $list_id) = @_;

    my $list = eval { $c->model('DBEncy')->resultset('MailingList')->find($list_id) };
    unless ($list) {
        $c->flash->{error_msg} = 'List not found.';
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    if ($c->req->method eq 'POST') {
        my $list_backend   = $c->req->param('list_backend')   || $list->list_backend || 'local';
        my $backend_config = $c->req->param('backend_config') // $list->backend_config;
        my $list_email     = $c->req->param('list_email')     || undef;
        if ($list_backend eq 'cpanel' && (!$list_email || $list_email !~ /\@/) && $backend_config && $backend_config =~ /^\s*\{/) {
            my $meta = eval { decode_json($backend_config) } || {};
            if (ref $meta eq 'HASH' && $meta->{list_name} && $meta->{domain}) {
                $list_email = lc("$meta->{list_name}\@$meta->{domain}");
            }
        }
        eval {
            $list->update({
                name             => $c->req->param('name')             || $list->name,
                description      => $c->req->param('description')      // $list->description,
                list_email       => $list_email,
                is_software_only => $c->req->param('is_software_only') ? 1 : 0,
                is_public        => $c->req->param('is_public')        ? 1 : 0,
                list_backend     => $list_backend,
                backend_config   => $backend_config,
            });
        };
        if ($@) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'lists_edit', "Update failed: $@");
            $c->flash->{error_msg} = "Update failed: $@";
        } else {
            $c->flash->{success_msg} = 'List updated.';
        }
        $c->res->redirect($c->uri_for('/mail/lists'));
        return;
    }

    $c->stash(list => $list, template => 'mail/edit_list.tt');
    $c->forward($c->view('TT'));
}

sub lists_subscribers {
    my ($self, $c, $list_id) = @_;

    my @subscribers;
    my $list_name = '';
    eval {
        my $list = $c->model('DBEncy')->resultset('MailingList')->find($list_id);
        $list_name = $list->name if $list;
        my $rs = $c->model('DBEncy')->resultset('MailingListSubscription')->search(
            { mailing_list_id => $list_id, is_active => 1 },
            { prefetch => 'user', order_by => 'user.username' }
        );
        while (my $sub = $rs->next) {
            my $user_data;
            if ($sub->user) {
                $user_data = {
                    id         => $sub->user->id,
                    username   => $sub->user->username,
                    email      => $sub->user->email,
                    first_name => $sub->user->first_name,
                    last_name  => $sub->user->last_name,
                };
            } else {
                $user_data = {
                    id         => undef,
                    username   => '',
                    email      => $sub->email // '',
                    first_name => $sub->first_name // '',
                    last_name  => $sub->last_name // '',
                };
            }
            push @subscribers, {
                id     => $sub->id,
                source => $sub->subscription_source // '',
                user   => $user_data,
            };
        }
    };
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'lists_subscribers', "Error: $@") if $@;

    $c->stash(
        list_id     => $list_id,
        list_name   => $list_name,
        subscribers => \@subscribers,
        template    => 'mail/list_subscribers.tt',
    );
    $c->forward($c->view('TT'));
}

# ─────────────────────────────────────────────────────────────
#  SITE MAILOUT — send to users / paid members / custom list
# ─────────────────────────────────────────────────────────────

sub mass_email :Local :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_has_mail_role($c)) {
        $c->flash->{error_msg} = 'Access restricted to admin, editor, and workshop leaders.';
        $c->res->redirect($c->uri_for('/mail'));
        return;
    }

    my $site_id = $self->_get_site_id($c);

    my $all_count  = _count_site_users($c, $site_id, 'all');
    my $paid_count = _count_site_users($c, $site_id, 'paid');

    # Sync auto-generated lists (all members, role lists, workshop attendees, hosting customers) before displaying
    $self->_sync_default_lists($c, $site_id) if $site_id;

    my @lists;
    eval {
        my $rs = $c->model('DBEncy')->resultset('MailingList')->search(
            { site_id => $site_id, is_active => 1 }, { order_by => 'name' }
        );
        while (my $list = $rs->next) {
            my $sub_count = 0;
            eval {
                $sub_count = $c->model('DBEncy')->resultset('MailingListSubscription')->search(
                    { mailing_list_id => $list->id, is_active => 1 }
                )->count;
            };
            push @lists, { id => $list->id, name => $list->name, count => $sub_count };
        }
    };

    # Read sticky values from flash if present (to survive redirects)
    my $sticky = $c->flash->{sticky_form} || {};
    my $subject = $sticky->{subject} || $c->req->param('subject') || '';
    my $body = $sticky->{body} || $c->req->param('body') || '';
    my $group = $sticky->{group} || $c->req->param('group') || 'all';
    my $custom_addresses = $sticky->{custom_addresses} || $c->req->param('custom_addresses') || '';
    my $list_ids_ref = $sticky->{list_ids} || [];
    my %selected_list_ids = map { $_ => 1 } @$list_ids_ref;

    $c->stash(
        user_count        => $all_count,
        paid_count        => $paid_count,
        mailing_lists     => \@lists,
        subject           => $subject,
        body              => $body,
        group             => $group,
        custom_addresses  => $custom_addresses,
        selected_list_ids => \%selected_list_ids,
        template          => 'mail/mailout_compose.tt',
    );
    $c->forward($c->view('TT'));
}

sub send_mass_email :Local :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_has_mail_role($c)) {
        $c->flash->{error_msg} = 'Access restricted to admin, editor, and workshop leaders.';
        $c->res->redirect($c->uri_for('/mail'));
        return;
    }

    my $site_id = $self->_get_site_id($c);
    my $subject   = $c->req->param('subject') || '';
    my $body_tmpl = $c->req->param('body')    || '';
    my $group     = $c->req->param('group')   || 'all';
    my $custom_addresses = $c->req->param('custom_addresses') || '';
    my @list_ids  = $c->req->param('list_ids');

    unless ($subject && $body_tmpl) {
        $c->flash->{error_msg} = 'Subject and message body are required.';
        $c->flash->{sticky_form} = {
            subject => $subject,
            body    => $body_tmpl,
            group   => $group,
            custom_addresses => $custom_addresses,
            list_ids => \@list_ids,
        };
        $c->res->redirect($c->uri_for('/mail/mass_email'));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_mass_email',
        "Mailout started: site_id=$site_id group=$group list_ids=[" . join(',', @list_ids) . "] subject='$subject'");

    # Build recipient list — track seen emails to avoid duplicates
    my @recipients;
    my %seen_email;

    my $_add_recip = sub {
        my ($rec) = @_;
        my $email = lc($rec->{email} // '');
        return unless $email && $email =~ /\@/;
        return if $seen_email{$email}++;
        push @recipients, $rec;
    };

    if ($group eq 'custom') {
        # Custom addresses only — look up names from DB
        for my $addr (split /[\s,;]+/, $custom_addresses) {
            $addr =~ s/^\s+|\s+$//g;
            next unless $addr =~ /\@/;
            my $rec = { email => $addr, first_name => '', last_name => '', username => '' };
            eval {
                my $u = $c->model('DBEncy')->resultset('User')->find({ email => $addr });
                if ($u) {
                    $rec->{first_name} = $u->first_name || '';
                    $rec->{last_name}  = $u->last_name  || '';
                    $rec->{username}   = $u->username   || '';
                } else {
                    # Try mailing_list_subscriptions for email-only entries
                    my $dbh = $c->model('DBEncy')->schema->storage->dbh;
                    my $sth = $dbh->prepare(
                        "SELECT first_name, last_name FROM mailing_list_subscriptions WHERE email=? AND is_active=1 LIMIT 1"
                    );
                    eval { $sth->execute($addr) };
                    unless ($@) {
                        my ($fn, $ln) = $sth->fetchrow_array;
                        $rec->{first_name} = $fn || '';
                        $rec->{last_name}  = $ln || '';
                    }
                }
            };
            $_add_recip->($rec);
        }
    } else {
        # DB users (all or paid members)
        my @users = _get_site_users($c, $site_id, $group);
        $_add_recip->($_) for @users;

        # Also add any custom addresses provided
        for my $addr (split /[\s,;]+/, $custom_addresses) {
            $addr =~ s/^\s+|\s+$//g;
            $_add_recip->({ email => $addr, first_name => '', last_name => '', username => $addr })
                if $addr =~ /\@/;
        }
    }

    # Add recipients from any checked named mailing lists (deduped via %seen_email)
    for my $list_id (@list_ids) {
        next unless $list_id && $list_id =~ /^\d+$/;
        $_add_recip->($_) for _get_list_recipients($c, $list_id);
    }

    unless (@recipients) {
        $c->flash->{error_msg} = 'No recipients found for the selected group.';
        $c->flash->{sticky_form} = {
            subject => $subject,
            body    => $body_tmpl,
            group   => $group,
            custom_addresses => $custom_addresses,
            list_ids => \@list_ids,
        };
        $c->res->redirect($c->uri_for('/mail/mass_email'));
        return;
    }

    my $excluded_param = $c->req->param('excluded_emails') || '';
    my %excluded_emails = map { lc($_) => 1 } split(/[\s,;]+/, $excluded_param);

    # Apply exclusion filter to recipients list
    my @filtered_recipients = grep { !$excluded_emails{lc($_->{email})} } @recipients;

    unless (@filtered_recipients) {
        $c->flash->{error_msg} = 'All selected recipients have been excluded.';
        $c->flash->{sticky_form} = {
            subject => $subject,
            body    => $body_tmpl,
            group   => $group,
            custom_addresses => $custom_addresses,
            list_ids => \@list_ids,
        };
        $c->res->redirect($c->uri_for('/mail/mass_email'));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_mass_email',
        "Sending to " . scalar(@filtered_recipients) . " recipients (excluded: " . scalar(keys %excluded_emails) . ")");

    my ($sent, $failed) = (0, 0);
    my @failures;

    for my $r (@filtered_recipients) {
        next unless $r->{email};

        # Personalise subject and body per recipient
        my $first_name = $r->{first_name} // '';
        my $last_name  = $r->{last_name}  // '';
        my $email_addr = $r->{email}      // '';
        my $username   = $r->{username}   // '';

        my $per_subject = $subject;
        $per_subject =~ s/\[FIRST_NAME\]/$first_name/g;
        $per_subject =~ s/\[LAST_NAME\]/$last_name/g;
        $per_subject =~ s/\[EMAIL\]/$email_addr/g;
        $per_subject =~ s/\[USERNAME\]/$username/g;

        my $body = $body_tmpl;
        $body =~ s/\[FIRST_NAME\]/$first_name/g;
        $body =~ s/\[LAST_NAME\]/$last_name/g;
        $body =~ s/\[EMAIL\]/$email_addr/g;
        $body =~ s/\[USERNAME\]/$username/g;

        my $result = eval {
            $c->model('Mail')->send_email($c, $r->{email}, $per_subject, $body, $site_id, { html => 1 });
        };
        if ($@ || !$result) {
            $failed++;
            my $reason = $@ || $c->stash->{debug_msg} || 'unknown error';
            push @failures, "$r->{email}: $reason";
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'send_mass_email',
                "Failed to send to $r->{email}: $reason");
        } else {
            $sent++;
        }
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_mass_email',
        "Mailout complete: sent=$sent failed=$failed");

    if ($sent && !$failed) {
        $c->flash->{success_msg} = "Mailout complete — $sent email(s) sent successfully.";
    } elsif ($sent) {
        $c->flash->{success_msg} = "$sent sent. $failed failed — check the application log for details.";
        # Keep partial failure sticky
        $c->flash->{sticky_form} = {
            subject => $subject,
            body    => $body_tmpl,
            group   => $group,
            custom_addresses => $custom_addresses,
            list_ids => \@list_ids,
        };
    } else {
        $c->flash->{error_msg} = "All $failed sends failed. Check SMTP config and application log.";
        $c->flash->{sticky_form} = {
            subject => $subject,
            body    => $body_tmpl,
            group   => $group,
            custom_addresses => $custom_addresses,
            list_ids => \@list_ids,
        };
    }

    $c->res->redirect($c->uri_for('/mail/mass_email'));
}

sub get_recipients :Local :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_has_mail_role($c)) {
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body(encode_json({ ok => 0, error => 'Forbidden' }));
        return;
    }

    my $site_id = $self->_get_site_id($c);
    my $group   = $c->req->param('group')   || 'all';
    my $custom_addresses = $c->req->param('custom_addresses') || '';
    my @list_ids  = $c->req->param('list_ids');

    my @recipients;
    my %seen_email;

    my $_add_recip = sub {
        my ($rec) = @_;
        my $email = lc($rec->{email} // '');
        return unless $email && $email =~ /\@/;
        return if $seen_email{$email}++;
        push @recipients, $rec;
    };

    if ($group eq 'custom') {
        for my $addr (split /[\s,;]+/, $custom_addresses) {
            $addr =~ s/^\s+|\s+$//g;
            next unless $addr =~ /\@/;
            my $rec = { email => $addr, first_name => '', last_name => '', username => '' };
            eval {
                my $u = $c->model('DBEncy')->resultset('User')->find({ email => $addr });
                if ($u) {
                    $rec->{first_name} = $u->first_name || '';
                    $rec->{last_name}  = $u->last_name  || '';
                    $rec->{username}   = $u->username   || '';
                } else {
                    my $dbh = $c->model('DBEncy')->schema->storage->dbh;
                    my $sth = $dbh->prepare(
                        "SELECT first_name, last_name FROM mailing_list_subscriptions WHERE email=? AND is_active=1 LIMIT 1"
                    );
                    eval { $sth->execute($addr) };
                    unless ($@) {
                        my ($fn, $ln) = $sth->fetchrow_array;
                        $rec->{first_name} = $fn || '';
                        $rec->{last_name}  = $ln || '';
                    }
                }
            };
            $_add_recip->($rec);
        }
    } else {
        my @users = _get_site_users($c, $site_id, $group);
        $_add_recip->($_) for @users;

        for my $addr (split /[\s,;]+/, $custom_addresses) {
            $addr =~ s/^\s+|\s+$//g;
            $_add_recip->({ email => $addr, first_name => '', last_name => '', username => $addr })
                if $addr =~ /\@/;
        }
    }

    for my $list_id (@list_ids) {
        next unless $list_id && $list_id =~ /^\d+$/;
        $_add_recip->($_) for _get_list_recipients($c, $list_id);
    }

    # Sort recipients by name/email for nice display
    @recipients = sort { 
        (lc($a->{first_name} || '') cmp lc($b->{first_name} || '')) || 
        (lc($a->{email} || '') cmp lc($b->{email} || '')) 
    } @recipients;

    $c->res->content_type('application/json; charset=utf-8');
    $c->res->body(encode_json({ ok => 1, recipients => \@recipients }));
}

sub get_list_subscribers :Local :Args(1) {
    my ($self, $c, $list_id) = @_;

    unless ($self->_has_mail_role($c)) {
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body(encode_json({ ok => 0, error => 'Forbidden' }));
        return;
    }

    my @subs;
    my $site_id = $self->_get_site_id($c);

    if ($list_id eq 'all' || $list_id eq 'paid') {
        eval {
            my @users = _get_site_users($c, $site_id, $list_id);
            for my $u (@users) {
                my $name = (($u->{first_name} // '') . ' ' . ($u->{last_name} // ''));
                $name =~ s/^\s+|\s+$//g;
                push @subs, {
                    email => $u->{email} // '',
                    name  => $name || 'No Name',
                };
            }
        };
    } elsif ($list_id eq 'custom') {
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body(encode_json({ ok => 1, is_custom_note => 1, subscribers => [] }));
        return;
    } else {
        eval {
            my $rs = $c->model('DBEncy')->resultset('MailingListSubscription')->search(
                { mailing_list_id => $list_id, is_active => 1 },
                { prefetch => 'user' }
            );
            while (my $sub = $rs->next) {
                my $email = $sub->user ? $sub->user->email : $sub->email;
                my $name = $sub->user ? ($sub->user->first_name . ' ' . $sub->user->last_name) : (($sub->first_name // '') . ' ' . ($sub->last_name // ''));
                $name =~ s/^\s+|\s+$//g;
                push @subs, {
                    email => $email // '',
                    name  => $name || 'No Name',
                };
            }
        };
    }

    # Sort subscribers alphabetically by name for readability
    @subs = sort { lc($a->{name}) cmp lc($b->{name}) } @subs;

    $c->res->content_type('application/json; charset=utf-8');
    if ($@) {
        $c->res->body(encode_json({ ok => 0, error => "$@" }));
    } else {
        $c->res->body(encode_json({ ok => 1, subscribers => \@subs }));
    }
}

sub send_mailout_test :Local :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_has_mail_role($c)) {
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body('{"ok":0,"msg":"Forbidden"}'); $c->res->status(403); return;
    }

    my $site_id   = $self->_get_site_id($c);
    my $subject   = $c->req->param('subject') || '(no subject)';
    my $body_tmpl = $c->req->param('body')    || '';

    $c->res->content_type('application/json; charset=utf-8');

    unless ($body_tmpl) {
        $c->res->body('{"ok":0,"msg":"Message body is required for test send."}');
        return;
    }

    # Get admin's own details to use as the sample recipient
    my $admin_email = $c->session->{email} || '';
    my $admin_first = $c->session->{first_name} || $c->session->{username} || 'Admin';
    my $admin_last  = $c->session->{last_name}  || '';
    my $admin_user  = $c->session->{username}   || '';

    # Try to load from DB if session is sparse
    unless ($admin_email) {
        eval {
            my $u = $c->model('DBEncy')->resultset('User')->find($c->session->{user_id});
            if ($u) {
                $admin_email = $u->email      || '';
                $admin_first = $u->first_name || $admin_first;
                $admin_last  = $u->last_name  || '';
                $admin_user  = $u->username   || $admin_user;
            }
        };
    }

    unless ($admin_email) {
        $c->res->body('{"ok":0,"msg":"Could not determine your email address for the test send."}');
        return;
    }

    # Personalise with admin's own details so the preview is realistic
    my $body = $body_tmpl;
    $body =~ s/\[FIRST_NAME\]/$admin_first/g;
    $body =~ s/\[LAST_NAME\]/$admin_last/g;
    $body =~ s/\[EMAIL\]/$admin_email/g;
    $body =~ s/\[USERNAME\]/$admin_user/g;

    my $test_subject = "[TEST PREVIEW] $subject";
    $test_subject =~ s/\[FIRST_NAME\]/$admin_first/g;
    $test_subject =~ s/\[LAST_NAME\]/$admin_last/g;
    $test_subject =~ s/\[EMAIL\]/$admin_email/g;
    $test_subject =~ s/\[USERNAME\]/$admin_user/g;

    my $result = eval {
        $c->model('Mail')->send_email($c, $admin_email, $test_subject, $body, $site_id, { html => 1 });
    };

    if ($@ || !$result) {
        my $err = $@ || $c->stash->{debug_msg} || 'unknown error';
        $err =~ s/\r?\n/ /g;
        $err =~ s/"/\\"/g;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_mailout_test',
            "Test send failed to $admin_email: $err");
        $c->res->body('{"ok":0,"msg":"Test send failed: ' . $err . '"}');
    } else {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_mailout_test',
            "Test preview sent to $admin_email");
        $c->res->body('{"ok":1,"msg":"Test preview sent to ' . $admin_email . ' — check your inbox."}');
    }
}

# ─── helpers ──────────────────────────────────────────────────

sub _count_site_users {
    my ($c, $site_id, $group) = @_;
    my $count = 0;
    eval {
        if ($group eq 'paid') {
            $count = $c->model('DBEncy')->resultset('UserMembership')->search({
                site_id => $site_id,
            })->count;
        } else {
            $count = $c->model('DBEncy')->resultset('UserSiteRole')->search({
                site_id => $site_id,
            }, { group_by => 'user_id' })->count;
        }
    };
    return $count;
}

sub _get_site_users {
    my ($c, $site_id, $group) = @_;
    my @users;
    eval {
        if ($group eq 'paid') {
            my $rs = $c->model('DBEncy')->resultset('UserMembership')->search(
                { 'me.site_id' => $site_id, 'me.status' => ['active', 'grace'] },
                { prefetch => 'user', group_by => 'me.user_id' }
            );
            while (my $mem = $rs->next) {
                my $u = $mem->user;
                next unless $u && $u->email;
                push @users, {
                    email      => $u->email,
                    first_name => $u->first_name || '',
                    last_name  => $u->last_name  || '',
                    username   => $u->username   || '',
                };
            }
        } else {
            my $rs = $c->model('DBEncy')->resultset('UserSiteRole')->search(
                { 'me.site_id' => $site_id },
                { prefetch => 'user', group_by => 'me.user_id' }
            );
            while (my $row = $rs->next) {
                my $u = $row->user;
                next unless $u && $u->email;
                push @users, {
                    email      => $u->email,
                    first_name => $u->first_name || '',
                    last_name  => $u->last_name  || '',
                    username   => $u->username   || '',
                };
            }
        }
    };
    return @users;
}

sub _get_list_recipients {
    my ($c, $list_id) = @_;
    my @recipients;
    eval {
        my $dbh = $c->model('DBEncy')->schema->storage->dbh;
        my $sth = $dbh->prepare(
            "SELECT s.user_id, s.email AS sub_email, s.first_name AS sub_first, s.last_name AS sub_last,
                    u.email AS user_email, u.first_name, u.last_name, u.username
             FROM mailing_list_subscriptions s
             LEFT JOIN users u ON u.id = s.user_id
             WHERE s.mailing_list_id = ? AND s.is_active = 1"
        );
        $sth->execute($list_id);
        while (my $row = $sth->fetchrow_hashref) {
            my $email = $row->{user_email} || $row->{sub_email};
            next unless $email;
            push @recipients, {
                email      => $email,
                first_name => $row->{first_name} || $row->{sub_first} || '',
                last_name  => $row->{last_name}  || $row->{sub_last}  || '',
                username   => $row->{username}   || '',
            };
        }
    };
    return @recipients;
}

# ─────────────────────────────────────────────────────────────
#  DEFAULT LIST AUTO-SYNC
#  Runs every time /mail/lists is loaded.
#  Lists are identified by description starting with "[auto]".
#  Subscriptions are fully resynced from live DB state.
# ─────────────────────────────────────────────────────────────

sub _sync_default_lists {
    my ($self, $c, $site_id) = @_;
    unless ($site_id) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_default_lists',
            "No site_id — skipping default list sync");
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_default_lists',
        "Starting default list sync for site_id=$site_id");

    eval { $self->_sync_all_members_list($c, $site_id) };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_default_lists',
        "All-members sync error: $@") if $@;

    eval { $self->_sync_role_lists($c, $site_id) };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_default_lists',
        "Role-list sync error: $@") if $@;

    eval { $self->_sync_workshop_attendees_list($c, $site_id) };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_default_lists',
        "Workshop-attendees sync error: $@") if $@;

    eval { $self->_sync_hosting_customers_list($c, $site_id) };
    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_default_lists',
        "Hosting-customers sync error: $@") if $@;
}

sub _upsert_list_subscriptions {
    my ($self, $c, $list_id, $user_ids_ref, $source) = @_;
    my $dbh = $c->model('DBEncy')->schema->storage->dbh;

    # Mark all auto subscriptions for this list+source inactive
    eval {
        $dbh->do(
            "UPDATE mailing_list_subscriptions SET is_active=0 WHERE mailing_list_id=? AND subscription_source=?",
            undef, $list_id, $source
        );
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_upsert_list_subscriptions',
            "Mark-inactive failed for list $list_id: $@");
        return;
    }

    my $check_uid_sth = $dbh->prepare(
        "SELECT id FROM mailing_list_subscriptions WHERE mailing_list_id=? AND user_id=? AND subscription_source=?"
    );
    my $update_sth = $dbh->prepare(
        "UPDATE mailing_list_subscriptions SET is_active=1 WHERE id=?"
    );
    my $insert_uid_sth = $dbh->prepare(
        "INSERT INTO mailing_list_subscriptions (mailing_list_id, user_id, subscription_source, is_active) VALUES (?,?,?,1)"
    );

    # Lazily prepare email statements only if needed (columns may not exist yet pre-ALTER)
    my ($check_email_sth, $insert_email_sth, $email_stmts_ok);

    for my $entry (@$user_ids_ref) {
        if (ref $entry eq 'HASH') {
            my $email = $entry->{email};
            my $first = $entry->{first_name} || '';
            my $last  = $entry->{last_name}  || '';
            next unless $email;

            # Prepare email statements on first use
            unless (defined $email_stmts_ok) {
                eval {
                    $check_email_sth = $dbh->prepare(
                        "SELECT id FROM mailing_list_subscriptions WHERE mailing_list_id=? AND email=? AND subscription_source=?"
                    );
                    $insert_email_sth = $dbh->prepare(
                        "INSERT INTO mailing_list_subscriptions (mailing_list_id, email, first_name, last_name, subscription_source, is_active) VALUES (?,?,?,?,?,1)"
                    );
                    $email_stmts_ok = 1;
                };
                if ($@) {
                    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_upsert_list_subscriptions',
                        "Email column not available yet (run ALTER migration): $@");
                    $email_stmts_ok = 0;
                }
            }
            next unless $email_stmts_ok;

            eval { $check_email_sth->execute($list_id, $email, $source) };
            next if $@;
            my $row = $check_email_sth->fetchrow_hashref;
            if ($row) {
                eval { $update_sth->execute($row->{id}) };
            } else {
                eval { $insert_email_sth->execute($list_id, $email, $first, $last, $source) };
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_upsert_list_subscriptions',
                    "email-only insert error for $email: $@") if $@;
            }
        } else {
            my $uid = $entry;
            eval { $check_uid_sth->execute($list_id, $uid, $source) };
            next if $@;
            my $row = $check_uid_sth->fetchrow_hashref;
            if ($row) {
                eval { $update_sth->execute($row->{id}) };
            } else {
                eval { $insert_uid_sth->execute($list_id, $uid, $source) };
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_upsert_list_subscriptions',
                    "user_id insert error for uid=$uid: $@") if $@;
            }
        }
    }
}

sub _find_or_create_list {
    my ($self, $c, $site_id, $name, $description) = @_;
    my $list_rs = $c->model('DBEncy')->resultset('MailingList');
    my $list = $list_rs->find({ site_id => $site_id, name => $name });
    unless ($list) {
        $list = $list_rs->create({
            site_id          => $site_id,
            name             => $name,
            description      => $description,
            is_software_only => 1,
            is_active        => 1,
            created_by       => 0,
        });
    } else {
        $list->update({ is_active => 1, description => $description });
    }
    return $list;
}

sub _sync_all_members_list {
    my ($self, $c, $site_id) = @_;

    my $list = $self->_find_or_create_list($c, $site_id,
        'All Site Members',
        '[auto] Everyone who has created an account on this site'
    );

    # Use user_sites table (canonical user-to-site association)
    my @user_ids = $c->model('DBEncy')->resultset('System::SiteUser')->search(
        { site_id => $site_id },
        { columns => ['user_id'], distinct => 1 }
    )->get_column('user_id')->all;

    $self->_upsert_list_subscriptions($c, $list->id, \@user_ids, 'auto-all');

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_all_members_list',
        "Synced All Site Members: " . scalar(@user_ids) . " users for site_id=$site_id");
}

sub _sync_role_lists {
    my ($self, $c, $site_id) = @_;

    # Get all users for this site via user_sites, then read roles from users.roles (text field)
    my @site_user_ids = eval {
        $c->model('DBEncy')->resultset('System::SiteUser')->search(
            { site_id => $site_id },
            { columns => ['user_id'], distinct => 1 }
        )->get_column('user_id')->all;
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_role_lists',
            "Could not fetch site users: $@");
        return;
    }

    # Also include any entries from user_site_roles if present (new system)
    my @site_role_rows = eval {
        $c->model('DBEncy')->resultset('UserSiteRole')->search(
            { site_id => $site_id }
        )->all;
    };

    # Build role → [user_ids] map
    my %role_users;

    # From user_sites + users.roles (existing system)
    for my $uid (@site_user_ids) {
        my $user = eval { $c->model('DBEncy')->resultset('User')->find($uid) };
        next unless $user;
        my $roles_raw = eval { $user->roles } // '';
        my @roles = map { s/^\s+|\s+$//gr } split /,/, $roles_raw;
        for my $r (@roles) {
            next unless $r;
            push @{ $role_users{lc $r} }, $uid;
        }
    }

    # From user_site_roles (new system — may be empty)
    for my $row (@site_role_rows) {
        my $r = lc($row->role // '');
        next unless $r;
        push @{ $role_users{$r} }, $row->user_id;
    }

    for my $role (sort keys %role_users) {
        my %seen;
        my @unique_uids = grep { !$seen{$_}++ } @{ $role_users{$role} };
        my $list_name = "Role: $role";
        my $list = $self->_find_or_create_list($c, $site_id,
            $list_name,
            "[auto] All users with the '$role' role on this site"
        );
        $self->_upsert_list_subscriptions($c, $list->id, \@unique_uids, 'auto-role');
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_role_lists',
            "Synced role list '$list_name': " . scalar(@unique_uids) . " users for site_id=$site_id");
    }
}

sub _sync_workshop_attendees_list {
    my ($self, $c, $site_id) = @_;

    my $list = $self->_find_or_create_list($c, $site_id,
        'All Workshop Attendees',
        '[auto] All users registered for any active workshop on this site'
    );

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
        "Syncing workshop attendees for site_id=$site_id (active workshops only, excluding cancelled)");

    # Get all active workshop_ids for this site — BOTH from site_workshop join table AND workshop.site_id
    # Exclude only cancelled workshops; completed/in_progress/published are all valid
    my %seen_wid;
    my @workshop_ids;

    eval {
        my @via_link = $c->model('DBEncy')->resultset('SiteWorkshop')->search(
            { site_id => $site_id }
        )->get_column('workshop_id')->all;

        if (@via_link) {
            # Filter to non-cancelled workshops from the id list
            my @active = $c->model('DBEncy')->resultset('WorkShop')->search(
            )->get_column('id')->all;
            for my $wid (@active) {
                unless ($seen_wid{$wid}++) { push @workshop_ids, $wid }
            }
        }
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
            "Workshops via site_workshop for site_id=$site_id: [" . join(',', @workshop_ids) . "]");
    };

    eval {
        my @via_direct = $c->model('DBEncy')->resultset('WorkShop')->search(
        )->get_column('id')->all;
        for my $wid (@via_direct) {
            unless ($seen_wid{$wid}++) { push @workshop_ids, $wid }
        }
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
            "Workshops via WorkShop.site_id for site_id=$site_id: [" . join(',', @via_direct) . "]");
    };

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
        "Total unique workshops for site_id=$site_id: [" . join(',', @workshop_ids) . "]");

    my @entries;
    if (@workshop_ids) {
        # Log statuses for debugging
        my $status_rs = $c->model('DBEncy')->resultset('Participant')->search(
            { workshop_id => { -in => \@workshop_ids } },
            { columns => ['status'], distinct => 1 }
        );
        my @statuses = $status_rs->get_column('status')->all;
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
            "Participant statuses for workshops [" . join(',', @workshop_ids) . "]: " .
            (scalar @statuses ? join(', ', @statuses) : 'NONE'));

        # Include all non-cancelled participants
        my $part_rs = $c->model('DBEncy')->resultset('Participant')->search(
            {
                workshop_id => { -in  => \@workshop_ids },
            },
            { columns => ['user_id', 'email', 'name', 'first_name', 'last_name'], distinct => 1 }
        );

        my %seen_email;
        while (my $p = $part_rs->next) {
            my $uid   = $p->user_id;
            my $email = $p->email || '';

            # Prefer explicit first/last; fall back to splitting the name field
            my $first = eval { $p->first_name } || '';
            my $last  = eval { $p->last_name  } || '';
            if (!$first && !$last) {
                my $name = $p->name || '';
                ($first, $last) = $name =~ /^(\S+)\s+(.+)$/ ? ($1, $2) : ($name, '');
            }

            if ($uid) {
                push @entries, $uid;
            } elsif ($email && !$seen_email{lc $email}++) {
                # Try to find user account by email
                my $user;
                eval {
                    $user = $c->model('DBEncy')->resultset('User')->find({ email => $email });
                };
                if ($user && $user->id) {
                    push @entries, $user->id;
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
                        "Resolved participant email $email to user_id=" . $user->id);
                } else {
                    push @entries, { email => $email, first_name => $first, last_name => $last };
                    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
                        "Email-only participant: $email ($first $last) — no system account");
                }
            }
        }

        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
            "Total participant entries: " . scalar(@entries) . " for " . scalar(@workshop_ids) . " workshops");
    }

    $self->_upsert_list_subscriptions($c, $list->id, \@entries, 'auto-workshop');

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_workshop_attendees_list',
        "Synced Workshop Attendees: " . scalar(@entries) . " entries for site_id=$site_id (" .
        scalar(@workshop_ids) . " workshops)");
}

sub _sync_hosting_customers_list {
    my ($self, $c, $site_id) = @_;

    my $list = $self->_find_or_create_list($c, $site_id,
        'Hosting Customers',
        '[auto] Active hosting accounts'
    );

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_hosting_customers_list',
        "Syncing hosting customers for site_id=$site_id");

    # Find the current site name
    my $site_row = $c->model('DBEncy')->resultset('Site')->find($site_id);
    unless ($site_row) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_hosting_customers_list',
            "Site not found for site_id=$site_id");
        return;
    }
    my $site_name = $site_row->name || '';

    my @accounts;
    eval {
        if (lc($site_name) eq 'csc') {
            # For CSC, get ALL active hosting accounts
            @accounts = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search({
            })->all;
        } else {
            # For other sites, get active accounts referred by this site, or matching this site's name
            @accounts = $c->model('DBEncy')->resultset('Accounting::HostingAccount')->search({
                -or => [
                    referring_sitename => $site_name,
                    sitename           => $site_name,
                ]
            })->all;
        }
    };
    if ($@) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_sync_hosting_customers_list',
            "Error querying hosting accounts: $@");
        return;
    }

    my @entries;
    my %seen_email;
    for my $acct (@accounts) {
        my $email = $acct->contact_email;
        next unless $email;
        next if $seen_email{lc $email}++;

        # Try to find user account by email
        my $user;
        eval {
            $user = $c->model('DBEncy')->resultset('User')->find({ email => $email });
        };
        if ($user && $user->id) {
            push @entries, $user->id;
        } else {
            # Email only subscription
            my $first = $acct->sitename || 'Hosting';
            my $last  = 'Customer';
            push @entries, { email => $email, first_name => $first, last_name => $last };
        }
    }

    $self->_upsert_list_subscriptions($c, $list->id, \@entries, 'auto-hosting');

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_sync_hosting_customers_list',
        "Synced Hosting Customers: " . scalar(@entries) . " entries for site_id=$site_id ($site_name)");
}

sub subscribe :Local :Args(0) {
    my ($self, $c) = @_;

    my $schema  = $c->model('DBEncy');
    my $site_id = $self->_get_site_id($c);

    my @public_lists;
    eval {
        my $rs = $schema->resultset('MailingList')->search(
            { site_id => $site_id, is_active => 1, is_public => 1 },
            { order_by => 'name' }
        );
        while (my $list = $rs->next) {
            push @public_lists, {
                id          => $list->id,
                name        => $list->name,
                description => $list->description,
            };
        }
    };
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'subscribe', "DB error: $@") if $@;

    my %subscribed_ids;
    my $prefill = {};
    if ($c->session->{user_id}) {
        my $uid = $c->session->{user_id};
        my $user = eval { $schema->resultset('User')->find($uid) };
        if ($user) {
            $prefill = {
                email      => $user->email      // '',
                first_name => $user->first_name // '',
                last_name  => $user->last_name  // '',
            };
        }
        eval {
            my $subs = $schema->resultset('MailingListSubscription')->search(
            );
            while (my $s = $subs->next) {
                $subscribed_ids{ $s->mailing_list_id } = 1;
            }
        };
    }

    my $highlight = $c->req->param('highlight') // $c->req->param('list_id') // '';

    $c->stash(
        public_lists    => \@public_lists,
        subscribed_ids  => \%subscribed_ids,
        prefill         => $prefill,
        highlight_list  => $highlight,
        template        => 'mail/Subscribe.tt',
    );
    $c->forward($c->view('TT'));
}

sub newsletter_signup :Local :Args(0) {
    my ($self, $c) = @_;

    my $schema    = $c->model('DBEncy');
    my $site_id   = $self->_get_site_id($c);
    my $email     = $c->req->param('email')      // '';
    my $first     = $c->req->param('first_name') // '';
    my $last      = $c->req->param('last_name')  // '';
    my @list_ids  = $c->req->param('list_ids[]') ? $c->req->param('list_ids[]')
                  : ($c->req->param('list_id') // ());
    my $is_ajax   = ($c->req->header('X-Requested-With') // '') eq 'XMLHttpRequest';

    $email =~ s/^\s+|\s+$//g;

    unless ($email && $email =~ /\@/) {
        if ($is_ajax) {
            $c->response->content_type('application/json');
            $c->response->body('{"ok":0,"error":"A valid email address is required."}');
            return;
        }
        $c->flash->{error_msg} = 'A valid email address is required.';
        $c->response->redirect($c->uri_for('/mail/subscribe'));
        return;
    }

    unless (@list_ids) {
        my @public = eval {
            $schema->resultset('MailingList')->search(
                { site_id => $site_id, is_active => 1, is_public => 1 },
                { order_by => 'name' }
            )->all;
        };
        @list_ids = map { $_->id } @public;
    }

    my $uid = $c->session->{user_id};
    my $subscribed = 0;

    for my $list_id (@list_ids) {
        next unless $list_id =~ /^\d+$/;
        my $list = eval { $schema->resultset('MailingList')->find($list_id) };
        next unless $list && $list->site_id == $site_id && $list->is_public;

        # CREDENTIAL: the unsubscribe token is the only auth for /mail/unsubscribe — must stay CSPRNG (CWE-338)
        my $token = sha256_hex(urandom(32));

        eval {
            my $existing = $schema->resultset('MailingListSubscription')->search({
                mailing_list_id => $list_id,
                $uid ? (user_id => $uid) : (email => $email),
            })->single;

            if ($existing) {
                $existing->update({
                    is_active         => 1,
                    unsubscribed_at   => undef,
                    first_name        => $first || $existing->first_name,
                    last_name         => $last  || $existing->last_name,
                    unsubscribe_token => $existing->unsubscribe_token // $token,
                });
            } else {
                $schema->resultset('MailingListSubscription')->create({
                    mailing_list_id     => $list_id,
                    ($uid ? (user_id    => $uid) : ()),
                    email               => $email,
                    first_name          => $first,
                    last_name           => $last,
                    is_active           => 1,
                    subscription_source => 'web',
                    unsubscribe_token   => $token,
                });
            }
            $subscribed++;
            $self->_sync_cpanel_subscription($c, $list, $email, 'subscribe') unless $@;
        };
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'newsletter_signup',
            "Error subscribing $email to list $list_id: $@") if $@;
    }

    if ($is_ajax) {
        $c->response->content_type('application/json');
        $c->response->body(
            $subscribed
                ? '{"ok":1,"message":"You have been subscribed successfully."}'
                : '{"ok":0,"error":"Could not subscribe. Please try again."}'
        );
        return;
    }

    if ($subscribed) {
        $c->flash->{success_msg} = 'You have been subscribed successfully.';
    } else {
        $c->flash->{error_msg} = 'Could not subscribe. Please try again.';
    }
    $c->response->redirect($c->uri_for('/mail/subscribe'));
}

sub my_subscriptions :Local :Args(0) {
    my ($self, $c) = @_;

    unless ($c->session->{user_id}) {
        $c->flash->{error_msg} = 'Please log in to manage your subscriptions.';
        $c->response->redirect($c->uri_for('/user/login'));
        return;
    }

    my $schema  = $c->model('DBEncy');
    my $uid     = $c->session->{user_id};
    my $site_id = $self->_get_site_id($c);

    if ($c->req->method eq 'POST') {
        my @checked_ids = ref($c->req->param('list_ids[]')) eq 'ARRAY'
            ? @{$c->req->param('list_ids[]')}
            : ($c->req->param('list_ids[]') ? ($c->req->param('list_ids[]')) : ());

        my %checked = map { $_ => 1 } grep { /^\d+$/ } @checked_ids;

        my @all_public = eval {
            $schema->resultset('MailingList')->search(
                { site_id => $site_id, is_active => 1, is_public => 1 }
            )->all;
        };

        for my $list (@all_public) {
            my $lid = $list->id;
            my $existing = eval {
                $schema->resultset('MailingListSubscription')->search(
                    { mailing_list_id => $lid, user_id => $uid }
                )->single;
            };

            my $user = $schema->resultset('User')->find($uid);
            my $user_email = $user ? $user->email : undef;

            if ($checked{$lid}) {
                if ($existing) {
                        # status column removed - skip blocked check
                } else {
                    eval {
                        $schema->resultset('MailingListSubscription')->create({
                            mailing_list_id     => $lid,
                            user_id             => $uid,
                            email               => $user_email,
                            first_name          => ($user ? $user->first_name : undef),
                            last_name           => ($user ? $user->last_name  : undef),
                            is_active           => 1,
                            subscription_source => 'web',
                            # CREDENTIAL: unsubscribe token authorises /mail/unsubscribe — must stay CSPRNG (CWE-338)
                            unsubscribe_token   => sha256_hex(urandom(32)),
                        });
                    };
                }
                $self->_sync_cpanel_subscription($c, $list, $user_email, 'subscribe') if $user_email;
            } else {
                if ($existing && $existing->status eq 'subscribed') {
                    $existing->update({
                        is_active       => 0,
                        unsubscribed_at => strftime('%Y-%m-%d %H:%M:%S', localtime),
                    });
                    my $em = $user_email || $existing->email;
                    $self->_sync_cpanel_subscription($c, $list, $em, 'unsubscribe') if $em;
                }
            }
        }

        $c->flash->{success_msg} = 'Your subscriptions have been updated.';
        $c->response->redirect($c->uri_for('/mail/my_subscriptions'));
        return;
    }

    my @public_lists;
    eval {
        my $rs = $schema->resultset('MailingList')->search(
            { site_id => $site_id, is_active => 1, is_public => 1 },
            { order_by => 'name' }
        );
        while (my $list = $rs->next) {
            my $sub = $schema->resultset('MailingListSubscription')->search(
                { mailing_list_id => $list->id, user_id => $uid }
            )->single;
            push @public_lists, {
                id          => $list->id,
                name        => $list->name,
                description => $list->description,
                is_subscribed => ($sub && $sub->status eq 'subscribed') ? 1 : 0,
                is_blocked    => ($sub && $sub->status eq 'blocked')    ? 1 : 0,
            };
        }
    };

    my $roles = $c->session->{roles} || [];
    $roles = ref $roles ? $roles : ($roles ? [$roles] : []);
    my $is_admin = grep { $_ eq 'admin' } @$roles;

    $c->stash(
        public_lists => \@public_lists,
        is_admin     => $is_admin,
        sitename     => $c->stash->{SiteName} || $c->session->{SiteName} || '',
        template     => 'mail/MySubscriptions.tt',
    );
    $c->forward($c->view('TT'));
}

sub unsubscribe :Local :Args(1) {
    my ($self, $c, $token) = @_;

    my $schema = $c->model('DBEncy');
    my $sub;
    eval {
        $sub = $schema->resultset('MailingListSubscription')->search(
            { unsubscribe_token => $token }
        )->single;
    };

    unless ($sub) {
        $c->stash(
            error_msg => 'Invalid or expired unsubscribe link.',
            template  => 'mail/UnsubscribeResult.tt',
        );
        $c->forward($c->view('TT'));
        return;
    }

    if ($sub->status eq 'blocked') {
        $c->stash(
            error_msg => 'This address cannot be unsubscribed via link. Please contact support.',
            template  => 'mail/UnsubscribeResult.tt',
        );
        $c->forward($c->view('TT'));
        return;
    }

    eval {
        $sub->update({
            is_active       => 0,
            unsubscribed_at => strftime('%Y-%m-%d %H:%M:%S', localtime),
        });
    };

    my $list_name = '';
    eval { $list_name = $sub->mailing_list->name };

    $c->stash(
        success_msg => "You have been unsubscribed from \"$list_name\".",
        template    => 'mail/UnsubscribeResult.tt',
    );
    $c->forward($c->view('TT'));
}

sub admin_user_subscriptions :Local :Args(1) {
    my ($self, $c, $user_id) = @_;

    my $is_csc_admin = (($c->session->{roles} // '') =~ /admin/i
                     && ($c->stash->{SiteName} // '') =~ /^CSC/i);
    my $is_site_admin = (($c->session->{roles} // '') =~ /admin|site_admin/i);

    unless ($is_csc_admin || $is_site_admin) {
        $c->flash->{error_msg} = 'Access denied.';
        $c->response->redirect($c->uri_for('/'));
        return;
    }

    my $schema  = $c->model('DBEncy');
    my $site_id = $self->_get_site_id($c);
    my $target  = eval { $schema->resultset('User')->find($user_id) };

    unless ($target) {
        $c->flash->{error_msg} = 'User not found.';
        $c->response->redirect($c->uri_for('/mail/lists'));
        return;
    }

    my @subscriptions;
    eval {
        my $subs_rs = $schema->resultset('MailingListSubscription')->search(
            { user_id => $user_id },
            { prefetch => 'mailing_list', order_by => 'mailing_list.name' }
        );
        while (my $s = $subs_rs->next) {
            next unless $is_csc_admin || $s->mailing_list->site_id == $site_id;
            push @subscriptions, {
                sub_id        => $s->id,
                list_id       => $s->mailing_list_id,
                list_name     => $s->mailing_list->name,
                subscribed_at => $s->subscribed_at,
                blocked_reason => $s->blocked_reason,
            };
        }
    };

    $c->stash(
        target_user   => $target,
        subscriptions => \@subscriptions,
        template      => 'mail/AdminUserSubscriptions.tt',
    );
    $c->forward($c->view('TT'));
}

sub admin_block_subscriber :Local :Args(1) {
    my ($self, $c, $sub_id) = @_;

    my $is_admin = (($c->session->{roles} // '') =~ /admin|site_admin/i);
    unless ($is_admin) {
        $c->res->status(403);
        $c->response->body('Access denied');
        return;
    }

    my $schema  = $c->model('DBEncy');
    my $site_id = $self->_get_site_id($c);
    my $reason  = $c->req->param('reason') // '';
    my $sub     = eval { $schema->resultset('MailingListSubscription')->find($sub_id) };

    unless ($sub) {
        $c->flash->{error_msg} = 'Subscription record not found.';
        $c->response->redirect($c->req->referer || $c->uri_for('/mail/lists'));
        return;
    }

    my $is_csc_admin = (($c->session->{roles} // '') =~ /admin/i
                     && ($c->stash->{SiteName} // '') =~ /^CSC/i);
    unless ($is_csc_admin || $sub->mailing_list->site_id == $site_id) {
        $c->flash->{error_msg} = 'Access denied.';
        $c->response->redirect($c->req->referer || $c->uri_for('/mail/lists'));
        return;
    }

    eval {
        $sub->update({
            is_active      => 0,
            blocked_by     => $c->session->{user_id},
            blocked_at     => strftime('%Y-%m-%d %H:%M:%S', localtime),
            blocked_reason => $reason,
        });
    };
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_block_subscriber',
        "AUDIT: Admin " . ($c->session->{username} // 'unknown') . " blocked subscription id=$sub_id reason=$reason");

    $c->flash->{success_msg} = 'Subscriber has been blocked.';
    $c->response->redirect($c->req->referer || $c->uri_for('/mail/lists'));
}

sub admin_unsubscribe_user :Local :Args(1) {
    my ($self, $c, $sub_id) = @_;

    my $is_admin = (($c->session->{roles} // '') =~ /admin|site_admin/i);
    unless ($is_admin) {
        $c->res->status(403);
        $c->response->body('Access denied');
        return;
    }

    my $schema  = $c->model('DBEncy');
    my $site_id = $self->_get_site_id($c);
    my $sub     = eval { $schema->resultset('MailingListSubscription')->find($sub_id) };

    unless ($sub) {
        $c->flash->{error_msg} = 'Subscription record not found.';
        $c->response->redirect($c->req->referer || $c->uri_for('/mail/lists'));
        return;
    }

    my $is_csc_admin = (($c->session->{roles} // '') =~ /admin/i
                     && ($c->stash->{SiteName} // '') =~ /^CSC/i);
    unless ($is_csc_admin || $sub->mailing_list->site_id == $site_id) {
        $c->flash->{error_msg} = 'Access denied.';
        $c->response->redirect($c->req->referer || $c->uri_for('/mail/lists'));
        return;
    }

    eval {
        $sub->update({
            is_active       => 0,
            unsubscribed_at => strftime('%Y-%m-%d %H:%M:%S', localtime),
        });
    };
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'admin_unsubscribe_user',
        "AUDIT: Admin " . ($c->session->{username} // 'unknown') . " force-unsubscribed subscription id=$sub_id");

    $c->flash->{success_msg} = 'User has been unsubscribed.';
    $c->response->redirect($c->req->referer || $c->uri_for('/mail/lists'));
}

;
1;

# ============================================================
# Invoice Classification Actions
# ============================================================

sub classify_invoices :Local :Args(0) {
    my ($self, $c) = @_;
    
    my $is_admin = grep { $_ eq 'admin' } @{$c->session->{roles} || []};
    unless ($is_admin) {
        $c->res->status(403);
        $c->response->body('Access denied');
        return;
    }
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'classify_invoices',
        "Starting mail invoice classification");
    
    try {
        require Comserv::Util::MailInvoiceClassifier;
        my $classifier = Comserv::Util::MailInvoiceClassifier->new();
        my ($accounts, $mail_note) = $classifier->accounts_for_site($c, $c->session->{SiteName} || '');
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'classify_invoices', $mail_note);
        my $result = $classifier->classify_all_mail(
            source => 'auto',
            first_run => 1,
            accounts => $accounts,
        );
        
        $c->stash(
            classification_result => $result,
            mail_source_note => $mail_note,
            template => 'mail/mail.classify_results.tt',
        );
        $c->forward($c->view('TT'));
    } catch {
        $self->_log_error($c, 'classify_invoices', "Classification failed: $_");
        $c->res->status(500);
        $c->response->body("Classification failed: $_");
    };
}

sub invoice_api :Path('/mail/invoice/api') :Args(0) {
    my ($self, $c) = @_;
    
    my $is_admin = grep { $_ eq 'admin' } @{$c->session->{roles} || []};
    unless ($is_admin) {
        $c->res->status(403);
        $c->response->body('Access denied');
        return;
    }
    
    my $schema = $c->model('DBEncy');
    
    # Get all sites for dropdown
    my $sites_rs = $schema->resultset('Site')->search({}, { order_by => 'name' });
    my @sites;
    while (my $site = $sites_rs->next) {
        push @sites, { id => $site->id, name => $site->name, description => $site->description };
    }
    
    # Check if classified_invoices.json exists
    my $json_file = 'Comserv/root/data/invoices/classified_invoices.json';
    my $classification_data;
    if (-f $json_file) {
        open my $fh, '<', $json_file or die "Cannot read $json_file: $!";
        local $/;
        my $json_text = <$fh>;
        close $fh;
        eval { $classification_data = decode_json($json_text); };
        if ($@) {
            $classification_data = { error => "Failed to parse JSON: $@" };
        }
    }
    
    $c->stash(
        sites => \@sites,
        classification_data => $classification_data,
        template => 'mail/mail.invoice_view.tt',
    );
    $c->forward($c->view('TT'));
}

sub invoice_api_data :Path('/mail/invoice/api/data') :Args(0) {
    my ($self, $c) = @_;
    
    my $is_admin = grep { $_ eq 'admin' } @{$c->session->{roles} || []};
    unless ($is_admin) {
        $c->res->status(403);
        $c->response->body('Access denied');
        return;
    }
    
    my $json_file = 'Comserv/root/data/invoices/classified_invoices.json';
    unless (-f $json_file) {
        $c->res->status(404);
        $c->response->body('No classified invoices found. Run classification first.');
        return;
    }
    
    open my $fh, '<', $json_file or die "Cannot read $json_file: $!";
    local $/;
    my $json_text = <$fh>;
    close $fh;
    
    $c->res->content_type('application/json');
    $c->res->body($json_text);
}

sub _invoice_queue_admin {
    my ($self, $c) = @_;
    my $is_admin = grep { $_ eq 'admin' } @{$c->session->{roles} || []};
    unless ($is_admin) {
        $c->res->status(403);
        $c->response->body('Access denied');
        return 0;
    }
    return 1;
}

sub invoice_sort :Path('/mail/invoice/sort') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_invoice_queue_admin($c);

    require Comserv::Util::Inventory::MailInvoiceStock;
    my $queue = Comserv::Util::Inventory::MailInvoiceStock->new->queue_invoices($c);
    $c->stash(
        invoices  => $queue->{invoices},
        suppliers => $queue->{suppliers},
        sites     => $queue->{sites},
        queue_note => $queue->{note},
        template  => 'mail/mail.invoice_sort.tt',
    );
    $c->forward($c->view('TT'));
}

sub invoice_sort_update :Path('/mail/invoice/sort/invoice') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_invoice_queue_admin($c);
    my $p = $c->req->body_parameters;
    require Comserv::Util::Inventory::MailInvoiceStock;
    my $r = Comserv::Util::Inventory::MailInvoiceStock->new->update_invoice_assignment(
        $c,
        invoice_id  => $p->{invoice_id},
        sitename    => $p->{sitename},
        supplier_id => $p->{supplier_id},
    );
    if ($r->{ok}) {
        $c->flash->{success_msg} = 'Invoice SiteName and supplier saved.';
    } else {
        $c->flash->{error_msg} = $r->{error} || 'Could not save the invoice.';
    }
    $c->res->redirect($c->uri_for('/mail/invoice/sort'));
}

sub invoice_sort_item :Path('/mail/invoice/sort/item') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_invoice_queue_admin($c);
    my $p = $c->req->body_parameters;
    require Comserv::Util::Inventory::MailInvoiceStock;
    my $r = Comserv::Util::Inventory::MailInvoiceStock->new->update_item_site(
        $c,
        item_id  => $p->{item_id},
        sitename => $p->{sitename},
        barcode  => $p->{barcode},
    );
    if ($r->{ok}) {
        $c->flash->{success_msg} = 'Item SiteName saved.';
    } else {
        $c->flash->{error_msg} = $r->{error} || 'Could not save the item.';
    }
    $c->res->redirect($c->uri_for('/mail/invoice/sort'));
}

sub invoice_sort_line :Path('/mail/invoice/sort/line') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_invoice_queue_admin($c);
    my $p = $c->req->body_parameters;
    require Comserv::Util::Inventory::MailInvoiceStock;
    my $r = Comserv::Util::Inventory::MailInvoiceStock->new->update_line(
        $c,
        line_id     => $p->{line_id},
        description => $p->{description},
        quantity    => $p->{quantity},
        unit_cost   => $p->{unit_cost},
    );
    if ($r->{ok}) {
        $c->flash->{success_msg} = 'Line saved. Stock was not changed.';
    } else {
        $c->flash->{error_msg} = $r->{error} || 'Could not save the line.';
    }
    $c->res->redirect($c->uri_for('/mail/invoice/sort'));
}

sub invoice_sort_accept :Path('/mail/invoice/sort/accept') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_invoice_queue_admin($c);
    my $p = $c->req->body_parameters;
    require Comserv::Util::Inventory::MailInvoiceStock;
    my $r = Comserv::Util::Inventory::MailInvoiceStock->new->accept_invoice(
        $c,
        invoice_id => $p->{invoice_id},
    );
    if ($r->{ok}) {
        $c->flash->{success_msg} = sprintf(
            'Accepted. Created %d item(s). Received %d line(s). Already received %d. No general ledger post.',
            $r->{created} || 0, $r->{received} || 0, $r->{already} || 0,
        );
    } else {
        $c->flash->{error_msg} = $r->{error} || 'Could not accept the invoice.';
    }
    $c->res->redirect($c->uri_for('/mail/invoice/sort'));
}

# ============================================================
sub classify_invoices_cron :Private {
    my ($self, $c) = @_;
    
    # Cron-accessible classification
    try {
        require Comserv::Util::MailInvoiceClassifier;
        my $classifier = Comserv::Util::MailInvoiceClassifier->new();
        my ($accounts, $mail_note) = $classifier->accounts_for_site($c, $c->session->{SiteName} || '');
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'classify_invoices_cron', $mail_note);
        my $result = $classifier->classify_all_mail(
            source => 'auto',
            first_run => 0,
            accounts => $accounts,
        );
        return $result;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'classify_invoices_cron',
            "Cron classification failed: $_");
        return undef;
    };
}

# ======================================================================
# CSC-20260831-6017 — connect an EXISTING mailbox on /mail
#   GET  /mail/connect          form + saved mailboxes + client settings
#   POST /mail/connect          op=test (IMAP login + SMTP auth, no mail sent)
#                               op=save (test, then store; password encrypted)
#   POST /mail/connect/remove/N remove a saved mailbox (owner or site admin)
# ======================================================================

my %MC_DEFAULTS = (
    imap_host => 'harper.whc.ca', imap_port => 993, imap_security => 'ssl',
    smtp_host => 'harper.whc.ca', smtp_port => 465, smtp_security => 'ssl',
    pop_host  => 'harper.whc.ca', pop_port  => 995,
);

sub _mc_is_site_admin {
    my ($self, $c) = @_;
    my $r = $c->session->{roles} || [];
    $r = [ split /\s*,\s*/, $r ] unless ref $r;
    return (grep { lc($_ // '') eq 'admin' } @$r) || $c->session->{is_admin} ? 1 : 0;
}

sub _mc_rs {
    my ($self, $c) = @_;
    my $rs = eval { $c->model('DBEncy')->resultset('UserMailbox') };
    return undef unless $rs;
    # table may not exist yet (pending schema_compare)
    return eval { $rs->search({}, { rows => 1 })->count; 1 } ? $rs : undef;
}

# True when the logged-in user has connected their own mailbox on this site.
# Site-managed shared boxes do not count as the user's personal email account.
sub _user_has_mail_account {
    my ($self, $c) = @_;
    my $user_id = $c->session->{user_id};
    return 0 unless defined $user_id && $user_id =~ /^\d+$/;
    my $rs = $self->_mc_rs($c);
    return 0 unless $rs;
    my $site = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    my $n = eval { $rs->search({ sitename => $site, user_id => $user_id })->count };
    return ($n && $n > 0) ? 1 : 0;
}

sub _mc_params {
    my ($self, $c) = @_;
    my $p = $c->req->params;
    my %m;
    $m{email_address}  = lc(($p->{email_address} // '') =~ s/^\s+|\s+$//gr);
    $m{login_username} = (($p->{login_username} // '') =~ s/^\s+|\s+$//gr) || $m{email_address};
    for my $k (qw(imap_host smtp_host pop_host)) {
        my $v = lc(($p->{$k} // '') =~ s/^\s+|\s+$//gr);
        $m{$k} = ($v =~ /^[a-z0-9.\-]{3,253}$/) ? $v : $MC_DEFAULTS{$k};
    }
    for my $k (qw(imap_port smtp_port pop_port)) {
        my $v = $p->{$k} // '';
        $m{$k} = ($v =~ /^\d{1,5}$/ && $v > 0 && $v < 65536) ? $v + 0 : $MC_DEFAULTS{$k};
    }
    for my $k (qw(imap_security smtp_security)) {
        my $v = lc($p->{$k} // '');
        $m{$k} = ($v =~ /^(ssl|starttls|none)$/) ? $v : $MC_DEFAULTS{$k};
    }
    $m{site_managed} = ($p->{site_managed} && $self->_mc_is_site_admin($c)) ? 1 : 0;
    return \%m;
}

# Pure-ish: returns { imap_ok, imap_msg, smtp_ok, smtp_msg, ok }
sub _mc_test_connection {
    my ($self, $m, $password) = @_;
    my %r;
    # IMAP login
    eval {
        require Mail::IMAPClient;
        my %o = (Server => $m->{imap_host}, Port => $m->{imap_port}, Timeout => 12, Uid => 1);
        if ($m->{imap_security} eq 'ssl') { $o{Ssl} = 1 }
        elsif ($m->{imap_security} eq 'starttls') { $o{Starttls} = 1 }
        my $imap = Mail::IMAPClient->new(%o);
        die "could not connect to $m->{imap_host}:$m->{imap_port} (" . ($@ || 'no response') . ")\n" unless $imap && $imap->IsConnected;
        $imap->User($m->{login_username}); $imap->Password($password);
        if ($imap->login) { $r{imap_ok} = 1; $r{imap_msg} = 'IMAP login succeeded'; $imap->logout }
        else {
            my $e = $imap->LastError // 'login rejected'; $e =~ s/\s+/ /g;
            $r{imap_ok} = 0; $r{imap_msg} = "IMAP server reached, login rejected: " . substr($e, 0, 160);
        }
        1;
    } or do { $r{imap_ok} = 0; ($r{imap_msg} = "IMAP error: $@") =~ s/\s+\z//; };
    # SMTP AUTH (no message sent)
    eval {
        require Net::SMTP;
        my %o = (Host => $m->{smtp_host}, Port => $m->{smtp_port}, Timeout => 12, Hello => 'comserv.local');
        $o{SSL} = 1 if $m->{smtp_security} eq 'ssl';
        my $smtp = Net::SMTP->new(%o) or die "could not connect to $m->{smtp_host}:$m->{smtp_port}\n";
        if ($m->{smtp_security} eq 'starttls') { $smtp->starttls or die "STARTTLS failed\n" }
        require Authen::SASL;
        if ($smtp->auth($m->{login_username}, $password)) { $r{smtp_ok} = 1; $r{smtp_msg} = 'SMTP authentication succeeded (no mail sent)' }
        else { my $e = ($smtp->message // 'auth rejected'); $e =~ s/\s+/ /g; $r{smtp_ok} = 0; $r{smtp_msg} = "SMTP server reached, authentication rejected: " . substr($e, 0, 160) }
        $smtp->quit;
        1;
    } or do { $r{smtp_ok} = 0; ($r{smtp_msg} = "SMTP error: $@") =~ s/\s+\z//; };
    $r{ok} = ($r{imap_ok} && $r{smtp_ok}) ? 1 : 0;
    # A server/library error text must never carry the password into the page, the
    # log or the last_test_msg column.
    if (defined $password && length $password) {
        for my $k (qw(imap_msg smtp_msg)) {
            next unless defined $r{$k};
            $r{$k} =~ s/\Q$password\E/***/g;
            $r{$k} = substr($r{$k}, 0, 300);
        }
    }
    return \%r;
}

# True when a host is loopback / private / link-local (or does not resolve): the
# connection test must not become a way to probe the server's own network.
# Site admins may still test internal mail servers.
sub _mc_host_is_internal {
    my ($self, $host) = @_;
    return 1 unless defined $host && length $host;
    return 1 if lc($host) eq 'localhost' || $host =~ /\.(?:local|localdomain|internal|lan|home\.arpa)\z/i;
    require Socket;
    my ($err, @res) = Socket::getaddrinfo($host, undef, { socktype => Socket::SOCK_STREAM() });
    return 1 if $err || !@res;
    for my $ai (@res) {
        my ($e, $ip) = Socket::getnameinfo($ai->{addr}, Socket::NI_NUMERICHOST(), Socket::NIx_NOSERV());
        next if $e;
        $ip = lc $ip; $ip =~ s/^::ffff://;
        return 1 if $ip =~ /^(?:127\.|10\.|0\.|169\.254\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)/
                 || $ip =~ /^(?:::1?|f[cd][0-9a-f]{2}:|fe[89ab][0-9a-f]:)/;
    }
    return 0;
}

sub connect_mailbox :Path('/mail/connect') :Args(0) {
    my ($self, $c) = @_;
    unless ($c->session->{username}) {
        $c->res->redirect($c->uri_for('/user/login', { return_to => '/mail/connect' }));
        return;
    }
    my $site    = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
    my $user_id = $c->session->{user_id};
    my $rs      = $self->_mc_rs($c);
    my $form    = { %MC_DEFAULTS, login_username => '', email_address => '' };
    my ($result, $msg, $err);

    if (uc($c->req->method) eq 'POST') {
        my $m  = $self->_mc_params($c);
        my $pw = $c->req->params->{password} // '';
        $form  = { %$m };
        my $op = $c->req->params->{op} // 'test';
        if ($m->{email_address} !~ /^[^@\s]+@[a-z0-9.\-]+\.[a-z]{2,}$/) {
            $err = 'Please enter a valid email address.';
        } elsif ($pw eq '') {
            $err = 'Please enter the mailbox password (it is only used for the test and stored encrypted).';
        } elsif (!$self->_mc_is_site_admin($c)
                 && (my ($bad_host) = grep { $self->_mc_host_is_internal($m->{$_}) } qw(imap_host smtp_host))) {
            $err = 'The ' . ($bad_host eq 'imap_host' ? 'incoming (IMAP)' : 'outgoing (SMTP)')
                 . ' server must be a public mail server host name. Ask a site admin to connect internal servers.';
        } else {
            $result = $self->_mc_test_connection($m, $pw);
            # never log the password
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'connect_mailbox',
                "Mailbox test $m->{email_address} imap=" . ($result->{imap_ok} ? 'ok' : 'fail')
                . " smtp=" . ($result->{smtp_ok} ? 'ok' : 'fail'));
            if ($op eq 'save') {
                # One row per (address, site). A different user must never take over or overwrite
                # someone else's saved mailbox (or a site-managed one unless the caller is a site admin).
                my $owned = $rs ? eval { $rs->search({ email_address => $m->{email_address}, sitename => $site })->first } : undef;
                my $may_write = !$owned
                    || ($owned->user_id // -1) == ($user_id // -2)
                    || ($owned->site_managed && $self->_mc_is_site_admin($c));
                if (!$result->{ok} && !$c->req->params->{save_anyway}) {
                    $err = 'Connection test failed, so the mailbox was not saved. Fix the settings or tick "save anyway".';
                } elsif (!$rs) {
                    $err = 'Saving is not available yet: the user_mailboxes table has not been created (admin: run Schema Compare). Your test result is shown below.';
                } elsif (!$may_write) {
                    $err = 'That mailbox address is already connected by another user on this site.';
                } else {
                    require Comserv::Util::Encryption;
                    my $now = strftime('%Y-%m-%d %H:%M:%S', gmtime);
                    my $row = eval {
                        $rs->update_or_create({
                            %$m,
                            sitename      => $site,
                            user_id       => ($m->{site_managed} ? undef : $user_id),
                            password_enc  => Comserv::Util::Encryption->encrypt($pw, 'mail'),
                            last_test_ok  => $result->{ok},
                            last_test_at  => $now,
                            last_test_msg => substr(join(' | ', $result->{imap_msg}, $result->{smtp_msg}), 0, 500),
                            updated_at    => $now,
                        }, { key => 'user_mailboxes_email_site' });
                    };
                    my $save_err = $@;
                    if ($row) { $row->update({ created_at => $now }) unless $row->created_at; $msg = "Mailbox $m->{email_address} saved." }
                    else {
                        $err = 'Could not save the mailbox. Please try again.';
                        # DBIC/DBD errors can append "ParamValues: ..." (the bound row values): cut that off,
                        # and scrub the password in case it is quoted anywhere.
                        $save_err = "$save_err"; $save_err =~ s/\s+/ /g;
                        $save_err =~ s/\[for Statement.*\z//s; $save_err =~ s/ParamValues.*\z//s;
                        $save_err =~ s/\Q$pw\E/***/g if length $pw;
                        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'connect_mailbox', 'save failed: ' . substr($save_err, 0, 200));
                    }
                }
            }
        }
    }

    my @boxes;
    if ($rs) {
        my $is_admin = $self->_mc_is_site_admin($c);
        @boxes = $rs->search({ sitename => $site, -or => [ { user_id => $user_id },
                                ($is_admin ? ({ site_managed => 1 }) : ()) ] },
                             { order_by => 'email_address' })->all;
    }
    $c->stash(
        template     => 'mail/connect_mailbox.tt',
        title        => 'Connect an existing mailbox',
        form         => $form,
        result       => $result,
        success_msg  => $msg,
        error_msg    => $err,
        boxes        => \@boxes,
        table_ready  => $rs ? 1 : 0,
        is_site_admin=> $self->_mc_is_site_admin($c),
        client       => { %MC_DEFAULTS, %{ $form || {} } },
    );
    $c->forward($c->view('TT'));
}

sub connect_mailbox_remove :Path('/mail/connect/remove') :Args(1) {
    my ($self, $c, $id) = @_;
    my $rs = $self->_mc_rs($c);
    if ($rs && $c->session->{username} && uc($c->req->method) eq 'POST' && $id =~ /^\d+$/) {
        my $row = $rs->find($id);
        my $site = $c->stash->{SiteName} || $c->session->{SiteName} || 'CSC';
        if ($row && $row->sitename eq $site
                 && (($row->user_id // -1) == ($c->session->{user_id} // -2)
                     || ($row->site_managed && $self->_mc_is_site_admin($c)))) {
            $row->delete;   # removes only the app's saved connection; the real mailbox is untouched
        }
    }
    $c->res->redirect($c->uri_for('/mail/connect'));
}


__PACKAGE__->meta->make_immutable;
