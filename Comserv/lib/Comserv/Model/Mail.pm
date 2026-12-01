package Comserv::Model::Mail;
use Moose;
use namespace::autoclean -except => [qw(try catch finally)];  # keep Try::Tiny subs (Perl 5.40)
use Try::Tiny;
use LWP::UserAgent;
use HTTP::Request;
BEGIN {
    eval { require Email::MIME; Email::MIME->import() };
    if ($@) {
        warn "Warning: Email::MIME not available — email features disabled\n";
    }
}
use Encode qw(encode);
use HTML::Entities qw(decode_entities);
use Comserv::Util::Logging;
extends 'Catalyst::Model';

has 'logging' => (
    is => 'ro',
    default => sub { Comserv::Util::Logging->instance }
);

# Enhanced email sending with detailed logging and error handling
sub send_email {
    my ($self, $c, $to, $subject, $body, $site_id, $opts) = @_;
    $opts ||= {};
    
    # Use site_id from parameter or session — use || not // so empty string falls through
    $site_id ||= $c->session->{site_id};
    $site_id ||= $c->stash->{site_id};

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
        "Resolved site_id=" . ($site_id // 'undef') . " (will look up SMTP config from DB)");
    
    # Log the email attempt
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email', 
        "Attempting to send email to $to for site_id $site_id");

    # Retrieve SMTP configuration from the database
    my $smtp_config = $self->get_smtp_config($c, $site_id);

    # Check if SMTP configuration is available
    unless ($smtp_config) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_email', 
            "No SMTP config for site_id $site_id");
        $c->stash->{debug_msg} = "Missing SMTP configuration";
        return;
    }

    # Use Net::SMTP for reliable email sending
    require Net::SMTP;

    my $system_from  = $smtp_config->{from} || 'noreply@computersystemconsulting.ca';
    my $leader_name  = $opts->{leader_name}  || '';
    my $leader_email = $opts->{reply_to}     || '';  # leader's real email

    # SMTP envelope MAIL FROM: use leader's email when provided so PMG relays correctly.
    # If leader has no email, fall back to system address.
    my $smtp_from = $leader_email || $system_from;

    # From: header — what recipients see in their email client.
    my $from_header = $leader_name
        ? qq{"$leader_name" <$smtp_from>}
        : $smtp_from;

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
        "Email envelope: MAIL FROM=<$smtp_from> From-header='$from_header' To=<$to>");

    # Build headers for Email::MIME
    my @headers = (
        From    => $from_header,
        To      => $to,
        Subject => $subject,
    );
    push @headers, ('Reply-To' => $leader_email) if $leader_email;

    # Auto-detect HTML or use explicit flag
    my $is_html = $opts->{html} || ($body =~ /<[a-z][^>]*>/i);

    # If sending as HTML but body looks HTML-entity-escaped (e.g. pasted as text into editor),
    # decode entities so &lt;div&gt; becomes <div> and the email renders properly.
    if ($is_html && $body =~ /&lt;[a-z]/i) {
        $body = decode_entities($body);
    }

    # Strip full HTML document wrapper if present — email body only needs inner HTML.
    # Some editors paste the full <!DOCTYPE html>...<body>...</body> structure.
    if ($is_html && $body =~ /<!DOCTYPE\s+html/i) {
        $body =~ s/^[\s\S]*?<body[^>]*>//i;
        $body =~ s/<\/body>[\s\S]*$//i;
    }

    # Create Email::MIME message (Email::MIME is installed; MIME::Lite is not)
    my $text_alt = $opts->{text_body};
    $text_alt = undef if defined $text_alt && (ref $text_alt || $text_alt eq '');

    my $msg;
    if ($is_html && defined $text_alt) {
        # multipart/alternative: plain text first, HTML last (preferred part).
        my $text_part = Email::MIME->create(
            attributes => {
                content_type => 'text/plain',
                encoding     => 'quoted-printable',
                charset      => 'UTF-8',
            },
            body_str => $text_alt,
        );
        my $html_part = Email::MIME->create(
            attributes => {
                content_type => 'text/html',
                encoding     => 'quoted-printable',
                charset      => 'UTF-8',
            },
            body_str => $body,
        );
        $msg = Email::MIME->create(
            header_str => \@headers,
            attributes => { content_type => 'multipart/alternative' },
            parts      => [ $text_part, $html_part ],
        );
    }
    else {
        $msg = Email::MIME->create(
            header_str => \@headers,
            attributes => {
                content_type => $is_html ? 'text/html' : 'text/plain',
                encoding     => 'quoted-printable',
                charset      => 'UTF-8',
            },
            body_str => $body,
        );
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
        "Message built: From='$from_header' To='$to' Subject='$subject'" .
        ($leader_email ? " Reply-To='$leader_email'" : ''));

    # Reject malformed recipients (e.g. a bare "abc" saved on a ticket) up front:
    # this is bad user data, not an SMTP failure, so warn instead of logging ERROR.
    {
        my @bad = grep { !/^[^@\s<>]+\@[^@\s<>]+$/ }
                  map  { s/^\s+|\s+$//gr }
                  grep { length }
                  split(/\s*[,;]\s*/, defined $to ? $to : '');
        if (!length($to // '') || @bad) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'send_email',
                "Not sending email: invalid recipient address(es) [" . join(', ', @bad ? @bad : ('(empty)')) . "]");
            $c->stash->{debug_msg} = "Email not sent: invalid recipient address";
            return;
        }
    }

    try {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
            "Connecting to SMTP: " . $smtp_config->{host} . ":" . $smtp_config->{port} .
            " ssl=" . ($smtp_config->{ssl} || 'none') .
            " auth=" . ($smtp_config->{user} ? 'yes('.$smtp_config->{user}.')' : 'no'));

        # Determine SSL mode:
        #   ssl='ssl' or port 465 → SSL at connect time (implicit TLS)
        #   ssl='starttls' or port 587 → plain connect then STARTTLS
        #   anything else → plain (port 25, no encryption — LAN relay only)
        my $ssl_setting = lc($smtp_config->{ssl} // '');
        my $port        = $smtp_config->{port} || 25;
        my $use_ssl     = ($ssl_setting eq 'ssl' || $port == 465) ? 1 : 0;
        my $use_starttls = ($ssl_setting eq 'starttls' || $port == 587) ? 1 : 0;

        # Connect to the SMTP server — retry up to 3 times for transient failures
        my $smtp;
        my $max_attempts = 3;
        for my $attempt (1 .. $max_attempts) {
            $smtp = Net::SMTP->new(
                $smtp_config->{host},
                Port    => $port,
                SSL     => $use_ssl,
                Debug   => 0,
                Timeout => 15
            );
            last if $smtp;
            my $err = $!;
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'send_email',
                "SMTP connect attempt $attempt/$max_attempts failed: $err");
            sleep(2) if $attempt < $max_attempts;
        }

        unless ($smtp) {
            die "CONNECT failed: Could not connect to " . $smtp_config->{host} . ":$port"
              . ($use_ssl ? " (SSL)" : "") . " after $max_attempts attempts: $!";
        }
        
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
            "SMTP CONNECT OK: " . $smtp_config->{host} . ":$port" . ($use_ssl ? " (SSL)" : ""));
        
        # STARTTLS upgrade if needed (port 587 / explicit TLS)
        if ($use_starttls) {
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                "SMTP STARTTLS begin");
            $smtp->starttls() or die "STARTTLS failed: " . $smtp->message();
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                "SMTP STARTTLS OK");
        }
        
        # Authenticate if credentials are provided (PMG relay at port 25 needs no auth)
        if ($smtp_config->{user} && $smtp_config->{password}) {
            require Authen::SASL;
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                "SMTP AUTH as " . $smtp_config->{user});
            $smtp->auth($smtp_config->{user}, $smtp_config->{password})
                or die "AUTH failed: " . $smtp->message();
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
                "SMTP AUTH OK");
        } else {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'send_email',
                "SMTP no-auth: user='" . ($smtp_config->{user} // '') . "' password=" .
                ($smtp_config->{password} ? '(set)' : '(NOT SET)') .
                " — harper will reject if auth required");
        }
        
        # MAIL FROM
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
            "SMTP MAIL FROM: <$smtp_from>");
        $smtp->mail($smtp_from) or die "MAIL FROM failed: " . $smtp->message();
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
            "SMTP MAIL FROM accepted");

        # RCPT TO — split comma-separated addresses and issue one RCPT TO per address
        my @rcpt_list = map { s/^\s+|\s+$//gr }
                        grep { /\@/ }
                        split(/\s*,\s*/, $to);
        @rcpt_list = ($to) unless @rcpt_list;  # fallback: treat $to as single address
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email',
            "SMTP RCPT TO: " . join(', ', map { "<$_>" } @rcpt_list));
        for my $rcpt (@rcpt_list) {
            $smtp->to($rcpt) or do {
                my $msg_detail = $smtp->message() || 'no response';
                $smtp->quit();
                die "RCPT TO failed for [$rcpt]: $msg_detail";
            };
        }
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
            "SMTP RCPT TO accepted for " . scalar(@rcpt_list) . " recipient(s)");

        # DATA
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
            "SMTP DATA begin for <$to>");
        $smtp->data() or die "DATA cmd failed: " . $smtp->message();
        # Encode to UTF-8 bytes — Net::SMTP::datasend cannot handle wide-character Perl strings
        $smtp->datasend(encode('UTF-8', $msg->as_string())) or die "DATASEND failed: " . $smtp->message();
        $smtp->dataend() or die "DATAEND failed: " . $smtp->message();
        $smtp->quit();
        $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'send_email',
            "SMTP QUIT OK for <$to>");
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'send_email', 
            "Email sent successfully to $to");
        return 1;
    } catch {
        my $err = $_;
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'send_email', 
            "Failed to send email to $to: $err");
        $c->stash->{debug_msg} = "Email sending failed: $err";
        return;
    };
}

