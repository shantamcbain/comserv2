package Comserv::Util::Logging;

use strict;
use warnings;
use namespace::autoclean;
use File::Copy;
use Scalar::Util qw(blessed);
use FindBin;
use File::Path qw(make_path);
use File::Spec;
use Comserv::Util::NfsPath;
use Fcntl qw(:flock O_WRONLY O_APPEND O_CREAT);
use POSIX qw(strftime); # For timestamp formatting

my $LOG_FH; # Global file handle for logging

# Rate-limiting state for log-file open failures (see log_to_file). Prevents an
# EMFILE storm from recursively re-logging itself thousands of times.
my $_open_fail_last  = 0;
my $_open_fail_count = 0;
my $LOG_FILE; # Global log file path

# When DISABLE_FILE_LOGGING=1, all log output goes to STDERR only (no log files written).
# Defaults to disabled when CATALYST_ENV=production (safe default for disk).
# Admin can toggle at runtime via set_file_logging(). A restart is only needed
# to affect the log file initialisation itself.
my $FILE_LOGGING_DISABLED = do {
    my $env_val = $ENV{DISABLE_FILE_LOGGING} // '';
    if    ($env_val eq '1') { 1 }
    elsif ($env_val eq '0') { 0 }
    elsif (($ENV{CATALYST_ENV} // '') eq 'production') { 1 }
    else  { 0 }
};

# Allow runtime toggle — called by admin UI actions.
sub set_file_logging {
    my ($class, $enabled) = @_;
    $FILE_LOGGING_DISABLED = $enabled ? 0 : 1;
    _print_log("File logging " . ($FILE_LOGGING_DISABLED ? "DISABLED" : "ENABLED") . " at runtime by admin");
    return !$FILE_LOGGING_DISABLED;
}

sub file_logging_enabled {
    return !$FILE_LOGGING_DISABLED;
}

# Known bot/spider user-agent patterns for request classification
my @BOT_PATTERNS = (
    qr/googlebot/i,
    qr/bingbot/i,
    qr/baiduspider/i,
    qr/yandexbot/i,
    qr/duckduckbot/i,
    qr/slurp/i,
    qr/facebookexternalhit/i,
    qr/twitterbot/i,
    qr/linkedinbot/i,
    qr/applebot/i,
    qr/ia_archiver/i,
    qr/archive\.org/i,
    qr/semrushbot/i,
    qr/ahrefsbot/i,
    qr/mj12bot/i,
    qr/dotbot/i,
    qr/rogerbot/i,
    qr/crawler/i,
    qr/spider/i,
    qr/\bbot\b/i,
    qr/scrapy/i,
    qr/wget/i,
    qr/curl/i,
    qr/python-requests/i,
    qr/go-http-client/i,
    qr/java\//i,
    qr/nikto/i,
    qr/sqlmap/i,
    qr/nmap/i,
    qr/masscan/i,
    qr/zgrab/i,
    qr/dirbuster/i,
    qr/havij/i,
    qr/acunetix/i,
    qr/nessus/i,
);

# Circuit breaker: if DB write fails, stop trying for 30s to prevent blocking Starman workers.
my $_db_log_failed_at  = 0;  # epoch time of last DB write failure
my $_db_log_backoff_s  = 30; # seconds to pause DB writes after a failure
my $_in_todo_create    = 0;  # recursion guard for auto-error-todo creation

# Circuit breaker: if email send fails, stop trying for 5 minutes to prevent blocking workers.
my $_email_failed_at = 0;  # epoch time of last email send failure
my $_email_backoff_s = 300; # seconds to pause email sending after a failure
# Email storm throttle: suppress repeat notifications for the same subject
# and cap total notification emails per hour. Prevents floods like the
# 2026-07-23 try/catch storm (1000+ identical alert emails from :5000).
my %_email_last_sent;            # subject → epoch of last email actually sent
my $_email_repeat_window = 900;  # min seconds between emails with the same subject
my @_email_sent_times;           # epochs of all notification emails, for hourly cap
my $_email_hourly_cap  = 20;     # max notification emails per rolling hour
my $_last_rotation_attempt_at = 0; # epoch time of last preemptive log rotation attempt

my $MAX_LOG_SIZE = 50 * 1024 * 1024; # 50 MB max log size
my $ROTATION_THRESHOLD = 40 * 1024 * 1024; # Rotate at 40 MB
my $MAX_LOG_FILES = 10; # Maximum number of archived log files to keep

# Level threshold for sending email notifications
our %LEVEL_PRIORITY = (
    'CRITICAL' => 5,
    'ERROR'    => 4,
    'WARN'     => 3,
    'INFO'     => 2,
    'DEBUG'    => 1,
);
our $EMAIL_NOTIFY_THRESHOLD = 'ERROR';

# Minimum level to write to the DB system_log table.
# Default: WARN (DEBUG and INFO go only to file log; WARN/ERROR/CRITICAL go to DB).
# Override via environment variable DB_LOG_MIN_LEVEL=INFO (or DEBUG for full capture).
# This prevents millions of low-value rows from filling the table.
our $DB_LOG_MIN_LEVEL = $ENV{DB_LOG_MIN_LEVEL} || 'WARN';

# Minimum level to emit to STDERR (captured by Docker as container logs).
# Set COMSERV_LOG_MIN_LEVEL=WARN in production to suppress DEBUG/INFO noise.
# Default: DEBUG (emit everything) to preserve existing dev behaviour.
our $STDERR_LOG_MIN_LEVEL = $ENV{COMSERV_LOG_MIN_LEVEL} || 'DEBUG';

# Internal subroutine to print log messages to STDERR and the log file
sub _print_log {
    my ($msg, $level) = @_;
    $level //= 'DEBUG';
    my $min_prio  = $LEVEL_PRIORITY{ uc($STDERR_LOG_MIN_LEVEL) } // 1;
    my $msg_prio  = $LEVEL_PRIORITY{ uc($level)                } // 1;
    print STDERR "$msg\n" if $msg_prio >= $min_prio;
    if (defined $LOG_FH && fileno($LOG_FH)) {
        flock($LOG_FH, LOCK_EX);
        print $LOG_FH "$msg\n";
        flock($LOG_FH, LOCK_UN);
    }
}

# Log rotation method
sub rotate_log {
    my ($class) = @_;
    return if $FILE_LOGGING_DISABLED;
    return unless defined $LOG_FILE && -e $LOG_FILE;

    my $file_size = -s $LOG_FILE;
    _print_log("Current log file size: $file_size bytes, rotation threshold: $ROTATION_THRESHOLD bytes");
    return if $file_size < $ROTATION_THRESHOLD;

    # Log that we're rotating the file
    _print_log("Log file size ($file_size bytes) exceeds rotation threshold ($ROTATION_THRESHOLD bytes). Rotating log file.");

    # Generate timestamped filename
    my $timestamp = strftime("%Y%m%d_%H%M%S", localtime);
    my ($volume, $directories, $filename) = File::Spec->splitpath($LOG_FILE);
    my $archive_dir = File::Spec->catdir($directories, 'archive');
    make_path($archive_dir) unless -d $archive_dir;

    my $archived_log = File::Spec->catfile($archive_dir, "${filename}_${timestamp}");

    # Close current log file handle
    close $LOG_FH if $LOG_FH;

    # For very large files, we'll split them into chunks
    if ($file_size > $MAX_LOG_SIZE * 2) {
        _print_log("Log file is very large ($file_size bytes). Splitting into chunks of $MAX_LOG_SIZE bytes.");
        eval { $archived_log = _split_large_log($LOG_FILE, $archive_dir, $filename, $timestamp, $MAX_LOG_SIZE); };
        if ($@) {
            _print_log("Log split failed (non-fatal): $@");
            $archived_log = undef;
        }
    } else {
        # For smaller files, just move the whole file
        unless (File::Copy::move($LOG_FILE, $archived_log)) {
            _print_log("Could not rotate log (non-fatal): $!");
            sysopen($LOG_FH, $LOG_FILE, O_WRONLY | O_APPEND | O_CREAT, 0644);
            return;
        }
    }

    # Reopen log file
    unless (sysopen($LOG_FH, $LOG_FILE, O_WRONLY | O_APPEND | O_CREAT, 0644)) {
        _print_log("Cannot reopen log file after rotation (non-fatal): $!");
        return;
    }

    # Clean up old log files if we have too many
    _cleanup_old_logs($archive_dir, $filename);

    _print_log("Log rotated: $archived_log");

    # Async copy of the archived log to NFS — runs in a child process so the
    # server never blocks waiting for NFS I/O.
    _copy_archive_to_nfs_async($archived_log) if defined $archived_log && -e $archived_log;
}

sub _copy_archive_to_nfs_async {
    my ($archived_log) = @_;
    return unless defined $archived_log && length $archived_log;

    my $nfs_archive_dir;
    eval {
        my $nfs_util = Comserv::Util::NfsPath->new();
        my $nfs_root = $nfs_util->get_nfs_root();
        $nfs_archive_dir = File::Spec->catdir($nfs_root, 'logs', 'archive');
    };
    return if $@ || !defined $nfs_archive_dir;

    my $pid = fork();
    if (!defined $pid) {
        _print_log("NFS archive copy: fork failed (non-fatal): $!");
        return;
    }
    if ($pid == 0) {
        require Comserv::Util::ForkSafe;
        Comserv::Util::ForkSafe::child_prepare();
        eval {
            make_path($nfs_archive_dir) unless -d $nfs_archive_dir;
            my (undef, undef, $fname) = File::Spec->splitpath($archived_log);
            File::Copy::copy($archived_log, File::Spec->catfile($nfs_archive_dir, $fname));
        };
        Comserv::Util::ForkSafe::child_exit(0);
    }
}

# Helper function to clean up old log files
sub _cleanup_old_logs {
    my ($archive_dir, $base_filename) = @_;

    # Get all archived log files for this base filename
    opendir(my $dh, $archive_dir) or do {
        _print_log("Cannot open archive directory $archive_dir: $!");
        return;
    };

    my @log_files = grep { /^${base_filename}_\d{8}_\d{6}(_chunk\d+)?$/ } readdir($dh);
    closedir($dh);

    # If we have more than MAX_LOG_FILES, delete the oldest ones
    if (scalar(@log_files) > $MAX_LOG_FILES) {
        # Extract timestamps from filenames for better sorting
        my %file_timestamps;
        foreach my $file (@log_files) {
            if ($file =~ /^${base_filename}_(\d{8}_\d{6})(?:_chunk\d+)?$/) {
                $file_timestamps{$file} = $1;
            } else {
                # Fallback to modification time if filename doesn't match expected pattern
                $file_timestamps{$file} = strftime("%Y%m%d_%H%M%S", localtime((stat(File::Spec->catfile($archive_dir, $file)))[9]));
            }
        }

        # Sort files by timestamp (oldest first)
        @log_files = sort {
            $file_timestamps{$a} cmp $file_timestamps{$b} ||
            $a cmp $b  # Secondary sort by filename for chunks with same timestamp
        } @log_files;

        # Delete the oldest files
        my $files_to_delete = scalar(@log_files) - $MAX_LOG_FILES;
        for (my $i = 0; $i < $files_to_delete; $i++) {
            my $file_to_delete = File::Spec->catfile($archive_dir, $log_files[$i]);
            if (unlink($file_to_delete)) {
                _print_log("Deleted old log file: $file_to_delete");
            } else {
                _print_log("Failed to delete old log file: $file_to_delete - $!");
            }
        }
    }
}

# Log line timestamp: always UTC, ISO 8601 with Z (e.g. 2026-11-25T18:27:33Z),
# whatever TZ the process has (the server runs TZ=UTC, cron jobs run local time
# and used to write local time into the same application.log). The log viewer
# converts it to the user's time zone (Comserv::Util::AppTime).
sub _get_timestamp {
    return strftime("%Y-%m-%dT%H:%M:%SZ", gmtime);
}

# DB DATETIME value for log tables (system_log, access_log): UTC, no T or Z,
# same storage rule as Comserv::Util::AppTime->now_utc.
sub _get_db_timestamp {
    return strftime("%Y-%m-%d %H:%M:%S", gmtime);
}

# For log viewers: rewrite each stored UTC stamp "[2026-11-25T18:27:33Z]" as
# "[2026-11-25 11:27:33 MST]" in $tz (an IANA zone; default America/Vancouver
# via Comserv::Util::AppTime). Older lines without the Z are left as written.
sub localize_log_text {
    my ($class, $text, $tz) = @_;
    return $text unless defined $text && length $text;
    require Comserv::Util::AppTime;
    my %seen;
    $text =~ s{\[(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)\]}{
        my $iso = $1;
        $seen{$iso} //= do {
            my $s = eval { Comserv::Util::AppTime->format_for_display($iso, $tz, '%Y-%m-%d %H:%M:%S %Z') };
            (defined $s && length $s) ? $s : $iso;
        };
        "[$seen{$iso}]";
    }ge;
    return $text;
}

# Helper function to get the system identifier (Production, Workstation2, etc.)
# Cached after first resolution: the identity of the host/container cannot
# change during the life of the process, and re-resolving it (DNS socket probe,
# hostname lookup) on every log line is wasteful and — worse — could flap if a
# transient probe fails. Compute once, reuse forever (user requirement:
# "once found it should not change").
my $_cached_system_identifier;
sub get_system_identifier {
    my ($class) = @_;
    return $_cached_system_identifier if defined $_cached_system_identifier;

    # Determine listening port from env or ARGV (same logic as Comserv.pm session isolation)
    my $port = $ENV{WEB_PORT} || $ENV{COMSERV_PORT} || $ENV{CATALYST_PORT} || do {
        my $p = '';
        for my $i (0 .. $#ARGV) {
            if    ($ARGV[$i] =~ /^-p(\d+)$/)                                    { $p = $1; last }
            elsif ($ARGV[$i] eq '-p' && $ARGV[$i+1] && $ARGV[$i+1] =~ /^\d+$/) { $p = $ARGV[$i+1]; last }
            elsif ($ARGV[$i] =~ /^--port=(\d+)$/)                               { $p = $1; last }
            elsif ($ARGV[$i] eq '--port' && $ARGV[$i+1] && $ARGV[$i+1] =~ /^\d+$/) { $p = $ARGV[$i+1]; last }
        }
        $p;
    };

    my $identifier = '';

    # 1. Explicit override via environment variable (set in Docker compose / systemd unit).
    # Normalize known FQDN / .local forms to the short host so Docker
    # (SYSTEM_IDENTIFIER=workstation.computersystemconsulting.ca) and Standalone
    # (resolved short "workstation") share one base identity before runtime tags.
    if ($ENV{SYSTEM_IDENTIFIER} && $ENV{SYSTEM_IDENTIFIER} ne '') {
        $identifier = $ENV{SYSTEM_IDENTIFIER};
        if ($identifier =~ /^([A-Za-z0-9_-]+)\.(?:local|computersystemconsulting\.ca)$/i) {
            $identifier = $1;
        }
    } else {
        # Check if we are inside a Docker container
        my $is_docker = -f '/.dockerenv' || -f '/run/.containerenv' || ($ENV{container} && $ENV{container} eq 'docker');
        
        if ($is_docker) {
            my $env = $ENV{CATALYST_ENV} || 'production';
            if ($env eq 'development') {
                $identifier = 'workstation-container';
            } else {
                $identifier = 'production-container';
            }
        } else {
            # Outside container: resolve by LAN IP + explicit hostname check
            my %IP_NAMES = (
                '192.168.1.126' => 'production1',
                '192.168.1.199' => 'workstation',
            );
            my $detected_ip = '';
            eval {
                require Socket;
                socket(my $sock, Socket::AF_INET(), Socket::SOCK_DGRAM(), 0) or die;
                connect($sock, Socket::sockaddr_in(53, Socket::inet_aton('8.8.8.8'))) or die;
                my $local = getsockname($sock);
                my (undef, $local_ip_packed) = Socket::sockaddr_in($local);
                $detected_ip = Socket::inet_ntoa($local_ip_packed);
                if (exists $IP_NAMES{$detected_ip}) {
                    $identifier = $IP_NAMES{$detected_ip};
                }
            };

            # Also check hostname explicitly (critical for production1)
            unless ($identifier) {
                eval {
                    require Sys::Hostname;
                    my $hn = Sys::Hostname::hostname();
                    if ($hn =~ /production1|prod1/i || $ENV{PRODUCTION1}) {
                        $identifier = 'production1';
                    } elsif ($hn =~ /workstation|dev/i) {
                        $identifier = 'workstation';
                    }
                };
            }

            # Fallback to hostname or IP if still unknown
            unless ($identifier) {
                eval {
                    require Sys::Hostname;
                    $identifier = Sys::Hostname::hostname();
                };
                $identifier ||= $detected_ip || 'unknown-host';
            }
        }
    }

    # Detect runtime environments (Docker, Starman, Standalone)
    my $is_docker = -f '/.dockerenv' || -f '/run/.containerenv' || ($ENV{container} && $ENV{container} eq 'docker');
    my $is_starman = exists $INC{'Starman.pm'} || exists $INC{'Starman/Server.pm'} || ($ENV{SERVER_SOFTWARE} && $ENV{SERVER_SOFTWARE} =~ /Starman/i) || ($0 =~ /starman/i);

    my $tag_str;
    if ($is_docker) {
        $tag_str = 'Docker';
    } else {
        $tag_str = $is_starman ? 'Starman' : 'Standalone';
    }

    $identifier .= " ($tag_str)" if $tag_str;

    # Append port to disambiguate multiple dev servers on the same host
    # Host-published port (e.g. 4000 for comserv2-web-test) beats the in-container listen port.
    $port = $ENV{COMSERV_PUBLIC_PORT} if ($ENV{COMSERV_PUBLIC_PORT} // '') =~ /^\d+$/;
    $port //= $ENV{COMSERV_PORT} || $ENV{CATALYST_PORT} || ( $is_docker ? '3000' : '3001' );
    $identifier .= ":$port" if $port && $identifier !~ /:\d+$/;

    $_cached_system_identifier = $identifier;   # cache for the life of the process
    return $identifier;
}

# Initialize the logging system
sub init {
    my ($class) = @_;

    # Also honour the legacy env var COMSERV_DISABLE_FILE_LOG
    $FILE_LOGGING_DISABLED = 1 if $ENV{COMSERV_DISABLE_FILE_LOG};

    if ($FILE_LOGGING_DISABLED) {
        print STDERR "=== FILE LOGGING DISABLED — STDERR + DB only ===\n";
        __PACKAGE__->log_with_details(undef, 'INFO', __FILE__, __LINE__, 'init',
            "Logging system initialized (STDERR + DB only; file logging disabled)");
        return;
    }

    # Always write to the local log directory first — never NFS during startup.
    my $log_file;
    my $log_dir;

    if ($ENV{'COMSERV_LOG_DIR'}) {
        $log_dir = $ENV{'COMSERV_LOG_DIR'};
    } else {
        my $base_dir = File::Spec->catdir($FindBin::Bin, '..');
        $log_dir = File::Spec->catdir($base_dir, "logs");
    }

    $log_file = File::Spec->catfile($log_dir, "application.log");

    print STDERR "Using local log directory: $log_dir\n";   # Safe fallback
    print STDERR "Log file: $log_file\n";

    # Create the log directory if it doesn't exist
    unless (-d $log_dir) {
        eval { make_path($log_dir) };
        if ($@) {
            print STDERR "[ERROR] Failed to create log directory $log_dir: $@\n";
            die "Failed to create log directory $log_dir: $@\n";
        }
    }

    # Open the log file for appending
    unless (sysopen($LOG_FH, $log_file, O_WRONLY | O_APPEND | O_CREAT, 0644)) {
        my $error_message = "Can't open log file $log_file: $!";
        print STDERR "[ERROR] $error_message\n";
        die $error_message;
    }

    # Ensure the file handle is auto-flushed
    select((select($LOG_FH), $| = 1)[0]);

    print $LOG_FH "Test log entry\n";

    # Set global log file path for rotation
    $LOG_FILE = $log_file;

    # Now safe to use full logging
    __PACKAGE__->log_with_details(undef, 'INFO', __FILE__, __LINE__, 'init',
        "Logging system initialized with log file: $LOG_FILE");
}
sub new {
    my ($class) = @_;
    return bless {}, $class;
}

# Singleton-like instance method
sub instance {
    my ($class) = @_;
    return $class->new();
}

# Build a human-readable label + stable fingerprint for Application Error Audit todos.
# Unwraps Catalyst "Caught exception in Controller->action" messages so subjects
# name the real failing code instead of generic wrappers like "end" or "view".
sub error_audit_meta {
    my ($subroutine, $file, $line, $message, $c) = @_;
    $subroutine //= 'unknown';
    $message    //= '';
    $file       //= '';

    my ($ctrl_action, $inner_err) = ('', '');
    my $probe = $message;
    if ($probe =~ /Caught exception in\s+(?:Comserv::Controller::)?(\w+)->(\w+)\s+"([^"]+)"/) {
        $ctrl_action = "$1::$2";
        $inner_err   = $3;
    }
    elsif ($probe =~ /\[GLOBAL ERROR\]\s*Unhandled exception:\s*(.+)/) {
        my $rest = $1;
        if ($rest =~ /Caught exception in\s+(?:Comserv::Controller::)?(\w+)->(\w+)\s+"([^"]+)"/) {
            $ctrl_action = "$1::$2";
            $inner_err   = $3;
        }
        else {
            $inner_err = $rest;
        }
    }
    elsif ($probe =~ /Unhandled application error:\s*(.+)/) {
        my $rest = $1;
        if ($rest =~ /Caught exception in\s+(?:Comserv::Controller::)?(\w+)->(\w+)\s+"([^"]+)"/) {
            $ctrl_action = "$1::$2";
            $inner_err   = $3;
        }
        else {
            $inner_err = $rest;
        }
    }

    if (!$ctrl_action && $file =~ m{Controller/(\w+)\.pm}) {
        $ctrl_action = $1;
        if ($subroutine && $subroutine !~ /^(end|global_error_handler|auto|view|unknown)$/i) {
            $ctrl_action .= "::$subroutine";
        }
    }

    if (!$ctrl_action) {
        my $sub = $subroutine;
        $sub =~ s/^Comserv:://;
        $ctrl_action = $sub unless $sub =~ /^(end|global_error_handler|auto|unknown)$/i;
    }
    $ctrl_action ||= $subroutine;
    $ctrl_action =~ s/^Comserv:://;
    $ctrl_action =~ s/^Controller:://;

    my $err_short = $inner_err || $message;
    $err_short =~ s/^\[[^\]]+\]\s*//;
    $err_short =~ s/^\[GLOBAL ERROR\]\s*Unhandled exception:\s*//;
    $err_short =~ s/^Unhandled application error:\s*//;
    $err_short =~ s/^Caught exception in\s+\S+\s+//;
    $err_short =~ s/^"//;
    $err_short =~ s/"\s*$//;
    $err_short =~ s/\s+/ /g;
    $err_short = substr($err_short, 0, 90);

    my $fp_err = $inner_err || $message;
    $fp_err =~ s/\d+/N/g;
    $fp_err =~ s/\s+/ /g;
    $fp_err = substr(lc($fp_err), 0, 120);

    my $path = '';
    if ($c && blessed($c) && $c->can('req') && $c->req) {
        $path = _redact_path($c->req->path // '');
    }

    my $subject = "[Error] $ctrl_action";
    $subject .= " — $err_short" if $err_short && $err_short !~ /^\Q$ctrl_action\E/i;
    $subject = substr($subject, 0, 200);

    my $src_file = $file;
    $src_file =~ s{.*/Comserv/}{Comserv/};

    return {
        fingerprint       => lc("$ctrl_action|$fp_err"),
        subject           => $subject,
        controller_action => $ctrl_action,
        error_summary     => $err_short,
        path              => $path,
        source_file       => $src_file,
        source_line       => $line // 0,
        log_subroutine    => $subroutine,
    };
}

