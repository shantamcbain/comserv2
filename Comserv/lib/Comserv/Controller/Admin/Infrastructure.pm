package Comserv::Controller::Admin::Infrastructure;

use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use JSON::MaybeXS;
use Try::Tiny;
use File::Slurp qw(read_file write_file);
use File::Spec;
use File::Path qw(make_path);
use IPC::Run3;
use DateTime;
use LWP::UserAgent;
use HTTP::Request;
use MIME::Base64 qw(encode_base64);
use Digest::SHA qw(sha256_hex);
use Comserv::Util::Logging;
use Comserv::Util::Opnsense;
use Comserv::Util::OpnsenseLegacyFile;
use Digest::SHA qw(sha256_hex);
use Comserv::Util::GatewayPlan;
use Comserv::Util::GatewayOrchestrator;

BEGIN { extends 'Comserv::Controller::Base'; }

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

sub begin :Private {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'begin', 
        "User accessing path: " . $c->req->uri);
    
    # No path is exempted by client address. A reverse proxy, tunnel, or
    # local HAProxy presents remote clients as 127.0.0.1. Read-only status
    # polls may be reached by any logged-in user. kubectl and deploy are
    # not exempt; they fall through to the role check below.
    my $path = $c->req->path // '';
    if ($path =~ m{\Aadmin/infrastructure/(?:cluster/status|monitoring/status)(?:/|\z)}) {
        return if $c->session->{username};
    }
    
    my $roles = $c->session->{roles} || [];
    
    if (ref $roles ne 'ARRAY') {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'begin', 
            "Invalid or undefined roles in session");
        $c->stash->{error_msg} = "Session expired or invalid. Please log in again.";
        $c->res->redirect($c->uri_for('/user/login'));
        $c->detach;
    }
    
    unless (grep { $_ eq 'admin' || $_ eq 'developer' } @$roles) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'begin', 
            "Unauthorized access attempt by user: " . ($c->session->{username} || 'Guest'));
        $c->stash->{error_msg} = "Unauthorized access. You do not have permission to view this page.";
        $c->res->redirect($c->uri_for('/'));
        $c->detach;
    }
}

sub index :Path('/admin/infrastructure') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', 
        'Loading infrastructure management dashboard');
    
    my @cluster_status = (
        {
            name => 'comserv-k8s-cluster',
            host => '192.168.1.50',
            kubeconfig_path => '',
            added_at => '2026-02-10T17:05:12',
            added_by => 'System',
            status => 'unknown',
            monitoring_deployed => 0,
            last_checked => DateTime->now->iso8601
        }
    );
    
    $c->stash(
        clusters => \@cluster_status,
        env => $ENV{CATALYST_ENV} || 'development',
        template => 'admin/infrastructure/index.tt'
    );
}

sub cluster_list :Path('/admin/infrastructure/clusters') :Args(0) {
    my ($self, $c) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'cluster_list', 
        'Fetching cluster list');
    
    my $config = $self->_load_infrastructure_config($c);
    
    $c->stash->{json} = {
        success => 1,
        clusters => $config->{clusters} || {}
    };
    $c->forward('View::JSON');
}

sub cluster_add :Path('/admin/infrastructure/cluster/add') :Args(0) {
    my ($self, $c) = @_;
    
    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, error => 'POST required' };
        $c->forward('View::JSON');
        return;
    }
    
    
    
    my $params = $c->req->body_parameters;
    my $cluster_name = $params->{name};
    my $host = $params->{host};
    my $kubeconfig_path = $params->{kubeconfig_path};
    
    unless ($cluster_name && $host) {
        $c->stash->{json} = { success => 0, error => 'Name and host required' };
        $c->forward('View::JSON');
        return;
    }
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'cluster_add', 
        "Adding cluster: $cluster_name at $host");
    
    try {
        my $config = $self->_load_infrastructure_config($c);
        $config->{clusters}{$cluster_name} = {
            host => $host,
            kubeconfig_path => $kubeconfig_path,
            added_at => DateTime->now->iso8601,
            added_by => $c->session->{username}
        };
        
        $self->_save_infrastructure_config($c, $config);
        
        $c->stash->{json} = {
            success => 1,
            message => "Cluster $cluster_name added successfully"
        };
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'cluster_add', 
            "Error adding cluster: $_");
        $c->stash->{json} = { success => 0, error => "Error adding cluster: $_" };
    };
    
    $c->forward('View::JSON');
}

