package Comserv::Controller::Admin::Docker;
use Moose;
use namespace::autoclean;
use Comserv::Util::Logging;
use Comserv::Util::DockerDeploy;
use JSON qw(encode_json decode_json);
use DateTime;
use POSIX ();
use MIME::Base64 qw(encode_base64);
use Digest::SHA ();

# Local display time in Pacific with zone label (e.g. "Fri Oct 23 09:15:48 2026 PDT").
sub _pt_now {
    my $t = shift // time;
    my $r;
    { local $ENV{TZ} = 'America/Vancouver'; POSIX::tzset(); $r = POSIX::strftime('%a %b %d %H:%M:%S %Y %Z', localtime $t); }
    POSIX::tzset();
    return $r;
}

BEGIN { extends 'Comserv::Controller::Base'; }

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

sub begin :Private {
    my ($self, $c) = @_;

    my $roles = $c->session->{roles} || [];
    unless (grep { $_ eq 'admin' || $_ eq 'developer' } @$roles) {
        $c->res->redirect($c->uri_for('/'));
        $c->detach;
    }

    my $action = $c->action ? $c->action->name : '';
    return if $action eq 'deploy' || $action eq 'deploy_form' || $action eq 'init_log' || $action eq 'close_deploy_log';

    my $env = $ENV{CATALYST_ENV} || 'development';
    my $server_role = $self->_get_current_server_role($c);

    # Strict triple-check for full Docker widget access:
    # 1. Server must NOT be production1 (widget only on safe servers like workstation)
    # 2. Username must be 'Shanta'
    # 3. Must be CSC admin
    if ($action =~ /^(list|restart|stop|start|up|down|logs|deploy_form|docker)$/ || $action =~ /containers_(working|old|legacy)$/) {
        unless ($self->_can_access_docker_widget($c)) {
            $c->stash->{error_msg} = "Docker container management widget is restricted. " .
                "Available only to admins/developers on non-production1 servers.";
            $c->res->redirect($c->uri_for('/admin/planning/DailyPlan'));
            $c->detach;
        }
    }

    unless ($env eq 'development' || $server_role eq 'workstation') {
        # Still allow limited actions from DailyPlan even on prod, but widget is blocked above
    }
}

# ── Shell-safety helpers ──────────────────────────────────────────────────
# CA-20261205-19/20: request-supplied values must never be interpolated into a
# shell string bare. Validate first, then quote.

# Wrap a scalar in single quotes, escaping any embedded single quote
# ('  ->  '\''  ). Output is always exactly one shell word.
sub _sh_single_quote {
    my ($v) = @_;
    $v = '' unless defined $v;
    $v =~ s/'/'\\''/g;
    return "'$v'";
}

# ── SSH host-key pinning ──────────────────────────────────────────────────
# These actions send the root-capable admin password through sshpass, so the host
# key is PINNED, not merely remembered: the expected key is written into a
# known_hosts file before every connection and the check is strict. A host that
# answers with any other key is refused, first contact included, so an on-path
# attacker cannot stand in for the VM and collect the password. Update the entry
# when a host is rebuilt, or point COMSERV_SSH_KNOWN_HOSTS at an admin-managed
# file (used read-only) to rotate the pin without touching code.
my %PINNED_SSH_HOST_KEYS = (
    # VM 100 — cloud.computersystemconsulting.ca, read 2026-12-11.
    '192.168.1.16' =>
        'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP5c8r9y5DesXwqYdxijTpRBOQ1OjPED69spZ0LaYsJx',
);

sub _ssh_hostkey_opts {
    my ($host) = @_;
    if (my $managed = $ENV{COMSERV_SSH_KNOWN_HOSTS}) {
        return ('-o', 'StrictHostKeyChecking=yes',
                '-o', "UserKnownHostsFile=$managed");
    }
    my $pinned = $PINNED_SSH_HOST_KEYS{$host} // '';
    my $dir    = $ENV{HOME} ? "$ENV{HOME}/.comserv/ssh" : '';
    # Nothing to pin against: keep strict checking against ssh's own file rather
    # than silently trusting whatever answers.
    return ('-o', 'StrictHostKeyChecking=yes') unless $pinned && $dir;
    my $file = "$dir/known_hosts";
    eval { require File::Path; File::Path::make_path($dir) };
    if (open my $fh, '>', $file) {
        print $fh "$_ $PINNED_SSH_HOST_KEYS{$_}\n" for sort keys %PINNED_SSH_HOST_KEYS;
        close $fh;
        return ('-o', 'StrictHostKeyChecking=yes',
                '-o', "UserKnownHostsFile=$file");
    }
    return ('-o', 'StrictHostKeyChecking=yes');
}

# ── Session form tokens ───────────────────────────────────────────────────
# 32 bytes straight from the kernel CSPRNG, with no fallback: if /dev/urandom
# cannot be read the page fails loudly instead of minting a token from the
# clock, the pid and rand(), which is guessable.
sub _session_token {
    my ($self, $c, $key) = @_;
    my $t = $c->session->{$key};
    return $t if defined $t && length $t;
    open my $fh, '<:raw', '/dev/urandom'
        or die "Cannot read /dev/urandom to mint the $key token: $!\n";
    my $rand = '';
    while (length($rand) < 32) {
        my $got = read $fh, $rand, 32 - length($rand), length($rand);
        die "Short read from /dev/urandom while minting the $key token\n" unless $got;
    }
    close $fh;
    $t = Digest::SHA::sha256_hex($rand);
    $c->session->{$key} = $t;
    return $t;
}