# Renamed from _get_smtp_config to get_smtp_config for better accessibility
sub get_smtp_config {
    my ($self, $c, $site_id) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_smtp_config', 
        "Retrieving SMTP config for site_id $site_id");
    
    # Use system database access through DBEncy model (database server connection)
    my $config_rs;
    eval {
        $config_rs = $c->model('DBEncy')->resultset('SiteConfig');
    };
    
    if ($@) {
        # Enhanced error logging for specific database issues
        my $error_msg = $@;
        
        if ($error_msg =~ /Table.*ency\.site_config.*doesn.*exist/i) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_smtp_config', 
                "CRITICAL: Database connection error - Table 'ency.site_config' doesn't exist. " .
                "This indicates the mail system is connecting to localhost instead of production database server (192.168.1.198). " .
                "Full error: $error_msg");
        } elsif ($error_msg =~ /Can.*t connect to.*server/i) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_smtp_config', 
                "CRITICAL: Cannot connect to database server. " .
                "Check if database server (192.168.1.198) is accessible. " .
                "Full error: $error_msg");
        } elsif ($error_msg =~ /Access denied for user/i) {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_smtp_config', 
                "CRITICAL: Database authentication failed. " .
                "Check database credentials in db_config.json or fallback settings. " .
                "Full error: $error_msg");
        } else {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_smtp_config', 
                "Database access error when retrieving SMTP config: $error_msg");
        }
        
        return $self->_get_fallback_smtp_config($c, $site_id);
    }

    # Retrieve SMTP configuration for the given site_id.
    # DB keys: smtp_host, smtp_port, smtp_user, smtp_password, smtp_from, smtp_ssl
    # Internal keys (in returned hashref): host, port, user, password, from, ssl
    # NOTE: user, password, ssl are optional — PMG relay (192.168.1.128:25) needs no auth
    my %smtp_config;
    for my $key (qw(host port user password from ssl)) {
        my $db_key = "smtp_$key";
        my $config;
        eval {
            $config = $config_rs->find({ site_id => $site_id, config_key => $db_key });
        };

        if ($@) {
            my $error_msg = $@;
            if ($error_msg =~ /Table.*ency\.site_config.*doesn.*exist/i) {
                $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'get_smtp_config',
                    "CRITICAL: Table 'ency.site_config' doesn't exist when accessing $db_key for site_id $site_id. " .
                    "Mail system is incorrectly connecting to localhost instead of production database server (192.168.1.198). " .
                    "Full error: $error_msg");
            } else {
                $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'get_smtp_config',
                    "Database error accessing $db_key for site_id $site_id: $error_msg — using PMG fallback");
            }
            return $self->_get_fallback_smtp_config($c, $site_id);
        }

        # user, password, ssl are optional — skip if not configured.
        # Also check legacy key 'smtp_username' for backwards compatibility with old DB data.
        if (!$config && $key eq 'user') {
            eval {
                $config = $config_rs->find({ site_id => $site_id, config_key => 'smtp_username' });
            };
            if ($config) {
                $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_smtp_config',
                    "Found legacy key 'smtp_username' for site_id $site_id (should be 'smtp_user')");
            }
        }
        if (!$config && ($key eq 'ssl' || $key eq 'user' || $key eq 'password')) {
            $self->logging->log_with_details($c, 'debug', __FILE__, __LINE__, 'get_smtp_config',
                "Optional $db_key not set for site_id $site_id — skipping");
            $smtp_config{$key} = '' if $key eq 'ssl';
            next;
        }

        # Required fields: host, port, from — fall back to PMG if missing
        unless ($config) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, 'get_smtp_config',
                "Required $db_key missing for site_id $site_id — using PMG fallback");
            return $self->_get_fallback_smtp_config($c, $site_id);
        }

        $smtp_config{$key} = $config->config_value;
    }

    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'get_smtp_config',
        "SMTP config resolved for site_id $site_id: host=" . ($smtp_config{host} // 'undef') .
        " port=" . ($smtp_config{port} // 'undef') .
        " from=" . ($smtp_config{from} // 'undef') .
        " ssl=" . ($smtp_config{ssl} // 'none') .
        " auth=" . ($smtp_config{user} ? 'yes' : 'no'));

    return \%smtp_config;
}

# Fallback SMTP configuration when database config is unavailable
sub _get_fallback_smtp_config {
    my ($self, $c, $site_id) = @_;

    $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_get_fallback_smtp_config',
        "No SMTP config for site_id '$site_id' — trying CSC (site_id=1) credentials as system fallback");

    # Try to load CSC's (site_id=1) SMTP config from DB — it has real credentials for harper
    if ($c && ref($c) && $c->can('model')) {
        my %csc_config;
        eval {
            my $config_rs = $c->model('DBEncy')->resultset('SiteConfig');
            for my $key (qw(host port user password from ssl)) {
                my $db_key = "smtp_$key";
                my $row = $config_rs->find({ site_id => 1, config_key => $db_key });
                $row ||= $config_rs->find({ site_id => 1, config_key => 'smtp_username' })
                    if $key eq 'user';
                $csc_config{$key} = $row ? $row->config_value : '';
            }
        };
        if (!$@ && $csc_config{host} && $csc_config{user} && $csc_config{password}) {
            $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_get_fallback_smtp_config',
                "Using CSC SMTP credentials as fallback: host=$csc_config{host} port=$csc_config{port} user=$csc_config{user}");
            return \%csc_config;
        }
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_get_fallback_smtp_config',
            "CSC fallback also unavailable (DB error or missing keys)" . ($@ ? ": $@" : ''));
    }

    # Last resort: anonymous — will only work if harper allows unauthenticated relay (it doesn't)
    $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, '_get_fallback_smtp_config',
        "No authenticated SMTP config available — anonymous fallback will fail on harper:465");
    return {
        host     => 'harper.whc.ca',
        port     => 465,
        ssl      => 'ssl',
        user     => '',
        password => '',
        from     => 'noreply@computersystemconsulting.ca',
    };
}