sub deploy_monitoring :Path('/admin/infrastructure/deploy/monitoring') :Args(1) {
    my ($self, $c, $cluster_name) = @_;
    
    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, error => 'POST required' };
        $c->forward('View::JSON');
        return;
    }
    
    
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'deploy_monitoring', 
        "Deploying monitoring stack to cluster: $cluster_name");
    
    try {
        my $config = $self->_load_infrastructure_config($c);
        my $cluster = $config->{clusters}{$cluster_name};
        
        unless ($cluster) {
            $c->stash->{json} = { success => 0, error => "Cluster $cluster_name not found" };
            $c->forward('View::JSON');
            return;
        }
        
        my $result = $self->_deploy_monitoring_stack($c, $cluster_name, $cluster);
        
        if ($result->{success}) {
            $cluster->{monitoring_deployed_at} = DateTime->now->iso8601;
            $cluster->{monitoring_deployed_by} = $c->session->{username};
            $self->_save_infrastructure_config($c, $config);
        }
        
        $c->stash->{json} = $result;
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'deploy_monitoring', 
            "Error deploying monitoring: $_");
        $c->stash->{json} = { success => 0, error => "Error deploying monitoring: $_" };
    };
    
    $c->forward('View::JSON');
}

sub cluster_status :Path('/admin/infrastructure/cluster/status') :Args(1) {
    my ($self, $c, $cluster_name) = @_;
    
    my $config = $self->_load_infrastructure_config($c);
    my $cluster = $config->{clusters}{$cluster_name};
    
    unless ($cluster) {
        $c->stash->{json} = { success => 0, error => 'Cluster not found' };
        $c->forward('View::JSON');
        return;
    }
    
    my $status = $self->_check_cluster_status($c, $cluster);
    
    $c->stash->{json} = {
        success => 1,
        cluster => $cluster_name,
        connected => $status->{connected},
        message => $status->{message},
        monitoring_deployed => $status->{monitoring_deployed}
    };
    $c->forward('View::JSON');
}

sub monitoring_status :Path('/admin/infrastructure/monitoring/status') :Args(1) {
    my ($self, $c, $cluster_name) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'monitoring_status', 
        "Checking monitoring status for cluster: $cluster_name");
    
    try {
        my $config = $self->_load_infrastructure_config($c);
        my $cluster = $config->{clusters}{$cluster_name};
        
        unless ($cluster) {
            $c->stash->{json} = { success => 0, error => "Cluster $cluster_name not found" };
            $c->forward('View::JSON');
            return;
        }
        
        my $status = $self->_check_monitoring_status($c, $cluster);
        
        $c->stash->{json} = {
            success => 1,
            cluster => $cluster_name,
            %$status
        };
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'monitoring_status', 
            "Error checking monitoring status: $_");
        $c->stash->{json} = { success => 0, error => "Error checking status: $_" };
    };
    
    $c->forward('View::JSON');
}

sub exec_kubectl :Path('/admin/infrastructure/kubectl') :Args(0) {
    my ($self, $c) = @_;
    
    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, error => 'POST required' };
        $c->forward('View::JSON');
        return;
    }
    
    
    
    my $params = $c->req->body_parameters;
    my $cluster_name = $params->{cluster};
    my $command = $params->{command};
    
    unless ($cluster_name && $command) {
        $c->stash->{json} = { success => 0, error => 'Cluster and command required' };
        $c->forward('View::JSON');
        return;
    }
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'exec_kubectl', 
        "Executing kubectl command on cluster $cluster_name: $command");
    
    try {
        my $config = $self->_load_infrastructure_config($c);
        my $cluster = $config->{clusters}{$cluster_name};
        
        unless ($cluster) {
            $c->stash->{json} = { success => 0, error => "Cluster $cluster_name not found" };
            $c->forward('View::JSON');
            return;
        }
        
        my $result = $self->_run_kubectl($c, $cluster, $command);
        
        $c->stash->{json} = {
            success => $result->{exit_code} == 0 ? 1 : 0,
            output => $result->{stdout},
            error => $result->{stderr},
            exit_code => $result->{exit_code}
        };
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'exec_kubectl', 
            "Error executing kubectl: $_");
        $c->stash->{json} = { success => 0, error => "Error executing kubectl: $_" };
    };
    
    $c->forward('View::JSON');
}

sub _load_infrastructure_config {
    my ($self, $c) = @_;
    
    my $config_file = $c->path_to('config', 'infrastructure', 'clusters.json');
    
    if (-e $config_file) {
        try {
            my $json = read_file($config_file, { binmode => ':utf8' });
            return decode_json($json);
        } catch {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_load_infrastructure_config', 
                "Error loading config: $_");
        };
    }
    
    return { clusters => {} };
}

sub _save_infrastructure_config {
    my ($self, $c, $config) = @_;
    
    my $config_dir = $c->path_to('config', 'infrastructure');
    make_path($config_dir) unless -d $config_dir;
    
    my $config_file = $c->path_to('config', 'infrastructure', 'clusters.json');
    my $json = encode_json($config);
    write_file($config_file, { binmode => ':utf8' }, $json);
    
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, '_save_infrastructure_config', 
        "Config saved to $config_file");
}