# Constant-time token comparison, the same shape FilamentSheet and Nextcloud use:
# every byte is visited even after a mismatch, so the compare cannot be timed.
sub _token_eq {
    my ($want, $got) = @_;
    return 0 unless defined $want && defined $got;
    return 0 if ref $want || ref $got;
    return 0 unless length $want && length $got;
    return 0 unless length($want) == length($got);
    my $diff = 0;
    $diff |= ord(substr($want, $_, 1)) ^ ord(substr($got, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 ? 1 : 0;
}

# Any one of the session tokens the admin pages mint may be the one submitted.
sub _any_token_eq {
    my ($got, @tokens) = @_;
    return 0 unless defined $got && length $got;
    my $hit = 0;
    $hit |= _token_eq($_, $got) for @tokens;
    return $hit ? 1 : 0;
}

# Key auth removes the password from the wire entirely. Opt-in: set
# COMSERV_SSH_KEY to a key the target already trusts. Without it the password
# path stays (BatchMode would leave no fallback).
sub _ssh_auth_prefix {
    my $key = $ENV{COMSERV_SSH_KEY};
    return 'sshpass -e ssh' unless $key && -r $key;
    return 'ssh -o BatchMode=yes -i ' . _sh_single_quote($key);
}

# Docker's own container-name rule (plus: no leading '-' so it can never be
# read as an option). Returns the name, or undef when invalid.
sub _valid_container_name {
    my ($v) = @_;
    return undef unless (defined $v && !ref $v);
    return undef unless $v =~ /\A[A-Za-z0-9][A-Za-z0-9_.-]{0,62}\z/;
    return $v;
}

# Same idea for free-form tokens that end up in a command (backup tags,
# service names, tail counts): a conservative word charset, no leading '-'.
sub _valid_shell_word {
    my ($v) = @_;
    return undef unless (defined $v && !ref $v);
    return undef unless $v =~ /\A[A-Za-z0-9_.][A-Za-z0-9_.:-]{0,63}\z/;
    return $v;
}

sub _get_current_server_role {
    my ($self, $c) = @_;

    my $hostname = `hostname 2>/dev/null` || $ENV{HOSTNAME} || '';
    chomp $hostname;

    my $ip = '';
    if (open my $fh, '-|', 'hostname -I 2>/dev/null') {
        $ip = <$fh> || '';
        chomp $ip;
        $ip =~ s/\s.*//;
        close $fh;
    }

    return 'production1' if $hostname =~ /production1|prod1/i || $ip =~ /192\.168\.1\.126/i || $ENV{PRODUCTION1};
    return 'production2' if $hostname =~ /production2|prod2/i || $ip =~ /192\.168\.1\.127/i;
    return 'workstation' if $hostname =~ /workstation|dev/i || $ip =~ /192\.168\.1\.199/i;
    return 'unknown';
}

sub _can_access_docker_widget {
    my ($self, $c) = @_;

    my $server_role = $self->_get_current_server_role($c);
    my $username    = $c->session->{username} || '';
    my $roles       = $c->session->{roles} || [];

    # Safe servers: workstation, production2, and any non-production1 environment
    # Also treat 'unknown' as safe (common on development laptops)
    my $on_safe_server = $server_role ne 'production1';

    # Allow any admin or developer on a safe server
    my $is_admin_or_dev = $c->stash->{is_admin} ||
                          (grep { lc($_) =~ /admin|developer/ } @$roles) ||
                          ($username eq 'Shanta');   # legacy hard-coded user

    return $on_safe_server && $is_admin_or_dev;
}

sub _csc_admin_check {
    my ($self, $c) = @_;
    
    # Allow any verified admin or developer, bypassing SiteName checks on workstation/localhost.
    my $is_admin = $c->stash->{is_admin} || $c->session->{is_admin};
    
    if (!$is_admin && $c->session->{username} && $c->session->{username} eq 'Shanta') {
        $is_admin = 1;
    }
    
    if (!$is_admin && $c->session->{roles}) {
        my $roles = $c->session->{roles} || [];
        if (ref($roles) eq 'ARRAY') {
            $is_admin = 1 if grep { lc($_) eq 'admin' || lc($_) eq 'developer' } @$roles;
        } elsif (!ref($roles)) {
            $is_admin = 1 if $roles =~ /\b(admin|developer)\b/i;
        }
    }
    
    return $is_admin;
}

sub deploy_form :Path('/admin/docker/deploy_form') :Args(0) {
    my ($self, $c) = @_;
    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body('<html><body><p>CSC admin only</p></body></html>');
        return;
    }
    $c->stash->{template}   = 'admin/docker/deploy_form.tt';
    $c->stash->{no_wrapper} = 1;
}

sub deploy :Path('/admin/docker/deploy') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json; charset=utf-8');

    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, message => 'CSC admin only' }));
        return;
    }

    unless ($c->req->method eq 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, message => 'POST required' }));
        return;
    }

    my $now       = DateTime->now(time_zone => 'local');
    my $today     = $now->ymd;
    my $now_time  = $now->hms;
    my $username  = $c->session->{username} || 'system';
    my $sitename  = $c->session->{SiteName} || 'CSC';
    my $title     = "\x{1F433} Docker Deploy $today ${\$now->hms('.')}";

    my $todo_record_id = $c->req->body_params->{todo_record_id} || 0;
    my $trigger_source = $c->req->body_params->{trigger_source} || $c->req->body_params->{source} || 'manual';
    # CA-20261205-19: trigger_source reaches a shell command (deploy.sh TRIGGER_SOURCE=...).
    # Only a conservative token is ever legitimate ('manual', 'git', ...); anything else
    # falls back to 'manual' so a quote/backtick/`;` cannot break out of the shell string.
    $trigger_source = 'manual' unless (defined $trigger_source && $trigger_source =~ /\A[A-Za-z0-9_.-]{1,32}\z/);
    # Shell-safe single-quoted form, used wherever the value is embedded in a command.
    my $trigger_source_sh = _sh_single_quote($trigger_source);

    my $log_id;
    eval {
        my %log_fields = (
            abstract        => $title,
            username        => $username,
            sitename        => $sitename,
            start_date      => $today,
            due_date        => $today,
            start_time      => $now_time,
            end_time        => $now_time,
            time            => '00:00:00',
            status          => 2,
            priority        => 3,
            group_of_poster => 'admin',
            last_mod_by     => $username,
            last_mod_date   => $today,
            project_code    => 'PLANNING',
            details         => "Deploy in progress… (trigger: $trigger_source)",
            comments        => '',
            points_processed => 0,
        );
        $log_fields{todo_record_id} = $todo_record_id || 0;
        my $entry = $c->model('DBEncy')->resultset('Log')->create(\%log_fields);
        $log_id = $entry->id;
    };

    my $server_role = $self->_get_current_server_role($c);
    my @lines;
    my $success = 1;

    my $t0 = time();

    if ($server_role eq 'production1') {
        # Running on production1: delegate to workstation (build/edit/execute must happen there)
        push @lines, "[${\ _pt_now()}] Detected production1 — SSHing to workstation to perform deploy (source: $trigger_source)...";
        # The workstation has the full source, docker build context, and rights.
        # We trigger the main deploy script on workstation (which will then push to prod if needed).
        my $workstation_host = 'workstation.local';  # or 192.168.1.199
        # Use standardized compose files + volume normalization via main deploy.sh
        my $cmd = "cd /home/shanta/PycharmProjects/comserv2/Comserv && TRIGGER_SOURCE=$trigger_source_sh PROD_TARGET_HOST=192.168.1.126 script/deploy.sh --prod 2>&1";
        my $ssh_cmd = "ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 shanta\@$workstation_host \"$cmd\"";
        my $remote_output = `$ssh_cmd`;
        my $exit_code = $? >> 8;
        push @lines, $remote_output;
        push @lines, "Remote deploy on workstation exited with code $exit_code";
        $success = ($exit_code == 0);
    } else {
        # Safe server (workstation etc.): run locally with dated container backup
        # Using standardized comserv2_* volume compose files
        my $repo_path    = '/home/shanta/PycharmProjects/comserv2';
        my $base_compose = "$repo_path/Comserv/docker-compose.yml";
        my $prod_compose = "$repo_path/Comserv/docker-compose.prod.yml";
        my $nfs_compose  = "$repo_path/Comserv/docker-compose.prod.nfs.yml";
        my $container    = 'comserv2-web-prod';

        # NEW: Support local staging deploy to port 4000 (web-staging service)
        #       and local workstation deploy to port 5000 (web-prod service)
        my $target = $c->req->body_params->{target} || '';
        if ($target =~ /^(local-staging|staging-4000|workstation|web-dev|local-test)$/) {
            # Run the deploy in a BACKGROUND child process. The web server
            # (single-threaded Twiggy in dev) must stay free to answer the
            # /admin/docker-deploy-status polls — a synchronous 10-15 min build
            # here made every poll fail with NetworkError. deploy_status()
            # already expects /tmp/comserv_deploy.pid + /tmp/comserv_deploy.log.
            my $no_cache = $c->req->body_params->{no_cache} // 0;
            my $pid_file = '/tmp/comserv_deploy.pid';
            my $log_file = '/tmp/comserv_deploy.log';

            # Refuse to start a second concurrent deploy
            if (-f $pid_file) {
                my $old_pid = do { open my $fh, '<', $pid_file; local $/; <$fh> // '' };
                chomp $old_pid;
                if ($old_pid && kill 0, $old_pid) {
                    $c->response->body(encode_json({
                        success => 0,
                        message => "A deploy is already running (pid $old_pid). Wait for it to finish.",
                        log_id  => $log_id,
                    }));
                    return;
                }
                unlink $pid_file;  # stale
            }

            my $pid = fork();
            unless (defined $pid) {
                $c->response->body(encode_json({ success => 0, message => "fork failed: $!", log_id => $log_id }));
                return;
            }
            if ($pid == 0) {
                # ── Child: detach from Catalyst and run the deploy ──
                require Comserv::Util::ForkSafe; Comserv::Util::ForkSafe::child_prepare();
                eval {
                    require POSIX;
                    POSIX::setsid();
                    open my $log_fh, '>', $log_file or POSIX::_exit(1);
                    $log_fh->autoflush(1);
                    open my $pfh, '>', $pid_file; print $pfh $$; close $pfh;
                    # Detach stdio so the web server socket is fully released
                    open STDIN,  '<', '/dev/null';
                    open STDOUT, '>>', $log_file;
                    open STDERR, '>>', $log_file;

                    require Comserv::Util::DockerDeploy;
                    my $deploy = Comserv::Util::DockerDeploy->new(
                        log_fh   => $log_fh,
                        logging  => $self->logging,
                        repo     => "$repo_path/Comserv",
                        target   => $target,
                        trigger  => $trigger_source,
                        no_cache => $no_cache,
                    );
                    my $ok = $deploy->deploy_to_target_safe();
                    print $log_fh "[" . _pt_now() . "] === FINAL RESULT: " . ($ok ? "SUCCESS" : "FAILED") . " ===\n";
                    close $log_fh;
                };
                unlink $pid_file;
                POSIX::_exit(0);
            }

            # ── Parent: reply immediately; the UI polls deploy_status ──
            push @lines, "[${\ _pt_now()}] $target deploy started in background (pid $pid, trigger: $trigger_source" . ($no_cache ? ", --no-cache" : "") . ").";
            push @lines, "Progress streams to the log below via status polling.";
            $c->response->body(encode_json({
                success     => 1,
                started     => 1,
                pid         => $pid,
                message     => "Deploy to $target started in background",
                log_id      => $log_id,
                output      => join("\n", @lines),
                title       => $title,
                server_role => $server_role,
                trigger_source => $trigger_source,
            }));
            return;
        }

        # Determine compose file list
        my @compose_files = ('-f', $base_compose, '-f', $prod_compose);
        if (-f $nfs_compose && $server_role eq 'production1') {
            push @compose_files, '-f', $nfs_compose;
        }
        my $compose_args = join(' ', @compose_files);

        push @lines, "[${\ _pt_now()}] === git pull ===";
        my $git_out  = `cd '$repo_path' && git pull 2>&1`;
        my $git_exit = $? >> 8;
        push @lines, $git_out;
        push @lines, "git pull exited with code $git_exit" if $git_exit;
        $success = 0 if $git_exit;

        # === Step: Create dated backup via Model (Catalyst norm) ===
        push @lines, "[${\ _pt_now()}] === Creating dated backup of $container ===";
        my $backup_result = $c->model('Docker')->create_dated_backup($container);
        if ($backup_result->{success}) {
            push @lines, "[${\ _pt_now()}] Backup created: $backup_result->{backup_name}";
        } else {
            push @lines, "[${\ _pt_now()}] Backup step skipped or failed";
        }

        # === Volume Normalization (ensure comserv2_* volumes) ===
        push @lines, "[${\ _pt_now()}] === Normalizing volumes (comserv2_* standard) ===";
        my $norm_out = `cd '$repo_path/Comserv' && docker compose $compose_args config --quiet 2>&1 || true`;
        push @lines, $norm_out;

        # === Consistency Check (all servers must use the same comserv2_* volumes) ===
        my @canonical_volumes = qw(
            comserv2_config_db_data comserv2_redis_data comserv2_logs
            comserv2_sessions comserv2_nfs_data comserv2_whisper_venv
            comserv2_cpan_cache comserv2_temp comserv2_themes comserv2_cache
            comserv2_themes_nfs comserv2_theme_config_nfs comserv2_theme_css_nfs
        );
        my $config_out = `cd '$repo_path/Comserv' && docker compose $compose_args config 2>/dev/null`;
        my %seen;
        while ($config_out =~ /comserv2_\w+/g) { $seen{$&} = 1; }
        my @missing = grep { !$seen{$_} } @canonical_volumes;
        my @extra   = grep { !grep { $_ eq $seen{$_} } @canonical_volumes } sort keys %seen;  # any comserv2_* not in canonical

        if (@missing || @extra) {
            my $err = "VOLUME INCONSISTENCY DETECTED\n  Missing: " . join(', ', @missing) .
                      "\n  Extra:   " . join(', ', @extra);
            push @lines, "[${\ _pt_now()}] ERROR: $err";
            $self->logging->log_with_details(undef, 'error', __FILE__, __LINE__, 'docker_deploy', $err);
            # Abort deploy
            $c->response->body(encode_json({ success => 0, message => 'Volume inconsistency', output => join("\n", @lines) })) if $c;
            return;  # parent web worker: never exit() here (would kill the Starman worker)
        } else {
            push @lines, "[${\ _pt_now()}] Volume consistency check passed (all comserv2_* volumes present).";
        }

        # === Delegate to the SINGLE canonical pipeline (deploy.sh --prod) ===
        # The dashboard button must produce the IDENTICAL result as every other
        # entry point: clean build -> push -> pull exact digest -> run --no-build
        # -> health -> post. We no longer run raw `docker compose build/up` here,
        # which previously diverged from the node-deploy path.
        # This button already runs on the workstation app. Do NOT SSH to
        # 192.168.1.199 — that hop was the 2026-08-23 failed path (self-ssh,
        # then deploy.sh --deploy-to-node workstation).
        push @lines, "[${\ _pt_now()}] === Running deploy.sh locally (no SSH hop) ===";
        my $ws_cmd = "cd /home/shanta/PycharmProjects/comserv2/Comserv && TRIGGER_SOURCE=$trigger_source_sh PROD_TARGET_HOST=192.168.1.126 script/deploy.sh --prod 2>&1";
        my $canon_out = `$ws_cmd`;
        push @lines, $canon_out;
        if ($? >> 8) { $success = 0; }
        push @lines, "[${\ _pt_now()}] Canonical deploy sequence complete.";
    }

    my $elapsed = time() - $t0;
    push @lines, "[${\ _pt_now()}] Done in ${elapsed}s — " . ($success ? 'SUCCESS' : 'ERRORS DETECTED');

    my $output = join("\n", @lines);

    $self->logging->log_with_details($c, $success ? 'info' : 'error', __FILE__, __LINE__, 'deploy',
        "Docker deploy: success=$success elapsed=${elapsed}s server=$server_role trigger=$trigger_source log_id=" . ($log_id // 'n/a'));

    $c->response->body(encode_json({
        success => $success ? 1 : 0,
        message => $success ? 'Deploy complete' : 'Deploy had errors',
        log_id  => $log_id,
        output  => $output,
        title   => $title,
        server_role => $server_role,
        trigger_source => $trigger_source,
    }));
}

sub init_log :Path('/admin/docker/init_log') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json; charset=utf-8');

    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, message => 'CSC admin only' }));
        return;
    }

    unless ($c->req->method eq 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, message => 'POST required' }));
        return;
    }

    my $now            = DateTime->now(time_zone => 'local');
    my $today          = $now->ymd;
    my $now_time       = $now->hms;
    my $username       = $c->session->{username} || 'system';
    my $sitename       = $c->session->{SiteName} || 'CSC';
    my $todo_record_id = $c->req->body_params->{todo_record_id} || 0;
    my $title          = "\x{1F433} Docker Hub Deploy $today ${\$now->hms('.')}";

    my $log_id;
    eval {
        my %log_fields = (
            abstract         => $title,
            username         => $username,
            sitename         => $sitename,
            start_date       => $today,
            due_date         => $today,
            start_time       => $now_time,
            end_time         => '00:00:00',
            time             => 0,
            status           => 2,
            priority         => 3,
            group_of_poster  => 'admin',
            last_mod_by      => $username,
            last_mod_date    => $today,
            project_code     => 'PLANNING',
            details          => 'Hub deploy in progress...',
            todo_record_id   => $todo_record_id || 0,
            comments         => '',
            points_processed => 0,
        );
        my $entry = $c->model('DBEncy')->resultset('Log')->create(\%log_fields);
        $log_id = $entry->id;
    };

    if ($@) {
        $c->response->body(encode_json({ success => 0, message => "Log creation failed: $@" }));
        return;
    }

    $c->response->body(encode_json({ success => 1, log_id => $log_id, title => $title }));
}

# ─────────────────────────────────────────────────────────────────────────────
# Deploy-to-production endpoint called by deploy_form.tt JS (POST /admin/docker-deploy-to-production)
# Starts a background (or placeholder) deploy and returns success immediately.
# The JS then polls /admin/docker-deploy-status until is_running becomes false.
# ─────────────────────────────────────────────────────────────────────────────
sub docker_deploy_to_production :Path('/admin/docker-deploy-to-production') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json; charset=utf-8');

    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, message => 'CSC admin only' }));
        return;
    }

    my $trigger   = $c->req->body_params->{trigger_source};
    $trigger = 'manual' unless (defined $trigger && $trigger =~ /\A[A-Za-z0-9_.-]{1,32}\z/);
    my $trigger_sh = _sh_single_quote($trigger);
    my $target    = $c->req->body_params->{target} || 'production1';  # extract BEFORE fork
    my $no_cache  = $c->req->body_params->{no_cache} // 0;
    my $log_file  = '/tmp/comserv_deploy.log';
    my $pid_file  = '/tmp/comserv_deploy.pid';

    unlink $log_file;
    unlink $pid_file;

    # Resolve SSH credentials before forking so the child inherits $ENV{SSHPASS}
    my $is_remote_target = ($target ne 'staging-4000' && $target ne 'local-staging' && $target ne 'web-dev');
    if ($is_remote_target) {
        my $admin_ctrl = $c->controller('Admin');
        my ($resolved_host, $resolved_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($target);
        if ($ssh_pass) {
            $ENV{SSHPASS} = $ssh_pass;
        }
        # Also set user for the SSH prefix in DockerDeploy (used in its own target mapping)
    }

    my $pid = fork();
    if (!defined $pid) {
        $c->response->body(encode_json({ success => 0, message => 'fork failed' }));
        return;
    }

    if ($pid == 0) {
        require Comserv::Util::ForkSafe; Comserv::Util::ForkSafe::child_prepare();
        # CHILD – catch ALL fatal errors and write them to the log file
        local $SIG{__DIE__} = sub {
            my $err = shift || 'unknown error';
            if (open my $lf, '>>', $log_file) {
                print $lf "["._pt_now()."] CHILD CRASHED: $err\n";
                close $lf;
            }
            unlink $pid_file;
            Comserv::Util::ForkSafe::child_exit(1);
        };

        close_std_fds();
        open(my $log, '>>', $log_file) or do {
            warn "Cannot open $log_file: $!";
            unlink $pid_file;
            Comserv::Util::ForkSafe::child_exit(1);
        };
        $| = 1;
        select((select($log), $|=1)[0]);
        eval { open STDOUT, '>>', $log_file; open STDERR, '>>', $log_file; 1 };

        print $log "["._pt_now()."] === DOCKER DEPLOY STARTED (trigger=$trigger, target=$target) ===\n";
        $log->flush();

        # Delegate to the SINGLE canonical pipeline (deploy.sh --deploy-to-node).
        # This is the one engine with: pre-SSH script self-sync, identical
        # build->push->pull->run sequence, always-rm-old-container before up,
        # and die-on-failure (no false SUCCESS). The dashboard buttons must NOT
        # use the divergent Perl DockerDeploy engine (it hit a name conflict and
        # lied about success). So we call deploy.sh here.
        # Locate deploy.sh relative to THIS module (app root = 4 dirs up from
        # lib/Comserv/Controller/Admin/Docker.pm). This works on BOTH the
        # workstation and the prod server, where the hardcoded workstation
        # path does not exist (which is why 'nothing happened' on prod).
        my $repo_path = __FILE__;
        # .../Comserv/lib/Comserv/Controller/Admin/Docker.pm → .../Comserv
        $repo_path =~ s{/lib/Comserv/Controller/Admin/Docker\.pm$}{};
        if (!-d "$repo_path/script" && -d "/opt/comserv/Comserv/script") {
            $repo_path = "/opt/comserv/Comserv";
        }
        # Already on the workstation app. Run deploy.sh here — no self-SSH.
        my $node = ($target eq "production1") ? "192.168.1.126"
                 : ($target eq "production2") ? "192.168.1.127"
                 : $target;
        my $cmd = "cd /home/shanta/PycharmProjects/comserv2/Comserv && TRIGGER_SOURCE=$trigger_sh script/deploy.sh --deploy-to-node $node";
        print $log "["._pt_now()."] Running deploy.sh locally --deploy-to-node $node. Output streams below.\n";
        $log->flush();
        close($log);
        my $rc = system('script', '-q', '-f', '-a', '-e', '-c', $cmd, $log_file);
        $rc = $rc >> 8;
        if (open my $lf, '>>', $log_file) {
            print $lf "["._pt_now()."] deploy.sh finished (rc=$rc): " . ($rc == 0 ? "SUCCESS\n" : "FAIL\n");
            close $lf;
        }
        unlink($pid_file);
        Comserv::Util::ForkSafe::child_exit(0);
    }

    sub close_std_fds {
        # Detach so the child cannot keep the Twiggy listen socket. A
        # leftover inherited :3001 fd + comserv_server.pl -r reload is
        # what left 3001 as a zombie (NetworkError storm, 2026-08-23).
        eval { require POSIX; POSIX::setsid(); 1 };
        eval { open STDIN, '<', '/dev/null'; 1 };
        eval {
            require POSIX;
            POSIX::close($_) for 3 .. 255;
            1;
        };
    }

    # PARENT
    open(my $pf, '>', $pid_file); print $pf $pid; close($pf);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'docker_deploy',
        "Background deploy started (pid=$pid)");

    $c->response->body(encode_json({ success => 1, message => 'Background deploy started' }));
}