# Log a message with detailed context (file, line, subroutine, etc.)
# Calendar feed tokens are in the URL path; access/error logs store the path redacted.
sub _redact_path {
    my ($p) = @_;
    return $p unless defined $p;
    $p =~ s{(\bcalendar/feed/)[^\s/?#"'<>]+}{$1\[REDACTED\]}g;
    return $p;
}

sub log_with_details {
    my ($self, $c, $level, $file, $line, $subroutine, $message) = @_;
    $message //= 'No message provided';
    $level   //= 'INFO';
    # Calendar feed tokens travel in the URL path: never write them to any log.
    $message = _redact_path($message);

    # Format the log message with a timestamp
    my $timestamp = _get_timestamp();
    my $system_id = __PACKAGE__->get_system_identifier();
    my $db_timestamp = _get_db_timestamp();

    # Make sure $line is numeric, default to 0 if not
    $line = 0 unless defined $line && $line =~ /^\d+$/;

    my %_req = extract_request_info($c);
    my $_req_suffix = '';
    if (%_req && $level =~ /^(warn|error|critical)$/i) {
        $_req_suffix = sprintf(' [IP:%s Type:%s UA:%s]',
            $_req{ip_address}   // '-',
            $_req{request_type} // '-',
            substr($_req{user_agent} // '-', 0, 80));
    }
    my $log_message = sprintf("[%s] [%s] [%s:%d] %s - %s%s", $timestamp, $system_id, $file, $line, ($subroutine // 'unknown'), $message, $_req_suffix);

    # Add to debug_errors in stash only when debug_mode is active
    if ($c && blessed($c) && ref($c->stash) eq 'HASH'
        && $c->can('session') && $c->session
        && ($c->session->{debug_mode} // 0) == 1) {
        my $debug_errors = $c->stash->{debug_errors} ||= [];
        push @$debug_errors, $log_message;
    }

    # Write to application log file and STDERR (filtered by COMSERV_LOG_MIN_LEVEL).
    my $min_prio  = $LEVEL_PRIORITY{ uc($STDERR_LOG_MIN_LEVEL) } // 1;
    my $msg_prio  = $LEVEL_PRIORITY{ uc($level)                } // 1;
    if ($msg_prio >= $min_prio) {
        log_to_file($log_message, undef, $level);
    }
    _print_log($log_message, $level);

    # Log to database — only WARN and above to keep the table manageable.
    # DEBUG/INFO messages go to file log only.
    my $level_prio    = $LEVEL_PRIORITY{ uc($level) }           // 0;
    my $db_min_prio   = $LEVEL_PRIORITY{ uc($DB_LOG_MIN_LEVEL) } // 3;
    my $_skip_db_noise = (
        $message =~ /\bPage not found\b/i
        || (($subroutine // '') =~ /\bview\b/i && $message =~ /\d{10,}/)
        || $message =~ /DBI Connection failed|Can't connect to (?:MySQL|server)/i
    );
    if ($c && blessed($c) && $c->can('model') && $level_prio >= $db_min_prio && !$_skip_db_noise
        # COMSERV_NO_HEALTH_LOG=1 only suppresses health/heartbeat noise below
        # WARN; WARN/ERROR/CRITICAL always land in system_log.
        && !( (($ENV{COMSERV_NO_HEALTH_LOG} // '') eq '1')
              && $level_prio < ($LEVEL_PRIORITY{WARN} // 3)
              && ( ($subroutine // '') =~ /health|heartbeat|watchdog|monitor/i
                   || $message =~ /\b(?:health|heartbeat)\b/i ) )) {
        my $now = time();
        if ($now - $_db_log_failed_at < $_db_log_backoff_s) {
            _print_log("[DB-LOG-SKIP] circuit breaker open, skipping DB write for $level $subroutine");
        } else {
            my $sitename = ($c->can('stash') && $c->stash) ? ($c->stash->{SiteName} || 'CSC') : 'CSC';
            my $username = ($c->can('session') && $c->session) ? $c->session->{username} : undef;
            eval {
                my $dbh = $c->model('DBEncy')->storage->dbh;
                $dbh->do('SET SESSION innodb_lock_wait_timeout = 1');
                # Coalesce repeat events: identical (level, subroutine, message) on
                # the same calendar day collapse into ONE row via occurrence_count,
                # preserving history as a count + first/last_seen. This stops
                # system_log growing unbounded on recurring monitoring noise
                # (e.g. the health-eval loop re-logging the same warnings every
                # cycle) while keeping the signal and the 7-day audit window.
                # The initial UPDATE is bounded to today via the timestamp index so
                # it never full-scans the table.
                my $sub = $subroutine // 'unknown';
                my $day = substr($db_timestamp, 0, 10);   # YYYY-MM-DD
                my $affected = $dbh->do(
                    "UPDATE system_log
                        SET occurrence_count = occurrence_count + 1,
                            last_seen = ?
                      WHERE level = ?
                        AND subroutine = ?
                        AND message = ?
                        AND timestamp >= ?
                        AND DATE(timestamp) = ?",
                    undef,
                    $db_timestamp, $level, $sub, $message, "$day 00:00:00", $day
                );
                if (!defined $affected || $affected == 0) {
                    $c->model('DBEncy')->resultset('SystemLog')->create({
                        timestamp         => $db_timestamp,
                        level             => $level,
                        file              => $file,
                        line              => $line,
                        subroutine        => $sub,
                        message           => $message,
                        sitename          => $sitename,
                        username          => $username,
                        system_identifier => $system_id,
                        occurrence_count  => 1,
                        first_seen        => $db_timestamp,
                        last_seen         => $db_timestamp,
                    });
                }
            };
            if ($@) {
                $_db_log_failed_at = time();
                _print_log("[DB-LOG-ERROR] DB write failed (circuit breaker set for ${_db_log_backoff_s}s): $@");
            }
        }
    }

    # NOTE: Email notification for error-level logs is intentionally emitted ONLY
    # when a NEW audit todo is created below (inside the todo-create block). If an
    # open audit todo for this error area already exists we INCREMENT its
    # occurrence_count instead and send no new email — this keeps the todo table
    # and the admin inbox from being flooded by the same recurring error.

    # Auto-create a Todo in the audit panel for every EMAIL-threshold+ error.
    # This ensures errors show up immediately without waiting for Start Day.
    my $current_prio = $LEVEL_PRIORITY{uc($level)} || 0;
    my $notify_prio  = $LEVEL_PRIORITY{uc($EMAIL_NOTIFY_THRESHOLD)} || 3; # Default to WARN priority
    if ($current_prio >= $notify_prio
        && $c && blessed($c) && $c->can('model')
        && !$_in_todo_create) {
        $_in_todo_create = 1;
        eval {
            # Root::end logs the same Catalyst exception right after global_error_handler.
            my $_skip_dup_end = ($subroutine // '') eq 'end'
                && $message =~ /Unhandled application error:.*Caught exception in/i;
            unless ($_skip_dup_end) {
            my $now_date = do { my @t = localtime; sprintf('%04d-%02d-%02d', $t[5]+1900, $t[4]+1, $t[3]) };
            my $meta     = error_audit_meta($subroutine, $file, $line, $message, $c);
            my $sub_name = $meta->{controller_action} || ($subroutine // 'unknown');
            $sub_name =~ s/^Comserv:://;
            my $todo_subject = $meta->{subject};
            my $sitename     = ($c->can('stash') && $c->stash) ? ($c->stash->{SiteName} || 'CSC') : 'CSC';
            my $username     = ($c->can('session') && $c->session) ? ($c->session->{username} || 'system') : 'system';
            my $uid          = ($c->can('session') && $c->session) ? ($c->session->{user_id}  || undef)    : undef;
            my $top_level    = uc($level);
            my $todo_priority = ($top_level eq 'CRITICAL') ? 1 : ($top_level eq 'ERROR') ? 2 : 3;
            my $fp_tag       = "Fingerprint: $meta->{fingerprint}";

            # One open audit todo per error AREA (controller::action) — refresh on repeat.
            # Area-level matching (not full-subject/fingerprint) prevents floods of
            # near-duplicate todos when the variable part of the message differs on
            # every hit (e.g. SQL-injection bot probes against WorkShop::workshop).
            my $area_prefix = "[Error] $meta->{controller_action}";
            $area_prefix =~ s/([%_\\])/\\$1/g;   # escape LIKE wildcards
            my $existing = $c->model('DBEncy')->resultset('Todo')->search(
                { -or => [
                    { comments => { -like => "%$fp_tag%" } },
                    { subject  => { -like => $area_prefix . '%' } },
                  ],
                  status => { -not_in => [3, 4, 'done', 'Done', 'DONE', 'completed', 'Completed', 'Closed', 'closed'] } },
                { order_by => { -desc => 'last_mod_date' }, rows => 1 }
            )->first;

            my $audit_header = "Automatic error todo from system log (level: $top_level).\n"
            . "Area: $meta->{controller_action}\n"
            . ($meta->{path} ? "Path: $meta->{path}\n" : '')
            . ($meta->{source_file} ? "Source: $meta->{source_file}:$meta->{source_line}\n" : '')
            . ($meta->{error_summary} ? "Summary: $meta->{error_summary}\n" : '')
            . "\n";

            # Seed a Director+Coder work-order stub so description is never only a raw
            # log dump. Hermes/Director fills DO/ACCEPT after diagnose; Coder waits for
            # CODER_READY. (Comserv todo #2350)
            my $work_order_stub = "plan_rev: auto-error-audit\n"
            . "ROOT CAUSE / CONTEXT:\n"
            . "(unknown — Director diagnoses using Area/Path/Source/Summary and the log body below)\n"
            . "Area: " . ($meta->{controller_action} // '') . "\n"
            . ($meta->{error_summary} ? ("Summary: $meta->{error_summary}\n") : '')
            . "\n"
            . "DO:\n"
            . "1. Diagnose root cause from the log body and source location.\n"
            . "2. Replace this stub with a full work order (ROOT/DO/DO NOT/ACCEPT).\n"
            . "3. Append comments CODER_READY when a free/cheap Coder may execute without re-planning.\n"
            . "\n"
            . "DO NOT:\n"
            . "- Hand-edit MariaDB; use app API / normal code paths only.\n"
            . "- Close as fixed without ACCEPT evidence or a cannot-reproduce note.\n"
            . "- Put secrets in description/comments.\n"
            . "\n"
            . "ACCEPT:\n"
            . "- Root cause stated.\n"
            . "- Fix verified (compile/HTTP/log) or documented non-repro.\n"
            . "\n"
            . "--- raw audit / log ---\n";

            if ($existing) {
                # Same open error already tracked. INCREMENT the occurrence counter
                # instead of creating a new todo or sending a new email. This is the
                # core of the error-audit de-duplication: the Application Error Audit
                # can sort/filter open todos by occurrence_count to surface the most
                # frequently recurring errors first, while the todo table and the
                # admin inbox no longer get flooded by the same recurring fault.
                my $occ = eval { $existing->occurrence_count } // 0;
                $occ = 0 unless defined $occ && $occ =~ /^\d+$/;
                my %upd = (
                    occurrence_count => $occ + 1,
                    last_mod_date     => $now_date,
                    last_mod_by       => $username,
                    due_date          => $now_date,
                );
                $upd{priority} = $todo_priority
                    if ($todo_priority // 99) < (eval { $existing->priority } // 99);
                eval { $existing->update(\%upd) };
            }
            else {
                # Genuinely NEW error area → create the audit todo AND send the
                # email notification. Subsequent hits for this area will only
                # increment occurrence_count (above) and stay silent.
                if (ref($self) || ($self && $self eq __PACKAGE__)) {
                    $self->send_error_notification($c, "Application Alert: $subroutine ($level)", $log_message);
                } else {
                    __PACKAGE__->send_error_notification($c, "Application Alert: $subroutine ($level)", $log_message);
                }

                # Try to match the error's file/subroutine to a project.
                # The file path (e.g. "Comserv/Controller/Todo.pm") and
                # subroutine (e.g. "Comserv::Controller::Todo::modify_todo")
                # both carry the controller/module name which we can match
                # against project_name or project_code in the Project table.
                my $fallback_project_id   = 1;
                my $matched_project_id    = undef;
                my $matched_project_code  = 'PLANNING';
                eval {
                    my $sp = $c->model('DBEncy')->resultset('Project')->search(
                        { project_code => { -in => ['PLANNING', 'Catalyst2', 'CSCDebugLog'] }, sitename => 'CSC' },
                        { order_by => { -asc => 'id' }, rows => 1 }
                    )->first;
                    $fallback_project_id = $sp->id if $sp;
                };
                eval {
                    my $search_term;
                    if ($sub_name =~ /^(\w+)::/) {
                        $search_term = $1;
                    } elsif ($sub_name =~ /Controller::(\w+)/) {
                        $search_term = $1;
                    } elsif ($file && $file =~ m{Controller/(\w+)\.pm$}i) {
                        $search_term = $1;
                    } elsif ($file && $file =~ m{/(\w+)\.pm$}i) {
                        $search_term = $1;
                    }
                    if ($search_term && $search_term !~ /^(unknown|Comserv)$/i) {
                        my $proj = $c->model('DBEncy')->resultset('Project')->search(
                            { -or => [
                                { name         => { -like => "%$search_term%" } },
                                { project_code => { -like => "%$search_term%" } },
                            ]},
                            { rows => 1 }
                        )->first;
                        if ($proj) {
                            $matched_project_id   = $proj->id;
                            $matched_project_code = $proj->project_code || 'PLANNING';
                        }
                    }
                };
                $matched_project_id //= $fallback_project_id;

                my $effective_uid = defined($uid) ? $uid : 178;

                # Server identity comes straight from get_system_identifier()
                # (host + runtime tag + port, e.g. "workstation (Standalone):3001").
                # Do NOT scrape it back out of $log_message: the timestamp bracket
                # "[2026-07-29 12:49:25]" also matches /\[([^\]]+:\d+)\]/ and won,
                # so every audit todo recorded "Server: <timestamp>" instead of the host.
                my ($src_server, $src_branch, $src_file) = ($system_id // '', '', '');
                if ($log_message =~ m{/worktrees/([^/]+)/}) {
                    $src_branch = $1;
                } elsif ($file && $file =~ m{/worktrees/([^/]+)/}) {
                    $src_branch = $1;
                }
                $src_file = $meta->{source_file} || '';
                $src_file .= ":$line" if $src_file && $line;
                my $source_comment = "$fp_tag\n";
                $source_comment .= "Server: $src_server\n"  if $src_server;
                $source_comment .= "Branch: $src_branch\n"  if $src_branch;
                $source_comment .= "Path:   $meta->{path}\n" if $meta->{path};
                $source_comment .= "File:   $src_file\n"    if $src_file;
                $source_comment .= "Area:   $meta->{controller_action}\n";
                $source_comment .= "Logged via: $subroutine\n" if $subroutine;

                my %create_args = (
                    subject             => $todo_subject,
                    description         => $work_order_stub . $audit_header . $log_message,
                    status              => 1,
                    priority            => $todo_priority,
                    is_blocking         => 0,
                    sitename            => $sitename,
                    developer           => $username,
                    username_of_poster  => $username,
                    user_id             => $effective_uid,
                    project_id          => $matched_project_id,
                    last_mod_by         => $username,
                    last_mod_date       => $now_date,
                    date_time_posted    => $now_date . ' 00:00:00',
                    start_date          => $now_date,
                    due_date            => $now_date,
                    parent_todo         => '',
                    estimated_man_hours => 0,
                    accumulative_time   => '00:00:00',
                    group_of_poster     => 'admin',
                    project_code        => $matched_project_code,
                    share               => 0,
                    comments            => $source_comment,
                );
                $c->model('DBEncy')->resultset('Todo')->create(\%create_args);
            }
            } # unless $_skip_dup_end
        };
        $_in_todo_create = 0;
    }

    return $log_message;
}

# Log an error message with context
sub log_error {
    my ($self, $c, $file, $line, $error_message) = @_;
    $error_message //= 'No error message provided';

    # Format the error message with a timestamp
    my $timestamp = _get_timestamp();
    my $log_message = sprintf("[%s] [ERROR] - %s:%d - %s", $timestamp, $file, $line, $error_message);

    # Log to file - this is our primary logging mechanism
    # Pass 'ERROR' level explicitly
    log_to_file($log_message, undef, 'ERROR');

    # Add to debug_errors in stash only when debug_mode is active
    if ($c && blessed($c) && ref($c->stash) eq 'HASH'
        && $c->can('session') && $c->session
        && ($c->session->{debug_mode} // 0) == 1) {
        my $debug_errors = $c->stash->{debug_errors} ||= [];
        push @$debug_errors, $log_message;
    }

    # Automatically send email notification for ERROR level
    my $current_prio = $LEVEL_PRIORITY{'ERROR'} || 4; # Default ERROR priority
    my $notify_prio  = $LEVEL_PRIORITY{uc($EMAIL_NOTIFY_THRESHOLD)} || 4;
    
    if ($current_prio >= $notify_prio) {
        eval {
            if (ref($self) || ($self && $self eq __PACKAGE__)) {
                $self->send_error_notification($c, "Application Error", $log_message);
            } else {
                __PACKAGE__->send_error_notification($c, "Application Error", $log_message);
            }
        };
    }

    return $log_message;
}

# Send an error notification via email
sub send_error_notification {
    my ($self, $c, $subject, $error_details) = @_;

    my $system_id = __PACKAGE__->get_system_identifier();
    $subject = "[$system_id] $subject";

    if ($ENV{EMAIL_NOTIFICATIONS_DISABLED}) {
        _print_log("[EMAIL-DISABLED] notifications suppressed by EMAIL_NOTIFICATIONS_DISABLED: $subject");
        return;
    }

    return if $self->{_sending_email};
    local $self->{_sending_email} = 1;

    # Email circuit breaker: skip email if SMTP failed recently (prevents blocking workers)
    if (time() - $_email_failed_at < $_email_backoff_s) {
        _print_log("[EMAIL-SKIP] email circuit breaker open, skipping notification: $subject");
        return;
    }

    # Storm throttle 1: same subject within the repeat window → suppress.
    my $now = time();
    if (($now - ($_email_last_sent{$subject} // 0)) < $_email_repeat_window) {
        _print_log("[EMAIL-THROTTLE] duplicate subject within ${_email_repeat_window}s, suppressed: $subject");
        return;
    }
    # Storm throttle 2: rolling hourly cap across ALL notification emails.
    @_email_sent_times = grep { $now - $_ < 3600 } @_email_sent_times;
    if (@_email_sent_times >= $_email_hourly_cap) {
        _print_log("[EMAIL-THROTTLE] hourly cap ($_email_hourly_cap) reached, suppressed: $subject");
        return;
    }

    # Always notify CSC Admin for all errors
    my $csc_admin_email = 'helpdesk@computersystemconsulting.ca';
    my $site_admin_email;
    my $sitename = 'CSC';

    if ($c && blessed($c) && $c->can('model')) {
        eval { # Use eval instead of try if Try::Tiny is not explicitly imported or available
            $sitename = ($c->can('stash') && $c->stash) ? ($c->stash->{SiteName} || 'CSC') : 'CSC';
            my $site = $c->model('DBEncy')->resultset('Site')->search({ name => $sitename })->single;
            if ($site && $site->mail_to_admin) {
                $site_admin_email = $site->mail_to_admin;
            }
        };
        # Ignore errors here, we have fallbacks
    }

    # Use the existing email system
    my $email_ok = 0;
    eval {
        require Comserv::Util::EmailNotification;
        my $notifier = Comserv::Util::EmailNotification->new(logging => $self);
        
        # 1. Notify CSC Admin
        my $r = $notifier->send_error_notification($c, $csc_admin_email, $subject, $error_details);
        $email_ok = $r ? 1 : 0;
        
        # 2. Notify Site-specific Admin if different
        if ($site_admin_email && $site_admin_email ne $csc_admin_email) {
            $notifier->send_error_notification($c, $site_admin_email, $subject, $error_details);
        }
    };
    if ($@ || !$email_ok) {
        $_email_failed_at = time();
        _print_log("[EMAIL-CB] email failed, circuit breaker set for ${_email_backoff_s}s: " . ($@ || 'send returned false'));
    } else {
        # Record successful send for the storm throttles above.
        $_email_last_sent{$subject} = $now;
        push @_email_sent_times, $now;
    }
}

# Log a message to a file (defaults to the global log file)
sub log_to_file {
    my ($message, $file_path, $level) = @_;

    return if $FILE_LOGGING_DISABLED;

    # CRITICAL FIX: Ensure we always use a proper log file path
    # If no file_path is provided or it's undefined, use the global log file
    # This prevents creating files with the message as the filename
    if (!defined $file_path || $file_path eq '') {
        # Use the global log file if it's defined, otherwise create a default path
        $file_path = $LOG_FILE;
        
        # If global log file is not defined yet, create a default path
        if (!defined $file_path) {
            my $log_dir = $ENV{'COMSERV_LOG_DIR'} 
                ? $ENV{'COMSERV_LOG_DIR'} 
                : File::Spec->catdir($FindBin::Bin, '..', 'logs');
                
            # Create the log directory if it doesn't exist
            unless (-d $log_dir) {
                eval { make_path($log_dir) };
                if ($@) {
                    _print_log("[ERROR] Failed to create log directory $log_dir: $@");
                    return;
                }
            }
            
            $file_path = File::Spec->catfile($log_dir, 'application.log');
        }
    }
    
    $level //= 'INFO';

    # Check file size before writing to ensure we don't exceed max size
    # Only try to rotate once every 5 minutes to prevent infinite warning loops if rotation fails
    if (defined $LOG_FILE && $file_path eq $LOG_FILE && -e $file_path) {
        my $file_size = -s $file_path;
        if ($file_size >= $ROTATION_THRESHOLD) {
            my $now = time();
            if ($now - $_last_rotation_attempt_at >= 300) {
                $_last_rotation_attempt_at = $now;
                _print_log("Pre-emptive log rotation triggered: $file_size bytes >= $ROTATION_THRESHOLD bytes");
                eval { rotate_log() };
                if ($@) {
                    _print_log("Log rotation failed (non-fatal): $@");
                }
            }
        }
    }

    # Declare $file with 'my' to fix the scoping issue
    my $file;
    
    # CRITICAL FIX: Check if the file path is a directory
    if (-d $file_path) {
        _print_log("ERROR: File path is a directory: $file_path");
        
        # Use a default log file instead
        $file_path = File::Spec->catfile($ENV{'COMSERV_LOG_DIR'} || 
            File::Spec->catdir($FindBin::Bin, '..', 'logs'), 'application.log');
    }
    
    # CRITICAL FIX: Check if the file path contains invalid characters
    if ($file_path =~ /[\n\r]/) {
        _print_log("ERROR: File path contains invalid characters: $file_path");
        
        # Use a default log file instead
        $file_path = File::Spec->catfile($ENV{'COMSERV_LOG_DIR'} || 
            File::Spec->catdir($FindBin::Bin, '..', 'logs'), 'application.log');
    }
    
    # CRITICAL FIX: Ensure the file path is a valid file path
    # If it doesn't contain a directory separator, it's probably not a valid file path
    if ($file_path !~ /[\/\\]/) {
        _print_log("ERROR: File path does not appear to be a valid path: $file_path");
        
        # Use a default log file instead
        $file_path = File::Spec->catfile($ENV{'COMSERV_LOG_DIR'} || 
            File::Spec->catdir($FindBin::Bin, '..', 'logs'), 'application.log');
    }
    
    unless (open $file, '>>', $file_path) {
        # Do NOT call _print_log() here. When the failure is EMFILE ("Too many
        # open files") every request logs many lines, each of which re-enters
        # this sub and fails again — the burst that filled ~2000 log lines with
        # "Failed to open file" and starved the process of the fd needed to
        # render error.tt. Rate-limit the complaint to STDERR only.
        my $err = $!;
        my $now = time;
        if ($now - $_open_fail_last >= 60) {
            my $skipped = $_open_fail_count;
            $_open_fail_last  = $now;
            $_open_fail_count = 0;
            print STDERR "[LOGGING] Failed to open log file $file_path - $err"
                       . ($skipped ? " (suppressed $skipped similar failures in the last 60s)" : "")
                       . "\n";
        }
        else {
            $_open_fail_count++;
        }
        return;
    }

    # Use non-blocking lock to prevent deadlock in multi-worker environments
    # If lock fails, write anyway (better to lose a log than hang the request)
    my $lock_acquired = flock($file, LOCK_EX | LOCK_NB);
    
    print $file "$level: $message\n";
    
    # Only unlock if we acquired the lock
    if ($lock_acquired) {
        flock($file, LOCK_UN);
    }

    close $file;
}

# DEPRECATED: Don't use this method directly - use log_with_details instead
# This method is kept for backward compatibility
sub log_to_catalyst {
    my ($message, $c) = @_;
    # Simply log to file to avoid recursion with Catalyst's logging system
    _print_log("CATALYST LOG: $message");
    log_to_file("CATALYST LOG: $message");
}

# Force log rotation regardless of file size
# This can be called from admin interfaces
sub force_log_rotation {
    my ($class) = @_;
    return unless defined $LOG_FILE && -e $LOG_FILE;

    my $file_size = -s $LOG_FILE;
    _print_log("Manual log rotation requested. Current log file size: $file_size bytes");

    # Generate timestamped filename base
    my $timestamp = strftime("%Y%m%d_%H%M%S", localtime);
    my ($volume, $directories, $filename) = File::Spec->splitpath($LOG_FILE);
    my $archive_dir = File::Spec->catdir($directories, 'archive');
    make_path($archive_dir) unless -d $archive_dir;

    # Close current log file handle
    close $LOG_FH if $LOG_FH;

    # For very large files, we'll split them into chunks
    my $archived_log;

    if ($file_size > $MAX_LOG_SIZE * 2) {
        _print_log("Log file is very large ($file_size bytes). Splitting into chunks of $MAX_LOG_SIZE bytes.");
        $archived_log = _split_large_log($LOG_FILE, $archive_dir, $filename, $timestamp, $MAX_LOG_SIZE);
    } else {
        # For smaller files, just move the whole file
        $archived_log = File::Spec->catfile($archive_dir, "${filename}_${timestamp}");
        File::Copy::move($LOG_FILE, $archived_log) or die "Could not rotate log: $!";
    }

    # Reopen log file
    sysopen($LOG_FH, $LOG_FILE, O_WRONLY | O_APPEND | O_CREAT, 0644)
        or die "Cannot reopen log file after rotation: $!";

    # Clean up old log files if we have too many
    _cleanup_old_logs($archive_dir, $filename);

    _print_log("Log manually rotated: $archived_log");
    return $archived_log;
}

# Helper function to split a large log file into smaller chunks
sub _split_large_log {
    my ($log_file, $archive_dir, $filename, $timestamp, $chunk_size) = @_;

    # Open the original log file for reading
    open my $in_fh, '<', $log_file or die "Cannot open log file for reading: $!";

    # Create a temporary file for the new log
    my $temp_log = "${log_file}.new";
    open my $new_log_fh, '>', $temp_log or die "Cannot create new log file: $!";

    my $chunk_num = 1;
    my $bytes_read = 0;
    my $current_chunk_file;
    my $current_out_fh;
    my $first_chunk_file;

    # Read the file in chunks
    while (my $line = <$in_fh>) {
        $bytes_read += length($line);

        # If we've exceeded the chunk size or this is the first chunk, create a new chunk file
        if ($bytes_read > $chunk_size || !defined $current_out_fh) {
            # Close the previous chunk file if it exists
            if (defined $current_out_fh) {
                close $current_out_fh;
            }

            # Create a new chunk file
            $current_chunk_file = File::Spec->catfile($archive_dir, "${filename}_${timestamp}_chunk${chunk_num}");
            $first_chunk_file //= $current_chunk_file; # Save the first chunk file name

            open $current_out_fh, '>', $current_chunk_file or die "Cannot create chunk file: $!";
            _print_log("Created new chunk file: $current_chunk_file");

            $chunk_num++;
            $bytes_read = length($line);
        }

        # Write the line to the current chunk file
        print $current_out_fh $line;
    }

    # Close all file handles
    close $current_out_fh if defined $current_out_fh;
    close $in_fh;
    close $new_log_fh;

    # Replace the original log file with the empty new one
    unless (rename $temp_log, $log_file) {
        my $err = $!;
        _print_log("Cannot replace log file (non-fatal): $err — removing temp file");
        unlink $temp_log;
        return $first_chunk_file;
    }

    return $first_chunk_file;
}

# Get current log file size in KB
sub get_log_file_size {
    my ($class, $custom_path) = @_;
    my $file_path = $custom_path || $LOG_FILE;

    # If we still don't have a path or the file doesn't exist, return 0
    return 0 unless defined $file_path && -e $file_path;

    my $size_bytes = -s $file_path;
    return sprintf("%.2f", $size_bytes / 1024); # Return size in KB
}

# Refresh settings from database
sub refresh_settings {
    my ($self, $c) = @_;
    return unless $c && blessed($c) && $c->can('model');
    
    eval {
        my $sitename = ($c->can('stash') && $c->stash) ? ($c->stash->{SiteName} || 'CSC') : 'CSC';
        my $site = $c->model('DBEncy')->resultset('Site')->search({ name => $sitename })->single;
        if ($site) {
            my $threshold_cfg = $c->model('DBEncy')->resultset('SiteConfig')->find({
                site_id => $site->id,
                config_key => 'logging_email_threshold'
            });
            if ($threshold_cfg) {
                $EMAIL_NOTIFY_THRESHOLD = uc($threshold_cfg->config_value);
            }
            
            my $nfs_cfg = $c->model('DBEncy')->resultset('SiteConfig')->find({
                site_id => $site->id,
                config_key => 'logging_nfs_dir'
            });
            if ($nfs_cfg && $nfs_cfg->config_value && -d $nfs_cfg->config_value && -w $nfs_cfg->config_value) {
                my $new_dir = $nfs_cfg->config_value;
                my $new_file = File::Spec->catfile($new_dir, "application.log");
                if (!defined $LOG_FILE || $LOG_FILE ne $new_file) {
                    _print_log("Updating log directory from database: $new_dir");
                    $LOG_FILE = $new_file;
                    # We might want to call init() or handle handle closure here
                    # but let's keep it simple for now to avoid handle issues
                }
            }
        }
    };
}

sub log_access {
    my ($self, $c, $status_code) = @_;
    return unless $c && blessed($c) && $c->can('model');

    my $now = time();
    if ($now - $_db_log_failed_at < $_db_log_backoff_s) {
        return;
    }

    my %req  = extract_request_info($c);
    my $sys  = __PACKAGE__->get_system_identifier();

    eval {
        $c->model('DBEncy')->resultset('AccessLog')->create({
            timestamp          => _get_db_timestamp(),
            sitename           => ($c->stash ? ($c->stash->{SiteName} || 'CSC') : 'CSC'),
            path               => substr(_redact_path($c->req->path // ''), 0, 512),
            request_method     => $req{request_method},
            status_code        => $status_code,
            ip_address         => $req{ip_address},
            user_agent         => $req{user_agent},
            referer            => $req{referer},
            request_type       => $req{request_type},
            username           => ($c->session ? $c->session->{username} : undef),
            session_id         => eval { $c->sessionid } // undef,
            system_identifier  => $sys,
        });
    };
    if ($@) {
        $_db_log_failed_at = time();
        _print_log("[ACCESS-LOG-ERROR] DB write failed: $@");
    }
}

sub _classify_request {
    my ($ua) = @_;
    return 'unknown' unless defined $ua && length $ua;

    my %SCANNER_PATTERNS = map { $_ => 1 } qw(nikto sqlmap nmap masscan zgrab dirbuster havij acunetix nessus);
    my $ua_lc = lc($ua);
    for my $kw (keys %SCANNER_PATTERNS) {
        return 'scanner' if index($ua_lc, $kw) >= 0;
    }
    for my $pattern (@BOT_PATTERNS) {
        return 'bot' if $ua =~ $pattern;
    }
    return 'human' if $ua =~ /Mozilla|Chrome|Safari|Firefox|Opera|Edge|MSIE/;
    return 'script';
}

sub extract_request_info {
    my ($c) = @_;
    my %info;
    return %info unless $c && blessed($c) && $c->can('req');
    eval {
        $info{ip_address}     = $c->req->address // '';
        $info{user_agent}     = substr($c->req->user_agent // '', 0, 512);
        $info{referer}        = substr($c->req->referer   // '', 0, 512);
        $info{request_method} = $c->req->method           // '';
        $info{request_type}   = _classify_request($info{user_agent});
    };
    return %info;
}

1; # Ensure the module returns true