sub _run_kubectl {
    my ($self, $c, $cluster, $command) = @_;
    
    my $kubeconfig = $cluster->{kubeconfig_path} || $ENV{HOME} . '/.kube/config';
    
    my @cmd = ('kubectl');
    push @cmd, '--kubeconfig', $kubeconfig if $kubeconfig;
    push @cmd, split(/\s+/, $command);
    
    $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, '_run_kubectl', 
        "Running: " . join(' ', @cmd));
    
    my ($stdout, $stderr);
    run3 \@cmd, \undef, \$stdout, \$stderr;
    my $exit_code = $? >> 8;
    
    return {
        stdout => $stdout || '',
        stderr => $stderr || '',
        exit_code => $exit_code
    };
}

sub _check_cluster_status {
    my ($self, $c, $cluster) = @_;
    
    my $result = $self->_run_kubectl($c, $cluster, 'cluster-info');
    
    return {
        connected => $result->{exit_code} == 0,
        message => $result->{exit_code} == 0 ? 'Connected' : 'Connection failed',
        monitoring_deployed => $self->_check_monitoring_deployed($c, $cluster)
    };
}

sub _check_monitoring_deployed {
    my ($self, $c, $cluster) = @_;
    
    my $result = $self->_run_kubectl($c, $cluster, 'get namespace monitoring');
    
    return $result->{exit_code} == 0;
}

sub _check_monitoring_status {
    my ($self, $c, $cluster) = @_;
    
    my $pods = $self->_run_kubectl($c, $cluster, 'get pods -n monitoring -o json');
    
    if ($pods->{exit_code} == 0) {
        try {
            my $data = decode_json($pods->{stdout});
            my @items = @{$data->{items} || []};
            
            my $total = scalar @items;
            my $running = grep { $_->{status}{phase} eq 'Running' } @items;
            
            return {
                deployed => 1,
                total_pods => $total,
                running_pods => $running,
                health => $running == $total ? 'healthy' : 'degraded',
                pods => \@items
            };
        } catch {
            return { deployed => 0, error => "Error parsing pod data: $_" };
        };
    }
    
    return { deployed => 0, message => 'Monitoring namespace not found' };
}

sub _deploy_monitoring_stack {
    my ($self, $c, $cluster_name, $cluster) = @_;
    
    my $monitoring_dir = $c->path_to('infrastructure', 'k8s-monitoring');
    
    unless (-d $monitoring_dir) {
        return {
            success => 0,
            error => "Monitoring deployment files not found at $monitoring_dir"
        };
    }
    
    my @steps;
    
    push @steps, {
        name => 'Add Helm repository',
        command => 'repo add prometheus-community https://prometheus-community.github.io/helm-charts',
        helm => 1
    };
    
    push @steps, {
        name => 'Update Helm repositories',
        command => 'repo update',
        helm => 1
    };
    
    push @steps, {
        name => 'Create monitoring namespace',
        command => 'create namespace monitoring',
        ignore_error => 1
    };
    
    push @steps, {
        name => 'Install Prometheus stack',
        command => "install kube-prometheus-stack prometheus-community/kube-prometheus-stack --namespace monitoring --values $monitoring_dir/prometheus-stack-values.yaml --timeout 10m",
        helm => 1,
        timeout => 600
    };
    
    push @steps, {
        name => 'Deploy Kubernetes Dashboard',
        command => "apply -f $monitoring_dir/kubernetes-dashboard.yaml"
    };
    
    my @results;
    foreach my $step (@steps) {
        my $cmd = $step->{helm} ? 'helm' : 'kubectl';
        my $result;
        
        if ($step->{helm}) {
            my @cmd_array = ('helm', split(/\s+/, $step->{command}));
            my ($stdout, $stderr);
            run3 \@cmd_array, \undef, \$stdout, \$stderr;
            my $exit_code = $? >> 8;
            $result = {
                stdout => $stdout,
                stderr => $stderr,
                exit_code => $exit_code
            };
        } else {
            $result = $self->_run_kubectl($c, $cluster, $step->{command});
        }
        
        push @results, {
            step => $step->{name},
            success => $result->{exit_code} == 0 || $step->{ignore_error},
            output => $result->{stdout},
            error => $result->{stderr}
        };
        
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, '_deploy_monitoring_stack', 
            "Step '$step->{name}': " . ($result->{exit_code} == 0 ? 'SUCCESS' : 'FAILED'));
        
        last if $result->{exit_code} != 0 && !$step->{ignore_error};
    }
    
    my $all_success = !grep { !$_->{success} } @results;
    
    return {
        success => $all_success,
        message => $all_success ? 'Monitoring stack deployed successfully' : 'Deployment encountered errors',
        steps => \@results
    };
}