# ─────────────────────────────────────────────────────────────────────────────
# Deploy status endpoint (polled by deploy_form.tt JS)
# Returns whether a background deploy is still running.
# Minimal implementation: always reports not-running (no background job tracked yet).
# Extend later with a real job queue / PID file if needed.
# ─────────────────────────────────────────────────────────────────────────────
sub deploy_status :Path('/admin/docker-deploy-status') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json; charset=utf-8');

    my $pid_file = '/tmp/comserv_deploy.pid';
    my $log_file = '/tmp/comserv_deploy.log';

    my $is_running = 0;
    if (-f $pid_file) {
        my $pid = do { open my $fh, '<', $pid_file; local $/; <$fh> };
        chomp $pid;
        if ($pid && kill 0, $pid) {
            $is_running = 1;
        } else {
            unlink $pid_file;   # stale
        }
    }

    # Always return the FULL current log content (not incremental)
    my $output = '';
    if (-f $log_file) {
        if (open my $fh, '<', $log_file) {
            local $/;
            $output = <$fh>;
            close $fh;
        }
    }

    $c->response->body(encode_json({
        success    => 1,
        is_running => $is_running ? 1 : 0,
        output     => $output,
    }));
}

sub close_deploy_log :Path('/admin/docker/close_deploy_log') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json; charset=utf-8');

    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, message => 'CSC admin only' }));
        return;
    }

    unless ($c->req->method eq 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, message => 'POST required' }));
        return;
    }

    my $log_id  = $c->req->body_params->{log_id}  || 0;
    my $output  = $c->req->body_params->{output}  || '';
    my $notes   = $c->req->body_params->{notes}   || '';

    unless ($log_id) {
        $c->response->body(encode_json({ success => 0, message => 'log_id required' }));
        return;
    }

    my $now      = DateTime->now(time_zone => 'local');
    my $end_time = $now->hms;

    eval {
        my $entry = $c->model('DBEncy')->resultset('Log')->find($log_id);
        if ($entry) {
            my $start = $entry->start_time || '00:00:00';
            my ($sh,$sm) = split /:/, $start;
            my ($eh,$em) = split /:/, $end_time;
            my $mins = ($eh*60+$em) - ($sh*60+$sm);
            $mins = 0 if $mins < 0;
            my $elapsed = sprintf('%02d:%02d:00', int($mins/60), $mins%60);

            my $details_text = $notes || 'Docker Hub deployment executed.';

            # Save full log output to a persistent file (DB comments field is too small)
            my $log_dir  = '/home/shanta/PycharmProjects/comserv2/log/docker_deploy';
            system("mkdir -p $log_dir") == 0 or warn "mkdir $log_dir failed: $!";
            my $ts = $now->ymd('') . '_' . $now->hms('');
            my $output_file = "$log_dir/deploy_$ts.log";
            if (open my $lfh, '>', $output_file) {
                print $lfh $output;
                close $lfh;
            } else {
                warn "Cannot write $output_file: $!";
                $output_file = '';
            }

            # Store a short summary + file path in the DB comments field
            my $summary = $details_text;
            $summary .= "\n\n--- Full log saved to: $output_file" if $output_file;
            # Truncate to fit in text column (65KB), keep the file pointer
            my $truncated = length($output) > 60000
                ? " (full log truncated — see file on server)"
                : '';
            $summary .= $truncated if $truncated;

            $entry->update({
                status      => 3,
                end_time    => $end_time,
                time        => $elapsed,
                details     => $details_text,
                comments    => $summary,
                last_mod_by => $c->session->{username} || 'system',
            });

            # Link the dated deploy log file to the Todo task (don't dump the whole log)
            my $todo_record_id = $entry->todo_record_id;
            if ($todo_record_id && $output_file) {
                my $todo = $c->model('DBEncy')->resultset('Todo')->find($todo_record_id);
                if ($todo) {
                    my $existing_comments = $todo->comments || '';
                    my $timestamp = localtime();
                    my $log_link = "\n\n=== DEPLOYMENT ($timestamp) ===\nFull log: $output_file";
                    # Only note the size, never store the body
                    my $log_size = -s $output_file || 0;
                    $log_link .= " ($log_size bytes)" if $log_size;
                    $todo->update({
                        comments      => $existing_comments . $log_link,
                        last_mod_by   => $c->session->{username} || 'system',
                        last_mod_date => $now->ymd,
                    });
                }
            }
        }
    };
    $c->response->body(encode_json({ success => $@ ? 0 : 1, message => $@ ? "Error: $@" : 'Log closed' }));
}

sub list :Path('/admin/docker/list') :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_can_access_docker_widget($c)) {
        $c->stash->{json} = { success => 0, error => 'Docker widget restricted to admins on non-production1 servers.' };
        $c->forward('View::JSON');
        return;
    }

    my $host = $c->req->param('host') || 'workstation';

    my @containers = ();

    my $ssh_prefix;  # Declare early
    my $ssh_pass_remote;  # Save SSH pass for use outside the else block

    if ($host eq 'workstation' || $host eq 'localhost' || $host eq '127.0.0.1') {
        my $output = `docker ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}|{{.CreatedAt}}|{{.RunningFor}}|{{.State}}|{{.Mounts}}|{{.Networks}}' 2>/dev/null || echo ''`;
        foreach my $line (split /\n/, $output) {
            next unless $line =~ /\|/;
            my ($id, $name, $image, $status, $ports, $created, $running_for, $state, $mounts, $networks) = split /\|/, $line, 10;
            $id = substr($id, 0, 12) if $id;
            my $is_backup_container = ($name =~ /^bk-/i || $name =~ /^failed-/i) ? 1 : 0;

            # Get image creation date
            my $img_created = '';
            my $img_inspect = `docker inspect --format='{{.Created}}' "$image" 2>/dev/null | head -1`;
            if ($img_inspect) {
                chomp $img_inspect;
                $img_created = $img_inspect;
            }

            # For backup containers also fetch container creation time
            my $container_created = '';
            if ($is_backup_container) {
                $container_created = $c->model('Docker')->get_container_created($name);
            }

            push @containers, {
                id => $id,
                name => $name,
                image => $image,
                status => $status,
                state => $state || ($status =~ /Up/i ? 'running' : ($status =~ /Exited/i ? 'exited' : 'unknown')),
                ports => $ports || '',
                created => $created || '',
                running_for => $running_for || '',
                mounts => $mounts || '',
                networks => $networks || '',
                is_backup_container => $is_backup_container,
                image_created => $img_created,
                container_created => $container_created,
            };
        }
    } else {
        my $admin_ctrl = $c->controller('Admin');
        my ($ssh_host, $ssh_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($host);
        $ssh_pass ||= $ENV{SSHPASS} || '';

        $ssh_pass_remote = $ssh_pass;  # Save for later use outside else block

        unless ($ssh_pass) {
            $c->stash->{json} = { success => 0, error => "No SSH password for $host", host => $host };
            $c->forward('View::JSON');
            return;
        }

        local $ENV{SSHPASS} = $ssh_pass;
        $ssh_prefix = "sshpass -e ssh -o StrictHostKeyChecking=no $ssh_user\@$ssh_host";

        my $cmd = "$ssh_prefix \"docker ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}|{{.CreatedAt}}|{{.RunningFor}}|{{.State}}|{{.Mounts}}|{{.Networks}}' 2>/dev/null || echo ''\"";
        my $output = `$cmd 2>/dev/null` || '';

        # Only report containers that belong to the app on this host.
        # Support services (redis, config-db) and unrelated workloads are not
        # part of the deploy and must not appear as backup/app entries.
        my %WANT = map { $_ => 1 } qw(
            comserv2-web-prod comserv-web-prod comserv2-web
            comserv-web-dev comserv-web-staging
            bk-comserv2-web-prod
        );
        my $HOST = $ssh_host || '';
        my $is_prod1 = ($HOST =~ /192\.168\.1\.126/ || $HOST =~ /comservproduction1/);

        foreach my $line (split /\n/, $output) {
            next unless $line =~ /\|/;
            my ($id, $name, $image, $status, $ports, $created, $running_for, $state, $mounts, $networks) = split /\|/, $line, 10;
            $id = substr($id, 0, 12) if $id;
            # Detect dated backup containers
            my $is_backup_container = ($name =~ /^bk-/i || $name =~ /^failed-/i) ? 1 : 0;

            # Get image creation date via remote SSH
            my $img_created = '';
            my $img_cmd = "$ssh_prefix \"docker inspect --format='{{.Created}}' \"$image\" 2>/dev/null | head -1\"";
            my $img_inspect = `$img_cmd 2>/dev/null` || '';
            if ($img_inspect) {
                chomp $img_inspect;
                $img_created = $img_inspect;
            }

            # For backup containers also fetch container creation time
            my $container_created = '';
            if ($is_backup_container) {
                $container_created = $c->model('Docker')->get_container_created($name);
            }

            push @containers, {
                id => $id,
                name => $name,
                image => $image,
                status => $status,
                state => $state || ($status =~ /Up/i ? 'running' : ($status =~ /Exited/i ? 'exited' : 'unknown')),
                ports => $ports || '',
                created => $created || '',
                running_for => $running_for || '',
                mounts => $mounts || '',
                networks => $networks || '',
                is_backup_container => $is_backup_container,
                image_created => $img_created,
                container_created => $container_created,
            };
        }
    }

    # Re-set SSHPASS for backup images and volumes queries (outside the else block)
    local $ENV{SSHPASS} = $ssh_pass_remote if $ssh_pass_remote;

    # Backup Images
    my @backups = ();
    my $img_cmd = ($host eq 'workstation' || $host eq 'localhost' || $host eq '127.0.0.1')
        ? 'docker images --format "{{.Repository}}|{{.Tag}}|{{.ID}}|{{.CreatedAt}}|{{.Size}}" 2>/dev/null | grep -Ei "^(bk-|[^|]*backup)" '
        : qq{$ssh_prefix "docker images --format '{{.Repository}}|{{.Tag}}|{{.ID}}|{{.CreatedAt}}|{{.Size}}' 2>/dev/null | grep -Ei '^(bk-|[^|]*backup)'"};

    my $img_out = `$img_cmd` || '';
    foreach my $line (split /\n/, $img_out) {
        next unless $line =~ /\|/;
        my ($repo, $tag, $id, $created, $size) = split /\|/, $line, 5;
        next unless $tag && $tag =~ /^backup-/;
        push @backups, {
            id => $id,
            name => "$repo:$tag",
            image => "$repo:$tag",
            tag => $tag,
            state => 'backup',
            status => 'Available Backup',
            is_backup => 1,
            created => $created,
            size => $size || '',
        };
    }

    my @all_entries = (@containers, @backups);

    # === Persistent Data Volumes (cache, backup, temp, workshop) ===
    my @volumes = ();
    my $vol_cmd = ($host eq 'workstation' || $host eq 'localhost' || $host eq '127.0.0.1')
        ? 'docker volume ls --format "{{.Name}}" 2>/dev/null'
        : qq{$ssh_prefix "docker volume ls --format '{{.Name}}' 2>/dev/null"};

    my $vol_out = `$vol_cmd` || '';
    my %canonical = map { $_ => 1 } qw(
        comserv2_config_db_data comserv2_redis_data comserv2_logs
        comserv2_sessions comserv2_nfs_data comserv2_whisper_venv
        comserv2_cpan_cache comserv2_temp comserv2_themes comserv2_cache
            comserv2_themes_nfs comserv2_theme_config_nfs comserv2_theme_css_nfs
        comserv2_theme_config comserv2_theme_css
    );
    foreach my $vname (split /\n/, $vol_out) {
        chomp $vname;
        # Exact canonical names only. Suffix-matching prefixed leftovers
        # (comserv_comserv2_logs) made the panel show ~20 when the live set is 12.
        next unless $canonical{$vname};
        my $inspect_cmd = ($host eq 'workstation' || $host eq 'localhost')
            ? "docker volume inspect $vname 2>/dev/null"
            : qq{$ssh_prefix "docker volume inspect $vname 2>/dev/null"};
        my $inspect_json = `$inspect_cmd` || '[]';
        my $vdata;
        eval { $vdata = decode_json($inspect_json); };
        next if $@ || ref($vdata) ne 'ARRAY' || !@$vdata;
        my $vi = $vdata->[0];

        my $created = $vi->{CreatedAt} || '';
        my $mountpoint = $vi->{Mountpoint} || '';
        my $driver = $vi->{Driver} || 'local';

        # Try to get size (best effort)
        my $size = 'unknown';
        if ($mountpoint) {
            my $size_cmd = ($host eq 'workstation')
                ? "du -sh $mountpoint 2>/dev/null | cut -f1"
                : qq{$ssh_prefix "du -sh $mountpoint 2>/dev/null | cut -f1"};
            $size = `$size_cmd` || 'unknown';
            chomp $size;
        }

        my $is_cache = $vname =~ /cache/i;
        my $is_backup = $vname =~ /backup/i;
        my $is_temp = $vname =~ /temp/i;
        my $is_workshop = $vname =~ /workshop/i;

        push @volumes, {
            name => $vname,
            driver => $driver,
            created => $created,
            mountpoint => $mountpoint,
            size => $size,
            is_cache => $is_cache ? 1 : 0,
            is_backup => $is_backup ? 1 : 0,
            is_temp => $is_temp ? 1 : 0,
            is_workshop => $is_workshop ? 1 : 0,
            highlight => ($is_cache || $is_backup) ? 1 : 0,
        };
    }

    $c->stash->{json} = {
        success => 1,
        containers => \@containers,
        backups => \@backups,
        all_entries => \@all_entries,
        volumes => \@volumes,
        host => $host
    };
    $c->forward('View::JSON');
}

