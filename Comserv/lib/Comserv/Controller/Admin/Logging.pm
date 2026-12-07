package Comserv::Controller::Admin::Logging;

use Moose;
use namespace::autoclean;
use File::Spec;
use File::Basename;
use Cwd qw(abs_path);
use Comserv::Util::Logging;
use Comserv::Util::AdminAuth;

BEGIN { extends 'Comserv::Controller::Base'; }

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

sub index :Path('/admin/logging') :Args(0) {
    my ($self, $c) = @_;

    $c->stash(template => 'admin/Logging/AdminLoggingIndex.tt');

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'index', 
        'Loading logging administration interface');
    
    # Refresh settings from DB
    $self->logging->refresh_settings($c);

    my $log_file = $self->logging->{LOG_FILE} || $ENV{COMSERV_LOG_FILE};
    
    # If not found, try to find it where we expect
    unless ($log_file && -e $log_file) {
         my $base_dir = $ENV{'COMSERV_NFS_LOG_DIR'} // $ENV{'COMSERV_LOG_DIR'} // File::Spec->catdir($c->config->{home}, '..');
         $log_file = File::Spec->catfile($base_dir, "logs", "application.log") unless $ENV{'COMSERV_NFS_LOG_DIR'};
         $log_file = File::Spec->catfile($base_dir, "application.log") if $ENV{'COMSERV_NFS_LOG_DIR'};
    }

    my @archived_logs;
    if ($log_file && -e $log_file) {
        my ($filename, $directories, $suffix) = fileparse($log_file);
        my $archive_dir = File::Spec->catdir($directories, 'archive');
        
        if (-d $archive_dir) {
            opendir(my $dh, $archive_dir);
            while (my $file = readdir($dh)) {
                next if $file =~ /^\./;
                my $path = File::Spec->catfile($archive_dir, $file);
                push @archived_logs, {
                    name => $file,
                    path => $path,
                    size => sprintf("%.2f KB", (-s $path) / 1024),
                    mtime => (stat($path))[9]
                };
            }
            closedir($dh);
            @archived_logs = sort { $b->{mtime} <=> $a->{mtime} } @archived_logs;
        }
    }

    # Fetch recent logs from database with filtering
    my @db_logs;
    my $search_params = {};
    my $filter_level = $c->req->param('filter_level');
    my $filter_sitename = $c->req->param('filter_sitename');
    my $filter_username = $c->req->param('filter_username');
    my $search_text = $c->req->param('search_text');

    $search_params->{level} = $filter_level if $filter_level;
    $search_params->{sitename} = $filter_sitename if $filter_sitename;
    $search_params->{username} = $filter_username if $filter_username;
    $search_params->{message} = { -like => "%$search_text%" } if $search_text;

    my $db_error = '';
    my $total_count = 0;
    my @base_cols = qw(id timestamp level file line subroutine message sitename username);
    my @all_cols  = (@base_cols, 'system_identifier');

    my $fetch_logs = sub {
        my ($schema, $cols) = @_;
        my %opts = ( order_by => { -desc => 'id' }, rows => 100 );
        $opts{columns} = $cols if $cols;
        my $rs = $schema->resultset('SystemLog')->search($search_params, \%opts);
        my @rows;
        while (my $log = $rs->next) {
            my $instance = eval { $log->system_identifier } // '';
            if (!$instance && ($log->message // '') =~ /^\[HEALTH\]\[[^\]]+\]\[([^\]]+)\]/) {
                $instance = $1;
            }
            push @rows, {
                timestamp         => $log->timestamp,
                level             => $log->level,
                subroutine        => $log->subroutine,
                message           => $log->message,
                file              => basename($log->file),
                line              => $log->line,
                username          => $log->username,
                sitename          => $log->sitename,
                system_identifier => $instance,
            };
        }
        return @rows;
    };

    # Run an operation, retrying ONCE with a fresh DB handle if a transient
    # connection drop (e.g. "Lost connection to MySQL server during query") is
    # the cause. mariadb_auto_reconnect only repairs the NEXT statement, not the
    # in-flight one that failed, so we must disconnect + grab a new handle and
    # retry. Mirrors the proven pattern in Admin::HardwareMonitor.
    my $attempt_with_reconnect = sub {
        my ($op) = @_;
        my $ok = eval { $op->(); 1 };
        unless ($ok) {
            my $err = "$@";
            if ($err =~ /Lost connection|server has gone away|MySQL server/i) {
                my $schema = $c->model('DBEncy');
                eval { $schema->storage->disconnect };
                my $fresh = eval { $schema->storage->dbh };
                if ($fresh) {
                    $ok = eval { $op->(); 1 };
                    $err = "$@" unless $ok;
                }
            }
            return ($ok, $err);
        }
        return (1, '');
    };

    my $area_counts_stash = sub {
        my ($schema) = @_;
        my @area_counts;
        if (%$search_params) {
            my $rows = $schema->storage->dbh->selectall_arrayref(
                "SELECT subroutine, COUNT(*) AS cnt FROM system_log
                 WHERE " . join(' AND ', map { "$_ = ?" } keys %$search_params) . "
                 GROUP BY subroutine ORDER BY cnt DESC LIMIT 25",
                { Slice => {} }, values %$search_params
            );
            @area_counts = map { { area => $_->{subroutine} // 'unknown', count => $_->{cnt} } } @$rows;
        }
        $c->stash(level_area_counts => \@area_counts);
    };

    my ($ok, $err);
    ($ok, $err) = $attempt_with_reconnect->(sub {
        my $schema = $c->model('DBEncy');
        my $dbh    = $schema->storage->dbh;
        if (%$search_params) {
            # Filtered count — still needs WHERE clause
            eval { $total_count = $schema->resultset('SystemLog')->search($search_params)->count };
            $total_count //= 0;
        } else {
            # Unfiltered: use table row-count estimate from information_schema (instant)
            ($total_count) = $dbh->selectrow_array(
                "SELECT TABLE_ROWS FROM information_schema.TABLES
                 WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'system_log'"
            );
            $total_count //= 0;
        }
        @db_logs = $fetch_logs->($schema, undef);  # try with all result-class columns
        $area_counts_stash->($schema);
    });
    unless ($ok) {
        # Retry selecting only the base columns (system_identifier not yet in DB),
        # again with the transient-connection reconnect guard.
        ($ok, $err) = $attempt_with_reconnect->(sub {
            my $schema = $c->model('DBEncy');
            @db_logs = $fetch_logs->($schema, \@base_cols);
            $area_counts_stash->($schema);
        });
    }
    if (!$ok) {
        $db_error = $err;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'index',
            "Failed to fetch system_log records: $db_error");
    }

    # Health evaluation status from HealthLogger
    my $health_status = {};
    eval {
        require Comserv::Util::HealthLogger;
        my $schema = $c->model('DBEncy');
        $health_status = Comserv::Util::HealthLogger->compute_health_score($schema, 30);
        my $eval_summary = Comserv::Util::HealthLogger->evaluate_records($schema, 30);
        $health_status->{eval_summary} = $eval_summary;
    };

    # Hardware Monitor — latest reading per metric/host for HealthDash include
    my @hardware_latest;
    eval {
        my $rs = $c->model('DBEncy')->resultset('HardwareMetrics');
        my @rows = $rs->search(
            {},
            { order_by => { -asc => 'timestamp' }, rows => 500 }
        );
        my %seen;
        for my $m (reverse @rows) {
            my $key = $m->hostname . '|' . $m->metric_name;
            next if $seen{$key}++;
            push @hardware_latest, {
                hostname     => $m->hostname,
                metric_name  => $m->metric_name,
                metric_value => $m->metric_value,
                metric_text  => $m->metric_text,
                unit         => $m->unit,
                level        => $m->level,
                timestamp    => $m->timestamp,
            };
        }
        @hardware_latest = sort { $a->{hostname} cmp $b->{hostname}
                               || $a->{metric_name} cmp $b->{metric_name} } @hardware_latest;
    };

    # Available levels for filter
    my @levels = sort { $Comserv::Util::Logging::LEVEL_PRIORITY{$a} <=> $Comserv::Util::Logging::LEVEL_PRIORITY{$b} } keys %Comserv::Util::Logging::LEVEL_PRIORITY;

    # Live system_log size (instant estimate from information_schema) so the
    # Deduplicate button's effect is directly observable. Independent of any
    # active filter (total_count above is filter-aware and may be a real COUNT).
    my $system_log_rows = eval {
        my ($n) = $c->model('DBEncy')->storage->dbh->selectrow_array(
            "SELECT TABLE_ROWS FROM information_schema.TABLES
             WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'system_log'");
        $n // 0;
    } // 0;

    # Is a dedupe run currently in progress? (PID file written by the dedupe action)
    my $dedupe_running = 0;
    my $pid_file = '/tmp/system_log_dedupe.pid';
    if (-e $pid_file) {
        my $pid = '';
        if (open(my $pfh, '<', $pid_file)) { local $/; $pid = <$pfh>; close $pfh; }
        chomp $pid;
        $dedupe_running = ($pid && kill(0, $pid)) ? 1 : 0;
    }

    $c->stash(
        current_log => {
            path => $log_file,
            size => $log_file && -e $log_file ? sprintf("%.2f KB", (-s $log_file) / 1024) : '0 KB',
            exists => $log_file && -e $log_file ? 1 : 0
        },
        archived_logs   => \@archived_logs,
        db_logs         => \@db_logs,
        db_error        => $db_error,
        total_count     => $total_count,
        health_status    => $health_status,
        hardware_latest  => \@hardware_latest,
        levels           => \@levels,
        filter_level    => $filter_level,
        filter_sitename => $filter_sitename,
        filter_username => $filter_username,
        search_text     => $search_text,
        email_threshold => $Comserv::Util::Logging::EMAIL_NOTIFY_THRESHOLD,
        nfs_dir         => $ENV{COMSERV_NFS_LOG_DIR} || 'Not Set',
        system_log_rows => $system_log_rows,
        dedupe_running  => $dedupe_running,
        template        => 'admin/Logging/AdminLoggingIndex.tt'
    );
}

sub view_log :Path('/admin/logging/view') :Args(0) {
    my ($self, $c) = @_;

    # This is a :Path action (not chained under Admin.pm's base), so it must gate itself.
    my $admin_auth = Comserv::Util::AdminAuth->new();
    unless ($admin_auth->check_admin_access($c, 'view_log')) {
        $c->response->status(403);
        $c->stash(template => 'error.tt', error_msg => 'Access denied');
        return;
    }

    my $path = $c->req->param('path');
    unless ($path && -e $path && -r $path) {
        $c->flash->{error_msg} = "Invalid log file path or file not readable.";
        return $c->res->redirect($c->uri_for($self->action_for('index')));
    }

    # Confine reads to this app's log directory (+ env NFS dir + archive dir).
    # Root expressions are the same ones index() uses to build current_log /
    # archived_logs, so the viewer can only open files the list itself shows.
    my $log_file = $self->logging->{LOG_FILE} || $ENV{COMSERV_LOG_FILE};
    unless ($log_file && -e $log_file) {
         my $base_dir = $ENV{'COMSERV_NFS_LOG_DIR'} // $ENV{'COMSERV_LOG_DIR'} // File::Spec->catdir($c->config->{home}, '..');
         $log_file = File::Spec->catfile($base_dir, "logs", "application.log") unless $ENV{'COMSERV_NFS_LOG_DIR'};
         $log_file = File::Spec->catfile($base_dir, "application.log") if $ENV{'COMSERV_NFS_LOG_DIR'};
    }
    my ($log_filename, $log_directories, $log_suffix) = fileparse($log_file);
    $log_directories = File::Spec->catdir($log_directories);

    my @allowed_roots;
    for my $root ($log_directories, $ENV{COMSERV_NFS_LOG_DIR},
                  File::Spec->catdir($log_directories, 'archive')) {
        next unless defined $root && length $root;
        my $root_real = abs_path($root);
        next unless defined $root_real;
        push @allowed_roots, $root_real;
    }

    my $in_log_dir = 0;
    if ($path =~ /[\0\n\r]/) {
        $in_log_dir = 0;
    } else {
        my $real = abs_path($path);
        if (defined $real) {
            for my $root_real (@allowed_roots) {
                my $prefix = $root_real;
                $prefix .= '/' unless $prefix =~ m{/$};
                if (CORE::index($real, $prefix) == 0) { $in_log_dir = 1; last; }
            }
        }
    }
    unless ($in_log_dir) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'view_log',
            "rejected path outside log dirs: $path");
        $c->flash->{error_msg} = "Invalid log file path or file not readable.";
        return $c->res->redirect($c->uri_for($self->action_for('index')));
    }

    my $content = "";
    eval {
        open my $fh, '<', $path or die "Could not open $path: $!";
        # Read last 500 lines for performance
        my @lines = <$fh>;
        $content = join('', splice(@lines, -500));
        close $fh;
    };
    if ($@) {
        $c->flash->{error_msg} = "Error reading log file: $@";
        return $c->res->redirect($c->uri_for($self->action_for('index')));
    }
    # application.log stores UTC (ISO 8601 with Z); show it in the viewer's zone.
    my $display_tz = eval { require Comserv::Util::AppTime; Comserv::Util::AppTime->timezone_for($c) } || 'America/Vancouver';
    $content = Comserv::Util::Logging->localize_log_text($content, $display_tz);

    $c->stash(
        log_path => $path,
        log_name => basename($path),
        content => $content,
        display_tz => $display_tz,
        template => 'admin/Logging/AdminViewLogs.tt'
    );
}