# New method to create mail accounts via Virtualmin API
sub create_mail_account {
    my ($self, $c, $email, $password, $domain) = @_;
    
    $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_mail_account', 
        "Creating mail account $email for domain $domain");

    # Get Virtualmin credentials from configuration - use mail server IP
    my $virtualmin_host = $c->config->{Virtualmin}->{host} // '192.168.1.129';
    my $virtualmin_user = $c->config->{Virtualmin}->{username} // 'admin';
    my $virtualmin_pass = $c->config->{Virtualmin}->{password};
    
    unless ($virtualmin_pass) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_mail_account', 
            "Virtualmin password not configured");
        $c->stash->{debug_msg} = "Virtualmin API credentials not configured";
        return;
    }

    # Use mail server IP address directly if hostname is mail1.ht.home
    if ($virtualmin_host eq 'mail1.ht.home') {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_mail_account', 
            "Replacing mail1.ht.home with mail server IP 192.168.1.129 for Virtualmin API");
        $virtualmin_host = '192.168.1.129';
    }
    
    my $ua = LWP::UserAgent->new(ssl_opts => { verify_hostname => 0 });
    my $req = HTTP::Request->new(POST => "https://$virtualmin_host:10000/virtual-server/remote.cgi");
    $req->authorization_basic($virtualmin_user, $virtualmin_pass);
    
    my ($user) = split(/@/, $email);
    $req->content("program=create-user&domain=$domain&user=$user&pass=$password&mail=on");

    try {
        my $res = $ua->request($req);
        if ($res->is_success) {
            $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_mail_account', 
                "Created mail account $email successfully");
            return 1;
        } else {
            $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_mail_account', 
                "Failed to create mail account $email: " . $res->status_line);
            $c->stash->{debug_msg} = "Mail account creation failed: " . $res->status_line;
            return;
        }
    } catch {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_mail_account', 
            "Virtualmin API error: $_");
        $c->stash->{debug_msg} = "Virtualmin API error: $_";
        return;
    };
}