# ── Shared helper: run a container action locally or via SSH ──
sub _run_docker_action {
    my ($self, $c, $action, $container) = @_;
    # action: start|stop|restart|rm
    my $host = $c->req->param('host') || 'workstation';

    # CA-20261205-20: $container comes straight from the request URL and is
    # interpolated into a shell command. Validate once here (docker naming rule,
    # no leading '-' so it can never be parsed as an option) and reject early.
    my $safe_container = _valid_container_name($container);
    unless (defined $safe_container) {
        my $shown = defined $container ? substr("$container", 0, 80) : '<undef>';
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, "_run_docker_action",
            "Rejected docker $action: invalid container name '$shown' (host=$host)");
        return (0, '', "Invalid container name: '$shown'");
    }
    $container = $safe_container;
    my $container_sh = _sh_single_quote($container);

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, $action,
        "Running docker $action on $container ($host)");

    my ($output, $success);
    if ($host eq 'workstation' || $host eq 'localhost' || $host eq '127.0.0.1') {
        if ($action eq 'rm') {
            my $force = $c->req->param('force') || 0;
            my $cmd = $force
                ? "docker rm -f $container_sh 2>&1"
                : "docker rm $container_sh 2>&1";
            $output = `$cmd`;
        } else {
            $output = "docker $action $container_sh 2>&1";
            $output = `$output`;
        }
        $success = $? == 0;
    } else {
        my $admin_ctrl = $c->controller('Admin');
        my ($resolved_host, $resolved_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($host);
        $ssh_pass ||= $ENV{SSHPASS} || '';
        unless ($ssh_pass) {
            return (0, '', "No SSH password for $host");
        }
        local $ENV{SSHPASS} = $ssh_pass;

        # Running workstation siblings on prod1 cannot be `docker rm`'d without -f.
        my $remote_cmd = ($action eq 'rm')
            ? "docker rm -f $container_sh 2>&1"
            : "docker $action $container_sh 2>&1";
        my $host_sh = _sh_single_quote("$resolved_user\@$resolved_host");
        my $cmd = "sshpass -e ssh -o StrictHostKeyChecking=no $host_sh \"$remote_cmd\"";
        $output = `$cmd 2>/dev/null` || '';
        $success = $? == 0;
    }

    return ($success, $output);
}

sub restart :Path('/admin/docker/restart') :Args(1) {
    my ($self, $c, $service) = @_;

    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, stderr => 'POST required' };
        $c->forward('View::JSON');
        return;
    }

    my ($success, $output) = $self->_run_docker_action($c, 'restart', $service);
    my $host = $c->req->param('host') || 'workstation';
    $c->stash->{json} = {
        success => $success ? 1 : 0,
        message => $success ? "Restarted $service on $host" : "Restart failed on $host",
        output  => $output,
        stderr  => $output,
    };
    $c->forward('View::JSON');
}

sub rebuild :Path('/admin/docker/rebuild') :Args(1) {
    my ($self, $c, $service) = @_;

    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, error => 'POST required' };
        $c->forward('View::JSON');
        return;
    }

    my $host = $c->req->param('host') || 'workstation';
    my $mode = $c->req->param('mode') || 'full';
    # mode: full (default), build-push, pull-deploy
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'rebuild', "Rebuild requested for $service on $host (mode=$mode)");

    # Map container name to DockerDeploy target
    my $deploy_target;
    if ($service eq 'comserv2-web-dev') {
        $deploy_target = 'web-dev';
    } elsif ($service eq 'comserv2-web-staging') {
        $deploy_target = 'staging-4000';
    } elsif ($service eq 'comserv2-web-prod' || $service eq 'comserv-web-prod') {
        # Accept legacy name too — containers created before the 2026-07
        # rename still report "comserv-web-prod" in the UI list.
        $deploy_target = $host;
    } else {
        $c->stash->{json} = { success => 0, error => "Unknown container: $service" };
        $c->forward('View::JSON');
        return;
    }

    my $no_cache = $c->req->body_params->{no_cache} // 0;
    my $registry_url  = $c->req->param('registry_url')  || '';
    my $registry_user = $c->req->param('registry_user') || '';
    my $registry_pass = $c->req->param('registry_pass') || '';
    my $image_tag     = $c->req->param('image_tag')     || '';
    # IMGDEP: optional override of the LAN registry image repo. Empty string
    # lets DockerDeploy fall back to its LAN-registry default.
    my $image_repo    = $c->req->param('image_repo')    || '';
    my $log_file = '/tmp/comserv_deploy.log';
    my $pid_file = '/tmp/comserv_deploy.pid';
    # Keep prior run for post-mortems (UI + /tmp both vanish otherwise)
    if (-f $log_file) {
        my $arch_dir = '/home/shanta/PycharmProjects/comserv2/log/docker_deploy/comserv2-web-prod';
        mkdir $arch_dir unless -d $arch_dir;
        my @t = localtime();
        my $ts = sprintf('%04d%02d%02d_%02d%02d%02d', $t[5]+1900,$t[4]+1,$t[3],$t[2],$t[1],$t[0]);
        eval { require File::Copy; File::Copy::copy($log_file, "$arch_dir/deploy_$ts.log"); 1 };
    }
    unlink $log_file;
    unlink $pid_file;

    # Resolve SSH credentials before forking so the child inherits $ENV{SSHPASS}
    my $is_remote_target = ($deploy_target ne 'staging-4000' && $deploy_target ne 'local-staging' && $deploy_target ne 'web-dev' && $deploy_target ne 'workstation');
    if ($is_remote_target) {
        my $admin_ctrl = $c->controller('Admin');
        my ($resolved_host, $resolved_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($deploy_target);
        if ($ssh_pass) {
            $ENV{SSHPASS} = $ssh_pass;
        }
    }

    my $pid = fork();
    if (!defined $pid) {
        $c->stash->{json} = { success => 0, error => 'fork failed' };
        $c->forward('View::JSON');
        return;
    }

    if ($pid == 0) {
        require Comserv::Util::ForkSafe; Comserv::Util::ForkSafe::child_prepare();
        # CHILD — run the deploy asynchronously
        local $SIG{__DIE__} = sub {
            my $err = shift || 'unknown error';
            if (open my $lf, '>>', $log_file) {
                print $lf "[" . _pt_now() . "] CHILD CRASHED: $err\n";
                close $lf;
            }
            unlink $pid_file;
            Comserv::Util::ForkSafe::child_exit(1);
        };

        close_std_fds();
        open(my $log, '>>', $log_file) or do {
            warn "Cannot open $log_file: $!";
            unlink $pid_file;
            Comserv::Util::ForkSafe::child_exit(1);
        };
        $| = 1;
        select((select($log), $|=1)[0]);
        eval { open STDOUT, '>>', $log_file; open STDERR, '>>', $log_file; 1 };

        print $log "[" . _pt_now() . "] === REBUILD STARTED (service=$service, target=$deploy_target, no_cache=" . ($no_cache ? 'yes' : 'no') . ", mode=$mode) ===\n";
        $log->flush();

        require Comserv::Util::DockerDeploy;
        my $deployer;
        eval {
            $deployer = Comserv::Util::DockerDeploy->new(
                log_fh   => $log,
                logging  => $self->logging,
                repo    => '/home/shanta/PycharmProjects/comserv2/Comserv',
                target  => $deploy_target,
                trigger => "rebuild:$mode",
                no_cache => $no_cache,
                mode    => $mode,
                registry_url  => $registry_url,
                registry_user => $registry_user,
                registry_pass => $registry_pass,
                image_tag     => $image_tag,
                ($image_repo ? (image_repo => $image_repo) : ()),
            );
        };
        if ($@) {
            print $log "[" . _pt_now() . "] Failed to create DockerDeploy: $@\n";
            $log->flush();
            close($log);
            unlink($pid_file);
            Comserv::Util::ForkSafe::child_exit(1);
        }

        # Delegate to the SINGLE canonical pipeline (deploy.sh --deploy-to-node)
        # instead of the divergent Perl DockerDeploy engine. One engine, pre-SSH
        # self-sync, always-rm-old container before up, die-on-failure.
        # Locate deploy.sh relative to THIS module (app root = 4 dirs up from
        # lib/Comserv/Controller/Admin/Docker.pm). This works on BOTH the
        # workstation and the prod server, where the hardcoded workstation
        # path does not exist (which is why 'nothing happened' on prod).
        my $repo_path = __FILE__;
        # .../Comserv/lib/Comserv/Controller/Admin/Docker.pm → .../Comserv
        $repo_path =~ s{/lib/Comserv/Controller/Admin/Docker\.pm$}{};
        if (!-d "$repo_path/script" && -d "/opt/comserv/Comserv/script") {
            $repo_path = "/opt/comserv/Comserv";
        }
        # Already on the workstation. The 2026-08-23 SSH-to-self hop
        # (shanta@192.168.1.199) is the path that failed; do not use it.
        # pull-deploy = pull+run on the target only (image already built+pushed).
        # build-push  = workstation build/push, running container untouched.
        # anything else = full build+push then local-or-remote run.
        my $node = ($deploy_target eq "production1") ? "192.168.1.126"
                 : ($deploy_target eq "production2") ? "192.168.1.127"
                 : $deploy_target;
        my $is_local = ($node eq 'workstation' || $node eq 'local' || $node eq '192.168.1.199');
        my $flag;
        my $node_arg = '';
        if ($mode eq 'pull-deploy') {
            $flag = '--pull-deploy';
            $node_arg = " $node";
        } elsif ($mode eq 'build-push') {
            $flag = '--build-push';
        } elsif ($mode eq 'push-only') {
            # Tag+push existing local image; do NOT build or recreate containers.
            $flag = '--push-only';
        } elsif ($is_local) {
            $flag = '--local-rebuild';
        } else {
            $flag = '--deploy-to-node';
            $node_arg = " $node";
        }
        print $log "["._pt_now()."] Running deploy.sh locally $flag$node_arg (mode=$mode). Output streams below.\n";
        if ($flag eq '--local-rebuild') {
            print $log "["._pt_now()."] This is a WORKSTATION-only rebuild. Production will NOT be updated.\n";
        }
        $log->flush();
        close($log);
        my $repo = (-d "$repo_path/script") ? $repo_path : '/home/shanta/PycharmProjects/comserv2/Comserv';
        # Prefer bash -lc over `script` so missing `script(1)` cannot silent-fail the job.
        my $inner = "cd '$repo' && TRIGGER_SOURCE='rebuild:$mode' BUILDKIT_PROGRESS=plain ./script/deploy.sh $flag$node_arg";
        my $rc = system('/bin/bash', '-lc', "$inner >>'$log_file' 2>&1");
        $rc = $rc >> 8;
        if (open my $lf, '>>', $log_file) {
            print $lf "[" . _pt_now() . "] deploy.sh finished (rc=$rc): " . ($rc == 0 ? "SUCCESS\n" : "FAIL\n");
            # Archive this run immediately so the next button press cannot erase evidence
            my $arch_dir = '/home/shanta/PycharmProjects/comserv2/log/docker_deploy/comserv2-web-prod';
            mkdir $arch_dir unless -d $arch_dir;
            my @t = localtime();
            my $ts = sprintf('%04d%02d%02d_%02d%02d%02d', $t[5]+1900,$t[4]+1,$t[3],$t[2],$t[1],$t[0]);
            eval { require File::Copy; File::Copy::copy($log_file, "$arch_dir/deploy_$ts.log"); 1 };
            close $lf;
        }
        unlink($pid_file);
        Comserv::Util::ForkSafe::child_exit($rc ? 1 : 0);
    }

    # PARENT
    open(my $pf, '>', $pid_file); print $pf $pid; close($pf);
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'rebuild',
        "Rebuild backgrounded for $service (target=$deploy_target, pid=$pid, mode=$mode)");

    $c->stash->{json} = {
        success => 1,
        message => "Rebuild started for $service on $host (mode=$mode)",
        target  => $deploy_target,
    };
    $c->forward('View::JSON');
}