sub rotate :Path('/admin/logging/rotate') :Args(0) {
    my ($self, $c) = @_;
    
    eval {
        $self->logging->force_log_rotation();
    };
    if ($@) {
        $c->flash->{error_msg} = "Failed to rotate log: $@";
    } else {
        $c->flash->{success_msg} = "Log rotated successfully.";
    }
    
    $c->res->redirect($c->uri_for($self->action_for('index')));
}

sub dedupe :Path('/admin/logging/dedupe') :Args(0) {
    my ($self, $c) = @_;

    my $home   = $c->config->{home};
    my $script = File::Spec->catfile($home, 'script', 'backfill_system_log_dedupe.pl');
    unless (-f $script) {
        $c->flash->{error_msg} = "Backfill script not found at $script";
        return $c->res->redirect($c->uri_for($self->action_for('index')));
    }

    # Guard against launching concurrent runs.
    my $pid_file = '/tmp/system_log_dedupe.pid';
    if (-e $pid_file) {
        my $old = '';
        if (open(my $pfh, '<', $pid_file)) {
            local $/;
            $old = <$pfh>;
            close $pfh;
        }
        chomp $old;
        if ($old && kill(0, $old)) {
            $c->flash->{warn_msg} =
                "A deduplication run is already in progress (PID $old). Check /tmp/system_log_dedupe.log.";
            return $c->res->redirect($c->uri_for($self->action_for('index')));
        }
    }

    # Snapshot current size for the flash message (instant row-count estimate).
    my $before = eval {
        my ($n) = $c->model('DBEncy')->storage->dbh->selectrow_array(
            "SELECT TABLE_ROWS FROM information_schema.TABLES
             WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'system_log'");
        $n // 0;
    } // 0;

    # Launch in the background so the HTTP request returns immediately; the
    # script does the heavy GROUP BY + chunked DELETE off-request.
    my $log = '/tmp/system_log_dedupe.log';
    system("nohup perl '$script' --apply > '$log' 2>&1 & echo \$! > '$pid_file'");

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'dedupe',
        "Triggered system_log dedupe (was ~$before rows) via $script --apply");

    $c->flash->{success_msg} =
        "Deduplication started (system_log had ~$before rows). It runs in the "
      . "background; progress is written to $log. Refresh this page to confirm "
      . "the row count dropped (the Total Records count updates when it finishes).";

    return $c->res->redirect($c->uri_for($self->action_for('index')));
}