sub opnsense_index :Path('/admin/infrastructure/opnsense') :Args(0) {
    my ($self, $c) = @_;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'opnsense_index',
        'Loading OPNsense gateway management page');

    my $config = $self->_load_opnsense_config($c);
    my ($status, $error);

    my $api;
    if ($config->{host} && $config->{key} && $config->{secret}) {
        $api = Comserv::Util::Opnsense->new($config);
        if ($api) {
            $status = $api->fetch_status;
            if ($status && ref $status eq 'HASH') {
                my $hap = $api->fetch_haproxy_status;
                $status->{haproxy} = $hap if $hap;
            }
        } else {
            $error = 'Could not initialize OPNsense API client.';
        }
    } else {
        $error = 'OPNsense not configured. Please set host, key, and secret below.';
    }

    my $gateway_plan = Comserv::Util::GatewayOrchestrator->merged_plan($c, $status);
    my $gateway_audit = Comserv::Util::GatewayOrchestrator->audit($c, $status, $gateway_plan);

    # Never hand the key or secret to the template (todo #2856): the form
    # shows whether they are stored and encrypted, and blank keeps them.
    my %public_cfg = map { ($_ => $config->{$_}) } grep { exists $config->{$_} } qw(host port verify_ssl);
    my $secret_status = try { Comserv::Util::Opnsense::secret_status($c) } catch { {} };
    my $legacy_status = try { Comserv::Util::OpnsenseLegacyFile::status($c) } catch { {} };

    $c->stash(
        opnsense_config => \%public_cfg,
        opnsense_secret_status => $secret_status,
        opnsense_legacy_file   => $legacy_status,
        opnsense_csrf   => $self->_opn_csrf_token($c),
        opnsense_is_admin => $self->_opn_is_admin($c),
        opnsense_status => $status,
        opnsense_error  => $error,
        dev_access      => $self->_dev_zerotier_access_hints($c),
        gateway_plan    => $gateway_plan,
        gateway_audit   => $gateway_audit,
        gateway_doc_links => Comserv::Util::GatewayPlan->doc_links($c),
        dev_hosts_snippet => Comserv::Util::GatewayOrchestrator->hosts_file_snippet($gateway_plan),
        policy_csrf     => $self->_policy_csrf_token($c),
        template        => 'admin/infrastructure/opnsense.tt',
    );
}

sub opnsense_save_config :Path('/admin/infrastructure/opnsense/save') :Args(0) {
    my ($self, $c) = @_;
    # Same CSRF + POST + admin-only check as import / rotate / delete (todo #2934).
    return unless $self->_opn_key_post_ok($c);

    my $params  = $c->req->body_parameters;
    my $config  = {
        host    => $params->{host}   || '',
        port    => int($params->{port}) || 8443,
        key     => $params->{key}    || '',
        secret  => $params->{secret} || '',
        verify_ssl => ($params->{verify_ssl} ? 1 : 0),
    };

    # Blank key/secret keep the stored values. That must not follow a host
    # change, or the stored key would be sent to the new host on the next use.
    my $current = $self->_load_opnsense_config($c);
    if (Comserv::Util::Opnsense::host_change_needs_reentry($current, $config)) {
        $c->flash->{error_msg} = 'The host was changed. Paste the API key and secret again so the stored key is not sent to the new host. Nothing was saved.';
        $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
        return;
    }

    if ($self->_save_opnsense_config($c, $config)) {
        $c->flash->{success_msg} = 'OPNsense configuration saved. The API key and secret are stored encrypted.';
    } else {
        $c->flash->{error_msg} = 'OPNsense configuration was NOT saved (database or encryption error). See the application log.';
    }
    $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
}

sub opnsense_status :Path('/admin/infrastructure/opnsense/status') :Args(0) {
    my ($self, $c) = @_;

    my $config = $self->_load_opnsense_config($c);
    my $api = Comserv::Util::Opnsense->new($config);
    unless ($api && $api->configured) {
        $c->stash->{json} = { success => 0, error => 'OPNsense not configured' };
        $c->forward('View::JSON');
        return;
    }
    $c->stash->{json} = { success => 1, %{ $api->fetch_status } };
    $c->forward('View::JSON');
}