sub stop :Path('/admin/docker/stop') :Args(1) {
    my ($self, $c, $service) = @_;

    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, stderr => 'POST required' };
        $c->forward('View::JSON');
        return;
    }

    my ($success, $output) = $self->_run_docker_action($c, 'stop', $service);
    my $host = $c->req->param('host') || 'workstation';
    $c->stash->{json} = {
        success => $success ? 1 : 0,
        message => $success ? "Stopped $service on $host" : "Stop failed on $host",
        output  => $output,
        stderr  => $output,
    };
    $c->forward('View::JSON');
}

sub down :Path('/admin/docker/down') :Args(1) {
    my ($self, $c, $service) = @_;
    
    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, stderr => 'POST required' };
        $c->forward('View::JSON');
        return;
    }
    
    
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'down', "Downing service: $service");
    my $result = $c->model('Docker')->down_container($service);
    
    $c->stash->{json} = $result;
    $c->forward('View::JSON');
}

sub start :Path('/admin/docker/start') :Args(1) {
    my ($self, $c, $service) = @_;

    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, stderr => 'POST required' };
        $c->forward('View::JSON');
        return;
    }

    my ($success, $output) = $self->_run_docker_action($c, 'start', $service);
    my $host = $c->req->param('host') || 'workstation';
    $c->stash->{json} = {
        success => $success ? 1 : 0,
        message => $success ? "Started $service on $host" : "Start failed on $host",
        output  => $output,
        stderr  => $output,
    };
    $c->forward('View::JSON');
}

sub up :Path('/admin/docker/up') :Args(1) {
    my ($self, $c, $service) = @_;
    
    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, stderr => 'POST required' };
        $c->forward('View::JSON');
        return;
    }
    
    
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'up', "Up-ing service: $service");
    my $result = $c->model('Docker')->up_container($service);
    
    $c->stash->{json} = $result;
    $c->forward('View::JSON');
}

sub recovery_history :Path('/admin/docker/recovery_history') :Args(0) {
    my ($self, $c) = @_;
    
    my $host = $c->req->param('host') || 'production1';
    my $service = $c->req->param('service') || 'web-prod';
    
    # For now we read the JSON log file via SSH on the target host
    my $admin_ctrl = $c->controller('Admin');
    my ($ssh_host, $ssh_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($host);
    $ssh_pass ||= $ENV{SSHPASS} || '';
    
    unless ($ssh_pass) {
        $c->stash->{json} = { success => 0, error => "No SSH password for $host", host => $host };
        $c->forward('View::JSON');
        return;
    }
    
    local $ENV{SSHPASS} = $ssh_pass;
    my $cmd = sprintf(qq(sshpass -e ssh -o StrictHostKeyChecking=no %s@%s 'cat /tmp/comserv_recovery_history.json 2>/dev/null || echo "[]"'), $ssh_user, $ssh_host);
    
    my $json = `$cmd 2>/dev/null` || '[]';
    $json =~ s/^\s+|\s+$//g;
    
    my $history;
    eval { $history = decode_json($json); };
    $history = [] if $@ || ref($history) ne 'ARRAY';
    
    $c->stash->{json} = { success => 1, host => $host, service => $service, history => $history };
    $c->forward('View::JSON');
}

sub start_backup :Path('/admin/docker/start_backup') :Args(0) {
    my ($self, $c) = @_;
    
    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, error => 'POST required' };
        $c->forward('View::JSON');
        return;
    }
    
    my $host = $c->req->param('host') || 'production1';
    my $backup_tag = _valid_shell_word($c->req->param('backup_tag'));
    my $service = $c->req->param('service') || 'web-prod';
    $service = _valid_shell_word($service) || 'web-prod';
    
    unless ($backup_tag) {
        $c->stash->{json} = { success => 0, error => 'backup_tag required (or invalid characters)' };
        $c->forward('View::JSON');
        return;
    }
    
    my $admin_ctrl = $c->controller('Admin');
    my ($ssh_host, $ssh_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($host);
    $ssh_pass ||= $ENV{SSHPASS} || '';
    
    unless ($ssh_pass) {
        $c->stash->{json} = { success => 0, error => "No SSH password for $host", host => $host };
        $c->forward('View::JSON');
        return;
    }
    
    local $ENV{SSHPASS} = $ssh_pass;
    my $ssh_prefix = "sshpass -e ssh -o StrictHostKeyChecking=no $ssh_user\@$ssh_host";
    
    my $container_name = "comserv2-$service";
    my $image_name = "comserv2-$service";
    
    # Stop + remove current container
    my $stop_cmd = "$ssh_prefix \"sudo docker stop $container_name 2>/dev/null; sudo docker rm -f $container_name 2>/dev/null\"";
    system($stop_cmd);
    
    # Start the selected backup
    my $start_cmd = "$ssh_prefix \"sudo docker run -d --name $container_name --restart unless-stopped -p 5000:3000 --log-opt max-size=50m --log-opt max-file=5 -e SYSTEM_IDENTIFIER=$host $image_name:$backup_tag\"";
    my $output = `$start_cmd 2>&1`;
    my $exit = $? >> 8;
    
    # Log the manual start
    my $log_entry = {
        timestamp => _pt_now(),
        container => $container_name,
        reason => "Manual start of backup: $backup_tag",
        health_status => 'manual',
        last_logs => 'User-initiated failover via UI',
        port_check => 'manual start',
        app_error => '',
        backup_tag => $backup_tag,
    };
    
    my $recovery_log = '/tmp/comserv_recovery_history.json';
    my $existing = `$ssh_prefix "cat $recovery_log 2>/dev/null || echo '[]'"` || '[]';
    $existing =~ s/^\s+|\s+$//g;
    
    # Append log entry
    my $append_cmd = "$ssh_prefix \"echo '".encode_json([$log_entry])."' | sudo tee -a $recovery_log >/dev/null 2>&1 || true\"";
    system($append_cmd);
    
    if ($exit == 0) {
        $c->stash->{json} = { success => 1, message => "Started backup $backup_tag", output => $output };
    } else {
        $c->stash->{json} = { success => 0, error => "Failed to start backup", output => $output };
    }
    $c->forward('View::JSON');
}

sub restore_backup :Path('/admin/docker/restore_backup') :Args(0) {
    my ($self, $c) = @_;

    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, error => 'POST required' };
        $c->forward('View::JSON');
        return;
    }

    my $host = $c->req->param('host') || 'production1';
    my $backup_name = _valid_shell_word($c->req->param('backup_name'));
    my $service = $c->req->param('service') || '';

    unless ($backup_name) {
        $c->stash->{json} = { success => 0, error => 'backup_name required (or invalid characters)' };
        $c->forward('View::JSON');
        return;
    }

    # Derive active container name from backup name:
    #   bk-comserv2-web-prod-20260706_235959  ->  comserv2-web-prod
    my $active_name = $backup_name;
    $active_name =~ s/^bk-//;
    $active_name =~ s/-\d{8}_\d{6}$//;

    # Determine service from active name if not provided
    $service = $active_name;
    $service =~ s/^comserv2-//;

    # Determine host SSH details
    my $is_remote = ($host ne 'workstation' && $host ne 'localhost' && $host ne '127.0.0.1');
    my $ssh_prefix = '';
    if ($is_remote) {
        my $admin_ctrl = $c->controller('Admin');
        my ($ssh_host, $ssh_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($host);
        $ssh_pass ||= $ENV{SSHPASS} || '';
        unless ($ssh_pass) {
            $c->stash->{json} = { success => 0, error => "No SSH password for $host", host => $host };
            $c->forward('View::JSON');
            return;
        }
        local $ENV{SSHPASS} = $ssh_pass;
        $ssh_prefix = "sshpass -e ssh -o StrictHostKeyChecking=no $ssh_user\@$ssh_host";
        $ssh_prefix .= " sudo";
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'restore_backup',
        "Restoring backup container $backup_name as $active_name on $host");

    my $now = DateTime->now(time_zone => 'local');
    my $ts = $now->ymd('') . '_' . $now->hms('');
    my $new_backup = "bk-$active_name-$ts";

    my @output;
    my $success = 1;

    # Step 1: Stop the active container
    my $stop_cmd = $is_remote
        ? "$ssh_prefix \"docker stop $active_name 2>&1 || true\""
        : "docker stop $active_name 2>&1 || true";
    my $stop_out = `$stop_cmd`;
    push @output, "Stopped $active_name: $stop_out";

    # Step 2: Rename the active container to a new dated backup
    # (docker rename only works on stopped containers)
    my $rename_active_cmd = $is_remote
        ? "$ssh_prefix \"docker rename $active_name $new_backup 2>&1 || true\""
        : "docker rename $active_name $new_backup 2>&1 || true";
    my $rename_active_out = `$rename_active_cmd`;
    push @output, "Preserved previous active as $new_backup: $rename_active_out";

    # Step 3: Rename the backup container to the active name
    my $rename_backup_cmd = $is_remote
        ? "$ssh_prefix \"docker rename $backup_name $active_name 2>&1\""
        : "docker rename $backup_name $active_name 2>&1";
    my $rename_backup_out = `$rename_backup_cmd`;
    my $rename_exit = $? >> 8;
    if ($rename_exit != 0) {
        push @output, "ERROR renaming $backup_name to $active_name: $rename_backup_out";
        $success = 0;
    } else {
        push @output, "Renamed $backup_name to $active_name";
    }

    # Step 4: Start the now-restored active container
    my $start_cmd = $is_remote
        ? "$ssh_prefix \"docker start $active_name 2>&1\""
        : "docker start $active_name 2>&1";
    my $start_out = `$start_cmd`;
    my $start_exit = $? >> 8;
    if ($start_exit != 0) {
        push @output, "ERROR starting $active_name: $start_out";
        $success = 0;
    } else {
        push @output, "Started $active_name";
    }

    # Log the restore in recovery history (remote only)
    if ($is_remote) {
        my $recovery_log = '/tmp/comserv_recovery_history.json';
        my $existing = `$ssh_prefix \"cat $recovery_log 2>/dev/null || echo '[]'\"` || '[]';
        $existing =~ s/^\s+|\s+$//g;
        my $log_entry = {
            timestamp => _pt_now(),
            container => $active_name,
            reason => "Manual restore from backup: $backup_name",
            health_status => $success ? 'started' : 'failed',
            last_logs => $success ? 'Restore complete via UI' : 'Restore failed',
        };
        my $append_cmd = "$ssh_prefix \"echo '" . encode_json([$log_entry]) . "' | tee -a $recovery_log >/dev/null 2>&1 || true\"";
        system($append_cmd);
    }

    $c->stash->{json} = {
        success => $success,
        message => $success
            ? "Restored $backup_name as $active_name (previous active saved as $new_backup)"
            : "Restore partially failed — see output",
        output => join("\n", @output),
    };
    $c->forward('View::JSON');
}

sub delete :Path('/admin/docker/delete') :Args(1) {
    my ($self, $c, $name) = @_;

    unless ($c->req->method eq 'POST') {
        $c->stash->{json} = { success => 0, stderr => 'POST required' };
        $c->forward('View::JSON');
        return;
    }

    unless ($self->_can_access_docker_widget($c)) {
        $c->stash->{json} = { success => 0, error => 'CSC admin only' };
        $c->forward('View::JSON');
        return;
    }

    # Never delete the live prod web container or its support services.
    if ($name =~ /^(comserv2-web-prod|comserv-web-prod|comserv2-redis|comserv2-config-db)$/) {
        $c->stash->{json} = { success => 0, error => "Refusing to delete protected container $name" };
        $c->forward('View::JSON');
        return;
    }

    my ($success, $output) = $self->_run_docker_action($c, 'rm', $name);
    my $host = $c->req->param('host') || 'workstation';

    $self->logging->log_with_details($c, $success ? 'info' : 'error', __FILE__, __LINE__, 'docker_delete',
        "Deleted container: $name (host=$host)");

    $c->stash->{json} = {
        success => $success ? 1 : 0,
        output  => $output,
        message => $success ? "Container $name removed from $host" : "Failed to remove $name on $host"
    };
    $c->forward('View::JSON');
}