# Lightweight JSON status for live dedupe progress (polled by logging-dedupe.js).
# Returns the current system_log row estimate + whether a run is in progress, so
# the page can tick the count down in real time instead of only on refresh.
sub dedupe_status :Path('/admin/logging/dedupe_status') :Args(0) {
    my ($self, $c) = @_;

    my $rows = eval {
        my ($n) = $c->model('DBEncy')->storage->dbh->selectrow_array(
            "SELECT TABLE_ROWS FROM information_schema.TABLES
             WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'system_log'");
        $n // 0;
    } // 0;

    my $running = 0;
    my $pid_file = '/tmp/system_log_dedupe.pid';
    if (-e $pid_file) {
        my $pid = '';
        if (open(my $pfh, '<', $pid_file)) { local $/; $pid = <$pfh>; close $pfh; }
        chomp $pid;
        $running = ($pid && kill(0, $pid)) ? 1 : 0;
    }

    $c->response->content_type('application/json');
    $c->response->body(JSON::encode_json({
        system_log_rows => $rows + 0,
        dedupe_running  => $running ? \1 : \0,
    }));
    return;
}

sub settings :Path('/admin/logging/settings') :Args(0) {
    my ($self, $c) = @_;
    
    if ($c->req->method eq 'POST') {
        my $threshold    = $c->req->param('email_threshold');
        my $nfs_dir      = $c->req->param('nfs_dir');
        my $file_logging = $c->req->param('file_logging');  # '1' = enabled, '0' = disabled

        # Apply file-logging toggle immediately (runtime — no restart needed for writes)
        if (defined $file_logging) {
            Comserv::Util::Logging->set_file_logging($file_logging eq '1' ? 1 : 0);
        }

        # Persist to DB
        eval {
            # Try to get site from SiteName or default to 'CSC'
            my $sitename = $c->stash->{SiteName} || 'CSC';
            my $site = $c->model('DBEncy')->resultset('Site')->find({ name => $sitename });
            
            # If site doesn't exist, try to find ANY site
            unless ($site) {
                $site = $c->model('DBEncy')->resultset('Site')->first;
            }

            if ($site) {
                # Save threshold
                if ($threshold && exists $Comserv::Util::Logging::LEVEL_PRIORITY{uc($threshold)}) {
                    $c->model('DBEncy')->resultset('SiteConfig')->update_or_create({
                        site_id => $site->id,
                        config_key => 'logging_email_threshold',
                        config_value => uc($threshold)
                    }, { key => 'site_config_site_id_config_key' });
                }

                # Save NFS dir
                if (defined $nfs_dir) {
                    $c->model('DBEncy')->resultset('SiteConfig')->update_or_create({
                        site_id => $site->id,
                        config_key => 'logging_nfs_dir',
                        config_value => $nfs_dir
                    }, { key => 'site_config_site_id_config_key' });
                }

                # Persist file logging preference
                if (defined $file_logging) {
                    $c->model('DBEncy')->resultset('SiteConfig')->update_or_create({
                        site_id   => $site->id,
                        config_key   => 'logging_file_enabled',
                        config_value => ($file_logging eq '1' ? '1' : '0'),
                    }, { key => 'site_config_site_id_config_key' });
                }
                
                $self->logging->refresh_settings($c);
                $c->flash->{success_msg} = "Logging settings updated and persisted for " . $site->name;
            } else {
                # If no sites at all, just update in memory
                $Comserv::Util::Logging::EMAIL_NOTIFY_THRESHOLD = uc($threshold) if $threshold;
                $c->flash->{warn_msg} = "Settings updated in memory only (no sites found in DB).";
            }
        };
        if ($@) {
            my $err = "$@";
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'settings', 
                "Failed to persist settings: $err");
            $c->flash->{error_msg} = "Failed to persist settings: $err";
        }
        return $c->res->redirect($c->uri_for($self->action_for('index')));
    }
    
    # Get current NFS dir from DB if available
    my $db_nfs_dir = "";
    my $db_file_logging = undef;
    eval {
        my $sitename = $c->stash->{SiteName} || 'CSC';
        my $site = $c->model('DBEncy')->resultset('Site')->find({ name => $sitename });
        if ($site) {
            my $nfs_cfg = $c->model('DBEncy')->resultset('SiteConfig')->find({
                site_id => $site->id,
                config_key => 'logging_nfs_dir'
            });
            $db_nfs_dir = $nfs_cfg->config_value if $nfs_cfg;

            my $fl_cfg = $c->model('DBEncy')->resultset('SiteConfig')->find({
                site_id   => $site->id,
                config_key => 'logging_file_enabled',
            });
            $db_file_logging = $fl_cfg->config_value if $fl_cfg;
        }
    };

    my $env_default = ($ENV{CATALYST_ENV} // '') eq 'production' ? 'off (production default)' : 'on (dev default)';

    $c->stash(
        levels              => [sort { $Comserv::Util::Logging::LEVEL_PRIORITY{$a} <=> $Comserv::Util::Logging::LEVEL_PRIORITY{$b} } keys %Comserv::Util::Logging::LEVEL_PRIORITY],
        current_threshold   => $Comserv::Util::Logging::EMAIL_NOTIFY_THRESHOLD,
        current_nfs_dir     => $db_nfs_dir,
        env_nfs_dir         => $ENV{COMSERV_NFS_LOG_DIR} || 'None',
        file_logging_enabled => Comserv::Util::Logging->file_logging_enabled,
        db_file_logging     => $db_file_logging,
        env_default         => $env_default,
        template => 'admin/Logging/AdminLoggingSettings.tt'
    );
}

__PACKAGE__->meta->make_immutable;

1;