sub opnsense_action :Path('/admin/infrastructure/opnsense/action') :Args(0) {
    my ($self, $c) = @_;

    unless ($c->req->method eq 'POST') {
        $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
        return;
    }

    my $config = $self->_load_opnsense_config($c);
    my $api = Comserv::Util::Opnsense->new($config);
    unless ($api && $api->configured) {
        $c->flash->{error_msg} = 'OPNsense API not configured.';
        $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
        return;
    }

    my $action = $c->req->parameters->{action} || '';
    my $p = $c->req->parameters;
    if ($action eq 'policy_route_host' || $action eq 'disable_policy_route') {
        unless ($self->_policy_route_admin($c)) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'opnsense_action',
                'policy route refused: admin session required');
            $c->flash->{error_msg} = 'admin session required';
            $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
            return;
        }
        my $tok = $p->{csrf_token};
        $tok = $c->req->header('X-CSRF-Token') if !defined $tok || $tok eq '';
        unless ($self->_policy_csrf_ok($c, $tok)) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'opnsense_action',
                'policy route refused: missing or bad CSRF token');
            $c->flash->{error_msg} = 'Policy route refused. Reload the page and submit again.';
            $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
            return;
        }
    }
    my $result;

    if ($action eq 'apply_nat') {
        $result = $api->apply_nat;
    } elsif ($action eq 'apply_filter') {
        $result = $api->apply_filter;
    } elsif ($action eq 'reconfigure_unbound') {
        $result = $api->reconfigure_unbound;
    } elsif ($action eq 'add_nat') {
        $result = $api->add_port_forward({
            interface      => $p->{interface},
            protocol       => $p->{protocol},
            external_port  => $p->{external_port},
            local_port     => $p->{local_port},
            target_ip      => $p->{target_ip},
            destination    => $p->{destination},
            description    => $p->{description},
        });
        if ($result->{success}) {
            $api->apply_nat;
            $c->flash->{success_msg} = 'NAT port forward added and applied.';
        }
    } elsif ($action eq 'add_dns') {
        $result = $api->add_host_override({
            hostname    => $p->{hostname},
            domain      => $p->{domain},
            ip          => $p->{ip},
            description => $p->{description},
        });
        if ($result->{success}) {
            $api->reconfigure_unbound;
            $c->flash->{success_msg} = 'DNS host override added and Unbound reconfigured.';
        }
    } elsif ($action eq 'toggle_nat') {
        $result = $api->set_nat_rule_enabled($p->{uuid}, $p->{enabled});
        if ($result->{success}) {
            $api->apply_nat;
            $c->flash->{success_msg} = 'NAT rule updated.';
        }
    } elsif ($action eq 'fix_dev_gateway') {
        my $tgt = Comserv::Util::GatewayOrchestrator->targets;
        $result = $api->ensure_dev_csc_gateway({
            gateway_ip   => $tgt->{gateway_lan},
            backend_ip   => $tgt->{dev_workstation_lan},
            backend_port => $tgt->{dev_port},
            domain       => $p->{domain} || 'computersystemconsulting.ca',
        });
        if ($result->{success}) {
            my $msg = 'dev.csc gateway ready: Unbound → ' . $tgt->{gateway_lan}
                    . ', HAProxy :80 → ' . $tgt->{dev_workstation_lan} . ':' . $tgt->{dev_port} . '.';
            $msg .= ' ' . ($result->{note} // '') if $result->{note};
            $c->flash->{success_msg} = $msg;
        }
    } elsif ($action eq 'fix_all_dev_to_workstation') {
        $result = Comserv::Util::GatewayOrchestrator->apply_all_dev_to_workstation($c);
        if ( $result->{success} ) {
            my $msg = 'All dev.* → workstation: Unbound, HAProxy, and Cloudflare updated.';
            $msg .= ' See gateway dashboard for /etc/hosts snippet.';
            $c->flash->{success_msg} = $msg;
            if ( $result->{hosts_snippet} ) {
                $c->flash->{dev_hosts_snippet} = $result->{hosts_snippet};
            }
        }
    } elsif ($action eq 'reorder_gateway_plan') {
        my $raw = $p->{rule_order} || '';
        my @ids = grep { length $_ } split /\s*,\s*/, $raw;
        $result = Comserv::Util::GatewayPlan->save_policy_rules_order(\@ids);
        if ($result->{success}) {
            $c->flash->{success_msg} = 'Gateway plan rule order saved (dev rules first, wildcard last).';
        }
    } elsif ($action eq 'policy_route_host' || $action eq 'disable_policy_route') {
        my $opts = {
            ip          => $self->_text_param($p->{ip}) || '192.168.1.16',
            gateway     => $self->_text_param($p->{gateway}) || 'GW_CABLE',
            alias       => $self->_text_param($p->{alias}) || 'NEXTCLOUD_VM',
            description => $self->_text_param($p->{description}) || 'nextcloud VM 100 via cable modem',
            interface   => $self->_text_param($p->{interface}) || 'lan',
        };
        $result = $action eq 'disable_policy_route'
            ? $api->disable_policy_route($opts)
            : $api->ensure_policy_route($opts);
        if ($result->{success}) {
            $c->flash->{success_msg} = $action eq 'disable_policy_route'
                ? 'Disabled the policy route. System default gateway was not changed.'
                : "Policy route $opts->{ip} via $opts->{gateway} is above the default LAN allow. System default gateway was not changed.";
        }
        $self->logging->log_with_details($c, $result->{success} ? 'info' : 'error', __FILE__, __LINE__,
            'opnsense_action', "$action ip=$opts->{ip} gw=$opts->{gateway} ok=" . ($result->{success} // 0)
            . ' err=' . ($result->{error} // ''));
    } elsif ($action eq 'fix_dev_unbound') {
        my $domain_part = $p->{domain} || 'computersystemconsulting.ca';
        my $tgt = Comserv::Util::GatewayOrchestrator->targets;
        if ($domain_part eq 'computersystemconsulting.ca') {
            $result = $api->ensure_dev_csc_gateway({
                gateway_ip   => $tgt->{gateway_lan},
                backend_ip   => $tgt->{dev_workstation_lan},
                backend_port => $tgt->{dev_port},
                domain       => $domain_part,
            });
            if ($result->{success}) {
                $c->flash->{success_msg} = 'dev.csc uses gateway HAProxy (Unbound → '
                    . $tgt->{gateway_lan} . ', backend :' . $tgt->{dev_port} . ').';
            }
        } else {
            my $status = $api->fetch_status;
            my @rows = ref $status->{dns_hosts} eq 'HASH'
                ? @{ $status->{dns_hosts}{rows} || [] } : ();
            my ($existing) = grep {
                ($_->{hostname} // '') eq 'dev' && ($_->{domain} // '') eq $domain_part
            } @rows;
            if ($existing && ($existing->{server} // '') eq $tgt->{dev_workstation_lan}) {
                $result = { success => 1 };
                $c->flash->{success_msg} = "dev.$domain_part already points to $tgt->{dev_workstation_lan} in Unbound (no change).";
            } else {
                $result = $api->add_host_override({
                    hostname    => 'dev',
                    domain      => $domain_part,
                    ip          => $tgt->{dev_workstation_lan},
                    description => 'Comserv gateway audit fix (dev → workstation)',
                });
                if ($result->{success}) {
                    $api->reconfigure_unbound;
                    $c->flash->{success_msg} = "Added dev.$domain_part → $tgt->{dev_workstation_lan} in Unbound (LAN DNS only).";
                }
            }
        }
    } else {
        $c->flash->{error_msg} = "Unknown action: $action";
        $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
        return;
    }

    if ($result && $result->{success}) {
        $c->flash->{success_msg} //= "OPNsense action '$action' completed.";
    } else {
        $c->flash->{error_msg} = $result->{error} || "OPNsense action '$action' failed.";
    }
    $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
}

sub _dev_zerotier_access_hints {
    my ($self, $c) = @_;
    my $tgt = Comserv::Util::GatewayOrchestrator->targets;
    my $dev_port = $tgt->{dev_port};
    my $zero_host = 'zero.computersystemconsulting.ca';
    my $cf_zone   = 'computersystemconsulting.ca';
    my $dns_zone_url = $c->uri_for('/admin/dns/zone/' . $cf_zone);
    my $dns_zero_url = $dns_zone_url . '?host=' . $zero_host;
    return {
        prod_zero_host    => $zero_host,
        prod_zero_ip      => '172.30.50.206',
        prod_port         => $tgt->{prod_port},
        dev_zt_ip         => $tgt->{dev_workstation_zt},
        dev_hostname      => 'workstation.zero',
        dev_port          => $dev_port,
        dev_url           => "http://workstation.zero:$dev_port/ai/editing_widget_popup",
        cf_zone           => $cf_zone,
        dns_dashboard_url => $c->uri_for('/admin/dns'),
        dns_zone_url      => $dns_zone_url,
        dns_zero_edit_url => $dns_zero_url,
        note              => 'Public DNS for zero.computersystemconsulting.ca is managed in Comserv Application DNS (Cloudflare). '
                           . "It currently points at production1 (:$tgt->{prod_port}). For dev Starman :$dev_port use workstation.zero or $tgt->{dev_workstation_zt}, "
                           . 'or change the Cloudflare A record to the workstation ZeroTier IP.',
    };
}

sub _policy_route_admin {
    my ($self, $c) = @_;
    return 0 unless $c && $c->session->{username};
    my $roles = $c->session->{roles} || [];
    $roles = [split(/\s*,\s*/, $roles)] unless ref $roles eq 'ARRAY';
    return (grep { defined $_ && $_ =~ /^admin$/i } @$roles) ? 1 : 0;
}

sub _policy_csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{opnsense_policy_csrf};
    unless (defined $t && !ref $t && length $t) {
        my $rand = '';
        my $n = 0;
        if (open my $fh, '<:raw', '/dev/urandom') {
            $n = read $fh, $rand, 32;
            close $fh;
        }
        unless (defined $n && $n == 32 && length $rand == 32) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_policy_csrf_token',
                'CSRF token not issued: /dev/urandom did not return 32 bytes');
            return '';
        }
        $t = sha256_hex($rand);
        $c->session->{opnsense_policy_csrf} = $t;
    }
    return $t;
}

sub _policy_csrf_ok {
    my ($self, $c, $got) = @_;
    my $want = $c->session->{opnsense_policy_csrf} // '';
    return 0 if !defined $got || ref $got;
    return 0 unless length $want && length $got && length($got) == length($want);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

sub _text_param {
    my ($self, $v) = @_;
    return '' if !defined $v || ref $v;
    $v =~ s/^\s+|\s+$//g;
    return $v;
}

sub opnsense_policy_route :Path('/admin/infrastructure/opnsense/policy_route') :Args(0) {
    my ($self, $c) = @_;
    unless ($self->_policy_route_admin($c)) {
        $c->res->status(403);
        $c->stash->{json} = { success => 0, error => 'admin session required' };
        $c->forward('View::JSON');
        return;
    }
    unless ($c->req->method eq 'POST') {
        $c->res->status(405);
        $c->stash->{json} = { success => 0, error => 'POST required' };
        $c->forward('View::JSON');
        return;
    }
    my $body;
    eval {
        my $fh = $c->req->body;
        my $raw = '';
        if ($fh) {
            local $/;
            $raw = <$fh> // '';
        }
        if (length $raw) {
            $body = decode_json($raw);
        } else {
            my $p = $c->req->params;
            $body = ref $p eq 'HASH' ? { %$p } : {};
        }
    };
    if ($@ || ref $body ne 'HASH') {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'opnsense_policy_route',
            'invalid JSON body');
        $c->res->status(400);
        $c->stash->{json} = { success => 0, error => 'invalid JSON' };
        $c->forward('View::JSON');
        return;
    }
    my $tok = $body->{csrf_token};
    $tok = $c->req->header('X-CSRF-Token') if !defined $tok || ref $tok || $tok eq '';
    unless ($self->_policy_csrf_ok($c, $tok)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'opnsense_policy_route',
            'refused: missing or bad CSRF token');
        $c->res->status(403);
        $c->stash->{json} = { success => 0, error => 'CSRF token required' };
        $c->forward('View::JSON');
        return;
    }
    my $config = $self->_load_opnsense_config($c);
    my $api = Comserv::Util::Opnsense->new($config);
    unless ($api && $api->configured) {
        $c->stash->{json} = { success => 0, error => 'OPNsense not configured' };
        $c->forward('View::JSON');
        return;
    }
    my $opts = {
        ip          => $self->_text_param($body->{ip}) || '192.168.1.16',
        gateway     => $self->_text_param($body->{gateway}) || 'GW_CABLE',
        alias       => $self->_text_param($body->{alias}) || 'NEXTCLOUD_VM',
        description => $self->_text_param($body->{description}) || 'nextcloud VM 100 via cable modem',
        interface   => $self->_text_param($body->{interface}) || 'lan',
    };
    my $undo = $body->{undo} ? 1 : 0;
    my $result = $undo ? $api->disable_policy_route($opts) : $api->ensure_policy_route($opts);
    $self->logging->log_with_details($c, ($result->{success} ? 'info' : 'error'), __FILE__, __LINE__,
        'opnsense_policy_route', ($undo ? 'disable' : 'ensure')
        . " ip=$opts->{ip} gw=$opts->{gateway} ok=" . ($result->{success} // 0)
        . ' err=' . ($result->{error} // ''));
    $c->stash->{json} = $result;
    $c->forward('View::JSON');
}

sub _load_opnsense_config {
    my ($self, $c) = @_;
    # Config comes from the app_secrets table (model DBEncy), never from the
    # repo tree or ~/.comserv/secrets (todo #2856).
    my $cfg = try { Comserv::Util::Opnsense::load_config($c) } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_load_opnsense_config',
            "Failed to load OPNsense config: $_");
        {};
    };
    return $cfg || {};
}

sub _save_opnsense_config {
    my ($self, $c, $config) = @_;
    # Upsert into app_secrets (model DBEncy). Never write config/infrastructure/
    # in the repo (how the key got committed, todo #2856) or ~/.comserv/secrets.
    # Blank key/secret fields keep the stored values.
    my $who = ($c->can('session') && $c->session->{username}) || 'admin';
    return try {
        Comserv::Util::Opnsense::save_config($c, $config, $who);
        1;
    } catch {
        # Message only: DBI errors can echo bound values.
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_save_opnsense_config',
            'Failed to save OPNsense config to app_secrets');
        0;
    };
}

# --- Key management (todo #2856): import leftover file, rotate, delete file.
# Admin role + CSRF token; each step is its own explicit POST.
sub _opn_is_admin {
    my ($self, $c) = @_;
    my $roles = $c->session->{roles} || [];
    $roles = [ $roles ] unless ref $roles eq 'ARRAY';
    return (grep { defined $_ && $_ eq 'admin' } @$roles) ? 1 : 0;
}

sub _opn_csrf_token {
    my ($self, $c) = @_;
    my $t = $c->session->{opnsense_key_csrf};
    unless ($t) {
        my $rand = '';
        if (open(my $fh, '<:raw', '/dev/urandom')) { read($fh, $rand, 32); close $fh }
        $t = sha256_hex($rand . time . $$ . rand());
        $c->session->{opnsense_key_csrf} = $t;
    }
    return $t;
}

sub _opn_key_post_ok {
    my ($self, $c) = @_;
    my $err;
    if ($c->req->method ne 'POST') {
        $err = 'Use the buttons on the OPNsense page.';
    } elsif (!$self->_opn_is_admin($c)) {
        $err = 'Only an admin can change the OPNsense API key.';
    } else {
        my $want = $c->session->{opnsense_key_csrf};
        my $got  = $c->req->body_parameters->{csrf};
        my $same = (defined $want && length $want && defined $got && length($got) == length($want)) ? 1 : 0;
        if ($same) {
            my $diff = 0;
            $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
            $same = $diff == 0 ? 1 : 0;
        }
        $err = 'Invalid or missing form token. Reload the page and try again.' unless $same;
    }
    return 1 unless $err;
    $c->flash->{error_msg} = $err;
    $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
    return 0;
}

sub _opn_audit {
    my ($self, $c, $what) = @_;
    my $who = $c->session->{username} || 'unknown';
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'opnsense_key', "$what (by $who)");
}