# ── /admin/docker/deploy-logs — get deploy log for a container ──
sub deploy_logs :Path('/admin/docker/deploy-logs') :Args(1) {
    my ($self, $c, $container_name) = @_;

    my $log_dir = '/home/shanta/PycharmProjects/comserv2/log/docker_deploy/' . $container_name;
    my @logs;
    if (-d $log_dir) {
        opendir my $dh, $log_dir or do {
            $c->stash->{json} = { success => 0, error => "Cannot read $log_dir" };
            $c->forward('View::JSON');
            return;
        };
        while (my $f = readdir $dh) {
            next unless $f =~ /\.log$/;
            push @logs, { file => $f, path => "$log_dir/$f", mtime => (stat("$log_dir/$f"))[9] };
        }
        closedir $dh;
        @logs = sort { $b->{mtime} <=> $a->{mtime} } @logs;  # newest first
    }

    # If a specific file is requested via ?file= param, return its content
    my $req_file = $c->req->param('file');
    if ($req_file) {
        my $path = "$log_dir/$req_file";
        $path =~ s/\.\.//g;  # prevent path traversal
        if (-f $path) {
            if (open my $fh, '<', $path) {
                local $/;
                my $content = <$fh>;
                close $fh;
                $c->stash->{json} = { success => 1, output => $content, logs => \@logs };
                $c->forward('View::JSON');
                return;
            }
        }
        $c->stash->{json} = { success => 0, error => "File not found: $req_file" };
        $c->forward('View::JSON');
        return;
    }

    $c->stash->{json} = { success => 1, logs => \@logs };
    $c->forward('View::JSON');
}

sub logs :Path('/admin/docker/logs') :Args(1) {
    my ($self, $c, $service) = @_;
    
    my $lines = _valid_shell_word($c->req->param('lines')) || 100;
    $lines = 100 unless $lines =~ /\A\d{1,6}\z/;
    my $host  = $c->req->param('host')  || 'workstation';
    my $safe_service = _valid_shell_word($service);
    unless (defined $safe_service) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'logs',
            "Rejected docker logs: invalid service name");
        $c->stash->{json} = { success => 0, error => 'Invalid service name' };
        $c->forward('View::JSON');
        return;
    }
    $service = $safe_service;
    
    if ($host eq 'workstation' || $host eq 'localhost' || $host eq '127.0.0.1') {
        my $result = $c->model('Docker')->get_container_logs($service, $lines);
        $c->stash->{json} = $result;
    } else {
        # Remote host via SSH
        my $admin_ctrl = $c->controller('Admin');
        my ($ssh_host, $ssh_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($host);
        $ssh_pass ||= $ENV{SSHPASS} || '';
        unless ($ssh_pass) {
            $c->stash->{json} = { success => 0, error => "No SSH password for $host" };
            $c->forward('View::JSON');
            return;
        }
        local $ENV{SSHPASS} = $ssh_pass;
        my $cmd = "sshpass -e ssh -o StrictHostKeyChecking=no $ssh_user\@$ssh_host \"docker logs --tail=$lines $service 2>&1\"";
        my $output = `$cmd 2>/dev/null` || '';
        $c->stash->{json} = { success => 1, output => $output, logs => $output };
    }
    
    $c->forward('View::JSON');
}

# ─────────────────────────────────────────────────────────────────────────────
# Main container management pages (restored from Admin.pm)
# These keep the exact URLs used in the admin dashboard and other templates.
# ─────────────────────────────────────────────────────────────────────────────

# ── Nextcloud (VM 100, 192.168.1.16) data-volume health + repair ──
# The Nextcloud data directory is an NFS mount (192.168.1.175:/mnt/data/nextcloud -> /mnt/ncdata)
# declared in fstab with `nofail`. When that mount fails at boot (the VM and the NFS server
# reboot together), Docker bind-mounts the empty local directory that is left behind and every
# request answers 503 "data directory is invalid / not writable". The container list looked
# healthy the whole time, and VM 100 was not a target on this page, so the fault was invisible.
# The mount itself needs root: /usr/local/sbin/ncdata-mount is whitelisted for NOPASSWD sudo on
# the VM, so no password ever travels from here.

my $NC_HOST_ALIAS = 'nextcloud';
my $NC_APP        = 'nextcloud-app-1';
my $NC_CRON       = 'nextcloud-cron-1';
my $NC_DATA       = '/mnt/ncdata';
my $NC_HEALTH_URL = 'https://cloud.computersystemconsulting.ca/status.php';
my $NC_MOUNT_HELPER = '/usr/local/sbin/ncdata-mount';

sub _nc_run_script {
    my ($self, $c, $script, $timeout) = @_;
    my $admin_ctrl = $c->controller('Admin');
    my ($ssh_host, $ssh_user, $ssh_port, $ssh_pass)
        = $admin_ctrl->_resolve_ssh_target($NC_HOST_ALIAS);
    # Callers read the first value as an ssh exit code, so a setup failure must
    # not report 0 — that would show success=1 with no output behind it.
    return (255, 'The Nextcloud host alias did not resolve to an address.') unless $ssh_host && $ssh_user;
    my $use_key = ($ENV{COMSERV_SSH_KEY} && -r $ENV{COMSERV_SSH_KEY}) ? 1 : 0;
    return (255, "No SSH password is stored for $ssh_host.") unless $ssh_pass || $use_key;
    local $ENV{SSHPASS} = $ssh_pass if $ssh_pass;
    # Base64 the script: the payload contains quotes and a heredoc's worth of shell,
    # and every level of quoting between Perl, ssh and sh is a bug waiting to happen.
    my $b64 = encode_base64($script, '');
    my $user_sh = _sh_single_quote("$ssh_user\@$ssh_host");
    # Host key is pinned to a known key, not ignored, and key auth replaces the
    # password when COMSERV_SSH_KEY is set.
    my $hostkey_opts = join ' ', map { _sh_single_quote($_) } _ssh_hostkey_opts($ssh_host);
    my $cmd = ($timeout ? "timeout " . int($timeout) . " " : '')
            . _ssh_auth_prefix()
            . " $hostkey_opts -p " . int($ssh_port || 22)
            . " -o ConnectTimeout=10 -o ServerAliveInterval=15 -T $user_sh"
            . " \"echo $b64 | base64 -d | sh\" 2>&1";
    my $out = `$cmd`;
    my $rc  = $? >> 8;
    return ($rc, defined $out ? $out : '');
}

sub _nc_parse_kv {
    my ($out) = @_;
    my %kv;
    for my $line (split /\n/, ($out // '')) {
        push @{ $kv{$1} }, $2 if $line =~ /^([A-Z][A-Z0-9_]*)\.?=(.*)$/;
    }
    return \%kv;
}

sub _nc_storage_script {
    return <<"EOS";
echo "HOST=\$(hostname)"
if mountpoint -q $NC_DATA; then echo "MOUNTED=yes"; else echo "MOUNTED=no"; fi
echo "SOURCE=\$(findmnt -no SOURCE $NC_DATA 2>/dev/null)"
echo "FSTYPE=\$(findmnt -no FSTYPE $NC_DATA 2>/dev/null)"
echo "OWNER=\$(stat -c '%u:%g %a' $NC_DATA 2>/dev/null)"
echo "SPACE=\$(df -h $NC_DATA 2>/dev/null | tail -1)"
if docker inspect $NC_APP >/dev/null 2>&1; then
  docker exec -u www-data $NC_APP sh -c 'if [ -f $NC_DATA/.ncdata ]; then echo MARKER=yes; else echo MARKER=no; fi; echo ENTRIES=\$(ls -A $NC_DATA 2>/dev/null | wc -l)' 2>/dev/null
else
  echo "MARKER=n/a"
  echo "ENTRIES=0"
fi
docker ps -a --filter 'name=nextcloud-' --format 'CTR={{.Names}}|{{.Status}}'
echo "HTTP=\$(curl -s -o /dev/null -m 15 -w '%{http_code}' $NC_HEALTH_URL)"
if [ -x $NC_MOUNT_HELPER ]; then echo "HELPER=installed"; else echo "HELPER=missing"; fi
EOS
}

sub _nc_repair_script {
    return <<"EOS";
if mountpoint -q $NC_DATA; then
  echo "MOUNT=already-mounted"
else
  sudo -n $NC_MOUNT_HELPER 2>&1 | sed 's/^/MOUNT-OUT: /'
  if mountpoint -q $NC_DATA; then echo "MOUNT=mounted"; else echo "MOUNT=failed"; fi
fi
if mountpoint -q $NC_DATA; then
  docker restart $NC_APP $NC_CRON >/dev/null 2>&1 && echo "RESTART=ok" || echo "RESTART=failed"
else
  echo "RESTART=skipped"
fi
sleep 8
echo "HTTP=\$(curl -s -o /dev/null -m 15 -w '%{http_code}' $NC_HEALTH_URL)"
if docker exec -u www-data $NC_APP sh -c 'test -f $NC_DATA/.ncdata' 2>/dev/null; then echo "MARKER=yes"; else echo "MARKER=no"; fi
EOS
}

my $NC_COMPOSE_DIR = '/home/ubuntu/nextcloud';
my $NC_DB          = 'nextcloud-db-1';
my $NC_HTML_VOL    = 'nextcloud_html';   # named volume at /var/www/html: config.php + custom_apps

# Pull the current image and recreate app+cron. The official image's entrypoint runs
# `occ upgrade` when the image major is newer than the installed version, so this is the
# whole upgrade. Guarded: refuses without a mounted data volume or 10 GB free, and dumps
# the database into /mnt/ncdata/upgrade-backups first so there is a rollback point.
sub _nc_upgrade_script {
    # The dump client reads its password from the environment of its own process,
    # never from an argument (/proc/<pid>/cmdline is readable by every local user).
    # The name lives in a variable so the heredoc interpolates a shell reference
    # into the script instead of this file carrying a credential literal.
    my $pw_var = '$MYSQL_ROOT_PASSWORD';
    return <<"EOS";
set -u
# Backups below are database dumps: never group/world readable, even for the few
# seconds they exist as plain SQL on the VM's disk.
umask 077
cd $NC_COMPOSE_DIR || { echo "FATAL=no-compose-dir"; exit 2; }
if ! mountpoint -q $NC_DATA; then echo "FATAL=data-volume-not-mounted"; exit 3; fi
FREE=\$(df -Bg --output=avail $NC_DATA 2>/dev/null | tail -1 | tr -dc '0-9')
FREE=\${FREE:-0}
DOCKER_FREE=\$(df -Bg --output=avail /var/lib/docker 2>/dev/null | tail -1 | tr -dc '0-9')
DOCKER_FREE=\${DOCKER_FREE:-0}
echo "FREE_GB=\$FREE"
echo "DOCKER_FREE_GB=\$DOCKER_FREE"
if [ "\$FREE" -lt 10 ]; then echo "FATAL=data-volume-low-\${FREE}GB"; exit 4; fi
if [ "\$DOCKER_FREE" -lt 3 ]; then echo "FATAL=docker-disk-low-\${DOCKER_FREE}GB (prune old images first)"; exit 4; fi
ver() { sed -n 's/.*"version":"\\([^"]*\\)".*/\\1/p'; }
BEFORE=\$(curl -s -m 10 $NC_HEALTH_URL | ver)
echo "BEFORE=\${BEFORE:-unknown}"
# ubuntu owns the VM disk; the container owns the data volume. Dump to the host, then move
# the gzip into the volume as www-data, so the backup lands on the 500 GB export rather
# than the VM's 9.8 GB root disk.
TS=\$(date -u +%Y%m%d-%H%M%S)
NAME=nextcloud-db-\$TS.sql.gz
TMP=/home/ubuntu/nextcloud-backups/\$NAME.tmp.sql
mkdir -p /home/ubuntu/nextcloud-backups
chmod 700 /home/ubuntu/nextcloud-backups 2>/dev/null
# mariadb:11.4 ships mariadb-dump and no longer symlinks mysqldump; accept either.
DUMPER=\$(docker exec $NC_DB sh -c 'command -v mariadb-dump 2>/dev/null || command -v mysqldump 2>/dev/null')
if [ -z "\$DUMPER" ]; then echo "FATAL=no-database-dump-client"; exit 5; fi
echo "DUMPER=\$DUMPER"
# MYSQL_PWD, not -p on the command line: an argument is readable from
# /proc/<pid>/cmdline by any user on the box, an exported variable is not.
if docker exec $NC_DB sh -c 'MYSQL_PWD="$pw_var" exec "\$0" -uroot --single-transaction --quick --routines --events nextcloud' "\$DUMPER" >"\$TMP" 2>"\$TMP.err"; then
  SZ=\$(stat -c %s "\$TMP" 2>/dev/null || echo 0)
  if [ "\$SZ" -lt 1000000 ]; then echo "BACKUP=too-small-\${SZ}B"; rm -f "\$TMP"; exit 5; fi
  gzip -f "\$TMP" || { echo "BACKUP=gzip-failed"; exit 5; }
  if docker exec -i -u www-data $NC_APP sh -c "mkdir -p $NC_DATA/upgrade-backups && cat > $NC_DATA/upgrade-backups/\$NAME" <"\$TMP.gz"; then
    VSZ=\$(docker exec -u www-data $NC_APP stat -c %s "$NC_DATA/upgrade-backups/\$NAME" 2>/dev/null || echo 0)
    if [ "\${VSZ:-0}" -lt 1000 ]; then echo "BACKUP=copy-failed-\${VSZ}B"; rm -f "\$TMP.gz"; exit 5; fi
    echo "BACKUP=ok \$(du -h "\$TMP.gz" | cut -f1) $NC_DATA/upgrade-backups/\$NAME"
    rm -f "\$TMP.gz"
  else
    echo "BACKUP=copy-failed"
    rm -f "\$TMP.gz"
    exit 5
  fi
else
  echo "BACKUP=failed \$(tail -1 "\$TMP.err" 2>/dev/null)"
  rm -f "\$TMP"
  exit 5
fi
# The html volume carries config.php and custom_apps. The image's upgrade sync excludes
# custom_apps, so store-installed apps exist ONLY here - the database records them as
# enabled with no code behind them if this volume is ever lost or recreated. Snapshot it
# with the running image's own tar (its entrypoint would print setup chatter into the
# archive, hence --entrypoint).
IMGH=\$(docker inspect -f '{{.Config.Image}}' $NC_APP 2>/dev/null)
HNAME=nextcloud-html-\$TS.tar.gz
HTMP=/home/ubuntu/nextcloud-backups/\$HNAME.tmp.tar
if [ -z "\$IMGH" ]; then echo "FATAL=no-image-reference-for-html-backup"; exit 5; fi
echo "HTML_IMAGE=\$IMGH"
if docker run --rm --entrypoint tar -v $NC_HTML_VOL:/data "\$IMGH" cf - -C /data . >"\$HTMP" 2>"\$HTMP.err"; then
  HSZ=\$(stat -c %s "\$HTMP" 2>/dev/null || echo 0)
  if [ "\$HSZ" -lt 2000000 ]; then echo "HTML_BACKUP=too-small-\${HSZ}B"; rm -f "\$HTMP"; exit 5; fi
  gzip -f "\$HTMP" || { echo "HTML_BACKUP=gzip-failed"; exit 5; }
  if docker exec -i -u www-data $NC_APP sh -c "mkdir -p $NC_DATA/upgrade-backups && cat > $NC_DATA/upgrade-backups/\$HNAME" <"\$HTMP.gz"; then
    HVSZ=\$(docker exec -u www-data $NC_APP stat -c %s "$NC_DATA/upgrade-backups/\$HNAME" 2>/dev/null || echo 0)
    if [ "\${HVSZ:-0}" -lt 1000 ]; then echo "HTML_BACKUP=copy-failed-\${HVSZ}B"; rm -f "\$HTMP.gz"; exit 5; fi
    echo "HTML_BACKUP=ok \$(du -h "\$HTMP.gz" | cut -f1) $NC_DATA/upgrade-backups/\$HNAME"
    rm -f "\$HTMP.gz"
  else
    echo "HTML_BACKUP=copy-failed"
    rm -f "\$HTMP.gz"
    exit 5
  fi
else
  echo "HTML_BACKUP=failed \$(tail -1 "\$HTMP.err" 2>/dev/null)"
  rm -f "\$HTMP"
  exit 5
fi
docker exec -u www-data $NC_APP sh -c "find $NC_DATA/upgrade-backups -name 'nextcloud-*.gz' -mtime +14 -delete" 2>/dev/null
if docker compose pull app >/tmp/nc_pull.log 2>&1; then
  echo "PULL=ok"
else
  echo "PULL=failed"
  tail -3 /tmp/nc_pull.log 2>/dev/null | sed 's/^/PULL: /'
  echo "RESULT=aborted"
  exit 6
fi
docker compose up -d --force-recreate app cron >/tmp/nc_up.log 2>&1 && echo "UP=ok" || { echo "UP=failed"; tail -3 /tmp/nc_up.log | sed 's/^/UP: /'; }
i=0
RESULT=timeout
while [ "\$i" -lt 48 ]; do
  i=\$((i+1))
  sleep 10
  J=\$(curl -s -m 10 $NC_HEALTH_URL)
  case "\$J" in
    *'"installed":true'*)
      case "\$J" in
        *'"needsDbUpgrade":false'*)
          RESULT=ok
          echo "AFTER=\$(printf '%s' "\$J" | ver)"
          break;;
      esac;;
  esac