# ── cPanel mailing list API ───────────────────────────────────────────────────
# Site credentials: site_config cpanel_api (set once in Mail → cPanel Settings).
# Fallback: comserv.conf <cPanel> block.
sub _cpanel_ua {
    my ($self, $c, $site_id) = @_;
    require Comserv::Util::CpanelConfig;
    my $cfg = Comserv::Util::CpanelConfig->get($c, $site_id);
    my $host  = $cfg->{host}      || '';
    my $user  = $cfg->{username}  || '';
    my $token = $cfg->{api_token} || '';
    my $pass  = $cfg->{password}  || '';
    my $port  = $cfg->{port}      || 2083;

    unless ($host && $user && ($token || $pass)) {
        $self->logging->log_with_details($c, 'warn', __FILE__, __LINE__, '_cpanel_ua',
            "cPanel API not configured for site_id=" . ($site_id // 'undef'));
        return (undef, undef, undef, undef, "cPanel API not configured — set Mail → cPanel Settings");
    }

    my $ua = LWP::UserAgent->new(ssl_opts => { verify_hostname => 0 }, timeout => 15);
    my $auth = $token
        ? "cpanel $user:$token"
        : "Basic " . MIME::Base64::encode_base64("$user:$pass", '');
    return ($ua, $host, $auth, $port, undef);
}

sub create_cpanel_list {
    my ($self, $c, %args) = @_;
    my $site_id = $args{site_id};
    my ($ua, $host, $auth, $port, $err) = $self->_cpanel_ua($c, $site_id);
    return (0, $err) unless $ua;

    my $list_name = $args{list_name} or return (0, "list_name required");
    my $domain    = $args{domain}    or return (0, "domain required");
    my $password  = $args{password}  || _random_password();
    my $prefix    = $args{prefix}    || '';

    require URI;
    my $url = URI->new("https://$host:$port/execute/Email/add_list");
    $url->query_form(
        list     => $list_name,
        domain   => $domain,
        password => $password,
        ($prefix ? (prefix => $prefix) : ()),
    );

    my $req = HTTP::Request->new(GET => $url->as_string);
    $req->header(Authorization => $auth);

    my $res = eval { $ua->request($req) };
    if ($@) {
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_cpanel_list', "Request failed: $@");
        return (0, "Request failed: $@");
    }
    unless ($res->is_success) {
        return (0, "HTTP " . $res->status_line);
    }
    eval { require JSON; };
    my $data = eval { JSON::decode_json($res->content) } || {};
    if ($data->{status}) {
        $self->logging->log_with_details($c, 'info', __FILE__, __LINE__, 'create_cpanel_list',
            "Created cPanel list $list_name\@$domain");
        return (1, undef, $data);
    } else {
        my $msg = ($data->{errors} && ref $data->{errors} eq 'ARRAY') ? join('; ', @{$data->{errors}}) : 'unknown error';
        $self->logging->log_with_details($c, 'error', __FILE__, __LINE__, 'create_cpanel_list', "cPanel error: $msg");
        return (0, $msg);
    }
}

sub subscribe_cpanel_list {
    my ($self, $c, %args) = @_;
    my ($ua, $host, $auth, $port, $err) = $self->_cpanel_ua($c, $args{site_id});
    return (0, $err) unless $ua;

    my $list_address = $args{list_address} or return (0, "list_address required");
    my $subscriber   = $args{email}        or return (0, "email required");

    require URI;
    my $url = URI->new("https://$host:$port/execute/Email/add_list_subscriber");
    $url->query_form(list => $list_address, subscriber => $subscriber);

    my $req = HTTP::Request->new(GET => $url->as_string);
    $req->header(Authorization => $auth);

    my $res = eval { $ua->request($req) } || do { return (0, $@) };
    unless ($res->is_success) { return (0, "HTTP " . $res->status_line) }
    eval { require JSON; };
    my $data = eval { JSON::decode_json($res->content) } || {};
    return $data->{status} ? (1, undef) : (0, join('; ', @{$data->{errors} || ['unknown']}));
}

sub unsubscribe_cpanel_list {
    my ($self, $c, %args) = @_;
    my ($ua, $host, $auth, $port, $err) = $self->_cpanel_ua($c, $args{site_id});
    return (0, $err) unless $ua;

    my $list_address = $args{list_address} or return (0, "list_address required");
    my $subscriber   = $args{email}        or return (0, "email required");

    require URI;
    my $url = URI->new("https://$host:$port/execute/Email/delete_list_subscriber");
    $url->query_form(list => $list_address, subscriber => $subscriber);

    my $req = HTTP::Request->new(GET => $url->as_string);
    $req->header(Authorization => $auth);

    my $res = eval { $ua->request($req) } || do { return (0, $@) };
    unless ($res->is_success) { return (0, "HTTP " . $res->status_line) }
    eval { require JSON; };
    my $data = eval { JSON::decode_json($res->content) } || {};
    return $data->{status} ? (1, undef) : (0, join('; ', @{$data->{errors} || ['unknown']}));
}

sub _random_password {
    my @chars = ('A'..'Z','a'..'z','0'..'9','!','@','#','$');
    return join('', map { $chars[int rand @chars] } 1..16);
}

__PACKAGE__->meta->make_immutable;

1;