sub opnsense_import_legacy :Path('/admin/infrastructure/opnsense/import_legacy') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_opn_key_post_ok($c);
    my $who = $c->session->{username} || 'admin';
    my $r = try { Comserv::Util::OpnsenseLegacyFile::import_to_db($c, $who) }
            catch { +{ ok => 0, error => 'Import failed.' } };
    $self->_opn_audit($c, 'Import leftover OPNsense file into app_secrets: ' . ($r->{ok} ? 'ok' : 'failed'));
    if ($r->{ok}) {
        $c->flash->{success_msg} = 'Imported the leftover file into the database, encrypted. Next: rotate the key (the old one was public on GitHub). The file was not deleted.';
    } else {
        $c->flash->{error_msg} = $r->{error};
    }
    $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
}

sub opnsense_rotate_key :Path('/admin/infrastructure/opnsense/rotate_key') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_opn_key_post_ok($c);
    my $config = $self->_load_opnsense_config($c);
    my $api = Comserv::Util::Opnsense->new($config);
    unless ($api && $api->configured) {
        $c->flash->{error_msg} = 'No OPNsense key in the database yet. Import or save one first.';
        $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
        return;
    }
    my $who = $c->session->{username} || 'admin';
    my $r = try {
        $api->rotate_api_key(save => sub {
            my ($new) = @_;
            Comserv::Util::Opnsense::save_config($c, { key => $new->{key}, secret => $new->{secret} }, $who);
            my $back = Comserv::Util::Opnsense::load_config($c);
            die "saved key did not read back\n"
                unless ($back->{key} // '') eq $new->{key} && ($back->{secret} // '') eq $new->{secret};
            die "saved key is not encrypted\n"
                unless Comserv::Util::Opnsense::secret_status($c)->{all_encrypted};
        });
    } catch {
        +{ ok => 0, stage => 'error', error => 'Rotation stopped with an internal error. Check that the old key still works.' };
    };
    $self->_opn_audit($c, 'Rotate OPNsense API key: ' . ($r->{ok} ? 'ok' : 'failed at ' . ($r->{stage} || '?'))
        . ($r->{ok} ? ', old key ' . ($r->{old_deleted} ? 'deleted' : 'NOT deleted') : ''));
    if ($r->{ok}) {
        $c->flash->{success_msg} = $r->{message};
    } else {
        $c->flash->{error_msg} = $r->{error};
    }
    $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
}

sub opnsense_delete_legacy :Path('/admin/infrastructure/opnsense/delete_legacy') :Args(0) {
    my ($self, $c) = @_;
    return unless $self->_opn_key_post_ok($c);
    my $r = try { Comserv::Util::OpnsenseLegacyFile::delete_file($c) }
            catch { +{ ok => 0, error => 'Delete failed.' } };
    $self->_opn_audit($c, 'Delete leftover OPNsense file: ' . ($r->{ok} ? 'deleted' : 'refused'));
    if ($r->{ok}) {
        $c->flash->{success_msg} = 'Deleted the leftover opnsense.json file on this server. Nothing else in the secrets folder was touched.';
    } else {
        $c->flash->{error_msg} = $r->{error};
    }
    $c->response->redirect($c->uri_for('/admin/infrastructure/opnsense'));
}

__PACKAGE__->meta->make_immutable;

1;