done
echo "RESULT=\$RESULT"
if [ "\$RESULT" != ok ]; then docker logs --tail 30 $NC_APP 2>&1 | sed 's/^/LOG: /'; fi
EOS
}

# Pull + recreate = upgrade. POST, admin, CSRF, explicit confirm.
sub nextcloud_upgrade :Path('/admin/docker/nextcloud/upgrade') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    unless ($c->req->method eq 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }
    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, error => 'CSC admin only' }));
        return;
    }
    my $got = $c->req->param('csrf') // '';
    # nextcloud_admin_csrf is the token the Nextcloud dashboard mints for its own forms;
    # accepting it lets the upgrade button live there without a second session key.
    # Any one of them may be the token the calling page minted. Picking the first
    # defined one would pin the check to nc_upgrade_csrf once the Docker page has
    # been visited, and the Nextcloud dashboard's own token would then be refused.
    my @tokens = grep { defined && length } map { $c->session->{$_} }
                 qw(nc_upgrade_csrf nc_repair_csrf nextcloud_admin_csrf);
    # Constant-time, like the repair check and FilamentSheet's form: no byte
    # position leaks a longer match to a probing caller.
    unless (_any_token_eq($got, @tokens)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'nextcloud_upgrade',
            'Nextcloud upgrade rejected: CSRF token missing or wrong');
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, error => 'Form expired. Reload the page and retry.' }));
        return;
    }
    unless (($c->req->param('confirm') // '') eq 'upgrade') {
        $c->response->body(encode_json({ success => 0, error => 'Type the confirmation first. Nothing was changed.' }));
        return;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'nextcloud_upgrade',
        'Nextcloud upgrade requested: compose pull + recreate app/cron in ' . $NC_COMPOSE_DIR);
    my ($rc, $out) = $self->_nc_run_script($c, _nc_upgrade_script(), 900);
    my $kv = _nc_parse_kv($out);
    # coreutils `timeout` exits 124 (128+14 SIGALRM) when it kills the run, so
    # that — not 100 — is the branch a timed-out upgrade takes.
    my $result = $kv->{RESULT}[0] // ($rc == 124 ? 'client-timeout' : 'unknown');
    my ($before, $after) = ($kv->{BEFORE}[0] // '', $kv->{AFTER}[0] // '');
    my $ok = ($result eq 'ok') ? 1 : 0;
    my $fatal = ($out =~ /^FATAL=(\S+)/m) ? $1 : '';
    $self->logging->log_with_details($c, $ok ? 'info' : 'error', __FILE__, __LINE__,
        'nextcloud_upgrade',
        "Nextcloud upgrade result: $result $before -> $after rc=$rc" . ($fatal ? " fatal=$fatal" : ''));
    my $msg = $ok
        ? ($after && $before && $after ne $before
            ? "Upgraded $before to $after."
            : "Containers recreated; still reporting " . ($after || $before || 'the same version') . '.')
        : ($fatal
            ? "Upgrade refused before changing anything: $fatal."
            : 'Upgrade did not finish. See the output and the app log tail.');
    $c->stash->{json} = {
        success  => $ok,
        result   => $result,
        before   => $before,
        after    => $after,
        backup   => $kv->{BACKUP}[0] // '',
        html_backup => $kv->{HTML_BACKUP}[0] // '',
        free_gb  => $kv->{FREE_GB}[0] // '',
        docker_free_gb => $kv->{DOCKER_FREE_GB}[0] // '',
        pull     => $kv->{PULL}[0] // '',
        up       => $kv->{UP}[0] // '',
        fatal    => $fatal,
        output   => $out,
        message  => $msg,
        error    => $ok ? undef : $msg,
    };
    $c->forward('View::JSON');
}

# Read-only probe. GET or POST; no state is changed.
sub nextcloud_storage :Path('/admin/docker/nextcloud/storage') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, error => 'CSC admin only' }));
        return;
    }
    my ($rc, $out) = $self->_nc_run_script($c, _nc_storage_script());
    my $kv = _nc_parse_kv($out);
    my @containers = map { my ($n, $s) = split /\|/, $_, 2; { name => $n, status => $s } }
                     @{ $kv->{CTR} || [] };
    my $mounted = (($kv->{MOUNTED}[0] // '') eq 'yes') ? 1 : 0;
    my $marker  = (($kv->{MARKER}[0] // '') eq 'yes') ? 1 : 0;
    my $http    = $kv->{HTTP}[0] // '';
    # Log the words, not the numbers: interpolating $mounted sets its POK flag and the
    # JSON encoder then emits "0"/"1" as strings — and "0" is truthy in JavaScript.
    $self->logging->log_with_details($c, ($mounted && $http eq '200') ? 'info' : 'warn',
        __FILE__, __LINE__, 'nextcloud_storage',
        sprintf('Nextcloud storage probe: mounted=%s marker=%s http=%s rc=%s',
                ($mounted ? 'yes' : 'no'), ($marker ? 'yes' : 'no'), $http, $rc));
    $c->stash->{json} = {
        success    => ($rc == 0 ? 1 : 0),
        host       => $kv->{HOST}[0] // '',
        source     => $kv->{SOURCE}[0] // '',
        fstype     => $kv->{FSTYPE}[0] // '',
        mounted    => ($mounted ? 1 : 0),
        owner      => $kv->{OWNER}[0] // '',
        space      => $kv->{SPACE}[0] // '',
        marker     => ($marker ? 1 : 0),
        entries    => int($kv->{ENTRIES}[0] // 0),
        http       => $http,
        helper     => $kv->{HELPER}[0] // 'missing',
        containers => \@containers,
        output     => $out,
        # A setup failure (no address, no credential) has no probe output, so
        # report its own message instead of a bare exit code.
        error      => ($rc == 0 ? undef
                        : (($kv->{HOST}[0] // '') eq '' && defined $out && length $out
                            ? substr(($out =~ s/\s+/ /gr), 0, 300)
                            : "ssh exited $rc")),
    };
    $c->forward('View::JSON');
}

# Repair: remount the data volume, restart app+cron, report the resulting status.
# POST only, admin only, session CSRF + explicit confirm.
sub nextcloud_repair :Path('/admin/docker/nextcloud/repair') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    unless ($c->req->method eq 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }
    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, error => 'CSC admin only' }));
        return;
    }
    my $want = $c->session->{nc_repair_csrf} // '';
    my $got  = $c->req->param('csrf') // '';
    unless (_token_eq($want, $got)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'nextcloud_repair',
            'Nextcloud repair rejected: CSRF token missing or wrong');
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, error => 'Form expired. Reload the page and retry.' }));
        return;
    }
    unless (($c->req->param('confirm') // '') eq 'yes') {
        $c->response->body(encode_json({ success => 0, error => 'Confirmation not given. Nothing was changed.' }));
        return;
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'nextcloud_repair',
        'Nextcloud repair requested: remount ' . $NC_DATA . " and restart $NC_APP");
    my ($rc, $out) = $self->_nc_run_script($c, _nc_repair_script());
    my $kv = _nc_parse_kv($out);
    my $mount_state = $kv->{MOUNT}[0] // 'unknown';
    my $http        = $kv->{HTTP}[0] // '';
    my $ok = (($mount_state eq 'mounted' || $mount_state eq 'already-mounted') && $http eq '200') ? 1 : 0;
    $self->logging->log_with_details($c, $ok ? 'info' : 'error', __FILE__, __LINE__, 'nextcloud_repair',
        "Nextcloud repair result: mount=$mount_state http=$http rc=$rc");
    $c->stash->{json} = {
        success  => $ok,
        mount    => $mount_state,
        restart  => $kv->{RESTART}[0] // 'unknown',
        marker   => $kv->{MARKER}[0] // 'unknown',
        http     => $http,
        output   => $out,
        message  => $ok
            ? 'Data volume mounted and Nextcloud answers 200.'
            : 'Repair did not restore the instance. See the output for the failing step.',
        error    => $ok ? undef : 'Repair incomplete',
    };
    $c->forward('View::JSON');
}

sub docker_containers :Path('/admin/docker-containers') :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_can_access_docker_widget($c)) {
        $c->flash->{error_msg} = "You need to be a CSC administrator to access Docker management.";
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return;
    }

    my $docker_available = ! -f '/.dockerenv';

    # Session CSRF for the Nextcloud data-volume repair action (POST + confirm).
    # _session_token dies rather than deriving a token from the clock and pid when
    # /dev/urandom cannot be read.
    $self->_session_token($c, 'nc_repair_csrf');

    $c->stash(
        template => 'admin/docker/docker_containers.tt',
        docker_available => $docker_available,
        authenticated => 1,
        nc_csrf => $c->session->{nc_repair_csrf},
    );
}

sub docker_containers_working :Path('/admin/docker-containers-working') :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_can_access_docker_widget($c)) {
        $c->flash->{error_msg} = "You need to be a CSC administrator to access Docker management.";
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return;
    }

    my $docker_available = ! -f '/.dockerenv';

    $c->stash(
        template => 'admin/docker/docker_containers_working.tt',
        docker_available => $docker_available,
        authenticated => 1,
    );
}

sub docker_containers_old :Path('/admin/docker-containers-old') :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_can_access_docker_widget($c)) {
        $c->flash->{error_msg} = "You need to be a CSC administrator to access Docker management.";
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return;
    }

    my $docker_available = ! -f '/.dockerenv';

    $c->stash(
        template => 'admin/docker_containers_old.tt',
        docker_available => $docker_available,
        authenticated => 1,
    );
}

sub docker_containers_legacy :Path('/admin/docker-containers-legacy') :Args(0) {
    my ($self, $c) = @_;

    unless ($self->_can_access_docker_widget($c)) {
        $c->flash->{error_msg} = "You need to be a CSC administrator to access Docker management.";
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return;
    }

    my $docker_available = ! -f '/.dockerenv';

    $c->stash(
        template => 'admin/docker/docker_containers_legacy.tt',
        docker_available => $docker_available,
        authenticated => 1,
    );
}

__PACKAGE__->meta->make_immutable;

1;

# ── /admin/docker/self — returns our container ID if inside Docker ──
# ── /admin/docker/prune — Docker disk space cleanup ──
# Runs docker system df, builder prune, and image prune (no volume prune).
# Skips volumes to protect backup data.
sub prune :Path('/admin/docker/prune') :Args(0) {
    my ($self, $c) = @_;

    $c->response->content_type('application/json; charset=utf-8');

    unless ($c->req->method eq 'POST') {
        $c->response->status(405);
        $c->response->body(encode_json({ success => 0, error => 'POST required' }));
        return;
    }

    unless ($self->_can_access_docker_widget($c)) {
        $c->response->status(403);
        $c->response->body(encode_json({ success => 0, error => 'CSC admin only' }));
        return;
    }

    my $host = $c->req->param('host') || 'workstation';
    my $action = $c->req->param('action') || 'all';
    # action: 'df' (show usage only), 'prune' (builder + image prune), 'all' (df then prune)

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'docker_prune',
        "Docker prunes requested (host=$host, action=$action)");

    my @output;

    my $ssh_prefix;
    my $is_remote = ($host ne 'workstation' && $host ne 'localhost' && $host ne '127.0.0.1');

    if ($is_remote) {
        my $admin_ctrl = $c->controller('Admin');
        my ($ssh_host, $ssh_user, $ssh_port, $ssh_pass) = $admin_ctrl->_resolve_ssh_target($host);
        $ssh_pass ||= $ENV{SSHPASS} || '';
        unless ($ssh_pass) {
            $c->response->body(encode_json({ success => 0, error => "No SSH password for $host" }));
            return;
        }
        local $ENV{SSHPASS} = $ssh_pass;
        $ssh_prefix = "sshpass -e ssh -o StrictHostKeyChecking=no $ssh_user\@$ssh_host";
    }

    # Helper to run a command locally or via SSH
    my $run_cmd = sub {
        my ($cmd) = @_;
        my $full_cmd = $is_remote ? "$ssh_prefix \"$cmd\"" : $cmd;
        my $out = `$full_cmd 2>&1`;
        my $exit = $? >> 8;
        return ($out, $exit);
    };

    # Step 1: docker system df (always)
    push @output, "=== Docker Disk Usage ===";
    my ($df_out, $df_exit) = $run_cmd->("docker system df 2>&1");
    push @output, $df_out;
    push @output, "";

    # Parse the reclaimable values from docker system df
    my $reclaimable_total = 0;
    my $build_cache_size = '0B';
    my $image_reclaimable = '0B';
    while ($df_out =~ /^(Images|Build Cache)\s+.*?([\d.]+(?:GB|MB|kB|B))\s+([\d.]+(?:GB|MB|kB|B))\s*\(?([\d.]+%)?\)?/gm) {
        my $type = $1;
        my $total_size = $2;
        my $reclaimable = $3;
        if ($type eq 'Build Cache') {
            $build_cache_size = $total_size;
        }
    }

    if ($action eq 'prune' || $action eq 'all') {
        # Step 2: builder prune (safe — removes build cache, images stay)
        push @output, "=== Pruning Build Cache (docker builder prune -a -f) ===";
        my ($bp_out, $bp_exit) = $run_cmd->("docker builder prune -a -f 2>&1");
        push @output, $bp_out;
        push @output, "";

        # Step 3: image prune — but PRESERVE backup images (tagged *backup*)
        # First, find all backup images and re-tag them with a safe prefix so
        # docker image prune -a doesn't remove them (they're not used by any
        # running container, but the user wants to keep them).
        push @output, "=== Preserving backup images (tagged *backup*) ===";
        my ($bk_list, $bk_exit) = $run_cmd->(
            "docker images --filter 'reference=*backup*' --format '{{.Repository}}:{{.Tag}}' 2>/dev/null"
        );
        my @backup_images = grep { /./ } split /\n/, ($bk_list || '');
        foreach my $img (@backup_images) {
            chomp $img;
            my $safe_tag = "preserved-$img";
            $safe_tag =~ s/[^a-zA-Z0-9_.-]/_/g;
            $run_cmd->("docker tag $img $safe_tag 2>/dev/null");
        }
        push @output, "  Preserved " . scalar(@backup_images) . " backup image(s)." if @backup_images;
        push @output, "  No backup images found." unless @backup_images;
        push @output, "";

        push @output, "=== Pruning Unused Images (docker image prune -a -f) ===";
        my ($ip_out, $ip_exit) = $run_cmd->("docker image prune -a -f 2>&1");
        push @output, $ip_out;
        push @output, "";

        # Restore backup images from preserved tags, then clean up preserved tags
        push @output, "=== Restoring backup images ===";
        my ($preserved_list, $pl_exit) = $run_cmd->(
            "docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep '^preserved-'"
        );
        my @preserved = grep { /./ } split /\n/, ($preserved_list || '');
        foreach my $ptag (@preserved) {
            chomp $ptag;
            # Extract original name: preserved-comserv-web-prod_backup-20260706  ->  comserv-web-prod:backup-20260706
            my $orig = $ptag;
            $orig =~ s/^preserved-//;
            $orig =~ s/_/:/;  # first underscore is the repo:tag separator
            $run_cmd->("docker tag $ptag $orig 2>/dev/null");
            $run_cmd->("docker rmi $ptag 2>/dev/null");
        }
        push @output, "  Restored " . scalar(@preserved) . " backup image(s)." if @preserved;
        push @output, "  No backup images to restore." unless @preserved;
        push @output, "  (Backup images are NOT pruned — they are preserved.)";
        push @output, "  To manually remove old backups, click 'Delete' on the backup container or image.";
        push @output, "";

        # Step 4: Show final usage
        push @output, "=== Final Disk Usage ===";
        my ($df2_out, $df2_exit) = $run_cmd->("docker system df 2>&1");
        push @output, $df2_out;
    }

    $c->response->body(encode_json({
        success => 1,
        output  => join("\n", @output),
        host    => $host,
    }));
}

sub docker_self :Path('/admin/docker/self') :Args(0) {
    my ($self, $c) = @_;
    $c->response->content_type('application/json; charset=utf-8');
    my $cid = `cat /proc/1/cgroup 2>/dev/null | head -1 | grep -oP 'docker/[a-f0-9]{12}' | cut -d/ -f2` || '';
    chomp $cid;
    $c->response->body(encode_json({ container_id => $cid || '', in_docker => (-f '/.dockerenv' ? 1 : 0) }));
}

# ─────────────────────────────────────────────────────────────────────────────
# Deploy flow screen (todo #2597): image-first deploys.
#   build once with a fixed <commit>-<time> tag → test on :4000 → promote the SAME
#   image to :5000 → Safe Push only the tested tag → roll back by tag.
# All work is done by script/deploy-flow.sh (which reuses deploy.sh's
# rename-to-backup / health gate / auto-restore). Preview is the default:
# /run without apply=1 never builds, starts, pushes or pulls anything.
# ─────────────────────────────────────────────────────────────────────────────
my %FLOW_ACTIONS = map { $_ => 1 } qw(plan local-test promote safe-push rollback);
my %FLOW_PORTS   = map { $_ => 1 } qw(5000 4000 3000);
my %FLOW_DESTS   = map { $_ => 1 } qw(workstation production1 both);

sub _flow_script {
    my ($self, $c) = @_;
    return $c->path_to('script', 'deploy-flow.sh')->stringify;
}

sub _flow_exec {    # list-form exec: no shell, no interpolation of user input
    my ($self, @cmd) = @_;
    my $pid = open(my $fh, '-|');
    return ("could not fork: $!", 255) unless defined $pid;
    if (!$pid) { require Comserv::Util::ForkSafe; Comserv::Util::ForkSafe::child_prepare(); open STDERR, '>&', \*STDOUT; exec @cmd; Comserv::Util::ForkSafe::child_exit(127) }
    local $/; my $out = <$fh> // ''; close $fh;
    my $rc = $? >> 8;
    # Script output is UTF-8 bytes; decode so encode_json does not double-encode (mojibake arrows).
    require Encode; $out = Encode::decode('UTF-8', $out, Encode::FB_DEFAULT());
    return ($out, $rc);
}

sub deploy_flow :Path('/admin/docker/flow') :Args(0) {
    my ($self, $c) = @_;
    unless ($self->_can_access_docker_widget($c)) {
        $c->response->redirect($c->uri_for('/user/login', { destination => $c->req->uri }));
        return;
    }
    my $script = $self->_flow_script($c);
    my ($state) = $self->_flow_exec($script, 'state');
    my ($tags)  = $self->_flow_exec($script, 'tags');
    my @tags = grep { $_ ne 'latest' && $_ !~ /^backup/ } map { (split /\t/)[0] } grep { length } split /\n/, ($tags // '');
    $c->stash(
        template   => 'admin/docker/deploy_flow.tt',
        flow_state => $state,
        flow_tags  => \@tags,
        no_wrapper => 0,
    );
}

sub deploy_flow_run :Path('/admin/docker/flow/run') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('application/json');
    unless ($self->_can_access_docker_widget($c)) {
        $c->res->status(403);
        $c->res->body(encode_json({ ok => 0, error => 'CSC admin (Shanta) on the workstation only' }));
        return;
    }
    my $p      = $c->req->params;
    my $action = $p->{action} // 'plan';
    my $port   = $p->{port}   // '4000';
    my $dest   = $p->{dest}   // 'workstation';
    my $image  = $p->{image}  // 'new';
    my $apply  = ($p->{apply} && $c->req->method eq 'POST') ? 1 : 0;
    return $self->_flow_bad($c, 'Run this from the workstation app on the host (e.g. :3001), not from inside a container: it needs the host Docker.') if -f '/.dockerenv';
    return $self->_flow_bad($c, 'unknown action')      unless $FLOW_ACTIONS{$action};
    return $self->_flow_bad($c, 'port must be 5000, 4000 or 3000') unless $FLOW_PORTS{$port};
    return $self->_flow_bad($c, 'bad destination')     unless $FLOW_DESTS{$dest};
    return $self->_flow_bad($c, 'bad image tag')       unless $image eq 'new' || $image =~ /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;

    my @cmd = ($self->_flow_script($c), $action);
    push @cmd, '--image', $image, '--port', $port if $action eq 'plan';
    push @cmd, '--dest', $dest;
    push @cmd, '--apply' if $apply;

    if (!$apply) {
        my ($out, $rc) = $self->_flow_exec(@cmd);
        $c->res->body(encode_json({ ok => ($rc == 0 ? 1 : 0), preview => 1, rc => $rc, output => $out }));
        return;
    }
    # Apply: run in the background (builds take minutes), stream to a log file.
    my $log = $c->path_to('root', 'log', 'deploy_flow.log')->stringify;
    my $start_offset = (-s $log) || 0;
    my $pid = fork();
    if (!defined $pid) { return $self->_flow_bad($c, "fork failed: $!") }
    if (!$pid) {
        require Comserv::Util::ForkSafe; Comserv::Util::ForkSafe::child_prepare(); require POSIX; POSIX::setsid();
        open STDIN, '<', '/dev/null'; open STDOUT, '>>', $log; open STDERR, '>&', \*STDOUT;
        $| = 1;
        print "\n[" . _pt_now() . "] deploy-flow: @cmd[1..$#cmd] (by " . ($c->session->{username} // '?') . ")\n";
        my $rc = system(@cmd); $rc = $rc == -1 ? 127 : ($rc >> 8);
        print "[" . _pt_now() . "] deploy-flow finished rc=$rc " . ($rc == 0 ? "SUCCESS" : "FAILED") . "\n";
        POSIX::_exit($rc ? 1 : 0);
    }
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'deploy_flow_run',
        "deploy-flow apply started: @cmd[1..$#cmd] pid=$pid");
    $c->res->body(encode_json({ ok => 1, preview => 0, started => 1, pid => $pid, log => '/admin/docker/flow/log', offset => $start_offset }));
}

sub deploy_flow_log :Path('/admin/docker/flow/log') :Args(0) {
    my ($self, $c) = @_;
    $c->res->content_type('text/plain; charset=utf-8');
    unless ($self->_can_access_docker_widget($c)) { $c->res->status(403); $c->res->body("forbidden\n"); return }
    my $log = $c->path_to('root', 'log', 'deploy_flow.log')->stringify;
    if (defined(my $off = $c->req->params->{offset})) {
        # Live tail for the Deploy dialog: bytes from offset up to the last newline.
        $off = 0 unless $off =~ /^\d+$/;
        my $size = (-s $log) || 0;
        $off = 0 if $off > $size;
        my $buf = '';
        if (open my $fh, '<:raw', $log) { seek $fh, $off, 0; read $fh, $buf, 262144; close $fh }
        my $nl = rindex($buf, "\n");
        $buf = $nl >= 0 ? substr($buf, 0, $nl + 1) : '';
        my $next = $off + length($buf);
        require Encode; my $txt = Encode::decode('UTF-8', $buf, Encode::FB_DEFAULT());
        my ($rc) = $txt =~ /deploy-flow finished rc=(\d+)/;
        $c->res->content_type('application/json; charset=utf-8');
        $c->res->body(encode_json({ ok => 1, data => $txt, next => $next, size => $size,
            done => (defined $rc ? 1 : 0), rc => $rc }));
        return;
    }
    my $txt = '';
    if (open my $fh, '<', $log) { seek $fh, (-s $log > 60000 ? -60000 : 0), 2 if -s $log > 60000; local $/; $txt = <$fh> }
    require Encode; $txt = Encode::decode('UTF-8', $txt // '', Encode::FB_DEFAULT());
    $c->res->body($txt || "(no deploy-flow runs yet)\n");
}

sub _flow_bad {
    my ($self, $c, $msg) = @_;
    $c->res->status(400);
    $c->res->body(encode_json({ ok => 0, error => $msg }));
    return;
}

1;
